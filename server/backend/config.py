"""絮语后端全局配置常量与无状态辅助函数。"""
from __future__ import annotations

import json
import mimetypes
import os
import re
import struct
import sys
import unicodedata

# 密钥读进来以后从环境变量里拿掉，免得传给子进程
os.environ.pop("AGENT_API_KEY", None)
LEGACY_ACCESS = (os.environ.pop("XUYU_ACCESS_CODE", "") or "").strip()
os.environ.pop("ATOMIC_SERVE_KEY", None)
DASHSCOPE_API_KEY = (os.environ.pop("DASHSCOPE_API_KEY", "") or "").strip()
DASHSCOPE_WS_URL = (os.getenv("DASHSCOPE_WS_URL") or "wss://dashscope.aliyuncs.com/api-ws/v1/inference/").strip()
TTS_MODEL = (os.getenv("XUYU_TTS_MODEL") or "cosyvoice-v3-flash").strip()
TTS_DEFAULT_VOICE = (os.getenv("XUYU_TTS_VOICE") or "longxiaoxia_v3").strip()
VOICE_MODEL = (os.getenv("XUYU_VOICE_MODEL") or "openai-agent/gpt-6-luna").strip()
VOICE_EFFORT = (os.getenv("XUYU_VOICE_EFFORT") or "none").strip().lower()
VOICE_FAST_ENABLED = os.getenv("XUYU_VOICE_FAST", "1").strip().lower() not in ("0", "false", "no", "off")
VOICE_FAST_MODEL = (os.getenv("XUYU_VOICE_FAST_MODEL") or "gpt-6-luna").strip()
VOICE_SLOW_EFFORT = (os.getenv("XUYU_VOICE_SLOW_EFFORT") or "low").strip().lower()

LISTEN = ("127.0.0.1", int(os.getenv("XUYU_PORT", "8095")))
VOICE_WS_LISTEN = ("127.0.0.1", int(os.getenv("XUYU_VOICE_WS_PORT", "8096")))
DATA_ROOT = os.getenv("XUYU_DATA_DIR") or os.path.dirname(os.getenv("XUYU_DB", "/var/lib/xuyu/xuyu.db"))
USERS_FILE = os.getenv("XUYU_USERS_FILE", os.path.join(DATA_ROOT, "users.json"))
USERS_DIR = os.path.join(DATA_ROOT, "users")
MAX_JSON_BODY = 20 * 1024 * 1024
MAX_UPLOAD_BYTES = int(os.getenv("XUYU_MAX_UPLOAD", str(500 * 1024 * 1024)))
WATCH_INTERVAL = 0.5
USER_ID_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_-]{1,31}$")
TOKEN_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"
ID_RE = r"([A-Za-z0-9_-]{6,64})"
BARK_ICON_URL = os.getenv("XUYU_ICON_URL", "https://xuyu.laiapi.cn:8443/icon.png")


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def strip_hidden(s: str) -> str:
    return "".join(ch for ch in s if unicodedata.category(ch) != "Cf" or ch == "\u200d")


def safe_filename(name: str) -> str:
    name = os.path.basename((name or "").replace("\\", "/")).strip()
    name = re.sub(r"[\x00-\x1f<>:\"/\\|?*]+", "_", name)
    name = name.strip(". ")
    if not name:
        return "file"
    if len(name) > 120:
        stem, ext = os.path.splitext(name)
        name = stem[:100] + ext[:20]
    return name


def infer_kind(mime: str, name: str) -> str:
    m = (mime or "").lower().split(";")[0].strip()
    ext = os.path.splitext(name or "")[1].lower()
    if m == "image/svg+xml" or ext == ".svg":
        return "svg"
    if m.startswith("image/") or ext in (".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic", ".bmp"):
        return "image"
    if m == "text/html" or ext in (".html", ".htm"):
        return "html"
    if m == "application/pdf" or ext == ".pdf":
        return "pdf"
    if m.startswith("audio/") or ext in (".mp3", ".m4a", ".wav", ".aac", ".ogg", ".flac"):
        return "audio"
    if m.startswith("video/") or ext in (".mp4", ".mov", ".m4v", ".webm", ".mkv"):
        return "video"
    return "file"


