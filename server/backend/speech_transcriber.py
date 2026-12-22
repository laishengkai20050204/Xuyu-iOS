"""多模态 AI 语音转写模块（基于 Gemini 原生音频输入 + 个人长期记忆词库提示）。"""
from __future__ import annotations

import base64
import json
import os
import re
import time
import urllib.error
import urllib.request

from .config import log

MAX_AUDIO_BYTES = 12 * 1024 * 1024  # 12 MB（约 6 分钟以上 16kHz 单声道 16-bit PCM WAV）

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


def _normalize_mime(mime: str) -> str:
    raw = (mime or "").split(";")[0].strip().lower()
    if not raw:
        return "audio/wav"
    if raw not in ALLOWED_AUDIO_MIMES:
        raise ValueError(f"不支持的音频格式：{raw}")
    return _MIME_ALIASES.get(raw, raw)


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


def call_gemini_audio_stt(
    audio_bytes: bytes,
    mime: str,
    vocab_hint: str = "",
) -> tuple[str, str]:
    """调用上游 Gemini 原生音频输入进行转写，返回 (raw_text, used_model)。"""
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
    """校验音频并调用 Gemini 多模态语音转写。"""
    t0 = time.monotonic()
    if not audio_bytes:
        raise ValueError("音频内容为空，请重新录音。")
    if len(audio_bytes) > MAX_AUDIO_BYTES:
        raise ValueError("录音文件太大，请控制在 6 分钟以内。")

    norm_mime = _normalize_mime(mime)
    vocab_hint = _build_vocab_hint(store, extra_hint=hint)
    raw_text, used_model = call_gemini_audio_stt(audio_bytes, norm_mime, vocab_hint=vocab_hint)
    text = _clean_transcript(raw_text)
    elapsed_ms = max(0, int((time.monotonic() - t0) * 1000))
    return {
        "text": text,
        "model": used_model,
        "elapsed_ms": elapsed_ms,
        "bytes": len(audio_bytes),
    }
