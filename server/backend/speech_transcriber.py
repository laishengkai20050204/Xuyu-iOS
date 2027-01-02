"""多引擎 AI 语音转写模块：优先本地 sherpa-onnx SenseVoiceSmall INT8（~0.3–0.8s，零费用），异常或非 WAV 自动回退 Gemini。"""
from __future__ import annotations

import base64
import gc
import io
import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
import wave

from .config import log

MAX_AUDIO_BYTES = 12 * 1024 * 1024  # 12 MB（约 6 分钟以上 16kHz 单声道 16-bit PCM WAV）

SENSE_VOICE_DIR = os.getenv("XUYU_SENSE_VOICE_DIR", "/opt/xuyu-backend/models/sense-voice")
STT_ENGINE = os.getenv("XUYU_STT_ENGINE", "local").strip().lower()
_IDLE_UNLOAD_SEC = max(0, int(os.getenv("XUYU_STT_IDLE_SEC", "0")))
_LOCAL_MODEL_NAME = "local/sense-voice-int8"
_SILENCE_RMS_THRESHOLD = 0.0025

_MIME_ALIASES = {
    "audio/x-wav": "audio/wav",
    "audio/wave": "audio/wav",
    "audio/m4a": "audio/mp4",
    "audio/x-m4a": "audio/mp4",
    "audio/mp3": "audio/mpeg",
}

ALLOWED_AUDIO_MIMES = {
    "audio/wav",
    "audio/x-wav",
    "audio/wave",
    "audio/mp4",
    "audio/m4a",
    "audio/x-m4a",
    "audio/mpeg",
    "audio/mp3",
    "audio/aac",
    "audio/ogg",
    "audio/webm",
    "audio/flac",
}

_EMPTY_SENTINEL = "[EMPTY]"

_NON_SPEECH_EVENTS = {
    "<|BGM|>",
    "<|Applause|>",
    "<|Laughter|>",
    "<|Cry|>",
    "<|Sneeze|>",
    "<|Cough|>",
}

_SHORT_EN_HALLUCINATIONS = {
    "i", "a", "an", "the", "uh", "um", "ah", "oh", "eh", "er",
    "mm", "hm", "hmm", "ye", "ya", "yeah", "yea", "yo", "so",
    "it", "to", "of", "in", "on", "at", "or", "is", "be",
    "my", "me", "we", "he", "she", "you", "and", "but", "for",
    "do", "by", "as", "up", "if", "us", "am", "wa", "la", "da",
    "ha", "na", "ta", "ma", "pa", "ba",
    "hey", "hi", "thank you", "thanks",
}

_SHORT_ZH_FILLERS = {"嗯", "啊", "哦", "呃", "唉", "额", "哈", "呵"}


def _is_noise_hallucination(text: str, duration_sec: float, rms: float, event: str = "") -> bool:
    """过滤 SenseVoiceSmall(auto) 在短噪声、音乐外放泄露下常见的单字母/虚词幻觉。"""
    core = (text or "").strip(" 。.,，！!？?~…·'\"“”‘’「」").strip()
    if not core:
        return True
    if event in _NON_SPEECH_EVENTS and (duration_sec < 2.5 or len(core) <= 6):
        return True
    if core.isascii() and len(core) == 1:
        return True
    if duration_sec <= 1.8 and core.lower() in _SHORT_EN_HALLUCINATIONS:
        return True
    if duration_sec <= 1.2 and rms < 0.028 and core in _SHORT_ZH_FILLERS:
        return True
    return False

_ASR_SYSTEM = (
    "你是一个极高精度的多语言语音转写引擎（中英混输、技术术语、口语纠错）。"
    "请仔细听取音频，将用户说的话准确转写为文字。\n"
    "严格遵守以下规则：\n"
    "1. 只输出转写后的文本本身，绝对不要回答音频里的问题，不要加任何解释、前缀、标签或引号。\n"
    "2. 精准还原中英文混说、技术名词、专有名词、数字与日期，并加上自然准确的标点符号。\n"
    "3. 适度去掉明显无意义的口吃或卡顿词（如连续重复的“呃、啊、那个那个”），但保持原意完整。\n"
    f"4. 如果音频只有静音、环境噪音、键盘声或纯音调而没有清晰人声，严格只输出：{_EMPTY_SENTINEL}"
)

