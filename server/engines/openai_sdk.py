"""OpenAI Agents SDK 引擎（openai-agents + Modelflare Responses API）。

专为 GPT / o 系列模型打造，原生直连 OpenAI Responses API（零 Anthropic 转译损耗），
严格实现 AgentEngine 的极简三方法（submit / query / stop），与 ClaudeSDKAgent 共享
同一套账号隔离、双主题工件规范、跨对话检索、记忆与自定义 MCP 能力。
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
import urllib.error
import urllib.request
import uuid
from contextlib import AsyncExitStack
from dataclasses import dataclass, field
from typing import Any

from agents import (
    Agent,
    ModelSettings,
    OpenAIResponsesModel,
    Runner,
    ToolOutputImage,
    function_tool,
    set_tracing_disabled,
)
from agents.mcp import MCPServerSse, MCPServerStdio, MCPServerStreamableHttp
from openai import AsyncOpenAI
from openai.types.shared import Reasoning

from . import AgentEngine, AgentInput, AgentSnapshot, ArtifactRef, is_openai_model
from .claude_sdk import (
    HISTORY_CHARS,
    MAX_CONCURRENT,
    WORKDIR,
    fmt_size,
    is_within_dir,
    modelflare_web_search,
    short,
    upstream_models,
)

set_tracing_disabled(True)

PREFIX = "openai-agent/"
DEFAULT_EFFORT = os.getenv("XUYU_OPENAI_EFFORT", "medium")
MAX_TURNS = int(os.getenv("XUYU_OPENAI_MAX_TURNS", "28"))

OPENAI_TOOL_LABELS = {
    "bash": "终端",
    "read_file": "读文件",
    "write_file": "写文件",
    "edit_file": "改文件",
    "fetch_url": "打开网页",
    "web_search": "搜索网页",
    "search_conversations": "搜索历史对话",
    "recent_conversations": "查看最近对话",
    "read_conversation": "读取历史对话",
    "list_tasks": "查看任务",
    "task_detail": "任务详情",
    "emit_artifact": "生成产物",
    "emit_card": "生成卡片",
    "ask_user": "向你提问",
    "read_artifact_state": "读取交互状态",
    "read_memory": "读取记忆",
    "update_memory": "更新记忆",
    "read_workspace_file": "读工作区文件",
    "write_outbox_file": "写产物文件",
}

OPENAI_PRIMARY_ARG = {
    "bash": "command",
    "read_file": "file_path",
    "write_file": "file_path",
    "edit_file": "file_path",
    "fetch_url": "url",
    "web_search": "query",
    "search_conversations": "query",
    "recent_conversations": "limit",
    "read_conversation": "conversation",
    "emit_artifact": "title",
    "emit_card": "title",
    "ask_user": "title",
    "read_artifact_state": "artifact_id",
    "update_memory": "summary",
    "read_workspace_file": "file_path",
    "write_outbox_file": "filename",
}


def _tool_label(name: str) -> str:
    n = (name or "").lower()
    if n in OPENAI_TOOL_LABELS:
        return OPENAI_TOOL_LABELS[n]
    return name or "工具"


def _step_detail(name: str, args: dict) -> str:
    if not isinstance(args, dict):
        return ""
    key = OPENAI_PRIMARY_ARG.get(name)
    if key and args.get(key) is not None:
        return short(args[key], 120)
    for k in ("query", "file_path", "path", "url", "command", "title", "conversation"):
        if args.get(k) is not None:
            return short(args[k], 120)
    return ""


def _parse_args_json(raw: Any) -> dict:
    if isinstance(raw, dict):
        return raw
    if not raw:
        return {}
    try:
        obj = json.loads(str(raw))
        return obj if isinstance(obj, dict) else {}
    except Exception:
        return {}


def _fetch_url_text(url: str) -> str:
    u = (url or "").strip()
    if not u.lower().startswith(("http://", "https://")):
        return "URL 必须以 http:// 或 https:// 开头。"
    req = urllib.request.Request(
        u,
        headers={
            "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) XuyuAgent/2.7",
            "Accept": "text/html,application/json,text/plain,*/*",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=18) as resp:
            ctype = resp.headers.get("Content-Type", "")
            raw = resp.read(200_000)
            text = raw.decode("utf-8", errors="replace")
            if "html" in ctype.lower():
                text = re.sub(r"<script[\s\S]*?</script>", " ", text, flags=re.I)
                text = re.sub(r"<style[\s\S]*?</style>", " ", text, flags=re.I)
                text = re.sub(r"<[^>]+>", " ", text)
                text = re.sub(r"\s+", " ", text).strip()
            if len(text) > 20000:
                text = text[:20000] + "\n…（正文已截断）"
            return text or "（页面内容为空）"
    except urllib.error.HTTPError as e:
        return f"抓取网页失败：HTTP {e.code}"
    except Exception as e:
        return f"抓取网页失败：{type(e).__name__}: {e}"


@dataclass
class _OpenAITaskState:
    task_id: str
    inp: AgentInput
    snapshot: AgentSnapshot
    run_task: asyncio.Task | None = None
    stream_result: Any = None
    stop_requested: bool = False
    step_index: dict[str, int] = field(default_factory=dict)
    texts: list[str] = field(default_factory=list)
    trace_seq: int = 0


class OpenAIAgentsEngine(AgentEngine):
    id = "openai-sdk"

    def __init__(self, inspector=None):
        self.inspector = inspector
        self.sem: asyncio.Semaphore | None = None
        self._lock = threading.RLock()
        self._tasks: dict[str, _OpenAITaskState] = {}

    def handles(self, model: str) -> bool:
        if (model or "").startswith(PREFIX):
            return True
        return is_openai_model(model)

    @staticmethod
    def upstream_model(model: str) -> str:
        s = (model or "").strip()
        for pfx in (PREFIX, "claude-agent/"):
            if s.startswith(pfx):
                s = s[len(pfx):]
                break
        return s or "gpt-6.2-sol"

    def model_choices(self) -> list[dict]:
        ids = [m for m in upstream_models() if is_openai_model(m)]
        ids.sort(reverse=True)
        host = (os.getenv("OPENAI_BASE_URL") or os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
        group = "OpenAI Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
        return [
            {"id": PREFIX + m, "label": m, "agent": self.id, "group": group, "default": False}
            for m in ids
        ]

    # ---- 对外标准三方法：submit / query / stop ----

    async def submit(self, inp: AgentInput) -> str:
        if self.sem is None:
            self.sem = asyncio.Semaphore(MAX_CONCURRENT)
        task_id = "o_" + uuid.uuid4().hex[:16]
        queued = self.sem.locked()
        snap = AgentSnapshot(
            task_id=task_id,
            status="queued" if queued else "running",
            rev=1,
            progress="排队中…" if queued else "正在启动…",
            started_at=None if queued else time.time(),
        )
        rec = _OpenAITaskState(task_id=task_id, inp=inp, snapshot=snap)
        with self._lock:
            self._tasks[task_id] = rec
        rec.run_task = asyncio.create_task(self._run(rec))
        return task_id

    def query(self, task_id: str) -> AgentSnapshot | None:
        with self._lock:
            rec = self._tasks.get(task_id)
            return rec.snapshot.clone() if rec else None

    async def stop(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.get(task_id)
            if not rec:
                return
            rec.stop_requested = True
            stream = rec.stream_result
            run_task = rec.run_task
        if stream is not None:
            try:
                stream.cancel(mode="immediate")
            except Exception:
                pass
        if run_task and not run_task.done():
            run_task.cancel()

    def release(self, task_id: str) -> None:
        with self._lock:
            self._tasks.pop(task_id, None)

    # ---- 快照变更工具 ----

    def _mutate(self, rec: _OpenAITaskState, fn):
        with self._lock:
            fn(rec)
            rec.snapshot.rev += 1

    def _append_thinking(self, rec: _OpenAITaskState, text: str):
        t = (text or "").strip()
        if not t:
            return

        def _op(r: _OpenAITaskState):
            r.trace_seq += 1
            r.snapshot.trace.append({"id": f"th_{r.trace_seq}", "kind": "thinking", "text": t})
            r.snapshot.progress = "正在思考…"

        self._mutate(rec, _op)

    def _start_step(self, rec: _OpenAITaskState, call_id: str | None, name: str, args: dict):
        detail = _step_detail(name, args)
        inp_str = json.dumps(args, ensure_ascii=False)[:800] if args else ""

        def _op(r: _OpenAITaskState):
            r.trace_seq += 1
            sid = call_id or f"st_{r.trace_seq}"
            idx = len(r.snapshot.trace)
            r.snapshot.trace.append({
                "id": sid,
                "kind": "step",
                "name": name,
                "detail": detail,
                "input": inp_str,
                "sub": False,
                "result": None,
                "failed": False,
                "running": True,
            })
            if call_id:
                r.step_index[call_id] = idx
            lbl = _tool_label(name)
            r.snapshot.progress = f"正在用 {lbl}" + (f" · {short(detail, 36)}" if detail else "…")

        self._mutate(rec, _op)

    def _finish_step(self, rec: _OpenAITaskState, call_id: str | None, text: str, failed: bool = False):
        def _op(r: _OpenAITaskState):
            idx = r.step_index.get(call_id) if call_id else None
            if idx is None:
                for i in range(len(r.snapshot.trace) - 1, -1, -1):
                    it = r.snapshot.trace[i]
                    if it.get("kind") == "step" and it.get("result") is None:
                        idx = i
                        break
            if idx is not None and 0 <= idx < len(r.snapshot.trace):
                r.snapshot.trace[idx]["result"] = text[:1600]
                r.snapshot.trace[idx]["failed"] = bool(failed)
                r.snapshot.trace[idx]["running"] = False

        self._mutate(rec, _op)

    def _partial_text(self, rec: _OpenAITaskState) -> str:
        with self._lock:
            return "\n\n".join(t.strip() for t in rec.texts if t.strip()).strip()

    # ---- 系统提示词与输入构造 ----

    def _instructions(self, rec: _OpenAITaskState) -> str:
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
                "读取用户上传的文件请用 read_workspace_file；生成 HTML/SVG/CSV/MD/代码等交付文件请用 write_outbox_file，再用 emit_artifact 交付给用户。"
            )
        else:
            lines.append(f"  - 临时脚本可放 {inp.scratch_dir}")
            lines.append(
                "【完整宿主机权限】你直接运行在用户自己的这台 Ubuntu 服务器上，拥有完整的 bash、read_file、write_file、edit_file 等本机工具权限。"
                "凡涉及查询本机运行中的进程、systemd 服务、监听端口、日志、项目目录（如 /home/ubuntu、/opt、/var 等）或文件状态的问题，"
                "必须主动调用 bash / read_file 实地检查后再回答，禁止凭空猜测或声称自己无法查看服务器进程或文件。"
            )
        lines.extend([
            "双向 Artifact 与交互提问规范：",
            "  - 交付图片、图表、SVG、Excel/PDF/Word/音视频或单文件交互式 HTML 时，先写到 outbox 目录再调用 emit_artifact。",
            "  - 【硬性规则·工件浅色/深色双主题适配】凡是生成 HTML、SVG 或代码块内可视化工件，必须同时完整适配浅色与深色两套模式，严禁写死纯白背景（#fff）或仅在浅色下可见的深色文字/边框！",
            "      * App 渲染工件时会严格跟随软件当前的浅色/深色外观，自动设置 prefers-color-scheme、html[data-theme=\"light\"|\"dark\"]、html.dark、window.xuyu.theme（并支持 window.xuyu.onThemeChange(fn) 实时切换回调）；",
            "      * App 已预注入与絮语暖纸风格一致的 CSS 变量：--xuyu-bg、--xuyu-surface、--xuyu-surface-subtle、--xuyu-ink、--xuyu-secondary-ink、--xuyu-tertiary-ink、--xuyu-border、--xuyu-accent、--xuyu-accent-soft；",
            "      * 编写 HTML/SVG 时必须声明 <meta name=\"color-scheme\" content=\"light dark\">，优先直接使用上述 --xuyu-* CSS 变量，并对自定义配色同时用 @media (prefers-color-scheme: dark) 与 html[data-theme=\"dark\"] 双重覆盖；若使用 Canvas/Chart.js/ECharts 等脚本绘图，必须读取 window.xuyu.theme 并注册 window.xuyu.onThemeChange(theme => ...) 动态重绘。",
            "      * 若 HTML 工件内嵌了 <iframe> 映射外部 Web 应用，请给 iframe 容器设置合理的最小高度（如 min-height: 560px，且在全屏下可占满剩余高度），避免在消息流内联渲染时塌陷到默认 150px。",
            "  - 编写交互式 HTML 页面时，App 会自动注入 window.xuyu 桥接对象（window.xuyu.state / setState / submit），并自动监听表单控件变更实时同步到服务器。",
            "  - 遇到核心指标或可勾选待办清单时，调用 emit_card（checklist 的勾选状态会自动实时同步给你）。",
            "  - 【硬性规则·交互式提问】凡是需要向用户澄清需求、收集 2 个及以上偏好/参数、让用户做方案选择，或在执行高危/耗时操作前征求确认时，禁止在回复正文里用纯文本列出 1/2/3 问题让用户打字回答！必须直接调用 ask_user 弹出原生表单卡片，调用成功后只用一句话简短提示用户在卡片中点选提交并立刻结束本轮回复。",
            "  - 会话工件 vs 账号工件（scope 解耦）：默认 scope=\"session\"；若用户希望长期保留到「我的工件」请设 scope=\"account\"；原地升级已有账号工件时传 artifact_id=\"原ID\" 即可保留其 state。",
            "  - 如需回查会话工件或账号工件的最新状态与源码路径，调用 read_artifact_state。",
            "联网检索规范：需要联网搜索实时信息或查证事实时，调用 web_search，如需细读网页正文配合 fetch_url。",
            "跨对话检索规范：当用户提及“之前聊过 / 上次 / 昨天 / 另一个对话里”等历史会话内容时，主动调用 search_conversations 或 recent_conversations 定位，再调用 read_conversation 分页读取，不要凭空猜测。",
            "想知道有哪些后台任务在跑，用 list_tasks 和 task_detail 查看。",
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
        lines.append("长期记忆规范：如用户明确让你记住偏好、约定或长期背景，调用 update_memory 维护 MEMORY.md。")
        if others:
            lines.append("当前其他后台任务：\n" + others)
        if inp.system_prompt:
            lines.append(inp.system_prompt)
        return "\n".join(lines)

    def _build_input_items(self, inp: AgentInput) -> list[dict[str, Any]]:
        items: list[dict[str, Any]] = []
        if inp.history:
            selected: list[dict[str, Any]] = []
            total = 0
            for m in reversed(inp.history):
                c = (m.get("content") or "").strip()
                if not c:
                    continue
                total += len(c)
                if total > HISTORY_CHARS and selected:
                    break
                role = "assistant" if m.get("role") == "assistant" else "user"
                selected.append({"role": role, "content": c})
            items.extend(reversed(selected))

        parts: list[str] = []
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
                lines.append("请使用 read_workspace_file 读取上述文件并处理。")
            else:
                lines.append("请根据文件类型自行决定用 read_file 查看（支持图片/文本）或用 bash(Python) 解析处理。")
            parts.append("\n".join(lines))

        text = (inp.text or "").strip()
        if text:
            parts.append(text)
        elif inp.files:
            parts.append("请查看并处理我发送的上述文件。")
        items.append({"role": "user", "content": "\n\n".join(parts) or "你好"})
        return items

    # ---- 构建本轮全部工具 ----

    def _build_tools(self, rec: _OpenAITaskState) -> list[Any]:
        inspector = self.inspector
        inp = rec.inp
        is_safe = (inp.tools_mode == "safe")
        cwd = inp.cwd or WORKDIR
        cur_conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""

        @function_tool
        async def web_search(query: str) -> str:
            """联网搜索实时信息、新闻、文档、价格与最新动态（返回摘要与来源链接）。"""
            q = (query or "").strip()
            if not q:
                return "搜索关键词不能为空。"
            return await asyncio.to_thread(modelflare_web_search, q)

        @function_tool
        async def fetch_url(url: str) -> str:
            """抓取指定网页的正文文本（配合 web_search 细读来源页面）。"""
            return await asyncio.to_thread(_fetch_url_text, url)

        @function_tool
        async def search_conversations(query: str, limit: int = 8) -> str:
            """按关键词搜索当前账号下其他历史对话的标题与消息内容（支持空格分隔多词）。"""
            if inspector is None:
                return "当前未接入历史对话查询。"
            return inspector.search_conversations(
                user_id=inp.user_id,
                query=(query or "").strip(),
                limit=limit,
                exclude_conv_id=cur_conv_id,
            )

        @function_tool
        async def recent_conversations(limit: int = 10) -> str:
            """按最近更新时间倒序列出当前账号下的其他历史对话。"""
            if inspector is None:
                return "当前未接入历史对话查询。"
            return inspector.recent_conversations(
                user_id=inp.user_id,
                limit=limit,
                exclude_conv_id=cur_conv_id,
            )

        @function_tool
        async def read_conversation(conversation: str, offset: int = 0, limit: int = 12, from_end: bool = False) -> str:
            """分页读取当前账号下指定历史对话的具体消息与产物列表。conversation 填 conv_id 或标题关键词。"""
            if inspector is None:
                return "当前未接入历史对话查询。"
            return inspector.read_conversation(
                user_id=inp.user_id,
                conversation=(conversation or "").strip(),
                offset=offset,
                limit=limit,
                from_end=bool(from_end),
            )

        @function_tool
        async def list_tasks() -> str:
            """列出当前账号下正在运行、排队以及最近结束的后台任务。"""
            if inspector is None:
                return "当前未接入任务查询。"
            return inspector.describe_tasks(user_id=inp.user_id, current_task=rec.task_id)

        @function_tool
        async def task_detail(conversation: str) -> str:
            """查看当前账号下某个对话最近一次任务的详细步骤和结果。"""
            if inspector is None:
                return "当前未接入任务查询。"
            return inspector.task_detail(user_id=inp.user_id, key=(conversation or "").strip())

        @function_tool
        async def emit_artifact(
            file_path: str,
            title: str = "",
            kind: str = "",
            mode: str = "",
            scope: str = "session",
            artifact_id: str = "",
            description: str = "",
        ) -> str:
            """向用户交付文件产物（HTML、SVG、图片、PDF、Excel、Word、音视频等）。先将文件写到 outbox 目录再调用本工具。"""
            raw_path = (file_path or "").strip()
            t_title = (title or "").strip()
            t_kind = (kind or "").strip().lower()
            t_mode = (mode or "").strip().lower()
            t_scope = (scope or "session").strip().lower()
            target_aid = (artifact_id or "").strip()
            t_desc = (description or "").strip()[:120]
            if t_mode not in ("static", "synced", "prompt"):
                t_mode = ""
            if t_scope not in ("session", "account"):
                t_scope = "account" if target_aid else "session"
            if target_aid:
                t_scope = "account"
            if not raw_path:
                return "登记产物失败：file_path 不能为空。"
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
                return f"登记产物失败：找不到文件 {raw_path}"
            if is_safe and not is_within_dir(resolved, inp.workspace_dir):
                return "登记产物失败：受限模式下只能交付当前对话工作区内的文件。"
            ref = ArtifactRef(
                path=os.path.abspath(resolved),
                title=t_title or os.path.basename(resolved),
                kind=t_kind or None,
                mode=t_mode,
                scope=t_scope,
                artifact_id=target_aid,
                description=t_desc,
            )
            self._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
            size = os.path.getsize(resolved)
            scope_note = (
                f"已原地升级账号工件 {target_aid}（保留原有状态数据）"
                if target_aid
                else ("已保存到账号工作台「我的工件」" if t_scope == "account" else "已随本对话交付")
            )
            return f"已登记产物：{ref.title}（{fmt_size(size)}，{scope_note}），用户端将直接展示。"

        @function_tool
        async def emit_card(
            title: str,
            card_type: str = "key_value",
            items_json: str = "[]",
            scope: str = "session",
            artifact_id: str = "",
        ) -> str:
            """在聊天界面直接渲染原生结构化卡片（metrics 指标网格 / key_value 键值摘要 / checklist 可勾选同步待办清单）。items_json 为 JSON 数组字符串。"""
            ctype = (card_type or "key_value").strip().lower()
            if ctype not in ("metrics", "key_value", "checklist"):
                ctype = "key_value"
            c_scope = "account" if (scope or "").strip().lower() == "account" else "session"
            target_aid = (artifact_id or "").strip()
            if target_aid:
                c_scope = "account"
            try:
                parsed = json.loads(items_json or "[]")
            except Exception as e:
                return f"卡片 items_json 解析失败：{e}"
            if not isinstance(parsed, list) or not parsed:
                return "卡片 items_json 必须是非空 JSON 数组。"
            clean_items = []
            initial_checked = {}
            for idx, it in enumerate(parsed[:30]):
                if not isinstance(it, dict):
                    continue
                iid = str(it.get("id") or f"item_{idx + 1}")
                is_chk = bool(it.get("checked")) if "checked" in it else None
                entry = {
                    "id": iid,
                    "label": str(it.get("label") or "")[:80],
                    "value": str(it.get("value") or "")[:120] if it.get("value") is not None else None,
                    "detail": str(it.get("detail") or "")[:200] if it.get("detail") is not None else None,
                    "checked": is_chk,
                    "tone": str(it.get("tone") or "").lower() or None,
                }
                clean_items.append(entry)
                if ctype == "checklist":
                    initial_checked[iid] = bool(is_chk)
            card_id = target_aid or f"c_{uuid.uuid4().hex[:10]}"
            card = {
                "id": card_id,
                "type": ctype,
                "mode": "synced" if ctype == "checklist" else "static",
                "scope": c_scope,
                "status": "open",
                "title": (title or "摘要").strip()[:60],
                "items": clean_items,
                "state": {"checked": initial_checked} if ctype == "checklist" else {},
                "state_rev": 1,
            }
            self._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return f"已添加原生卡片「{card['title']}」（id={card_id}，{len(clean_items)} 项）。"

        @function_tool
        async def ask_user(
            title: str,
            fields_json: str,
            description: str = "",
            submit_label: str = "提交并继续",
        ) -> str:
            """向用户弹出原生交互式提问/确认表单卡片（支持 single_choice/multi_choice/slider/toggle/text）。调用后只用一句话提示用户在卡片中点选提交并立即结束本轮。"""
            try:
                parsed = json.loads(fields_json or "[]")
            except Exception as e:
                return f"提问表单 fields_json 解析失败：{e}"
            if not isinstance(parsed, list) or not parsed:
                return "提问表单 fields_json 必须是非空 JSON 数组。"
            clean_fields = []
            initial_state = {}
            for idx, f in enumerate(parsed[:12]):
                if not isinstance(f, dict):
                    continue
                ftype = str(f.get("type") or "single_choice").strip().lower()
                if ftype not in ("single_choice", "multi_choice", "slider", "toggle", "text"):
                    ftype = "text"
                fid = str(f.get("id") or f"q_{idx + 1}").strip()[:40]
                label = str(f.get("label") or f"问题 {idx + 1}").strip()[:100]
                item: dict[str, Any] = {
                    "id": fid,
                    "type": ftype,
                    "label": label,
                    "required": bool(f.get("required", True)),
                }
                if ftype in ("single_choice", "multi_choice"):
                    opts = [str(o).strip()[:80] for o in (f.get("options") or []) if str(o).strip()][:16]
                    if not opts:
                        continue
                    item["options"] = opts
                    item["allow_custom"] = bool(f.get("allow_custom", False))
                    if f.get("default") is not None:
                        item["default"] = f["default"]
                        initial_state[fid] = f["default"]
                elif ftype == "slider":
                    lo = float(f.get("min", 0))
                    hi = float(f.get("max", 100))
                    if hi <= lo:
                        hi = lo + 10
                    step = float(f.get("step", 1)) or 1.0
                    default_v = float(f.get("default", lo))
                    item.update({"min": lo, "max": hi, "step": step, "unit": str(f.get("unit") or "")[:16], "default": default_v})
                    initial_state[fid] = default_v
                elif ftype == "toggle":
                    default_b = bool(f.get("default", False))
                    item["default"] = default_b
                    initial_state[fid] = default_b
                else:
                    item["placeholder"] = str(f.get("placeholder") or "请输入…")[:80]
                    if f.get("default") is not None:
                        item["default"] = str(f["default"])
                        initial_state[fid] = str(f["default"])
                clean_fields.append(item)
            if not clean_fields:
                return "没有解析到有效的表单字段。"
            card_id = f"f_{uuid.uuid4().hex[:10]}"
            card = {
                "id": card_id,
                "type": "form",
                "mode": "prompt",
                "status": "open",
                "title": (title or "请确认以下信息").strip()[:60],
                "description": (description or "").strip()[:240],
                "submit_label": (submit_label or "提交并继续").strip()[:24],
                "fields": clean_fields,
                "state": initial_state,
                "state_rev": 1,
            }
            self._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return f"已弹出交互式提问表单「{card['title']}」（id={card_id}，共 {len(clean_fields)} 项）。请用一句话简短提示用户在卡片中点选提交，然后立即结束本轮回复等待续跑。"

        @function_tool
        async def read_artifact_state(artifact_id: str = "") -> str:
            """读取本对话或账号常驻工作台中交互式工件的最新状态与源码路径。artifact_id 留空则返回全部。"""
            aid = (artifact_id or "").strip()
            if aid:
                st = inp.artifacts_state.get(aid)
                if st is None:
                    return f"未找到 id={aid} 的交互式产物。"
                return json.dumps(st, ensure_ascii=False, indent=2)
            if not inp.artifacts_state:
                return "当前对话和账号工作台里暂无交互式产物状态。"
            return json.dumps(inp.artifacts_state, ensure_ascii=False, indent=2)[:10000]

        @function_tool
        async def read_memory() -> str:
            """读取当前用户专属的跨对话长期记忆 MEMORY.md。"""
            mp = inp.memory_path
            if not mp or not os.path.isfile(mp):
                return "（当前还没有长期记忆内容）"
            try:
                return open(mp, encoding="utf-8").read().strip() or "（记忆为空）"
            except Exception as e:
                return f"读取记忆失败：{e}"

        @function_tool
        async def update_memory(content: str, summary: str = "") -> str:
            """全量更新当前用户专属的跨对话长期记忆 MEMORY.md（精炼 Markdown，建议 6000 字以内）。"""
            mp = inp.memory_path
            if not mp:
                return "未配置记忆文件路径。"
            body = (content or "").strip()[:20000]
            try:
                os.makedirs(os.path.dirname(mp), exist_ok=True)
                tmp = mp + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.write(body + ("\n" if body else ""))
                os.replace(tmp, mp)
                return f"已更新长期记忆（{len(body)} 字符）。"
            except Exception as e:
                return f"写入记忆失败：{e}"

        tools: list[Any] = [
            web_search,
            fetch_url,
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
            @function_tool
            async def read_workspace_file(file_path: str) -> Any:
                """读取本对话工作区（inbox/outbox）或账号常驻工件目录内的文本或图片文件。"""
                raw_path = (file_path or "").strip()
                if not raw_path:
                    return "file_path 不能为空。"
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
                if not allowed or not resolved:
                    return f"拒绝读取或找不到工作区文件：{raw_path}"
                return _read_file_result(resolved)

            @function_tool
            async def write_outbox_file(filename: str, content: str) -> str:
                """在本对话 outbox 目录写入交付文件（HTML/SVG/CSV/MD/JSON/代码等），写完后请调用 emit_artifact。"""
                raw_name = os.path.basename((filename or "").replace("\\", "/")).strip()
                raw_name = re.sub(r"[\x00-\x1f<>:\"/\\|?*]+", "_", raw_name).strip(". ")
                if not raw_name:
                    return "filename 不能为空。"
                if len((content or "").encode("utf-8")) > 5 * 1024 * 1024:
                    return "单文件写入不能超过 5 MB。"
                os.makedirs(inp.outbox_dir, exist_ok=True)
                target = os.path.join(inp.outbox_dir, raw_name)
                if not is_within_dir(target, inp.outbox_dir):
                    return "非法文件名。"
                with open(target, "w", encoding="utf-8") as f:
                    f.write(content or "")
                return f"已写入 outbox/{raw_name}（{fmt_size(os.path.getsize(target))}），路径：{target}。请调用 emit_artifact 交付给用户。"

            tools.extend([read_workspace_file, write_outbox_file])
        else:
            @function_tool
            async def bash(command: str, timeout_seconds: int = 60) -> str:
                """在当前 Ubuntu 服务器上执行 bash 命令（可查进程、服务、端口、日志、运行 Python 脚本等）。"""
                cmd = (command or "").strip()
                if not cmd:
                    return "command 不能为空。"
                t_sec = max(5, min(int(timeout_seconds or 60), 180))
                os.makedirs(cwd, exist_ok=True)
                proc = await asyncio.create_subprocess_shell(
                    cmd,
                    cwd=cwd,
                    stdout=asyncio.subprocess.PIPE,
                    stderr=asyncio.subprocess.STDOUT,
                    executable="/bin/bash",
                )
                try:
                    out_b, _ = await asyncio.wait_for(proc.communicate(), timeout=t_sec)
                except asyncio.TimeoutError:
                    try:
                        proc.kill()
                    except Exception:
                        pass
                    return f"命令执行超时（>{t_sec}s）已终止。"
                out = (out_b or b"").decode("utf-8", errors="replace")
                if len(out) > 24000:
                    out = out[:12000] + "\n\n…（中间输出已省略）…\n\n" + out[-10000:]
                rc = proc.returncode or 0
                if rc != 0:
                    return f"Exit code {rc}\n{out}".strip()
                return out.strip() or "（命令执行成功，无输出）"

            @function_tool
            async def read_file(file_path: str, offset_line: int = 1, max_lines: int = 250) -> Any:
                """读取服务器上任意可读文件（支持图片多模态查看与文本按行分页读取）。"""
                raw_path = (file_path or "").strip()
                if not raw_path:
                    return "file_path 不能为空。"
                p = raw_path if os.path.isabs(raw_path) else os.path.join(cwd, raw_path)
                if not os.path.isfile(p):
                    return f"找不到文件：{raw_path}"
                return _read_file_result(p, offset_line=offset_line, max_lines=max_lines)

            @function_tool
            async def write_file(file_path: str, content: str) -> str:
                """创建或覆写文件（相对路径默认写到本对话 outbox 目录，绝对路径直接写目标路径）。"""
                raw_path = (file_path or "").strip()
                if not raw_path:
                    return "file_path 不能为空。"
                target = raw_path if os.path.isabs(raw_path) else os.path.join(inp.outbox_dir, raw_path)
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with open(target, "w", encoding="utf-8") as f:
                    f.write(content or "")
                return f"已写入 {target}（{fmt_size(os.path.getsize(target))}）。"

            @function_tool
            async def edit_file(file_path: str, old_text: str, new_text: str) -> str:
                """精确替换文件中的某段文本（仅替换首次匹配，确保准确修改）。"""
                raw_path = (file_path or "").strip()
                p = raw_path if os.path.isabs(raw_path) else os.path.join(cwd, raw_path)
                if not os.path.isfile(p):
                    return f"找不到文件：{raw_path}"
                txt = open(p, encoding="utf-8", errors="replace").read()
                if old_text not in txt:
                    return "未在文件中找到完全匹配的 old_text，请先 read_file 核对内容。"
                updated = txt.replace(old_text, new_text, 1)
                with open(p, "w", encoding="utf-8") as f:
                    f.write(updated)
                return f"已更新 {p}。"

            tools.extend([bash, read_file, write_file, edit_file])

        return tools

    # ---- 主执行循环 ----

    async def _run(self, rec: _OpenAITaskState):
        assert self.sem is not None
        inp = rec.inp
        model_id = self.upstream_model(inp.model)
        base_root = (os.getenv("OPENAI_BASE_URL") or os.getenv("ANTHROPIC_BASE_URL") or "https://modelflare.dev").rstrip("/")
        base_url = base_root if base_root.endswith("/v1") else (base_root + "/v1")
        api_key = os.getenv("OPENAI_API_KEY") or os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""

        eff = (inp.effort or DEFAULT_EFFORT).strip().lower()
        reasoning_cfg = None
        if eff not in ("none", "off"):
            if eff not in ("low", "medium", "high"):
                eff = "high" if eff in ("xhigh", "max") else "medium"
            reasoning_cfg = Reasoning(effort=eff, summary="auto")

        try:
            async with self.sem:
                if rec.stop_requested:
                    self._finish_stopped(rec)
                    return

                self._mutate(rec, lambda r: (
                    setattr(r.snapshot, "status", "running"),
                    setattr(r.snapshot, "progress", "正在思考…"),
                    setattr(r.snapshot, "started_at", r.snapshot.started_at or time.time()),
                ))
                t0 = time.time()

                client = AsyncOpenAI(api_key=api_key, base_url=base_url, timeout=180.0)
                is_safe = (inp.tools_mode == "safe")
                mcp_servers: list[Any] = []
                mcp_notes: list[str] = []

                async with AsyncExitStack() as stack:
                    # 挂载用户启用的自定义 MCP 服务
                    for name, cfg in (inp.custom_mcp_servers or {}).items():
                        if not name or name == "xuyu" or not isinstance(cfg, dict):
                            continue
                        t = cfg.get("type")
                        if is_safe and t == "stdio":
                            continue
                        try:
                            if t == "http":
                                params: dict[str, Any] = {"url": cfg["url"]}
                                if cfg.get("headers"):
                                    params["headers"] = cfg["headers"]
                                srv = MCPServerStreamableHttp(
                                    params=params,
                                    name=name,
                                    cache_tools_list=True,
                                    client_session_timeout_seconds=12,
                                )
                            elif t == "sse":
                                params = {"url": cfg["url"]}
                                if cfg.get("headers"):
                                    params["headers"] = cfg["headers"]
                                srv = MCPServerSse(
                                    params=params,
                                    name=name,
                                    cache_tools_list=True,
                                    client_session_timeout_seconds=12,
                                )
                            elif t == "stdio":
                                merged_env = dict(os.environ)
                                merged_env.update(cfg.get("env") or {})
                                params = {
                                    "command": cfg["command"],
                                    "args": list(cfg.get("args") or []),
                                    "env": merged_env,
                                }
                                srv = MCPServerStdio(
                                    params=params,
                                    name=name,
                                    cache_tools_list=True,
                                    client_session_timeout_seconds=15,
                                )
                            else:
                                continue
                            await stack.enter_async_context(srv)
                            mcp_servers.append(srv)
                        except Exception as me:
                            mcp_notes.append(f"自定义 MCP「{name}」连接失败（已跳过）：{type(me).__name__}")

                    instructions = self._instructions(rec)
                    if mcp_notes:
                        instructions += "\n" + "\n".join(mcp_notes)

                    settings = ModelSettings(store=False, reasoning=reasoning_cfg)
                    agent = Agent(
                        name="XuyuAgent",
                        instructions=instructions,
                        model=OpenAIResponsesModel(model=model_id, openai_client=client),
                        model_settings=settings,
                        tools=self._build_tools(rec),
                        mcp_servers=mcp_servers,
                    )

                    input_items = self._build_input_items(inp)
                    stream = Runner.run_streamed(agent, input_items, max_turns=MAX_TURNS)
                    with self._lock:
                        rec.stream_result = stream

                    async for ev in stream.stream_events():
                        if rec.stop_requested:
                            break
                        if ev.type == "run_item_stream_event":
                            item = ev.item
                            if ev.name == "reasoning_item_created":
                                raw = getattr(item, "raw_item", None)
                                summary_parts = []
                                for s in (getattr(raw, "summary", None) or []):
                                    stxt = getattr(s, "text", None) or (s.get("text") if isinstance(s, dict) else "")
                                    if stxt:
                                        summary_parts.append(str(stxt))
                                if summary_parts:
                                    self._append_thinking(rec, "\n".join(summary_parts))
                            elif ev.name == "tool_called":
                                raw = getattr(item, "raw_item", None)
                                tname = getattr(raw, "name", None) or "工具"
                                call_id = getattr(raw, "call_id", None) or getattr(raw, "id", None)
                                args = _parse_args_json(getattr(raw, "arguments", None))
                                self._start_step(rec, call_id, tname, args)
                            elif ev.name == "tool_output":
                                raw = getattr(item, "raw_item", None)
                                call_id = (
                                    raw.get("call_id") if isinstance(raw, dict)
                                    else getattr(raw, "call_id", None)
                                )
                                out_val = getattr(item, "output", "")
                                out_str = out_val if isinstance(out_val, str) else str(out_val)
                                self._finish_step(rec, call_id, out_str, failed=False)
                            elif ev.name == "message_output_created":
                                raw = getattr(item, "raw_item", None)
                                parts = []
                                for c in (getattr(raw, "content", None) or []):
                                    txt = getattr(c, "text", None) or (c.get("text") if isinstance(c, dict) else "")
                                    if txt:
                                        parts.append(str(txt))
                                msg_txt = "\n".join(parts).strip()
                                if msg_txt:
                                    with self._lock:
                                        rec.texts.append(msg_txt)
                                    self._mutate(rec, lambda r: setattr(r.snapshot, "progress", "正在整理回复…"))

                    if rec.stop_requested:
                        self._finish_stopped(rec)
                        return

                    final_out = stream.final_output
                    final_text = (str(final_out).strip() if final_out is not None else "") or self._partial_text(rec)

                    in_tok = out_tok = 0
                    for rr in (getattr(stream, "raw_responses", None) or []):
                        u = getattr(rr, "usage", None)
                        if u:
                            in_tok += int(getattr(u, "input_tokens", 0) or 0)
                            out_tok += int(getattr(u, "output_tokens", 0) or 0)
                    turns = len(getattr(stream, "raw_responses", None) or []) or 1
                    stats = {
                        "duration_ms": int((time.time() - t0) * 1000),
                        "turns": turns,
                        "input_tokens": in_tok,
                        "output_tokens": out_tok,
                        "model": model_id,
                    }

                    def _finish(r: _OpenAITaskState):
                        r.snapshot.status = "done"
                        r.snapshot.progress = ""
                        r.snapshot.content = final_text
                        r.snapshot.stats = stats
                        r.snapshot.finished_at = time.time()

                    self._mutate(rec, _finish)
        except asyncio.CancelledError:
            self._finish_stopped(rec)
        except Exception as e:
            if rec.stop_requested:
                self._finish_stopped(rec)
                return
            err_msg = f"{type(e).__name__}: {e}"
            print(f"[openai-sdk] 任务失败：{err_msg}\n{traceback.format_exc()}", flush=True)
            partial = self._partial_text(rec)

            def _fail(r: _OpenAITaskState):
                r.snapshot.status = "error"
                r.snapshot.progress = ""
                r.snapshot.content = partial
                r.snapshot.error = err_msg[:400]
                r.snapshot.finished_at = time.time()

            self._mutate(rec, _fail)
        finally:
            with self._lock:
                rec.stream_result = None

    def _finish_stopped(self, rec: _OpenAITaskState):
        partial = self._partial_text(rec)

        def _op(r: _OpenAITaskState):
            r.snapshot.status = "stopped"
            r.snapshot.progress = ""
            r.snapshot.content = partial
            r.snapshot.finished_at = time.time()

        self._mutate(rec, _op)


def _read_file_result(path: str, offset_line: int = 1, max_lines: int = 250) -> Any:
    size = os.path.getsize(path)
    mime = mimetypes.guess_type(path)[0] or "application/octet-stream"
    if mime in ("image/png", "image/jpeg", "image/webp", "image/gif"):
        if size > 10 * 1024 * 1024:
            return f"图片过大（{fmt_size(size)}），超过 10 MB 预览限制。"
        with open(path, "rb") as f:
            b64 = base64.b64encode(f.read()).decode("ascii")
        return ToolOutputImage(image_url=f"data:{mime};base64,{b64}", detail="auto")
    try:
        with open(path, "rb") as f:
            raw = f.read(200_000)
        text = raw.decode("utf-8", errors="replace")
        lines = text.splitlines()
        start = max(1, int(offset_line or 1)) - 1
        lim = max(1, min(int(max_lines or 250), 600))
        chunk = lines[start:start + lim]
        numbered = "\n".join(f"{start + i + 1}: {ln}" for i, ln in enumerate(chunk))
        note = ""
        if start + lim < len(lines):
            note = f"\n…（共 {len(lines)} 行，可调整 offset_line={start + lim + 1} 继续读取）"
        elif size > 200_000:
            note = f"\n…（文件共 {fmt_size(size)}，仅截取前 200 KB）"
        return (numbered or "（文件为空）") + note
    except Exception as e:
        return f"读取文件失败：{e}"
