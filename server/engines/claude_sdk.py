"""Claude Agent SDK 引擎实现（v2.5：多账号独立 cwd + tools_mode 隔离 + resume 失效自动回退）。

核心特性：
- 严格遵循 submit / query / stop 极简内部接口，零回调、零 SQLite/HTTP 依赖；
- 每个用户使用独立 cwd（/var/lib/xuyu/users/{uid}），Claude Code 会话 JSONL 按用户天然分目录隔离；
- 支持 tools_mode 权限档位：
    * full：完整宿主机能力（禁用失效内置 WebSearch，启用 Modelflare web_search + 全套工具）
    * safe：严格禁用 Bash/宿主机读写/宿主机 MCP（cloud-ai）与宿主 settings，仅开放 WebFetch、
            Modelflare web_search、工作区沙盒文件读写（read_workspace_file / write_outbox_file）、
            产物与表单（emit_artifact / emit_ui / ask_user）及用户专属 MEMORY.md；
- 若旧 session_id 找不到（如迁移 cwd 或过期清理），自动降级用外层 history 重建新会话，无感续聊。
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
)
try:
    from claude_agent_sdk.types import StreamEvent
except Exception:
    StreamEvent = None

from . import AgentEngine, AgentInput, AgentSnapshot, InputFile, is_openai_model
from backend.pricing import estimate_cost_usd, is_modelflare_upstream
from ._common import (
    EFFORT,
    FORCE_STOP_AFTER,
    HISTORY_CHARS,
    MAX_CONCURRENT,
    MAX_RUNTIME,
    SEARCH_FALLBACK_MODEL,
    SEARCH_MODEL,
    WORKDIR,
    build_system_instructions,
    clean_thinking_text,
    fmt_size,
    format_missed_history,
    get_global_semaphore,
    short,
    upstream_models,
    validate_url_target,
)
from .claude_tools import build_claude_xuyu_tools

SAFE_DISALLOWED_TOOLS = [
    "WebSearch", "AskUserQuestion", "Bash", "BashOutput", "KillShell",
    "Read", "Write", "Edit", "MultiEdit",
    "NotebookRead", "NotebookEdit",
    "Grep", "Glob", "Task", "Agent", "TodoWrite", "Skill",
]

LOCAL_HOST_DISALLOWED_TOOLS = [
    "WebSearch", "AskUserQuestion", "Bash", "BashOutput", "KillShell",
    "Read", "Write", "Edit", "MultiEdit",
    "NotebookRead", "NotebookEdit",
    "Grep", "Glob",
]

PRIMARY = {
    "Bash": "command", "Read": "file_path", "Write": "file_path", "Edit": "file_path",
    "MultiEdit": "file_path", "NotebookEdit": "notebook_path", "Grep": "pattern", "Glob": "pattern",
    "WebSearch": "query", "web_search": "query", "WebFetch": "url", "Task": "description", "Agent": "description",
    "Skill": "skill",
    "mcp__xuyu__web_search": "query",
    "mcp__xuyu__search_conversations": "query",
    "mcp__xuyu__recent_conversations": "limit",
    "mcp__xuyu__read_conversation": "conversation",
    "mcp__xuyu__read_workspace_file": "file_path",
    "mcp__xuyu__write_outbox_file": "filename",
    "mcp__xuyu__emit_artifact": "title",
    "mcp__xuyu__emit_ui": "title",
    "mcp__xuyu__emit_doc": "title",
    "mcp__xuyu__load_skill": "name",
    "mcp__xuyu__manage_skill": "name",
    "mcp__xuyu__ask_user": "title",
    "mcp__xuyu__read_artifact_state": "artifact_id",
    "mcp__xuyu__update_memory": "summary",
    "mcp__xuyu__save_memory": "content",
    "mcp__xuyu__search_memory": "query",
    "mcp__xuyu__delete_memory": "memory_id",
    "mcp__xuyu__create_schedule": "name",
    "mcp__xuyu__delete_schedule": "schedule_id",
    "mcp__xuyu__play_music": "query",
    "mcp__xuyu__control_music": "action",
    "mcp__xuyu__local_exec": "command",
    "mcp__xuyu__local_read": "path",
    "mcp__xuyu__local_write": "path",
    "mcp__xuyu__local_edit": "path",
    "mcp__xuyu__local_list": "path",
    "mcp__xuyu__local_search": "pattern",
    "mcp__xuyu__local_open": "target",
    "mcp__xuyu__local_browser": "action",
}

TOOL_LABELS = {
    "bash": "终端", "read": "读文件", "write": "写文件", "edit": "改文件", "multiedit": "改文件",
    "websearch": "搜索网页", "web_search": "搜索网页", "webfetch": "打开网页", "grep": "查找", "glob": "查找文件",
    "todowrite": "待办清单", "task": "子任务", "agent": "子任务", "toolsearch": "找工具",
    "mcp__xuyu__web_search": "搜索网页",
    "mcp__xuyu__search_conversations": "搜索历史对话",
    "mcp__xuyu__recent_conversations": "查看最近对话",
    "mcp__xuyu__read_conversation": "读取历史对话",
    "mcp__xuyu__read_workspace_file": "读工作区文件",
    "mcp__xuyu__write_outbox_file": "写产物文件",
    "mcp__xuyu__list_tasks": "查看任务",
    "mcp__xuyu__task_detail": "任务详情",
    "mcp__xuyu__emit_artifact": "生成产物",
    "mcp__xuyu__emit_ui": "生成原生界面",
    "mcp__xuyu__emit_doc": "生成活文档",
    "mcp__xuyu__load_skill": "加载技能",
    "mcp__xuyu__manage_skill": "管理技能",
    "mcp__xuyu__ask_user": "向你提问",
    "mcp__xuyu__read_artifact_state": "读取交互状态",
    "mcp__xuyu__read_memory": "读取记忆",
    "mcp__xuyu__update_memory": "更新记忆",
    "mcp__xuyu__save_memory": "保存记忆",
    "mcp__xuyu__delete_memory": "遗忘记忆",
    "mcp__xuyu__search_memory": "检索记忆",
    "mcp__xuyu__create_schedule": "创建定时任务",
    "mcp__xuyu__list_schedules": "查看定时任务",
    "mcp__xuyu__delete_schedule": "删除定时任务",
    "mcp__xuyu__play_music": "播放手机音乐",
    "mcp__xuyu__control_music": "控制手机播放",
    "mcp__xuyu__local_exec": "本机终端",
    "mcp__xuyu__local_read": "本机读文件",
    "mcp__xuyu__local_write": "本机写文件",
    "mcp__xuyu__local_edit": "本机改文件",
    "mcp__xuyu__local_list": "本机列目录",
    "mcp__xuyu__local_search": "本机搜索",
    "mcp__xuyu__local_open": "本机打开",
    "mcp__xuyu__local_browser": "本机浏览器",
}


def normalize_tool_name(name: str) -> str:
    if (name or "").lower() == "mcp__xuyu__web_search":
        return "web_search"
    return name or "工具"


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


def model_choices():
    default = claude_model()
    ids = [m for m in upstream_models() if not is_openai_model(m)]
    if default and is_openai_model(default):
        default = None
    rest = [m for m in ids if m != default]
    rest.sort(key=lambda m: (not m.startswith("claude"), m))
    ordered = ([default] if default else []) + rest
    host = (os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
    group = "Claude Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
    return [
        {"id": PREFIX + m, "label": m, "agent": "claude-sdk", "group": group, "default": m == default}
        for m in ordered
    ]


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


def _clean_citation_url(url: str) -> str:
    url = (url or "").strip()
    if "?utm_source=openai" in url:
        url = url.replace("?utm_source=openai", "")
    elif "&utm_source=openai" in url:
        url = url.replace("&utm_source=openai", "")
    return url


def _search_via_responses(base: str, token: str, query: str, model: str) -> tuple[str, list[tuple[str, str]]]:
    payload = {
        "model": model,
        "tools": [{"type": "web_search"}],
        "tool_choice": {"type": "web_search"},
        "input": (
            f"Search the web for: {query}\n"
            "Provide concise, accurate, up-to-date findings with exact dates, key facts, and source URLs. "
            "Do not fabricate facts or links."
        ),
    }
    req = urllib.request.Request(
        base + "/v1/responses",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=35) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))

    texts: list[str] = []
    citations: list[tuple[str, str]] = []
    seen_urls: set[str] = set()
    for item in data.get("output") or []:
        if not isinstance(item, dict) or item.get("type") != "message":
            continue
        for part in item.get("content") or []:
            if not isinstance(part, dict):
                continue
            txt = (part.get("text") or "").strip()
            if txt:
                texts.append(txt)
            for ann in part.get("annotations") or []:
                if isinstance(ann, dict) and ann.get("type") == "url_citation":
                    u = _clean_citation_url(ann.get("url") or "")
                    t = (ann.get("title") or u).strip()
                    if u and u not in seen_urls:
                        seen_urls.add(u)
                        citations.append((t, u))
    return "\n\n".join(texts).strip(), citations


def _search_via_gemini(base: str, token: str, query: str, model: str) -> tuple[str, list[tuple[str, str]]]:
    payload = {
        "contents": [{
            "role": "user",
            "parts": [{
                "text": (
                    f"Search the web for: {query}\n"
                    "Provide concise, accurate, up-to-date findings with exact dates, key facts, and source URLs. "
                    "Do not fabricate facts or links."
                )
            }],
        }],
        "tools": [{"google_search": {}}],
    }
    req = urllib.request.Request(
        f"{base}/v1/models/{model}:generateContent",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "x-goog-api-key": token,
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=35) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))

    texts: list[str] = []
    citations: list[tuple[str, str]] = []
    seen_urls: set[str] = set()
    for cand in (data.get("candidates") or [])[:1]:
        if not isinstance(cand, dict):
            continue
        for part in (cand.get("content") or {}).get("parts") or []:
            if isinstance(part, dict) and part.get("text"):
                txt = re.sub(r"<a2ui-json>.*?</a2ui-json>", "", str(part["text"]), flags=re.S).strip()
                if txt:
                    texts.append(txt)
        gm = cand.get("groundingMetadata") or {}
        for ch in gm.get("groundingChunks") or []:
            web = ch.get("web") if isinstance(ch, dict) else None
            if isinstance(web, dict):
                u = _clean_citation_url(web.get("uri") or "")
                t = (web.get("title") or u).strip()
                if u and u not in seen_urls:
                    seen_urls.add(u)
                    citations.append((t, u))
    return "\n\n".join(texts).strip(), citations


def modelflare_web_search(query: str) -> str:
    """复用 Modelflare API 执行真实联网搜索：主通道 OpenAI Responses web_search，回退 Gemini google_search。"""
    q = (query or "").strip()
    if not q:
        return "搜索关键词不能为空。"
    base = (os.getenv("ANTHROPIC_BASE_URL") or "https://modelflare.dev").rstrip("/")
    token = os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
    if not token:
        return "联网搜索未配置上游密钥（ANTHROPIC_AUTH_TOKEN）。"

    errors: list[str] = []
    providers = [
        (f"responses/{SEARCH_MODEL}", lambda: _search_via_responses(base, token, q, SEARCH_MODEL)),
        (f"gemini/{SEARCH_FALLBACK_MODEL}", lambda: _search_via_gemini(base, token, q, SEARCH_FALLBACK_MODEL)),
    ]
    for name, fn in providers:
        try:
            summary, citations = fn()
            if summary or citations:
                lines = [f"[联网搜索结果 · {name}]"]
                if summary:
                    lines.append(summary)
                if citations:
                    lines.append("\n来源链接：")
                    for title, url in citations[:10]:
                        lines.append(f"- {title}: {url}")
                return "\n".join(lines)
            errors.append(f"{name}: 返回为空")
        except Exception as e:
            errors.append(f"{name}: {type(e).__name__}: {short(str(e), 120)}")
    return "联网搜索失败（" + "；".join(errors) + "）"


@dataclass
class _TaskState:
    task_id: str
    inp: AgentInput
    snapshot: AgentSnapshot
    client: ClaudeSDKClient | None = None
    runner: asyncio.Task | None = None
    session_id: str | None = None
    stop_requested: bool = False
    auto_release: bool = False
    step_index: dict[str, int] = field(default_factory=dict)
    texts: list[str] = field(default_factory=list)
    pending_texts: list[str] = field(default_factory=list)
    trace_seq: int = 0


class ClaudeSDKAgent(AgentEngine):
    id = "claude-sdk"

    def __init__(self, inspector=None):
        self.inspector = inspector
        self._lock = threading.RLock()
        self._tasks: dict[str, _TaskState] = {}

    def model_choices(self, tools_mode: str = "full") -> list[dict]:
        return model_choices()

    def handles(self, model: str, tools_mode: str = "full") -> bool:
        return True

    @staticmethod
    def upstream_model(model: str):
        if model.startswith(PREFIX) and len(model) > len(PREFIX):
            return model[len(PREFIX):]
        return claude_model()

    # ---- 极简对外三方法：submit / query / stop ----

    async def submit(self, inp: AgentInput) -> str:
        sem = get_global_semaphore()
        task_id = "t_" + uuid.uuid4().hex[:16]
        queued = sem.locked()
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
            runner.cancel()

    async def steer(self, task_id: str, text: str, files: list[InputFile] | None = None) -> bool:
        with self._lock:
            rec = self._tasks.get(task_id)
            if not rec or rec.snapshot.is_terminal or rec.stop_requested:
                return False
            client = rec.client
            sid = rec.session_id or "default"
        if client is None:
            return False

        parts: list[str] = []
        if files:
            lines = ["[中途补充的文件（均已保存在工作区 inbox）]"]
            for f in files:
                dim = ""
                if f.meta.get("width") and f.meta.get("height"):
                    dim = f", {f.meta['width']}x{f.meta['height']}"
                lines.append(f"- {f.name} ({f.mime}, {fmt_size(f.size)}{dim}) -> 路径: {f.path}")
            parts.append("\n".join(lines))
        cleaned = (text or "").strip()
        if cleaned:
            parts.append(cleaned)
        elif files:
            parts.append("请一并查看并处理上述文件。")
        prompt = "\n\n".join(parts).strip()
        if not prompt:
            return False

        try:
            await asyncio.wait_for(client.query(prompt, session_id=sid), 10)
        except Exception as e:
            print(f"[claude-sdk] steer query 失败：{type(e).__name__}: {short(str(e), 160)}", flush=True)
            return False

        preview = short(cleaned or (files[0].name if files else "补充消息"), 80)
        def _note(r: _TaskState):
            r.trace_seq += 1
            r.snapshot.trace.append({"id": f"n_{r.trace_seq}", "kind": "note", "text": f"已中途加入：{preview}"})
            r.snapshot.progress = "已收到补充，继续处理…"
        self._mutate(rec, _note)
        return True

    def release(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.get(task_id)
            if not rec:
                return
            if rec.snapshot.is_terminal:
                self._tasks.pop(task_id, None)
            else:
                rec.auto_release = True

    def _maybe_auto_release(self, rec: _TaskState):
        with self._lock:
            if rec.auto_release and rec.snapshot.is_terminal:
                self._tasks.pop(rec.task_id, None)

    # ---- 内部快照更新工具 ----

    def _mutate(self, rec: _TaskState, fn):
        with self._lock:
            fn(rec)
            rec.snapshot.rev += 1

    def _append_thinking_unlocked(self, r: _TaskState, text: str):
        cleaned = clean_thinking_text(text)
        if not cleaned:
            return
        if r.snapshot.trace and r.snapshot.trace[-1].get("kind") == "thinking":
            r.snapshot.trace[-1]["text"] += "\n\n" + cleaned
        else:
            r.trace_seq += 1
            r.snapshot.trace.append({"id": f"k{r.trace_seq}", "kind": "thinking", "text": cleaned})

    def _flush_pending_texts_unlocked(self, r: _TaskState):
        if not r.pending_texts:
            return
        for t in r.pending_texts:
            self._append_thinking_unlocked(r, t)
        r.pending_texts.clear()

    def _add_thinking(self, rec: _TaskState, text: str):
        cleaned = clean_thinking_text(text)
        if not cleaned:
            return
        def _op(r: _TaskState):
            self._append_thinking_unlocked(r, cleaned)
            r.snapshot.progress = "正在思考…"
        self._mutate(rec, _op)

    def _add_step(self, rec: _TaskState, step_id: str, name: str, detail: str, inp_str: str, sub: bool, parent_id: str | None = None):
        norm_name = normalize_tool_name(name)
        def _op(r: _TaskState):
            if not sub:
                self._flush_pending_texts_unlocked(r)
            r.trace_seq += 1
            sid = step_id or f"s{r.trace_seq}"
            entry = {
                "id": sid,
                "kind": "step",
                "name": norm_name,
                "detail": detail or "",
                "input": inp_str or "",
                "sub": bool(sub),
                "result": None,
                "failed": False,
                "running": True,
            }
            if parent_id:
                entry["parent_id"] = str(parent_id)
            r.step_index[sid] = len(r.snapshot.trace)
            r.snapshot.trace.append(entry)
            lbl = tool_label(norm_name)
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

    def _partial_text(self, rec: _TaskState) -> str:
        with self._lock:
            return "\n\n".join(t.strip() for t in rec.texts if t.strip()).strip()

    # ---- Claude SDK 环境与 MCP 工具 ----

    def _env(self, app_model: str, effort_override: str = ""):
        # 关闭 Anthropic 专有的延迟工具加载（ToolSearch / tool_reference），
        # 让内置 xuyu 工具与用户自定义 MCP 完整声明给所有模型（含 GPT/Gemini 等中转模型），
        # 避免非 Claude 模型反复调 ToolSearch 却拿不到 schema、白耗轮次与费用。
        env = {"ENABLE_TOOL_SEARCH": "false"}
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
        return build_claude_xuyu_tools(self, rec, modelflare_web_search)

    def _append_prompt(self, rec: _TaskState, skipped_mcp_notes: list[str] | None = None) -> str:
        others = (
            self.inspector.describe_tasks(user_id=rec.inp.user_id, current_task=rec.task_id, brief=True)
            if self.inspector
            else ""
        )
        return build_system_instructions(
            rec.inp,
            engine_kind="claude",
            others_brief=others,
            skipped_mcp_notes=skipped_mcp_notes,
        )

    def _build_prompt(self, inp: AgentInput, has_session: bool) -> str:
        parts = []
        if has_session:
            missed = format_missed_history(inp.history, inp.prior_state.get("synced_ord"))
            if missed:
                parts.append(missed)
        if inp.artifact_updates:
            lines = ["[交互式 Artifact 的最新状态（已同步到服务器）]"]
            for u in inp.artifact_updates:
                st_str = json.dumps(u.get("state") or {}, ensure_ascii=False)
                if len(st_str) > 3000:
                    st_str = st_str[:3000] + "…"
                fp = f", file={u['file_path']}" if u.get("file_path") else ""
                sc = u.get("scope") or "session"
                lines.append(
                    f"- 「{u.get('title') or u.get('id')}」(id={u.get('id')}, scope={sc}, kind={u.get('kind')}, "
                    f"status={u.get('status')}, rev={u.get('state_rev')}{fp}): {st_str}"
                )
            parts.append("\n".join(lines))

        if inp.files:
            lines = ["[本轮用户附带的文件（均已保存在工作区 inbox）]"]
            for f in inp.files:
                dim = ""
                if f.meta.get("width") and f.meta.get("height"):
                    dim = f", {f.meta['width']}x{f.meta['height']}"
                lines.append(f"- {f.name} ({f.mime}, {fmt_size(f.size)}{dim}) -> 路径: {f.path}")
            if inp.tools_mode == "safe":
                lines.append("请使用 mcp__xuyu__read_workspace_file 读取上述文件并处理。")
            elif inp.execution_mode == "local":
                lines.append("当前为本地电脑模式（云端宿主 Read/Bash 已屏蔽），请使用 mcp__xuyu__read_workspace_file 读取上述云端附件。")
            else:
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

    def _build_options(self, rec: _TaskState, sid: str | None, env: dict, err_tail: list[str]) -> ClaudeAgentOptions:
        inp = rec.inp
        is_safe = (inp.tools_mode == "safe")
        is_local = (not is_safe) and (inp.execution_mode == "local")
        cwd = inp.cwd or WORKDIR
        os.makedirs(cwd, exist_ok=True)
        servers: dict[str, Any] = {"xuyu": self._tools(rec)}
        skipped_notes: list[str] = []
        if inp.custom_mcp_servers:
            for name, cfg in inp.custom_mcp_servers.items():
                if not name or name == "xuyu" or not isinstance(cfg, dict):
                    continue
                t = cfg.get("type")
                if is_safe and t == "stdio":
                    continue
                if t in ("http", "sse"):
                    ok_url, url_err = validate_url_target(str(cfg.get("url") or ""), allow_private=(not is_safe))
                    if not ok_url:
                        skipped_notes.append(f"自定义 MCP「{name}」地址被安全策略拦截（已跳过）：{url_err}")
                        continue
                servers[name] = cfg
        disallowed = (
            SAFE_DISALLOWED_TOOLS
            if is_safe
            else (LOCAL_HOST_DISALLOWED_TOOLS if is_local else ["WebSearch", "AskUserQuestion"])
        )
        kwargs = dict(
            cwd=cwd,
            permission_mode="bypassPermissions",
            disallowed_tools=disallowed,
            include_partial_messages=bool(inp.voice_mode),
            resume=sid,
            system_prompt={"type": "preset", "preset": "claude_code", "append": self._append_prompt(rec, skipped_mcp_notes=skipped_notes)},
            mcp_servers=servers,
            setting_sources=[] if is_safe else ["user", "project", "local"],
            strict_mcp_config=True,
            env=env,
            stderr=lambda line: (err_tail.append(line), len(err_tail) > 30 and err_tail.pop(0)),
        )
        if is_safe:
            kwargs["tools"] = ["WebFetch"]
        return ClaudeAgentOptions(**kwargs)

    # ---- 执行主循环（含 resume 失效自动降级重建会话） ----

    async def _run(self, rec: _TaskState):
        sem = get_global_semaphore()
        inp = rec.inp
        sid = inp.prior_state.get("session_id")
        env, model = self._env(inp.model, inp.effort)

        try:
            async with sem:
                if rec.stop_requested:
                    self._finalize(rec, "stopped", "", None, {})
                    return
                def _mark_start(r: _TaskState):
                    r.snapshot.status = "running"
                    r.snapshot.progress = "正在思考…"
                    r.snapshot.started_at = time.time()
                self._mutate(rec, _mark_start)

                attempts = [sid, None] if sid else [None]
                for attempt_idx, cur_sid in enumerate(attempts):
                    err_tail: list[str] = []
                    prompt = self._build_prompt(inp, has_session=bool(cur_sid))
                    options = self._build_options(rec, cur_sid, env, err_tail)
                    client = ClaudeSDKClient(options)
                    with self._lock:
                        rec.client = client
                    try:
                        await client.connect()
                        await client.query(prompt)
                        retry_fresh = await asyncio.wait_for(
                            self._consume(rec, client, model, can_fallback=(cur_sid is not None and attempt_idx == 0)),
                            MAX_RUNTIME,
                        )
                        if retry_fresh and not rec.stop_requested:
                            print(f"[claude-sdk] session {cur_sid} 无法续接，自动基于历史上下文重建会话", flush=True)
                            self._reset_for_retry(rec)
                            continue
                        return
                    except asyncio.CancelledError:
                        raise
                    except asyncio.TimeoutError:
                        raise
                    except Exception as e:
                        # 如果是旧 session_id 丢失导致的首次失败，且尚未产生内容，自动降级重建
                        if cur_sid is not None and attempt_idx == 0 and not rec.stop_requested and not rec.snapshot.trace and not rec.texts:
                            print(f"[claude-sdk] resume {cur_sid} 异常（{type(e).__name__}: {short(str(e), 120)}），自动降级新建会话", flush=True)
                            self._reset_for_retry(rec)
                            continue
                        print(traceback.format_exc(), flush=True)
                        tail = " ".join(err_tail[-3:]).strip()
                        msg = (str(e) or type(e).__name__) + (f"（{short(tail, 300)}）" if tail else "")
                        if rec.stop_requested:
                            self._finalize(rec, "stopped", self._partial_text(rec), None, {})
                        else:
                            self._finalize(rec, "error", self._partial_text(rec), msg, {})
                        return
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
        finally:
            self._maybe_auto_release(rec)

    def _reset_for_retry(self, rec: _TaskState):
        def _op(r: _TaskState):
            r.snapshot.trace.clear()
            r.snapshot.artifacts.clear()
            r.snapshot.cards.clear()
            r.snapshot.progress = "正在重建会话上下文…"
            r.texts.clear()
            r.pending_texts.clear()
            r.step_index.clear()
            r.snapshot.stream_text = ""
            r.trace_seq = 0
            r.session_id = None
        self._mutate(rec, _op)

    async def _consume(self, rec: _TaskState, client: ClaudeSDKClient, model: str | None, can_fallback: bool = False) -> bool:
        """返回 True 表示需要自动降级去掉 resume 重试。"""
        result = None
        async for msg in client.receive_response():
            if StreamEvent is not None and isinstance(msg, StreamEvent):
                if not getattr(msg, "parent_tool_use_id", None):
                    ev = getattr(msg, "event", None)
                    if isinstance(ev, dict):
                        ev_type = ev.get("type")
                        if ev_type == "content_block_start" and (ev.get("content_block") or {}).get("type") == "text":
                            def _sep_stream(r: _TaskState):
                                if r.snapshot.stream_text and not r.snapshot.stream_text.endswith("\n"):
                                    r.snapshot.stream_text += "\n"
                            self._mutate(rec, _sep_stream)
                        elif ev_type == "content_block_delta":
                            d = ev.get("delta") or {}
                            if isinstance(d, dict) and d.get("type") == "text_delta" and d.get("text"):
                                delta_txt = str(d["text"])
                                def _append_stream(r: _TaskState, dt: str = delta_txt):
                                    r.snapshot.stream_text += dt
                                    r.snapshot.progress = "正在输出回复…"
                                self._mutate(rec, _append_stream)
                continue
            if isinstance(msg, SystemMessage):
                if msg.subtype == "init":
                    sid = msg.data.get("session_id")
                    if sid:
                        def _save_sid(r: _TaskState):
                            r.session_id = sid
                            r.snapshot.state_update = {**r.inp.prior_state, "session_id": sid}
                        self._mutate(rec, _save_sid)
            elif isinstance(msg, AssistantMessage):
                sub = bool(msg.parent_tool_use_id)
                has_tool_use = any(isinstance(x, ToolUseBlock) for x in msg.content)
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
                            parent_id=msg.parent_tool_use_id,
                        )
                    elif sub:
                        continue
                    elif isinstance(b, ThinkingBlock) and b.thinking.strip():
                        self._add_thinking(rec, b.thinking)
                    elif isinstance(b, TextBlock) and b.text.strip():
                        def _add_txt(r: _TaskState, txt: str = b.text, with_tool: bool = has_tool_use):
                            r.texts.append(txt)
                            if with_tool:
                                self._append_thinking_unlocked(r, txt)
                                r.snapshot.progress = "正在思考…"
                            else:
                                r.pending_texts.append(txt)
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
            if can_fallback and not rec.stop_requested and not rec.snapshot.trace and not rec.texts:
                return True
            status = "stopped" if rec.stop_requested else "error"
            err = None if rec.stop_requested else "智能体没有返回结果就结束了"
            self._finalize(rec, status, self._partial_text(rec), err, {})
            return False

        usage_obj = getattr(result, "usage", None)
        def _uval(key: str) -> int:
            if usage_obj is None:
                return 0
            if isinstance(usage_obj, dict):
                return max(0, int(usage_obj.get(key) or 0))
            return max(0, int(getattr(usage_obj, key, 0) or 0))

        in_tok = _uval("input_tokens")
        cache_read = _uval("cache_read_input_tokens")
        cache_write = _uval("cache_creation_input_tokens")
        out_tok = _uval("output_tokens")
        sdk_cost = float(result.total_cost_usd or 0.0)
        has_tokens = bool(in_tok or cache_read or cache_write or out_tok)
        avg_ctx = (in_tok + cache_read + cache_write) // max(1, int(result.num_turns or 1))
        pricing_provider = ""
        if has_tokens and is_modelflare_upstream():
            cost_usd = estimate_cost_usd(
                model or "",
                input_tokens=in_tok,
                cached_input_tokens=cache_read,
                cache_write_tokens=cache_write,
                output_tokens=out_tok,
                cached_included_in_input=False,
                context_tokens=avg_ctx,
            )
            cost_estimated = True
            pricing_provider = "modelflare-v2"
        elif sdk_cost > 0.0:
            cost_usd = round(sdk_cost, 6)
            cost_estimated = False
        elif has_tokens:
            cost_usd = estimate_cost_usd(
                model or "",
                input_tokens=in_tok,
                cached_input_tokens=cache_read,
                cache_write_tokens=cache_write,
                output_tokens=out_tok,
                cached_included_in_input=False,
                context_tokens=avg_ctx,
            )
            cost_estimated = True
        else:
            cost_usd = 0.0
            cost_estimated = False

        stats = {
            "duration_ms": int(result.duration_ms or 0),
            "turns": int(result.num_turns or 0),
            "input_tokens": in_tok + cache_read + cache_write,
            "cached_input_tokens": cache_read,
            "output_tokens": out_tok,
            "cost_usd": cost_usd,
            "cost_estimated": cost_estimated,
            "pricing_provider": pricing_provider,
            "model": model or "",
        }
        aborted = rec.stop_requested or (result.terminal_reason or "").startswith("aborted")
        if aborted:
            self._finalize(rec, "stopped", self._partial_text(rec), None, stats)
            return False
        if result.is_error:
            err = result.result or "；".join(result.errors or []) or f"出错了（{result.subtype}）"
            if (
                can_fallback
                and int(result.num_turns or 0) == 0
                and not rec.texts
                and re.search(r"no conversation|session|not found|resume", err, re.I)
            ):
                return True
            self._finalize(rec, "error", self._partial_text(rec), short(err, 500), stats)
            return False
        final_text = (result.result or self._partial_text(rec)).strip()
        def _flush_leftovers(r: _TaskState):
            if r.pending_texts:
                for t in r.pending_texts:
                    if t.strip() and t.strip() != final_text:
                        self._append_thinking_unlocked(r, t)
                r.pending_texts.clear()
        self._mutate(rec, _flush_leftovers)
        self._finalize(rec, "done", final_text, None, stats)
        return False

    def _finalize(self, rec: _TaskState, status: str, content: str, error: str | None, stats: dict):
        def _op(r: _TaskState):
            for it in r.snapshot.trace:
                if it.get("kind") == "step" and it.get("running"):
                    it["running"] = False
            sid = r.session_id or (r.snapshot.state_update or {}).get("session_id") or r.inp.prior_state.get("session_id")
            if sid and r.inp.asst_ord and (status == "done" or (status == "stopped" and content)):
                base = dict(r.snapshot.state_update or r.inp.prior_state or {})
                base["session_id"] = sid
                base["synced_ord"] = r.inp.asst_ord
                r.snapshot.state_update = base
            r.snapshot.status = status
            r.snapshot.content = content
            if content and not r.snapshot.stream_text.strip():
                r.snapshot.stream_text = content
            r.snapshot.error = error
            r.snapshot.stats = stats
            r.snapshot.progress = ""
            r.snapshot.finished_at = time.time()
        self._mutate(rec, _op)
