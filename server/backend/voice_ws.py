"""絮语服务器全双工实时语音 WebSocket 网关（组合 2）。

核心能力：
- 单条长连 WebSocket（`wss://xuyu.laiapi.cn:8443/api/v2/voice/ws`），客户端麦克风 16kHz Int16 PCM 100% 永不停麦持续推流；
- 服务端 Silero 神经网络 VAD（per-session，`num_threads=1`）精准区分真人说话、环境噪声与外放歌曲；
- 服务端 sherpa-onnx 流式 Zipformer INT8（zh-en-punct, 480ms）实时逐字输出 `user_partial` 字幕（<150ms）；
- 语义动态停顿等待（思考词/未完结句延长到 1.65s，完整句 0.72s 快速接话）；
- 续句自动合并：AI 尚未开口播音前用户补充说话时，自动中止并撤回半截轮次，将两段合并为完整一句重新提交；
- 双阶段精修：非阻塞调用常驻内存 `SenseVoiceSmall INT8` 做终态标点/术语精修与噪声幻觉过滤；
- 毫秒级真打断（Barge-in）：AI 说话期间检测到连续 220ms 人声立即掐断 LLM + CosyVoice 流并通知客户端停播；
- 二进制音频帧下行：`struct.pack(">II", turn_id, sample_rate) + pcm_s16le`，零 base64 膨胀。
"""
from __future__ import annotations

import asyncio
import io
import json
import os
import struct
import threading
import time
import uuid
import wave
from typing import Any
from urllib.parse import parse_qs, urlsplit

import numpy as np

from .auth import REGISTRY
from .config import DASHSCOPE_API_KEY, TTS_DEFAULT_VOICE, VOICE_WS_LISTEN, log
from .speech_transcriber import call_local_sense_voice
from .tts_engine import stream_run_voice

STREAMING_DIR = os.getenv("XUYU_STREAMING_ASR_DIR", "/opt/xuyu-backend/models/streaming-zh-en")
SILERO_VAD_PATH = os.getenv("XUYU_SILERO_VAD_PATH", "/opt/xuyu-backend/models/silero_vad.onnx")

_SAMPLE_RATE = 16_000
_BYTES_PER_SAMPLE = 2
_VAD_WINDOW_SAMPLES = 512
_VAD_WINDOW_BYTES = _VAD_WINDOW_SAMPLES * _BYTES_PER_SAMPLE  # 32ms @ 16kHz Int16 mono
_PRE_ROLL_BYTES = int(_SAMPLE_RATE * 0.35) * _BYTES_PER_SAMPLE  # 350ms pre-roll
_MIN_UTTERANCE_BYTES = int(_SAMPLE_RATE * 0.30) * _BYTES_PER_SAMPLE  # 300ms min commit
_MAX_UTTERANCE_BYTES = int(_SAMPLE_RATE * 28.0) * _BYTES_PER_SAMPLE  # 28s max turn
_DECODE_STEP_SAMPLES = 1600  # 100ms step for streaming partial decode
_AEC_GRACE_SEC = 0.40
_BARGE_IN_SEC = 0.28
_MERGE_WINDOW_SEC = 5.5

_INCOMPLETE_SUFFIXES = (
    "呃", "嗯", "啊", "额", "那个", "就是", "然后", "但是", "不过", "而且",
    "如果", "因为", "所以", "或者", "还是", "还有", "对了", "帮我", "给我",
    "我想", "我要", "查一下", "看一下", "放一首", "放个", "来一首", "搜索",
    "，", ",", "、", "：", ":", "…", "—",
)
_COMPLETE_ENDINGS = ("。", "？", "！", "?", "!")

_online_lock = threading.Lock()
_online_decode_lock = threading.Lock()
_online_recognizer = None
_online_load_attempted = False

_ws_server = None
_active_sessions: set["VoiceWSSession"] = set()
_store_resolver = None  # callable(user_id) -> UserStore


def _find_model_file(directory: str, prefix: str) -> str:
    if not os.path.isdir(directory):
        return ""
    int8_matches: list[str] = []
    other_matches: list[str] = []
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".onnx") or not name.startswith(prefix):
            continue
        full = os.path.join(directory, name)
        if "int8" in name:
            int8_matches.append(full)
        else:
            other_matches.append(full)
    if int8_matches:
        return int8_matches[0]
    return other_matches[0] if other_matches else ""


