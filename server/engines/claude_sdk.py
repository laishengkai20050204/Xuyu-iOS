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
import base64
import json
import mimetypes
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
    build_ask_user_card,
    build_emit_artifact_ref,
    build_system_instructions,
    fmt_size,
    format_missed_history,
    get_global_semaphore,
    is_within_dir,
    read_artifact_state_text,
    read_memory_text,
    short,
    upstream_models,
    validate_url_target,
    write_memory_text,
)
from .live_doc import build_live_doc_card
from .sdui import build_sdui_card
from .skills import delete_user_skill, load_skill_text, save_user_skill

SAFE_DISALLOWED_TOOLS = [
    "WebSearch", "AskUserQuestion", "Bash", "BashOutput", "KillShell",
    "Read", "Write", "Edit", "MultiEdit",
    "NotebookRead", "NotebookEdit",
    "Grep", "Glob", "Task", "Agent", "TodoWrite", "Skill",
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

    def _add_step(self, rec: _TaskState, step_id: str, name: str, detail: str, inp_str: str, sub: bool, parent_id: str | None = None):
        norm_name = normalize_tool_name(name)
        def _op(r: _TaskState):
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
        inspector = self.inspector
        inp = rec.inp
        is_safe = (inp.tools_mode == "safe")

        @tool(
            "web_search",
            "联网搜索实时信息、新闻、文档、价格与最新动态（经 Modelflare 真实搜索引擎执行，返回摘要与来源链接）。"
            "需要查最新信息或你不确定的事实时务必使用本工具；需要看某个网页正文全文时再配合 WebFetch 使用。",
            {"query": str},
        )
        async def web_search(args):
            q = str(args.get("query") or "").strip()
            if not q:
                return {"content": [{"type": "text", "text": "搜索关键词不能为空"}], "is_error": True}
            res = await asyncio.to_thread(modelflare_web_search, q)
            is_err = res.startswith("联网搜索失败") or res.startswith("联网搜索未配置")
            return {"content": [{"type": "text", "text": res}], "is_error": is_err}

        @tool(
            "list_tasks",
            "列出你当前账号下正在进行或排队的任务（包括别的对话里的），以及最近结束的几个。",
            {},
        )
        async def list_tasks(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入任务查询。"}]}
            return {"content": [{"type": "text", "text": inspector.describe_tasks(user_id=inp.user_id, current_task=rec.task_id)}]}

        @tool(
            "task_detail",
            "查看你当前账号下某个对话最近一次任务的详细步骤和结果。conversation 填对话标题里的几个字或对话 ID。",
            {"conversation": str},
        )
        async def task_detail(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入任务查询。"}]}
            return {"content": [{"type": "text", "text": inspector.task_detail(user_id=inp.user_id, key=str(args.get("conversation", "")))}]}

        cur_conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""

        @tool(
            "search_conversations",
            "按关键词搜索当前账号下其他历史对话的标题与消息内容（支持空格分隔多词），返回命中的对话 ID、时间与上下文片段。",
            {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "搜索关键词（支持空格分隔多个词）"},
                    "limit": {"type": "integer", "description": "返回对话条数上限，默认 8，最大 15"},
                },
                "required": ["query"],
            },
        )
        async def search_conversations(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入历史对话查询。"}]}
            q = str(args.get("query") or "").strip()
            lim = args.get("limit", 8)
            res = inspector.search_conversations(
                user_id=inp.user_id,
                query=q,
                limit=lim,
                exclude_conv_id=cur_conv_id,
            )
            return {"content": [{"type": "text", "text": res}]}

        @tool(
            "recent_conversations",
            "按最近更新时间倒序列出当前账号下的其他最近历史对话（含标题、conv_id、时间、消息数与摘要）。",
            {
                "type": "object",
                "properties": {
                    "limit": {"type": "integer", "description": "返回对话数量，默认 10，最大 25"},
                },
            },
        )
        async def recent_conversations(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入历史对话查询。"}]}
            lim = args.get("limit", 10)
            res = inspector.recent_conversations(
                user_id=inp.user_id,
                limit=lim,
                exclude_conv_id=cur_conv_id,
            )
            return {"content": [{"type": "text", "text": res}]}

        @tool(
            "read_conversation",
            "分页读取当前账号下指定历史对话的具体消息与产物列表。先用 search_conversations 或 recent_conversations 定位，再用本工具精读上下文。",
            {
                "type": "object",
                "properties": {
                    "conversation": {"type": "string", "description": "目标对话的 conv_id 或标题关键词"},
                    "offset": {"type": "integer", "description": "从第几条消息开始读取（0-based，默认 0）"},
                    "limit": {"type": "integer", "description": "本次读取条数（默认 12，最大 30）"},
                    "from_end": {"type": "boolean", "description": "设为 true 时直接读取该对话最后 limit 条消息"},
                },
                "required": ["conversation"],
            },
        )
        async def read_conversation(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入历史对话查询。"}]}
            res = inspector.read_conversation(
                user_id=inp.user_id,
                conversation=str(args.get("conversation") or ""),
                offset=args.get("offset", 0),
                limit=args.get("limit", 12),
                from_end=bool(args.get("from_end", False)),
            )
            return {"content": [{"type": "text", "text": res}]}

        @tool(
            "emit_artifact",
            "向用户的 iPhone 手机端直接交付一个文件产物（图片、图表 PNG/JPG、SVG、Excel、PDF、Word、单文件交互式 HTML、音视频、压缩包等）。"
            "注意：HTML 与 SVG 工件必须同时完整支持浅色与深色双主题（跟随软件外观自动切换，禁止写死纯白背景或单主题文字色）。"
            "file_path 填文件绝对路径或工作区相对路径；title 填简短中文标题；"
            "kind 可留空自动识别（image/svg/html/pdf/audio/video/file）；"
            "mode 可留空（html 默认 synced 双向状态同步；需要用户操作后点提交唤醒下一轮可填 prompt）；"
            "scope 填 session（默认，随当前对话存在）或 account（常驻账号工作台，脱离会话独立存在、删对话不丢，适合长期工具/追踪面板/常驻计算器）；"
            "artifact_id 可留空；若要原地升级已有账号工件的界面并保留其历史 state 数据，填该账号工件的 ID；"
            "description 选填，工作台卡片的一句话简介。",
            {"file_path": str, "title": str, "kind": str, "mode": str, "scope": str, "artifact_id": str, "description": str},
        )
        async def emit_artifact(args):
            ref, msg = build_emit_artifact_ref(
                inp,
                file_path=str(args.get("file_path") or ""),
                title=str(args.get("title") or ""),
                kind=str(args.get("kind") or ""),
                mode=str(args.get("mode") or ""),
                scope=str(args.get("scope") or "session"),
                artifact_id=str(args.get("artifact_id") or ""),
                description=str(args.get("description") or ""),
            )
            if ref is None:
                return {"content": [{"type": "text", "text": msg}], "is_error": True}
            self._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
            return {"content": [{"type": "text", "text": msg}]}

        @tool(
            "emit_ui",
            "向用户的 iPhone 手机端渲染一张极简曜石风格的原生声明式 SDUI 交互界面（自动适配深浅色、零延迟、状态实时同步）。"
            "支持布局：vstack/hstack/grid(columns:2|3)/box(surface:card|subtle|none)/divider；"
            "展示：text(style:title|headline|body|caption|mono,tone)/metric(label,value,delta,tone)/kv(label,value,tone)/badge(text,tone)/progress(label,value:0..1,detail)/chart(kind:line|bar|area,series:[{x,y}])；"
            "交互（用 bind 绑定 state 键）：toggle(style:switch|check,label,default)/choice(options:[纯字符串],multi)/slider(min,max,step,unit)/input(placeholder,multiline)；"
            "动作：button(label,style:primary|secondary|destructive,action:{type:set_state|submit|copy|open_url,...})；"
            "任意节点支持 when:{eq:[k,v]|neq:[k,v]|truthy:k|falsy:k} 实现纯端侧多 Tab/筛选/折叠。"
            "ui_json 示例：{\"state\":{\"tab\":\"概览\"},\"root\":{\"type\":\"vstack\",\"children\":[...]}}；"
            "scope 选填 session（默认）或 account（常驻账号工作台）；artifact_id 选填以原地更新内容并保留状态。",
            {"title": str, "ui_json": str, "description": str, "scope": str, "artifact_id": str},
        )
        async def emit_ui(args):
            card, msg = build_sdui_card(
                title=str(args.get("title") or "界面卡片"),
                ui_json=str(args.get("ui_json") or "{}"),
                description=str(args.get("description") or ""),
                scope=str(args.get("scope") or "session"),
                artifact_id=str(args.get("artifact_id") or ""),
            )
            if card is None:
                return {"content": [{"type": "text", "text": msg}], "is_error": True}
            self._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return {"content": [{"type": "text", "text": msg}]}

        @tool(
            "ask_user",
            "向用户弹出一张原生交互式提问/确认表单卡片（合并提问与确认到 Artifact，代替纯文本追问）。"
            "当你拿不准用户需求（需要选方案、填参数、定偏好）或执行敏感/耗时操作前征求确认时，优先调用此工具。"
            "参数：title 卡片标题；description 简短说明（可为空）；submit_label 提交按钮文案（如「确认并继续」）；"
            "fields_json 为字段数组 JSON 字符串，支持 5 种字段类型：\n"
            "1) single_choice: {\"id\":\"fmt\",\"type\":\"single_choice\",\"label\":\"导出格式\",\"options\":[\"Excel\",\"PDF\"],\"allow_custom\":true,\"default\":\"Excel\",\"required\":true}\n"
            "2) multi_choice: {\"id\":\"charts\",\"type\":\"multi_choice\",\"label\":\"需要哪些图表\",\"options\":[\"折线图\",\"柱状图\",\"饼图\"],\"allow_custom\":false}\n"
            "3) text: {\"id\":\"note\",\"type\":\"text\",\"label\":\"补充要求\",\"placeholder\":\"选填\"}\n"
            "4) toggle: {\"id\":\"overwrite\",\"type\":\"toggle\",\"label\":\"覆盖原文件\",\"default\":false}\n"
            "5) slider: {\"id\":\"days\",\"type\":\"slider\",\"label\":\"统计天数\",\"min\":7,\"max\":90,\"step\":1,\"unit\":\"天\",\"default\":30}\n"
            "调用成功后，请简短说明已提供选项卡片并立刻结束本轮回复，用户提交后系统会自动唤醒并接着本会话继续执行。",
            {"title": str, "description": str, "fields_json": str, "submit_label": str},
        )
        async def ask_user(args):
            card, msg = build_ask_user_card(
                title=str(args.get("title") or "请确认以下信息"),
                fields_json=str(args.get("fields_json") or "[]"),
                description=str(args.get("description") or ""),
                submit_label=str(args.get("submit_label") or "提交并继续"),
            )
            if card is None:
                return {"content": [{"type": "text", "text": msg}], "is_error": True}
            self._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return {"content": [{"type": "text", "text": msg}]}

        @tool(
            "read_artifact_state",
            "读取本对话或当前账号常驻工作台中交互式 Artifact（如待办清单、HTML 交互页、表单）当前的最新状态与文件路径。"
            "artifact_id 填具体 ID，或留空返回当前可用有状态 Artifact 的状态摘要。",
            {"artifact_id": str},
        )
        async def read_artifact_state(args):
            txt, _ = read_artifact_state_text(inp, str(args.get("artifact_id") or ""))
            return {"content": [{"type": "text", "text": txt}]}

        @tool(
            "read_memory",
            "读取当前用户专属的跨对话长期记忆列表（含 id、分类、置顶状态与内容）。",
            {},
        )
        async def read_memory(args):
            if inspector is not None:
                txt, ok = inspector.read_memories(user_id=inp.user_id)
            else:
                txt, ok = read_memory_text(inp.memory_path)
            return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

        @tool(
            "search_memory",
            "按关键词检索当前用户的跨对话长期记忆（用于查找未默认展开的更早记忆）。",
            {
                "type": "object",
                "properties": {
                    "query": {"type": "string"},
                    "category": {"type": "string", "enum": ["profile", "preference", "project", "rule"]},
                },
                "required": ["query"],
            },
        )
        async def search_memory(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入记忆检索服务。"}], "is_error": True}
            txt, ok = inspector.search_memory(
                user_id=inp.user_id,
                query=str(args.get("query") or ""),
                category=str(args.get("category") or ""),
            )
            return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

        @tool(
            "save_memory",
            "保存或更新一条精炼的跨对话长期记忆。category 取值：profile(背景)/preference(偏好)/project(项目)/rule(约定)。更新已有条目时传入 memory_id。切勿保存密码、密钥或 Token。",
            {
                "type": "object",
                "properties": {
                    "content": {"type": "string"},
                    "category": {"type": "string", "enum": ["profile", "preference", "project", "rule"]},
                    "memory_id": {"type": "string"},
                },
                "required": ["content"],
            },
        )
        async def save_memory(args):
            if not inp.memory_enabled:
                return {"content": [{"type": "text", "text": "当前账号已关闭长期记忆功能。"}], "is_error": True}
            if inp.memory_read_only:
                return {"content": [{"type": "text", "text": "临时对话中长期记忆为只读，无法写入。"}], "is_error": True}
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入记忆保存服务。"}], "is_error": True}
            conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
            txt, ok = inspector.save_memory(
                user_id=inp.user_id,
                content=str(args.get("content") or ""),
                category=str(args.get("category") or "profile"),
                memory_id=str(args.get("memory_id") or ""),
                source_conv_id=conv_id,
            )
            return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

        @tool(
            "delete_memory",
            "根据 memory_id 删除一条不再准确或用户要求忘掉的长期记忆。",
            {"memory_id": str},
        )
        async def delete_memory(args):
            if not inp.memory_enabled:
                return {"content": [{"type": "text", "text": "当前账号已关闭长期记忆功能。"}], "is_error": True}
            if inp.memory_read_only:
                return {"content": [{"type": "text", "text": "临时对话中长期记忆为只读，无法删除。"}], "is_error": True}
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入记忆删除服务。"}], "is_error": True}
            txt, ok = inspector.delete_memory(
                user_id=inp.user_id,
                memory_id=str(args.get("memory_id") or ""),
            )
            return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

        @tool(
            "update_memory",
            "兼容旧版：新增一条长期记忆（请优先使用 save_memory / delete_memory 管理单条记忆）。",
            {"content": str, "summary": str},
        )
        async def update_memory(args):
            if not inp.memory_enabled:
                return {"content": [{"type": "text", "text": "当前账号已关闭长期记忆功能。"}], "is_error": True}
            if inp.memory_read_only:
                return {"content": [{"type": "text", "text": "临时对话中长期记忆为只读，无法写入。"}], "is_error": True}
            if inspector is not None:
                conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
                txt, ok = inspector.save_memory(
                    user_id=inp.user_id,
                    content=str(args.get("content") or ""),
                    category="profile",
                    source_conv_id=conv_id,
                )
                return {"content": [{"type": "text", "text": txt}], "is_error": not ok}
            txt, ok = write_memory_text(inp.memory_path, str(args.get("content") or ""))
            return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

        @tool(
            "create_schedule",
            "为当前账号创建一个定时执行或定时提醒任务，到期自动运行智能体并通过 Bark 推送到手机。"
            "schedule_kind 支持 daily/interval/once；time_spec 支持 HH:MM、30m/2h、+30m/+2h 或 YYYY-MM-DD HH:MM。",
            {
                "type": "object",
                "properties": {
                    "name": {"type": "string"},
                    "prompt": {"type": "string"},
                    "schedule_kind": {"type": "string", "enum": ["daily", "interval", "once"]},
                    "time_spec": {"type": "string"},
                },
                "required": ["name", "prompt", "schedule_kind", "time_spec"],
            },
        )
        async def create_schedule(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入定时任务服务。"}]}
            conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
            res = inspector.create_schedule(
                user_id=inp.user_id,
                name=str(args.get("name") or ""),
                prompt=str(args.get("prompt") or ""),
                schedule_kind=str(args.get("schedule_kind") or "daily"),
                time_spec=str(args.get("time_spec") or ""),
                model=inp.model,
                target_conv_id=conv_id,
            )
            return {"content": [{"type": "text", "text": res}]}

        @tool("list_schedules", "列出当前账号下所有的定时任务及下次执行时间。", {})
        async def list_schedules(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入定时任务服务。"}]}
            return {"content": [{"type": "text", "text": inspector.list_schedules(user_id=inp.user_id)}]}

        @tool(
            "delete_schedule",
            "按 schedule_id 删除或取消一个定时任务。",
            {"schedule_id": str},
        )
        async def delete_schedule(args):
            if inspector is None:
                return {"content": [{"type": "text", "text": "当前未接入定时任务服务。"}]}
            res = inspector.delete_schedule(user_id=inp.user_id, schedule_id=str(args.get("schedule_id") or ""))
            return {"content": [{"type": "text", "text": res}]}

        @tool(
            "emit_doc",
            "向用户的 iPhone 手机端交付一篇絮语原生活文档（Xuyu Docs）：支持纸张感阅读、轻点任意段落留批注或轻编辑、"
            "一键唤醒你按 artifact_id 原地修订升级（v1→v2），并支持右上角一键导出精美中文 Word(.docx) / PDF / Markdown。"
            "凡是起草或迭代方案、文章、论文草稿、报告、纪要或长篇文档时优先调用此工具。"
            "参数：title（标题）、markdown（完整 Markdown 正文）、description（选填摘要或修订说明）、"
            "scope（session 默认或 account 常驻工作台）、artifact_id（修订已有活文档时填原 ID 实现原地升级）。",
            {"title": str, "markdown": str, "description": str, "scope": str, "artifact_id": str},
        )
        async def emit_doc(args):
            card, msg = build_live_doc_card(
                title=str(args.get("title") or "未命名文档"),
                markdown=str(args.get("markdown") or ""),
                description=str(args.get("description") or ""),
                scope=str(args.get("scope") or "session"),
                artifact_id=str(args.get("artifact_id") or ""),
            )
            if card is None:
                return {"content": [{"type": "text", "text": msg}], "is_error": True}
            self._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return {"content": [{"type": "text", "text": msg}]}

        @tool(
            "load_skill",
            "按需加载指定专业技能的完整操作手册（SKILL.md）或该技能目录内的附带参考文件。"
            "仅当任务匹配技能目录中的某项技能时调用，避免日常对话浪费额度；name 传 'list' 可查看全部可用技能；"
            "file 选填，用于读取该技能附带的参考文档/模板。",
            {"name": str, "file": str},
        )
        async def load_skill(args):
            txt, ok = load_skill_text(
                str(args.get("name") or ""),
                file=str(args.get("file") or ""),
                tools_mode=inp.tools_mode,
                user_skills_dir=inp.user_skills_dir,
                disabled_skills=set(inp.disabled_skills or ()),
            )
            return {"content": [{"type": "text", "text": txt}], "is_error": not ok}

        @tool(
            "manage_skill",
            "管理当前用户的可扩展自定义技能（action 取 save / delete / list，写入后下轮立即按需热生效）。"
            "save 需提供 name（小写英文短名）、description（一句话触发说明）、content（完整 Markdown 规范），"
            "可选 aliases（逗号分隔别名）与 requires_full（是否需要宿主机命令行权限，纯流程技能默认 false）。",
            {"action": str, "name": str, "description": str, "content": str, "aliases": str, "requires_full": bool},
        )
        async def manage_skill(args):
            action = str(args.get("action") or "").strip().lower()
            if action == "list":
                txt, ok = load_skill_text(
                    "list",
                    tools_mode=inp.tools_mode,
                    user_skills_dir=inp.user_skills_dir,
                    disabled_skills=set(inp.disabled_skills or ()),
                )
                return {"content": [{"type": "text", "text": txt}], "is_error": not ok}
            if inp.memory_read_only:
                return {"content": [{"type": "text", "text": "临时对话中无法修改自定义技能。"}], "is_error": True}
            if action == "save":
                ok, msg, _ = save_user_skill(
                    inp.user_skills_dir,
                    name=str(args.get("name") or ""),
                    description=str(args.get("description") or ""),
                    content=str(args.get("content") or ""),
                    aliases=str(args.get("aliases") or ""),
                    requires_full=bool(args.get("requires_full", False)),
                )
                return {"content": [{"type": "text", "text": msg}], "is_error": not ok}
            if action == "delete":
                ok, msg = delete_user_skill(inp.user_skills_dir, str(args.get("name") or ""))
                return {"content": [{"type": "text", "text": msg}], "is_error": not ok}
            return {"content": [{"type": "text", "text": "action 必须是 save、delete 或 list。"}], "is_error": True}

        tool_list = [
            web_search,
            search_conversations,
            recent_conversations,
            read_conversation,
            list_tasks,
            task_detail,
            emit_artifact,
            emit_ui,
            emit_doc,
            load_skill,
            manage_skill,
            ask_user,
            read_artifact_state,
            read_memory,
            search_memory,
            save_memory,
            delete_memory,
            update_memory,
            create_schedule,
            list_schedules,
            delete_schedule,
        ]

        if is_safe:
            @tool(
                "read_workspace_file",
                "读取本对话工作区（inbox/outbox）或当前账号常驻工件目录内的文件（支持图片直接查看，文本/HTML/SVG/CSV/JSON/MD/代码直接读取）。"
                "file_path 填文件绝对路径或相对于工作区的路径（如 inbox/xxx.txt）。严格限制在当前用户授权的工作区或账号工件目录内。",
                {"file_path": str},
            )
            async def read_workspace_file(args):
                raw_path = str(args.get("file_path") or "").strip()
                if not raw_path:
                    return {"content": [{"type": "text", "text": "file_path 不能为空"}], "is_error": True}
                candidates = [raw_path] if os.path.isabs(raw_path) else [
                    os.path.join(inp.inbox_dir, raw_path),
                    os.path.join(inp.workspace_dir, raw_path),
                    os.path.join(inp.outbox_dir, raw_path),
                ]
                if not os.path.isabs(raw_path) and inp.account_artifacts_dir:
                    candidates.append(os.path.join(inp.account_artifacts_dir, raw_path))
                resolved = next((p for p in candidates if os.path.isfile(p)), None)
                allowed = bool(resolved) and (
                    is_within_dir(resolved, inp.workspace_dir)
                    or (inp.account_artifacts_dir and is_within_dir(resolved, inp.account_artifacts_dir))
                )
                if not allowed:
                    return {"content": [{"type": "text", "text": f"拒绝读取或找不到工作区文件：{raw_path}"}], "is_error": True}
                size = os.path.getsize(resolved)
                mime = mimetypes.guess_type(resolved)[0] or "application/octet-stream"
                if mime in ("image/png", "image/jpeg", "image/webp", "image/gif"):
                    if size > 10 * 1024 * 1024:
                        return {"content": [{"type": "text", "text": f"图片过大（{fmt_size(size)}），超过 10 MB 预览限制"}], "is_error": True}
                    with open(resolved, "rb") as f:
                        b64 = base64.b64encode(f.read()).decode("ascii")
                    return {"content": [{"type": "image", "data": b64, "mimeType": mime}]}
                try:
                    with open(resolved, "rb") as f:
                        raw = f.read(120000)
                    txt = raw.decode("utf-8", errors="replace")
                    note = f"\n\n…（文件共 {fmt_size(size)}，仅截取前 120 KB）" if size > 120000 else ""
                    return {"content": [{"type": "text", "text": txt + note}]}
                except Exception as e:
                    return {"content": [{"type": "text", "text": f"读取文件失败：{e}"}], "is_error": True}

            @tool(
                "write_outbox_file",
                "在本对话 outbox 目录生成一个文本类交付文件（如单文件交互式 HTML、SVG 矢量图、CSV、Markdown、JSON、代码等）。"
                "写完后再调用 mcp__xuyu__emit_artifact 登记，手机端即可直接预览或下载。filename 填文件名（不含路径）。",
                {"filename": str, "content": str},
            )
            async def write_outbox_file(args):
                raw_name = os.path.basename(str(args.get("filename") or "").replace("\\", "/")).strip()
                raw_name = re.sub(r"[\x00-\x1f<>:\"/\\|?*]+", "_", raw_name).strip(". ")
                if not raw_name:
                    return {"content": [{"type": "text", "text": "filename 不能为空"}], "is_error": True}
                content = str(args.get("content") or "")
                if len(content.encode("utf-8")) > 5 * 1024 * 1024:
                    return {"content": [{"type": "text", "text": "单文件写入不能超过 5 MB"}], "is_error": True}
                os.makedirs(inp.outbox_dir, exist_ok=True)
                target = os.path.join(inp.outbox_dir, raw_name)
                if not is_within_dir(target, inp.outbox_dir):
                    return {"content": [{"type": "text", "text": "非法文件名"}], "is_error": True}
                with open(target, "w", encoding="utf-8") as f:
                    f.write(content)
                return {
                    "content": [{
                        "type": "text",
                        "text": f"已写入 outbox/{raw_name}（{fmt_size(os.path.getsize(target))}），路径：{target}。请调用 mcp__xuyu__emit_artifact 交付给用户。",
                    }]
                }

            tool_list.extend([read_workspace_file, write_outbox_file])

        return create_sdk_mcp_server("xuyu", tools=tool_list)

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
        kwargs = dict(
            cwd=cwd,
            permission_mode="bypassPermissions",
            disallowed_tools=SAFE_DISALLOWED_TOOLS if is_safe else ["WebSearch", "AskUserQuestion"],
            include_partial_messages=False,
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
            r.step_index.clear()
            r.trace_seq = 0
            r.session_id = None
        self._mutate(rec, _op)

    async def _consume(self, rec: _TaskState, client: ClaudeSDKClient, model: str | None, can_fallback: bool = False) -> bool:
        """返回 True 表示需要自动降级去掉 resume 重试。"""
        result = None
        async for msg in client.receive_response():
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
            r.snapshot.error = error
            r.snapshot.stats = stats
            r.snapshot.progress = ""
            r.snapshot.finished_at = time.time()
        self._mutate(rec, _op)
