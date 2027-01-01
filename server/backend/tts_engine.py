"""阿里云百炼 DashScope CosyVoice 双向流式 TTS 引擎。

特性：
- 使用原生 `websockets` 直连 DashScope Duplex WebSocket (`run-task` -> `continue-task` -> `finish-task`)；
- 每次 Run 只建立一条 WebSocket，将智能体逐字吐出的文本流实时清洗并灌入同一合成会话，
  以 ~200ms TTFA 连续产出 24kHz Int16 单声道 PCM 分块；
- 严格维护 1 字节奇数对齐缓冲，保证客户端每个 `Int16Array` / `AVAudioPCMBuffer` 分块零杂音。
"""
from __future__ import annotations

import asyncio
import base64
import json
import re
import threading
import time
import uuid
from typing import AsyncGenerator

import websockets

from .config import (
    DASHSCOPE_API_KEY,
    DASHSCOPE_WS_URL,
    TTS_DEFAULT_VOICE,
    TTS_MODEL,
    log,
)

# 均已在 cosyvoice-v3-flash 上实测通过（TTFA 193–284ms）
COSYVOICE_VOICES: list[dict[str, str]] = [
    {"id": "longxiaoxia_v3", "name": "晓夏", "description": "温润亲切 · 女声"},
    {"id": "longanwen_v3", "name": "安温", "description": "自然对话 · 女声"},
    {"id": "longxiaochun_v3", "name": "晓淳", "description": "知性柔和 · 女声"},
    {"id": "longyue_v3", "name": "龙悦", "description": "轻快自然 · 女声"},
    {"id": "longwan_v3", "name": "龙婉", "description": "温柔舒缓 · 女声"},
    {"id": "longanhuan", "name": "安欢", "description": "欢快口语 · 女声"},
    {"id": "longshu_v3", "name": "龙书", "description": "沉稳清晰 · 男声"},
    {"id": "longcheng_v3", "name": "龙诚", "description": "醇厚磁性 · 男声"},
    {"id": "longanyang", "name": "安阳", "description": "阳光自然 · 男声"},
]