def _get_online_recognizer():
    global _online_recognizer, _online_load_attempted
    if _online_recognizer is not None:
        return _online_recognizer
    with _online_lock:
        if _online_recognizer is not None or _online_load_attempted:
            return _online_recognizer
        _online_load_attempted = True
        try:
            import sherpa_onnx

            tokens = os.path.join(STREAMING_DIR, "tokens.txt")
            encoder = _find_model_file(STREAMING_DIR, "encoder")
            decoder = _find_model_file(STREAMING_DIR, "decoder")
            joiner = _find_model_file(STREAMING_DIR, "joiner")
            if not (os.path.isfile(tokens) and encoder and decoder and joiner):
                log(f"[voice-ws] 流式模型不完整，将仅使用 SenseVoice：{STREAMING_DIR}")
                return None
            t0 = time.monotonic()
            _online_recognizer = sherpa_onnx.OnlineRecognizer.from_transducer(
                tokens=tokens,
                encoder=encoder,
                decoder=decoder,
                joiner=joiner,
                num_threads=2,
                sample_rate=_SAMPLE_RATE,
                feature_dim=80,
                decoding_method="greedy_search",
                enable_endpoint_detection=False,
                provider="cpu",
            )
            log(f"[voice-ws] 已加载流式 Zipformer INT8（{(time.monotonic()-t0)*1000:.0f}ms）")
        except Exception as e:
            log(f"[voice-ws] 流式 Zipformer 加载失败，将降级为 SenseVoice：{type(e).__name__}: {e}")
            _online_recognizer = None
        return _online_recognizer


def _create_vad():
    if not os.path.isfile(SILERO_VAD_PATH):
        log(f"[voice-ws] Silero VAD 模型缺失：{SILERO_VAD_PATH}")
        return None
    try:
        import sherpa_onnx

        cfg = sherpa_onnx.VadModelConfig(
            silero_vad=sherpa_onnx.SileroVadModelConfig(
                model=SILERO_VAD_PATH,
                threshold=0.5,
                min_silence_duration=0.30,
                min_speech_duration=0.16,
                window_size=_VAD_WINDOW_SAMPLES,
                max_speech_duration=30.0,
            ),
            sample_rate=_SAMPLE_RATE,
            num_threads=1,
            provider="cpu",
        )
        return sherpa_onnx.VoiceActivityDetector(cfg, buffer_size_in_seconds=60)
    except Exception as e:
        log(f"[voice-ws] Silero VAD 初始化失败：{type(e).__name__}: {e}")
        return None


def _compute_silence_patience(partial_text: str) -> float:
    """根据流式字幕语义完整度动态调整停顿等待时间，避免思考停顿被误截断。"""
    s = (partial_text or "").strip()
    if not s or len(s) <= 3:
        return 1.55
    for suf in _INCOMPLETE_SUFFIXES:
        if s.endswith(suf):
            return 1.65
    if s.endswith(_COMPLETE_ENDINGS) and len(s) >= 5:
        return 0.72
    return 1.05


def _wrap_wav(pcm_bytes: bytes, sample_rate: int = _SAMPLE_RATE) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)
    return buf.getvalue()


def _pcm_to_float32(pcm_bytes: bytes) -> np.ndarray:
    usable = len(pcm_bytes) - (len(pcm_bytes) % 2)
    if usable <= 0:
        return np.zeros(0, dtype=np.float32)
    return np.frombuffer(pcm_bytes[:usable], dtype="<i2").astype(np.float32) / 32768.0


def _merge_utterances(prefix: str, suffix: str) -> str:
    p = (prefix or "").strip()
    s = (suffix or "").strip()
    if not p:
        return s
    if not s:
        return p
    if p.endswith(("。", "！", "？", ".", "!", "?")):
        p = p[:-1].rstrip()
    return f"{p}，{s}" if p and s else (p or s)


def _split_spoken_unspoken(full_text: str, played_sec: float, total_sec: float) -> tuple[str, str]:
    text = (full_text or "").strip()
    if not text or total_sec <= 0.4 or played_sec >= total_sec * 0.90:
        return text, ""
    ratio = max(0.0, min(0.92, played_sec / total_sec))
    cut = int(round(len(text) * ratio))
    if cut >= len(text):
        return text, ""
    bounds = set("，。！？；、,.!?; \n")
    best = cut
    best_dist = 9
    for pos in range(max(0, cut - 8), min(len(text), cut + 9)):
        if text[pos] in bounds:
            dist = abs(pos - cut)
            if dist < best_dist:
                best_dist = dist
                best = pos + 1
    spoken = text[:best].strip()
    unspoken = text[best:].strip()
    if len(unspoken) < 4:
        return text, ""
    return spoken, unspoken


