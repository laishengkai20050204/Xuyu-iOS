"""OpenAI Codex SDK 引擎（openai-codex + codex app-server + Modelflare Responses API）。

专为 full 模式的 GPT / o 系列模型打造，通过官方 Codex Python SDK（0.179.0）托管
`codex app-server` 运行时，配置/客户端位于 `codex_config.py`，业务工具分发位于 `codex_tools.py`。
"""
from __future__ import annotations

import asyncio
import json
import os
import re
import threading
import time
import traceback
import uuid
from dataclasses import dataclass, field
from typing import Any

from openai_codex.client import CodexConfig
from openai_codex.errors import TransportClosedError

from backend.pricing import estimate_cost_usd, lookup_group_ratio

from . import AgentEngine, AgentInput, AgentSnapshot, InputFile, is_openai_model
from ._common import (
    FORCE_STOP_AFTER,
    HISTORY_CHARS,
    MAX_CONCURRENT,
    MAX_RUNTIME,
    WORKDIR,
    build_system_instructions,
    clean_thinking_text,
    fmt_size,
    format_missed_history,
    get_global_semaphore,
    order_openai_models,
    short,
    strip_bash_wrapper,
)
from .codex_config import (
    ALT_PREFIX,
    CODEX_API_KEY_ENV,
    DEFAULT_EFFORT,
    IMAGE_MIMES,
    MAX_IMAGE_BYTES,
    PREFIX,
    VALID_EFFORTS,
    _AsyncToolCodexClient,
    _build_dynamic_tool_specs,
    _enum_val,
    _extract_dynamic_output,
    _extract_mcp_result,
    _step_detail,
    _tool_label,
    _write_codex_config,
)
from .codex_tools import exec_codex_dynamic_tool


@dataclass
class _CodexTaskState:
    task_id: str
    inp: AgentInput
    snapshot: AgentSnapshot
    client: _AsyncToolCodexClient | None = None
    runner: asyncio.Task | None = None
    thread_id: str | None = None
    turn_id: str | None = None
    stop_requested: bool = False
    auto_release: bool = False
    step_index: dict[str, int] = field(default_factory=dict)
    all_texts: list[str] = field(default_factory=list)
    final_texts: list[str] = field(default_factory=list)
    unpromoted_texts: list[str] = field(default_factory=list)
    pending_unphased_msg: tuple[str, str] | None = None
    reasoning_seen: set[str] = field(default_factory=set)
    reasoning_buffers: dict[str, dict[int, str]] = field(default_factory=dict)
    thinking_slots: dict[int, list[tuple[str, str]]] = field(default_factory=dict)
    thinking_key_to_idx: dict[str, int] = field(default_factory=dict)
    streaming_text: bool = False
    last_stream_item_id: str = ""
    trace_seq: int = 0
    in_tokens: int = 0
    cached_tokens: int = 0
    out_tokens: int = 0
    reasoning_tokens: int = 0
    turns: int = 0
    step_base_cost_usd: float = 0.0


