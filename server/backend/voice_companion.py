"""实时语音陪伴模块：快模型多轮对话 + Microsoft Edge Neural TTS 语音合成。"""
from __future__ import annotations

import asyncio
import base64
import datetime
import json
import os
import re
import time
import urllib.error
import urllib.request
import uuid
from typing import Any
from zoneinfo import ZoneInfo

from engines._common import SEARCH_FALLBACK_MODEL, SEARCH_MODEL

from .config import log, strip_hidden
from .memory_extractor import schedule_extraction, schedule_title_generation
from .runtime import LOOP, submit_coro

VOICE_PRESETS: list[dict[str, Any]] = [
    {
        "id": "zh-CN-XiaoxiaoNeural",
        "name": "晓晓",
        "subtitle": "温暖自然 · 女声",
        "gender": "female",
        "rate": "+4%",
        "default": True,
    },
    {
        "id": "zh-CN-YunxiNeural",
        "name": "云希",
        "subtitle": "清朗温暖 · 男声",
        "gender": "male",
        "rate": "+4%",
        "default": False,
    },
    {
        "id": "zh-CN-XiaoyiNeural",
        "name": "晓伊",
        "subtitle": "轻快灵动 · 女声",
        "gender": "female",
        "rate": "+6%",
        "default": False,
    },
    {
        "id": "zh-CN-YunjianNeural",
        "name": "云健",
        "subtitle": "沉稳低沉 · 男声",
        "gender": "male",
        "rate": "+2%",
        "default": False,
    },
    {
        "id": "zh-CN-liaoning-XiaobeiNeural",
        "name": "晓北",
        "subtitle": "松弛口语 · 女声",
        "gender": "female",
        "rate": "+4%",
        "default": False,
    },
]

VOICE_BY_ID: dict[str, dict[str, Any]] = {v["id"]: v for v in VOICE_PRESETS}
DEFAULT_VOICE_ID = "zh-CN-XiaoxiaoNeural"

PERSONA_PRESETS: list[dict[str, Any]] = [
    {
        "id": "warm",
        "name": "温暖陪伴",
        "subtitle": "柔和共情，像懂你的老朋友",
        "default": True,
    },
    {
        "id": "candid",
        "name": "理性搭档",
        "subtitle": "清爽坦诚，一起理清思路",
        "default": False,
    },
    {
        "id": "casual",
        "name": "松弛闲聊",
        "subtitle": "轻松幽默，自然有生活气",
        "default": False,
    },
]

PERSONA_PROMPTS: dict[str, str] = {
    "warm": "你的语气柔和、真诚、有共情力，像懂用户的老朋友。先接住对方的情绪和想法，再自然接话，不说教、不端着。",
    "candid": "你的语气清爽、坦诚、有条理，像靠谱的思考搭档。直接给出有洞察的看法，帮对方理清思路，但不冷冰冰。",
    "casual": "你的语气松弛、轻松、带一点自然的生活气和轻幽默，像晚上散步时随口聊天的朋友。",
}

DEFAULT_PERSONA_ID = "warm"

_MAX_INPUT_CHARS = 2000
_MAX_TTS_CHARS = 1500
_MAX_HISTORY_MSGS = 16
_SHANGHAI_TZ = ZoneInfo("Asia/Shanghai")


def _period_of_day(hour: int) -> str:
    if 5 <= hour < 8:
        return "清晨"
    if 8 <= hour < 12:
        return "上午"
    if 12 <= hour < 14:
        return "中午"
    if 14 <= hour < 18:
        return "下午"
    if 18 <= hour < 20:
        return "傍晚"
    if 20 <= hour < 23:
        return "晚上"
    return "深夜"


def resolve_voice(voice: str) -> dict[str, Any]:
    vid = (voice or "").strip()
    return VOICE_BY_ID.get(vid, VOICE_BY_ID[DEFAULT_VOICE_ID])