class VoiceWSSession:
    def __init__(self, ws, user, store) -> None:
        self.ws = ws
        self.user = user
        self.store = store
        self._send_lock = asyncio.Lock()
        self._closed = False

        # Dynamic config (updated via JSON `config` message)
        self.mode: str = "call"  # "call" | "dictate"
        self.conv_id: str = ""
        self.model: str = ""
        self.voice: str = TTS_DEFAULT_VOICE
        self.rate: float = 1.0
        self.auto_vad: bool = True
        self.muted: bool = False
        self.music_playing: bool = False
        self.client_device: str = "iOS"

        # Audio pipeline state
        self.vad = _create_vad()
        self.online_rec = _get_online_recognizer()
        self.online_stream = None
        self.vad_pcm_buf = bytearray()
        self.pre_roll = bytearray()
        self.utterance_pcm = bytearray()
        self.decode_accum_samples = 0

        self.in_speech = False
        self.speech_sec = 0.0
        self.silence_sec = 0.0
        self.barge_sec = 0.0
        self.last_partial = ""
        self.merged_prefix = ""

        # Fallback energy VAD when Silero missing
        self.noise_floor = 0.008

        # Turn & playback lifecycle
        self._dispatch_lock = asyncio.Lock()
        self._dispatch_tasks: set[asyncio.Task] = set()
        self.turn_counter = 0
        self.latest_turn_gen = 0
        self.active_turn_id = 0
        self.active_turn_text = ""
        self.active_run_id: str | None = None
        self.active_turn_task: asyncio.Task | None = None
        self.active_cancel_event: threading.Event | None = None
        self.last_commit_text = ""
        self.last_commit_ts = 0.0
        self.ai_emitted_audio = False
        self.ai_speaking = False
        self.first_audio_ts = 0.0
        self.estimated_audio_end = 0.0
        self.turn_full_text = ""
        self.turn_audio_total_sec = 0.0
        self.interrupted_context: dict[str, Any] | None = None
        self.playback_clear_task: asyncio.Task | None = None

    async def send_json(self, obj: dict[str, Any]) -> None:
        if self._closed:
            return
        data = json.dumps(obj, ensure_ascii=False)
        try:
            async with self._send_lock:
                await self.ws.send(data)
        except Exception:
            self._closed = True

    async def send_audio_binary(self, turn_id: int, sample_rate: int, pcm: bytes) -> None:
        if self._closed or not pcm:
            return
        packet = struct.pack(">II", int(turn_id), int(sample_rate)) + pcm
        try:
            async with self._send_lock:
                await self.ws.send(packet)
        except Exception:
            self._closed = True

    async def run(self) -> None:
        await self.send_json({
            "type": "ready",
            "conv_id": self.conv_id,
            "tts_enabled": bool(DASHSCOPE_API_KEY),
            "streaming_asr": self.online_rec is not None,
            "vad_enabled": self.vad is not None,
        })
        try:
            async for msg in self.ws:
                if self._closed:
                    break
                if isinstance(msg, bytes):
                    await self._handle_pcm(msg)
                elif isinstance(msg, str):
                    await self._handle_control(msg)
        finally:
            await self.close()

    async def close(self) -> None:
        if self._closed and self.active_turn_task is None and not self._dispatch_tasks:
            return
        self._closed = True
        if self.playback_clear_task is not None and not self.playback_clear_task.done():
            self.playback_clear_task.cancel()
        for t in list(self._dispatch_tasks):
            if not t.done():
                t.cancel()
        self._dispatch_tasks.clear()
        await self._cancel_active_turn(stop_backend=True, abort_db=False)
        self.online_stream = None
        self.vad = None

    async def _handle_control(self, raw: str) -> None:
        try:
            obj = json.loads(raw)
        except ValueError:
            return
        if not isinstance(obj, dict):
            return
        mtype = str(obj.get("type") or "").strip().lower()
        if mtype == "ping":
            await self.send_json({"type": "pong", "ts": obj.get("ts")})
        elif mtype == "config":
            if "mode" in obj:
                req_mode = str(obj.get("mode") or "").strip().lower()
                if req_mode in ("call", "dictate") and req_mode != self.mode:
                    self._reset_capture_state(clear_merge=True)
                    self.mode = req_mode
            if "conv_id" in obj:
                cid = str(obj.get("conv_id") or "").strip()
                if cid:
                    self.conv_id = cid
            if "model" in obj and str(obj.get("model") or "").strip():
                self.model = str(obj.get("model")).strip()
            if "voice" in obj and str(obj.get("voice") or "").strip():
                self.voice = str(obj.get("voice")).strip()
            if "rate" in obj:
                try:
                    self.rate = float(obj.get("rate") or 1.0)
                except (TypeError, ValueError):
                    pass
            if "auto_vad" in obj:
                self.auto_vad = bool(obj.get("auto_vad"))
            if "muted" in obj:
                await self._apply_mute(bool(obj.get("muted")))
            if "music_playing" in obj:
                self.music_playing = bool(obj.get("music_playing"))
            if "client_device" in obj and str(obj.get("client_device") or "").strip():
                self.client_device = str(obj.get("client_device")).strip()[:40]
        elif mtype == "mute":
            await self._apply_mute(bool(obj.get("muted", True)))
        elif mtype == "commit":
            if self.mode == "dictate":
                await self._commit_dictation()
            elif self.in_speech and self.utterance_pcm:
                await self._commit_utterance(forced=True)
            elif self.pre_roll and not self.muted:
                self.utterance_pcm.extend(self.pre_roll)
                await self._commit_utterance(forced=True)
        elif mtype == "cancel":
            if self.mode == "dictate":
                self._reset_capture_state(clear_merge=True)
            else:
                self._record_interruption_if_unspoken()
                old_tid = self.active_turn_id
                await self._cancel_active_turn(stop_backend=True, abort_db=False)
                self.ai_speaking = False
                self.ai_emitted_audio = False
                self._reset_capture_state(clear_merge=True)
                await self.send_json({"type": "barge_in", "turn_id": old_tid})
        elif mtype == "interrupt":
            self._record_interruption_if_unspoken()
            old_tid = self.active_turn_id
            await self._cancel_active_turn(stop_backend=True, abort_db=False)
            self.ai_speaking = False
            self.ai_emitted_audio = False
            self._reset_capture_state(clear_merge=True)
            await self.send_json({"type": "barge_in", "turn_id": old_tid})
        elif mtype == "playback_done":
            tid = int(obj.get("turn_id") or 0)
            if tid == 0 or tid == self.active_turn_id:
                self.ai_speaking = False
                self.barge_sec = 0.0
                self.interrupted_context = None
                if self.playback_clear_task is not None and not self.playback_clear_task.done():
                    self.playback_clear_task.cancel()

    async def _apply_mute(self, new_muted: bool) -> None:
        if new_muted and not self.muted:
            if self.mode == "call" and self.in_speech and self.utterance_pcm:
                await self._commit_utterance(forced=True)
            elif self.mode == "call" and self.speech_sec >= 0.06 and self.pre_roll:
                self.utterance_pcm.extend(self.pre_roll)
                await self._commit_utterance(forced=True)
            else:
                self._reset_capture_state(clear_merge=False)
        self.muted = new_muted

    def _record_interruption_if_unspoken(self) -> None:
        if (
            self.ai_emitted_audio
            and self.turn_full_text
            and self.turn_audio_total_sec > 0.5
            and self.first_audio_ts > 0
        ):
            played_sec = max(0.0, time.monotonic() - self.first_audio_ts - 0.15)
            spoken, unspoken = _split_spoken_unspoken(
                self.turn_full_text, played_sec, self.turn_audio_total_sec
            )
            if unspoken:
                self.interrupted_context = {
                    "spoken": spoken,
                    "unspoken": unspoken,
                    "ts": time.monotonic(),
                }
                log(
                    f"[voice-ws] user={self.user.id} 打断保留未说完 "
                    f"spoken={spoken[:60]!r} unspoken={unspoken[:60]!r}"
                )

    def _reset_capture_state(self, *, clear_merge: bool) -> None:
        self.in_speech = False
        self.speech_sec = 0.0
        self.silence_sec = 0.0
        self.barge_sec = 0.0
        self.utterance_pcm.clear()
        self.online_stream = None
        self.decode_accum_samples = 0
        self.last_partial = ""
        if clear_merge:
            self.merged_prefix = ""
        if self.vad is not None:
            try:
                self.vad.reset()
            except Exception:
                pass

    def _push_pre_roll(self, pcm_bytes: bytes) -> None:
        self.pre_roll.extend(pcm_bytes)
        if len(self.pre_roll) > _PRE_ROLL_BYTES:
            del self.pre_roll[: len(self.pre_roll) - _PRE_ROLL_BYTES]

    def _feed_online_decode(self, samples: np.ndarray, *, flush_decode: bool = False) -> str:
        if self.online_rec is None:
            return self.last_partial
        if self.online_stream is None:
            self.online_stream = self.online_rec.create_stream()
        if samples.size > 0:
            self.online_stream.accept_waveform(_SAMPLE_RATE, samples)
            self.decode_accum_samples += int(samples.size)
        if flush_decode or self.decode_accum_samples >= _DECODE_STEP_SAMPLES:
            self.decode_accum_samples = 0
            try:
                with _online_decode_lock:
                    while self.online_rec.is_ready(self.online_stream):
                        self.online_rec.decode_stream(self.online_stream)
                    raw = str(self.online_rec.get_result(self.online_stream) or "").strip()
            except Exception:
                raw = self.last_partial
            return raw
        return self.last_partial

    def _detect_voice_in_chunk(self, samples: np.ndarray, rms: float) -> bool:
        if self.vad is not None:
            try:
                self.vad.accept_waveform(samples)
                is_vad = bool(self.vad.is_speech_detected())
                # 清空内部段队列，避免长通话堆积内存
                while not self.vad.empty():
                    self.vad.pop()
                if self.music_playing and rms < 0.022:
                    return False
                return is_vad
            except Exception:
                pass
        # Fallback adaptive energy VAD
        thr = max(0.032 if self.music_playing else 0.016, self.noise_floor * 2.5 + 0.010)
        if not self.in_speech and rms < thr:
            self.noise_floor = min(0.05, max(0.002, self.noise_floor * 0.90 + rms * 0.10))
        return rms >= thr

    async def _handle_pcm(self, data: bytes) -> None:
        if self.muted or not data:
            return
        usable = len(data) - (len(data) % 2)
        if usable <= 0:
            return
        if self.mode == "dictate":
            chunk = data[:usable]
            max_dictate_bytes = _SAMPLE_RATE * 120 * _BYTES_PER_SAMPLE  # 120s cap
            if len(self.utterance_pcm) < max_dictate_bytes:
                room = max_dictate_bytes - len(self.utterance_pcm)
                slice_bytes = chunk[:room]
                self.utterance_pcm.extend(slice_bytes)
                samples = _pcm_to_float32(slice_bytes)
                if samples.size > 0:
                    new_partial = self._feed_online_decode(samples, flush_decode=False)
                    if new_partial and new_partial != self.last_partial:
                        self.last_partial = new_partial
                        await self.send_json({"type": "user_partial", "text": new_partial})
            return
        self.vad_pcm_buf.extend(data[:usable])
        while len(self.vad_pcm_buf) >= _VAD_WINDOW_BYTES:
            chunk_bytes = bytes(self.vad_pcm_buf[:_VAD_WINDOW_BYTES])
            del self.vad_pcm_buf[:_VAD_WINDOW_BYTES]
            await self._process_window(chunk_bytes)

    async def _commit_dictation(self) -> None:
        pcm_bytes = bytes(self.utterance_pcm)
        stream_text = self._feed_online_decode(np.zeros(0, dtype=np.float32), flush_decode=True)
        self._reset_capture_state(clear_merge=True)
        if len(pcm_bytes) < int(_SAMPLE_RATE * 0.15) * _BYTES_PER_SAMPLE:
            await self.send_json({"type": "dictate_final", "text": stream_text.strip()})
            return
        wav_bytes = _wrap_wav(pcm_bytes, _SAMPLE_RATE)
        refined = ""
        try:
            refined, _ = await asyncio.to_thread(call_local_sense_voice, wav_bytes)
        except Exception as e:
            log(f"[voice-ws] dictate SenseVoice fallback: {type(e).__name__}: {e}")
            refined = stream_text.strip()
        if not refined and stream_text.strip():
            # 听写场景：若用户确实说了话但被短暂过滤，保留流式稿由用户决定
            refined = stream_text.strip()
        await self.send_json({"type": "dictate_final", "text": refined.strip()})

    async def _process_window(self, chunk_bytes: bytes) -> None:
        samples = _pcm_to_float32(chunk_bytes)
        if samples.size == 0:
            return
        rms = float(np.sqrt(np.mean(samples * samples)))
        chunk_sec = float(samples.size) / float(_SAMPLE_RATE)
        has_voice = self._detect_voice_in_chunk(samples, rms)
        now = time.monotonic()

        # AI 正在说话：保持 100% 听麦，硬件 AEC 收敛后检测到连续人声即刻真打断
        if self.ai_speaking and not self.in_speech:
            self._push_pre_roll(chunk_bytes)
            if self.first_audio_ts > 0 and (now - self.first_audio_ts) < _AEC_GRACE_SEC:
                self.barge_sec = 0.0
                return
            if self.music_playing and rms < 0.028:
                self.barge_sec = max(0.0, self.barge_sec - chunk_sec * 0.5)
                return
            if not self.music_playing and rms < 0.015:
                self.barge_sec = max(0.0, self.barge_sec - chunk_sec * 0.5)
                return
            if has_voice:
                self.barge_sec += chunk_sec
                if self.barge_sec >= _BARGE_IN_SEC:
                    self._record_interruption_if_unspoken()
                    old_tid = self.active_turn_id
                    await self._cancel_active_turn(stop_backend=True, abort_db=False)
                    self.ai_speaking = False
                    self.ai_emitted_audio = False
                    self.barge_sec = 0.0
                    self.merged_prefix = ""
                    await self.send_json({"type": "barge_in", "turn_id": old_tid})
                    await self._enter_speech_with_preroll(chunk_bytes, samples)
            else:
                self.barge_sec = max(0.0, self.barge_sec - chunk_sec * 0.5)
            return

        if not self.in_speech:
            self._push_pre_roll(chunk_bytes)
            if has_voice:
                self.speech_sec += chunk_sec
                if self.speech_sec >= 0.096:
                    # 绝不在原始 VAD 触发时立即取消正在思考/精修的上一轮！
                    # 等新语音经过 SenseVoice 确认为真实人声后，再决定续句合并或替换。
                    await self._enter_speech_with_preroll(chunk_bytes, samples)
            else:
                self.speech_sec = max(0.0, self.speech_sec - chunk_sec * 0.5)
            return

        # 正在说话：持续录入、流式解码出实时字幕、语义动态等待停顿
        self.utterance_pcm.extend(chunk_bytes)
        new_partial = self._feed_online_decode(samples, flush_decode=False)
        if new_partial and new_partial != self.last_partial:
            self.last_partial = new_partial
            await self._maybe_emit_partial(new_partial)

        if len(self.utterance_pcm) >= _MAX_UTTERANCE_BYTES:
            await self._commit_utterance(forced=True)
            return

        if has_voice:
            self.silence_sec = 0.0
        else:
            self.silence_sec += chunk_sec
            if self.auto_vad:
                patience = _compute_silence_patience(self.last_partial)
                if self.silence_sec >= patience:
                    await self._commit_utterance(forced=False)

    def _is_turn_thinking(self) -> bool:
        return (
            self.active_turn_task is not None
            and not self.active_turn_task.done()
            and not self.ai_emitted_audio
        )

    async def _maybe_emit_partial(self, partial: str) -> None:
        p = (partial or "").strip()
        if not p:
            return
        if self._is_turn_thinking():
            # 思考期间避免单字误触把用户原问题字幕冲掉
            if len(p) < 2:
                return
            within_merge = bool(self.active_turn_text) and (time.monotonic() - self.last_commit_ts) <= _MERGE_WINDOW_SEC
            display = _merge_utterances(self.active_turn_text, p) if within_merge else p
        else:
            display = _merge_utterances(self.merged_prefix, p) if self.merged_prefix else p
        await self.send_json({"type": "user_partial", "text": display})

    async def _enter_speech_with_preroll(self, chunk_bytes: bytes, samples: np.ndarray) -> None:
        self.in_speech = True
        self.speech_sec = 0.0
        self.silence_sec = 0.0
        self.barge_sec = 0.0
        self.utterance_pcm.clear()
        self.utterance_pcm.extend(self.pre_roll)
        if not self.pre_roll or not bytes(self.pre_roll).endswith(chunk_bytes):
            self.utterance_pcm.extend(chunk_bytes)
        self.pre_roll.clear()
        self.online_stream = self.online_rec.create_stream() if self.online_rec is not None else None
        self.decode_accum_samples = 0
        self.last_partial = ""
        pre_samples = _pcm_to_float32(bytes(self.utterance_pcm))
        if pre_samples.size > 0:
            self.last_partial = self._feed_online_decode(pre_samples, flush_decode=True)
        await self.send_json({"type": "vad", "speaking": True})
        if self.last_partial:
            await self._maybe_emit_partial(self.last_partial)

    async def _commit_utterance(self, *, forced: bool) -> None:
        pcm_bytes = bytes(self.utterance_pcm)
        # 冲刷流式识别尾部文字
        stream_text = self._feed_online_decode(np.zeros(0, dtype=np.float32), flush_decode=True)
        self._reset_capture_state(clear_merge=True)
        await self.send_json({"type": "vad", "speaking": False})

        if not forced and len(pcm_bytes) < _MIN_UTTERANCE_BYTES:
            # 极短误触直接忽略，正在思考/精修的上一轮不受任何影响
            return

        wav_bytes = _wrap_wav(pcm_bytes, _SAMPLE_RATE)
        task = asyncio.create_task(self._verify_and_dispatch_utterance(wav_bytes, stream_text))
        self._dispatch_tasks.add(task)
        task.add_done_callback(self._dispatch_tasks.discard)

    async def _verify_and_dispatch_utterance(self, wav_bytes: bytes, stream_text: str) -> None:
        refined = ""
        try:
            refined, _ = await asyncio.to_thread(call_local_sense_voice, wav_bytes)
        except Exception as e:
            log(f"[voice-ws] SenseVoice refine fallback: {type(e).__name__}: {e}")
            refined = (stream_text or "").strip()

        refined = (refined or "").strip()
        if self._closed or not refined:
            # 噪声/幻觉被过滤掉，不碰任何正在进行的轮次
            return

        async with self._dispatch_lock:
            if self._closed:
                return
            merged = False
            final_text = refined
            if self.active_turn_task is not None and not self.active_turn_task.done():
                if not self.ai_emitted_audio:
                    prev_text = self.active_turn_text
                    within_merge = bool(prev_text) and (time.monotonic() - self.last_commit_ts) <= _MERGE_WINDOW_SEC
                    if within_merge:
                        await self._cancel_active_turn(stop_backend=True, abort_db=True)
                        final_text = _merge_utterances(prev_text, refined)
                        merged = True
                        log(f"[voice-ws] user={self.user.id} 续句合并 prefix={prev_text!r} + suffix={refined!r}")
                    else:
                        await self._cancel_active_turn(stop_backend=True, abort_db=False)
                        final_text = refined
                        merged = False
                else:
                    self._record_interruption_if_unspoken()
                    old_tid = self.active_turn_id
                    await self._cancel_active_turn(stop_backend=True, abort_db=False)
                    self.ai_speaking = False
                    self.ai_emitted_audio = False
                    await self.send_json({"type": "barge_in", "turn_id": old_tid})
                    final_text = refined
                    merged = False

            self.turn_counter += 1
            turn_id = self.turn_counter
            self.latest_turn_gen = turn_id
            cancel_ev = threading.Event()
            self.active_turn_id = turn_id
            self.active_cancel_event = cancel_ev
            self.active_turn_text = final_text
            self.last_commit_text = final_text
            self.last_commit_ts = time.monotonic()
            self.ai_emitted_audio = False
            self.ai_speaking = False
            self.first_audio_ts = 0.0
            self.estimated_audio_end = 0.0
            self.turn_full_text = ""
            self.turn_audio_total_sec = 0.0
            self.active_turn_task = asyncio.create_task(
                self._run_turn(turn_id, final_text, merged, cancel_ev)
            )

    async def _cancel_active_turn(self, *, stop_backend: bool, abort_db: bool) -> None:
        self.latest_turn_gen += 1
        ev = self.active_cancel_event
        self.active_cancel_event = None
        if ev is not None:
            ev.set()
        task = self.active_turn_task
        self.active_turn_task = None
        run_id = self.active_run_id
        self.active_run_id = None
        self.active_turn_text = ""
        self.turn_full_text = ""
        self.turn_audio_total_sec = 0.0
        if task is not None and not task.done():
            task.cancel()
            try:
                await asyncio.wait_for(task, timeout=1.5)
            except BaseException:
                pass
        if stop_backend and run_id:
            if abort_db:
                asyncio.create_task(self.store.abort_unspoken_voice_turn(run_id))
            else:
                asyncio.create_task(self.store.request_stop(run_id))

    async def _run_turn(
        self,
        turn_id: int,
        final_text: str,
        merged: bool,
        cancel_ev: threading.Event,
    ) -> None:
        try:
            if cancel_ev.is_set() or self._closed or turn_id != self.latest_turn_gen:
                return
            if not self.conv_id:
                self.conv_id = str(uuid.uuid4())
            if not self.model:
                # 兜底取最近模型
                self.model = "openai-agent/gpt-6.2-sol"

            msg_body: dict[str, Any] = {
                "text": final_text,
                "model": self.model,
                "voice_mode": True,
                "client_device": self.client_device,
            }
            ic = self.interrupted_context
            self.interrupted_context = None
            if ic and (time.monotonic() - float(ic.get("ts") or 0.0)) <= 90.0 and ic.get("unspoken"):
                spoken_part = str(ic.get("spoken") or "").strip()
                unspoken_part = str(ic.get("unspoken") or "").strip()
                msg_body["system"] = (
                    "【上一轮语音播报被打断】\n"
                    f"你上一句实际只播到：「{spoken_part}」\n"
                    f"还没来得及说出：「{unspoken_part}」\n"
                    "处理规则：\n"
                    "1. 如果用户只是插话、顺手让你做个小事（如调音量/暂停）、简短追问或让你接着说：先自然回应插话，再把没说完的核心内容自然补完（不要重复前面已经说过的）。\n"
                    "2. 如果用户明确换了新话题或喊停：直接回应新话题，不要强行继续旧内容。"
                )

            code, resp = self.store.create_message(self.conv_id, msg_body)
            if code >= 400 or not resp.get("run_id"):
                emsg = ((resp.get("error") or {}).get("message")) or "消息发送失败"
                await self.send_json({"type": "error", "turn_id": turn_id, "message": emsg})
                return

            run_id = str(resp["run_id"])
            if cancel_ev.is_set() or self._closed or turn_id != self.latest_turn_gen:
                await self.store.abort_unspoken_voice_turn(run_id)
                return

            self.active_run_id = run_id
            await self.send_json({
                "type": "user_final",
                "turn_id": turn_id,
                "conv_id": self.conv_id,
                "run_id": run_id,
                "text": final_text,
                "merged": bool(merged),
            })

            saw_audio = False
            saw_done = False
            async for ev_name, payload in stream_run_voice(
                self.store,
                run_id,
                voice=self.voice,
                rate=self.rate,
                sample_rate=24000,
                cancel_event=cancel_ev,
            ):
                if cancel_ev.is_set() or self._closed or turn_id != self.latest_turn_gen:
                    break
                if ev_name == "progress":
                    await self.send_json({
                        "type": "progress",
                        "turn_id": turn_id,
                        "label": payload.get("label") or "",
                        "step_count": int(payload.get("step_count") or 0),
                    })
                elif ev_name == "text":
                    full_txt = payload.get("full") or ""
                    if full_txt:
                        self.turn_full_text = full_txt
                    await self.send_json({
                        "type": "assistant_text",
                        "turn_id": turn_id,
                        "delta": payload.get("delta") or "",
                        "full": full_txt,
                    })
                elif ev_name == "audio":
                    import base64

                    b64 = payload.get("b64") or ""
                    sr = int(payload.get("sample_rate") or 24000)
                    raw_pcm = base64.b64decode(b64) if b64 else b""
                    if raw_pcm:
                        now = time.monotonic()
                        if not saw_audio:
                            saw_audio = True
                            self.ai_emitted_audio = True
                            self.ai_speaking = True
                            self.first_audio_ts = now
                        dur = len(raw_pcm) / float(2 * max(8000, sr))
                        self.turn_audio_total_sec += dur
                        self.estimated_audio_end = max(now, self.estimated_audio_end) + dur
                        await self.send_audio_binary(turn_id, sr, raw_pcm)
                elif ev_name == "media":
                    await self.send_json({
                        "type": "media",
                        "turn_id": turn_id,
                        "commands": payload.get("commands") or [],
                    })
                elif ev_name == "error":
                    await self.send_json({
                        "type": "error",
                        "turn_id": turn_id,
                        "message": payload.get("message") or "语音流异常",
                    })
                elif ev_name == "done":
                    saw_done = True
                    self.active_run_id = None
                    done_content = payload.get("content") or ""
                    if done_content:
                        self.turn_full_text = done_content
                    await self.send_json({
                        "type": "assistant_done",
                        "turn_id": turn_id,
                        "run_id": run_id,
                        "conv_id": self.conv_id,
                        "status": payload.get("status") or "done",
                        "content": done_content,
                        "error": payload.get("error"),
                    })

            if not saw_done and not cancel_ev.is_set() and not self._closed and turn_id == self.latest_turn_gen:
                self.active_run_id = None
                await self.send_json({
                    "type": "assistant_done",
                    "turn_id": turn_id,
                    "run_id": run_id,
                    "conv_id": self.conv_id,
                    "status": "done",
                    "content": "",
                    "error": None,
                })

            if saw_audio and turn_id == self.latest_turn_gen:
                delay = max(1.0, self.estimated_audio_end - time.monotonic() + 0.9)
                if self.playback_clear_task is not None and not self.playback_clear_task.done():
                    self.playback_clear_task.cancel()

                async def _auto_clear(tid: int = turn_id, wait_s: float = delay):
                    try:
                        await asyncio.sleep(wait_s)
                        if self.active_turn_id == tid:
                            self.ai_speaking = False
                    except asyncio.CancelledError:
                        pass

                self.playback_clear_task = asyncio.create_task(_auto_clear())
        except asyncio.CancelledError:
            pass
        except Exception as e:
            log(f"[voice-ws] turn err: {type(e).__name__}: {e}")
            if not cancel_ev.is_set() and not self._closed:
                await self.send_json({"type": "error", "turn_id": turn_id, "message": str(e)})