class CodexSDKEngine(AgentEngine):
    id = "codex-sdk"

    def __init__(self, inspector=None):
        self.inspector = inspector
        self._lock = threading.RLock()
        self._tasks: dict[str, _CodexTaskState] = {}

    def handles(self, model: str, tools_mode: str = "full") -> bool:
        if (tools_mode or "full").strip().lower() == "safe":
            return False
        s = (model or "").strip()
        return s.startswith(ALT_PREFIX) or s.startswith(PREFIX) or is_openai_model(s)

    @staticmethod
    def upstream_model(model: str) -> str:
        s = (model or "").strip()
        for pfx in (ALT_PREFIX, PREFIX, "claude-agent/"):
            if s.startswith(pfx):
                s = s[len(pfx):]
                break
        return s or os.getenv("XUYU_DEFAULT_MODEL") or "gpt-6.2-sol"

    def model_choices(self, tools_mode: str = "full") -> list[dict]:
        if (tools_mode or "full").strip().lower() == "safe":
            return []
        ids, default = order_openai_models()
        host = (os.getenv("OPENAI_BASE_URL") or os.getenv("ANTHROPIC_BASE_URL") or "").split("//")[-1].split("/")[0]
        group = "Codex Agent" + (f" · {host.split('.')[0].capitalize()}" if host else "")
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
        task_id = "x_" + uuid.uuid4().hex[:16]
        queued = sem.locked()
        snap = AgentSnapshot(
            task_id=task_id,
            status="queued" if queued else "running",
            rev=1,
            progress=f"已有 {MAX_CONCURRENT} 个任务在跑，排队中…" if queued else "正在启动…",
            started_at=None if queued else time.time(),
        )
        rec = _CodexTaskState(task_id=task_id, inp=inp, snapshot=snap)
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
            thread_id = rec.thread_id
            turn_id = rec.turn_id
            runner = rec.runner

        async def _force():
            await asyncio.sleep(FORCE_STOP_AFTER)
            with self._lock:
                still_alive = (self._tasks.get(task_id) is rec) and (not rec.snapshot.is_terminal)
                c = rec.client
            if not still_alive:
                return
            if c is not None:
                try:
                    await asyncio.to_thread(c.close)
                except BaseException:
                    pass
            if runner and not runner.done():
                runner.cancel()

        asyncio.create_task(_force())
        if client is not None and thread_id and turn_id:
            try:
                await asyncio.wait_for(asyncio.to_thread(client.turn_interrupt, thread_id, turn_id), 10)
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
            thread_id = rec.thread_id
            turn_id = rec.turn_id
        if client is None or not thread_id or not turn_id:
            return False

        parts: list[str] = []
        image_paths: list[str] = []
        if files:
            lines = ["[中途补充的文件（均已保存在工作区 inbox）]"]
            for f in files:
                dim = ""
                if f.meta.get("width") and f.meta.get("height"):
                    dim = f", {f.meta['width']}x{f.meta['height']}"
                lines.append(f"- {f.name} ({f.mime}, {fmt_size(f.size)}{dim}) -> 路径: {f.path}")
                if (f.mime or "").lower() in IMAGE_MIMES and os.path.isfile(f.path) and f.size <= MAX_IMAGE_BYTES:
                    image_paths.append(f.path)
            parts.append("\n".join(lines))
        cleaned = (text or "").strip()
        if cleaned:
            parts.append(cleaned)
        elif files:
            parts.append("请一并查看并处理上述文件。")
        body = "\n\n".join(parts).strip()
        if not body and not image_paths:
            return False

        input_items: list[dict[str, Any]] = []
        if body:
            input_items.append({"type": "text", "text": body})
        for ip in image_paths:
            input_items.append({"type": "localImage", "path": ip})

        try:
            await asyncio.wait_for(
                asyncio.to_thread(client.turn_steer, thread_id, turn_id, input_items),
                10,
            )
        except Exception as e:
            print(f"[codex-sdk] turn_steer 失败：{type(e).__name__}: {short(str(e), 160)}", flush=True)
            return False

        preview = short(cleaned or (files[0].name if files else "补充消息"), 80)
        def _note(r: _CodexTaskState):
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

    # ---- 快照变更工具 ----

    def _mutate(self, rec: _CodexTaskState, fn):
        with self._lock:
            fn(rec)
            rec.snapshot.rev += 1

    def _upsert_thinking_segment(self, r: _CodexTaskState, key: str, text: str):
        cleaned = clean_thinking_text(text)
        if not cleaned:
            return
        if key in r.thinking_key_to_idx:
            tidx = r.thinking_key_to_idx[key]
            if 0 <= tidx < len(r.snapshot.trace):
                slots = r.thinking_slots.setdefault(tidx, [])
                for i, (k, _) in enumerate(slots):
                    if k == key:
                        slots[i] = (key, cleaned)
                        break
                else:
                    slots.append((key, cleaned))
                r.snapshot.trace[tidx]["text"] = "\n\n".join(seg for _, seg in slots if seg)
                return
        if r.snapshot.trace and r.snapshot.trace[-1].get("kind") == "thinking":
            tidx = len(r.snapshot.trace) - 1
            slots = r.thinking_slots.setdefault(tidx, [])
        else:
            r.trace_seq += 1
            tidx = len(r.snapshot.trace)
            r.snapshot.trace.append({"id": f"k{r.trace_seq}", "kind": "thinking", "text": ""})
            slots = []
            r.thinking_slots[tidx] = slots
        r.thinking_key_to_idx[key] = tidx
        slots.append((key, cleaned))
        r.snapshot.trace[tidx]["text"] = "\n\n".join(seg for _, seg in slots if seg)

    def _promote_pending_unphased(self, r: _CodexTaskState):
        if not r.pending_unphased_msg:
            return
        pid, ptxt = r.pending_unphased_msg
        r.pending_unphased_msg = None
        if r.unpromoted_texts and r.unpromoted_texts[-1] == ptxt:
            r.unpromoted_texts.pop()
        self._upsert_thinking_segment(r, f"c:{pid}", ptxt)

    def _add_thinking(self, rec: _CodexTaskState, text: str, item_id: str | None = None):
        cleaned = clean_thinking_text(text)
        if not cleaned:
            return

        def _op(r: _CodexTaskState):
            if item_id:
                r.reasoning_seen.add(item_id)
                key = f"r:{item_id}"
            else:
                key = f"k:{r.trace_seq + 1}:{len(r.thinking_key_to_idx)}"
            self._upsert_thinking_segment(r, key, cleaned)
            r.snapshot.progress = "正在思考…"

        self._mutate(rec, _op)

    def _append_reasoning_delta(self, rec: _CodexTaskState, item_id: str, part_idx: int, delta: str):
        if not item_id or not delta:
            return

        def _op(r: _CodexTaskState):
            parts = r.reasoning_buffers.setdefault(item_id, {})
            parts[part_idx] = parts.get(part_idx, "") + delta
            joined = "\n\n".join(parts[k] for k in sorted(parts) if parts[k].strip())
            if joined:
                self._upsert_thinking_segment(r, f"r:{item_id}", joined)
            r.snapshot.progress = "正在思考…"

        self._mutate(rec, _op)

    def _start_step(
        self,
        rec: _CodexTaskState,
        step_id: str | None,
        name: str,
        detail: str,
        inp_str: str,
        sub: bool = False,
        parent_id: str | None = None,
    ):
        def _op(r: _CodexTaskState):
            self._promote_pending_unphased(r)
            r.trace_seq += 1
            sid = step_id or f"s{r.trace_seq}"
            if sid in r.step_index:
                return
            r.streaming_text = False
            r.step_index[sid] = len(r.snapshot.trace)
            entry: dict[str, Any] = {
                "id": sid,
                "kind": "step",
                "name": name,
                "detail": detail or "",
                "input": (inp_str or "")[:2000],
                "sub": bool(sub),
                "result": None,
                "failed": False,
                "running": True,
            }
            if parent_id:
                entry["parent_id"] = str(parent_id)
            r.snapshot.trace.append(entry)
            lbl = _tool_label(name)
            r.snapshot.progress = f"正在用 {lbl}" + (f" · {short(detail, 36)}" if detail else "…")

        self._mutate(rec, _op)

    def _finish_step(self, rec: _CodexTaskState, step_id: str | None, text: str, failed: bool):
        def _op(r: _CodexTaskState):
            idx = r.step_index.get(step_id) if step_id else None
            if idx is None:
                for i in range(len(r.snapshot.trace) - 1, -1, -1):
                    it = r.snapshot.trace[i]
                    if it.get("kind") == "step" and it.get("result") is None:
                        idx = i
                        break
            if idx is not None and 0 <= idx < len(r.snapshot.trace):
                r.snapshot.trace[idx]["result"] = (text or "")[:1600]
                r.snapshot.trace[idx]["failed"] = bool(failed)
                r.snapshot.trace[idx]["running"] = False

        self._mutate(rec, _op)

    def _best_text(self, rec: _CodexTaskState, *, allow_commentary_fallback: bool = False) -> str:
        with self._lock:
            if rec.final_texts:
                src = rec.final_texts
            elif rec.unpromoted_texts:
                src = rec.unpromoted_texts
            elif allow_commentary_fallback and rec.all_texts:
                src = rec.all_texts[-1:]
            else:
                src = []
            return "\n\n".join(t.strip() for t in src if t.strip()).strip()

    def _reset_for_retry(self, rec: _CodexTaskState):
        def _op(r: _CodexTaskState):
            r.snapshot.trace.clear()
            r.snapshot.artifacts.clear()
            r.snapshot.cards.clear()
            r.snapshot.progress = "正在重建会话上下文…"
            r.all_texts.clear()
            r.final_texts.clear()
            r.unpromoted_texts.clear()
            r.pending_unphased_msg = None
            r.reasoning_seen.clear()
            r.reasoning_buffers.clear()
            r.thinking_slots.clear()
            r.thinking_key_to_idx.clear()
            r.step_index.clear()
            r.streaming_text = False
            r.last_stream_item_id = ""
            r.snapshot.stream_text = ""
            r.trace_seq = 0
            r.in_tokens = 0
            r.cached_tokens = 0
            r.out_tokens = 0
            r.reasoning_tokens = 0
            r.turns = 0
            r.step_base_cost_usd = 0.0
            r.thread_id = None
            r.turn_id = None

        self._mutate(rec, _op)

    def _finalize(self, rec: _CodexTaskState, status: str, content: str, error: str | None, stats: dict):
        def _op(r: _CodexTaskState):
            for it in r.snapshot.trace:
                if it.get("kind") == "step" and it.get("running"):
                    it["running"] = False
            if r.thread_id and r.inp.asst_ord and (status == "done" or (status == "stopped" and content)):
                base = dict(r.snapshot.state_update or r.inp.prior_state or {})
                base["thread_id"] = r.thread_id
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

    # ---- 系统提示词与输入构造 ----

    def _developer_instructions(self, rec: _CodexTaskState, skipped_mcp_notes: list[str] | None = None) -> str:
        others = (
            self.inspector.describe_tasks(user_id=rec.inp.user_id, current_task=rec.task_id, brief=True)
            if self.inspector
            else ""
        )
        return build_system_instructions(
            rec.inp,
            engine_kind="codex",
            others_brief=others,
            skipped_mcp_notes=skipped_mcp_notes,
        )

    def _build_turn_input(self, inp: AgentInput, has_thread: bool) -> list[dict[str, Any]]:
        parts: list[str] = []
        image_paths: list[str] = []

        if has_thread:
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
                if (f.mime or "").lower() in IMAGE_MIMES and os.path.isfile(f.path) and f.size <= MAX_IMAGE_BYTES:
                    image_paths.append(f.path)
            lines.append("请根据文件类型自行查看处理（图片已随本轮直接附上，其它文件可用命令/Python 解析）。")
            parts.append("\n".join(lines))

        text = (inp.text or "").strip()
        if text:
            parts.append(text)
        elif inp.files:
            parts.append("请查看并处理我发送的上述文件。")
        body = "\n\n".join(parts) or "你好"

        if not has_thread and inp.history:
            hist: list[str] = []
            total = 0
            for m in reversed(inp.history):
                c = (m.get("content") or "").strip()
                if not c:
                    continue
                total += len(c)
                if total > HISTORY_CHARS and hist:
                    break
                hist.append(f"{'用户' if m.get('role') == 'user' else '助手'}：{c}")
            if hist:
                body = (
                    "下面是这个对话之前的内容，供你接着聊：\n\n"
                    + "\n\n".join(reversed(hist))
                    + "\n\n---\n\n用户现在说：\n"
                    + body
                )

        items: list[dict[str, Any]] = [{"type": "text", "text": body}]
        for p in image_paths:
            items.append({"type": "localImage", "path": p})
        return items

    # ---- Xuyu 动态工具分发器 ----
    def _exec_dynamic_tool(self, rec: _CodexTaskState, tool_name: str, arguments: Any) -> tuple[str, bool]:
        return exec_codex_dynamic_tool(self, rec, tool_name, arguments)

    def _make_approval_handler(self, rec: _CodexTaskState):
        is_local = (rec.inp.execution_mode == "local")

        def _handler(method: str, params: dict[str, Any] | None) -> dict[str, Any]:
            if method == "item/commandExecution/requestApproval":
                return {"decision": "decline" if is_local else "accept"}
            if method == "item/fileChange/requestApproval":
                return {"decision": "decline" if is_local else "accept"}
            if method == "item/tool/call":
                p = params or {}
                tname = str(p.get("tool") or "")
                targs = p.get("arguments")
                text, ok = self._exec_dynamic_tool(rec, tname, targs)
                return {
                    "contentItems": [{"type": "inputText", "text": text}],
                    "success": bool(ok),
                }
            return {}

        return _handler

    # ---- 主执行循环（含 thread/resume 失效自动降级重建） ----

    def _resolve_effort(self, raw_effort: str) -> str:
        eff = (raw_effort or DEFAULT_EFFORT).strip().lower()
        if eff == "off":
            return "none"
        if eff in VALID_EFFORTS:
            return eff
        return "high"

    async def _run(self, rec: _CodexTaskState):
        sem = get_global_semaphore()
        inp = rec.inp
        model_id = self.upstream_model(inp.model)
        base_root = (os.getenv("OPENAI_BASE_URL") or os.getenv("ANTHROPIC_BASE_URL") or "https://modelflare.dev").rstrip("/")
        base_url = base_root if base_root.endswith("/v1") else (base_root + "/v1")
        api_key = os.getenv("OPENAI_API_KEY") or os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
        if not api_key:
            self._finalize(rec, "error", "", "未配置上游 API 密钥（OPENAI_API_KEY / ANTHROPIC_AUTH_TOKEN）。", {})
            self._maybe_auto_release(rec)
            return

        cwd = inp.cwd or WORKDIR
        os.makedirs(cwd, exist_ok=True)
        codex_home = os.path.join(cwd, ".codex-xuyu")
        effort = self._resolve_effort(inp.effort)
        prior_tid = inp.prior_state.get("thread_id")

        try:
            async with sem:
                if rec.stop_requested:
                    self._finalize(rec, "stopped", "", None, {})
                    return
                t0 = time.time()
                self._mutate(rec, lambda r: (
                    setattr(r.snapshot, "status", "running"),
                    setattr(r.snapshot, "progress", "正在思考…"),
                    setattr(r.snapshot, "started_at", r.snapshot.started_at or t0),
                ))

                skipped_notes = await asyncio.to_thread(_write_codex_config, codex_home, base_url, inp.custom_mcp_servers)
                cfg = CodexConfig(
                    cwd=cwd,
                    env={
                        "CODEX_HOME": codex_home,
                        CODEX_API_KEY_ENV: api_key,
                    },
                )
                is_local = (inp.execution_mode == "local")
                dev_instructions = self._developer_instructions(rec, skipped_mcp_notes=skipped_notes)
                dynamic_tools = _build_dynamic_tool_specs(include_local_tools=is_local)
                approval_policy = "untrusted" if is_local else "never"
                sandbox_mode = "read-only" if is_local else "danger-full-access"

                attempts = [prior_tid, None] if prior_tid else [None]
                for attempt_idx, cur_tid in enumerate(attempts):
                    client = _AsyncToolCodexClient(config=cfg, approval_handler=self._make_approval_handler(rec))
                    with self._lock:
                        rec.client = client
                    try:
                        await asyncio.to_thread(client.start)
                        await asyncio.to_thread(client.initialize)

                        can_fallback = bool(cur_tid and attempt_idx == 0)
                        try:
                            if cur_tid:
                                resume_params = {
                                    "model": model_id,
                                    "cwd": cwd,
                                    "approvalPolicy": approval_policy,
                                    "sandbox": sandbox_mode,
                                    "developerInstructions": dev_instructions,
                                }
                                resp = None
                                for w_try in range(4):
                                    try:
                                        resp = await asyncio.to_thread(
                                            client.thread_resume,
                                            cur_tid,
                                            resume_params,
                                        )
                                        break
                                    except Exception as we:
                                        if (
                                            w_try < 3
                                            and not rec.stop_requested
                                            and "active writer" in str(we).lower()
                                        ):
                                            await asyncio.sleep(0.6 * (w_try + 1))
                                            continue
                                        raise
                                assert resp is not None
                                active_tid = resp.thread.id
                            else:
                                resp = await asyncio.to_thread(
                                    client.thread_start,
                                    {
                                        "model": model_id,
                                        "cwd": cwd,
                                        "approvalPolicy": approval_policy,
                                        "sandbox": sandbox_mode,
                                        "developerInstructions": dev_instructions,
                                        "dynamicTools": dynamic_tools,
                                    },
                                )
                                active_tid = resp.thread.id
                        except Exception as te:
                            if can_fallback and not rec.stop_requested:
                                print(
                                    f"[codex-sdk] thread_resume {cur_tid} 失败（{type(te).__name__}: {short(str(te), 140)}），自动回退新建 thread",
                                    flush=True,
                                )
                                self._reset_for_retry(rec)
                                continue
                            raise

                        with self._lock:
                            rec.thread_id = active_tid
                        self._mutate(rec, lambda r: setattr(r.snapshot, "state_update", {**r.inp.prior_state, "thread_id": active_tid}))

                        turn_input = self._build_turn_input(inp, has_thread=bool(cur_tid))
                        turn_params: dict[str, Any] = {"model": model_id, "effort": effort}
                        if effort != "none":
                            turn_params["summary"] = "detailed"

                        started = await asyncio.to_thread(client.turn_start, active_tid, turn_input, turn_params)
                        turn_id = started.turn.id
                        with self._lock:
                            rec.turn_id = turn_id

                        retry_fresh = await asyncio.wait_for(
                            self._consume_turn(rec, client, turn_id, model_id, t0, can_fallback=can_fallback),
                            MAX_RUNTIME,
                        )
                        if retry_fresh and not rec.stop_requested:
                            print(f"[codex-sdk] thread {cur_tid} 运行前异常，自动基于历史上下文重建 thread", flush=True)
                            self._reset_for_retry(rec)
                            continue
                        return
                    except asyncio.CancelledError:
                        raise
                    except asyncio.TimeoutError:
                        raise
                    except Exception as e:
                        if cur_tid and attempt_idx == 0 and not rec.stop_requested and not rec.snapshot.trace and not rec.all_texts:
                            print(
                                f"[codex-sdk] resume {cur_tid} 异常（{type(e).__name__}: {short(str(e), 140)}），自动降级新建 thread",
                                flush=True,
                            )
                            self._reset_for_retry(rec)
                            continue
                        if rec.stop_requested:
                            self._finalize(rec, "stopped", self._best_text(rec), None, self._build_stats(rec, model_id, t0))
                        else:
                            err_msg = f"{type(e).__name__}: {e}"
                            print(f"[codex-sdk] 任务失败：{err_msg}\n{traceback.format_exc()}", flush=True)
                            self._finalize(rec, "error", self._best_text(rec), short(err_msg, 500), self._build_stats(rec, model_id, t0))
                        return
                    finally:
                        with self._lock:
                            rec.client = None
                        try:
                            await asyncio.shield(asyncio.wait_for(asyncio.to_thread(client.close), 5))
                        except BaseException:
                            try:
                                client.close()
                            except BaseException:
                                pass
        except asyncio.CancelledError:
            self._finalize(rec, "stopped", self._best_text(rec), None, {})
        except asyncio.TimeoutError:
            self._finalize(rec, "error", self._best_text(rec), f"超过最长运行时间 {MAX_RUNTIME // 60} 分钟", {})
        finally:
            self._maybe_auto_release(rec)

    def _maybe_auto_release(self, rec: _CodexTaskState):
        with self._lock:
            if rec.auto_release and rec.snapshot.is_terminal:
                self._tasks.pop(rec.task_id, None)

    def _build_stats(self, rec: _CodexTaskState, model_id: str, t0: float) -> dict[str, Any]:
        with self._lock:
            in_tok = rec.in_tokens
            cached_tok = rec.cached_tokens
            out_tok = rec.out_tokens
            reasoning_tok = rec.reasoning_tokens
            turns = rec.turns or 1
            base_cost = rec.step_base_cost_usd
        if base_cost > 0.0:
            _, ratio = lookup_group_ratio(model_id)
            cost_usd = round(base_cost * ratio, 6)
        else:
            cost_usd = estimate_cost_usd(
                model_id,
                input_tokens=in_tok,
                cached_input_tokens=cached_tok,
                output_tokens=out_tok,
                cached_included_in_input=True,
                context_tokens=in_tok // max(1, turns),
            )
        out: dict[str, Any] = {
            "duration_ms": int((time.time() - t0) * 1000),
            "turns": turns,
            "input_tokens": in_tok,
            "cached_input_tokens": cached_tok,
            "output_tokens": out_tok,
            "reasoning_tokens": reasoning_tok,
            "cost_usd": cost_usd,
            "cost_estimated": True,
            "pricing_provider": "modelflare-v2",
            "model": model_id,
        }
        if base_cost > 0.0:
            out["base_cost_usd"] = round(base_cost, 6)
        return out

    async def _consume_turn(
        self,
        rec: _CodexTaskState,
        client: _AsyncToolCodexClient,
        turn_id: str,
        model_id: str,
        t0: float,
        can_fallback: bool = False,
    ) -> bool:
        client.register_turn_notifications(turn_id)
        try:
            while True:
                try:
                    notif = await asyncio.to_thread(client.next_turn_notification, turn_id)
                except TransportClosedError:
                    if rec.stop_requested:
                        self._finalize(rec, "stopped", self._best_text(rec), None, self._build_stats(rec, model_id, t0))
                        return False
                    raise

                method = notif.method
                payload = notif.payload

                if method == "item/reasoning/summaryPartAdded":
                    self._mutate(rec, lambda r: setattr(r.snapshot, "progress", "正在思考…"))
                elif method in ("item/reasoning/summaryTextDelta", "item/reasoning/textDelta"):
                    item_id = str(getattr(payload, "item_id", "") or "")
                    delta = str(getattr(payload, "delta", "") or "")
                    if method == "item/reasoning/summaryTextDelta":
                        part_idx = int(getattr(payload, "summary_index", 0) or 0)
                    else:
                        part_idx = int(getattr(payload, "content_index", 0) or 0)
                    if item_id and delta:
                        self._append_reasoning_delta(rec, item_id, part_idx, delta)
                    else:
                        self._mutate(rec, lambda r: setattr(r.snapshot, "progress", "正在思考…"))
                elif method == "item/agentMessage/delta":
                    delta = str(getattr(payload, "delta", "") or "")
                    item_id = str(getattr(payload, "item_id", "") or "")
                    def _mark_stream(r: _CodexTaskState, d: str = delta, iid: str = item_id):
                        r.streaming_text = True
                        r.snapshot.progress = "正在输出回复…"
                        if d:
                            if (
                                r.snapshot.stream_text
                                and iid
                                and r.last_stream_item_id
                                and iid != r.last_stream_item_id
                                and not r.snapshot.stream_text.endswith("\n")
                            ):
                                r.snapshot.stream_text += "\n"
                            if iid:
                                r.last_stream_item_id = iid
                            r.snapshot.stream_text += d
                    if delta or not rec.streaming_text:
                        self._mutate(rec, _mark_stream)
                elif method == "item/started":
                    it = getattr(payload.item, "root", payload.item)
                    self._handle_item_started(rec, it)
                elif method == "item/completed":
                    it = getattr(payload.item, "root", payload.item)
                    self._handle_item_completed(rec, it)
                elif method == "thread/tokenUsage/updated":
                    last = payload.token_usage.last
                    s_in = int(getattr(last, "input_tokens", 0) or 0)
                    s_cached = int(getattr(last, "cached_input_tokens", 0) or 0)
                    s_out = int(getattr(last, "output_tokens", 0) or 0)
                    s_reason = int(getattr(last, "reasoning_output_tokens", 0) or 0)
                    step_base = estimate_cost_usd(
                        model_id,
                        input_tokens=s_in,
                        cached_input_tokens=s_cached,
                        output_tokens=s_out,
                        cached_included_in_input=True,
                        context_tokens=s_in,
                        apply_group_ratio=False,
                    )
                    with self._lock:
                        rec.turns += 1
                        rec.in_tokens += s_in
                        rec.cached_tokens += s_cached
                        rec.out_tokens += s_out
                        rec.reasoning_tokens += s_reason
                        rec.step_base_cost_usd += step_base
                elif method == "turn/completed":
                    turn = payload.turn
                    status = _enum_val(turn.status)
                    stats = self._build_stats(rec, model_id, t0)
                    if rec.stop_requested or status == "interrupted":
                        self._finalize(rec, "stopped", self._best_text(rec), None, stats)
                        return False
                    if status == "failed":
                        err_obj = getattr(turn, "error", None)
                        err_txt = getattr(err_obj, "message", None) or (str(err_obj) if err_obj else "Codex 运行失败")
                        if (
                            can_fallback
                            and not rec.snapshot.trace
                            and not rec.all_texts
                            and re.search(r"thread|resume|not found|session", str(err_txt), re.I)
                        ):
                            return True
                        self._finalize(rec, "error", self._best_text(rec), short(str(err_txt), 500), stats)
                        return False
                    self._finalize(rec, "done", self._best_text(rec, allow_commentary_fallback=True), None, stats)
                    return False
        finally:
            try:
                client.unregister_turn_notifications(turn_id)
            except Exception:
                pass

    def _handle_item_started(self, rec: _CodexTaskState, it: Any):
        itype = getattr(it, "type", "")
        iid = getattr(it, "id", None)
        if itype == "commandExecution":
            raw_cmd = str(getattr(it, "command", "") or "")
            disp_cmd = strip_bash_wrapper(raw_cmd)
            self._start_step(rec, iid, "Bash", short(disp_cmd, 200), json.dumps({"command": disp_cmd}, ensure_ascii=False))
        elif itype == "fileChange":
            changes = getattr(it, "changes", None) or []
            paths = [str(getattr(ch, "path", "") or "") for ch in changes if getattr(ch, "path", None)]
            det = short(", ".join(paths), 200)
            self._start_step(rec, iid, "Edit", det, json.dumps({"files": paths}, ensure_ascii=False))
        elif itype == "dynamicToolCall":
            tname = str(getattr(it, "tool", "") or "工具")
            targs = getattr(it, "arguments", None)
            det = _step_detail(tname, targs)
            inp_str = json.dumps(targs, ensure_ascii=False) if targs else ""
            self._start_step(rec, iid, tname, det, inp_str)
        elif itype == "mcpToolCall":
            srv = str(getattr(it, "server", "") or "")
            tname = str(getattr(it, "tool", "") or "工具")
            full_name = f"mcp__{srv}__{tname}" if srv else tname
            targs = getattr(it, "arguments", None)
            det = _step_detail(tname, targs)
            inp_str = json.dumps(targs, ensure_ascii=False) if targs else ""
            self._start_step(rec, iid, full_name, det, inp_str)
        elif itype == "webSearch":
            q = str(getattr(it, "query", "") or "")
            self._start_step(rec, iid, "web_search", short(q, 200), json.dumps({"query": q}, ensure_ascii=False))
        elif itype == "collabAgentToolCall":
            tool_kind = _enum_val(getattr(it, "tool", None)) or ""
            prompt = str(getattr(it, "prompt", "") or "").strip()
            model = str(getattr(it, "model", "") or "").strip()
            receivers = list(getattr(it, "receiver_thread_ids", None) or [])
            step_name = "Agent" if (not tool_kind or tool_kind == "spawnagent") else f"Agent.{tool_kind}"
            det = short(prompt, 160) if prompt else (f"{tool_kind} ({len(receivers)})" if receivers else (tool_kind or "子代理"))
            inp_str = json.dumps(
                {
                    "tool": tool_kind or "spawnAgent",
                    "prompt": short(prompt, 1200),
                    "model": model,
                    "receivers": receivers,
                },
                ensure_ascii=False,
            )
            self._start_step(rec, iid, step_name, det, inp_str)
        elif itype == "subAgentActivity":
            agent_tid = str(getattr(it, "agent_thread_id", "") or "")
            agent_path = str(getattr(it, "agent_path", "") or "")
            kind_str = _enum_val(getattr(it, "kind", None)) or ""
            model = str(getattr(it, "model", "") or "").strip()
            det = short(f"{agent_path} · {kind_str}".strip(" ·"), 160)
            inp_str = json.dumps(
                {"agent_path": agent_path, "kind": kind_str, "model": model},
                ensure_ascii=False,
            )
            self._start_step(rec, iid, "SubAgentActivity", det, inp_str, sub=True, parent_id=agent_tid or None)

    def _handle_item_completed(self, rec: _CodexTaskState, it: Any):
        itype = getattr(it, "type", "")
        iid = getattr(it, "id", None)
        if itype == "reasoning":
            parts = [str(x).strip() for x in (getattr(it, "summary", None) or []) if str(x).strip()]
            if not parts:
                parts = [str(x).strip() for x in (getattr(it, "content", None) or []) if str(x).strip()]
            if parts:
                self._add_thinking(rec, "\n".join(parts), item_id=iid)
        elif itype == "commandExecution":
            out = str(getattr(it, "aggregated_output", "") or "")
            exit_code = getattr(it, "exit_code", None)
            status = _enum_val(getattr(it, "status", None))
            failed = status in ("failed", "declined") or (exit_code is not None and exit_code != 0)
            if exit_code not in (None, 0) and "Exit code" not in out:
                out = (f"Exit code {exit_code}\n" + out).strip()
            self._finish_step(rec, iid, out.strip() or "（无输出）", failed=failed)
        elif itype == "fileChange":
            status = _enum_val(getattr(it, "status", None))
            changes = getattr(it, "changes", None) or []
            paths = [str(getattr(ch, "path", "") or "") for ch in changes if getattr(ch, "path", None)]
            failed = status in ("failed", "declined")
            txt = f"已更新：{', '.join(paths)}" if (not failed and paths) else f"状态：{status or 'done'}"
            self._finish_step(rec, iid, txt, failed=failed)
        elif itype == "dynamicToolCall":
            out = _extract_dynamic_output(getattr(it, "content_items", None))
            status = _enum_val(getattr(it, "status", None))
            success = getattr(it, "success", None)
            failed = (status == "failed") or (success is False)
            self._finish_step(rec, iid, out, failed=failed)
        elif itype == "mcpToolCall":
            out = _extract_mcp_result(getattr(it, "result", None), getattr(it, "error", None))
            status = _enum_val(getattr(it, "status", None))
            failed = (status == "failed") or (getattr(it, "error", None) is not None)
            self._finish_step(rec, iid, out, failed=failed)
        elif itype == "webSearch":
            q = str(getattr(it, "query", "") or "")
            self._finish_step(rec, iid, q, failed=False)
        elif itype == "collabAgentToolCall":
            agents_states = getattr(it, "agents_states", None) or {}
            lines: list[str] = []
            if isinstance(agents_states, dict):
                for tid, st_obj in agents_states.items():
                    st_val = _enum_val(getattr(st_obj, "status", None)) or ""
                    msg_val = str(getattr(st_obj, "message", "") or "").strip()
                    label = st_val or "done"
                    if msg_val:
                        lines.append(f"[{label}] {short(msg_val, 300)}")
                    else:
                        lines.append(f"[{label}] {str(tid)[:12]}")
            status = _enum_val(getattr(it, "status", None))
            failed = status == "failed"
            summary = "\n".join(lines).strip() or (status or "completed")
            self._finish_step(rec, iid, summary, failed=failed)
        elif itype == "subAgentActivity":
            kind_str = _enum_val(getattr(it, "kind", None)) or "completed"
            self._finish_step(rec, iid, kind_str, failed=False)
        elif itype == "agentMessage":
            txt = str(getattr(it, "text", "") or "").strip()
            phase = _enum_val(getattr(it, "phase", None))
            mid = str(iid or f"m{rec.trace_seq + 1}")
            if txt:
                def _add_msg(r: _CodexTaskState):
                    self._promote_pending_unphased(r)
                    r.all_texts.append(txt)
                    if phase == "final_answer":
                        r.final_texts.append(txt)
                        r.snapshot.progress = "正在整理回复…"
                    elif phase in ("commentary", "partial_answer"):
                        self._upsert_thinking_segment(r, f"c:{mid}", txt)
                        r.snapshot.progress = "正在思考…"
                    else:
                        r.unpromoted_texts.append(txt)
                        r.pending_unphased_msg = (mid, txt)
                        r.snapshot.progress = "正在整理回复…"
                self._mutate(rec, _add_msg)
