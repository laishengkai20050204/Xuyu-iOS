"""实时语音快慢双脑调度引擎（VoiceFastEngine）。

架构：
- 快脑（Fast Path）：复用长连接 `aiohttp.ClientSession` 直连 Modelflare `/v1/chat/completions`（默认 `gpt-6-luna`），
  跳过 Agent CLI 子进程冷启动与海量 MCP 工具装载，日常闲聊/问答 ~1.5–2.2s 首字吐出并直灌 CosyVoice。
- 慢脑升级（Slow Path Escalation）：当模型判定需要联网搜索、文件读写、命令执行、MCP、云浏览器、
  生成工件/文档或增删长期记忆时，调用 `delegate_to_xuyu_agent(spoken_ack, task)`：
    1. 立刻向 `stream_text` 写入一句自然短口播（如“好，我帮你查一下。”）消除冷场；
    2. 在同一 Run 与同一 CosyVoice 流内无缝提交给完整双引擎（codex-sdk / claude-sdk）；
    3. 持续转发进度、trace、工件、卡片、流式回复与 `agent_state`（保持会话上下文完全连续）。
- 自动兜底：快脑网络/HTTP 异常且未产出正文时，无感回退给慢脑执行。
"""
from __future__ import annotations

import asyncio
import json
import os
import threading
import time
import uuid
from dataclasses import dataclass, field, replace
from typing import Any

import aiohttp

from backend.config import VOICE_FAST_MODEL, VOICE_SLOW_EFFORT, log
from backend.media_player import PHONE_MEDIA
from backend.pricing import estimate_cost_usd
from . import AgentEngine, AgentInput, AgentSnapshot
from ._common import short

_DELEGATE_TOOL_NAME = "delegate_to_xuyu_agent"
_PLAY_MUSIC_TOOL_NAME = "play_music"
_CONTROL_MUSIC_TOOL_NAME = "control_music"

_FAST_TOOLS: list[dict[str, Any]] = [
    {
        "type": "function",
        "function": {
            "name": _PLAY_MUSIC_TOOL_NAME,
            "description": (
                "直接在用户手机/电脑的絮语内置播放器中搜索并播放单曲、设置或批量追加播放列表，也可同时指定播放模式。"
                "用户说“放一首歌/播放周杰伦的晴天/帮我排个歌单/随机放几首周杰伦的歌/把这首加入队列”时直接调用此工具。"
                "query/queries 必须填具体歌名（或“歌名 歌手”），禁止填“最近热门歌曲/好听的歌”这类泛词；用户要听某歌手热门歌或泛推荐时，由你直接挑选 4–6 首具体代表作填入 queries。"
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "query": {
                        "type": "string",
                        "description": "单曲模式：歌曲名、歌手+歌名、风格关键词或公开音频 URL。",
                    },
                    "queries": {
                        "type": "array",
                        "items": {"type": "string"},
                        "description": "歌单/批量模式：多首歌曲名列表（最多 12 首，如 [\"晴天 周杰伦\", \"七里香 周杰伦\"]）。",
                    },
                    "mode": {
                        "type": "string",
                        "enum": ["play", "enqueue", "replace"],
                        "description": "play 立即播放（默认），enqueue 追加到播放列表，replace 用新歌单替换整个播放列表。",
                    },
                    "play_mode": {
                        "type": "string",
                        "enum": ["list_loop", "sequence", "single_loop", "shuffle"],
                        "description": "可选：同时设置播放模式（list_loop 列表循环、sequence 顺序播放、single_loop 单曲循环、shuffle 随机播放）。",
                    },
                    "spoken_ack": {
                        "type": "string",
                        "description": "立刻说给用户听的一句简短自然口语（如“好呀，我这就给你排好歌单。”）。",
                    },
                },
                "required": ["spoken_ack"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": _CONTROL_MUSIC_TOOL_NAME,
            "description": "控制用户手机/电脑上的絮语内置播放器（暂停、继续、停止、上下首、调音量、跳转进度、切换播放模式、按序号播放、移除歌曲、清空列表、查看状态与歌单）。",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "enum": ["pause", "resume", "stop", "next", "prev", "volume", "seek", "mode", "play_index", "remove", "clear", "status"],
                        "description": "播放控制动作。",
                    },
                    "value": {
                        "type": "number",
                        "description": "可选：volume 传 0~1 或 0~100；seek 传秒数；play_index / remove 传从 1 开始的序号。",
                    },
                    "play_mode": {
                        "type": "string",
                        "enum": ["list_loop", "sequence", "single_loop", "shuffle"],
                        "description": "可选：action=mode 时指定播放模式（list_loop 列表循环 / sequence 顺序播放 / single_loop 单曲循环 / shuffle 随机播放）。",
                    },
                    "query": {
                        "type": "string",
                        "description": "可选：action=remove 时按歌名/歌手关键词移除。",
                    },
                    "spoken_ack": {
                        "type": "string",
                        "description": "立刻说给用户听的一句简短确认（如“好，已切到随机播放。”）。",
                    },
                },
                "required": ["action", "spoken_ack"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": _DELEGATE_TOOL_NAME,
            "description": (
                "当用户请求需要联网搜索或实时信息（天气、新闻、股价、日期查询等）、"
                "读取或写入服务器/本地文件、执行命令、调用 MCP 工具、操作云浏览器、"
                "生成/修改代码文件/表格/活文档/交互工件、或明确要求保存/删除长期记忆时，"
                "必须调用此工具，把任务交给完整的絮语智能体执行。"
            ),
            "parameters": {
                "type": "object",
                "properties": {
                    "spoken_ack": {
                        "type": "string",
                        "description": "在执行工具前立刻说给用户听的一句简短自然口语（4–12个字，如“好，我帮你查一下。”）。",
                    },
                    "task": {
                        "type": "string",
                        "description": "要交给完整智能体执行的任务说明。",
                    },
                },
                "required": ["spoken_ack", "task"],
            },
        },
    }
]