async def _ws_handler(ws) -> None:
    req = getattr(ws, "request", None)
    raw_path = getattr(req, "path", "/v2/voice/ws") if req is not None else "/v2/voice/ws"
    parsed = urlsplit(raw_path)
    qs = parse_qs(parsed.query)
    token = ""
    if req is not None and hasattr(req, "headers"):
        auth_hdr = str(req.headers.get("Authorization") or "")
        if auth_hdr.lower().startswith("bearer "):
            token = auth_hdr[7:].strip()
    if not token:
        token = str((qs.get("token") or [""])[0] or "").strip()

    user = REGISTRY.authenticate(token) if token else None
    if user is None:
        await ws.close(code=4401, reason="Unauthorized")
        return
    if _store_resolver is None:
        await ws.close(code=1011, reason="Store unavailable")
        return

    store = _store_resolver(user.id)
    sess = VoiceWSSession(ws, user, store)
    _active_sessions.add(sess)
    log(f"[voice-ws] connected user={user.id} sessions={len(_active_sessions)}")
    try:
        await sess.run()
    finally:
        _active_sessions.discard(sess)
        log(f"[voice-ws] disconnected user={user.id} sessions={len(_active_sessions)}")


async def start_voice_ws_server(store_resolver) -> None:
    global _ws_server, _store_resolver
    _store_resolver = store_resolver
    if _ws_server is not None:
        return
    from websockets.asyncio.server import serve

    # 启动时后台预热流式模型，避免首通电话卡顿
    asyncio.create_task(asyncio.to_thread(_get_online_recognizer))
    host, port = VOICE_WS_LISTEN
    _ws_server = await serve(
        _ws_handler,
        host,
        port,
        compression=None,
        max_size=4 * 1024 * 1024,
        ping_interval=20,
        ping_timeout=25,
    )
    log(f"[voice-ws] 全双工语音 WebSocket 网关已启动：ws://{host}:{port}/v2/voice/ws")


async def stop_voice_ws_server() -> None:
    global _ws_server
    for sess in list(_active_sessions):
        try:
            await sess.close()
        except Exception:
            pass
    _active_sessions.clear()
    if _ws_server is not None:
        try:
            _ws_server.close()
            await asyncio.wait_for(_ws_server.wait_closed(), timeout=3.0)
        except Exception:
            pass
        _ws_server = None