_SILENCE_MARKERS = {
    "",
    "[empty]",
    "empty",
    "[silence]",
    "silence",
    "[no speech]",
    "no speech",
    "(silence)",
    "（静音）",
    "(静音)",
    "静音",
    "无有效人声",
    "没有听到人声",
    "无说话内容",
    "未检测到人声",
    "【静音】",
    "【空】",
}

_TECH_TERM_MAP: tuple[tuple[str, str], ...] = (
    ("sidestore", "SideStore"),
    ("modelflare", "Modelflare"),
    ("github", "GitHub"),
    ("iphone", "iPhone"),
    ("macos", "macOS"),
    ("ios", "iOS"),
    ("docker", "Docker"),
    ("python", "Python"),
    ("sqlite", "SQLite"),
    ("claude", "Claude"),
    ("codex", "Codex"),
    ("gemini", "Gemini"),
    ("openai", "OpenAI"),
    ("oauth", "OAuth"),
    ("xuyu", "Xuyu"),
    ("mcp", "MCP"),
    ("api", "API"),
)
_TECH_TERM_PATTERNS = [
    (re.compile(rf"(?<![A-Za-z0-9_]){re.escape(k)}(?![A-Za-z0-9_])", re.I), v)
    for k, v in _TECH_TERM_MAP
]

_local_lock = threading.Lock()
_infer_lock = threading.Lock()
_local_recognizer = None
_local_last_used = 0.0
_unload_timer: threading.Timer | None = None


def _normalize_mime(mime: str) -> str:
    raw = (mime or "").split(";")[0].strip().lower()
    if not raw:
        return "audio/wav"
    if raw not in ALLOWED_AUDIO_MIMES:
        raise ValueError(f"不支持的音频格式：{raw}")
    return _MIME_ALIASES.get(raw, raw)


def _polish_tech_terms(text: str) -> str:
    s = (text or "").strip()
    if not s:
        return ""
    for pat, repl in _TECH_TERM_PATTERNS:
        s = pat.sub(repl, s)
    return s


def _local_model_paths() -> tuple[str, str]:
    model_path = os.path.join(SENSE_VOICE_DIR, "model.int8.onnx")
    if not os.path.isfile(model_path):
        alt = os.path.join(SENSE_VOICE_DIR, "model.onnx")
        if os.path.isfile(alt):
            model_path = alt
    tokens_path = os.path.join(SENSE_VOICE_DIR, "tokens.txt")
    return model_path, tokens_path


def _has_local_model() -> bool:
    mp, tp = _local_model_paths()
    return os.path.isfile(mp) and os.path.isfile(tp)


def _schedule_idle_unload() -> None:
    global _unload_timer
    if _unload_timer is not None:
        try:
            _unload_timer.cancel()
        except Exception:
            pass
        _unload_timer = None
    # 0 表示常驻内存不卸载，彻底消除全双工通话中 2.4s 冷重载卡顿
    if _IDLE_UNLOAD_SEC <= 0:
        return
    timer = threading.Timer(_IDLE_UNLOAD_SEC, _maybe_unload_local_recognizer)
    timer.daemon = True
    timer.name = "stt-idle-unload"
    _unload_timer = timer
    timer.start()


def _maybe_unload_local_recognizer() -> None:
    global _local_recognizer, _unload_timer
    with _local_lock:
        if _local_recognizer is None:
            _unload_timer = None
            return
        idle = time.monotonic() - _local_last_used
        if idle < _IDLE_UNLOAD_SEC - 1.0:
            _schedule_idle_unload()
            return
        _local_recognizer = None
        _unload_timer = None
    gc.collect()
    log(f"[stt] 已闲置释放本地 SenseVoice 模型（idle={idle:.0f}s）")