def probe_image_size(path: str) -> dict:
    try:
        with open(path, "rb") as f:
            head = f.read(32)
            if len(head) >= 24 and head[:8] == b"\x89PNG\r\n\x1a\n":
                w, h = struct.unpack(">II", head[16:24])
                return {"width": w, "height": h}
            if len(head) >= 10 and head[:6] in (b"GIF87a", b"GIF89a"):
                w, h = struct.unpack("<HH", head[6:10])
                return {"width": w, "height": h}
            if len(head) >= 30 and head[:4] == b"RIFF" and head[8:12] == b"WEBP":
                chunk = head[12:16]
                if chunk == b"VP8X" and len(head) >= 30:
                    w = 1 + int.from_bytes(head[24:27], "little")
                    h = 1 + int.from_bytes(head[27:30], "little")
                    return {"width": w, "height": h}
                if chunk == b"VP8 " and len(head) >= 30:
                    w = struct.unpack("<H", head[26:28])[0] & 0x3FFF
                    h = struct.unpack("<H", head[28:30])[0] & 0x3FFF
                    return {"width": w, "height": h}
                if chunk == b"VP8L" and len(head) >= 25:
                    b0, b1, b2, b3 = head[21:25]
                    w = 1 + (((b1 & 0x3F) << 8) | b0)
                    h = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6))
                    return {"width": w, "height": h}
            if head[:2] == b"\xff\xd8":
                f.seek(2)
                while True:
                    marker_start = f.read(1)
                    if not marker_start:
                        break
                    if marker_start != b"\xff":
                        continue
                    marker = f.read(1)
                    while marker == b"\xff":
                        marker = f.read(1)
                    if not marker:
                        break
                    m = marker[0]
                    if m in (0xD8, 0xD9, 0x01) or (0xD0 <= m <= 0xD7):
                        continue
                    size_bytes = f.read(2)
                    if len(size_bytes) < 2:
                        break
                    seg_len = struct.unpack(">H", size_bytes)[0]
                    if m in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
                        sof = f.read(5)
                        if len(sof) == 5:
                            h, w = struct.unpack(">HH", sof[1:5])
                            return {"width": w, "height": h}
                        break
                    f.seek(max(0, seg_len - 2), 1)
    except Exception:
        pass
    return {}


def _norm_client_device(raw) -> str:
    s = str(raw or "").strip().lower()
    if s in ("desktop", "pc", "mac", "macos", "windows", "linux", "web"):
        return "desktop"
    if s in ("pad", "ipad", "tablet"):
        return "pad"
    if s in ("phone", "iphone", "ios", "android", "mobile"):
        return "phone"
    return ""


def _loads_json(raw, default):
    if not raw:
        return default
    try:
        return json.loads(raw)
    except ValueError:
        return default



def file_dto(row: dict, art_row: dict | None = None) -> dict:
    meta = _loads_json(row.get("meta_json"), {})
    out = {
        "id": row["id"],
        "kind": row["kind"],
        "title": (art_row["title"] if art_row and art_row.get("title") else None) or meta.get("title") or row["name"],
        "name": row["name"],
        "mime": row["mime"],
        "size": row["size"],
        "url": f"/v2/files/{row['id']}",
        "meta": meta,
    }
    if art_row is not None:
        out["scope"] = art_row.get("scope") or "session"
        out["mode"] = art_row["mode"]
        out["status"] = art_row["status"]
        out["state"] = _loads_json(art_row.get("state_json"), {})
        out["state_rev"] = int(art_row.get("state_rev") or 1)
        out["content_rev"] = int(art_row.get("content_rev") or 1)
        if art_row.get("description"):
            out["description"] = art_row["description"]
        if art_row.get("submit_label"):
            out["submit_label"] = art_row["submit_label"]
    return out


def format_artifact_submission(art_row: dict, state: dict, custom_summary: str) -> str:
    title = art_row.get("title") or "交互提交"
    if custom_summary:
        return f"[交互工件提交 · {title}]\n{custom_summary.strip()}"

    spec = _loads_json(art_row.get("spec_json"), {})
    fields = spec.get("fields") if isinstance(spec, dict) else None
    lines = [f"[交互工件提交 · {title}]"]
    if isinstance(fields, list) and fields:
        for f in fields:
            fid = f.get("id")
            if fid not in state:
                continue
            val = state[fid]
            label = f.get("label") or fid
            unit = f.get("unit") or ""
            if isinstance(val, list):
                disp = "、".join(str(x) for x in val) if val else "（未选）"
            elif isinstance(val, bool):
                disp = "是" if val else "否"
            elif isinstance(val, float) and val.is_integer():
                disp = f"{int(val)}{unit}"
            else:
                disp = f"{val}{unit}"
            lines.append(f"- {label}：{disp}")
    else:
        for k, v in state.items():
            lines.append(f"- {k}：{json.dumps(v, ensure_ascii=False) if isinstance(v, (dict, list)) else v}")
    return "\n".join(lines)