_KNOWN_VOICE_IDS = {v["id"] for v in COSYVOICE_VOICES}
_VOICE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{1,63}$")
_FLUSH_PUNCT = set("，。！？；：、,.!?;:\n")
_URL_RE = re.compile(r"https?://\S+")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\((?:https?://|mailto:|/)[^)]+\)")
_TABLE_SEP_RE = re.compile(r"(?m)^[ \t]*\|?(?:[ \t]*:?-{2,}:?[ \t]*\|)+[ \t]*:?-{2,}:?[ \t]*\|?[ \t]*$")
_LIST_PREFIX_RE = re.compile(r"(?m)^[ \t]*(?:#{1,6}[ \t]+|>[ \t]*|[-*+][ \t]+|\d+\.[ \t]+)")
_MD_INLINE_RE = re.compile(r"[`*]+|~~")
_WS_COLLAPSE_RE = re.compile(r"[ \t]{2,}")
_NL_COLLAPSE_RE = re.compile(r"\n{2,}")

_PCM_EMIT_BYTES = 6400  # 24kHz * 2B * 0.133s ≈ 6.4KB（低延迟且低 SSE 帧开销）
_MAX_TTS_TEXT = 4000


def get_voices_payload() -> dict:
    return {
        "enabled": bool(DASHSCOPE_API_KEY),
        "model": TTS_MODEL,
        "default_voice": resolve_voice(TTS_DEFAULT_VOICE),
        "voices": list(COSYVOICE_VOICES),
    }


def resolve_voice(voice: str | None) -> str:
    cand = (voice or "").strip()
    if cand in _KNOWN_VOICE_IDS:
        return cand
    if cand and _VOICE_ID_RE.match(cand):
        return cand
    if TTS_DEFAULT_VOICE in _KNOWN_VOICE_IDS or (TTS_DEFAULT_VOICE and _VOICE_ID_RE.match(TTS_DEFAULT_VOICE)):
        return TTS_DEFAULT_VOICE
    return "longxiaoxia_v3"


def _clamp_rate(rate: float | int | str | None) -> float:
    try:
        r = float(rate if rate is not None else 1.0)
    except (TypeError, ValueError):
        return 1.0
    return max(0.5, min(2.0, r))


def _sanitize_segment(text: str) -> str:
    if not text:
        return ""
    s = _MD_LINK_RE.sub(r"\1", text)
    s = _URL_RE.sub("", s)
    s = _TABLE_SEP_RE.sub("", s)
    s = _LIST_PREFIX_RE.sub("", s)
    s = _MD_INLINE_RE.sub("", s)
    s = s.replace("|", " ")
    s = _WS_COLLAPSE_RE.sub(" ", s)
    s = _NL_COLLAPSE_RE.sub("，", s)
    return s


class SpokenTextFilter:
    """将流式 Markdown 增量清洗为适合实时朗读的口语文本。"""

    def __init__(self) -> None:
        self._buf = ""
        self._in_code = False
        self._announced_code = False

    def feed(self, delta: str) -> str:
        if not delta:
            return ""
        self._buf += delta
        return self._drain(final=False)

    def finish(self) -> str:
        return self._drain(final=True)

    def _drain(self, *, final: bool) -> str:
        out_parts: list[str] = []
        while self._buf:
            if self._in_code:
                idx = self._buf.find("```")
                if idx == -1:
                    # 保留最多 2 个末尾反引号，防止跨分块截断围栏
                    if len(self._buf) > 2 and not final:
                        self._buf = self._buf[-2:] if self._buf.endswith("`") else ""
                    elif final:
                        self._buf = ""
                    break
                self._buf = self._buf[idx + 3:]
                self._in_code = False
                self._announced_code = False
                continue

            fence = self._buf.find("```")
            if fence != -1:
                before = self._buf[:fence]
                if before:
                    out_parts.append(_sanitize_segment(before))
                if not self._announced_code:
                    out_parts.append(" 代码已放在屏幕上。")
                    self._announced_code = True
                self._buf = self._buf[fence + 3:]
                self._in_code = True
                continue

            if not final:
                # 暂存可能未闭合的围栏、行内链接或 URL
                hold = 0
                tail_ticks = len(self._buf) - len(self._buf.rstrip("`"))
                if 0 < tail_ticks < 3:
                    hold = max(hold, tail_ticks)

                last_bracket = self._buf.rfind("[")
                if last_bracket != -1 and len(self._buf) - last_bracket < 80:
                    close_paren = self._buf.find(")", last_bracket)
                    if close_paren == -1:
                        hold = max(hold, len(self._buf) - last_bracket)

                last_http = max(self._buf.rfind("http://"), self._buf.rfind("https://"))
                if last_http != -1 and len(self._buf) - last_http < 200:
                    tail_after = self._buf[last_http:]
                    if not any(ch.isspace() or ch in ")]}>，。！？；、" for ch in tail_after):
                        hold = max(hold, len(tail_after))

                if hold > 0:
                    emit_part = self._buf[:-hold]
                    self._buf = self._buf[-hold:]
                    if emit_part:
                        out_parts.append(_sanitize_segment(emit_part))
                    break

                # 行首可能出现不完整的列表/标题/表格分隔符，只在安全处放行
                nl = self._buf.rfind("\n")
                if nl != -1 and len(self._buf) - nl < 40 and self._buf[nl + 1:].lstrip().startswith(("#", "|", "-", "*", ">")):
                    emit_part = self._buf[:nl + 1]
                    self._buf = self._buf[nl + 1:]
                    if emit_part:
                        out_parts.append(_sanitize_segment(emit_part))
                    break

            out_parts.append(_sanitize_segment(self._buf))
            self._buf = ""

        merged = "".join(out_parts)
        return _WS_COLLAPSE_RE.sub(" ", merged)


def clean_spoken_text(text: str) -> str:
    flt = SpokenTextFilter()
    return (flt.feed(text or "") + flt.finish()).strip()


def _missing_terminal_tail(emitted: str, final_text: str) -> str:
    """计算终态正文相较已推流文本仍缺失的尾部片段，避免提前截断或重复朗读。"""
    if not final_text:
        return ""
    if not emitted:
        return final_text
    if final_text.startswith(emitted):
        return final_text[len(emitted):]
    if final_text in emitted:
        return ""
    norm_emitted = "".join(emitted.split())
    norm_final = "".join(final_text.split())
    if norm_final and norm_final in norm_emitted:
        return ""
    norm_spoken_emitted = "".join(clean_spoken_text(emitted).split())
    norm_spoken_final = "".join(clean_spoken_text(final_text).split())
    if norm_spoken_final and norm_spoken_final in norm_spoken_emitted:
        return ""
    if "\n" in emitted:
        first_sub = emitted.split("\n", 1)[1]
        if first_sub and final_text.startswith(first_sub):
            return final_text[len(first_sub):]
        last_sub = emitted.rsplit("\n", 1)[1]
        if last_sub and final_text.startswith(last_sub):
            return final_text[len(last_sub):]
    max_k = min(len(emitted), len(final_text))
    for k in range(max_k, 0, -1):
        if emitted.endswith(final_text[:k]):
            return final_text[k:]
    return final_text


def _build_run_task_msg(task_id: str, *, voice: str, fmt: str, sample_rate: int, rate: float) -> str:
    return json.dumps({
        "header": {"action": "run-task", "task_id": task_id, "streaming": "duplex"},
        "payload": {
            "task_group": "audio",
            "task": "tts",
            "function": "SpeechSynthesizer",
            "model": TTS_MODEL,
            "parameters": {
                "text_type": "PlainText",
                "voice": voice,
                "format": fmt,
                "sample_rate": sample_rate,
                "volume": 70,
                "rate": rate,
                "pitch": 1.0,
            },
            "input": {},
        },
    }, ensure_ascii=False)


def _build_continue_msg(task_id: str, text: str) -> str:
    return json.dumps({
        "header": {"action": "continue-task", "task_id": task_id, "streaming": "duplex"},
        "payload": {"input": {"text": text}},
    }, ensure_ascii=False)


def _build_finish_msg(task_id: str) -> str:
    return json.dumps({
        "header": {"action": "finish-task", "task_id": task_id, "streaming": "duplex"},
        "payload": {"input": {}},
    }, ensure_ascii=False)


async def synthesize_once(
    text: str,
    *,
    voice: str = "",
    rate: float = 1.0,
    fmt: str = "mp3",
    sample_rate: int = 24000,
) -> bytes:
    if not DASHSCOPE_API_KEY:
        raise RuntimeError("后端未配置阿里云百炼 DASHSCOPE_API_KEY。")
    cleaned = clean_spoken_text(text)[:_MAX_TTS_TEXT]
    if not cleaned:
        raise ValueError("待合成的文本为空。")
    voice_id = resolve_voice(voice)
    out_fmt = fmt.lower().strip() if fmt else "mp3"
    if out_fmt not in ("mp3", "pcm", "wav"):
        out_fmt = "mp3"
    sr = 24000 if int(sample_rate or 24000) not in (8000, 16000, 22050, 24000, 48000) else int(sample_rate or 24000)
    spd = _clamp_rate(rate)
    tid = uuid.uuid4().hex
    headers = {"Authorization": f"Bearer {DASHSCOPE_API_KEY}"}

    audio = bytearray()
    async with websockets.connect(
        DASHSCOPE_WS_URL,
        additional_headers=headers,
        open_timeout=8,
        close_timeout=3,
        max_size=8 * 1024 * 1024,
    ) as ws:
        await ws.send(_build_run_task_msg(tid, voice=voice_id, fmt=out_fmt, sample_rate=sr, rate=spd))
        while True:
            msg = await asyncio.wait_for(ws.recv(), timeout=20)
            if isinstance(msg, bytes):
                audio.extend(msg)
                continue
            ev = json.loads(msg)
            hdr = ev.get("header") or {}
            event = hdr.get("event")
            if event == "task-started":
                await ws.send(_build_continue_msg(tid, cleaned))
                await ws.send(_build_finish_msg(tid))
            elif event == "task-finished":
                break
            elif event == "task-failed":
                code = hdr.get("error_code") or "ERR"
                emsg = hdr.get("error_message") or "语音合成失败"
                raise RuntimeError(f"CosyVoice 合成失败（{code}）：{emsg}")
    if not audio:
        raise RuntimeError("CosyVoice 未返回音频数据。")
    return bytes(audio)


async def stream_run_voice(
    store,
    run_id: str,
    *,
    voice: str = "",
    rate: float = 1.0,
    sample_rate: int = 24000,
    cancel_event: threading.Event | None = None,
) -> AsyncGenerator[tuple[str, dict], None]:
    """监听指定 Run 的流式文本 delta，并经单条 CosyVoice 双向流 WebSocket 实时吐出 PCM 音频分块。"""
    voice_id = resolve_voice(voice)
    spd = _clamp_rate(rate)
    sr = 24000 if int(sample_rate or 24000) not in (16000, 22050, 24000) else int(sample_rate or 24000)
    tts_enabled = bool(DASHSCOPE_API_KEY)

    yield ("meta", {
        "run_id": run_id,
        "voice": voice_id,
        "model": TTS_MODEL,
        "sample_rate": sr,
        "channels": 1,
        "format": "pcm_s16le",
        "tts_enabled": tts_enabled,
    })

    if not tts_enabled:
        yield ("error", {"message": "后端未配置阿里云百炼 DASHSCOPE_API_KEY，仅返回实时字幕。"})

    def _is_cancelled() -> bool:
        return bool(cancel_event is not None and cancel_event.is_set())

    text_filter = SpokenTextFilter()
    pending_tts = ""
    last_tts_send = time.monotonic()
    sent_raw_len = 0
    emitted_text = ""
    last_progress_key: tuple[str, int] | None = None

    from .media_player import PHONE_MEDIA
    media_seq = PHONE_MEDIA.current_seq(store.user_id)

    ws = None
    ws_tid = ""
    ws_started = False
    ws_finished = False
    ws_failed_err: str | None = None
    ws_task_done = False
    recv_task: asyncio.Task | None = None
    prewarm_task: asyncio.Task | None = None
    audio_q: asyncio.Queue = asyncio.Queue(maxsize=256)
    pcm_buf = bytearray()
    audio_seq = 0
    run_terminal = False
    terminal_status = "done"
    terminal_content = ""
    terminal_error: str | None = None

    async def _close_ws() -> None:
        nonlocal ws, recv_task
        if recv_task is not None and not recv_task.done():
            recv_task.cancel()
            try:
                await asyncio.wait_for(recv_task, timeout=1.5)
            except BaseException:
                pass
        recv_task = None
        if ws is not None:
            try:
                await asyncio.wait_for(ws.close(), timeout=2.0)
            except BaseException:
                pass
            ws = None

    async def _ws_receiver(active_ws) -> None:
        nonlocal ws_task_done, ws_failed_err
        try:
            async for msg in active_ws:
                if _is_cancelled():
                    break
                if isinstance(msg, bytes):
                    await audio_q.put(("pcm", msg))
                else:
                    try:
                        ev = json.loads(msg)
                    except ValueError:
                        continue
                    hdr = ev.get("header") or {}
                    event = hdr.get("event")
                    if event == "task-finished":
                        await audio_q.put(("done", None))
                        break
                    if event == "task-failed":
                        code = hdr.get("error_code") or "ERR"
                        emsg = hdr.get("error_message") or "语音合成失败"
                        ws_failed_err = f"CosyVoice 合成失败（{code}）：{emsg}"
                        await audio_q.put(("err", ws_failed_err))
                        break
        except asyncio.CancelledError:
            pass
        except Exception as e:
            if not _is_cancelled() and not ws_task_done:
                ws_failed_err = f"CosyVoice 连接中断：{type(e).__name__}: {e}"
                await audio_q.put(("err", ws_failed_err))
        finally:
            ws_task_done = True

    async def _reset_ws_for_next_segment() -> None:
        nonlocal ws_started, ws_finished, ws_task_done, ws_failed_err
        await _close_ws()
        ws_started = False
        ws_finished = False
        ws_task_done = False
        ws_failed_err = None

    async def _ensure_ws_open() -> bool:
        nonlocal ws, ws_tid, ws_started, ws_failed_err, recv_task
        if not tts_enabled or ws_failed_err:
            return False
        if ws_started and ws is not None:
            return True
        ws_tid = uuid.uuid4().hex
        headers = {"Authorization": f"Bearer {DASHSCOPE_API_KEY}"}
        try:
            ws = await websockets.connect(
                DASHSCOPE_WS_URL,
                additional_headers=headers,
                open_timeout=8,
                close_timeout=2,
                max_size=8 * 1024 * 1024,
            )
            await ws.send(_build_run_task_msg(ws_tid, voice=voice_id, fmt="pcm", sample_rate=sr, rate=spd))
            while True:
                if _is_cancelled():
                    await _close_ws()
                    return False
                msg = await asyncio.wait_for(ws.recv(), timeout=10)
                if isinstance(msg, bytes):
                    await audio_q.put(("pcm", msg))
                    continue
                ev = json.loads(msg)
                hdr = ev.get("header") or {}
                event = hdr.get("event")
                if event == "task-started":
                    ws_started = True
                    recv_task = asyncio.create_task(_ws_receiver(ws))
                    return True
                if event == "task-failed":
                    code = hdr.get("error_code") or "ERR"
                    emsg = hdr.get("error_message") or "启动合成失败"
                    ws_failed_err = f"CosyVoice 启动失败（{code}）：{emsg}"
                    await _close_ws()
                    return False
        except Exception as e:
            ws_failed_err = f"CosyVoice 连接失败：{type(e).__name__}: {e}"
            log(f"[tts] {ws_failed_err}")
            await _close_ws()
            return False

    async def _flush_tts(force: bool = False) -> tuple[bool, str | None]:
        nonlocal pending_tts, last_tts_send, ws_failed_err
        if not pending_tts.strip() or not tts_enabled or ws_failed_err or ws_finished:
            if not pending_tts.strip() and force:
                pending_tts = ""
            return False, None
        now = time.monotonic()
        stripped_len = len(pending_tts.strip())
        has_punct = any(ch in _FLUSH_PUNCT for ch in pending_tts)
        should_send = (
            force
            or (has_punct and stripped_len >= 4)
            or stripped_len >= 22
            or (stripped_len >= 6 and (now - last_tts_send >= 0.38))
        )
        if not should_send:
            return False, None
        chunk = pending_tts
        pending_tts = ""
        if prewarm_task is not None and not prewarm_task.done():
            try:
                await prewarm_task
            except BaseException:
                pass
        if not await _ensure_ws_open():
            err = ws_failed_err
            return False, err
        try:
            await ws.send(_build_continue_msg(ws_tid, chunk))
            last_tts_send = time.monotonic()
            return True, None
        except Exception as e:
            ws_failed_err = f"CosyVoice 发送失败：{type(e).__name__}: {e}"
            await _close_ws()
            return False, ws_failed_err

    def _drain_audio_events(flush_all: bool = False) -> list[tuple[str, dict]]:
        nonlocal audio_seq, ws_task_done
        events: list[tuple[str, dict]] = []
        while True:
            try:
                kind, data = audio_q.get_nowait()
            except asyncio.QueueEmpty:
                break
            if kind == "pcm" and data:
                pcm_buf.extend(data)
            elif kind == "done":
                ws_task_done = True
            elif kind == "err":
                ws_task_done = True
                if (not run_terminal) and ("timeout" in str(data).lower()):
                    # 工具执行期间 DashScope 空闲超 ~23s，忽略并在下次有新文本时自动重连新段
                    log(f"[tts] idle segment closed cleanly: {data}")
                else:
                    events.append(("error", {"message": str(data)}))
        # 严格保持偶数 2-byte Int16 对齐
        while len(pcm_buf) >= _PCM_EMIT_BYTES:
            emit_len = _PCM_EMIT_BYTES
            chunk = bytes(pcm_buf[:emit_len])
            del pcm_buf[:emit_len]
            audio_seq += 1
            events.append(("audio", {
                "seq": audio_seq,
                "sample_rate": sr,
                "channels": 1,
                "b64": base64.b64encode(chunk).decode("ascii"),
            }))
        if flush_all and len(pcm_buf) >= 2:
            emit_len = len(pcm_buf) - (len(pcm_buf) % 2)
            chunk = bytes(pcm_buf[:emit_len])
            del pcm_buf[:emit_len]
            audio_seq += 1
            events.append(("audio", {
                "seq": audio_seq,
                "sample_rate": sr,
                "channels": 1,
                "b64": base64.b64encode(chunk).decode("ascii"),
            }))
        return events

    try:
        # 并行预热 CosyVoice WebSocket 握手（TLS + run-task），消除首句合成冷启动 ~300–400ms
        if tts_enabled:
            init_row = store.q1("SELECT status FROM runs WHERE id=?", (run_id,))
            if init_row and str(init_row.get("status") or "") in ("running", "queued"):
                prewarm_task = asyncio.create_task(_ensure_ws_open())

        while not _is_cancelled():
            if not run_terminal:
                snap, _ = store.sync_run(run_id)
                if snap is not None:
                    if not snap.is_terminal:
                        step_cnt = sum(1 for it in snap.trace if it.get("kind") == "step")
                        label = snap.progress or ("排队中…" if snap.status == "queued" else "正在处理…")
                        pkey = (label, step_cnt)
                        if pkey != last_progress_key:
                            last_progress_key = pkey
                            yield ("progress", {"label": label, "step_count": step_cnt})

                    full_stream = snap.stream_text or ""
                    if len(full_stream) > sent_raw_len:
                        delta = full_stream[sent_raw_len:]
                        sent_raw_len = len(full_stream)
                        emitted_text += delta
                        yield ("text", {"delta": delta, "full": full_stream})
                        cleaned = text_filter.feed(delta)
                        if cleaned:
                            pending_tts += cleaned

                    if snap.is_terminal:
                        run_terminal = True
                        terminal_status = snap.status
                        terminal_content = (snap.content or "").strip()
                        terminal_error = snap.error
                        missing = _missing_terminal_tail(emitted_text, terminal_content)
                        if missing:
                            emitted_text += missing
                            sent_raw_len = len(emitted_text)
                            yield ("text", {"delta": missing, "full": terminal_content})
                            cleaned = text_filter.feed(missing)
                            if cleaned:
                                pending_tts += cleaned
                        tail = text_filter.finish()
                        if tail:
                            pending_tts += tail
                else:
                    # 内存里已无 live_run，查 DB 状态
                    run_row = store.q1("SELECT * FROM runs WHERE id=?", (run_id,))
                    if not run_row:
                        yield ("error", {"message": "找不到对应的任务。"})
                        return
                    st_val = str(run_row.get("status") or "")
                    if st_val in ("running", "queued"):
                        step_cnt = int(run_row.get("step_count") or 0)
                        label = str(run_row.get("progress_text") or ("排队中…" if st_val == "queued" else "正在启动…"))
                        pkey = (label, step_cnt)
                        if pkey != last_progress_key:
                            last_progress_key = pkey
                            yield ("progress", {"label": label, "step_count": step_cnt})
                    else:
                        run_terminal = True
                        terminal_status = st_val or "done"
                        terminal_error = run_row.get("error")
                        msg_row = store.q1("SELECT content FROM messages WHERE id=?", (run_row.get("asst_msg_id"),))
                        terminal_content = str((msg_row or {}).get("content") or "").strip()
                        missing = _missing_terminal_tail(emitted_text, terminal_content)
                        if missing:
                            emitted_text += missing
                            sent_raw_len = len(emitted_text)
                            yield ("text", {"delta": missing, "full": terminal_content})
                            cleaned = text_filter.feed(missing)
                            if cleaned:
                                pending_tts += cleaned
                        tail = text_filter.finish()
                        if tail:
                            pending_tts += tail

            _, send_err = await _flush_tts(force=run_terminal)
            if send_err:
                yield ("error", {"message": send_err})

            # 长工具运行期间（如快脑说完 spoken_ack 后慢脑执行 20s+），主动结束空闲段避免 DashScope 23s 超时
            if (
                not run_terminal
                and ws_started
                and ws is not None
                and not ws_finished
                and not pending_tts.strip()
                and (time.monotonic() - last_tts_send >= 12.0)
            ):
                try:
                    await ws.send(_build_finish_msg(ws_tid))
                except Exception:
                    pass
                ws_finished = True

            if run_terminal and ws_started and ws is not None and not ws_finished:
                try:
                    await ws.send(_build_finish_msg(ws_tid))
                except Exception as e:
                    if not ws_failed_err:
                        ws_failed_err = f"CosyVoice 结束信号失败：{type(e).__name__}: {e}"
                        yield ("error", {"message": ws_failed_err})
                ws_finished = True

            # 如果 Run 已结束，等待 CosyVoice 把尾部 PCM 全部吐完
            if run_terminal and ws_started and not ws_task_done and not ws_failed_err:
                for ev in _drain_audio_events(flush_all=False):
                    yield ev
                try:
                    kind, data = await asyncio.wait_for(audio_q.get(), timeout=0.25)
                    if kind == "pcm" and data:
                        pcm_buf.extend(data)
                    elif kind == "done":
                        ws_task_done = True
                    elif kind == "err":
                        ws_task_done = True
                        yield ("error", {"message": str(data)})
                except asyncio.TimeoutError:
                    pass
                for ev in _drain_audio_events(flush_all=False):
                    yield ev
                continue

            for ev in _drain_audio_events(flush_all=run_terminal):
                yield ev

            media_seq, new_media_cmds = PHONE_MEDIA.get_commands_after(store.user_id, media_seq)
            if new_media_cmds:
                yield ("media", {"commands": new_media_cmds})

            if not run_terminal and ws_started and (ws_task_done or ws_failed_err):
                await _reset_ws_for_next_segment()

            if run_terminal:
                break

            await asyncio.sleep(0.05)

        if not _is_cancelled():
            media_seq, tail_media_cmds = PHONE_MEDIA.get_commands_after(store.user_id, media_seq)
            if tail_media_cmds:
                yield ("media", {"commands": tail_media_cmds})
            yield ("done", {
                "run_id": run_id,
                "status": terminal_status,
                "content": terminal_content,
                "error": terminal_error,
            })
    finally:
        if prewarm_task is not None and not prewarm_task.done():
            prewarm_task.cancel()
            try:
                await asyncio.wait_for(prewarm_task, timeout=1.0)
            except BaseException:
                pass
        await _close_ws()
