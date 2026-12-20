"""Claude Agent SDK 引擎实现（严格遵循 submit / query / stop 极简接口）。

特点：
- 不直接接触 SQLite 或 HTTP，只在内存里维护线程安全的 AgentSnapshot；
- 关闭逐字 token 流（include_partial_messages=False），按轮次把思考过程（thinking）
  和工具调用（step：开始即标 running=True，返回结果即标 running=False）按真实发生顺序
  写入 snapshot.trace，手机端可像 Claude App 一样实时展开查看过程；
- 通过进程内 MCP 工具 emit_artifact / emit_card 输出任意文件产物与原生结构化卡片。
"""
from __future__ import annotations

import asyncio
import json
import os
import re
import threading
import time
import traceback
import urllib.request
import uuid
from dataclasses import dataclass, field

from claude_agent_sdk import (
    AssistantMessage,
    ClaudeAgentOptions,
    ClaudeSDKClient,
    ResultMessage,
    SystemMessage,
    TextBlock,
    ThinkingBlock,
    ToolResultBlock,
    ToolUseBlock,
    UserMessage,
    create_sdk_mcp_server,
    tool,
)

from . import AgentEngine, AgentInput, AgentSnapshot, ArtifactRef

WORKDIR = os.getenv("CLAUDE_WORKDIR") or os.path.expanduser("~")
MAX_CONCURRENT = int(os.getenv("XUYU_CLAUDE_MAX", "2"))
EFFORT = os.getenv("XUYU_CLAUDE_EFFORT", "high")
FORCE_STOP_AFTER = int(os.getenv("XUYU_FORCE_STOP_AFTER", "45"))
MAX_RUNTIME = int(os.getenv("XUYU_MAX_RUNTIME", "7200"))
HISTORY_CHARS = 60000

PRIMARY = {
    "Bash": "command", "Read": "file_path", "Write": "file_path", "Edit": "file_path",
    "MultiEdit": "file_path", "NotebookEdit": "notebook_path", "Grep": "pattern", "Glob": "pattern",
    "WebSearch": "query", "WebFetch": "url", "Task": "description", "Agent": "description",
    "Skill": "skill",
    "mcp__xuyu__emit_artifact": "title",
    "mcp__xuyu__emit_card": "title",
    "mcp__xuyu__update_memory": "summary",
}

TOOL_LABELS = {
    "bash": "终端", "read": "读文件", "write": "写文件", "edit": "改文件", "multiedit": "改文件",
    "websearch": "搜索网页", "webfetch": "打开网页", "grep": "查找", "glob": "查找文件",
    "todowrite": "待办清单", "task": "子任务", "agent": "子任务", "toolsearch": "找工具",
    "mcp__xuyu__list_tasks": "查看任务",
    "mcp__xuyu__task_detail": "任务详情",
    "mcp__xuyu__emit_artifact": "生成产物",
    "mcp__xuyu__emit_card": "生成卡片",
    "mcp__xuyu__read_memory": "读取记忆",
    "mcp__xuyu__update_memory": "更新记忆",
}


def tool_label(name: str) -> str:
    n = (name or "").lower()
    if n in TOOL_LABELS:
        return TOOL_LABELS[n]
    if n.startswith("mcp__"):
        return name.split("__")[-1]
    return name or "工具"


def claude_model():
    return os.getenv("XUYU_DEFAULT_MODEL") or os.getenv("ANTHROPIC_MODEL")


PREFIX = "claude-agent/"
_models_cache = {"at": 0.0, "list": []}
NOT_CHAT = re.compile(r"image|banana|video|[itr]2v|kling|seedance|^wan\d|happyhorse|auto-review|embed|tts|whisper", re.I)
NOT_WORKING = re.compile(r"^grok-|-\d{6}$", re.I)
NOT_WORKING_IDS = {
    "MiniMax-H3", "gpt-5.5", "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8",
    "gemini-3.8-flash-high", "gemini-4-argon", "minimax-m3.1-flash",
}


