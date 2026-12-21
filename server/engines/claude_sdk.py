"""Claude Agent SDK 引擎实现（v2.5：多账号独立 cwd + tools_mode 隔离 + resume 失效自动回退）。

核心特性：
- 严格遵循 submit / query / stop 极简内部接口，零回调、零 SQLite/HTTP 依赖；
- 每个用户使用独立 cwd（/var/lib/xuyu/users/{uid}），Claude Code 会话 JSONL 按用户天然分目录隔离；
- 支持 tools_mode 权限档位：
    * full：完整宿主机能力（禁用失效内置 WebSearch，启用 Modelflare web_search + 全套工具）
    * safe：严格禁用 Bash/宿主机读写/宿主机 MCP（cloud-ai）与宿主 settings，仅开放 WebFetch、
            Modelflare web_search、工作区沙盒文件读写（read_workspace_file / write_outbox_file）、
            产物与表单（emit_artifact / emit_card / ask_user）及用户专属 MEMORY.md；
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

from . import AgentEngine, AgentInput, AgentSnapshot, ArtifactRef, is_openai_model

WORKDIR = os.getenv("CLAUDE_WORKDIR") or os.path.expanduser("~")
MAX_CONCURRENT = int(os.getenv("XUYU_CLAUDE_MAX", "2"))
EFFORT = os.getenv("XUYU_CLAUDE_EFFORT", "high")
FORCE_STOP_AFTER = int(os.getenv("XUYU_FORCE_STOP_AFTER", "45"))
MAX_RUNTIME = int(os.getenv("XUYU_MAX_RUNTIME", "7200"))
SEARCH_MODEL = os.getenv("XUYU_SEARCH_MODEL", "gpt-6.2-sol")
SEARCH_FALLBACK_MODEL = os.getenv("XUYU_SEARCH_FALLBACK_MODEL", "gemini-3.5-flash-lite")
HISTORY_CHARS = 60000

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
    "mcp__xuyu__emit_card": "title",
    "mcp__xuyu__ask_user": "title",
    "mcp__xuyu__read_artifact_state": "artifact_id",
    "mcp__xuyu__update_memory": "summary",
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
    "mcp__xuyu__emit_card": "生成卡片",
    "mcp__xuyu__ask_user": "向你提问",
    "mcp__xuyu__read_artifact_state": "读取交互状态",
    "mcp__xuyu__read_memory": "读取记忆",
    "mcp__xuyu__update_memory": "更新记忆",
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


def short(s, n):
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def fmt_size(n: int) -> str:
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KB"
    return f"{n / (1024 * 1024):.1f} MB"


def is_within_dir(path: str, base_dir: str) -> bool:
    if not path or not base_dir:
        return False
    rp = os.path.realpath(path)
    rb = os.path.realpath(base_dir)
    return rp == rb or rp.startswith(rb + os.sep)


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
            runner.cancel()

    def release(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.get(task_id)
            if rec and rec.snapshot.is_terminal:
                self._tasks.pop(task_id, None)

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

    def _add_step(self, rec: _TaskState, step_id: str, name: str, detail: str, inp_str: str, sub: bool):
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
            raw_path = str(args.get("file_path") or "").strip()
            title = str(args.get("title") or "").strip()
            kind = str(args.get("kind") or "").strip().lower()
            mode = str(args.get("mode") or "").strip().lower()
            scope = str(args.get("scope") or "session").strip().lower()
            target_aid = str(args.get("artifact_id") or "").strip()
            description = str(args.get("description") or "").strip()[:120]
            if mode not in ("static", "synced", "prompt"):
                mode = ""
            if scope not in ("session", "account"):
                scope = "account" if target_aid else "session"
            if target_aid:
                scope = "account"
            if not raw_path:
                return {"content": [{"type": "text", "text": "登记产物失败：file_path 不能为空"}], "is_error": True}
            candidates = [raw_path]
            if not os.path.isabs(raw_path):
                candidates = [
                    os.path.join(inp.outbox_dir, raw_path),
                    os.path.join(inp.workspace_dir, raw_path),
                ]
                if not is_safe:
                    candidates.append(os.path.abspath(raw_path))
            resolved = next((p for p in candidates if os.path.isfile(p)), None)
            if not resolved:
                return {"content": [{"type": "text", "text": f"登记产物失败：找不到文件 {raw_path}"}], "is_error": True}
            if is_safe and not is_within_dir(resolved, inp.workspace_dir):
                return {"content": [{"type": "text", "text": "登记产物失败：受限模式下只能交付当前对话工作区内的文件"}], "is_error": True}
            size = os.path.getsize(resolved)
            ref = ArtifactRef(
                path=resolved,
                title=title or os.path.basename(resolved),
                kind=kind or None,
                mode=mode,
                scope=scope,
                artifact_id=target_aid,
                description=description,
            )
            self._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
            scope_note = "已原地升级账号工作台工件（历史状态已保留）" if target_aid else ("已发布到账号工作台（常驻独立保存）" if scope == "account" else "已登记会话产物")
            return {
                "content": [{
                    "type": "text",
                    "text": f"{scope_note}：{ref.title}（{os.path.basename(resolved)}，{fmt_size(size)}）。手机端将在回复中直接展示。",
                }]
            }

        @tool(
            "emit_card",
            "向用户的 iPhone 手机端交付一张原生结构化卡片（用于展示关键指标、键值摘要或可同步勾选的待办清单）。"
            "card_type 取值：metrics / key_value / checklist；title 为卡片标题；"
            "items_json 为 JSON 数组字符串，例如 metrics: [{\"label\":\"总支出\",\"value\":\"¥6420\",\"tone\":\"accent\"}]，"
            "checklist: [{\"label\":\"步骤一\",\"checked\":false,\"detail\":\"说明\"}]（checklist 用户勾选会自动同步到服务器）；"
            "scope 选填 session（默认）或 account（常驻账号工作台，如长期待办清单）；"
            "artifact_id 选填，填已有账号卡片 ID 时原地更新内容。",
            {"card_type": str, "title": str, "items_json": str, "scope": str, "artifact_id": str},
        )
        async def emit_card(args):
            ctype = str(args.get("card_type") or "key_value").strip().lower()
            if ctype not in ("metrics", "key_value", "checklist"):
                ctype = "key_value"
            title = str(args.get("title") or "摘要").strip() or "摘要"
            scope = str(args.get("scope") or "session").strip().lower()
            target_aid = str(args.get("artifact_id") or "").strip()
            if scope not in ("session", "account"):
                scope = "account" if target_aid else "session"
            if target_aid:
                scope = "account"
            raw = str(args.get("items_json") or "[]").strip()
            try:
                items = json.loads(raw)
                if not isinstance(items, list):
                    raise ValueError("items_json 必须是 JSON 数组")
                norm = []
                checked_init = {}
                for it in items[:30]:
                    if not isinstance(it, dict):
                        continue
                    lbl = str(it.get("label") or "")
                    val = str(it.get("value")) if it.get("value") is not None else None
                    det = str(it.get("detail")) if it.get("detail") is not None else None
                    chk = bool(it.get("checked")) if "checked" in it else None
                    norm.append({
                        "label": lbl,
                        "value": val,
                        "detail": det,
                        "tone": str(it.get("tone")) if it.get("tone") is not None else None,
                        "checked": chk,
                    })
                    if ctype == "checklist":
                        item_key = lbl + "|" + (val or "") + "|" + (det or "")
                        checked_init[item_key] = bool(chk)
                mode = "synced" if ctype == "checklist" else "static"
                init_state = {"checked": checked_init} if ctype == "checklist" else {}
                card = {
                    "id": target_aid or ("c_" + uuid.uuid4().hex[:10]),
                    "type": ctype,
                    "mode": mode,
                    "scope": scope,
                    "status": "open",
                    "title": title,
                    "items": norm,
                    "state": init_state,
                    "state_rev": 1,
                }
                self._mutate(rec, lambda r: r.snapshot.cards.append(card))
                note = "已更新账号工作台卡片" if target_aid else ("已发布到账号工作台卡片" if scope == "account" else "已添加卡片")
                return {"content": [{"type": "text", "text": f"{note}「{title}」（id={card['id']}，{len(norm)} 项）。"}]}
            except Exception as e:
                return {"content": [{"type": "text", "text": f"添加卡片失败：{e}"}], "is_error": True}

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
            title = str(args.get("title") or "请确认以下信息").strip() or "请确认以下信息"
            desc = str(args.get("description") or "").strip()
            submit_label = str(args.get("submit_label") or "提交并继续").strip() or "提交并继续"
            raw = str(args.get("fields_json") or "[]").strip()
            try:
                fields = json.loads(raw)
                if not isinstance(fields, list) or not fields:
                    raise ValueError("fields_json 必须是非空 JSON 数组")
                norm_fields = []
                init_state = {}
                for i, f in enumerate(fields[:15]):
                    if not isinstance(f, dict):
                        continue
                    ftype = str(f.get("type") or "single_choice").strip().lower()
                    if ftype not in ("single_choice", "multi_choice", "text", "toggle", "slider"):
                        ftype = "text"
                    fid = str(f.get("id") or f"f{i + 1}").strip() or f"f{i + 1}"
                    label = str(f.get("label") or f"问题 {i + 1}").strip()
                    opts = f.get("options")
                    opts_clean = [str(o) for o in opts if str(o).strip()] if isinstance(opts, list) else []
                    nf = {
                        "id": fid,
                        "type": ftype,
                        "label": label,
                        "options": opts_clean if opts_clean else None,
                        "allow_custom": bool(f.get("allow_custom")) if "allow_custom" in f else False,
                        "placeholder": str(f.get("placeholder")) if f.get("placeholder") is not None else None,
                        "min": float(f["min"]) if f.get("min") is not None else None,
                        "max": float(f["max"]) if f.get("max") is not None else None,
                        "step": float(f["step"]) if f.get("step") is not None else None,
                        "unit": str(f["unit"]) if f.get("unit") is not None else None,
                        "default": f.get("default"),
                        "required": bool(f.get("required")) if "required" in f else (ftype == "single_choice"),
                    }
                    norm_fields.append(nf)
                    if f.get("default") is not None:
                        init_state[fid] = f.get("default")
                if not norm_fields:
                    raise ValueError("没有解析到有效字段")
                card = {
                    "id": "c_" + uuid.uuid4().hex[:10],
                    "type": "form",
                    "mode": "prompt",
                    "status": "open",
                    "title": title,
                    "description": desc,
                    "submit_label": submit_label,
                    "items": [],
                    "fields": norm_fields,
                    "state": init_state,
                    "state_rev": 1,
                }
                self._mutate(rec, lambda r: r.snapshot.cards.append(card))
                return {
                    "content": [{
                        "type": "text",
                        "text": f"已向用户展示交互式提问卡片「{title}」（id={card['id']}，共 {len(norm_fields)} 项）。"
                                "请立刻用一两句话简短收尾并结束本轮，等待用户点选提交后自动续跑。",
                    }]
                }
            except Exception as e:
                return {"content": [{"type": "text", "text": f"创建提问表单失败：{e}"}], "is_error": True}

        @tool(
            "read_artifact_state",
            "读取本对话或当前账号常驻工作台中交互式 Artifact（如待办清单、HTML 交互页、表单）当前的最新状态与文件路径。"
            "artifact_id 填具体 ID，或留空返回当前可用有状态 Artifact 的状态摘要。",
            {"artifact_id": str},
        )
        async def read_artifact_state(args):
            aid = str(args.get("artifact_id") or "").strip()
            if not inp.artifacts_state:
                return {"content": [{"type": "text", "text": "当前还没有已同步的 Artifact 状态。"}]}
            if aid:
                st = inp.artifacts_state.get(aid)
                if not st:
                    return {"content": [{"type": "text", "text": f"未找到 artifact_id={aid} 的状态记录。"}]}
                return {"content": [{"type": "text", "text": json.dumps(st, ensure_ascii=False, indent=2)}]}
            return {"content": [{"type": "text", "text": json.dumps(list(inp.artifacts_state.values()), ensure_ascii=False, indent=2)}]}

        @tool(
            "read_memory",
            "读取当前用户专属的跨对话长期记忆文件 MEMORY.md（记录用户偏好、常用路径与长期项目背景）。",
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
            "更新当前用户专属的跨对话长期记忆 MEMORY.md（全量写入精炼的 Markdown 笔记，建议控制在 6000 字以内）。"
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

        tool_list = [
            web_search,
            search_conversations,
            recent_conversations,
            read_conversation,
            list_tasks,
            task_detail,
            emit_artifact,
            emit_card,
            ask_user,
            read_artifact_state,
            read_memory,
            update_memory,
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

    def _append_prompt(self, rec: _TaskState) -> str:
        inp = rec.inp
        is_safe = (inp.tools_mode == "safe")
        others = self.inspector.describe_tasks(user_id=inp.user_id, current_task=rec.task_id, brief=True) if self.inspector else ""
        dev = (inp.client_device or "").strip().lower()
        if dev == "desktop":
            device_line = (
                "当前用户设备：电脑端（Desktop 宽屏）。回复与 HTML/SVG 工件可充分利用宽屏空间，"
                "适度使用多栏看板、横向对比卡片或宽表格。"
            )
        elif dev == "pad":
            device_line = (
                "当前用户设备：平板端（iPad 中等屏幕）。回复与 HTML/SVG 工件建议使用紧凑两栏或自适应布局，"
                "兼顾触控点击面积与信息密度。"
            )
        else:
            device_line = (
                "当前用户设备：手机端（iPhone 竖屏窄屏）。回复与 HTML/SVG 工件请优先移动端单列紧凑排版，"
                "避免超过 4 列的宽表格与过长单行代码；交互式 HTML 与 SVG 会在消息流中直接内联渲染（也可点击全屏），"
                "请确保在 340px~390px 窄屏宽度下触控顺手、无横向溢出、核心内容首屏可见。"
            )
        lines = [
            "你在「絮语」里和用户对话。絮语是用户自己的跨端个人智能体工作台，回复支持清晰的 Markdown（标题、表格、代码块），直奔重点。",
            device_line,
            f"这是对话「{inp.title}」。",
            f"本对话专属工作区目录：{inp.workspace_dir}",
            f"  - 用户上传的附件存放于：{inp.inbox_dir}",
            f"  - 你生成的交付文件请放到：{inp.outbox_dir}",
        ]
        if is_safe:
            lines.append(
                "当前账号处于安全工作区模式：不能执行宿主机命令或访问工作区以外的系统文件。"
                "读取用户上传的文件请用 mcp__xuyu__read_workspace_file；生成 HTML/SVG/CSV/MD/代码等交付文件请用 mcp__xuyu__write_outbox_file，再用 mcp__xuyu__emit_artifact 交付给用户。"
            )
        else:
            lines.append(f"  - 临时脚本可放 {inp.scratch_dir}")
            lines.append(
                "【完整宿主机权限】你直接运行在用户自己的这台 Ubuntu 服务器上，拥有完整的 Bash、Read、Edit、Write 等本机工具权限。"
                "凡涉及查询本机运行中的进程、systemd 服务、监听端口、日志、项目目录（如 /home/ubuntu、/opt、/var 等）或文件状态的问题，"
                "必须主动调用 Bash / Read 等工具实地检查后再回答，禁止凭空猜测或声称自己“无法查看服务器进程或文件”。"
            )
        lines.extend([
            "双向 Artifact 与交互提问规范：",
            "  - 交付图片、图表、SVG、Excel/PDF/Word/音视频或单文件交互式 HTML 时，先写到 outbox 目录再调用 mcp__xuyu__emit_artifact。",
            "  - 【硬性规则·工件浅色/深色双主题适配】凡是生成 HTML、SVG 或代码块内可视化工件，必须同时完整适配浅色与深色两套模式，严禁写死纯白背景（#fff）或仅在浅色下可见的深色文字/边框！",
            "      * App 渲染工件时会严格跟随软件当前的浅色/深色外观，自动设置 prefers-color-scheme、html[data-theme=\"light\"|\"dark\"]、html.dark、window.xuyu.theme（并支持 window.xuyu.onThemeChange(fn) 实时切换回调）；",
            "      * App 已预注入与絮语暖纸风格一致的 CSS 变量：--xuyu-bg、--xuyu-surface、--xuyu-surface-subtle、--xuyu-ink、--xuyu-secondary-ink、--xuyu-tertiary-ink、--xuyu-border、--xuyu-accent、--xuyu-accent-soft；",
            "      * 编写 HTML/SVG 时必须声明 <meta name=\"color-scheme\" content=\"light dark\">，优先直接使用上述 --xuyu-* CSS 变量，并对自定义配色同时用 @media (prefers-color-scheme: dark) 与 html[data-theme=\"dark\"] 双重覆盖；若使用 Canvas/Chart.js/ECharts 等脚本绘图，必须读取 window.xuyu.theme 并注册 window.xuyu.onThemeChange(theme => ...) 动态重绘。",
            "      * 若 HTML 工件内嵌了 <iframe> 映射外部 Web 应用，请给 iframe 容器设置合理的最小高度（如 min-height: 560px，且在全屏下可占满剩余高度），避免在消息流内联渲染时塌陷到默认 150px。",
            "  - 编写交互式 HTML 页面时，App 会自动注入 window.xuyu 桥接对象，并自动监听页面内带 name/id/data-xuyu-key 的表单控件变更实时同步到服务器：",
            "      * window.xuyu.state：服务器上保存的最新状态对象（页面重开自动恢复并回填表单）；",
            "      * window.xuyu.setState(obj)：自定义状态变更时调用，350ms 防抖静默同步到服务器，下一轮你能直接看到；",
            "      * window.xuyu.submit(payload, summary)：用户点击页面内确认/提交按钮时调用，静默落库并立刻带着最新状态唤醒你继续执行（聊天界面不产生多余气泡）。",
            "  - 遇到核心指标或可勾选待办清单时，调用 mcp__xuyu__emit_card（checklist 的勾选状态会自动实时同步给你）。",
            "  - 【硬性规则·交互式提问】凡是需要向用户澄清需求、收集 2 个及以上偏好/参数、让用户做方案选择，或在执行高危/耗时操作前征求确认时，禁止在回复正文里用纯文本列出 1/2/3 问题让用户打字回答！必须直接调用 mcp__xuyu__ask_user 弹出原生表单卡片（单选/多选/滑块/开关/文本），调用成功后只用一句话简短提示用户在卡片中点选提交，立刻结束本轮回复等待续跑；用户点选提交后你会直接收到最新状态并无缝接话，不要向用户复述原始 JSON。",
            "  - 会话工件 vs 账号工件（scope 解耦）：",
            "      * 默认 scope=\"session\"（随本对话存在、删对话即清理），适合临时分析图表、提问表单（ask_user）、一次性报告；",
            "      * 若用户明确想要一个可反复使用的长期微应用/追踪面板/常驻待办清单，或要求保存到「我的工件」，请设 scope=\"account\"；",
            "      * 若用户要修改/升级某个已有账号工件的界面或功能，请先读取其源码与最新 state，把新版文件写到 outbox 后调用 emit_artifact(..., scope=\"account\", artifact_id=\"原ID\")，系统会自动原地升级界面并 100% 保留用户已保存的状态数据！",
            "  - 如需回查会话工件或账号工件的最新状态与源码路径，可调用 mcp__xuyu__read_artifact_state。",
            "联网检索规范：需要联网搜索实时信息或查证事实时，直接调用 mcp__xuyu__web_search（返回摘要与来源 URL），如需细读某个网页全文再配合 WebFetch 抓取。",
            "跨对话检索规范：当用户提及“之前聊过 / 上次 / 昨天 / 另一个对话里 / 帮我翻一下之前写的…”等历史会话内容时，主动调用 mcp__xuyu__search_conversations（按关键词搜索）或 mcp__xuyu__recent_conversations（按时间回溯），定位到目标 conv_id 后再调用 mcp__xuyu__read_conversation 分页读取具体细节，不要凭空猜测。",
            "想知道有哪些后台任务在跑，用 mcp__xuyu__list_tasks 和 mcp__xuyu__task_detail 查看，不要猜。",
            f"现在是 {time.strftime('%Y-%m-%d %H:%M')}（服务器时间）。",
        ])
        if inp.custom_mcp_servers:
            names = "、".join(sorted(inp.custom_mcp_servers.keys()))
            lines.append(f"【用户已启用的自定义 MCP 服务】{names}（可直接调用这些服务暴露的工具完成任务）。")
        if inp.account_artifacts_catalog:
            cat_lines = ["【当前账号的常驻工作台工件目录（按需用 read_artifact_state 读取最新状态或源码路径）】"]
            for a in inp.account_artifacts_catalog[:40]:
                desc = f" — {a['description']}" if a.get("description") else ""
                cat_lines.append(
                    f"- 「{a.get('title') or a.get('id')}」 id={a['id']} ({a.get('kind')}, v{a.get('content_rev', 1)}, state_rev={a.get('state_rev', 1)}){desc}"
                )
            lines.append("\n".join(cat_lines))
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
        if inp.custom_mcp_servers:
            for name, cfg in inp.custom_mcp_servers.items():
                if not name or name == "xuyu" or not isinstance(cfg, dict):
                    continue
                if is_safe and cfg.get("type") == "stdio":
                    continue
                servers[name] = cfg
        kwargs = dict(
            cwd=cwd,
            permission_mode="bypassPermissions",
            disallowed_tools=SAFE_DISALLOWED_TOOLS if is_safe else ["WebSearch", "AskUserQuestion"],
            include_partial_messages=False,
            resume=sid,
            system_prompt={"type": "preset", "preset": "claude_code", "append": self._append_prompt(rec)},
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
        assert self.sem is not None
        inp = rec.inp
        sid = inp.prior_state.get("session_id")
        env, model = self._env(inp.model, inp.effort)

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

    def _reset_for_retry(self, rec: _TaskState):
        def _op(r: _TaskState):
            r.snapshot.trace.clear()
            r.snapshot.artifacts.clear()
            r.snapshot.cards.clear()
            r.snapshot.progress = "正在重建会话上下文…"
            r.texts.clear()
            r.step_index.clear()
            r.trace_seq = 0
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
            if can_fallback and not rec.stop_requested and not rec.snapshot.trace and not rec.texts:
                return True
            status = "stopped" if rec.stop_requested else "error"
            err = None if rec.stop_requested else "智能体没有返回结果就结束了"
            self._finalize(rec, status, self._partial_text(rec), err, {})
            return False

        stats = {
            "duration_ms": int(result.duration_ms or 0),
            "turns": int(result.num_turns or 0),
            "cost_usd": float(result.total_cost_usd or 0.0),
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
            r.snapshot.status = status
            r.snapshot.content = content
            r.snapshot.error = error
            r.snapshot.stats = stats
            r.snapshot.progress = ""
            r.snapshot.finished_at = time.time()
        self._mutate(rec, _op)