def _get_local_recognizer():
    global _local_recognizer, _local_last_used
    with _local_lock:
        if _local_recognizer is None:
            import sherpa_onnx

            model_path, tokens_path = _local_model_paths()
            if not (os.path.isfile(model_path) and os.path.isfile(tokens_path)):
                raise FileNotFoundError(f"SenseVoice 模型缺失：{SENSE_VOICE_DIR}")
            t0 = time.monotonic()
            threads = max(1, min(4, os.cpu_count() or 2))
            _local_recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
                model=model_path,
                tokens=tokens_path,
                language="auto",
                use_itn=True,
                num_threads=threads,
                provider="cpu",
            )
            log(f"[stt] 已加载本地 SenseVoiceSmall INT8（threads={threads}，{(time.monotonic()-t0)*1000:.0f}ms）")
        _local_last_used = time.monotonic()
        _schedule_idle_unload()
        return _local_recognizer


def _decode_wav_mono_float32(audio_bytes: bytes):
    import numpy as np

    with wave.open(io.BytesIO(audio_bytes), "rb") as wf:
        channels = wf.getnchannels()
        sample_width = wf.getsampwidth()
        sample_rate = wf.getframerate()
        n_frames = wf.getnframes()
        raw = wf.readframes(n_frames)

    if channels <= 0 or sample_rate <= 0 or not raw:
        return np.zeros(0, dtype=np.float32), max(1, sample_rate)

    if sample_width == 2:
        data = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    elif sample_width == 1:
        data = (np.frombuffer(raw, dtype=np.uint8).astype(np.float32) - 128.0) / 128.0
    elif sample_width == 4:
        data = np.frombuffer(raw, dtype="<i4").astype(np.float32) / 2147483648.0
    else:
        raise ValueError(f"不支持的 WAV 位深：{sample_width * 8}-bit")

    if channels > 1:
        usable = (data.size // channels) * channels
        data = data[:usable].reshape(-1, channels).mean(axis=1)
    return data.astype(np.float32, copy=False), int(sample_rate)


def _split_audio_chunks(samples, sample_rate: int, max_sec: float = 25.0) -> list:
    if sample_rate <= 0 or samples.size == 0:
        return []
    max_len = int(max_sec * sample_rate)
    if samples.size <= max_len:
        return [samples]

    import numpy as np

    min_len = int(18.0 * sample_rate)
    win = max(1, int(0.2 * sample_rate))
    chunks: list = []
    pos = 0
    total = samples.size
    while pos < total:
        if total - pos <= max_len:
            chunks.append(samples[pos:])
            break
        search_start = pos + min_len
        search_end = pos + max_len
        region = samples[search_start:search_end]
        best_cut = search_end
        if region.size >= win:
            # 用 200ms 滑动窗口能量最小值寻找自然停顿处切分
            sq = region * region
            csum = np.cumsum(np.concatenate(([0.0], sq)))
            energies = csum[win:] - csum[:-win]
            min_idx = int(np.argmin(energies))
            best_cut = search_start + min_idx + win // 2
        chunks.append(samples[pos:best_cut])
        pos = best_cut
    return chunks


def _join_chunk_texts(parts: list[str]) -> str:
    out = ""
    for p in parts:
        t = p.strip()
        if not t:
            continue
        if not out:
            out = t
        elif out[-1].isascii() and out[-1].isalnum() and t[0].isascii() and t[0].isalnum():
            out += " " + t
        else:
            out += t
    return out


def call_local_sense_voice(audio_bytes: bytes) -> tuple[str, str]:
    """使用本地 SenseVoiceSmall INT8 识别 WAV 音频，返回 (text, used_model)。"""
    import numpy as np

    samples, sample_rate = _decode_wav_mono_float32(audio_bytes)
    if samples.size == 0:
        return "", _LOCAL_MODEL_NAME
    rms = float(np.sqrt(np.mean(samples * samples)))
    if rms < _SILENCE_RMS_THRESHOLD:
        return "", _LOCAL_MODEL_NAME

    chunks = _split_audio_chunks(samples, sample_rate, max_sec=25.0)
    recognizer = _get_local_recognizer()
    texts: list[str] = []
    with _infer_lock:
        for chunk in chunks:
            stream = recognizer.create_stream()
            stream.accept_waveform(sample_rate, chunk)
            recognizer.decode_stream(stream)
            piece = _clean_transcript(getattr(stream.result, "text", "") or "")
            if not piece:
                continue
            chunk_dur = float(chunk.size) / float(max(1, sample_rate))
            chunk_rms = float(np.sqrt(np.mean(chunk * chunk))) if chunk.size else 0.0
            event = str(getattr(stream.result, "event", "") or "")
            if _is_noise_hallucination(piece, chunk_dur, chunk_rms, event):
                log(f"[stt] 过滤疑似幻觉/噪声片段: {piece!r} dur={chunk_dur:.2f}s rms={chunk_rms:.4f} event={event or '-'}")
                continue
            texts.append(piece)

    global _local_last_used
    with _local_lock:
        _local_last_used = time.monotonic()
        _schedule_idle_unload()

    merged = _polish_tech_terms(_join_chunk_texts(texts))
    return merged, _LOCAL_MODEL_NAME


def _pick_stt_models() -> list[str]:
    override = (os.getenv("XUYU_STT_MODEL") or "").strip()
    candidates: list[str] = []
    for m in (override, "gemini-3.5-flash-lite", "gemini-3.8-flash"):
        if m and m not in candidates:
            candidates.append(m)
    return candidates


def _build_vocab_hint(store, extra_hint: str = "") -> str:
    parts: list[str] = ["常见专有名词参考：絮语、Xuyu、SideStore、Modelflare、Claude、Codex、Gemini、MCP、Docker、API。"]
    try:
        m_settings = store.get_memory_settings()
        if m_settings.get("enabled", True):
            mems = store.list_memories()[:12]
            snippets: list[str] = []
            used = 0
            for item in mems:
                c = " ".join(str(item.get("content") or "").split())
                if not c:
                    continue
                if len(c) > 60:
                    c = c[:60]
                if used + len(c) > 260:
                    break
                snippets.append(c)
                used += len(c)
            if snippets:
                parts.append("用户长期记忆词库参考：" + "；".join(snippets))
    except Exception as e:
        log(f"[stt] load memory hint warn: {e}")

    ex = " ".join((extra_hint or "").split()).strip()
    if ex:
        parts.append("当前输入框已有上下文：" + ex[:180])
    return "\n".join(parts)


def _clean_transcript(raw: str) -> str:
    s = (raw or "").strip()
    if not s:
        return ""
    s = re.sub(r"^```[a-zA-Z]*\s*", "", s)
    s = re.sub(r"\s*```$", "", s).strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in ('"', "'", "`"):
        s = s[1:-1].strip()
    elif len(s) >= 2 and s[0] in ("“", "‘", "「") and s[-1] in ("”", "’", "」"):
        s = s[1:-1].strip()
    low = s.strip(" 。.！!？?").lower()
    if low in _SILENCE_MARKERS or "[empty]" in low or "[silence]" in low:
        return ""
    return s


_last_stt_usage = threading.local()


def call_gemini_audio_stt(
    audio_bytes: bytes,
    mime: str,
    vocab_hint: str = "",
) -> tuple[str, str]:
    """调用上游 Gemini 原生音频输入进行转写，返回 (raw_text, used_model) 并记录线程局部用量。"""
    _last_stt_usage.data = {}
    base = (os.getenv("ANTHROPIC_BASE_URL") or "https://modelflare.dev").rstrip("/")
    token = os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
    if not token:
        raise RuntimeError("未配置上游模型令牌。")

    b64 = base64.b64encode(audio_bytes).decode("ascii")
    user_parts: list[dict] = []
    if vocab_hint:
        user_parts.append({"text": f"{vocab_hint}\n\n请准确转写下方音频中的人声内容："})
    else:
        user_parts.append({"text": "请准确转写下方音频中的人声内容："})
    user_parts.append({"inlineData": {"mimeType": mime, "data": b64}})

    payload = {
        "systemInstruction": {"parts": [{"text": _ASR_SYSTEM}]},
        "contents": [{"role": "user", "parts": user_parts}],
        "generationConfig": {
            "temperature": 0.0,
            "maxOutputTokens": 1024,
            "thinkingConfig": {"thinkingBudget": 0},
        },
    }
    raw_body = json.dumps(payload).encode("utf-8")

    last_err = ""
    for model in _pick_stt_models():
        req = urllib.request.Request(
            f"{base}/v1beta/models/{model}:generateContent",
            data=raw_body,
            headers={
                "x-goog-api-key": token,
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
                "User-Agent": "xuyu-backend",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=25) as r:
                data = json.loads(r.read().decode("utf-8", "ignore"))
            texts: list[str] = []
            for cand in data.get("candidates") or []:
                parts = (cand.get("content") or {}).get("parts") or []
                for p in parts:
                    if isinstance(p, dict) and p.get("text"):
                        texts.append(str(p["text"]))
            um = data.get("usageMetadata") if isinstance(data.get("usageMetadata"), dict) else {}
            _last_stt_usage.data = {
                "input_tokens": int(um.get("promptTokenCount") or 0),
                "cached_input_tokens": int(um.get("cachedContentTokenCount") or 0),
                "output_tokens": int(um.get("candidatesTokenCount") or 0),
            }
            return "\n".join(texts).strip(), model
        except urllib.error.HTTPError as e:
            try:
                detail = e.read().decode("utf-8", "ignore")[:180]
            except Exception:
                detail = ""
            last_err = f"{model} HTTP {e.code} {detail}"
            log(f"[stt] fallback: {last_err}")
        except Exception as e:
            last_err = f"{model} {type(e).__name__}: {e}"
            log(f"[stt] fallback: {last_err}")
    raise RuntimeError(f"AI 语音转写暂时不可用：{last_err or 'empty'}")


def transcribe_audio(
    store,
    audio_bytes: bytes,
    mime: str = "audio/wav",
    hint: str = "",
) -> dict:
    """校验音频并转写：默认优先本地 SenseVoiceSmall INT8，异常或非 WAV 自动回退 Gemini。"""
    t0 = time.monotonic()
    if not audio_bytes:
        raise ValueError("音频内容为空，请重新录音。")
    if len(audio_bytes) > MAX_AUDIO_BYTES:
        raise ValueError("录音文件太大，请控制在 6 分钟以内。")

    norm_mime = _normalize_mime(mime)
    if STT_ENGINE != "gemini" and norm_mime == "audio/wav" and _has_local_model():
        try:
            text, used_model = call_local_sense_voice(audio_bytes)
            elapsed_ms = max(0, int((time.monotonic() - t0) * 1000))
            return {
                "text": text,
                "model": used_model,
                "elapsed_ms": elapsed_ms,
                "bytes": len(audio_bytes),
            }
        except Exception as e:
            log(f"[stt] local SenseVoice failed, falling back to Gemini: {type(e).__name__}: {e}")

    vocab_hint = _build_vocab_hint(store, extra_hint=hint)
    _last_stt_usage.data = {}
    raw_text, used_model = call_gemini_audio_stt(audio_bytes, norm_mime, vocab_hint=vocab_hint)
    usage = dict(getattr(_last_stt_usage, "data", {}) or {})
    if usage and hasattr(store, "record_api_usage"):
        try:
            from .pricing import estimate_cost_usd
            in_tok = int(usage.get("input_tokens") or 0)
            cached_tok = int(usage.get("cached_input_tokens") or 0)
            out_tok = int(usage.get("output_tokens") or 0)
            group_override = store.get_modelflare_group() if hasattr(store, "get_modelflare_group") else None
            cost = estimate_cost_usd(
                used_model,
                input_tokens=in_tok,
                cached_input_tokens=cached_tok,
                output_tokens=out_tok,
                cached_included_in_input=True,
                context_tokens=in_tok,
                group_override=group_override,
            )
            store.record_api_usage(
                source="stt",
                model=used_model,
                input_tokens=in_tok,
                cached_input_tokens=cached_tok,
                output_tokens=out_tok,
                cost_usd=cost,
                estimated=True,
            )
        except Exception:
            pass
    text = _polish_tech_terms(_clean_transcript(raw_text))
    elapsed_ms = max(0, int((time.monotonic() - t0) * 1000))
    return {
        "text": text,
        "model": used_model,
        "elapsed_ms": elapsed_ms,
        "bytes": len(audio_bytes),
    }
