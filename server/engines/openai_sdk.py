"""OpenAI Agents SDK 引擎（openai-agents + Modelflare Responses API）。

专为 safe 受限模式的 GPT / o 系列模型打造（纯函数工具，零宿主机 shell/文件暴露），
与 CodexSDKEngine / ClaudeSDKAgent 共享全局并发信号量与 _common.py 统一业务工具协议。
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

from . import AgentEngine, AgentInput, AgentSnapshot, is_openai_model
from ._common import (
    HISTORY_CHARS,
    MAX_CONCURRENT,
    MAX_RUNTIME,
    WORKDIR,
    build_ask_user_card,
    build_card_dict,
    build_emit_artifact_ref,
    build_system_instructions,
    fetch_url_text,
    fmt_size,
    get_global_semaphore,
    is_within_dir,
    order_openai_models,
    read_artifact_state_text,
    read_memory_text,
    short,
    validate_url_target,
    write_memory_text,
)
from .claude_sdk import modelflare_web_search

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
    "create_schedule": "创建定时任务",
    "list_schedules": "查看定时任务",
    "delete_schedule": "删除定时任务",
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
    "create_schedule": "name",
    "delete_schedule": "schedule_id",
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


@dataclass
class _OpenAITaskState:
    task_id: str
    inp: AgentInput
    snapshot: AgentSnapshot
    run_task: asyncio.Task | None = None
    stream_result: Any = None
    stop_requested: bool = False
    auto_release: bool = False
    step_index: dict[str, int] = field(default_factory=dict)
    texts: list[str] = field(default_factory=list)
    trace_seq: int = 0


class OpenAIAgentsEngine(AgentEngine):
    id = "openai-sdk"

    def __init__(self, inspector=None):
        self.inspector = inspector
        self._lock = threading.RLock()
        self._tasks: dict[str, _OpenAITaskState] = {}

    def handles(self, model: str, tools_mode: str = "full") -> bool:
        # 仅承接 safe 受限模式下的 GPT/o 系列（纯函数工具，零宿主机 shell/文件暴露）；
        # full 模式由 CodexSDKEngine 接管。
        if (tools_mode or "full").strip().lower() != "safe":
            return False
        if (model or "").startswith(PREFIX):
            return True
        return is_openai_model(model)

    @staticmethod
    def upstream_model(model: str) -> str:
        s = (model or "").strip()
        for pfx in (PREFIX, "claude-agent/", "codex-agent/"):
            if s.startswith(pfx):
                s = s[len(pfx):]
                break
        return s or os.getenv("XUYU_DEFAULT_MODEL") or "gpt-6.2-sol"

    def model_choices(self, tools_mode: str = "full") -> list[dict]:
        # safe 模式由本引擎展示（反映真实路由引擎）；full 模式由 CodexSDKEngine 展示。
        if (tools_mode or "full").strip().lower() != "safe":
            return []
        ids, default = order_openai_models()
        host = (os.getenv("OPENAI_BASE_URL") or os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
        group = "OpenAI Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
        return [
            {
                "id": PREFIX + m,
                "label": m,
                "agent": self.id,
                "group": group,
                "default": bool(default and m == default),
            }
            for m in ids
        ]

    # ---- 对外标准三方法：submit / query / stop ----

    async def submit(self, inp: AgentInput) -> str:
        sem = get_global_semaphore()
        task_id = "o_" + uuid.uuid4().hex[:16]
        queued = sem.locked()
        snap = AgentSnapshot(
            task_id=task_id,
            status="queued" if queued else "running",
            rev=1,
            progress=f"已有 {MAX_CONCURRENT} 个任务在跑，排队中…" if queued else "正在启动…",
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
            if not rec or rec.snapshot.is_terminal:
                return
            rec.stop_requested = True
            rec.snapshot.progress = "正在停止…"
            rec.snapshot.rev += 1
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
            rec = self._tasks.get(task_id)
            if not rec:
                return
            if rec.snapshot.is_terminal:
                self._tasks.pop(task_id, None)
            else:
                rec.auto_release = True

    def _maybe_auto_release(self, rec: _OpenAITaskState):
        with self._lock:
            if rec.auto_release and rec.snapshot.is_terminal:
                self._tasks.pop(rec.task_id, None)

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

    def _instructions(self, rec: _OpenAITaskState, mcp_notes: list[str] | None = None) -> str:
        others = (
            self.inspector.describe_tasks(user_id=rec.inp.user_id, current_task=rec.task_id, brief=True)
            if self.inspector
            else ""
        )
        return build_system_instructions(
            rec.inp,
            engine_kind="openai",
            others_brief=others,
            skipped_mcp_notes=mcp_notes,
        )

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
            return await asyncio.to_thread(fetch_url_text, url, allow_private=(not is_safe))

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
        async def create_schedule(name: str, prompt: str, schedule_kind: str, time_spec: str) -> str:
            """创建定时执行或定时提醒任务，到期自动在当前对话回复并通过 Bark 推送。schedule_kind 为 daily/interval/once，time_spec 如 08:30、30m、+2h 或 YYYY-MM-DD HH:MM。"""
            if inspector is None:
                return "当前未接入定时任务服务。"
            conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
            return inspector.create_schedule(
                user_id=inp.user_id,
                name=(name or "").strip(),
                prompt=(prompt or "").strip(),
                schedule_kind=(schedule_kind or "daily").strip(),
                time_spec=(time_spec or "").strip(),
                model=inp.model,
                target_conv_id=conv_id,
            )

        @function_tool
        async def list_schedules() -> str:
            """列出当前账号下所有的定时任务及其下次执行时间。"""
            if inspector is None:
                return "当前未接入定时任务服务。"
            return inspector.list_schedules(user_id=inp.user_id)

        @function_tool
        async def delete_schedule(schedule_id: str) -> str:
            """按 schedule_id 删除或取消一个定时任务。"""
            if inspector is None:
                return "当前未接入定时任务服务。"
            return inspector.delete_schedule(user_id=inp.user_id, schedule_id=(schedule_id or "").strip())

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
            ref, msg = build_emit_artifact_ref(
                inp,
                file_path=file_path,
                title=title,
                kind=kind,
                mode=mode,
                scope=scope,
                artifact_id=artifact_id,
                description=description,
            )
            if ref is not None:
                self._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
            return msg

        @function_tool
        async def emit_card(
            title: str,
            card_type: str = "key_value",
            items_json: str = "[]",
            scope: str = "session",
            artifact_id: str = "",
        ) -> str:
            """在聊天界面直接渲染原生结构化卡片（metrics 指标网格 / key_value 键值摘要 / checklist 可勾选同步待办清单）。items_json 为 JSON 数组字符串。"""
            card, msg = build_card_dict(
                title=title,
                card_type=card_type,
                items_json=items_json,
                scope=scope,
                artifact_id=artifact_id,
            )
            if card is not None:
                self._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return msg

        @function_tool
        async def ask_user(
            title: str,
            fields_json: str,
            description: str = "",
            submit_label: str = "提交并继续",
        ) -> str:
            """向用户弹出原生交互式提问/确认表单卡片（支持 single_choice/multi_choice/slider/toggle/text）。调用后只用一句话提示用户在卡片中点选提交并立即结束本轮。"""
            card, msg = build_ask_user_card(
                title=title,
                fields_json=fields_json,
                description=description,
                submit_label=submit_label,
            )
            if card is not None:
                self._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return msg

        @function_tool
        async def read_artifact_state(artifact_id: str = "") -> str:
            """读取本对话或账号常驻工作台中交互式工件的最新状态与源码路径。artifact_id 留空则返回全部。"""
            txt, _ = read_artifact_state_text(inp, artifact_id)
            return txt

        @function_tool
        async def read_memory() -> str:
            """读取当前用户专属的跨对话长期记忆 MEMORY.md。"""
            txt, _ = read_memory_text(inp.memory_path)
            return txt

        @function_tool
        async def update_memory(content: str, summary: str = "") -> str:
            """全量更新当前用户专属的跨对话长期记忆 MEMORY.md（精炼 Markdown，建议 6000 字以内）。"""
            txt, _ = write_memory_text(inp.memory_path, content)
            return txt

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
            create_schedule,
            list_schedules,
            delete_schedule,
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
        sem = get_global_semaphore()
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

        client: AsyncOpenAI | None = None
        try:
            async with sem:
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
                    for name, cfg in (inp.custom_mcp_servers or {}).items():
                        if not name or name == "xuyu" or not isinstance(cfg, dict):
                            continue
                        t = cfg.get("type")
                        if is_safe and t == "stdio":
                            continue
                        if t in ("http", "sse"):
                            ok_url, url_err = validate_url_target(str(cfg.get("url") or ""), allow_private=(not is_safe))
                            if not ok_url:
                                mcp_notes.append(f"自定义 MCP「{name}」地址被安全策略拦截（已跳过）：{url_err}")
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

                    instructions = self._instructions(rec, mcp_notes=mcp_notes)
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

                    async def _drain():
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

                    await asyncio.wait_for(_drain(), MAX_RUNTIME)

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
                        for it in r.snapshot.trace:
                            if it.get("kind") == "step" and it.get("running"):
                                it["running"] = False
                        r.snapshot.status = "done"
                        r.snapshot.progress = ""
                        r.snapshot.content = final_text
                        r.snapshot.stats = stats
                        r.snapshot.finished_at = time.time()

                    self._mutate(rec, _finish)
        except asyncio.CancelledError:
            self._finish_stopped(rec)
        except asyncio.TimeoutError:
            partial = self._partial_text(rec)
            self._mutate(rec, lambda r: (
                setattr(r.snapshot, "status", "error"),
                setattr(r.snapshot, "progress", ""),
                setattr(r.snapshot, "content", partial),
                setattr(r.snapshot, "error", f"超过最长运行时间 {MAX_RUNTIME // 60} 分钟"),
                setattr(r.snapshot, "finished_at", time.time()),
            ))
        except Exception as e:
            if rec.stop_requested:
                self._finish_stopped(rec)
                return
            err_msg = f"{type(e).__name__}: {e}"
            print(f"[openai-sdk] 任务失败：{err_msg}\n{traceback.format_exc()}", flush=True)
            partial = self._partial_text(rec)

            def _fail(r: _OpenAITaskState):
                for it in r.snapshot.trace:
                    if it.get("kind") == "step" and it.get("running"):
                        it["running"] = False
                r.snapshot.status = "error"
                r.snapshot.progress = ""
                r.snapshot.content = partial
                r.snapshot.error = err_msg[:400]
                r.snapshot.finished_at = time.time()

            self._mutate(rec, _fail)
        finally:
            with self._lock:
                rec.stream_result = None
            if client is not None:
                try:
                    await client.close()
                except Exception:
                    pass
            self._maybe_auto_release(rec)

    def _finish_stopped(self, rec: _OpenAITaskState):
        partial = self._partial_text(rec)

        def _op(r: _OpenAITaskState):
            for it in r.snapshot.trace:
                if it.get("kind") == "step" and it.get("running"):
                    it["running"] = False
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