def resolve_persona(persona: str) -> str:
    pid = (persona or "").strip()
    return pid if pid in PERSONA_PROMPTS else DEFAULT_PERSONA_ID


def clean_for_tts(text: str) -> str:
    """清理 Markdown、代码块、舞台动作括号与多余空白，保留自然口语文本。"""
    s = strip_hidden(text or "")
    # 移除围栏代码块
    s = re.sub(r"```[\s\S]*?```", " ", s)
    # 链接 [文字](url) -> 文字
    s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", s)
    # 裸 URL 去掉，避免语音逐字母朗读
    s = re.sub(r"https?://\S+", "", s)
    # 标题 / 引用 / 列表前缀
    s = re.sub(r"(?m)^\s{0,3}(?:#{1,6}\s+|>\s*|[-*+•]\s+|\d+[.、]\s+)", "", s)
    # 行内 Markdown 符号
    s = re.sub(r"[*_~`]+", "", s)
    # 舞台动作提示，如 （轻笑） / (smiles)
    s = re.sub(
        r"[（(]\s*(?:轻笑|微笑|笑了笑|叹气|停顿|沉默|小声|温柔地笑|点头| chuckle|laughs?|smiles?|sighs?|pauses?)\s*[）)]",
        "",
        s,
        flags=re.I,
    )
    # 压缩空白与换行
    s = re.sub(r"\r\n|\r", "\n", s)
    s = re.sub(r"[ \t]+", " ", s)
    s = re.sub(r"\n{2,}", "\n", s)
    return s.strip()


def split_spoken_sentences(text: str, max_chunk: int = 75) -> list[str]:
    """按句末标点拆分为适合低延迟分段朗读的短句，合并过短碎句避免停顿过于频繁。"""
    cleaned = clean_for_tts(text)
    if not cleaned:
        return []
    parts = re.split(r"(?<=[。！？!?；;\n])", cleaned)
    raw = [p.strip() for p in parts if p.strip()]
    if not raw:
        return [cleaned]

    chunks: list[str] = []
    buf = ""
    for piece in raw:
        if not buf:
            buf = piece
        elif len(buf) < 14 and len(buf) + len(piece) <= max_chunk:
            buf += piece
        elif len(buf) + len(piece) <= max_chunk and len(chunks) > 0:
            buf += piece
        else:
            chunks.append(buf)
            buf = piece
    if buf:
        chunks.append(buf)
    return chunks


def _run_async(coro, timeout: float = 20.0):
    if LOOP.is_running():
        return submit_coro(coro).result(timeout=timeout)
    return asyncio.run(coro)


async def _edge_tts_collect(text: str, voice_id: str, rate: str) -> bytes:
    import edge_tts

    comm = edge_tts.Communicate(text, voice=voice_id, rate=rate)
    audio_parts: list[bytes] = []
    async for chunk in comm.stream():
        if chunk.get("type") == "audio" and chunk.get("data"):
            audio_parts.append(chunk["data"])
    return b"".join(audio_parts)


def synthesize_speech(text: str, voice: str = "", rate: str = "") -> bytes:
    """使用 Microsoft Edge Neural TTS 合成 MP3 音频字节。"""
    cleaned = clean_for_tts(text)[:_MAX_TTS_CHARS]
    if not cleaned:
        return b""
    preset = resolve_voice(voice)
    voice_id = preset["id"]
    effective_rate = (rate or "").strip() or preset["rate"]
    if not re.match(r"^[+-]\d{1,2}%$", effective_rate):
        effective_rate = preset["rate"]
    return _run_async(_edge_tts_collect(cleaned, voice_id, effective_rate), timeout=20.0)