def upstream_models():
    if time.time() - _models_cache["at"] < 600 and _models_cache["list"]:
        return _models_cache["list"]
    base = (os.getenv("ANTHROPIC_BASE_URL") or "https://api.anthropic.com").rstrip("/")
    token = os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
    ids = []
    try:
        req = urllib.request.Request(
            base + "/v1/models?limit=1000",
            headers={
                "x-api-key": token,
                "Authorization": f"Bearer {token}",
                "anthropic-version": "2023-06-01",
                "User-Agent": "xuyu-backend",
            },
        )
        with urllib.request.urlopen(req, timeout=15) as r:
            data = json.loads(r.read())
        ids = [m.get("id") for m in data.get("data", []) if isinstance(m, dict) and m.get("id")]
        ids = [i for i in ids if not NOT_CHAT.search(i) and not NOT_WORKING.search(i) and i not in NOT_WORKING_IDS]
    except Exception as e:
        print(f"[claude-sdk] 读取上游模型列表失败：{type(e).__name__}", flush=True)
    if ids:
        _models_cache.update(at=time.time(), list=ids)
    return ids


def model_choices():
    default = claude_model()
    ids = upstream_models()
    rest = [m for m in ids if m != default]
    rest.sort(key=lambda m: (not m.startswith("claude"), m))
    ordered = ([default] if default else []) + rest
    host = (os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
    group = "Claude Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
    return [
        {"id": PREFIX + m, "label": m, "agent": "claude-sdk", "group": group, "default": m == default}
        for m in ordered
    ]


def short(s, n):
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def fmt_size(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n / (1024 * 1024):.1f} MB"


def tool_detail(name, inp):
    if not isinstance(inp, dict):
        return short(inp, 200)
    key = PRIMARY.get(name)
    if key and inp.get(key):
        return short(inp[key], 200)
    if name == "TodoWrite" and isinstance(inp.get("todos"), list):
        todos = inp["todos"]
        done = sum(1 for t in todos if isinstance(t, dict) and t.get("status") == "completed")
        return f"{done}/{len(todos)} 项完成"
    for v in inp.values():
        if isinstance(v, str) and v:
            return short(v, 200)
    return ""


def result_text(content):
    if content is None:
        return ""
    if isinstance(content, str):
        return content
    out = []
    for c in content:
        if isinstance(c, dict):
            if c.get("type") == "text":
                out.append(c.get("text", ""))
            elif c.get("type") == "image":
                out.append("[图片]")
        else:
            out.append(str(c))
    return "\n".join(out)


@dataclass
class _TaskState:
    task_id: str
    inp: AgentInput
    snapshot: AgentSnapshot
    client: ClaudeSDKClient | None = None
    runner: asyncio.Task | None = None
    stop_requested: bool = False
    step_index: dict[str, int] = field(default_factory=dict)
    texts: list[str] = field(default_factory=list)
    trace_seq: int = 0


class ClaudeSDKAgent(AgentEngine):
    id = "claude-sdk"

    def __init__(self, inspector=None):
        self.inspector = inspector
        self.sem: asyncio.Semaphore | None = None
        self._lock = threading.RLock()
        self._tasks: dict[str, _TaskState] = {}

    def model_choices(self) -> list[dict]:
        return model_choices()

    def handles(self, model: str) -> bool:
        return True

    @staticmethod
    def upstream_model(model: str):
        if model.startswith(PREFIX) and len(model) > len(PREFIX):
            return model[len(PREFIX):]
        return claude_model()

    # ---- 极简对外三方法：submit / query / stop ----

    async def submit(self, inp: AgentInput) -> str:
        if self.sem is None:
            self.sem = asyncio.Semaphore(MAX_CONCURRENT)
        task_id = "t_" + uuid.uuid4().hex[:16]
        queued = self.sem.locked()
        snap = AgentSnapshot(
            task_id=task_id,
            status="queued" if queued else "running",
            rev=1,
            progress=f"已有 {MAX_CONCURRENT} 个任务在跑，排队中…" if queued else "正在启动…",
            started_at=time.time(),
        )
        rec = _TaskState(task_id=task_id, inp=inp, snapshot=snap)
        with self._lock:
            self._tasks[task_id] = rec
        rec.runner = asyncio.create_task(self._run(rec))
        return task_id

    def query(self, task_id: str) -> AgentSnapshot | None:
        with self._lock:
            rec = self._tasks.get(task_id)
            return rec.snapshot.clone() if rec else None

    async def stop(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.get(task_id)
            if not rec or rec.snapshot.is_terminal:
                return
            rec.stop_requested = True
            rec.snapshot.progress = "正在停止…"
            rec.snapshot.rev += 1
            client = rec.client
            runner = rec.runner

        async def _force():
            await asyncio.sleep(FORCE_STOP_AFTER)
            with self._lock:
                still_alive = (self._tasks.get(task_id) is rec) and (not rec.snapshot.is_terminal)
            if still_alive and runner and not runner.done():
                runner.cancel()

        asyncio.create_task(_force())
        if client is not None:
            try:
                await asyncio.wait_for(client.interrupt(), 10)
            except BaseException:
                pass
        elif runner and not runner.done():
            # 还在排队没连上 SDK，直接取消
            runner.cancel()

    def release(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.get(task_id)
            if rec and rec.snapshot.is_terminal:
                self._tasks.pop(task_id, None)

    # ---- 内部快照更新工具（线程安全） ----

    def _mutate(self, rec: _TaskState, fn):
        with self._lock:
            fn(rec)
            rec.snapshot.rev += 1

    def _add_thinking(self, rec: _TaskState, text: str):
        t = (text or "").strip()
        if not t:
            return
        def _op(r: _TaskState):
            if r.snapshot.trace and r.snapshot.trace[-1].get("kind") == "thinking":
                r.snapshot.trace[-1]["text"] += "\n\n" + t
            else:
                r.trace_seq += 1
                r.snapshot.trace.append({"id": f"k{r.trace_seq}", "kind": "thinking", "text": t})
            r.snapshot.progress = "正在思考…"
        self._mutate(rec, _op)

    def _add_step(self, rec: _TaskState, step_id: str, name: str, detail: str, inp_str: str, sub: bool):
        def _op(r: _TaskState):
            r.trace_seq += 1
            sid = step_id or f"s{r.trace_seq}"
            entry = {
                "id": sid,
                "kind": "step",
                "name": name or "工具",
                "detail": detail or "",
                "input": inp_str or "",
                "sub": bool(sub),
                "result": None,
                "failed": False,
                "running": True,
            }
            r.step_index[sid] = len(r.snapshot.trace)
            r.snapshot.trace.append(entry)
            lbl = tool_label(name)
            r.snapshot.progress = f"正在用 {lbl}" + (f" · {short(detail, 36)}" if detail else "…")
        self._mutate(rec, _op)

    def _finish_step(self, rec: _TaskState, step_id: str | None, text: str, failed: bool):
        def _op(r: _TaskState):
            idx = r.step_index.get(step_id) if step_id else None
            if idx is None:
                for i in range(len(r.snapshot.trace) - 1, -1, -1):
                    it = r.snapshot.trace[i]
                    if it.get("kind") == "step" and it.get("result") is None:
                        idx = i
                        break
            if idx is not None and 0 <= idx < len(r.snapshot.trace):
                r.snapshot.trace[idx]["result"] = text
                r.snapshot.trace[idx]["failed"] = bool(failed)
                r.snapshot.trace[idx]["running"] = False
        self._mutate(rec, _op)

    def _add_note(self, rec: _TaskState, text: str):
        t = (text or "").strip()
        if not t:
            return
        def _op(r: _TaskState):
            r.trace_seq += 1
            r.snapshot.trace.append({"id": f"n{r.trace_seq}", "kind": "note", "text": t})
        self._mutate(rec, _op)

    def _partial_text(self, rec: _TaskState) -> str:
        with self._lock:
            return "\n\n".join(t.strip() for t in rec.texts if t.strip()).strip()

    # ---- Claude SDK 环境与 MCP 工具 ----

    def _env(self, app_model: str, effort_override: str = ""):
        env = {}
        model = self.upstream_model(app_model or "")
        if model:
            env.update(
                ANTHROPIC_MODEL=model,
                CLAUDE_CODE_SUBAGENT_MODEL=model,
                ANTHROPIC_DEFAULT_HAIKU_MODEL=model,
            )
        eff = (effort_override or "").strip().lower()
        if eff not in ("none", "off", "low", "medium", "high", "xhigh", "max"):
            eff = EFFORT
        if eff in ("none", "off"):
            env.update(CLAUDE_CODE_DISABLE_THINKING="1", MAX_THINKING_TOKENS="0")
        else:
            env["CLAUDE_CODE_EFFORT_LEVEL"] = eff
            env["MAX_THINKING_TOKENS"] = {
                "low": "2000", "medium": "8000", "high": "16000", "xhigh": "24000", "max": "31999",
            }.get(eff, "16000")
        return env, model

    def _tools(self, rec: _TaskState):
        inspector = self.inspector
        inp = rec.inp

        @tool(
            "list_tasks",
            "列出絮语里正在进行或排队的任务（包括别的对话里的），以及最近结束的几个。",
            {},
        )
        async def list_tasks(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入任务查询。"}]}
            return {"content": [{"type": "text", "text": inspector.describe_tasks(current_task=rec.task_id)}]}

        @tool(
            "task_detail",
            "查看某个对话最近一次任务的详细步骤和结果。conversation 填对话标题里的几个字或对话 ID。",
            {"conversation": str},
        )
        async def task_detail(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入任务查询。"}]}
            return {"content": [{"type": "text", "text": inspector.task_detail(str(args.get("conversation", "")))}]}

        @tool(
            "emit_artifact",
            "向用户的 iPhone 手机端直接交付一个文件产物（图片、图表 PNG/JPG、Excel、PDF、Word、单文件交互式 HTML、音视频、压缩包等）。"
            "当你生成了文件并希望用户直接在聊天里查看、预览或下载时，务必调用此工具。"
            "file_path 填文件绝对路径或工作区相对路径；title 填简短中文标题；kind 可留空自动识别（image/svg/html/pdf/audio/video/file）。",
            {"file_path": str, "title": str, "kind": str},
        )
        async def emit_artifact(args):
            raw_path = str(args.get("file_path") or "").strip()
            title = str(args.get("title") or "").strip()
            kind = str(args.get("kind") or "").strip().lower()
            if not raw_path:
                return {"content": [{"type": "text", "text": "登记产物失败：file_path 不能为空"}], "is_error": True}
            candidates = [raw_path]
            if not os.path.isabs(raw_path):
                candidates = [
                    os.path.join(inp.outbox_dir, raw_path),
                    os.path.join(inp.workspace_dir, raw_path),
                    os.path.abspath(raw_path),
                ]
            resolved = next((p for p in candidates if os.path.isfile(p)), None)
            if not resolved:
                return {"content": [{"type": "text", "text": f"登记产物失败：找不到文件 {raw_path}"}], "is_error": True}
            size = os.path.getsize(resolved)
            ref = ArtifactRef(path=resolved, title=title or os.path.basename(resolved), kind=kind or None)
            self._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
            return {
                "content": [{
                    "type": "text",
                    "text": f"已登记产物：{ref.title}（{os.path.basename(resolved)}，{fmt_size(size)}）。手机端将在回复中直接展示。",
                }]
            }

        @tool(
            "emit_card",
            "向用户的 iPhone 手机端交付一张原生结构化卡片（用于展示关键指标、键值摘要或可勾选清单）。"
            "card_type 取值：metrics / key_value / checklist；title 为卡片标题；"
            "items_json 为 JSON 数组字符串，例如 metrics: [{\"label\":\"总支出\",\"value\":\"¥6420\",\"tone\":\"accent\"}]，"
            "checklist: [{\"label\":\"步骤一\",\"checked\":false,\"detail\":\"说明\"}]。",
            {"card_type": str, "title": str, "items_json": str},
        )
        async def emit_card(args):
            ctype = str(args.get("card_type") or "key_value").strip().lower()
            if ctype not in ("metrics", "key_value", "checklist"):
                ctype = "key_value"
            title = str(args.get("title") or "摘要").strip() or "摘要"
            raw = str(args.get("items_json") or "[]").strip()
            try:
                items = json.loads(raw)
                if not isinstance(items, list):
                    raise ValueError("items_json 必须是 JSON 数组")
                norm = []
                for it in items[:30]:
                    if not isinstance(it, dict):
                        continue
                    norm.append({
                        "label": str(it.get("label") or ""),
                        "value": str(it.get("value")) if it.get("value") is not None else None,
                        "detail": str(it.get("detail")) if it.get("detail") is not None else None,
                        "tone": str(it.get("tone")) if it.get("tone") is not None else None,
                        "checked": bool(it.get("checked")) if "checked" in it else None,
                    })
                card = {"id": "c_" + uuid.uuid4().hex[:10], "type": ctype, "title": title, "items": norm}
                self._mutate(rec, lambda r: r.snapshot.cards.append(card))
                return {"content": [{"type": "text", "text": f"已添加卡片「{title}」（{len(norm)} 项）。"}]}
            except Exception as e:
                return {"content": [{"type": "text", "text": f"添加卡片失败：{e}"}], "is_error": True}

        @tool(
            "read_memory",
            "读取跨对话长期记忆文件 MEMORY.md（记录用户偏好、常用路径与长期项目背景）。",
            {},
        )
        async def read_memory(args):
            mp = inp.memory_path
            if not mp or not os.path.isfile(mp):
                return {"content": [{"type": "text", "text": "（当前还没有长期记忆内容）"}]}
            try:
                txt = open(mp, encoding="utf-8").read().strip()
                return {"content": [{"type": "text", "text": txt or "（记忆为空）"}]}
            except Exception as e:
                return {"content": [{"type": "text", "text": f"读取记忆失败：{e}"}], "is_error": True}

        @tool(
            "update_memory",
            "更新跨对话长期记忆 MEMORY.md（全量写入精炼的 Markdown 笔记，建议控制在 6000 字以内）。"
            "当用户明确要求记住某事，或透露值得跨对话长期保留的偏好/项目路径时调用。summary 填一句简短更新说明。",
            {"content": str, "summary": str},
        )
        async def update_memory(args):
            mp = inp.memory_path
            if not mp:
                return {"content": [{"type": "text", "text": "未配置记忆文件路径"}], "is_error": True}
            body = str(args.get("content") or "").strip()
            if len(body) > 20000:
                body = body[:20000]
            try:
                os.makedirs(os.path.dirname(mp), exist_ok=True)
                tmp = mp + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.write(body + ("\n" if body else ""))
                os.replace(tmp, mp)
                return {"content": [{"type": "text", "text": f"已更新长期记忆（{len(body)} 字符）。"}]}
            except Exception as e:
                return {"content": [{"type": "text", "text": f"写入记忆失败：{e}"}], "is_error": True}

        return create_sdk_mcp_server("xuyu", tools=[list_tasks, task_detail, emit_artifact, emit_card, read_memory, update_memory])

    def _append_prompt(self, rec: _TaskState) -> str:
        inp = rec.inp
        others = self.inspector.describe_tasks(current_task=rec.task_id, brief=True) if self.inspector else ""
        lines = [
            "你在「絮语」里和用户对话。絮语是用户自己的 iPhone App，回复会整包渲染在手机上：用清晰的 Markdown（支持标题、表格、代码块），直奔重点。",
            f"这是对话「{inp.title}」。",
            f"本对话专属工作区目录：{inp.workspace_dir}",
            f"  - 用户上传的附件存放于：{inp.inbox_dir}",
            f"  - 你生成的交付文件请放到：{inp.outbox_dir}（临时脚本可放 {inp.scratch_dir}）",
            "交付富媒体产物规范：",
            "  - 当你需要交付图片、统计图表、Excel/CSV/PDF/Word、音频/视频，或交互式单文件 HTML（如可视化看板、小工具）时，先写到 outbox 目录，再调用 mcp__xuyu__emit_artifact 登记，手机端就会直接内嵌图片、弹窗交互或用 QuickLook 打开。",
            "  - 遇到核心指标汇总或待办清单时，可调用 mcp__xuyu__emit_card 输出原生卡片。",
            "想知道有哪些后台任务在跑，用 mcp__xuyu__list_tasks 和 mcp__xuyu__task_detail 查看，不要猜。",
            f"现在是 {time.strftime('%Y-%m-%d %H:%M')}（服务器时间）。",
        ]
        if inp.memory_path and os.path.isfile(inp.memory_path):
            try:
                mem = open(inp.memory_path, encoding="utf-8").read().strip()
                if mem:
                    lines.append("【跨对话长期记忆（MEMORY.md）】\n" + mem[:8000])
            except Exception:
                pass
        lines.append("长期记忆规范：如用户明确让你记住偏好、约定或长期背景，调用 mcp__xuyu__update_memory 维护 MEMORY.md。")
        if others:
            lines.append("当前其他后台任务：\n" + others)
        if inp.system_prompt:
            lines.append(inp.system_prompt)
        return "\n".join(lines)

    def _build_prompt(self, inp: AgentInput, has_session: bool) -> str:
        parts = []
        if inp.files:
            lines = ["[本轮用户附带的文件（均已保存在工作区 inbox）]"]
            for f in inp.files:
                dim = ""
                if f.meta.get("width") and f.meta.get("height"):
                    dim = f", {f.meta['width']}x{f.meta['height']}"
                lines.append(f"- {f.name} ({f.mime}, {fmt_size(f.size)}{dim}) -> 路径: {f.path}")
            lines.append("请根据文件类型自行决定用 Read 工具直接查看（图片/PDF/文本）或用 Bash(Python) 解析处理。")
            parts.append("\n".join(lines))
        text = inp.text.strip()
        if text:
            parts.append(text)
        elif inp.files:
            parts.append("请查看并处理我发送的上述文件。")
        body = "\n\n".join(parts)

        if has_session or not inp.history:
            return body
        hist, total = [], 0
        for m in reversed(inp.history):
            total += len(m["content"])
            if total > HISTORY_CHARS:
                break
            hist.append(f"{'用户' if m['role'] == 'user' else '助手'}：{m['content']}")
        return (
            "下面是这个对话之前的内容，供你接着聊：\n\n"
            + "\n\n".join(reversed(hist))
            + "\n\n---\n\n用户现在说：\n"
            + body
        )

    # ---- 执行主循环 ----

    async def _run(self, rec: _TaskState):
        assert self.sem is not None
        inp = rec.inp
        sid = inp.prior_state.get("session_id")
        prompt = self._build_prompt(inp, has_session=bool(sid))
        env, model = self._env(inp.model, inp.effort)
        err_tail: list[str] = []

        options = ClaudeAgentOptions(
            cwd=WORKDIR,
            permission_mode="bypassPermissions",
            include_partial_messages=False,
            resume=sid,
            system_prompt={"type": "preset", "preset": "claude_code", "append": self._append_prompt(rec)},
            mcp_servers={"xuyu": self._tools(rec)},
            setting_sources=["user", "project", "local"],
            env=env,
            stderr=lambda line: (err_tail.append(line), len(err_tail) > 30 and err_tail.pop(0)),
        )

        try:
            async with self.sem:
                if rec.stop_requested:
                    self._finalize(rec, "stopped", "", None, {})
                    return
                def _mark_start(r: _TaskState):
                    r.snapshot.status = "running"
                    r.snapshot.progress = "正在思考…"
                    r.snapshot.started_at = time.time()
                self._mutate(rec, _mark_start)

                client = ClaudeSDKClient(options)
                with self._lock:
                    rec.client = client
                try:
                    await client.connect()
                    await client.query(prompt)
                    await asyncio.wait_for(self._consume(rec, client, model), MAX_RUNTIME)
                finally:
                    with self._lock:
                        rec.client = None
                    try:
                        await asyncio.wait_for(client.disconnect(), 10)
                    except BaseException:
                        pass
        except asyncio.CancelledError:
            self._finalize(rec, "stopped", self._partial_text(rec), None, {})
        except asyncio.TimeoutError:
            self._finalize(rec, "error", self._partial_text(rec), f"超过最长运行时间 {MAX_RUNTIME // 60} 分钟", {})
        except Exception as e:
            print(traceback.format_exc(), flush=True)
            tail = " ".join(err_tail[-3:]).strip()
            msg = (str(e) or type(e).__name__) + (f"（{short(tail, 300)}）" if tail else "")
            if rec.stop_requested:
                self._finalize(rec, "stopped", self._partial_text(rec), None, {})
            else:
                self._finalize(rec, "error", self._partial_text(rec), msg, {})

    async def _consume(self, rec: _TaskState, client: ClaudeSDKClient, model: str | None):
        result = None
        async for msg in client.receive_response():
            if isinstance(msg, SystemMessage):
                if msg.subtype == "init":
                    sid = msg.data.get("session_id")
                    if sid:
                        def _save_sid(r: _TaskState):
                            r.snapshot.state_update = {**r.inp.prior_state, "session_id": sid}
                        self._mutate(rec, _save_sid)
            elif isinstance(msg, AssistantMessage):
                sub = bool(msg.parent_tool_use_id)
                for b in msg.content:
                    if isinstance(b, ToolUseBlock):
                        det = tool_detail(b.name, b.input)
                        self._add_step(
                            rec,
                            step_id=b.id,
                            name=b.name,
                            detail=det,
                            inp_str=short(json.dumps(b.input, ensure_ascii=False), 2000),
                            sub=sub,
                        )
                    elif sub:
                        continue
                    elif isinstance(b, ThinkingBlock) and b.thinking.strip():
                        self._add_thinking(rec, b.thinking)
                    elif isinstance(b, TextBlock) and b.text.strip():
                        def _add_txt(r: _TaskState):
                            r.texts.append(b.text)
                            r.snapshot.progress = "正在整理回复…"
                        self._mutate(rec, _add_txt)
            elif isinstance(msg, UserMessage):
                if isinstance(msg.content, list):
                    for b in msg.content:
                        if isinstance(b, ToolResultBlock):
                            self._finish_step(
                                rec,
                                step_id=b.tool_use_id,
                                text=short(result_text(b.content), 800),
                                failed=bool(b.is_error),
                            )
            elif isinstance(msg, ResultMessage):
                result = msg

        if result is None:
            status = "stopped" if rec.stop_requested else "error"
            err = None if rec.stop_requested else "智能体没有返回结果就结束了"
            self._finalize(rec, status, self._partial_text(rec), err, {})
            return

        stats = {
            "duration_ms": int(result.duration_ms or 0),
            "turns": int(result.num_turns or 0),
            "cost_usd": float(result.total_cost_usd or 0.0),
            "model": model or "",
        }
        aborted = rec.stop_requested or (result.terminal_reason or "").startswith("aborted")
        if aborted:
            self._finalize(rec, "stopped", self._partial_text(rec), None, stats)
            return
        if result.is_error:
            err = result.result or "；".join(result.errors or []) or f"出错了（{result.subtype}）"
            self._finalize(rec, "error", self._partial_text(rec), short(err, 500), stats)
            return
        final_text = (result.result or self._partial_text(rec)).strip()
        self._finalize(rec, "done", final_text, None, stats)

    def _finalize(self, rec: _TaskState, status: str, content: str, error: str | None, stats: dict):
        def _op(r: _TaskState):
            for it in r.snapshot.trace:
                if it.get("kind") == "step" and it.get("running"):
                    it["running"] = False
            r.snapshot.status = status
            r.snapshot.content = content
            r.snapshot.error = error
            r.snapshot.stats = stats
            r.snapshot.progress = ""
            r.snapshot.finished_at = time.time()
        self._mutate(rec, _op)