@dataclass
class _FastTaskState:
    task_id: str
    inp: AgentInput
    slow_engine: AgentEngine | None
    snapshot: AgentSnapshot
    runner: asyncio.Task | None = None
    slow_task_id: str | None = None
    stop_requested: bool = False
    http_resp: aiohttp.ClientResponse | None = None


class VoiceFastEngine(AgentEngine):
    id = "voice-fast"

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._tasks: dict[str, _FastTaskState] = {}
        self._sessions: dict[int, aiohttp.ClientSession] = {}

    def handles(self, model: str, tools_mode: str = "full") -> bool:
        return False

    def _get_session(self) -> aiohttp.ClientSession:
        loop = asyncio.get_running_loop()
        key = id(loop)
        sess = self._sessions.get(key)
        if sess is None or sess.closed:
            connector = aiohttp.TCPConnector(limit=16, keepalive_timeout=60, ttl_dns_cache=300)
            timeout = aiohttp.ClientTimeout(total=45, connect=8, sock_read=30)
            sess = aiohttp.ClientSession(connector=connector, timeout=timeout, trust_env=True)
            self._sessions[key] = sess
        return sess

    async def submit(self, inp: AgentInput, *, slow_engine: AgentEngine | None = None) -> str:
        task_id = uuid.uuid4().hex
        snap = AgentSnapshot(task_id=task_id, status="running", rev=1, progress="正在思考…", started_at=time.time())
        rec = _FastTaskState(task_id=task_id, inp=inp, slow_engine=slow_engine, snapshot=snap)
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
            if not rec:
                return
            rec.stop_requested = True
            slow_engine = rec.slow_engine
            slow_tid = rec.slow_task_id
            resp = rec.http_resp
            runner = rec.runner
        if resp is not None and not resp.closed:
            try:
                resp.close()
            except Exception:
                pass
        if slow_engine is not None and slow_tid:
            try:
                await slow_engine.stop(slow_tid)
            except Exception:
                pass
        if runner is not None and not runner.done():
            runner.cancel()

    def release(self, task_id: str) -> None:
        with self._lock:
            rec = self._tasks.pop(task_id, None)
        if rec and rec.slow_engine and rec.slow_task_id:
            try:
                rec.slow_engine.release(rec.slow_task_id)
            except Exception:
                pass

    async def close(self) -> None:
        with self._lock:
            sessions = list(self._sessions.values())
            self._sessions.clear()
        for sess in sessions:
            try:
                if not sess.closed:
                    await sess.close()
            except Exception:
                pass

    def _mutate(self, rec: _FastTaskState, fn) -> None:
        with self._lock:
            fn(rec)
            rec.snapshot.rev += 1

    def _build_messages(self, inp: AgentInput) -> list[dict[str, str]]:
        now_str = time.strftime("%Y-%m-%d %H:%M (%A)")
        sys_parts = [
            f"你是「絮语」，正在与用户进行实时语音通话。当前服务器时间：{now_str}。",
            "回复规范：\n"
            "1. 像熟悉的朋友当面聊天一样自然、松弛、口语化，通常 1–3 句短话就好；适当用自然的口语衔接（比如“嗯”“好呀”“其实”），千万不要像念稿子一样用顿号罗列一堆并列词或写成书面清单，也不要念 Markdown 符号、代码块、表格或 URL。\n"
            "2. 日常闲聊、解释概念、翻译、写简单口头文案、头脑风暴或基于已知记忆回答时，直接开口回复，不要调用工具。\n"
            "3. 只有当需要联网搜索/查实时信息、读写服务器或本地文件、跑命令、调用 MCP 工具、操作云浏览器、生成工件/活文档、或明确要求记住/忘掉某条长期记忆时，才调用 delegate_to_xuyu_agent，并填一句 4–12 字的自然口播 spoken_ack（例如“好，我帮你查一下。”）。",
        ]
        if inp.memory_enabled and inp.memory_context:
            sys_parts.append(inp.memory_context[:2400])
        if inp.system_prompt:
            sys_parts.append("【用户附加设定】\n" + inp.system_prompt[:1200])

        msgs: list[dict[str, str]] = [{"role": "system", "content": "\n\n".join(sys_parts)}]
        hist = inp.history[-16:] if inp.history else []
        for h in hist:
            role = "user" if h.get("role") == "user" else "assistant"
            content = str(h.get("content") or "").strip()
            if not content:
                continue
            if len(content) > 1200:
                content = content[:1200] + "…"
            msgs.append({"role": role, "content": content})

        msgs.append({"role": "user", "content": (inp.text or "").strip()})
        return msgs

    async def _run_fast_http(self, rec: _FastTaskState) -> tuple[str, dict | None, dict]:
        """返回 (assistant_text, tool_call_or_none, usage_dict)。"""
        base_root = (
            os.getenv("OPENAI_BASE_URL")
            or os.getenv("ANTHROPIC_BASE_URL")
            or "https://modelflare.dev"
        ).rstrip("/")
        base_url = base_root[:-3] if base_root.endswith("/v1") else base_root
        token = (
            os.getenv("OPENAI_API_KEY")
            or os.getenv("ANTHROPIC_AUTH_TOKEN")
            or os.getenv("ANTHROPIC_API_KEY")
            or ""
        )
        if not token:
            raise RuntimeError("未配置 Modelflare API 密钥。")

        payload: dict[str, Any] = {
            "model": VOICE_FAST_MODEL,
            "stream": True,
            "stream_options": {"include_usage": True},
            "messages": self._build_messages(rec.inp),
            "max_tokens": 600,
            "tools": _FAST_TOOLS,
            "tool_choice": "auto",
        }
        headers = {
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
        }

        sess = self._get_session()
        text_parts: list[str] = []
        tc_map: dict[int, dict[str, str]] = {}
        usage: dict[str, int] = {}

        async with sess.post(f"{base_url}/v1/chat/completions", json=payload, headers=headers) as resp:
            with self._lock:
                rec.http_resp = resp
            try:
                if resp.status >= 400:
                    err_body = (await resp.text())[:240]
                    raise RuntimeError(f"HTTP {resp.status}: {err_body}")
                buf = ""
                async for chunk in resp.content.iter_any():
                    if rec.stop_requested:
                        break
                    buf += chunk.decode("utf-8", errors="ignore")
                    while "\n" in buf:
                        line, buf = buf.split("\n", 1)
                        line = line.strip()
                        if not line.startswith("data:"):
                            continue
                        ds = line[5:].strip()
                        if ds == "[DONE]":
                            break
                        try:
                            ev = json.loads(ds)
                        except ValueError:
                            continue
                        if isinstance(ev.get("usage"), dict):
                            u = ev["usage"]
                            usage = {
                                "input_tokens": int(u.get("prompt_tokens") or 0),
                                "output_tokens": int(u.get("completion_tokens") or 0),
                                "cached_input_tokens": int(((u.get("prompt_tokens_details") or {}).get("cached_tokens")) or 0),
                            }
                        for ch in ev.get("choices") or []:
                            delta = ch.get("delta") or {}
                            d_txt = delta.get("content") or ""
                            if d_txt:
                                text_parts.append(d_txt)
                                self._mutate(rec, lambda r, dt=d_txt: (
                                    setattr(r.snapshot, "stream_text", r.snapshot.stream_text + dt),
                                    setattr(r.snapshot, "progress", "正在输出回复…"),
                                ))
                            for tc in delta.get("tool_calls") or []:
                                idx = int(tc.get("index") or 0)
                                slot = tc_map.setdefault(idx, {"name": "", "arguments": ""})
                                fn = tc.get("function") or {}
                                if fn.get("name"):
                                    slot["name"] += str(fn["name"])
                                if fn.get("arguments"):
                                    slot["arguments"] += str(fn["arguments"])
            finally:
                with self._lock:
                    rec.http_resp = None

        chosen_tc: dict | None = None
        if tc_map:
            first_tc = tc_map[min(tc_map.keys())]
            chosen_tc = first_tc
        return "".join(text_parts).strip(), chosen_tc, usage

    def _fast_stats(self, usage: dict[str, int], t0: float) -> dict[str, Any]:
        in_tok = int(usage.get("input_tokens") or 0)
        cached_tok = int(usage.get("cached_input_tokens") or 0)
        out_tok = int(usage.get("output_tokens") or 0)
        cost = estimate_cost_usd(
            VOICE_FAST_MODEL,
            input_tokens=in_tok,
            cached_input_tokens=cached_tok,
            output_tokens=out_tok,
            cached_included_in_input=True,
            context_tokens=in_tok,
        )
        return {
            "model": VOICE_FAST_MODEL,
            "engine": self.id,
            "elapsed_ms": max(0, int((time.monotonic() - t0) * 1000)),
            "input_tokens": in_tok,
            "cached_input_tokens": cached_tok,
            "output_tokens": out_tok,
            "cost_usd": cost,
            "turns": 1,
        }

    async def _delegate_to_slow(
        self,
        rec: _FastTaskState,
        spoken_ack: str,
        task_desc: str,
        fast_usage: dict[str, int],
        t0: float,
    ) -> None:
        slow_engine = rec.slow_engine
        if slow_engine is None:
            raise RuntimeError("没有可用的完整智能体引擎。")

        ack = (spoken_ack or "").strip() or "好，我来处理一下。"
        if not rec.snapshot.stream_text.strip():
            self._mutate(rec, lambda r: (
                setattr(r.snapshot, "stream_text", ack + "\n"),
                setattr(r.snapshot, "progress", "正在调用完整智能体…"),
            ))
        else:
            self._mutate(rec, lambda r: setattr(r.snapshot, "progress", "正在调用完整智能体…"))

        delegate_step = {
            "id": "voice_delegate",
            "kind": "step",
            "name": "完整智能体",
            "detail": short(task_desc or rec.inp.text, 160),
            "input": "",
            "sub": False,
            "result": None,
            "failed": False,
            "running": True,
        }
        self._mutate(rec, lambda r: r.snapshot.trace.append(dict(delegate_step)))

        slow_inp = replace(
            rec.inp,
            effort=VOICE_SLOW_EFFORT or "low",
            voice_mode=True,
        )
        slow_tid = await slow_engine.submit(slow_inp)
        with self._lock:
            rec.slow_task_id = slow_tid

        slow_stream_pos = 0
        try:
            while not rec.stop_requested:
                snap = slow_engine.query(slow_tid)
                if snap is None:
                    break

                def _sync_from_slow(r: _FastTaskState, s: AgentSnapshot = snap):
                    nonlocal slow_stream_pos
                    if s.progress:
                        r.snapshot.progress = s.progress
                    merged_trace = [dict(delegate_step)]
                    for item in s.trace:
                        merged_trace.append(dict(item))
                    if s.is_terminal:
                        merged_trace[0]["running"] = False
                        merged_trace[0]["failed"] = (s.status == "error")
                    r.snapshot.trace = merged_trace
                    r.snapshot.artifacts = list(s.artifacts)
                    r.snapshot.cards = [dict(c) for c in s.cards]
                    if len(s.stream_text) > slow_stream_pos:
                        was_first_slow = (slow_stream_pos == 0)
                        delta = s.stream_text[slow_stream_pos:]
                        slow_stream_pos = len(s.stream_text)
                        if was_first_slow and r.snapshot.stream_text and not r.snapshot.stream_text.endswith("\n") and not delta.startswith("\n"):
                            r.snapshot.stream_text += "\n"
                        r.snapshot.stream_text += delta
                    elif len(s.stream_text) < slow_stream_pos:
                        slow_stream_pos = len(s.stream_text)

                self._mutate(rec, _sync_from_slow)

                if snap.is_terminal:
                    merged_stats = dict(snap.stats or {})
                    if fast_usage:
                        fast_st = self._fast_stats(fast_usage, t0)
                        merged_stats["fast_brain_model"] = VOICE_FAST_MODEL
                        merged_stats["cost_usd"] = float(merged_stats.get("cost_usd") or 0.0) + float(fast_st.get("cost_usd") or 0.0)
                        merged_stats["input_tokens"] = int(merged_stats.get("input_tokens") or 0) + int(fast_st["input_tokens"])
                        merged_stats["output_tokens"] = int(merged_stats.get("output_tokens") or 0) + int(fast_st["output_tokens"])
                    merged_stats["elapsed_ms"] = max(0, int((time.monotonic() - t0) * 1000))

                    final_content = (snap.content or "").strip()
                    if ack and final_content and not final_content.startswith(ack):
                        combined_content = final_content
                    else:
                        combined_content = final_content or ack

                    def _fin(r: _FastTaskState, s: AgentSnapshot = snap):
                        r.snapshot.status = s.status
                        r.snapshot.content = combined_content
                        r.snapshot.error = s.error
                        r.snapshot.state_update = dict(s.state_update) if s.state_update is not None else None
                        r.snapshot.stats = merged_stats
                        r.snapshot.progress = ""
                        r.snapshot.finished_at = time.time()

                    self._mutate(rec, _fin)
                    return

                await asyncio.sleep(0.05)

            if rec.stop_requested:
                try:
                    await slow_engine.stop(slow_tid)
                except Exception:
                    pass
                self._mutate(rec, lambda r: (
                    setattr(r.snapshot, "status", "stopped"),
                    setattr(r.snapshot, "content", r.snapshot.stream_text.strip() or "（已停止）"),
                    setattr(r.snapshot, "progress", ""),
                    setattr(r.snapshot, "finished_at", time.time()),
                ))
        finally:
            with self._lock:
                rec.slow_task_id = None
            try:
                slow_engine.release(slow_tid)
            except Exception:
                pass

    async def _run(self, rec: _FastTaskState) -> None:
        t0 = time.monotonic()
        try:
            text, tc, usage = await self._run_fast_http(rec)
            if rec.stop_requested:
                self._mutate(rec, lambda r: (
                    setattr(r.snapshot, "status", "stopped"),
                    setattr(r.snapshot, "content", text or "（已停止）"),
                    setattr(r.snapshot, "progress", ""),
                    setattr(r.snapshot, "finished_at", time.time()),
                ))
                return

            if tc and tc.get("name") in (_PLAY_MUSIC_TOOL_NAME, _CONTROL_MUSIC_TOOL_NAME):
                tname = str(tc.get("name"))
                args: dict[str, Any] = {}
                try:
                    parsed = json.loads(tc.get("arguments") or "{}")
                    if isinstance(parsed, dict):
                        args = parsed
                except ValueError:
                    pass
                spoken_ack = str(args.get("spoken_ack") or "").strip() or (
                    "好呀，我马上帮你找这首歌。" if tname == _PLAY_MUSIC_TOOL_NAME else "好的。"
                )
                step_item = {
                    "id": "voice_media",
                    "kind": "step",
                    "name": "播放手机音乐" if tname == _PLAY_MUSIC_TOOL_NAME else "控制手机播放",
                    "detail": short(str(args.get("query") or args.get("action") or ""), 80),
                    "input": "",
                    "sub": False,
                    "result": None,
                    "failed": False,
                    "running": True,
                }
                def _start_media(r: _FastTaskState, ack=spoken_ack, it=step_item):
                    # 绝不覆写已流式输出的 stream_text，避免 TTS 把同一句念两遍
                    if not (r.snapshot.stream_text or "").strip():
                        r.snapshot.stream_text = ack
                    r.snapshot.trace.append(dict(it))
                    r.snapshot.progress = "播放手机音乐" if tname == _PLAY_MUSIC_TOOL_NAME else "控制手机播放"
                self._mutate(rec, _start_media)

                if tname == _PLAY_MUSIC_TOOL_NAME:
                    raw_qs = args.get("queries")
                    qs = raw_qs if isinstance(raw_qs, list) else None
                    ok, msg, _track = await asyncio.to_thread(
                        PHONE_MEDIA.play_music,
                        rec.inp.user_id,
                        str(args.get("query") or ""),
                        mode=str(args.get("mode") or "play"),
                        queries=qs,
                        play_mode=(str(args.get("play_mode")) if args.get("play_mode") else None),
                    )
                    extra_text = "" if ok else msg
                else:
                    raw_val = args.get("value")
                    val = float(raw_val) if isinstance(raw_val, (int, float)) else None
                    act_name = str(args.get("action") or "pause")
                    ok, msg = await asyncio.to_thread(
                        PHONE_MEDIA.control_music,
                        rec.inp.user_id,
                        act_name,
                        value=val,
                        play_mode=(str(args.get("play_mode")) if args.get("play_mode") else None),
                        query=(str(args.get("query")) if args.get("query") else None),
                    )
                    extra_text = msg if (act_name.lower() == "status" or not ok) else ""

                step_done = dict(step_item)
                step_done["running"] = False
                step_done["failed"] = not ok
                step_done["result"] = msg
                stats = self._fast_stats(usage, t0)
                log(f"[voice-fast] media tool={tname} ok={ok} elapsed_ms={stats['elapsed_ms']} msg={msg!r}")

                def _finish_media(r: _FastTaskState, extra=extra_text, sd=step_done):
                    existing = (r.snapshot.stream_text or "").strip()
                    if extra:
                        if existing and extra not in existing:
                            r.snapshot.stream_text = existing + "\n" + extra
                        elif not existing:
                            r.snapshot.stream_text = extra
                    final_content = (r.snapshot.stream_text or "").strip()
                    r.snapshot.trace = [sd]
                    r.snapshot.status = "done"
                    r.snapshot.content = final_content
                    r.snapshot.stats = stats
                    r.snapshot.progress = ""
                    r.snapshot.finished_at = time.time()

                self._mutate(rec, _finish_media)
                return

            if tc and tc.get("name") == _DELEGATE_TOOL_NAME:
                spoken_ack = "好，我来处理一下。"
                task_desc = rec.inp.text
                try:
                    args = json.loads(tc.get("arguments") or "{}")
                    if isinstance(args, dict):
                        spoken_ack = str(args.get("spoken_ack") or spoken_ack).strip()
                        task_desc = str(args.get("task") or task_desc).strip()
                except ValueError:
                    pass
                log(f"[voice-fast] escalate -> slow_engine ({getattr(rec.slow_engine, 'id', '?')}) ack={spoken_ack!r} task={short(task_desc, 80)!r}")
                await self._delegate_to_slow(rec, spoken_ack, task_desc, usage, t0)
                return

            if not text and rec.slow_engine is not None:
                log("[voice-fast] empty fast reply, falling back to slow_engine")
                await self._delegate_to_slow(rec, "好，我想一下。", rec.inp.text, usage, t0)
                return

            stats = self._fast_stats(usage, t0)
            log(f"[voice-fast] direct model={VOICE_FAST_MODEL} elapsed_ms={stats['elapsed_ms']} len={len(text)}")
            self._mutate(rec, lambda r: (
                setattr(r.snapshot, "status", "done"),
                setattr(r.snapshot, "content", text),
                setattr(r.snapshot, "stats", stats),
                setattr(r.snapshot, "progress", ""),
                setattr(r.snapshot, "finished_at", time.time()),
            ))
        except asyncio.CancelledError:
            self._mutate(rec, lambda r: (
                setattr(r.snapshot, "status", "stopped"),
                setattr(r.snapshot, "content", r.snapshot.stream_text.strip() or "（已停止）"),
                setattr(r.snapshot, "progress", ""),
                setattr(r.snapshot, "finished_at", time.time()),
            ))
        except Exception as e:
            log(f"[voice-fast] error: {type(e).__name__}: {e}")
            if rec.slow_engine is not None and not rec.snapshot.stream_text.strip() and not rec.stop_requested:
                try:
                    await self._delegate_to_slow(rec, "稍等，我帮你看一下。", rec.inp.text, {}, t0)
                    return
                except Exception as se:
                    e = se
            self._mutate(rec, lambda r, err=str(e): (
                setattr(r.snapshot, "status", "error"),
                setattr(r.snapshot, "content", r.snapshot.stream_text.strip()),
                setattr(r.snapshot, "error", short(err, 400)),
                setattr(r.snapshot, "progress", ""),
                setattr(r.snapshot, "finished_at", time.time()),
            ))