def _pick_voice_targets() -> list[tuple[str, str]]:
    """按实测低延迟排序构造回退链。"""
    override = (os.getenv("XUYU_VOICE_MODEL") or "").strip()
    haiku_env = (os.getenv("ANTHROPIC_DEFAULT_HAIKU_MODEL") or "").strip()
    targets: list[tuple[str, str]] = []
    seen: set[tuple[str, str]] = set()

    def _add(proto: str, model: str):
        m = (model or "").strip()
        if not m:
            return
        key = (proto, m)
        if key not in seen:
            seen.add(key)
            targets.append(key)

    if override:
        low = override.lower()
        if "gemini" in low:
            _add("gemini", override)
        elif "claude" in low:
            _add("anthropic", override)
        else:
            _add("responses", override)

    # 实测速度顺序：gemini-3.5-flash-lite (5.3s) -> claude-haiku-4-5 (6.4s) -> gemini-3.8-flash (13.5s)
    _add("gemini", SEARCH_FALLBACK_MODEL or "gemini-3.5-flash-lite")
    _add("anthropic", haiku_env or "claude-haiku-4-5")
    _add("gemini", "gemini-3.8-flash")
    _add("responses", SEARCH_MODEL)
    return targets


def _call_gemini_chat(
    base: str,
    token: str,
    model: str,
    system_prompt: str,
    messages: list[dict[str, str]],
) -> str:
    contents = [
        {
            "role": "model" if m["role"] == "assistant" else "user",
            "parts": [{"text": m["content"]}],
        }
        for m in messages
    ]
    payload = {
        "systemInstruction": {"parts": [{"text": system_prompt}]},
        "contents": contents,
        "generationConfig": {
            "temperature": 0.72,
            "maxOutputTokens": 260,
            "thinkingConfig": {"thinkingBudget": 0},
        },
    }
    req = urllib.request.Request(
        f"{base}/v1beta/models/{model}:generateContent",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "x-goog-api-key": token,
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))
    texts: list[str] = []
    for cand in data.get("candidates") or []:
        parts = (cand.get("content") or {}).get("parts") or []
        for p in parts:
            if isinstance(p, dict) and p.get("text"):
                texts.append(str(p["text"]))
    return "\n".join(texts).strip()


def _call_anthropic_chat(
    base: str,
    token: str,
    model: str,
    system_prompt: str,
    messages: list[dict[str, str]],
) -> str:
    api_msgs = [{"role": m["role"], "content": m["content"]} for m in messages]
    payload = {
        "model": model,
        "max_tokens": 260,
        "temperature": 0.72,
        "system": system_prompt,
        "messages": api_msgs,
    }
    req = urllib.request.Request(
        f"{base}/v1/messages",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "x-api-key": token,
            "Authorization": f"Bearer {token}",
            "anthropic-version": "2023-06-01",
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))
    texts: list[str] = []
    for block in data.get("content") or []:
        if isinstance(block, dict) and block.get("type") == "text" and block.get("text"):
            texts.append(str(block["text"]))
    return "\n".join(texts).strip()


def _call_responses_chat(
    base: str,
    token: str,
    model: str,
    system_prompt: str,
    messages: list[dict[str, str]],
) -> str:
    transcript = "\n".join(
        f"{'用户' if m['role'] == 'user' else '你'}：{m['content']}" for m in messages
    )
    payload = {
        "model": model,
        "instructions": system_prompt,
        "input": transcript,
    }
    req = urllib.request.Request(
        f"{base}/v1/responses",
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "xuyu-backend",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        data = json.loads(r.read().decode("utf-8", "ignore"))
    texts: list[str] = []
    for item in data.get("output") or []:
        if not isinstance(item, dict) or item.get("type") != "message":
            continue
        for part in item.get("content") or []:
            if isinstance(part, dict) and part.get("text"):
                texts.append(str(part["text"]))
    if not texts and isinstance(data.get("output_text"), str):
        texts.append(data["output_text"])
    return "\n".join(texts).strip()


def call_voice_llm(system_prompt: str, messages: list[dict[str, str]]) -> tuple[str, str]:
    """多轮快模型 HTTP 调用，返回 (reply_text, used_model)。失败时抛 RuntimeError。"""
    base = (os.getenv("ANTHROPIC_BASE_URL") or "https://modelflare.dev").rstrip("/")
    token = os.getenv("ANTHROPIC_AUTH_TOKEN") or os.getenv("ANTHROPIC_API_KEY") or ""
    if not token:
        raise RuntimeError("未配置上游模型令牌。")

    last_err = ""
    for proto, model in _pick_voice_targets():
        try:
            if proto == "gemini":
                out = _call_gemini_chat(base, token, model, system_prompt, messages)
            elif proto == "anthropic":
                out = _call_anthropic_chat(base, token, model, system_prompt, messages)
            else:
                out = _call_responses_chat(base, token, model, system_prompt, messages)
            if out:
                return out, f"{proto}/{model}"
        except urllib.error.HTTPError as e:
            try:
                detail = e.read().decode("utf-8", "ignore")[:180]
            except Exception:
                detail = ""
            last_err = f"{proto}/{model} HTTP {e.code} {detail}"
            log(f"[voice] llm fallback: {last_err}")
        except Exception as e:
            last_err = f"{proto}/{model} {type(e).__name__}: {e}"
            log(f"[voice] llm fallback: {last_err}")
    raise RuntimeError(f"语音对话模型暂时不可用：{last_err or 'empty'}")


def _build_voice_system_prompt(store, persona_id: str) -> str:
    now_sh = datetime.datetime.now(_SHANGHAI_TZ)
    period = _period_of_day(now_sh.hour)
    time_line = now_sh.strftime(f"%Y-%m-%d %H:%M（{period}）")

    persona_desc = PERSONA_PROMPTS.get(persona_id, PERSONA_PROMPTS[DEFAULT_PERSONA_ID])
    parts = [
        "你是「絮语」，正在和用户进行一对一的实时语音通话陪伴。",
        persona_desc,
        "",
        "说话规则（务必严格遵守）：",
        "1. 像真人开口说话一样自然回应，使用用户当前使用的语言（默认简体中文）。",
        "2. 严禁使用任何 Markdown 格式、列表符号、标题、代码、网址、表情符号或括号里的动作描写（例如不要写（轻笑））。",
        "3. 保持简洁口语化，通常 1 到 4 句短句（约 30～110 字），除非用户明确要求讲故事或展开细节。",
        "4. 不要用机械的客服套话结尾（例如“还有什么我可以帮你的吗？”“请问需要我做什么？”）。",
        "5. 如果用户让你改代码、操控云浏览器或执行文件任务，自然地口头说明当前在语音模式里聊不了太重的操作，建议回到文字对话里交给主助手执行。",
        f"",
        f"当前时间：{time_line}",
    ]

    try:
        mem_ctx, enabled, _ = store.build_memory_prompt(is_ephemeral=False)
        if enabled and mem_ctx:
            parts.extend(["", "你对用户的长期记忆（自然融入理解，不要刻意复述）：", mem_ctx])
    except Exception as e:
        log(f"[voice] load memory warn: {e}")

    return "\n".join(parts)


def handle_voice_turn(
    store,
    *,
    conv_id: str,
    text: str,
    voice: str = "",
    persona: str = "",
    rate: str = "",
) -> dict[str, Any]:
    """处理一轮语音对话：载入上下文 → 快模型回复 → 落库 → 后台记忆/标题 → 合成首段语音。"""
    t0 = time.monotonic()
    user_text = (text or "").strip()
    if not user_text:
        raise ValueError("没有听清你说的话，请再说一次。")
    if len(user_text) > _MAX_INPUT_CHARS:
        user_text = user_text[:_MAX_INPUT_CHARS]

    preset = resolve_voice(voice)
    voice_id = preset["id"]
    persona_id = resolve_persona(persona)

    cid = (conv_id or "").strip()
    now = time.time()
    if cid:
        if not re.match(r"^[A-Za-z0-9._-]{1,64}$", cid):
            raise ValueError("对话 ID 格式不对。")
        exists = store.q1("SELECT id FROM conversations WHERE id=?", (cid,))
        if not exists:
            store.x(
                "INSERT INTO conversations(id,title,model,created_at,updated_at,title_source) VALUES(?,?,?,?,?,?)",
                (cid, "语音陪伴", "voice/companion", now, now, "default"),
            )
    else:
        cid = "c_" + uuid.uuid4().hex[:12]
        store.x(
            "INSERT INTO conversations(id,title,model,created_at,updated_at,title_source) VALUES(?,?,?,?,?,?)",
            (cid, "语音陪伴", "voice/companion", now, now, "default"),
        )

    rows = store.q(
        """SELECT role, content FROM messages
           WHERE conv_id=? AND role IN ('user', 'assistant') AND COALESCE(TRIM(content), '') != ''
           ORDER BY ord DESC LIMIT ?""",
        (cid, _MAX_HISTORY_MSGS),
    )
    rows.reverse()

    chat_messages: list[dict[str, str]] = [
        {"role": str(r["role"]), "content": strip_hidden(str(r["content"] or "")).strip()}
        for r in rows
        if strip_hidden(str(r["content"] or "")).strip()
    ]
    chat_messages.append({"role": "user", "content": user_text})

    system_prompt = _build_voice_system_prompt(store, persona_id)
    raw_reply, used_model = call_voice_llm(system_prompt, chat_messages)
    reply = clean_for_tts(raw_reply)
    if not reply:
        reply = raw_reply.strip() or "我刚刚有点走神，你再说一遍好吗？"
    sentences = split_spoken_sentences(reply) or [reply]

    # 持久化本轮消息到主对话历史
    user_msg_id = "m_" + uuid.uuid4().hex[:12]
    asst_msg_id = "m_" + uuid.uuid4().hex[:12]
    now2 = time.time()
    with store.lock:
        ord_row = store.q1("SELECT COALESCE(MAX(ord), 0) AS m FROM messages WHERE conv_id=?", (cid,))
        next_ord = int((ord_row or {}).get("m") or 0) + 1
        store.db.execute(
            "INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
            (user_msg_id, cid, next_ord, "user", user_text, "done", f"voice/{used_model}", "", now2),
        )
        store.db.execute(
            "INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
            (asst_msg_id, cid, next_ord + 1, "assistant", reply, "done", f"voice/{used_model}", "", now2 + 0.001),
        )
        store.db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (now2 + 0.001, cid))

    # 后台异步生成标题与提取长期记忆
    try:
        schedule_title_generation(store, cid, user_text=user_text, assistant_text=reply)
    except Exception as e:
        log(f"[voice] schedule title warn: {e}")
    try:
        schedule_extraction(store, cid)
    except Exception as e:
        log(f"[voice] schedule memory extract warn: {e}")

    # 短回复一次合成整段，长回复仅先合成首句以压低首响时间
    covers_all = len(sentences) <= 1 or len(reply) <= 90
    tts_text = reply if covers_all else sentences[0]
    audio_b64 = ""
    try:
        audio_bytes = synthesize_speech(tts_text, voice=voice_id, rate=rate)
        if audio_bytes:
            audio_b64 = base64.b64encode(audio_bytes).decode("ascii")
    except Exception as e:
        log(f"[voice] TTS failed ({voice_id}): {type(e).__name__}: {e}")

    latency_ms = max(0, int((time.monotonic() - t0) * 1000))
    return {
        "conv_id": cid,
        "user_message_id": user_msg_id,
        "assistant_message_id": asst_msg_id,
        "reply": reply,
        "sentences": sentences,
        "first_audio_b64": audio_b64,
        "audio_mime": "audio/mpeg",
        "first_audio_covers_all": covers_all,
        "voice": voice_id,
        "persona": persona_id,
        "model": used_model,
        "latency_ms": latency_ms,
    }
