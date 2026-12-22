#!/usr/bin/env python3
"""絮语后端 v2.7：双引擎分流（Codex SDK / Claude Agent SDK）+ 会话/账号工件解耦 + 多账号物理隔离。

目录结构（/var/lib/xuyu/）：
  users.json                     多访问码用户注册表（支持命令行热更新，免重启生效）
  users/
    admin/                       老数据首次启动自动平滑迁移至此
      xuyu.db
      MEMORY.md
      workspaces/
      account_artifacts/
    <user_id>/
      xuyu.db
      MEMORY.md
      workspaces/
      account_artifacts/

HTTP 接口（v2.7，100% 向后兼容现有 iOS 客户端）：
  GET    /v2/me                                  当前登录账号信息（id / name / role / tools_mode）
  GET    /v2/models                              可选模型列表
  POST   /v2/files                               上传任意文件
  GET    /v2/files/{id}                          下载/预览当前用户的文件
  PATCH  /v2/artifacts/{id}/state                同步交互式 Artifact 状态
  POST   /v2/artifacts/{id}/submit               提交提问表单或交互式 HTML 并续跑会话
  GET    /v2/conversations                       当前用户的对话列表
  GET    /v2/conversations/{id}                  当前用户的对话详情
  PATCH  /v2/conversations/{id}                  改标题
  DELETE /v2/conversations/{id}                  删除对话、工作区及关联记录
  POST   /v2/conversations/{id}/messages         提交任务
  GET    /v2/runs/{id}                           轻量轮询状态与整包结果
  POST   /v2/runs/{id}/stop                      停止任务
"""
from __future__ import annotations

import asyncio
import fcntl
import hashlib
import hmac
import json
import mimetypes
import os
import re
import secrets
import shutil
import signal
import sqlite3
import struct
import sys
import threading
import time
import traceback
import unicodedata
import urllib.error
import urllib.request
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlsplit

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from cloud_browser import CLOUD_BROWSER
from engines import AgentEngine, AgentInput, AgentSnapshot, ArtifactRef, InputFile, build_agents
from engines._common import safe_urlopen, validate_url_target
from mcp_oauth import (
    consume_pending_state,
    exchange_code_for_token,
    oauth_public_dto,
    refresh_oauth_token,
    render_callback_html,
    start_oauth_flow,
)

# 密钥读进来以后从环境变量里拿掉，免得传给子进程
os.environ.pop("AGENT_API_KEY", None)
LEGACY_ACCESS = (os.environ.pop("XUYU_ACCESS_CODE", "") or "").strip()
os.environ.pop("ATOMIC_SERVE_KEY", None)

LISTEN = ("127.0.0.1", int(os.getenv("XUYU_PORT", "8095")))
DATA_ROOT = os.getenv("XUYU_DATA_DIR") or os.path.dirname(os.getenv("XUYU_DB", "/var/lib/xuyu/xuyu.db"))
USERS_FILE = os.getenv("XUYU_USERS_FILE", os.path.join(DATA_ROOT, "users.json"))
USERS_DIR = os.path.join(DATA_ROOT, "users")
MAX_JSON_BODY = 20 * 1024 * 1024
MAX_UPLOAD_BYTES = int(os.getenv("XUYU_MAX_UPLOAD", str(100 * 1024 * 1024)))
WATCH_INTERVAL = 0.5
USER_ID_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_-]{1,31}$")
TOKEN_ALPHABET = "abcdefghjkmnpqrstuvwxyz23456789"


def gen_token() -> str:
    return "-".join("".join(secrets.choice(TOKEN_ALPHABET) for _ in range(4)) for _ in range(4))


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.scrypt(password.encode("utf-8"), salt=salt, n=16384, r=8, p=1, dklen=32)
    return f"scrypt${salt.hex()}${dk.hex()}"


def verify_password(password: str, stored_hash: str) -> bool:
    if not stored_hash or not password:
        return False
    parts = stored_hash.split("$")
    if len(parts) != 3 or parts[0] != "scrypt":
        return False
    try:
        salt = bytes.fromhex(parts[1])
        expected = bytes.fromhex(parts[2])
        dk = hashlib.scrypt(password.encode("utf-8"), salt=salt, n=16384, r=8, p=1, dklen=len(expected))
        return hmac.compare_digest(dk, expected)
    except Exception:
        return False


class LoginRateLimiter:
    """简易内存防暴力破解限流：5 分钟内失败超过 10 次冷却 60 秒。"""

    def __init__(self, max_fails: int = 10, window_s: int = 300, lock_s: int = 60):
        self.max_fails = max_fails
        self.window_s = window_s
        self.lock_s = lock_s
        self._lock = threading.Lock()
        self._fails: dict[str, list[float]] = {}
        self._blocked_until: dict[str, float] = {}

    def check(self, key: str) -> int:
        now = time.time()
        with self._lock:
            until = self._blocked_until.get(key, 0.0)
            if until > now:
                return max(1, int(until - now))
            return 0

    def record_fail(self, key: str):
        now = time.time()
        with self._lock:
            arr = [t for t in self._fails.get(key, []) if now - t < self.window_s]
            arr.append(now)
            self._fails[key] = arr
            if len(arr) >= self.max_fails:
                self._blocked_until[key] = now + self.lock_s
                self._fails[key] = []

    def clear(self, key: str):
        with self._lock:
            self._fails.pop(key, None)
            self._blocked_until.pop(key, None)


LOGIN_LIMITER = LoginRateLimiter()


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


BARK_ICON_URL = os.getenv("XUYU_ICON_URL", "https://xuyu.laiapi.cn:8443/icon.png")


def normalize_bark_url(raw: str) -> str:
    """从用户输入（纯链接、带示例 title/body 的 Bark URL 或整段 curl 命令）中提取干净的 Bark 推送基地址。"""
    s = (raw or "").strip()
    if not s:
        return ""
    m = re.search(r"https?://[^\s'\"]+", s)
    if m:
        s = m.group(0)
    elif not s.lower().startswith(("http://", "https://")):
        s = "https://" + s
    p = urlsplit(s)
    if p.scheme not in ("http", "https") or not p.netloc:
        return ""
    segs = [seg for seg in p.path.split("/") if seg]
    if not segs:
        return ""
    return f"{p.scheme}://{p.netloc}/{segs[0]}"


def _clean_push_preview(text: str, limit: int = 140) -> str:
    s = strip_hidden(text or "")
    s = re.sub(r"```[\s\S]*?```", " [代码块] ", s)
    s = re.sub(r"[#*`>~_\[\]]+", "", s)
    s = " ".join(s.split())
    if len(s) > limit:
        return s[:limit] + "…"
    return s


def send_bark_push(
    bark_url: str,
    title: str,
    body: str,
    group: str = "絮语",
    url_link: str = "",
    icon: str = "",
    allow_private: bool = False,
) -> tuple[bool, str]:
    endpoint = normalize_bark_url(bark_url)
    if not endpoint:
        return False, "Bark 推送地址格式无效。"
    ok_url, url_err = validate_url_target(endpoint, allow_private=allow_private)
    if not ok_url:
        return False, url_err
    payload: dict[str, object] = {
        "title": (title or "絮语").strip()[:80],
        "body": (body or "任务已完成").strip()[:260],
        "group": (group or "絮语").strip()[:40],
    }
    ic = (icon or BARK_ICON_URL).strip()
    if ic:
        payload["icon"] = ic
    if url_link:
        payload["url"] = url_link
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(
        endpoint,
        data=data,
        method="POST",
        headers={
            "Content-Type": "application/json; charset=utf-8",
            "User-Agent": "xuyu-backend/2.7",
        },
    )
    try:
        with safe_urlopen(req, timeout=8, allow_private=allow_private) as resp:
            raw = resp.read().decode("utf-8", "ignore")
            code = getattr(resp, "status", 200)
            if 200 <= code < 300:
                try:
                    obj = json.loads(raw) if raw else {}
                    if isinstance(obj, dict) and obj.get("code") not in (None, 200):
                        return False, str(obj.get("message") or f"Bark 返回错误码 {obj.get('code')}")
                except ValueError:
                    pass
                return True, "ok"
            return False, f"Bark HTTP {code}"
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            detail = e.read().decode("utf-8", "ignore")[:120]
        except Exception:
            pass
        return False, f"Bark HTTP {e.code} {detail}".strip()
    except Exception as e:
        return False, f"推送失败：{type(e).__name__}: {e}"


MCP_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$")


def normalize_mcp_payload(body: dict, tools_mode: str, existing: dict | None = None) -> tuple[dict | None, str | None, int]:
    """校验并规范化单个 MCP 服务配置，按账号权限隔离（safe 模式禁止 stdio）。"""
    ex_cfg = _loads_json(existing.get("config_json"), {}) if existing else {}
    name = str(body.get("name") if "name" in body else (existing["name"] if existing else "")).strip()
    if not name or not MCP_NAME_RE.match(name):
        return None, "MCP 名称仅支持 1-40 位字母、数字、下划线或短横线，且需以字母或数字开头。", 400
    if name.lower() == "xuyu":
        return None, "名称 xuyu 为系统内置保留名，请换一个名称。", 400

    raw_t = body.get("transport") if "transport" in body else body.get("type")
    if raw_t is None and existing:
        raw_t = existing["transport"]
    transport = str(raw_t or "").strip().lower()
    if transport in ("streamable_http", "streamable-http", "streamablehttp"):
        transport = "http"
    if not transport:
        if body.get("command") or ex_cfg.get("command"):
            transport = "stdio"
        elif body.get("url") or ex_cfg.get("url"):
            u0 = str(body.get("url") or ex_cfg.get("url") or "").lower()
            transport = "sse" if "/sse" in u0 else "http"
    if transport not in ("http", "sse", "stdio"):
        return None, "传输类型仅支持 http、sse 或 stdio。", 400

    if transport == "stdio" and tools_mode != "full":
        return None, "当前账号为安全模式，仅支持远程 HTTP / SSE MCP；本地 Stdio MCP 仅完整权限账号可用。", 403

    enabled = bool(body["enabled"]) if "enabled" in body else (bool(existing["enabled"]) if existing else True)

    def _clean_str_map(val) -> dict[str, str]:
        if not isinstance(val, dict):
            return {}
        out: dict[str, str] = {}
        for k, v in val.items():
            ks = str(k or "").strip()
            if not ks:
                continue
            out[ks] = str(v if v is not None else "")
        return out

    if transport in ("http", "sse"):
        url = str(body.get("url") if "url" in body else ex_cfg.get("url", "")).strip()
        if not url or not url.lower().startswith(("http://", "https://")):
            return None, "远程 MCP 的 URL 必须以 http:// 或 https:// 开头。", 400
        ok_url, url_err = validate_url_target(url, allow_private=(tools_mode == "full"))
        if not ok_url:
            return None, url_err, 403
        headers = _clean_str_map(body["headers"]) if "headers" in body else _clean_str_map(ex_cfg.get("headers"))
        cfg: dict = {"url": url}
        if headers:
            cfg["headers"] = headers
        oauth = dict(ex_cfg.get("oauth")) if isinstance(ex_cfg.get("oauth"), dict) else {}
        old_url = str(ex_cfg.get("url") or "").strip()
        if old_url and old_url != url:
            for k in ("access_token", "refresh_token", "expires_at", "authorized_at", "authorization_endpoint", "token_endpoint", "registration_endpoint", "issuer", "resource"):
                oauth.pop(k, None)
        if "oauth_client_id" in body:
            cid = str(body.get("oauth_client_id") or "").strip()
            if cid:
                oauth["client_id"] = cid
                oauth["manual_client"] = True
            else:
                oauth.pop("client_id", None)
                oauth["manual_client"] = False
        if "oauth_client_secret" in body:
            csec = str(body.get("oauth_client_secret") or "").strip()
            if csec:
                oauth["client_secret"] = csec
        if body.get("oauth_clear_secret"):
            oauth.pop("client_secret", None)
        if "oauth_scope" in body:
            sc = str(body.get("oauth_scope") or "").strip()
            if sc:
                oauth["scope"] = sc
            else:
                oauth.pop("scope", None)
        if oauth:
            cfg["oauth"] = oauth
    else:
        command = str(body.get("command") if "command" in body else ex_cfg.get("command", "")).strip()
        if not command:
            return None, "Stdio MCP 必须填写启动命令（command），如 npx、uvx 或 python3。", 400
        if "args" in body:
            raw_args = body.get("args")
            if isinstance(raw_args, str):
                args = [a for a in raw_args.split() if a]
            elif isinstance(raw_args, list):
                args = [str(a) for a in raw_args if str(a).strip()]
            else:
                args = []
        else:
            args = [str(a) for a in (ex_cfg.get("args") or [])]
        env = _clean_str_map(body["env"]) if "env" in body else _clean_str_map(ex_cfg.get("env"))
        cfg = {"command": command, "args": args}
        if env:
            cfg["env"] = env

    return {"name": name, "transport": transport, "config": cfg, "enabled": enabled}, None, 200


async def probe_mcp_server(transport: str, cfg: dict, allow_private: bool = False) -> tuple[bool, dict]:
    """真实执行一次 MCP 握手与 tools/list 探测，返回连通状态与工具清单。"""
    from mcp import ClientSession

    if transport in ("http", "sse"):
        ok_url, url_err = validate_url_target(str(cfg.get("url") or ""), allow_private=allow_private)
        if not ok_url:
            return False, {"error": {"message": url_err}}

    t0 = time.time()

    async def _run() -> list[dict]:
        if transport == "http":
            import httpx2
            from mcp.client.streamable_http import streamable_http_client

            headers = cfg.get("headers") or {}
            async with httpx2.AsyncClient(headers=headers, timeout=10.0, follow_redirects=False) as hclient:
                async with streamable_http_client(cfg["url"], http_client=hclient) as streams:
                    r_stream, w_stream = streams[0], streams[1]
                    async with ClientSession(r_stream, w_stream) as session:
                        await session.initialize()
                        res = await session.list_tools()
                        return [
                            {"name": t.name, "description": (t.description or "")[:120]}
                            for t in (res.tools or [])
                        ]
        elif transport == "sse":
            from mcp.client.sse import sse_client

            headers = cfg.get("headers") or None
            async with sse_client(cfg["url"], headers=headers, timeout=8.0, sse_read_timeout=12.0) as streams:
                r_stream, w_stream = streams[0], streams[1]
                async with ClientSession(r_stream, w_stream) as session:
                    await session.initialize()
                    res = await session.list_tools()
                    return [
                        {"name": t.name, "description": (t.description or "")[:120]}
                        for t in (res.tools or [])
                    ]
        elif transport == "stdio":
            from mcp.client.stdio import StdioServerParameters, stdio_client

            merged_env = dict(os.environ)
            merged_env.update(cfg.get("env") or {})
            params = StdioServerParameters(
                command=cfg["command"],
                args=list(cfg.get("args") or []),
                env=merged_env,
            )
            async with stdio_client(params) as (r_stream, w_stream):
                async with ClientSession(r_stream, w_stream) as session:
                    await session.initialize()
                    res = await session.list_tools()
                    return [
                        {"name": t.name, "description": (t.description or "")[:120]}
                        for t in (res.tools or [])
                    ]
        else:
            raise ValueError(f"不支持的传输类型：{transport}")

    try:
        tools = await asyncio.wait_for(_run(), timeout=14.0)
        elapsed_ms = int((time.time() - t0) * 1000)
        return True, {
            "ok": True,
            "elapsed_ms": elapsed_ms,
            "tool_count": len(tools),
            "tools": tools[:40],
        }
    except asyncio.TimeoutError:
        return False, {"error": {"message": "连接 MCP 超时（14 秒），请检查地址、鉴权头或命令是否可用。"}}
    except Exception as e:
        msg = str(e).strip() or type(e).__name__
        if hasattr(e, "exceptions") and getattr(e, "exceptions"):
            first = e.exceptions[0]
            msg = str(first).strip() or type(first).__name__
        if transport in ("http", "sse") and re.search(r"\b401\b|unauthorized|invalid_token", msg, re.I):
            return False, {
                "error": {"message": "MCP 需要 OAuth 授权（401），请点击卡片上的「OAuth 授权」完成登录。"},
                "needs_oauth": True,
            }
        return False, {"error": {"message": f"MCP 连接失败：{msg[:220]}"}}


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


# ================= 多账号注册表（热加载，命令行改完立即可用） =================

@dataclass
class UserProfile:
    id: str
    username: str
    name: str
    role: str              # admin | member
    tools_mode: str        # full | safe
    token: str
    password_hash: str
    cwd: str
    disabled: bool = False
    created_at: float = 0.0

    def public_dict(self) -> dict:
        return {
            "id": self.id,
            "username": self.username,
            "name": self.name,
            "role": self.role,
            "tools_mode": self.tools_mode,
            "has_password": bool(self.password_hash),
        }


class UserRegistry:
    def __init__(self, path: str):
        self.path = path
        self._lock = threading.RLock()
        self._mtime_ns: int = -1
        self._raw: dict = {"version": 1, "users": [], "invites": []}
        self._users: dict[str, UserProfile] = {}

    def _parse_raw(self, raw: dict):
        parsed: dict[str, UserProfile] = {}
        for item in raw.get("users") or []:
            if not isinstance(item, dict):
                continue
            uid = str(item.get("id") or "").strip()
            tok = str(item.get("token") or "").strip()
            if not uid or not tok:
                continue
            role = "admin" if item.get("role") == "admin" else "member"
            tmode = item.get("tools_mode")
            if tmode not in ("full", "safe"):
                tmode = "full" if role == "admin" else "safe"
            cwd = str(item.get("cwd") or os.path.join(USERS_DIR, uid)).strip()
            uname = str(item.get("username") or uid).strip().lower()
            parsed[uid] = UserProfile(
                id=uid,
                username=uname,
                name=str(item.get("name") or uid),
                role=role,
                tools_mode=tmode,
                token=tok,
                password_hash=str(item.get("password_hash") or ""),
                cwd=cwd,
                disabled=bool(item.get("disabled", False)),
                created_at=float(item.get("created_at") or 0.0),
            )
        self._raw = raw
        self._users = parsed

    def _reload_if_needed(self):
        with self._lock:
            try:
                st = os.stat(self.path)
            except FileNotFoundError:
                return
            if st.st_mtime_ns == self._mtime_ns:
                return
            try:
                raw = json.load(open(self.path, encoding="utf-8"))
                if not isinstance(raw, dict):
                    return
                raw.setdefault("users", [])
                raw.setdefault("invites", [])
            except Exception as e:
                log(f"[users] 读取 {self.path} 失败：{e}")
                return
            self._parse_raw(raw)
            self._mtime_ns = st.st_mtime_ns

    def _save_locked(self):
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        lock_path = self.path + ".lock"
        lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            tmp = f"{self.path}.tmp.{os.getpid()}.{threading.get_ident()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(self._raw, f, ensure_ascii=False, indent=2)
                f.write("\n")
            os.replace(tmp, self.path)
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)
        self._parse_raw(self._raw)
        try:
            self._mtime_ns = os.stat(self.path).st_mtime_ns
        except OSError:
            self._mtime_ns = -1

    def authenticate(self, token: str) -> UserProfile | None:
        tok = (token or "").strip()
        if not tok:
            return None
        self._reload_if_needed()
        tok_b = tok.encode()
        with self._lock:
            matched: UserProfile | None = None
            for u in self._users.values():
                if u.disabled:
                    continue
                if hmac.compare_digest(tok_b, u.token.encode()):
                    matched = u
            return matched

    def login(self, username: str, password: str) -> tuple[UserProfile | None, str]:
        uname = (username or "").strip().lower()
        pw = password or ""
        if not uname or not pw:
            return None, "请输入账号和密码。"
        self._reload_if_needed()
        with self._lock:
            target = None
            for u in self._users.values():
                if u.username.lower() == uname or u.id.lower() == uname:
                    target = u
                    break
            if target is None:
                return None, "账号或密码错误。"
            if target.disabled:
                return None, "该账号已被停用，请联系管理员。"
            if target.password_hash:
                if verify_password(pw, target.password_hash):
                    return target, ""
                return None, "账号或密码错误。"
            # 兼容尚未设密码的老账号（例如刚迁移的 admin）：允许用原访问码登录
            if hmac.compare_digest(pw.strip().encode(), target.token.encode()):
                return target, ""
            return None, "该账号尚未设置登录密码，请使用访问码登录，或联系管理员设置密码。"

    def register(self, username: str, password: str, name: str, invite_code: str) -> tuple[UserProfile | None, str]:
        uid = (username or "").strip().lower()
        pw = password or ""
        disp = (name or "").strip()[:30] or uid
        inv_code = (invite_code or "").strip().upper()
        if not USER_ID_RE.match(uid):
            return None, "账号需为 2-32 位字母、数字、下划线或短横线，且以字母或数字开头。"
        if len(pw) < 6 or len(pw) > 128:
            return None, "密码长度需在 6 到 128 位之间。"
        if not inv_code:
            return None, "请输入邀请码。"

        with self._lock:
            self._reload_if_needed()
            for u in self._users.values():
                if u.id.lower() == uid or u.username.lower() == uid:
                    return None, "该账号已被注册，请换一个用户名。"

            invites = self._raw.setdefault("invites", [])
            matched_inv = None
            for inv in invites:
                if isinstance(inv, dict) and str(inv.get("code") or "").strip().upper() == inv_code:
                    matched_inv = inv
                    break
            if matched_inv is None:
                return None, "邀请码无效，请联系管理员获取。"
            max_uses = int(matched_inv.get("max_uses") or 1)
            used = int(matched_inv.get("used") or 0)
            if used >= max_uses:
                return None, "该邀请码已用完，请联系管理员获取新邀请码。"

            role = "admin" if matched_inv.get("role") == "admin" else "member"
            tmode = matched_inv.get("tools_mode")
            if tmode not in ("full", "safe"):
                tmode = "full" if role == "admin" else "safe"
            tok = gen_token()
            existing_toks = {u.token for u in self._users.values()}
            while tok in existing_toks:
                tok = gen_token()

            user_dir = os.path.join(USERS_DIR, uid)
            os.makedirs(os.path.join(user_dir, "workspaces", "_staging"), exist_ok=True)
            entry = {
                "id": uid,
                "username": uid,
                "name": disp,
                "role": role,
                "tools_mode": tmode,
                "token": tok,
                "password_hash": hash_password(pw),
                "cwd": user_dir,
                "disabled": False,
                "created_at": time.time(),
            }
            self._raw.setdefault("users", []).append(entry)
            matched_inv["used"] = used + 1
            self._save_locked()
            return self._users.get(uid), ""

    def set_password(self, user_id: str, old_password: str, new_password: str, rotate_token: bool = False) -> tuple[UserProfile | None, str]:
        if len(new_password or "") < 6 or len(new_password or "") > 128:
            return None, "新密码长度需在 6 到 128 位之间。"
        with self._lock:
            self._reload_if_needed()
            raw_users = self._raw.setdefault("users", [])
            target_dict = next((x for x in raw_users if isinstance(x, dict) and x.get("id") == user_id), None)
            if target_dict is None:
                return None, "账号不存在。"
            existing_hash = str(target_dict.get("password_hash") or "")
            if existing_hash:
                if not verify_password(old_password or "", existing_hash):
                    return None, "当前密码不正确。"
            target_dict["password_hash"] = hash_password(new_password)
            if rotate_token:
                target_dict["token"] = gen_token()
            self._save_locked()
            return self._users.get(user_id), ""

    def get(self, user_id: str) -> UserProfile | None:
        self._reload_if_needed()
        with self._lock:
            return self._users.get(user_id)

    def all_users(self) -> list[UserProfile]:
        self._reload_if_needed()
        with self._lock:
            return list(self._users.values())


def migrate_legacy_to_admin():
    """首次升级到 v2.5 时，平滑将旧单用户数据迁移到 users/admin/，并初始化 users.json。"""
    os.makedirs(USERS_DIR, exist_ok=True)
    admin_dir = os.path.join(USERS_DIR, "admin")
    os.makedirs(admin_dir, exist_ok=True)

    legacy_db = os.path.join(DATA_ROOT, "xuyu.db")
    admin_db = os.path.join(admin_dir, "xuyu.db")
    if os.path.isfile(legacy_db) and not os.path.isfile(admin_db):
        log("[migrate] 检测到旧版单用户数据库，正在平滑迁移至 users/admin/ …")
        try:
            conn = sqlite3.connect(legacy_db, isolation_level=None)
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            conn.close()
        except Exception as e:
            log(f"[migrate] WAL checkpoint 提示：{e}")
        shutil.move(legacy_db, admin_db)
        for suffix in ("-wal", "-shm"):
            p = legacy_db + suffix
            if os.path.exists(p):
                shutil.move(p, admin_db + suffix)
        log("[migrate] xuyu.db 迁移完成")

    legacy_ws = os.path.join(DATA_ROOT, "workspaces")
    admin_ws = os.path.join(admin_dir, "workspaces")
    if os.path.isdir(legacy_ws) and not os.path.exists(admin_ws):
        shutil.move(legacy_ws, admin_ws)
        log("[migrate] workspaces/ 迁移至 users/admin/workspaces/")

    legacy_mem = os.path.join(DATA_ROOT, "MEMORY.md")
    admin_mem = os.path.join(admin_dir, "MEMORY.md")
    if os.path.isfile(legacy_mem) and not os.path.exists(admin_mem):
        shutil.move(legacy_mem, admin_mem)
        log("[migrate] MEMORY.md 迁移至 users/admin/MEMORY.md")

    if not os.path.isfile(USERS_FILE):
        if not LEGACY_ACCESS:
            raise RuntimeError("首次初始化缺少 XUYU_ACCESS_CODE，无法创建默认 admin 账号。")
        payload = {
            "version": 1,
            "users": [
                {
                    "id": "admin",
                    "name": "管理员",
                    "role": "admin",
                    "tools_mode": "full",
                    "token": LEGACY_ACCESS,
                    "cwd": admin_dir,
                    "disabled": False,
                    "created_at": time.time(),
                }
            ],
        }
        tmp = USERS_FILE + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
            f.write("\n")
        os.replace(tmp, USERS_FILE)
        log(f"[migrate] 已创建多账号注册表 {USERS_FILE}（默认账号：admin）")


# ================= 单用户独立数据仓（一户一目录一库） =================

AGENTS: list[AgentEngine] = []
LOOP = asyncio.new_event_loop()
REGISTRY = UserRegistry(USERS_FILE)
_stores_lock = threading.RLock()
STORES: dict[str, "UserStore"] = {}


def agent_for(model: str, tools_mode: str = "full") -> AgentEngine:
    return next(a for a in AGENTS if a.handles(model, tools_mode))


def submit_coro(coro):
    return asyncio.run_coroutine_threadsafe(coro, LOOP)


class UserStore:
    def __init__(self, user_id: str):
        self.user_id = user_id
        self.root_dir = os.path.join(USERS_DIR, user_id)
        self.db_path = os.path.join(self.root_dir, "xuyu.db")
        self.workspaces_root = os.path.join(self.root_dir, "workspaces")
        self.account_artifacts_root = os.path.join(self.root_dir, "account_artifacts")
        self.memory_path = os.path.join(self.root_dir, "MEMORY.md")
        self.lock = threading.RLock()
        self.live_runs: dict[str, dict] = {}
        self._init_db()

    def _init_db(self):
        os.makedirs(self.root_dir, exist_ok=True)
        os.makedirs(os.path.join(self.workspaces_root, "_staging"), exist_ok=True)
        os.makedirs(self.account_artifacts_root, exist_ok=True)
        self.db = sqlite3.connect(self.db_path, check_same_thread=False, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=NORMAL")
        self.db.execute("PRAGMA busy_timeout=5000")
        self.db.executescript("""
        CREATE TABLE IF NOT EXISTS conversations(
            id TEXT PRIMARY KEY, title TEXT, model TEXT, created_at REAL, updated_at REAL);
        CREATE TABLE IF NOT EXISTS messages(
            id TEXT PRIMARY KEY, conv_id TEXT, ord INTEGER, role TEXT, content TEXT,
            status TEXT, model TEXT, run_id TEXT, created_at REAL);
        CREATE INDEX IF NOT EXISTS messages_conv ON messages(conv_id, ord);
        CREATE TABLE IF NOT EXISTS runs(
            id TEXT PRIMARY KEY, conv_id TEXT, asst_msg_id TEXT, model TEXT, request TEXT,
            status TEXT, error TEXT, created_at REAL, finished_at REAL);
        CREATE INDEX IF NOT EXISTS runs_conv ON runs(conv_id);
        CREATE TABLE IF NOT EXISTS events(
            run_id TEXT, seq INTEGER, type TEXT, data TEXT, PRIMARY KEY(run_id, seq));
        CREATE TABLE IF NOT EXISTS agent_state(
            conv_id TEXT, agent TEXT, state TEXT, PRIMARY KEY(conv_id, agent));
        CREATE TABLE IF NOT EXISTS files(
            id TEXT PRIMARY KEY, conv_id TEXT, msg_id TEXT, direction TEXT NOT NULL,
            kind TEXT NOT NULL, name TEXT NOT NULL, mime TEXT NOT NULL, size INTEGER NOT NULL,
            sha256 TEXT, rel_path TEXT NOT NULL, meta_json TEXT DEFAULT '{}', created_at REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS idx_files_conv ON files(conv_id);
        CREATE INDEX IF NOT EXISTS idx_files_msg ON files(msg_id);
        CREATE TABLE IF NOT EXISTS artifacts(
            id TEXT PRIMARY KEY, conv_id TEXT NOT NULL, msg_id TEXT NOT NULL,
            kind TEXT NOT NULL, mode TEXT NOT NULL DEFAULT 'static', title TEXT NOT NULL,
            file_id TEXT, spec_json TEXT DEFAULT '{}', state_json TEXT DEFAULT '{}',
            state_rev INTEGER DEFAULT 1, seen_rev INTEGER DEFAULT 1,
            status TEXT DEFAULT 'open', submit_label TEXT DEFAULT '',
            created_at REAL NOT NULL, updated_at REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS idx_artifacts_conv ON artifacts(conv_id, updated_at);
        CREATE INDEX IF NOT EXISTS idx_artifacts_msg ON artifacts(msg_id);
        CREATE TABLE IF NOT EXISTS user_prefs(
            key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS mcp_servers(
            id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, transport TEXT NOT NULL,
            config_json TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
            created_at REAL NOT NULL, updated_at REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS scheduled_tasks(
            id TEXT PRIMARY KEY, name TEXT NOT NULL, prompt TEXT NOT NULL,
            schedule_kind TEXT NOT NULL, time_spec TEXT NOT NULL,
            model TEXT NOT NULL DEFAULT '', enabled INTEGER NOT NULL DEFAULT 1,
            last_run_at REAL, next_run_at REAL, last_conv_id TEXT DEFAULT '',
            target_conv_id TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL, updated_at REAL NOT NULL);
        """)

        sched_cols = {r[1] for r in self.db.execute("PRAGMA table_info(scheduled_tasks)")}
        if "target_conv_id" not in sched_cols:
            self.db.execute("ALTER TABLE scheduled_tasks ADD COLUMN target_conv_id TEXT NOT NULL DEFAULT ''")

        run_cols = {r[1] for r in self.db.execute("PRAGMA table_info(runs)")}
        for col, typ in (
            ("user_text", "TEXT"),
            ("system", "TEXT"),
            ("started_at", "REAL"),
            ("attachments_json", "TEXT DEFAULT '[]'"),
            ("progress_text", "TEXT DEFAULT ''"),
            ("step_count", "INTEGER DEFAULT 0"),
            ("rev", "INTEGER DEFAULT 1"),
            ("effort", "TEXT DEFAULT ''"),
            ("referenced_artifacts_json", "TEXT DEFAULT '[]'"),
            ("client_device", "TEXT DEFAULT ''"),
            ("is_scheduled", "INTEGER NOT NULL DEFAULT 0"),
        ):
            if col not in run_cols:
                self.db.execute(f"ALTER TABLE runs ADD COLUMN {col} {typ}")

        art_cols = {r[1] for r in self.db.execute("PRAGMA table_info(artifacts)")}
        for col, typ in (
            ("scope", "TEXT NOT NULL DEFAULT 'session'"),
            ("icon", "TEXT DEFAULT ''"),
            ("description", "TEXT DEFAULT ''"),
            ("content_rev", "INTEGER DEFAULT 1"),
        ):
            if col not in art_cols:
                self.db.execute(f"ALTER TABLE artifacts ADD COLUMN {col} {typ}")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_artifacts_scope ON artifacts(scope, updated_at DESC)")

        conv_cols = {r[1] for r in self.db.execute("PRAGMA table_info(conversations)")}
        for col, typ in (
            ("ephemeral", "INTEGER NOT NULL DEFAULT 0"),
            ("parent_conv_id", "TEXT NOT NULL DEFAULT ''"),
        ):
            if col not in conv_cols:
                self.db.execute(f"ALTER TABLE conversations ADD COLUMN {col} {typ}")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_conversations_ephemeral ON conversations(ephemeral, updated_at DESC)")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_conversations_parent ON conversations(parent_conv_id)")

        msg_cols = {r[1] for r in self.db.execute("PRAGMA table_info(messages)")}
        for col, typ in (
            ("attachments_json", "TEXT DEFAULT '[]'"),
            ("artifacts_json", "TEXT DEFAULT '[]'"),
            ("cards_json", "TEXT DEFAULT '[]'"),
            ("steps_json", "TEXT DEFAULT '[]'"),
            ("trace_json", "TEXT DEFAULT '[]'"),
            ("thinking_text", "TEXT DEFAULT ''"),
            ("stats_json", "TEXT DEFAULT '{}'"),
            ("error_text", "TEXT"),
        ):
            if col not in msg_cols:
                self.db.execute(f"ALTER TABLE messages ADD COLUMN {col} {typ}")

    def q(self, sql, args=()):
        with self.lock:
            return [dict(r) for r in self.db.execute(sql, args).fetchall()]

    def q1(self, sql, args=()):
        rows = self.q(sql, args)
        return rows[0] if rows else None

    def x(self, sql, args=()):
        with self.lock:
            self.db.execute(sql, args)

    # ---- 用户级通知偏好（Bark 后台推送，按账号严格隔离） ----

    def _get_pref(self, key: str, default: str = "") -> str:
        row = self.q1("SELECT value FROM user_prefs WHERE key=?", (key,))
        return row["value"] if row else default

    def _set_pref(self, key: str, value: str):
        self.x(
            "INSERT OR REPLACE INTO user_prefs(key, value, updated_at) VALUES(?,?,?)",
            (key, str(value), time.time()),
        )

    def get_notification_settings(self) -> dict:
        bark_url = self._get_pref("bark_url", "")
        bark_enabled = self._get_pref("bark_enabled", "0") == "1"
        bark_group = self._get_pref("bark_group", "絮语") or "絮语"
        try:
            min_sec = max(0, min(int(self._get_pref("bark_min_seconds", "0")), 600))
        except ValueError:
            min_sec = 0
        return {
            "bark_enabled": bark_enabled,
            "bark_url": bark_url,
            "bark_group": bark_group,
            "bark_min_seconds": min_sec,
        }

    def update_notification_settings(self, body: dict, tools_mode: str = "safe") -> tuple[int, dict]:
        cur = self.get_notification_settings()
        bark_url = cur["bark_url"]
        if "bark_url" in body:
            raw_url = str(body.get("bark_url") or "").strip()
            if raw_url:
                norm = normalize_bark_url(raw_url)
                if not norm:
                    return 400, {"error": {"message": "Bark 推送地址格式无效，请粘贴如 https://api.day.app/你的Key 的链接。"}}
                ok_url, url_err = validate_url_target(norm, allow_private=(tools_mode == "full"))
                if not ok_url:
                    return 403, {"error": {"message": url_err}}
                bark_url = norm
            else:
                bark_url = ""
        bark_enabled = bool(body.get("bark_enabled")) if "bark_enabled" in body else cur["bark_enabled"]
        if bark_enabled and not bark_url:
            return 400, {"error": {"message": "请先填写 Bark 推送地址后再开启推送。"}}
        bark_group = cur["bark_group"]
        if "bark_group" in body:
            bark_group = str(body.get("bark_group") or "").strip()[:40] or "絮语"
        min_sec = cur["bark_min_seconds"]
        if "bark_min_seconds" in body:
            try:
                min_sec = max(0, min(int(body.get("bark_min_seconds") or 0), 600))
            except (TypeError, ValueError):
                return 400, {"error": {"message": "触发耗时阈值必须是整数秒。"}}

        self._set_pref("bark_url", bark_url)
        self._set_pref("bark_enabled", "1" if bark_enabled else "0")
        self._set_pref("bark_group", bark_group)
        self._set_pref("bark_min_seconds", str(min_sec))
        return 200, {"notifications": self.get_notification_settings()}

    def test_notification(self, override_url: str = "", override_group: str = "", tools_mode: str = "safe") -> tuple[int, dict]:
        cfg = self.get_notification_settings()
        target_url = normalize_bark_url(override_url) if override_url.strip() else cfg["bark_url"]
        if not target_url:
            return 400, {"error": {"message": "还没填写有效的 Bark 推送地址。"}}
        allow_priv = (tools_mode == "full")
        ok_url, url_err = validate_url_target(target_url, allow_private=allow_priv)
        if not ok_url:
            return 403, {"error": {"message": url_err}}
        group = (override_group or "").strip()[:40] or cfg["bark_group"] or "絮语"
        ok, msg = send_bark_push(
            target_url,
            title="絮语 · Bark 推送已连通",
            body="以后切后台或锁屏等长任务完成时，这里会第一时间提醒你，点通知可直接回到对应对话。",
            group=group,
            url_link="xuyu://open",
            allow_private=allow_priv,
        )
        if not ok:
            return 502, {"error": {"message": msg}}
        return 200, {"ok": True, "bark_url": target_url}

    def _dispatch_bark_for_run(
        self,
        conv_id: str,
        status: str,
        content: str,
        artifacts: list[dict],
        cards: list[dict],
        error: str | None,
        elapsed: float,
        is_scheduled: bool = False,
    ):
        if status not in ("done", "error"):
            return
        cfg = self.get_notification_settings()
        if not cfg["bark_enabled"] or not cfg["bark_url"]:
            return
        conv = self.q1("SELECT title, COALESCE(ephemeral, 0) AS ephemeral FROM conversations WHERE id=?", (conv_id,))
        if conv and int(conv.get("ephemeral") or 0):
            return
        conv_title = (conv["title"] if conv and conv.get("title") else "新对话").strip()[:36]
        is_scheduled = bool(is_scheduled) or conv_title.startswith("⏰")
        if not is_scheduled and elapsed < cfg["bark_min_seconds"]:
            return

        open_form = next(
            (c for c in (cards or []) if isinstance(c, dict) and c.get("type") == "form" and c.get("status") != "submitted"),
            None,
        )
        if status == "error":
            push_title = f"絮语 · 回复出错（{conv_title}）"
            push_body = _clean_push_preview(error or "任务执行中断，点击回到絮语查看详情。", limit=140)
        elif open_form:
            push_title = f"絮语 · 等待你确认（{conv_title}）"
            ftitle = str(open_form.get("title") or "提问表单")
            push_body = f"「{ftitle}」已弹出，点击直接选择并继续。"
        else:
            push_title = f"絮语 · {conv_title}"
            preview = _clean_push_preview(content, limit=140)
            if preview:
                push_body = preview
            elif artifacts:
                first_t = artifacts[0].get("title") or artifacts[0].get("name") or "新产物"
                push_body = f"已生成「{first_t}」，点击回到絮语查看。"
            elif cards:
                first_c = cards[0].get("title") or "新卡片"
                push_body = f"已生成「{first_c}」，点击查看。"
            else:
                push_body = "回复已完成，点击查看。"

        url_link = f"xuyu://chat/{conv_id}"
        bark_url = cfg["bark_url"]
        bark_group = cfg["bark_group"]
        prof = REGISTRY.get(self.user_id)
        allow_priv = bool(prof and prof.tools_mode == "full")

        def _worker():
            ok, msg = send_bark_push(
                bark_url,
                push_title,
                push_body,
                group=bark_group,
                url_link=url_link,
                allow_private=allow_priv,
            )
            if not ok:
                log(f"[bark] user={self.user_id} conv={conv_id} 推送失败：{msg}")

        threading.Thread(target=_worker, daemon=True, name="bark-push").start()

    # ---- 自定义 MCP 服务管理（按账号物理隔离，safe 模式自动屏蔽 stdio） ----

    @staticmethod
    def _mcp_dto(row: dict, tools_mode: str) -> dict:
        cfg = _loads_json(row.get("config_json"), {})
        transport = row["transport"]
        allowed = (transport != "stdio") or (tools_mode == "full")
        return {
            "id": row["id"],
            "name": row["name"],
            "transport": transport,
            "url": cfg.get("url") or "",
            "headers": cfg.get("headers") or {},
            "command": cfg.get("command") or "",
            "args": cfg.get("args") or [],
            "env": cfg.get("env") or {},
            "enabled": bool(row.get("enabled", 1)),
            "allowed": allowed,
            "oauth": oauth_public_dto(cfg.get("oauth")),
            "created_at": row["created_at"],
            "updated_at": row["updated_at"],
        }

    def list_mcp_servers(self, tools_mode: str) -> list[dict]:
        rows = self.q("SELECT * FROM mcp_servers ORDER BY created_at DESC")
        return [self._mcp_dto(r, tools_mode) for r in rows]

    def create_mcp_server(self, body: dict, tools_mode: str) -> tuple[int, dict]:
        parsed, err, code = normalize_mcp_payload(body, tools_mode)
        if err or not parsed:
            return code, {"error": {"message": err or "配置无效。"}}
        dup = self.q1("SELECT id FROM mcp_servers WHERE LOWER(name)=LOWER(?)", (parsed["name"],))
        if dup:
            return 409, {"error": {"message": f"已存在同名 MCP「{parsed['name']}」。"}}
        mid = "mcp_" + uuid.uuid4().hex[:12]
        now = time.time()
        with self.lock:
            self.db.execute(
                "INSERT INTO mcp_servers(id, name, transport, config_json, enabled, created_at, updated_at) "
                "VALUES(?,?,?,?,?,?,?)",
                (
                    mid,
                    parsed["name"],
                    parsed["transport"],
                    json.dumps(parsed["config"], ensure_ascii=False),
                    1 if parsed["enabled"] else 0,
                    now,
                    now,
                ),
            )
            row = dict(self.db.execute("SELECT * FROM mcp_servers WHERE id=?", (mid,)).fetchone())
        return 201, {"server": self._mcp_dto(row, tools_mode)}

    def update_mcp_server(self, mid: str, body: dict, tools_mode: str) -> tuple[int, dict]:
        existing = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
        if not existing:
            return 404, {"error": {"message": "没有这个 MCP 配置。"}}
        parsed, err, code = normalize_mcp_payload(body, tools_mode, existing=existing)
        if err or not parsed:
            return code, {"error": {"message": err or "配置无效。"}}
        dup = self.q1("SELECT id FROM mcp_servers WHERE LOWER(name)=LOWER(?) AND id!=?", (parsed["name"], mid))
        if dup:
            return 409, {"error": {"message": f"已存在同名 MCP「{parsed['name']}」。"}}
        now = time.time()
        with self.lock:
            self.db.execute(
                "UPDATE mcp_servers SET name=?, transport=?, config_json=?, enabled=?, updated_at=? WHERE id=?",
                (
                    parsed["name"],
                    parsed["transport"],
                    json.dumps(parsed["config"], ensure_ascii=False),
                    1 if parsed["enabled"] else 0,
                    now,
                    mid,
                ),
            )
            row = dict(self.db.execute("SELECT * FROM mcp_servers WHERE id=?", (mid,)).fetchone())
        return 200, {"server": self._mcp_dto(row, tools_mode)}

    def delete_mcp_server(self, mid: str) -> tuple[int, dict]:
        existing = self.q1("SELECT id FROM mcp_servers WHERE id=?", (mid,))
        if not existing:
            return 404, {"error": {"message": "没有这个 MCP 配置。"}}
        self.x("DELETE FROM mcp_servers WHERE id=?", (mid,))
        return 200, {"ok": True}

    def import_mcp_json(self, raw_text: str, tools_mode: str) -> tuple[int, dict]:
        """一键导入 Claude Desktop / Cursor 标准 mcpServers JSON 配置。"""
        txt = (raw_text or "").strip()
        if not txt:
            return 400, {"error": {"message": "请粘贴 JSON 配置内容。"}}
        try:
            obj = json.loads(txt)
        except ValueError as e:
            return 400, {"error": {"message": f"JSON 解析失败：{e}"}}
        if not isinstance(obj, dict):
            return 400, {"error": {"message": "JSON 顶层必须是对象（如 {\"mcpServers\": {...}}）。"}}
        servers_map = obj.get("mcpServers") if isinstance(obj.get("mcpServers"), dict) else obj
        if not servers_map:
            return 400, {"error": {"message": "没有在 JSON 中找到任何 MCP 服务项。"}}

        imported: list[str] = []
        skipped: list[str] = []
        now = time.time()
        for raw_name, raw_cfg in servers_map.items():
            if not isinstance(raw_cfg, dict):
                skipped.append(f"{raw_name}（配置不是对象）")
                continue
            item_body = dict(raw_cfg)
            item_body["name"] = str(raw_name).strip()
            parsed, err, _ = normalize_mcp_payload(item_body, tools_mode)
            if err or not parsed:
                skipped.append(f"{raw_name}（{err}）")
                continue
            existing = self.q1("SELECT id FROM mcp_servers WHERE LOWER(name)=LOWER(?)", (parsed["name"],))
            with self.lock:
                if existing:
                    self.db.execute(
                        "UPDATE mcp_servers SET name=?, transport=?, config_json=?, enabled=?, updated_at=? WHERE id=?",
                        (
                            parsed["name"],
                            parsed["transport"],
                            json.dumps(parsed["config"], ensure_ascii=False),
                            1 if parsed["enabled"] else 0,
                            now,
                            existing["id"],
                        ),
                    )
                else:
                    mid = "mcp_" + uuid.uuid4().hex[:12]
                    self.db.execute(
                        "INSERT INTO mcp_servers(id, name, transport, config_json, enabled, created_at, updated_at) "
                        "VALUES(?,?,?,?,?,?,?)",
                        (
                            mid,
                            parsed["name"],
                            parsed["transport"],
                            json.dumps(parsed["config"], ensure_ascii=False),
                            1 if parsed["enabled"] else 0,
                            now,
                            now,
                        ),
                    )
            imported.append(parsed["name"])

        if not imported:
            reason = "；".join(skipped[:3]) or "无有效条目"
            return 400, {"error": {"message": f"未能导入任何 MCP：{reason}"}}
        return 200, {
            "imported": imported,
            "skipped": skipped,
            "data": self.list_mcp_servers(tools_mode),
        }

    def resolve_mcp_headers(self, row: dict, cfg: dict, allow_private: bool = False) -> dict[str, str]:
        """合并手动 Headers 与 OAuth access_token；令牌即将过期时自动 refresh 并回写 SQLite。"""
        headers = {str(k): str(v) for k, v in (cfg.get("headers") or {}).items() if str(k).strip()}
        oauth = cfg.get("oauth")
        if not isinstance(oauth, dict) or not str(oauth.get("access_token") or "").strip():
            return headers
        has_manual_auth = any(k.lower() == "authorization" for k in headers)
        if has_manual_auth:
            return headers

        exp = oauth.get("expires_at")
        try:
            exp_ts = float(exp) if exp is not None else None
        except (TypeError, ValueError):
            exp_ts = None

        if exp_ts is not None and exp_ts <= time.time() + 90 and oauth.get("refresh_token"):
            refreshed = refresh_oauth_token(oauth, allow_private=allow_private)
            if refreshed:
                new_cfg = dict(cfg)
                new_cfg["oauth"] = refreshed
                oauth = refreshed
                with self.lock:
                    self.db.execute(
                        "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                        (json.dumps(new_cfg, ensure_ascii=False), time.time(), row["id"]),
                    )
                log(f"[mcp-oauth] user={self.user_id} mcp={row['name']} 已自动刷新 access_token")

        tok = str(oauth.get("access_token") or "").strip()
        tok_type = str(oauth.get("token_type") or "Bearer").strip() or "Bearer"
        if tok:
            headers["Authorization"] = f"{tok_type} {tok}"
        return headers

    def start_mcp_oauth(self, mid: str, tools_mode: str, public_api_base: str) -> tuple[int, dict]:
        row = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
        if not row:
            return 404, {"error": {"message": "没有这个 MCP 配置。"}}
        if row["transport"] not in ("http", "sse"):
            return 400, {"error": {"message": "仅远程 HTTP / SSE MCP 支持 OAuth 授权。"}}
        cfg = _loads_json(row.get("config_json"), {})
        url = str(cfg.get("url") or "").strip()
        if not url:
            return 400, {"error": {"message": "请先填写远程 MCP 地址。"}}
        base = public_api_base.rstrip("/")
        redirect_uri = f"{base}/v2/mcp/oauth/callback"
        allow_priv = (tools_mode == "full")
        try:
            auth_url, updated_oauth = start_oauth_flow(
                user_id=self.user_id,
                mcp_id=mid,
                mcp_url=url,
                existing_oauth=cfg.get("oauth"),
                redirect_uri=redirect_uri,
                allow_private=allow_priv,
            )
        except ValueError as e:
            return 400, {"error": {"message": str(e)}}
        new_cfg = dict(cfg)
        new_cfg["oauth"] = updated_oauth
        with self.lock:
            self.db.execute(
                "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                (json.dumps(new_cfg, ensure_ascii=False), time.time(), mid),
            )
        return 200, {"authorize_url": auth_url, "redirect_uri": redirect_uri}

    def complete_mcp_oauth(self, mid: str, token_data: dict, pending: dict) -> tuple[bool, str]:
        with self.lock:
            row = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
            if not row:
                return False, ""
            cfg = _loads_json(row.get("config_json"), {})
            oauth = dict(cfg.get("oauth")) if isinstance(cfg.get("oauth"), dict) else {}
            oauth.update({
                "client_id": pending.get("client_id") or oauth.get("client_id") or "",
                "client_secret": pending.get("client_secret") or oauth.get("client_secret") or "",
                "redirect_uri": pending.get("redirect_uri") or oauth.get("redirect_uri") or "",
                "issuer": pending.get("issuer") or oauth.get("issuer") or "",
                "resource": pending.get("resource") or oauth.get("resource") or "",
                "authorization_endpoint": pending.get("authorization_endpoint") or oauth.get("authorization_endpoint") or "",
                "token_endpoint": pending.get("token_endpoint") or oauth.get("token_endpoint") or "",
                "registration_endpoint": pending.get("registration_endpoint") or oauth.get("registration_endpoint") or "",
            })
            oauth.update(token_data)
            cfg["oauth"] = oauth
            self.db.execute(
                "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                (json.dumps(cfg, ensure_ascii=False), time.time(), mid),
            )
            return True, row["name"]

    def revoke_mcp_oauth(self, mid: str, tools_mode: str) -> tuple[int, dict]:
        with self.lock:
            row = self.q1("SELECT * FROM mcp_servers WHERE id=?", (mid,))
            if not row:
                return 404, {"error": {"message": "没有这个 MCP 配置。"}}
            cfg = _loads_json(row.get("config_json"), {})
            oauth = dict(cfg.get("oauth")) if isinstance(cfg.get("oauth"), dict) else {}
            for k in ("access_token", "refresh_token", "expires_at", "authorized_at"):
                oauth.pop(k, None)
            if oauth:
                cfg["oauth"] = oauth
            else:
                cfg.pop("oauth", None)
            self.db.execute(
                "UPDATE mcp_servers SET config_json=?, updated_at=? WHERE id=?",
                (json.dumps(cfg, ensure_ascii=False), time.time(), mid),
            )
            updated = dict(self.db.execute("SELECT * FROM mcp_servers WHERE id=?", (mid,)).fetchone())
        return 200, {"server": self._mcp_dto(updated, tools_mode)}

    def enabled_mcp_configs(self, tools_mode: str) -> dict[str, dict]:
        rows = self.q("SELECT * FROM mcp_servers WHERE enabled=1 ORDER BY created_at ASC")
        allow_priv = (tools_mode == "full")
        out: dict[str, dict] = {}
        for r in rows:
            t = r["transport"]
            if t == "stdio" and not allow_priv:
                continue
            cfg = _loads_json(r.get("config_json"), {})
            if t in ("http", "sse"):
                url = str(cfg.get("url") or "").strip()
                if not url:
                    continue
                entry: dict = {"type": t, "url": url}
                headers = self.resolve_mcp_headers(r, cfg, allow_private=allow_priv)
                if headers:
                    entry["headers"] = headers
                out[r["name"]] = entry
            elif t == "stdio":
                cmd = str(cfg.get("command") or "").strip()
                if not cmd:
                    continue
                entry = {"type": "stdio", "command": cmd}
                if cfg.get("args"):
                    entry["args"] = cfg["args"]
                if cfg.get("env"):
                    entry["env"] = cfg["env"]
                out[r["name"]] = entry
        return out

    def resolve_file_path(self, rel_path: str) -> str:
        rel = (rel_path or "").lstrip("/")
        if rel.startswith("account_artifacts/"):
            return os.path.join(self.root_dir, rel)
        return os.path.join(self.workspaces_root, rel)

    def ensure_workspace(self, conv_id: str) -> tuple[str, str, str, str]:
        ws = os.path.join(self.workspaces_root, conv_id)
        inbox = os.path.join(ws, "inbox")
        outbox = os.path.join(ws, "outbox")
        scratch = os.path.join(ws, "scratch")
        for d in (ws, inbox, outbox, scratch):
            os.makedirs(d, exist_ok=True)
        return ws, inbox, outbox, scratch

    def cleanup_staging(self):
        cutoff = time.time() - 86400
        stale = self.q(
            "SELECT id, rel_path FROM files WHERE msg_id IS NULL AND direction='input' AND created_at < ?",
            (cutoff,),
        )
        for f in stale:
            abs_p = self.resolve_file_path(f["rel_path"])
            try:
                if os.path.exists(abs_p):
                    os.remove(abs_p)
            except OSError:
                pass
            self.x("DELETE FROM files WHERE id=?", (f["id"],))

    def cleanup_ephemeral(self, max_age_s: int = 86400):
        """自动回收超过生命周期的临时侧边对话及其工作区与底层状态。"""
        cutoff = time.time() - max_age_s
        stale = self.q(
            """SELECT c.id FROM conversations c
               WHERE COALESCE(c.ephemeral, 0) = 1
                 AND c.updated_at < ?
                 AND NOT EXISTS (
                     SELECT 1 FROM runs r WHERE r.conv_id = c.id AND r.status IN ('running', 'queued')
                 )""",
            (cutoff,),
        )
        for row in stale:
            try:
                self.delete_conversation(row["id"])
            except Exception as e:
                log(f"[ephemeral] 清理过期临时对话 {row['id']} 失败：{e}")

    def cleanup_codex_tmp(self, max_age_sec: int = 3600):
        """清理超时的 Codex 插件克隆临时目录，防止磁盘累积（保留活跃 plugins/ 与 plugins.sha）。"""
        tmp_dir = os.path.join(self.root_dir, ".codex-xuyu", ".tmp")
        if not os.path.isdir(tmp_dir):
            return
        cutoff = time.time() - max_age_sec
        try:
            for name in os.listdir(tmp_dir):
                if not name.startswith("plugins-clone-"):
                    continue
                path = os.path.join(tmp_dir, name)
                try:
                    if os.path.getmtime(path) < cutoff:
                        shutil.rmtree(path, ignore_errors=True)
                        log(f"[codex] user={self.user_id} 已清理超时临时克隆目录 {name}")
                except OSError:
                    pass
        except OSError:
            pass

    def maintenance(self):
        """定期清理过期暂存文件、过期临时对话及 Codex 克隆残留，并执行 WAL 被动 checkpoint。"""
        self.cleanup_staging()
        self.cleanup_ephemeral()
        self.cleanup_codex_tmp()
        try:
            with self.lock:
                self.db.execute("PRAGMA wal_checkpoint(PASSIVE)")
        except Exception as e:
            log(f"[db] user={self.user_id} WAL checkpoint 提示：{e}")

    # ---- Artifact 状态表（会话工件 session / 账号工件 account 解耦） ----

    def register_stateful_artifact(
        self,
        aid: str,
        conv_id: str,
        msg_id: str,
        kind: str,
        mode: str,
        title: str,
        file_id: str | None = None,
        spec: dict | None = None,
        initial_state: dict | None = None,
        submit_label: str = "",
        scope: str = "session",
        icon: str = "",
        description: str = "",
    ) -> dict:
        now = time.time()
        sc = "account" if scope == "account" else "session"
        with self.lock:
            self.db.execute(
                """INSERT OR IGNORE INTO artifacts(
                       id, conv_id, msg_id, kind, mode, title, file_id,
                       spec_json, state_json, state_rev, seen_rev, status, submit_label,
                       scope, icon, description, content_rev, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,?,?,1,1,'open',?,?,?,?,1,?,?)""",
                (
                    aid, conv_id, msg_id, kind, mode, title, file_id,
                    json.dumps(spec or {}, ensure_ascii=False),
                    json.dumps(initial_state or {}, ensure_ascii=False),
                    submit_label or "",
                    sc, icon or "", description or "",
                    now, now,
                ),
            )
            row = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (aid,)).fetchone())
        return row

    def artifact_dto(self, row: dict) -> dict:
        spec = _loads_json(row.get("spec_json"), {})
        state = _loads_json(row.get("state_json"), {})
        sc = row.get("scope") or "session"
        out = {
            "id": row["id"],
            "scope": sc,
            "kind": row["kind"],
            "mode": row["mode"],
            "title": row["title"],
            "description": row.get("description") or "",
            "icon": row.get("icon") or "",
            "status": row["status"],
            "state": state,
            "state_rev": int(row.get("state_rev") or 1),
            "content_rev": int(row.get("content_rev") or 1),
            "conv_id": row.get("conv_id") or "",
            "created_at": row["created_at"],
            "updated_at": row["updated_at"],
        }
        if row.get("file_id"):
            frow = self.q1("SELECT * FROM files WHERE id=?", (row["file_id"],))
            if frow:
                out["file"] = file_dto(frow, row)
        if row["kind"] in ("metrics", "key_value", "checklist", "form"):
            out["card"] = {
                "id": row["id"],
                "type": row["kind"],
                "mode": row["mode"],
                "scope": sc,
                "status": row["status"],
                "title": row["title"],
                "description": (row.get("description") or None),
                "submit_label": (row.get("submit_label") or None),
                "items": spec.get("items") or [],
                "fields": spec.get("fields") or None,
                "state": state,
                "state_rev": int(row.get("state_rev") or 1),
                "content_rev": int(row.get("content_rev") or 1),
            }
        return out

    def list_account_artifacts(self) -> list[dict]:
        rows = self.q("SELECT * FROM artifacts WHERE scope='account' ORDER BY updated_at DESC LIMIT 200")
        return [self.artifact_dto(r) for r in rows]

    def get_account_artifact(self, aid: str) -> dict | None:
        row = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (aid,))
        return self.artifact_dto(row) if row else None

    def update_account_artifact(self, aid: str, body: dict) -> tuple[int, dict]:
        row = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (aid,))
        if not row:
            return 404, {"error": {"message": "没有这个账号工件。"}}
        title = str(body.get("title")).strip()[:80] if body.get("title") is not None else row["title"]
        if not title:
            title = row["title"]
        desc = str(body.get("description")).strip()[:160] if body.get("description") is not None else (row.get("description") or "")
        icon = str(body.get("icon")).strip()[:40] if body.get("icon") is not None else (row.get("icon") or "")
        now = time.time()
        with self.lock:
            self.db.execute(
                "UPDATE artifacts SET title=?, description=?, icon=?, updated_at=? WHERE id=?",
                (title, desc, icon, now, aid),
            )
            if row.get("file_id"):
                frow = self.q1("SELECT meta_json FROM files WHERE id=?", (row["file_id"],))
                if frow:
                    meta = _loads_json(frow.get("meta_json"), {})
                    meta["title"] = title
                    self.db.execute("UPDATE files SET meta_json=? WHERE id=?", (json.dumps(meta, ensure_ascii=False), row["file_id"]))
            fresh = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (aid,)).fetchone())
        return 200, {"artifact": self.artifact_dto(fresh)}

    def delete_account_artifact(self, aid: str) -> tuple[int, dict]:
        row = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (aid,))
        if not row:
            return 404, {"error": {"message": "没有这个账号工件。"}}
        fid = row.get("file_id")
        with self.lock:
            self.db.execute("DELETE FROM artifacts WHERE id=?", (aid,))
            if fid:
                frow = self.q1("SELECT rel_path FROM files WHERE id=?", (fid,))
                if frow and (frow.get("rel_path") or "").startswith("account_artifacts/"):
                    self.db.execute("DELETE FROM files WHERE id=?", (fid,))
        art_dir = os.path.join(self.account_artifacts_root, aid)
        if os.path.isdir(art_dir):
            shutil.rmtree(art_dir, ignore_errors=True)
        return 200, {"ok": True}

    def unpromote_artifact(self, aid: str) -> tuple[int, dict]:
        """取消保存到「我的工件」，仅将 scope 改回会话内，不删除原对话里的文件与记录。"""
        row = self.q1("SELECT * FROM artifacts WHERE id=?", (aid,))
        if not row:
            return 404, {"error": {"message": "没有这个工件。"}}
        if row.get("scope") != "account":
            return 200, {"ok": True, "scope": "conversation"}
        now = time.time()
        with self.lock:
            self.db.execute(
                "UPDATE artifacts SET scope='conversation', updated_at=? WHERE id=?",
                (now, aid),
            )
        return 200, {"ok": True, "scope": "conversation"}

    def promote_artifact(self, aid: str, title: str = "", description: str = "", icon: str = "") -> tuple[int, dict]:
        """将会话工件（HTML/SVG/文件或原生卡片）一键固定为账号常驻工件，迁移到独立目录，删对话不丢。"""
        now = time.time()
        row = self.q1("SELECT * FROM artifacts WHERE id=?", (aid,))
        if row:
            if row.get("scope") == "account":
                if title or description or icon:
                    return self.update_account_artifact(aid, {
                        "title": title or row["title"],
                        "description": description if description else row.get("description") or "",
                        "icon": icon if icon else row.get("icon") or "",
                    })
                return 200, {"artifact": self.artifact_dto(row)}
            if row["kind"] == "form" and row["mode"] == "prompt":
                return 400, {"error": {"message": "一次性提问表单不支持固定为账号工件。"}}

            fid = row.get("file_id")
            if fid:
                frow = self.q1("SELECT * FROM files WHERE id=?", (fid,))
                if frow:
                    src_abs = self.resolve_file_path(frow["rel_path"])
                    if os.path.isfile(src_abs):
                        dest_dir = os.path.join(self.account_artifacts_root, aid)
                        os.makedirs(dest_dir, exist_ok=True)
                        orig_name = safe_filename(frow["name"])
                        dst_abs = os.path.join(dest_dir, orig_name)
                        if os.path.abspath(src_abs) != os.path.abspath(dst_abs):
                            shutil.copy2(src_abs, dst_abs)
                        new_rel = os.path.relpath(dst_abs, self.root_dir)
                        meta = _loads_json(frow.get("meta_json"), {})
                        if title:
                            meta["title"] = title[:80]
                        with self.lock:
                            self.db.execute(
                                "UPDATE files SET conv_id=NULL, rel_path=?, meta_json=? WHERE id=?",
                                (new_rel, json.dumps(meta, ensure_ascii=False), fid),
                            )

            new_title = title[:80] if title else row["title"]
            new_desc = description[:160] if description else (row.get("description") or "")
            new_icon = icon[:40] if icon else (row.get("icon") or "")
            with self.lock:
                self.db.execute(
                    "UPDATE artifacts SET scope='account', title=?, description=?, icon=?, updated_at=? WHERE id=?",
                    (new_title, new_desc, new_icon, now, aid),
                )
                fresh = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (aid,)).fetchone())
            return 200, {"artifact": self.artifact_dto(fresh)}

        # 回退 1：旧版未入 artifacts 表的静态文件（如 SVG/PDF/文档）
        frow = self.q1("SELECT * FROM files WHERE id=?", (aid,))
        if frow:
            src_abs = self.resolve_file_path(frow["rel_path"])
            if not os.path.isfile(src_abs):
                return 404, {"error": {"message": "源文件已不存在，无法固定。"}}
            dest_dir = os.path.join(self.account_artifacts_root, aid)
            os.makedirs(dest_dir, exist_ok=True)
            orig_name = safe_filename(frow["name"])
            dst_abs = os.path.join(dest_dir, orig_name)
            if os.path.abspath(src_abs) != os.path.abspath(dst_abs):
                shutil.copy2(src_abs, dst_abs)
            new_rel = os.path.relpath(dst_abs, self.root_dir)
            meta = _loads_json(frow.get("meta_json"), {})
            new_title = title[:80] if title else (meta.get("title") or frow["name"])
            meta["title"] = new_title
            mode = "synced" if frow["kind"] == "html" else "static"
            with self.lock:
                self.db.execute(
                    "UPDATE files SET conv_id=NULL, rel_path=?, meta_json=? WHERE id=?",
                    (new_rel, json.dumps(meta, ensure_ascii=False), aid),
                )
            fresh = self.register_stateful_artifact(
                aid=aid,
                conv_id=frow.get("conv_id") or "",
                msg_id=frow.get("msg_id") or "",
                kind=frow["kind"],
                mode=mode,
                title=new_title,
                file_id=aid,
                spec={"name": orig_name, "mime": frow["mime"]},
                scope="account",
                icon=icon[:40],
                description=description[:160],
            )
            return 200, {"artifact": self.artifact_dto(fresh)}

        # 回退 2：静态卡片（metrics / key_value）
        msgs = self.q("SELECT id, conv_id, cards_json FROM messages WHERE cards_json LIKE ? ORDER BY created_at DESC LIMIT 10", (f"%{aid}%",))
        for m in msgs:
            for c in _loads_json(m.get("cards_json"), []):
                if isinstance(c, dict) and c.get("id") == aid:
                    ctype = c.get("type") or "key_value"
                    if ctype == "form":
                        return 400, {"error": {"message": "一次性提问表单不支持固定为账号工件。"}}
                    fresh = self.register_stateful_artifact(
                        aid=aid,
                        conv_id=m["conv_id"],
                        msg_id=m["id"],
                        kind=ctype,
                        mode="synced" if ctype == "checklist" else "static",
                        title=title[:80] if title else (c.get("title") or "卡片"),
                        spec={"items": c.get("items") or []},
                        initial_state=c.get("state") or {},
                        scope="account",
                        icon=icon[:40],
                        description=description[:160],
                    )
                    return 200, {"artifact": self.artifact_dto(fresh)}

        return 404, {"error": {"message": "找不到该工件，无法固定。"}}

    def merge_artifact_states(self, msg_id: str, artifacts: list[dict], cards: list[dict]) -> tuple[list[dict], list[dict]]:
        ids = [a.get("id") for a in artifacts if isinstance(a, dict) and a.get("id")]
        ids += [c.get("id") for c in cards if isinstance(c, dict) and c.get("id")]
        rows = self.q("SELECT * FROM artifacts WHERE msg_id=?", (msg_id,))
        by_id = {r["id"]: r for r in rows}
        missing = [i for i in set(ids) if i not in by_id]
        if missing:
            ph = ",".join("?" for _ in missing)
            for r in self.q(f"SELECT * FROM artifacts WHERE id IN ({ph})", tuple(missing)):
                by_id[r["id"]] = r
        if not by_id:
            return artifacts, cards

        merged_arts = []
        for a in artifacts:
            a2 = dict(a)
            r = by_id.get(a2.get("id"))
            if r:
                a2["scope"] = r.get("scope") or "session"
                a2["mode"] = r["mode"]
                a2["status"] = r["status"]
                a2["title"] = r["title"] or a2.get("title")
                a2["state"] = _loads_json(r.get("state_json"), {})
                a2["state_rev"] = int(r.get("state_rev") or 1)
                a2["content_rev"] = int(r.get("content_rev") or 1)
                if r.get("description"):
                    a2["description"] = r["description"]
                if r.get("submit_label"):
                    a2["submit_label"] = r["submit_label"]
            merged_arts.append(a2)

        merged_cards = []
        for c in cards:
            c2 = dict(c)
            r = by_id.get(c2.get("id"))
            if r:
                c2["scope"] = r.get("scope") or "session"
                c2["mode"] = r["mode"]
                c2["status"] = r["status"]
                c2["title"] = r["title"] or c2.get("title")
                c2["state"] = _loads_json(r.get("state_json"), {})
                c2["state_rev"] = int(r.get("state_rev") or 1)
                c2["content_rev"] = int(r.get("content_rev") or 1)
                if r.get("submit_label"):
                    c2["submit_label"] = r["submit_label"]
            merged_cards.append(c2)

        return merged_arts, merged_cards

    def ingest_artifact_ref(self, conv_id: str, asst_msg_id: str, ref: ArtifactRef) -> dict | None:
        src = ref.path
        if not src or not os.path.isfile(src):
            return None
        size = os.path.getsize(src)
        if size > MAX_UPLOAD_BYTES:
            return None

        orig_name = safe_filename(os.path.basename(src))
        mime = mimetypes.guess_type(orig_name)[0] or "application/octet-stream"
        kind = ref.kind if ref.kind in ("image", "svg", "html", "pdf", "audio", "video", "file") else infer_kind(mime, orig_name)
        now = time.time()

        # 1) 原地升级已有账号工件（更新文件并递增 content_rev，100% 保留用户已有 state 数据）
        target_aid = (ref.artifact_id or "").strip()
        if target_aid:
            existing = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (target_aid,))
            if existing:
                dest_dir = os.path.join(self.account_artifacts_root, target_aid)
                os.makedirs(dest_dir, exist_ok=True)
                dst_abs = os.path.join(dest_dir, orig_name)
                if os.path.abspath(src) != os.path.abspath(dst_abs):
                    shutil.copy2(src, dst_abs)
                h = hashlib.sha256()
                with open(dst_abs, "rb") as f:
                    while True:
                        chunk = f.read(65536)
                        if not chunk:
                            break
                        h.update(chunk)
                sha = h.hexdigest()
                meta = probe_image_size(dst_abs) if kind == "image" else {}
                new_title = ref.title or existing["title"]
                meta["title"] = new_title
                rel_path = os.path.relpath(dst_abs, self.root_dir)
                fid = existing.get("file_id") or target_aid
                with self.lock:
                    frow = self.q1("SELECT id FROM files WHERE id=?", (fid,))
                    if frow:
                        self.db.execute(
                            "UPDATE files SET conv_id=NULL, kind=?, name=?, mime=?, size=?, sha256=?, rel_path=?, meta_json=? WHERE id=?",
                            (kind, orig_name, mime, size, sha, rel_path, json.dumps(meta, ensure_ascii=False), fid),
                        )
                    else:
                        self.db.execute(
                            "INSERT INTO files(id, conv_id, msg_id, direction, kind, name, mime, size, sha256, rel_path, meta_json, created_at) "
                            "VALUES(?,NULL,?,'output',?,?,?,?,?,?,?,?)",
                            (fid, asst_msg_id, kind, orig_name, mime, size, sha, rel_path, json.dumps(meta, ensure_ascii=False), now),
                        )
                    new_desc = ref.description or existing.get("description") or ""
                    new_icon = ref.icon or existing.get("icon") or ""
                    self.db.execute(
                        """UPDATE artifacts
                           SET kind=?, title=?, file_id=?, spec_json=?, description=?, icon=?,
                               content_rev=COALESCE(content_rev,1)+1, updated_at=?
                           WHERE id=?""",
                        (kind, new_title, fid, json.dumps({"name": orig_name, "mime": mime}, ensure_ascii=False),
                         new_desc, new_icon, now, target_aid),
                    )
                    file_row = dict(self.db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())
                    art_row = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (target_aid,)).fetchone())
                return file_dto(file_row, art_row)

        # 2) 新建常驻账号工件（直接存入 account_artifacts/{aid}/，与会话生命周期解耦）
        is_account = (ref.scope == "account")
        if is_account:
            fid = "a_" + uuid.uuid4().hex[:14]
            dest_dir = os.path.join(self.account_artifacts_root, fid)
            os.makedirs(dest_dir, exist_ok=True)
            dst_abs = os.path.join(dest_dir, orig_name)
            shutil.copy2(src, dst_abs)
            rel_path = os.path.relpath(dst_abs, self.root_dir)
            file_conv_id = None
        else:
            _, _, outbox_dir, _ = self.ensure_workspace(conv_id)
            fid = "f_" + uuid.uuid4().hex[:16]
            dst_abs = os.path.join(outbox_dir, f"{fid}_{orig_name}")
            shutil.copy2(src, dst_abs)
            rel_path = os.path.relpath(dst_abs, self.workspaces_root)
            file_conv_id = conv_id

        h = hashlib.sha256()
        with open(dst_abs, "rb") as f:
            while True:
                chunk = f.read(65536)
                if not chunk:
                    break
                h.update(chunk)
        sha = h.hexdigest()

        meta = probe_image_size(dst_abs) if kind == "image" else {}
        if ref.title:
            meta["title"] = ref.title
        with self.lock:
            self.db.execute(
                "INSERT INTO files(id, conv_id, msg_id, direction, kind, name, mime, size, sha256, rel_path, meta_json, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                (fid, file_conv_id, asst_msg_id, "output", kind, orig_name, mime, size, sha, rel_path,
                 json.dumps(meta, ensure_ascii=False), now),
            )
            row = dict(self.db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())

        mode = ref.mode if ref.mode in ("static", "synced", "prompt") else ("synced" if kind == "html" else "static")
        art_row = None
        if is_account or mode in ("synced", "prompt") or kind in ("html", "svg"):
            art_row = self.register_stateful_artifact(
                aid=fid,
                conv_id=conv_id,
                msg_id=asst_msg_id,
                kind=kind,
                mode=mode,
                title=ref.title or orig_name,
                file_id=fid,
                spec={"name": orig_name, "mime": mime},
                initial_state=ref.initial_state,
                submit_label=ref.submit_label,
                scope="account" if is_account else "session",
                icon=ref.icon,
                description=ref.description,
            )
        return file_dto(row, art_row)

    # ---- 任务投递与同步 ----

    def history_before(self, conv_id: str, ord_: int) -> list[dict]:
        rows = self.q(
            "SELECT ord, role, content FROM messages WHERE conv_id=? AND ord<? AND status IN ('done','stopped') "
            "AND content != '' ORDER BY ord",
            (conv_id, ord_),
        )
        return [
            {"ord": int(r["ord"] or 0), "role": "user" if r["role"] == "artifact_event" else r["role"], "content": r["content"]}
            for r in rows
        ]

    async def dispatch_run(self, run_id: str):
        run = self.q1("SELECT * FROM runs WHERE id=?", (run_id,))
        if not run:
            return
        conv = self.q1("SELECT * FROM conversations WHERE id=?", (run["conv_id"],))
        asst = self.q1("SELECT ord FROM messages WHERE id=?", (run["asst_msg_id"],))
        profile = REGISTRY.get(self.user_id)
        tools_mode = profile.tools_mode if profile else "safe"
        user_cwd = profile.cwd if profile else self.root_dir
        engine = agent_for(run["model"], tools_mode=tools_mode)

        ws, inbox, outbox, scratch = self.ensure_workspace(run["conv_id"])
        att_ids = _loads_json(run.get("attachments_json"), [])
        input_files: list[InputFile] = []
        for fid in att_ids:
            row = self.q1("SELECT * FROM files WHERE id=?", (fid,))
            if row:
                abs_p = self.resolve_file_path(row["rel_path"])
                if os.path.isfile(abs_p):
                    input_files.append(InputFile(
                        name=row["name"],
                        path=abs_p,
                        mime=row["mime"],
                        size=row["size"],
                        meta=_loads_json(row.get("meta_json"), {}),
                    ))

        st_row = self.q1("SELECT state FROM agent_state WHERE conv_id=? AND agent=?", (run["conv_id"], engine.id))
        prior_state = _loads_json(st_row["state"], {}) if st_row else {}

        ref_ids = set(_loads_json(run.get("referenced_artifacts_json"), []) or [])
        session_art_rows = self.q(
            "SELECT * FROM artifacts WHERE conv_id=? AND COALESCE(scope,'session')!='account' ORDER BY updated_at ASC",
            (run["conv_id"],),
        )
        account_art_rows = self.q(
            "SELECT * FROM artifacts WHERE scope='account' ORDER BY updated_at DESC LIMIT 100"
        )

        artifacts_state: dict[str, dict] = {}
        artifact_updates: list[dict] = []
        account_artifacts_catalog: list[dict] = []
        updated_ids: list[tuple[int, str]] = []
        seen_in_updates: set[str] = set()

        def _entry_for(ar: dict) -> dict:
            st_obj = _loads_json(ar.get("state_json"), {})
            file_path = ""
            if ar.get("file_id"):
                frow = self.q1("SELECT rel_path FROM files WHERE id=?", (ar["file_id"],))
                if frow:
                    fp = self.resolve_file_path(frow["rel_path"])
                    if os.path.isfile(fp):
                        file_path = fp
            e = {
                "id": ar["id"],
                "scope": ar.get("scope") or "session",
                "kind": ar["kind"],
                "mode": ar["mode"],
                "title": ar["title"],
                "status": ar["status"],
                "state_rev": int(ar.get("state_rev") or 1),
                "content_rev": int(ar.get("content_rev") or 1),
                "state": st_obj,
            }
            if file_path:
                e["file_path"] = file_path
            return e

        for ar in session_art_rows:
            entry = _entry_for(ar)
            artifacts_state[ar["id"]] = entry
            if int(ar.get("state_rev") or 1) > int(ar.get("seen_rev") or 1) or ar["id"] in ref_ids:
                if ar["id"] not in seen_in_updates:
                    artifact_updates.append(entry)
                    seen_in_updates.add(ar["id"])
                updated_ids.append((int(ar.get("state_rev") or 1), ar["id"]))

        for ar in account_art_rows:
            entry = _entry_for(ar)
            artifacts_state[ar["id"]] = entry
            account_artifacts_catalog.append({
                "id": ar["id"],
                "title": ar["title"],
                "kind": ar["kind"],
                "description": ar.get("description") or "",
                "content_rev": int(ar.get("content_rev") or 1),
                "state_rev": int(ar.get("state_rev") or 1),
            })
            dirty_same_conv = (
                ar.get("conv_id") == run["conv_id"]
                and int(ar.get("state_rev") or 1) > int(ar.get("seen_rev") or 1)
            )
            if ar["id"] in ref_ids or dirty_same_conv:
                if ar["id"] not in seen_in_updates:
                    artifact_updates.append(entry)
                    seen_in_updates.add(ar["id"])
                updated_ids.append((int(ar.get("state_rev") or 1), ar["id"]))

        if updated_ids:
            with self.lock:
                for rev_val, aid in updated_ids:
                    self.db.execute("UPDATE artifacts SET seen_rev=? WHERE id=?", (rev_val, aid))

        is_ephemeral = bool(conv and int(conv.get("ephemeral") or 0))
        effective_system = run["system"] or ""
        if is_ephemeral:
            parent_cid = str((conv or {}).get("parent_conv_id") or "").strip()
            ephemeral_parts = [
                "当前是一次【临时侧边对话】（短生命周期小窗，与主对话共享智能体能力，但不进入主对话记录）。"
                "请直接、简洁、清晰地回答用户当前的追问；如需联网搜索、查资料或执行工具，正常使用工具即可；不要将临时内容写入长期记忆。"
            ]
            if parent_cid and parent_cid != run["conv_id"]:
                p_rows = self.q(
                    "SELECT role, content FROM messages WHERE conv_id=? AND status IN ('done','stopped') "
                    "AND content != '' ORDER BY ord DESC LIMIT 10",
                    (parent_cid,),
                )
                if p_rows:
                    budget = 10000
                    buf: list[str] = []
                    for r in reversed(p_rows):
                        who = "用户" if r["role"] in ("user", "artifact_event") else "助手"
                        txt = str(r["content"] or "").strip()
                        if not txt:
                            continue
                        if len(txt) > 2200:
                            txt = txt[:2200] + "…"
                        line = f"{who}：{txt}"
                        if budget - len(line) < 0:
                            break
                        budget -= len(line)
                        buf.append(line)
                    if buf:
                        ephemeral_parts.append("【当前主对话只读上下文（仅供参考背景与指代，无需复述全文）】\n" + "\n\n".join(buf))
            if effective_system:
                ephemeral_parts.append(effective_system)
            effective_system = "\n\n".join(ephemeral_parts)

        inp = AgentInput(
            session_key=f"{self.user_id}:{run['conv_id']}",
            title=conv["title"] if conv else "新对话",
            text=run["user_text"] or "",
            model=run["model"],
            user_id=self.user_id,
            tools_mode=tools_mode,
            cwd=user_cwd,
            files=input_files,
            workspace_dir=ws,
            inbox_dir=inbox,
            outbox_dir=outbox,
            scratch_dir=scratch,
            account_artifacts_dir=self.account_artifacts_root,
            system_prompt=effective_system,
            effort=run.get("effort") or "",
            client_device=run.get("client_device") or "",
            memory_path="" if is_ephemeral else self.memory_path,
            asst_ord=int((asst or {"ord": 0})["ord"] or 0),
            history=self.history_before(run["conv_id"], (asst or {"ord": 1})["ord"] - 1),
            prior_state=prior_state,
            artifact_updates=artifact_updates,
            artifacts_state=artifacts_state,
            account_artifacts_catalog=account_artifacts_catalog,
            custom_mcp_servers=self.enabled_mcp_configs(tools_mode),
        )

        now = time.time()
        self.x("UPDATE runs SET started_at=?, progress_text='正在启动…', rev=COALESCE(rev,1)+1 WHERE id=?", (now, run_id))
        task_id = await engine.submit(inp)
        with self.lock:
            self.live_runs[run_id] = {
                "task_id": task_id,
                "engine": engine,
                "conv_id": run["conv_id"],
                "asst_msg_id": run["asst_msg_id"],
                "last_rev": 0,
                "last_state": prior_state,
                "ingested_count": 0,
                "registered_cards": set(),
                "artifacts": [],
            }

    def sync_run(self, run_id: str) -> tuple[AgentSnapshot | None, list[dict]]:
        next_conv_to_start: str | None = None
        bark_payload: tuple | None = None
        with self.lock:
            meta = self.live_runs.get(run_id)
            if not meta:
                return None, []
            engine: AgentEngine = meta["engine"]
            task_id: str = meta["task_id"]
            snap = engine.query(task_id)
            if snap is None:
                self.live_runs.pop(run_id, None)
                return None, []

            run_row = self.q1(
                "SELECT id, conv_id, asst_msg_id, model, started_at, created_at, COALESCE(is_scheduled, 0) AS is_scheduled FROM runs WHERE id=?",
                (run_id,),
            )
            if not run_row:
                self.live_runs.pop(run_id, None)
                engine.release(task_id)
                return None, []

            if snap.state_update is not None and snap.state_update != meta["last_state"]:
                meta["last_state"] = dict(snap.state_update)
                self.db.execute(
                    "INSERT OR REPLACE INTO agent_state VALUES(?,?,?)",
                    (meta["conv_id"], engine.id, json.dumps(snap.state_update, ensure_ascii=False)),
                )

            ingested = meta["ingested_count"]
            if len(snap.artifacts) > ingested:
                for ref in snap.artifacts[ingested:]:
                    dto = self.ingest_artifact_ref(meta["conv_id"], meta["asst_msg_id"], ref)
                    if dto:
                        meta["artifacts"].append(dto)
                meta["ingested_count"] = len(snap.artifacts)

            reg_cards = meta["registered_cards"]
            for c in snap.cards:
                cid = c.get("id")
                if not cid or cid in reg_cards:
                    continue
                ctype = c.get("type") or "key_value"
                cmode = c.get("mode") or ("prompt" if ctype == "form" else ("synced" if ctype == "checklist" else "static"))
                cscope = "account" if c.get("scope") == "account" else "session"
                if cscope == "account" or cmode in ("synced", "prompt"):
                    existing = self.q1("SELECT * FROM artifacts WHERE id=?", (cid,))
                    if existing and existing.get("scope") == "account":
                        self.db.execute(
                            "UPDATE artifacts SET kind=?, title=?, spec_json=?, content_rev=COALESCE(content_rev,1)+1, updated_at=? WHERE id=?",
                            (ctype, c.get("title") or existing["title"],
                             json.dumps({"fields": c.get("fields") or [], "items": c.get("items") or []}, ensure_ascii=False),
                             time.time(), cid),
                        )
                    else:
                        self.register_stateful_artifact(
                            aid=cid,
                            conv_id=meta["conv_id"],
                            msg_id=meta["asst_msg_id"],
                            kind=ctype,
                            mode=cmode,
                            title=c.get("title") or "卡片",
                            spec={"fields": c.get("fields") or [], "items": c.get("items") or []},
                            initial_state=c.get("state") or {},
                            submit_label=c.get("submit_label") or "",
                            scope=cscope,
                        )
                reg_cards.add(cid)

            artifacts_copy = list(meta["artifacts"])
            step_count = sum(1 for it in snap.trace if it.get("kind") == "step")

            if snap.rev != meta["last_rev"] and not snap.is_terminal:
                meta["last_rev"] = snap.rev
                self.db.execute(
                    "UPDATE runs SET progress_text=?, step_count=?, rev=? WHERE id=?",
                    (snap.progress, step_count, snap.rev, run_id),
                )

            if snap.is_terminal:
                self.live_runs.pop(run_id, None)
                content = strip_hidden(snap.content or "").strip()
                if not content and snap.status == "stopped":
                    content = "（已停止）"
                thinking = "\n\n".join(
                    it.get("text", "").strip()
                    for it in snap.trace
                    if it.get("kind") == "thinking" and it.get("text", "").strip()
                )
                steps = [
                    {
                        "id": it.get("id", ""),
                        "name": it.get("name", "工具"),
                        "detail": it.get("detail", ""),
                        "input": it.get("input", ""),
                        "sub": bool(it.get("sub", False)),
                        "result": it.get("result"),
                        "failed": bool(it.get("failed", False)),
                        "running": False,
                    }
                    for it in snap.trace
                    if it.get("kind") == "step"
                ]
                now = snap.finished_at or time.time()
                self.db.execute(
                    "UPDATE runs SET status=?, error=?, finished_at=?, progress_text='', step_count=?, rev=? WHERE id=?",
                    (snap.status, snap.error, now, len(steps), snap.rev, run_id),
                )
                self.db.execute(
                    """UPDATE messages
                       SET content=?, status=?, artifacts_json=?, cards_json=?, steps_json=?,
                           trace_json=?, thinking_text=?, stats_json=?, error_text=?
                       WHERE id=?""",
                    (
                        content,
                        snap.status,
                        json.dumps(artifacts_copy, ensure_ascii=False),
                        json.dumps(snap.cards, ensure_ascii=False),
                        json.dumps(steps, ensure_ascii=False),
                        json.dumps(snap.trace, ensure_ascii=False),
                        thinking,
                        json.dumps(snap.stats or {}, ensure_ascii=False),
                        snap.error,
                        meta["asst_msg_id"],
                    ),
                )
                self.db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (now, meta["conv_id"]))
                engine.release(task_id)
                next_conv_to_start = meta["conv_id"]
                t0 = snap.started_at or run_row.get("started_at") or run_row.get("created_at") or now
                elapsed = max(0.0, float(now) - float(t0))
                log(
                    f"[run] user={self.user_id} run={run_id} engine={engine.id} "
                    f"model={run_row.get('model') or ''} status={snap.status} "
                    f"elapsed_ms={int(elapsed * 1000)} steps={len(steps)} err={snap.error or '-'}"
                )
                bark_payload = (
                    meta["conv_id"],
                    snap.status,
                    content,
                    list(artifacts_copy),
                    [dict(c) for c in (snap.cards or [])],
                    snap.error,
                    elapsed,
                    bool(run_row.get("is_scheduled")),
                )

        if bark_payload is not None:
            try:
                self._dispatch_bark_for_run(*bark_payload)
            except Exception:
                log(traceback.format_exc())
        if next_conv_to_start:
            LOOP.call_soon_threadsafe(self.start_next, next_conv_to_start)
        return snap, artifacts_copy

    def start_next(self, conv_id: str):
        nxt = self.q1("SELECT id FROM runs WHERE conv_id=? AND status='queued' ORDER BY created_at LIMIT 1", (conv_id,))
        if nxt and not self.q1("SELECT id FROM runs WHERE conv_id=? AND status='running'", (conv_id,)):
            with self.lock:
                self.db.execute("UPDATE runs SET status='running', progress_text='正在启动…', rev=COALESCE(rev,1)+1 WHERE id=?", (nxt["id"],))
                self.db.execute("UPDATE messages SET status='running' WHERE run_id=?", (nxt["id"],))
            LOOP.create_task(self.dispatch_run(nxt["id"]))

    async def request_stop(self, run_id: str):
        run = self.q1("SELECT * FROM runs WHERE id=?", (run_id,))
        if not run:
            return
        if run["status"] == "queued":
            with self.lock:
                self.db.execute(
                    "UPDATE runs SET status='stopped', finished_at=?, progress_text='', rev=COALESCE(rev,1)+1 WHERE id=?",
                    (time.time(), run_id),
                )
                self.db.execute("UPDATE messages SET status='stopped', content='（已取消）' WHERE id=?", (run["asst_msg_id"],))
            return
        with self.lock:
            meta = self.live_runs.get(run_id)
        if meta:
            await meta["engine"].stop(meta["task_id"])

    def recover_after_restart(self):
        now = time.time()
        interrupted = self.q("SELECT id, asst_msg_id, conv_id FROM runs WHERE status='running'")
        for r in interrupted:
            err = "服务器重启，这条回复被中断了，请重发一次。"
            with self.lock:
                self.db.execute("UPDATE runs SET status='error', error=?, finished_at=?, progress_text='' WHERE id=?", (err, now, r["id"]))
                self.db.execute("UPDATE messages SET status='error', error_text=? WHERE id=?", (err, r["asst_msg_id"]))
        for c in self.q("SELECT DISTINCT conv_id FROM runs WHERE status='queued'"):
            LOOP.call_soon_threadsafe(self.start_next, c["conv_id"])

    # ---- 对话与消息业务 ----

    @staticmethod
    def _conv_title(text: str, attachments: list[dict]) -> str:
        t = " ".join(text.split())[:24]
        if t:
            return t
        if attachments:
            return f"文件：{attachments[0]['name']}"[:24]
        return "新对话"

    @staticmethod
    def _synthesize_trace(m: dict) -> list[dict]:
        trace = _loads_json(m.get("trace_json"), [])
        if trace:
            return trace
        out = []
        thinking = (m.get("thinking_text") or "").strip()
        if thinking:
            out.append({"id": "k_legacy", "kind": "thinking", "text": thinking})
        for idx, st in enumerate(_loads_json(m.get("steps_json"), [])):
            if isinstance(st, dict):
                out.append({
                    "id": st.get("id") or f"s_legacy_{idx}",
                    "kind": "step",
                    "name": st.get("name") or "工具",
                    "detail": st.get("detail") or "",
                    "input": st.get("input") or "",
                    "sub": bool(st.get("sub", False)),
                    "result": st.get("result"),
                    "failed": bool(st.get("failed", False)),
                    "running": False,
                })
        return out

    def message_out(self, m: dict) -> dict:
        run = self.q1(
            "SELECT status, error, progress_text, step_count, started_at, created_at FROM runs WHERE id=?",
            (m["run_id"],),
        ) if m.get("run_id") else None
        progress = None
        live_trace = None
        live_artifacts = None
        live_cards = None

        if m.get("run_id") and run and run["status"] in ("running", "queued"):
            snap, arts = self.sync_run(m["run_id"])
            if snap and not snap.is_terminal:
                t0 = snap.started_at or run.get("started_at") or run.get("created_at") or time.time()
                step_cnt = sum(1 for it in snap.trace if it.get("kind") == "step")
                progress = {
                    "label": snap.progress or ("排队中…" if snap.status == "queued" else "正在处理…"),
                    "step_count": step_cnt,
                    "elapsed_ms": max(0, int((time.time() - t0) * 1000)),
                }
                live_trace = snap.trace
                live_artifacts = arts
                live_cards = snap.cards
            else:
                fresh_m = self.q1("SELECT * FROM messages WHERE id=?", (m["id"],))
                if fresh_m:
                    m = fresh_m
                run = self.q1(
                    "SELECT status, error, progress_text, step_count, started_at, created_at FROM runs WHERE id=?",
                    (m["run_id"],),
                )

        if progress is None and run and run["status"] in ("running", "queued"):
            t0 = run.get("started_at") or run.get("created_at") or time.time()
            label = run.get("progress_text") or ("排队中…" if run["status"] == "queued" else "正在处理…")
            progress = {
                "label": label,
                "step_count": int(run.get("step_count") or 0),
                "elapsed_ms": max(0, int((time.time() - t0) * 1000)),
            }

        arts = live_artifacts if live_artifacts is not None else _loads_json(m.get("artifacts_json"), [])
        cards = live_cards if live_cards is not None else _loads_json(m.get("cards_json"), [])
        arts, cards = self.merge_artifact_states(m["id"], arts, cards)

        error_text = m.get("error_text") or (run["error"] if run and run["status"] == "error" else None)
        return {
            "id": m["id"],
            "role": m["role"],
            "content": m["content"] or "",
            "status": m["status"] or "done",
            "model": m["model"],
            "run_id": m["run_id"],
            "created_at": m["created_at"],
            "attachments": _loads_json(m.get("attachments_json"), []),
            "artifacts": arts,
            "cards": cards,
            "steps": _loads_json(m.get("steps_json"), []),
            "trace": live_trace if live_trace is not None else self._synthesize_trace(m),
            "thinking": m.get("thinking_text") or "",
            "stats": _loads_json(m.get("stats_json"), None) or None,
            "error": error_text,
            "progress": progress,
        }

    def bind_attachments(self, conv_id: str, msg_id: str, file_ids: list) -> list[dict]:
        if not file_ids:
            return []
        _, inbox, _, _ = self.ensure_workspace(conv_id)
        bound = []
        seen = set()
        for fid in file_ids:
            if not isinstance(fid, str) or fid in seen:
                continue
            seen.add(fid)
            row = self.q1("SELECT * FROM files WHERE id=? AND direction='input'", (fid,))
            if not row:
                continue
            rel = row["rel_path"]
            abs_cur = os.path.join(self.workspaces_root, rel)
            target_name = f"{fid}_{safe_filename(row['name'])}"
            abs_target = os.path.join(inbox, target_name)
            if os.path.exists(abs_cur) and os.path.abspath(abs_cur) != os.path.abspath(abs_target):
                shutil.move(abs_cur, abs_target)
                rel = os.path.relpath(abs_target, self.workspaces_root)
            with self.lock:
                self.db.execute(
                    "UPDATE files SET conv_id=?, msg_id=COALESCE(msg_id, ?), rel_path=? WHERE id=?",
                    (conv_id, msg_id, rel, fid),
                )
                fresh = dict(self.db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())
            bound.append(file_dto(fresh))
        return bound

    def create_message(self, conv_id: str, body: dict):
        text = str(body.get("text") or "").strip()
        model = str(body.get("model") or "").strip()
        system = str(body.get("system") or "").strip()
        effort = str(body.get("effort") or "").strip().lower()
        client_device = _norm_client_device(body.get("client_device"))
        ephemeral = 1 if bool(body.get("ephemeral")) else 0
        parent_conv_id = str(body.get("parent_conv_id") or "").strip()[:64] if ephemeral else ""
        if parent_conv_id == conv_id:
            parent_conv_id = ""
        att_ids = body.get("attachments") or []
        if not isinstance(att_ids, list):
            att_ids = []
        ref_art_ids = body.get("referenced_artifacts") or []
        if not isinstance(ref_art_ids, list):
            ref_art_ids = []
        ref_art_ids = [str(x).strip() for x in ref_art_ids if isinstance(x, str) and str(x).strip()][:12]
        if not text and not att_ids:
            return 400, {"error": {"message": "消息和附件不能同时为空。"}}
        if not model:
            return 400, {"error": {"message": "还没选模型。"}}

        now = time.time()
        user_id_msg, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        attachments = self.bind_attachments(conv_id, user_id_msg, att_ids)
        if not text and not attachments:
            return 400, {"error": {"message": "找不到有效的附件文件。"}}

        with self.lock:
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            title_override = str(body.get("title_override") or "").strip()[:60]
            if not conv:
                self.db.execute(
                    "INSERT INTO conversations(id, title, model, created_at, updated_at, ephemeral, parent_conv_id) VALUES(?,?,?,?,?,?,?)",
                    (conv_id, title_override or self._conv_title(text, attachments), model, now, now, ephemeral, parent_conv_id),
                )
            else:
                if ephemeral and parent_conv_id and not (conv.get("parent_conv_id") or ""):
                    self.db.execute(
                        "UPDATE conversations SET model=?, updated_at=?, parent_conv_id=? WHERE id=?",
                        (model, now, parent_conv_id, conv_id),
                    )
                else:
                    self.db.execute("UPDATE conversations SET model=?, updated_at=? WHERE id=?", (model, now, conv_id))
            busy = self.q1("SELECT id FROM runs WHERE conv_id=? AND status IN ('running','queued')", (conv_id,))
            status = "queued" if busy else "running"
            progress_init = "排队中，等待上一条完成…" if busy else "正在启动…"
            n = self.q1("SELECT COALESCE(MAX(ord), 0) AS n FROM messages WHERE conv_id=?", (conv_id,))["n"]
            att_json = json.dumps(attachments, ensure_ascii=False)
            att_id_json = json.dumps([a["id"] for a in attachments], ensure_ascii=False)
            ref_art_json = json.dumps(ref_art_ids, ensure_ascii=False)
            self.db.execute(
                "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at, attachments_json) "
                "VALUES(?,?,?,?,?,?,?,?,?,?)",
                (user_id_msg, conv_id, n + 1, "user", text, "done", model, None, now, att_json),
            )
            self.db.execute(
                "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?)",
                (asst_id, conv_id, n + 2, "assistant", "", status, model, run_id, now),
            )
            self.db.execute(
                "INSERT INTO runs(id, conv_id, asst_msg_id, model, request, status, error, created_at, finished_at, "
                "user_text, system, attachments_json, progress_text, step_count, rev, effort, referenced_artifacts_json, client_device, is_scheduled) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,1,?,?,?,?)",
                (run_id, conv_id, asst_id, model, None, status, None, now, None, text, system, att_id_json, progress_init, effort, ref_art_json, client_device, 1 if body.get("is_scheduled") else 0),
            )
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            user_m = self.q1("SELECT * FROM messages WHERE id=?", (user_id_msg,))
            asst_m = self.q1("SELECT * FROM messages WHERE id=?", (asst_id,))

        if status == "running":
            submit_coro(self.dispatch_run(run_id))

        return 200, {
            "conversation": conv,
            "user_message": self.message_out(user_m),
            "assistant_message": self.message_out(asst_m),
            "run_id": run_id,
        }

    def edit_and_resend(self, conv_id: str, body: dict):
        """从指定历史用户消息原地修改并重跑：清理该条及之后的消息/会话产物与底层引擎状态，从该节点重新出发。"""
        target_msg_id = str(body.get("message_id") or "").strip()
        text = str(body.get("text") or "").strip()
        model = str(body.get("model") or "").strip()
        system = str(body.get("system") or "").strip()
        effort = str(body.get("effort") or "").strip().lower()
        client_device = _norm_client_device(body.get("client_device"))
        if not target_msg_id:
            return 400, {"error": {"message": "缺少要编辑的消息 ID。"}}
        if not text:
            return 400, {"error": {"message": "消息内容不能为空。"}}
        if not model:
            return 400, {"error": {"message": "还没选模型。"}}

        now = time.time()
        new_user_id, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        to_stop: list[tuple[AgentEngine, str]] = []

        with self.lock:
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            if not conv:
                return 404, {"error": {"message": "对话不存在。"}}
            target = self.q1(
                "SELECT * FROM messages WHERE id=? AND conv_id=? AND role='user'",
                (target_msg_id, conv_id),
            )
            if not target:
                return 404, {"error": {"message": "找不到要编辑的用户消息。"}}
            target_ord = int(target["ord"] or 1)
            preserved_atts = _loads_json(target.get("attachments_json"), [])
            preserved_att_ids = [a["id"] for a in preserved_atts if isinstance(a, dict) and a.get("id")]

            # 停止该对话当前仍在运行的全部任务
            live_rids = [r["id"] for r in self.q("SELECT id FROM runs WHERE conv_id=? AND status IN ('running','queued')", (conv_id,))]
            for rid in live_rids:
                meta = self.live_runs.pop(rid, None)
                if meta:
                    to_stop.append((meta["engine"], meta["task_id"]))

            # 清理 target_ord 及之后的全部消息、任务与会话级工件
            drop_msgs = [r["id"] for r in self.q("SELECT id FROM messages WHERE conv_id=? AND ord>=?", (conv_id, target_ord))]
            drop_runs = [r["id"] for r in self.q(
                "SELECT id FROM runs WHERE conv_id=? AND (asst_msg_id IN (SELECT id FROM messages WHERE conv_id=? AND ord>=?) OR status IN ('running','queued'))",
                (conv_id, conv_id, target_ord),
            )]
            for rid in drop_runs:
                self.db.execute("DELETE FROM events WHERE run_id=?", (rid,))
                self.db.execute("DELETE FROM runs WHERE id=?", (rid,))
            for mid in drop_msgs:
                self.db.execute("UPDATE artifacts SET conv_id='', msg_id='' WHERE msg_id=? AND scope='account'", (mid,))
                self.db.execute("DELETE FROM artifacts WHERE msg_id=? AND COALESCE(scope,'session')!='account'", (mid,))
            self.db.execute("DELETE FROM messages WHERE conv_id=? AND ord>=?", (conv_id, target_ord))
            # 清空底层引擎会话缓存，确保下一次从 target_ord-1 之前的干净历史重建上下文
            self.db.execute("DELETE FROM agent_state WHERE conv_id=?", (conv_id,))

            if target_ord == 1:
                new_title = self._conv_title(text, preserved_atts)
                self.db.execute("UPDATE conversations SET title=?, model=?, updated_at=? WHERE id=?", (new_title, model, now, conv_id))
            else:
                self.db.execute("UPDATE conversations SET model=?, updated_at=? WHERE id=?", (model, now, conv_id))

            att_json = json.dumps(preserved_atts, ensure_ascii=False)
            att_id_json = json.dumps(preserved_att_ids, ensure_ascii=False)
            self.db.execute(
                "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at, attachments_json) "
                "VALUES(?,?,?,?,?,?,?,?,?,?)",
                (new_user_id, conv_id, target_ord, "user", text, "done", model, None, now, att_json),
            )
            self.db.execute(
                "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?)",
                (asst_id, conv_id, target_ord + 1, "assistant", "", "running", model, run_id, now),
            )
            self.db.execute(
                "INSERT INTO runs(id, conv_id, asst_msg_id, model, request, status, error, created_at, finished_at, "
                "user_text, system, attachments_json, progress_text, step_count, rev, effort, referenced_artifacts_json, client_device) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,1,?,'[]',?)",
                (run_id, conv_id, asst_id, model, None, "running", None, now, None, text, system, att_id_json, "正在启动…", effort, client_device),
            )
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            user_m = self.q1("SELECT * FROM messages WHERE id=?", (new_user_id,))
            asst_m = self.q1("SELECT * FROM messages WHERE id=?", (asst_id,))

        for engine, task_id in to_stop:
            async def _stop_and_release(eng=engine, tid=task_id):
                await eng.stop(tid)
                eng.release(tid)
            submit_coro(_stop_and_release())

        submit_coro(self.dispatch_run(run_id))

        return 200, {
            "conversation": conv,
            "user_message": self.message_out(user_m),
            "assistant_message": self.message_out(asst_m),
            "run_id": run_id,
            "truncated_from_ord": target_ord,
        }

    # ---- 定时任务调度（按账号隔离，触发后自动执行智能体并通过 Bark 推送到手机） ----

    @staticmethod
    def _compute_next_run(schedule_kind: str, time_spec: str, after: float | None = None) -> tuple[float | None, str | None]:
        now_ts = after if after is not None else time.time()
        now_dt = datetime.fromtimestamp(now_ts)
        kind = (schedule_kind or "").strip().lower()
        spec = (time_spec or "").strip()

        if kind == "daily":
            m = re.fullmatch(r"(\d{1,2}):(\d{2})", spec)
            if not m:
                return None, "每日定时请填写 HH:MM（如 08:30）。"
            hh, mm = int(m.group(1)), int(m.group(2))
            if not (0 <= hh <= 23 and 0 <= mm <= 59):
                return None, "时间范围不对（小时 0-23，分钟 0-59）。"
            cand = now_dt.replace(hour=hh, minute=mm, second=0, microsecond=0)
            if cand.timestamp() <= now_ts + 5:
                cand += timedelta(days=1)
            return cand.timestamp(), None

        if kind == "interval":
            m = re.fullmatch(r"(\d+)\s*([mhd]?)", spec.lower())
            if not m:
                return None, "间隔周期请填写分钟或小时（如 30m、2h、60）。"
            val = int(m.group(1))
            unit = m.group(2) or "m"
            mins = val * (60 if unit == "h" else 1440 if unit == "d" else 1)
            if mins < 5 or mins > 10080:
                return None, "间隔周期需在 5 分钟至 7 天之间。"
            return now_ts + mins * 60, None

        if kind == "once":
            # 支持 +30m / +2h / HH:MM / YYYY-MM-DD HH:MM
            m_rel = re.fullmatch(r"\+(\d+)\s*([mhd])", spec.lower())
            if m_rel:
                val = int(m_rel.group(1))
                unit = m_rel.group(2)
                secs = val * (60 if unit == "m" else 3600 if unit == "h" else 86400)
                if secs < 60 or secs > 365 * 86400:
                    return None, "相对定时需在 1 分钟至 1 年之间。"
                return now_ts + secs, None
            m_hm = re.fullmatch(r"(\d{1,2}):(\d{2})", spec)
            if m_hm:
                hh, mm = int(m_hm.group(1)), int(m_hm.group(2))
                if not (0 <= hh <= 23 and 0 <= mm <= 59):
                    return None, "时间范围不对（小时 0-23，分钟 0-59）。"
                cand = now_dt.replace(hour=hh, minute=mm, second=0, microsecond=0)
                if cand.timestamp() <= now_ts + 5:
                    cand += timedelta(days=1)
                return cand.timestamp(), None
            for fmt in ("%Y-%m-%d %H:%M", "%Y-%m-%dT%H:%M", "%Y-%m-%d %H:%M:%S"):
                try:
                    dt = datetime.strptime(spec, fmt)
                    if dt.timestamp() <= now_ts + 5:
                        return None, "一次性定时时间必须晚于当前时间。"
                    return dt.timestamp(), None
                except ValueError:
                    continue
            return None, "一次性定时格式支持 +30m、+2h、HH:MM 或 YYYY-MM-DD HH:MM。"

        return None, "schedule_kind 仅支持 daily、interval 或 once。"

    @staticmethod
    def _schedule_dto(row: dict) -> dict:
        return {
            "id": row["id"],
            "name": row["name"],
            "prompt": row["prompt"],
            "schedule_kind": row["schedule_kind"],
            "time_spec": row["time_spec"],
            "model": row.get("model") or "",
            "enabled": bool(row.get("enabled")),
            "last_run_at": row.get("last_run_at"),
            "next_run_at": row.get("next_run_at"),
            "last_conv_id": row.get("last_conv_id") or "",
            "target_conv_id": row.get("target_conv_id") or "",
            "created_at": row.get("created_at"),
            "updated_at": row.get("updated_at"),
        }

    def list_schedules(self) -> list[dict]:
        rows = self.q("SELECT * FROM scheduled_tasks ORDER BY enabled DESC, COALESCE(next_run_at, 9999999999) ASC, created_at DESC")
        return [self._schedule_dto(r) for r in rows]

    def create_schedule(self, body: dict) -> tuple[int, dict]:
        name = str(body.get("name") or "").strip()[:60]
        prompt = str(body.get("prompt") or "").strip()[:4000]
        kind = str(body.get("schedule_kind") or body.get("schedule_type") or "daily").strip().lower()
        time_spec = str(body.get("time_spec") or "").strip()[:40]
        model = str(body.get("model") or "").strip()[:120]
        target_conv_id = str(body.get("target_conv_id") or body.get("conv_id") or "").strip()
        if target_conv_id and not re.match(rf"^{ID_RE}$", target_conv_id):
            target_conv_id = ""
        enabled = bool(body.get("enabled", True))
        if not name:
            return 400, {"error": {"message": "请填写定时任务名称。"}}
        if not prompt:
            return 400, {"error": {"message": "请填写定时执行的任务内容。"}}
        next_ts, err = self._compute_next_run(kind, time_spec)
        if err:
            return 400, {"error": {"message": err}}
        now = time.time()
        sid = "sch_" + uuid.uuid4().hex[:12]
        with self.lock:
            cnt = self.q1("SELECT COUNT(*) AS n FROM scheduled_tasks")["n"]
            if cnt >= 40:
                return 400, {"error": {"message": "定时任务数量已达上限（40 个）。"}}
            self.db.execute(
                """INSERT INTO scheduled_tasks(id, name, prompt, schedule_kind, time_spec, model, enabled, last_run_at, next_run_at, last_conv_id, target_conv_id, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,NULL,?,'',?,?,?)""",
                (sid, name, prompt, kind, time_spec, model, 1 if enabled else 0, next_ts if enabled else None, target_conv_id, now, now),
            )
            row = dict(self.db.execute("SELECT * FROM scheduled_tasks WHERE id=?", (sid,)).fetchone())
        return 201, {"schedule": self._schedule_dto(row)}

    def update_schedule(self, sid: str, body: dict) -> tuple[int, dict]:
        cur = self.q1("SELECT * FROM scheduled_tasks WHERE id=?", (sid,))
        if not cur:
            return 404, {"error": {"message": "定时任务不存在。"}}
        name = str(body.get("name", cur["name"]) or "").strip()[:60]
        prompt = str(body.get("prompt", cur["prompt"]) or "").strip()[:4000]
        kind = str(body.get("schedule_kind", cur["schedule_kind"]) or "").strip().lower()
        time_spec = str(body.get("time_spec", cur["time_spec"]) or "").strip()[:40]
        model = str(body.get("model", cur.get("model") or "") or "").strip()[:120]
        enabled = bool(body["enabled"]) if "enabled" in body else bool(cur.get("enabled"))
        if not name or not prompt:
            return 400, {"error": {"message": "任务名称和内容不能为空。"}}
        next_ts = cur.get("next_run_at")
        if enabled:
            recalc = (
                kind != cur["schedule_kind"]
                or time_spec != cur["time_spec"]
                or not bool(cur.get("enabled"))
                or not next_ts
                or next_ts <= time.time()
            )
            if recalc:
                next_ts, err = self._compute_next_run(kind, time_spec)
                if err:
                    return 400, {"error": {"message": err}}
        else:
            next_ts = None
        now = time.time()
        with self.lock:
            self.db.execute(
                """UPDATE scheduled_tasks
                   SET name=?, prompt=?, schedule_kind=?, time_spec=?, model=?, enabled=?, next_run_at=?, updated_at=?
                   WHERE id=?""",
                (name, prompt, kind, time_spec, model, 1 if enabled else 0, next_ts, now, sid),
            )
            row = dict(self.db.execute("SELECT * FROM scheduled_tasks WHERE id=?", (sid,)).fetchone())
        return 200, {"schedule": self._schedule_dto(row)}

    def delete_schedule(self, sid: str) -> tuple[int, dict]:
        cur = self.q1("SELECT id FROM scheduled_tasks WHERE id=?", (sid,))
        if not cur:
            return 404, {"error": {"message": "定时任务不存在。"}}
        self.x("DELETE FROM scheduled_tasks WHERE id=?", (sid,))
        return 200, {"ok": True}

    def _default_schedule_model(self) -> str:
        last_c = self.q1("SELECT model FROM conversations WHERE COALESCE(ephemeral,0)=0 AND model!='' ORDER BY updated_at DESC LIMIT 1")
        if last_c and last_c.get("model"):
            return str(last_c["model"])
        profile = REGISTRY.get(self.user_id)
        tools_mode = profile.tools_mode if profile else "safe"
        for a in AGENTS:
            choices = a.model_choices(tools_mode=tools_mode)
            if choices:
                return choices[0]["id"]
        return "claude-agent/claude-sonnet-4-5"

    def trigger_schedule(self, sid: str, manual: bool = False) -> tuple[int, dict]:
        row = self.q1("SELECT * FROM scheduled_tasks WHERE id=?", (sid,))
        if not row:
            return 404, {"error": {"message": "定时任务不存在。"}}
        now = time.time()
        model = (row.get("model") or "").strip() or self._default_schedule_model()
        target_conv_id = str(row.get("target_conv_id") or "").strip()
        existing_conv = (
            self.q1("SELECT id, title, model FROM conversations WHERE id=? AND COALESCE(ephemeral,0)=0", (target_conv_id,))
            if target_conv_id else None
        )
        next_ts = row.get("next_run_at")
        new_enabled = int(row.get("enabled") or 0)
        if not manual:
            if row["schedule_kind"] == "once":
                new_enabled = 0
                next_ts = None
            else:
                next_ts, _ = self._compute_next_run(row["schedule_kind"], row["time_spec"], after=now)

        if existing_conv:
            conv_id = existing_conv["id"]
            event_msg_id, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
            event_text = f"[定时任务触发 · {row['name']}]\n{row['prompt']}"
            trigger_text = (
                f"【定时任务到期触发：{row['name']}】\n"
                f"请直接按以下定时指令向用户回复（无需重复解释任务配置）：\n{row['prompt']}"
            )
            with self.lock:
                self.db.execute(
                    "UPDATE scheduled_tasks SET last_run_at=?, next_run_at=?, enabled=?, last_conv_id=?, updated_at=? WHERE id=?",
                    (now, next_ts, new_enabled, conv_id, now, sid),
                )
                busy = self.q1("SELECT id FROM runs WHERE conv_id=? AND status IN ('running','queued')", (conv_id,))
                status = "queued" if busy else "running"
                progress_init = "排队中，等待上一条完成…" if busy else "定时任务触发中…"
                n = self.q1("SELECT COALESCE(MAX(ord), 0) AS n FROM messages WHERE conv_id=?", (conv_id,))["n"]
                self.db.execute(
                    "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at) "
                    "VALUES(?,?,?,?,?,?,?,?,?)",
                    (event_msg_id, conv_id, n + 1, "artifact_event", event_text, "done", model, None, now),
                )
                self.db.execute(
                    "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at) "
                    "VALUES(?,?,?,?,?,?,?,?,?)",
                    (asst_id, conv_id, n + 2, "assistant", "", status, model, run_id, now),
                )
                self.db.execute(
                    "INSERT INTO runs(id, conv_id, asst_msg_id, model, request, status, error, created_at, finished_at, "
                    "user_text, system, attachments_json, progress_text, step_count, rev, effort, referenced_artifacts_json, client_device, is_scheduled) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,1,'','[]',?,1)",
                    (run_id, conv_id, asst_id, model, None, status, None, now, None, trigger_text, "", "[]", progress_init, "phone"),
                )
                self.db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (now, conv_id))
            if status == "running":
                submit_coro(self.dispatch_run(run_id))
            return 200, {"ok": True, "conv_id": conv_id, "run_id": run_id}

        conv_id = str(uuid.uuid4())
        self.x(
            "UPDATE scheduled_tasks SET last_run_at=?, next_run_at=?, enabled=?, last_conv_id=?, updated_at=? WHERE id=?",
            (now, next_ts, new_enabled, conv_id, now, sid),
        )
        code, resp = self.create_message(conv_id, {
            "text": row["prompt"],
            "model": model,
            "title_override": f"⏰ {row['name']}",
            "client_device": "phone",
            "is_scheduled": True,
        })
        if code != 200:
            return code, resp
        return 200, {"ok": True, "conv_id": conv_id, "run_id": resp.get("run_id")}

    def fire_due_schedules(self):
        now = time.time()
        due = self.q(
            "SELECT id, name FROM scheduled_tasks WHERE enabled=1 AND next_run_at IS NOT NULL AND next_run_at <= ?",
            (now,),
        )
        for item in due:
            try:
                code, resp = self.trigger_schedule(item["id"], manual=False)
                log(f"[schedule] user={self.user_id} 触发定时任务「{item['name']}」({item['id']}) -> code={code}")
            except Exception as e:
                log(f"[schedule] user={self.user_id} 触发 {item['id']} 失败：{e}")

    def create_schedule_text(self, name: str, prompt: str, schedule_kind: str, time_spec: str, model: str = "", target_conv_id: str = "") -> str:
        code, resp = self.create_schedule({
            "name": name,
            "prompt": prompt,
            "schedule_kind": schedule_kind,
            "time_spec": time_spec,
            "model": model,
            "target_conv_id": target_conv_id,
        })
        if code >= 400:
            return f"创建定时任务失败：{(resp.get('error') or {}).get('message', '参数错误')}"
        s = resp["schedule"]
        next_str = self._fmt_ts(s.get("next_run_at"))
        where_tip = "到点后会在当前对话中自动回复，" if s.get("target_conv_id") else "到点后会自动新建对话执行，"
        return f"已创建定时任务「{s['name']}」(id={s['id']} | 规则：{s['schedule_kind']} {s['time_spec']} | 下次执行：{next_str})。{where_tip}执行完成后会自动通过 Bark 推送到手机（若已开启通知）。"

    def list_schedules_text(self) -> str:
        items = self.list_schedules()
        if not items:
            return "当前账号还没有配置定时任务。"
        lines = [f"当前共有 {len(items)} 个定时任务："]
        for i, s in enumerate(items, 1):
            state = "启用" if s["enabled"] else "已暂停"
            nxt = self._fmt_ts(s.get("next_run_at")) if s.get("next_run_at") else "无"
            lines.append(f"{i}. [{state}] 「{s['name']}」(id={s['id']} | {s['schedule_kind']} {s['time_spec']} | 下次：{nxt})\n   指令：{s['prompt'][:100]}")
        return "\n".join(lines)

    def delete_schedule_text(self, schedule_id: str) -> str:
        code, resp = self.delete_schedule((schedule_id or "").strip())
        if code >= 400:
            return f"删除失败：{(resp.get('error') or {}).get('message', '未找到任务')}"
        return f"已删除定时任务 {schedule_id}。"

    def create_artifact_resume(self, conv_id: str, art_row: dict, state: dict, summary: str,
                               model: str, system: str = "", effort: str = "", client_device: str = ""):
        """静默唤醒智能体续跑：不生成可见用户气泡，将提交事件记为隐藏记录供历史重建，并通过 artifact_updates 传递完整状态。"""
        now = time.time()
        client_device = _norm_client_device(client_device)
        event_msg_id, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        title = art_row.get("title") or "交互工件"
        event_text = format_artifact_submission(art_row, state, summary)
        trigger_text = (
            f"我已完成交互工件「{title}」的操作并确认提交，请直接根据上方同步的最新工件状态继续处理（无需复述原始 JSON）。"
        )
        if summary:
            trigger_text += f"\n补充说明：{summary}"

        with self.lock:
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            if not conv:
                if (art_row.get("scope") or "session") == "account":
                    self.db.execute(
                        "INSERT INTO conversations(id, title, model, created_at, updated_at) VALUES(?,?,?,?,?)",
                        (conv_id, title[:24] or "工作台对话", model, now, now),
                    )
                else:
                    return 404, {"error": {"message": "对话不存在。"}}
            else:
                self.db.execute("UPDATE conversations SET model=?, updated_at=? WHERE id=?", (model, now, conv_id))
            busy = self.q1("SELECT id FROM runs WHERE conv_id=? AND status IN ('running','queued')", (conv_id,))
            status = "queued" if busy else "running"
            progress_init = "排队中，等待上一条完成…" if busy else "正在继续处理…"
            n = self.q1("SELECT COALESCE(MAX(ord), 0) AS n FROM messages WHERE conv_id=?", (conv_id,))["n"]
            # 隐藏事件消息：不向客户端展示，但在底层会话过期需用 SQLite 重建历史时保留完整上下文
            self.db.execute(
                "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?)",
                (event_msg_id, conv_id, n + 1, "artifact_event", event_text, "done", model, None, now),
            )
            self.db.execute(
                "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?)",
                (asst_id, conv_id, n + 2, "assistant", "", status, model, run_id, now),
            )
            ref_art_json = json.dumps([art_row["id"]], ensure_ascii=False)
            self.db.execute(
                "INSERT INTO runs(id, conv_id, asst_msg_id, model, request, status, error, created_at, finished_at, "
                "user_text, system, attachments_json, progress_text, step_count, rev, effort, referenced_artifacts_json, client_device) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,1,?,?,?)",
                (run_id, conv_id, asst_id, model, None, status, None, now, None, trigger_text, system, "[]", progress_init, effort, ref_art_json, client_device),
            )
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            asst_m = self.q1("SELECT * FROM messages WHERE id=?", (asst_id,))

        if status == "running":
            submit_coro(self.dispatch_run(run_id))

        return 200, {
            "conversation": conv,
            "assistant_message": self.message_out(asst_m),
            "run_id": run_id,
        }

    def list_conversations(self):
        rows = self.q(
            """SELECT c.*,
               (SELECT COUNT(*) FROM runs r WHERE r.conv_id=c.id AND r.status IN ('running','queued')) AS running,
               (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role != 'artifact_event' AND m.content != '' ORDER BY ord DESC LIMIT 1) AS preview
               FROM conversations c WHERE COALESCE(c.ephemeral, 0) = 0 ORDER BY updated_at DESC LIMIT 500"""
        )
        for r in rows:
            r["running"] = bool(r["running"])
            r["preview"] = (r["preview"] or "")[:120]
        return rows

    def get_conversation(self, conv_id: str):
        conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
        if not conv:
            return None
        msgs = self.q("SELECT * FROM messages WHERE conv_id=? AND role != 'artifact_event' ORDER BY ord", (conv_id,))
        return {"conversation": conv, "messages": [self.message_out(m) for m in msgs]}

    def delete_conversation(self, conv_id: str):
        child_ephs = self.q("SELECT id FROM conversations WHERE parent_conv_id=? AND id != ?", (conv_id, conv_id))
        for child in child_ephs:
            self.delete_conversation(child["id"])
        runs = self.q("SELECT id FROM runs WHERE conv_id=?", (conv_id,))
        to_stop = []
        with self.lock:
            for r in runs:
                meta = self.live_runs.pop(r["id"], None)
                if meta:
                    to_stop.append((meta["engine"], meta["task_id"]))
                self.db.execute("DELETE FROM events WHERE run_id=?", (r["id"],))
            self.db.execute("DELETE FROM runs WHERE conv_id=?", (conv_id,))
            self.db.execute("DELETE FROM messages WHERE conv_id=?", (conv_id,))
            # 保留账号常驻工件及其文件，仅清理会话级工件与工作区文件
            self.db.execute("UPDATE artifacts SET conv_id='', msg_id='' WHERE conv_id=? AND scope='account'", (conv_id,))
            self.db.execute("DELETE FROM artifacts WHERE conv_id=? AND COALESCE(scope,'session')!='account'", (conv_id,))
            self.db.execute(
                "DELETE FROM files WHERE conv_id=? AND id NOT IN (SELECT file_id FROM artifacts WHERE scope='account' AND file_id IS NOT NULL)",
                (conv_id,),
            )
            self.db.execute("DELETE FROM agent_state WHERE conv_id=?", (conv_id,))
            self.db.execute("DELETE FROM conversations WHERE id=?", (conv_id,))
        ws = os.path.join(self.workspaces_root, conv_id)
        if os.path.isdir(ws):
            shutil.rmtree(ws, ignore_errors=True)
        for engine, task_id in to_stop:
            async def _stop_and_release(eng=engine, tid=task_id):
                await eng.stop(tid)
                eng.release(tid)
            submit_coro(_stop_and_release())

    # ---- 任务只读视图（严格隔离在当前用户内） ----

    @staticmethod
    def _ago(t):
        if not t:
            return "?"
        s = int(time.time() - t)
        if s < 60:
            return f"{s}秒"
        if s < 3600:
            return f"{s // 60}分{s % 60}秒"
        return f"{s // 3600}小时{s % 3600 // 60}分"

    @staticmethod
    def _fmt_ts(t) -> str:
        if not t:
            return "未知时间"
        try:
            return time.strftime("%Y-%m-%d %H:%M", time.localtime(float(t)))
        except Exception:
            return "未知时间"

    @staticmethod
    def _snippet(text: str, terms: list[str], max_len: int = 180) -> str:
        clean = " ".join(strip_hidden(text or "").split())
        if not clean:
            return ""
        low = clean.lower()
        pos = -1
        for term in terms:
            idx = low.find(term.lower())
            if idx != -1 and (pos == -1 or idx < pos):
                pos = idx
        if pos == -1 or len(clean) <= max_len:
            return clean[:max_len] + ("…" if len(clean) > max_len else "")
        half = max_len // 2
        start = max(0, pos - half)
        end = min(len(clean), start + max_len)
        if end - start < max_len:
            start = max(0, end - max_len)
        prefix = "…" if start > 0 else ""
        suffix = "…" if end < len(clean) else ""
        return prefix + clean[start:end] + suffix

    def search_conversations(self, query: str, limit: int = 8, exclude_conv_id: str = "") -> str:
        """在当前账号的 SQLite 历史对话与消息中按关键词搜索（支持多词 AND 优先、OR 回退）。"""
        q = (query or "").strip()
        if not q:
            return "请提供要搜索的关键词。"
        try:
            lim = max(1, min(int(limit or 8), 15))
        except (TypeError, ValueError):
            lim = 8

        terms = [t for t in re.split(r"[\s,，、]+", q) if t][:6]
        if not terms:
            return "请提供有效的搜索关键词。"

        def _escape_like(s: str) -> str:
            return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")

        def _run_search(match_all: bool) -> list[dict]:
            joiner = " AND " if match_all else " OR "
            msg_conds, msg_args = [], []
            title_conds, title_args = [], []
            for t in terms:
                pat = f"%{_escape_like(t)}%"
                msg_conds.append("m.content LIKE ? ESCAPE '\\'")
                msg_args.append(pat)
                title_conds.append("c.title LIKE ? ESCAPE '\\'")
                title_args.append(pat)

            excl_sql = " AND c.id != ?" if exclude_conv_id else ""
            excl_args = [exclude_conv_id] if exclude_conv_id else []

            # 1) 命中的消息行
            m_rows = self.q(
                f"""SELECT m.conv_id, m.ord, m.role, m.content, m.created_at,
                           c.title, c.updated_at
                    FROM messages m
                    JOIN conversations c ON c.id = m.conv_id
                    WHERE COALESCE(c.ephemeral, 0) = 0
                      AND m.content != ''
                      AND m.status IN ('done', 'stopped')
                      AND ({joiner.join(msg_conds)}){excl_sql}
                    ORDER BY c.updated_at DESC, m.ord DESC
                    LIMIT 120""",
                tuple(msg_args + excl_args),
            )
            # 2) 命中的对话标题
            t_rows = self.q(
                f"""SELECT c.id AS conv_id, c.title, c.updated_at
                    FROM conversations c
                    WHERE COALESCE(c.ephemeral, 0) = 0
                      AND ({joiner.join(title_conds)}){excl_sql}
                    ORDER BY c.updated_at DESC
                    LIMIT 30""",
                tuple(title_args + excl_args),
            )

            grouped: dict[str, dict] = {}
            for r in t_rows:
                cid = r["conv_id"]
                grouped[cid] = {
                    "conv_id": cid,
                    "title": r["title"] or "新对话",
                    "updated_at": r["updated_at"] or 0,
                    "title_hit": True,
                    "hits": [],
                }
            for r in m_rows:
                cid = r["conv_id"]
                g = grouped.setdefault(cid, {
                    "conv_id": cid,
                    "title": r["title"] or "新对话",
                    "updated_at": r["updated_at"] or 0,
                    "title_hit": False,
                    "hits": [],
                })
                if len(g["hits"]) < 2:
                    g["hits"].append(r)

            items = list(grouped.values())
            items.sort(key=lambda x: (1 if x["title_hit"] else 0, len(x["hits"]), x["updated_at"]), reverse=True)
            return items[:lim]

        matches = _run_search(match_all=True)
        fallback_or = False
        if not matches and len(terms) > 1:
            matches = _run_search(match_all=False)
            fallback_or = True

        if not matches:
            return f"在当前账号的其他历史对话中，没有找到包含「{q}」的内容。"

        head = f"在历史对话中找到 {len(matches)} 个相关会话（关键词：{q}" + ("，已放宽为任一词匹配" if fallback_or else "") + "）："
        lines = [head]
        for idx, item in enumerate(matches, 1):
            cid = item["conv_id"]
            cnt_row = self.q1(
                "SELECT COUNT(*) AS n FROM messages WHERE conv_id=? AND status IN ('done','stopped') AND content!=''",
                (cid,),
            )
            msg_cnt = int(cnt_row["n"]) if cnt_row else 0
            lines.append(
                f"{idx}. 「{item['title']}」 (conv_id={cid} | 更新于 {self._fmt_ts(item['updated_at'])} | 共 {msg_cnt} 条消息)"
            )
            if item["hits"]:
                for h in item["hits"]:
                    role_lbl = {"user": "用户", "assistant": "助手", "artifact_event": "工件提交"}.get(h["role"], h["role"])
                    snip = self._snippet(h["content"], terms, max_len=160)
                    lines.append(f"   - [#{h['ord']} {role_lbl}] {snip}")
            else:
                last_m = self.q1(
                    "SELECT ord, role, content FROM messages WHERE conv_id=? AND role != 'artifact_event' AND content != '' ORDER BY ord DESC LIMIT 1",
                    (cid,),
                )
                if last_m:
                    snip = self._snippet(last_m["content"], terms, max_len=140)
                    lines.append(f"   - [标题命中 · 最新] {snip}")
        lines.append("提示：如需查看某条对话的详细上下文，请调用 read_conversation(conversation=conv_id) 工具。")
        return "\n".join(lines)

    def recent_conversations(self, limit: int = 10, exclude_conv_id: str = "") -> str:
        """按最近更新时间列出当前账号的其他历史对话。"""
        try:
            lim = max(1, min(int(limit or 10), 25))
        except (TypeError, ValueError):
            lim = 10

        if exclude_conv_id:
            rows = self.q(
                """SELECT c.id, c.title, c.model, c.updated_at,
                          (SELECT COUNT(*) FROM messages m WHERE m.conv_id=c.id AND m.status IN ('done','stopped') AND m.content!='') AS msg_count,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role='user' AND m.content!='' ORDER BY m.ord ASC LIMIT 1) AS first_user,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role!='artifact_event' AND m.content!='' ORDER BY m.ord DESC LIMIT 1) AS last_preview
                   FROM conversations c
                   WHERE COALESCE(c.ephemeral, 0) = 0 AND c.id != ?
                   ORDER BY c.updated_at DESC
                   LIMIT ?""",
                (exclude_conv_id, lim),
            )
        else:
            rows = self.q(
                """SELECT c.id, c.title, c.model, c.updated_at,
                          (SELECT COUNT(*) FROM messages m WHERE m.conv_id=c.id AND m.status IN ('done','stopped') AND m.content!='') AS msg_count,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role='user' AND m.content!='' ORDER BY m.ord ASC LIMIT 1) AS first_user,
                          (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role!='artifact_event' AND m.content!='' ORDER BY m.ord DESC LIMIT 1) AS last_preview
                   FROM conversations c
                   WHERE COALESCE(c.ephemeral, 0) = 0
                   ORDER BY c.updated_at DESC
                   LIMIT ?""",
                (lim,),
            )

        if not rows:
            return "当前账号还没有其他历史对话。"

        lines = [f"当前账号最近 {len(rows)} 条历史对话（按最近活跃排序）："]
        for idx, r in enumerate(rows, 1):
            preview_src = r.get("last_preview") or r.get("first_user") or ""
            preview = self._snippet(preview_src, [], max_len=90)
            lines.append(
                f"{idx}. 「{r['title'] or '新对话'}」 (conv_id={r['id']} | {self._fmt_ts(r['updated_at'])} | {int(r.get('msg_count') or 0)} 条消息)"
            )
            if preview:
                lines.append(f"   摘要：{preview}")
        lines.append("提示：可用 read_conversation(conversation=conv_id) 工具读取具体内容。")
        return "\n".join(lines)

    def read_conversation(self, key: str, offset: int = 0, limit: int = 12, from_end: bool = False) -> str:
        """按 conv_id 或标题分页读取当前账号某条历史对话的具体消息（含产物标题）。"""
        key = (key or "").strip()
        if not key:
            return "请提供对话的 conv_id 或标题关键词。"
        conv = self.q1("SELECT * FROM conversations WHERE id=?", (key,)) or \
            self.q1("SELECT * FROM conversations WHERE title LIKE ? ORDER BY updated_at DESC LIMIT 1", (f"%{key}%",))
        if not conv:
            return f"在当前账号中未找到 ID 或标题匹配「{key}」的对话。"

        try:
            lim = max(1, min(int(limit or 12), 30))
        except (TypeError, ValueError):
            lim = 12
        try:
            off = max(0, int(offset or 0))
        except (TypeError, ValueError):
            off = 0

        all_rows = self.q(
            """SELECT ord, role, content, artifacts_json, cards_json, created_at
               FROM messages
               WHERE conv_id=? AND status IN ('done','stopped')
                 AND (content != '' OR artifacts_json != '[]' OR cards_json != '[]')
               ORDER BY ord ASC""",
            (conv["id"],),
        )
        total = len(all_rows)
        if total == 0:
            return f"对话「{conv['title']}」(conv_id={conv['id']}) 暂无已完成的消息。"

        if from_end:
            start = max(0, total - lim)
            chunk = all_rows[start:]
        else:
            start = min(off, total)
            chunk = all_rows[start:start + lim]

        header = (
            f"对话「{conv['title']}」(conv_id={conv['id']} | 更新于 {self._fmt_ts(conv['updated_at'])} | "
            f"共 {total} 条消息，当前展示第 {start + 1}～{start + len(chunk)} 条)："
        )
        lines = [header]
        budget = 14000
        used = len(header)
        shown = 0
        for r in chunk:
            role_lbl = {"user": "用户", "assistant": "助手", "artifact_event": "工件提交"}.get(r["role"], r["role"])
            ts = self._fmt_ts(r.get("created_at"))
            body = strip_hidden(r.get("content") or "").strip()
            if len(body) > 1600:
                body = body[:1600] + "…（单条过长已截断）"
            extras = []
            for a in _loads_json(r.get("artifacts_json"), []):
                if isinstance(a, dict):
                    extras.append(f"产物:{a.get('title') or a.get('name') or a.get('id')}")
            for c in _loads_json(r.get("cards_json"), []):
                if isinstance(c, dict):
                    extras.append(f"卡片:{c.get('title') or c.get('type')}")
            extra_str = f"  [{', '.join(extras)}]" if extras else ""
            block = f"\n[#{r['ord']} {role_lbl} · {ts}]{extra_str}\n{body or '（无文本正文）'}"
            if used + len(block) > budget and shown > 0:
                lines.append("\n…（已达到单次读取字符上限，请调整 offset 继续分页读取）")
                break
            lines.append(block)
            used += len(block)
            shown += 1

        remaining = total - (start + shown)
        if remaining > 0:
            lines.append(f"\n（后面还有 {remaining} 条消息，可传 offset={start + shown} 继续读取，或传 from_end=true 直接读最后几条）")
        return "\n".join(lines)

    def describe_tasks(self, current_task=None, brief=False):
        with self.lock:
            cur_run_id = next((rid for rid, meta in self.live_runs.items() if meta.get("task_id") == current_task), None)
        rows = self.q(
            """SELECT r.id, r.status, r.model, r.created_at, r.started_at, r.finished_at,
                      r.user_text, r.progress_text, c.title
               FROM runs r LEFT JOIN conversations c ON c.id=r.conv_id
               WHERE r.status IN ('running','queued') OR r.finished_at > ?
               ORDER BY r.created_at DESC LIMIT 20""",
            (time.time() - 6 * 3600,),
        )
        if brief:
            active_rows = [r for r in rows if r["status"] in ("running", "queued") and r["id"] != cur_run_id]
            return "\n".join(
                f"- 「{r['title']}」{'在跑' if r['status'] == 'running' else '排队中'}，"
                f"已 {self._ago(r['started_at'] or r['created_at'])}：{(r['user_text'] or '')[:40]}"
                for r in active_rows
            )
        lines = []
        for r in rows:
            mark = "（就是你现在这条）" if r["id"] == cur_run_id else ""
            if r["status"] == "running":
                head = f"● 在跑 {self._ago(r['started_at'] or r['created_at'])}"
                if r.get("progress_text"):
                    head += f"（{r['progress_text']}）"
            elif r["status"] == "queued":
                head = "○ 排队中"
            else:
                head = {"done": "✓ 完成", "stopped": "■ 已停止", "error": "✗ 出错"}.get(r["status"], r["status"])
                head += f"（{self._ago(r['finished_at'])}前）"
            lines.append(f"{head} 对话「{r['title']}」{mark} 模型 {r['model']}\n  用户说：{(r['user_text'] or '')[:80]}")
        return "\n".join(lines) or "最近 6 小时没有任务。"

    def task_detail(self, key: str):
        key = key.strip()
        conv = self.q1("SELECT * FROM conversations WHERE id=?", (key,)) or \
            self.q1("SELECT * FROM conversations WHERE title LIKE ? ORDER BY updated_at DESC LIMIT 1", (f"%{key}%",))
        if not conv:
            return f"没找到标题包含“{key}”的对话。"
        run = self.q1("SELECT * FROM runs WHERE conv_id=? ORDER BY created_at DESC LIMIT 1", (conv["id"],))
        if not run:
            return f"对话「{conv['title']}」还没有任务。"
        out = [
            f"对话「{conv['title']}」最近一次任务：{run['status']}，模型 {run['model']}",
            f"用户说：{(run['user_text'] or '')[:300]}",
        ]
        if run.get("progress_text"):
            out.append(f"当前进度：{run['progress_text']}")
        msg = self.q1("SELECT content, trace_json, steps_json FROM messages WHERE id=?", (run["asst_msg_id"],))
        if msg:
            steps = _loads_json(msg.get("steps_json"), [])
            if steps:
                out.append("步骤：")
                for st in steps[-20:]:
                    out.append(f"  · {st.get('name')} {st.get('detail') or ''}".rstrip())
            if msg.get("content"):
                out.append("回答：" + msg["content"][:1500])
        if run["error"]:
            out.append("错误：" + run["error"])
        return "\n".join(out)


def get_store(user_id: str) -> UserStore:
    with _stores_lock:
        st = STORES.get(user_id)
        if st is None or not os.path.isfile(st.db_path):
            if st is not None:
                try:
                    st.db.close()
                except Exception:
                    pass
            st = UserStore(user_id)
            STORES[user_id] = st
        return st


class MultiUserInspector:
    """按 user_id 隔离的任务与历史对话只读视图，确保不同账号之间完全不可见。"""

    def describe_tasks(self, user_id: str = "admin", current_task=None, brief=False):
        return get_store(user_id).describe_tasks(current_task=current_task, brief=brief)

    def task_detail(self, user_id: str = "admin", key: str = ""):
        return get_store(user_id).task_detail(key)

    def search_conversations(self, user_id: str = "admin", query: str = "", limit: int = 8, exclude_conv_id: str = ""):
        return get_store(user_id).search_conversations(query=query, limit=limit, exclude_conv_id=exclude_conv_id)

    def recent_conversations(self, user_id: str = "admin", limit: int = 10, exclude_conv_id: str = ""):
        return get_store(user_id).recent_conversations(limit=limit, exclude_conv_id=exclude_conv_id)

    def read_conversation(self, user_id: str = "admin", conversation: str = "", offset: int = 0, limit: int = 12, from_end: bool = False):
        return get_store(user_id).read_conversation(key=conversation, offset=offset, limit=limit, from_end=from_end)

    def create_schedule(self, user_id: str = "admin", name: str = "", prompt: str = "", schedule_kind: str = "daily", time_spec: str = "", model: str = "", target_conv_id: str = ""):
        return get_store(user_id).create_schedule_text(name=name, prompt=prompt, schedule_kind=schedule_kind, time_spec=time_spec, model=model, target_conv_id=target_conv_id)

    def list_schedules(self, user_id: str = "admin"):
        return get_store(user_id).list_schedules_text()

    def delete_schedule(self, user_id: str = "admin", schedule_id: str = ""):
        return get_store(user_id).delete_schedule_text(schedule_id=schedule_id)


async def watch_active_runs():
    last_maint = time.time()
    last_sched = 0.0
    while True:
        await asyncio.sleep(WATCH_INTERVAL)
        with _stores_lock:
            stores_list = list(STORES.values())
        for st in stores_list:
            with st.lock:
                rids = list(st.live_runs.keys())
            for rid in rids:
                try:
                    st.sync_run(rid)
                except Exception:
                    log(traceback.format_exc())
        now = time.time()
        if now - last_sched >= 20:
            last_sched = now
            for u in REGISTRY.all_users():
                try:
                    get_store(u.id).fire_due_schedules()
                except Exception:
                    log(traceback.format_exc())
        if now - last_maint >= 900:
            last_maint = now
            for st in stores_list:
                try:
                    st.maintenance()
                except Exception:
                    log(traceback.format_exc())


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


# ================= HTTP =================

ID_RE = r"([A-Za-z0-9_-]{6,64})"
PUBLIC_ROUTES = [
    ("POST", re.compile(r"^/v2/auth/login$"), "auth_login"),
    ("POST", re.compile(r"^/v2/auth/register$"), "auth_register"),
    ("GET", re.compile(r"^/v2/mcp/oauth/callback$"), "mcp_oauth_callback"),
]
ROUTES = [
    ("GET", re.compile(r"^/v2/me$"), "me"),
    ("GET", re.compile(r"^/v2/notifications$"), "get_notifications"),
    ("PATCH", re.compile(r"^/v2/notifications$"), "update_notifications"),
    ("POST", re.compile(r"^/v2/notifications/test$"), "test_notification"),
    ("GET", re.compile(r"^/v2/mcp$"), "list_mcp"),
    ("POST", re.compile(r"^/v2/mcp$"), "create_mcp"),
    ("POST", re.compile(r"^/v2/mcp/import$"), "import_mcp"),
    ("POST", re.compile(r"^/v2/mcp/test$"), "test_mcp_draft"),
    ("PATCH", re.compile(rf"^/v2/mcp/{ID_RE}$"), "update_mcp"),
    ("DELETE", re.compile(rf"^/v2/mcp/{ID_RE}$"), "delete_mcp"),
    ("POST", re.compile(rf"^/v2/mcp/{ID_RE}/test$"), "test_mcp"),
    ("POST", re.compile(rf"^/v2/mcp/{ID_RE}/oauth/start$"), "mcp_oauth_start"),
    ("POST", re.compile(rf"^/v2/mcp/{ID_RE}/oauth/revoke$"), "mcp_oauth_revoke"),
    ("GET", re.compile(r"^/v2/browser/state$"), "browser_state"),
    ("GET", re.compile(r"^/v2/browser/frame$"), "browser_frame"),
    ("POST", re.compile(r"^/v2/browser/action$"), "browser_action"),
    ("POST", re.compile(r"^/v2/auth/password$"), "auth_password"),
    ("GET", re.compile(r"^/v2/models$"), "models"),
    ("POST", re.compile(r"^/v2/files$"), "upload_file"),
    ("GET", re.compile(rf"^/v2/files/{ID_RE}$"), "get_file"),
    ("GET", re.compile(r"^/v2/account-artifacts$"), "list_account_artifacts"),
    ("GET", re.compile(rf"^/v2/account-artifacts/{ID_RE}$"), "get_account_artifact"),
    ("PATCH", re.compile(rf"^/v2/account-artifacts/{ID_RE}$"), "update_account_artifact"),
    ("DELETE", re.compile(rf"^/v2/account-artifacts/{ID_RE}$"), "delete_account_artifact"),
    ("POST", re.compile(rf"^/v2/artifacts/{ID_RE}/promote$"), "promote_artifact"),
    ("POST", re.compile(rf"^/v2/artifacts/{ID_RE}/unpromote$"), "unpromote_artifact"),
    ("PATCH", re.compile(rf"^/v2/artifacts/{ID_RE}/state$"), "artifact_state"),
    ("POST", re.compile(rf"^/v2/artifacts/{ID_RE}/submit$"), "artifact_submit"),
    ("GET", re.compile(r"^/v2/conversations$"), "list"),
    ("GET", re.compile(rf"^/v2/conversations/{ID_RE}$"), "get"),
    ("PATCH", re.compile(rf"^/v2/conversations/{ID_RE}$"), "rename"),
    ("DELETE", re.compile(rf"^/v2/conversations/{ID_RE}$"), "delete"),
    ("POST", re.compile(rf"^/v2/conversations/{ID_RE}/messages$"), "send"),
    ("POST", re.compile(rf"^/v2/conversations/{ID_RE}/edit-resend$"), "edit_resend"),
    ("GET", re.compile(r"^/v2/schedules$"), "list_schedules"),
    ("POST", re.compile(r"^/v2/schedules$"), "create_schedule"),
    ("PATCH", re.compile(rf"^/v2/schedules/{ID_RE}$"), "update_schedule"),
    ("DELETE", re.compile(rf"^/v2/schedules/{ID_RE}$"), "delete_schedule"),
    ("POST", re.compile(rf"^/v2/schedules/{ID_RE}/run$"), "run_schedule"),
    ("GET", re.compile(rf"^/v2/runs/{ID_RE}$"), "get_run"),
    ("POST", re.compile(rf"^/v2/runs/{ID_RE}/stop$"), "stop"),
]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "xuyu-backend/2.7"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code, obj, extra_headers=None):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-cache")
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _err(self, code, message):
        self._send(code, {"error": {"message": message}})

    def _authenticate(self) -> UserProfile | None:
        got = self.headers.get("Authorization", "")
        if got.lower().startswith("bearer "):
            got = got[7:].strip()
        return REGISTRY.authenticate(got)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            return {}
        if n > MAX_JSON_BODY:
            raise ValueError("请求内容太大。")
        return json.loads(self.rfile.read(n) or b"{}")

    def setup(self):
        super().setup()
        try:
            self.connection.settimeout(300.0)
        except Exception:
            pass

    def _client_ip(self) -> str:
        # 优先使用 Nginx 由 $remote_addr 强制写入的 X-Real-IP，避免客户端伪造 X-Forwarded-For 绕过限流
        real_ip = (self.headers.get("X-Real-IP") or "").strip()
        if real_ip:
            return real_ip
        return self.client_address[0] if self.client_address else "unknown"

    def _handle(self, method):
        url = urlsplit(self.path)
        path = url.path
        if path == "/health":
            return self._send(200, {"ok": True, "version": "2.7", "multi_user": True})
        if path.startswith("/v1/"):
            return self._err(410, "这个版本的絮语太旧了，请在 SideStore 里更新。")
        for m, rx, name in PUBLIC_ROUTES:
            mt = rx.match(path)
            if m == method and mt:
                try:
                    return getattr(self, "r_" + name)(*mt.groups(), query=parse_qs(url.query))
                except (BrokenPipeError, ConnectionResetError):
                    return
                except ValueError as e:
                    return self._err(400, str(e) or "请求格式不对。")
                except Exception as e:
                    log(traceback.format_exc())
                    return self._err(500, f"后端出错：{type(e).__name__}")
        for m, rx, name in ROUTES:
            mt = rx.match(path)
            if m == method and mt:
                user = self._authenticate()
                if user is None:
                    return self._err(401, "登录已失效或账号已停用，请重新登录。")
                self.user = user
                self.store = get_store(user.id)
                try:
                    return getattr(self, "r_" + name)(*mt.groups(), query=parse_qs(url.query))
                except (BrokenPipeError, ConnectionResetError):
                    return
                except ValueError as e:
                    return self._err(400, str(e) or "请求格式不对。")
                except Exception as e:
                    log(traceback.format_exc())
                    return self._err(500, f"后端出错：{type(e).__name__}")
        return self._err(404, "没有这个接口。")

    def r_auth_login(self, query):
        body = self._body()
        username = str(body.get("username") or "").strip()
        password = str(body.get("password") or "")
        rkey = f"{self._client_ip()}:{username.lower()}"
        wait = LOGIN_LIMITER.check(rkey)
        if wait > 0:
            return self._err(429, f"尝试次数过多，请 {wait} 秒后再试。")
        user, err = REGISTRY.login(username, password)
        if user is None:
            LOGIN_LIMITER.record_fail(rkey)
            return self._err(401, err)
        LOGIN_LIMITER.clear(rkey)
        self._send(200, {"token": user.token, "user": user.public_dict()})

    def r_auth_register(self, query):
        body = self._body()
        rkey = f"reg:{self._client_ip()}"
        wait = LOGIN_LIMITER.check(rkey)
        if wait > 0:
            return self._err(429, f"操作过于频繁，请 {wait} 秒后再试。")
        user, err = REGISTRY.register(
            username=str(body.get("username") or ""),
            password=str(body.get("password") or ""),
            name=str(body.get("name") or ""),
            invite_code=str(body.get("invite_code") or ""),
        )
        if user is None:
            LOGIN_LIMITER.record_fail(rkey)
            return self._err(400, err)
        LOGIN_LIMITER.clear(rkey)
        get_store(user.id)
        self._send(201, {"token": user.token, "user": user.public_dict()})

    def r_auth_password(self, query):
        body = self._body()
        old_pw = str(body.get("old_password") or "")
        new_pw = str(body.get("new_password") or "")
        rotate = bool(body.get("rotate_token", False))
        user, err = REGISTRY.set_password(self.user.id, old_pw, new_pw, rotate_token=rotate)
        if user is None:
            return self._err(400, err)
        self._send(200, {"ok": True, "token": user.token, "user": user.public_dict()})

    def r_me(self, query):
        self._send(200, {"user": self.user.public_dict()})

    def r_get_notifications(self, query):
        self._send(200, {"notifications": self.store.get_notification_settings()})

    def r_update_notifications(self, query):
        code, resp = self.store.update_notification_settings(self._body(), tools_mode=self.user.tools_mode)
        self._send(code, resp)

    def r_test_notification(self, query):
        body = self._body()
        code, resp = self.store.test_notification(
            override_url=str(body.get("bark_url") or ""),
            override_group=str(body.get("bark_group") or ""),
            tools_mode=self.user.tools_mode,
        )
        self._send(code, resp)

    def r_list_mcp(self, query):
        self._send(200, {
            "data": self.store.list_mcp_servers(self.user.tools_mode),
            "allow_stdio": self.user.tools_mode == "full",
        })

    def r_create_mcp(self, query):
        code, resp = self.store.create_mcp_server(self._body(), self.user.tools_mode)
        self._send(code, resp)

    def r_update_mcp(self, mcp_id, query):
        code, resp = self.store.update_mcp_server(mcp_id, self._body(), self.user.tools_mode)
        self._send(code, resp)

    def r_delete_mcp(self, mcp_id, query):
        code, resp = self.store.delete_mcp_server(mcp_id)
        self._send(code, resp)

    def r_import_mcp(self, query):
        body = self._body()
        raw = body.get("json")
        if raw is None and isinstance(body.get("mcpServers"), dict):
            raw = json.dumps(body, ensure_ascii=False)
        code, resp = self.store.import_mcp_json(str(raw or ""), self.user.tools_mode)
        self._send(code, resp)

    def r_test_mcp(self, mcp_id, query):
        row = self.store.q1("SELECT * FROM mcp_servers WHERE id=?", (mcp_id,))
        if not row:
            return self._err(404, "没有这个 MCP 配置。")
        allow_priv = (self.user.tools_mode == "full")
        if row["transport"] == "stdio" and not allow_priv:
            return self._err(403, "当前账号为安全模式，无法运行本地 Stdio MCP。")
        cfg = _loads_json(row.get("config_json"), {})
        if row["transport"] in ("http", "sse"):
            probe_cfg = dict(cfg)
            probe_cfg["headers"] = self.store.resolve_mcp_headers(row, cfg, allow_private=allow_priv)
        else:
            probe_cfg = cfg
        fut = submit_coro(probe_mcp_server(row["transport"], probe_cfg, allow_private=allow_priv))
        ok, resp = fut.result(timeout=18)
        self._send(200 if ok else 502, resp)

    def _send_html(self, code: int, html_body: str):
        body = html_body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def r_mcp_oauth_start(self, mcp_id, query):
        body = self._body()
        default_base = os.getenv("XUYU_PUBLIC_API_BASE", "https://xuyu.laiapi.cn:8443/api").strip()
        req_base = str(body.get("public_api_base") or "").strip()
        public_base = req_base if req_base.lower().startswith(("https://", "http://")) else default_base
        code, resp = self.store.start_mcp_oauth(mcp_id, self.user.tools_mode, public_base)
        self._send(code, resp)

    def r_mcp_oauth_revoke(self, mcp_id, query):
        code, resp = self.store.revoke_mcp_oauth(mcp_id, self.user.tools_mode)
        self._send(code, resp)

    def r_mcp_oauth_callback(self, query):
        def _param(k: str) -> str:
            vals = query.get(k) or []
            return str(vals[0]).strip() if vals else ""

        err = _param("error")
        err_desc = _param("error_description")
        state = _param("state")
        code = _param("code")

        if err:
            msg = f"授权被拒绝：{err_desc or err}"
            deep = f"xuyu://mcp-oauth?status=error&message={quote(msg)}"
            return self._send_html(200, render_callback_html(False, deep, "授权未完成", msg))

        pending = consume_pending_state(state)
        if not pending:
            msg = "授权会话已过期或无效，请回到絮语重试。"
            deep = f"xuyu://mcp-oauth?status=error&message={quote(msg)}"
            return self._send_html(400, render_callback_html(False, deep, "授权已过期", msg))

        if not code:
            msg = "授权服务器未返回授权码（code）。"
            deep = f"xuyu://mcp-oauth?status=error&message={quote(msg)}"
            return self._send_html(400, render_callback_html(False, deep, "授权失败", msg))

        try:
            token_data = exchange_code_for_token(pending, code, allow_private=bool(pending.get("allow_private")))
        except ValueError as e:
            msg = str(e)
            deep = f"xuyu://mcp-oauth?status=error&mcp_id={quote(pending['mcp_id'])}&message={quote(msg)}"
            return self._send_html(502, render_callback_html(False, deep, "令牌交换失败", msg))

        st = get_store(pending["user_id"])
        ok, name = st.complete_mcp_oauth(pending["mcp_id"], token_data, pending)
        if not ok:
            msg = "对应的 MCP 配置已被删除。"
            deep = f"xuyu://mcp-oauth?status=error&message={quote(msg)}"
            return self._send_html(404, render_callback_html(False, deep, "配置不存在", msg))

        log(f"[mcp-oauth] user={pending['user_id']} mcp={name} ({pending['mcp_id']}) 授权成功")
        deep = f"xuyu://mcp-oauth?status=ok&mcp_id={quote(pending['mcp_id'])}"
        return self._send_html(200, render_callback_html(True, deep, "授权成功", f"「{name}」已连接，正在返回絮语…"))

    def r_test_mcp_draft(self, query):
        body = self._body()
        if not body.get("name"):
            body["name"] = "draft_test"
        parsed, err, code = normalize_mcp_payload(body, self.user.tools_mode)
        if err or not parsed:
            return self._err(code, err or "配置无效。")
        fut = submit_coro(probe_mcp_server(parsed["transport"], parsed["config"], allow_private=(self.user.tools_mode == "full")))
        ok, resp = fut.result(timeout=18)
        self._send(200 if ok else 502, resp)

    def r_browser_state(self, query):
        if self.user.tools_mode != "full":
            return self._err(403, "仅完整权限账号可使用云浏览器。")
        tab_id = (query.get("tab_id") or [""])[0].strip() or None
        state = submit_coro(CLOUD_BROWSER.get_state(tab_id=tab_id)).result(timeout=12)
        self._send(200 if state.get("available") else 503, state)

    def r_browser_frame(self, query):
        if self.user.tools_mode != "full":
            return self._err(403, "仅完整权限账号可使用云浏览器。")
        tab_id = (query.get("tab_id") or [""])[0].strip() or None
        raw_seq = (query.get("seq") or [""])[0].strip()
        inm = (self.headers.get("If-None-Match") or "").strip().strip('"')
        last_seq = 0
        if raw_seq.isdigit():
            last_seq = int(raw_seq)
        elif inm.startswith("cb-") and inm[3:].isdigit():
            last_seq = int(inm[3:])
        try:
            frame, meta = submit_coro(CLOUD_BROWSER.get_frame(tab_id=tab_id, last_seq=last_seq)).result(timeout=12)
        except Exception as e:
            return self._err(503, f"云浏览器画面暂不可用：{e}")
        seq = int(meta.get("seq") or 0)
        etag = f'"cb-{seq}"'
        if frame is None:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Frame-Seq", str(seq))
            self.send_header("X-Frame-Width", str(meta.get("width") or 1280))
            self.send_header("X-Frame-Height", str(meta.get("height") or 720))
            self.send_header("X-Page-URL", quote(str(meta.get("url") or ""), safe=""))
            self.send_header("X-Page-Title", quote(str(meta.get("title") or ""), safe=""))
            self.send_header("X-Tab-Id", str(meta.get("active_tab_id") or ""))
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "image/jpeg")
        self.send_header("Content-Length", str(len(frame)))
        self.send_header("ETag", etag)
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Seq", str(seq))
        self.send_header("X-Frame-Width", str(meta.get("width") or 1280))
        self.send_header("X-Frame-Height", str(meta.get("height") or 720))
        self.send_header("X-Page-URL", quote(str(meta.get("url") or ""), safe=""))
        self.send_header("X-Page-Title", quote(str(meta.get("title") or ""), safe=""))
        self.send_header("X-Tab-Id", str(meta.get("active_tab_id") or ""))
        self.end_headers()
        self.wfile.write(frame)

    def r_browser_action(self, query):
        if self.user.tools_mode != "full":
            return self._err(403, "仅完整权限账号可使用云浏览器。")
        body = self._body()
        if not isinstance(body, dict):
            return self._err(400, "请求格式不对。")
        state = submit_coro(CLOUD_BROWSER.perform_action(body)).result(timeout=12)
        self._send(200 if state.get("available") else 503, state)

    def r_models(self, query):
        out = []
        for a in AGENTS:
            out += a.model_choices(self.user.tools_mode)
        if not out:
            return self._err(502, "读不到模型列表。")
        self._send(200, {"data": out})

    def r_list_account_artifacts(self, query):
        self._send(200, {"data": self.store.list_account_artifacts()})

    def r_get_account_artifact(self, artifact_id, query):
        item = self.store.get_account_artifact(artifact_id)
        if not item:
            return self._err(404, "没有这个账号工件。")
        self._send(200, {"artifact": item})

    def r_update_account_artifact(self, artifact_id, query):
        code, resp = self.store.update_account_artifact(artifact_id, self._body())
        self._send(code, resp)

    def r_delete_account_artifact(self, artifact_id, query):
        code, resp = self.store.delete_account_artifact(artifact_id)
        self._send(code, resp)

    def r_promote_artifact(self, artifact_id, query):
        body = self._body()
        code, resp = self.store.promote_artifact(
            artifact_id,
            title=str(body.get("title") or "").strip(),
            description=str(body.get("description") or "").strip(),
            icon=str(body.get("icon") or "").strip(),
        )
        self._send(code, resp)

    def r_unpromote_artifact(self, artifact_id, query):
        code, resp = self.store.unpromote_artifact(artifact_id)
        self._send(code, resp)

    def r_artifact_state(self, artifact_id, query):
        st = self.store
        row = st.q1("SELECT * FROM artifacts WHERE id=?", (artifact_id,))
        if not row:
            return self._err(404, "没有这个交互产物。")
        if row["mode"] == "prompt" and row["status"] == "submitted":
            return self._err(409, "该表单已提交并锁定。")
        body = self._body()
        state = body.get("state")
        if not isinstance(state, dict):
            return self._err(400, "state 必须是 JSON 对象。")
        now = time.time()
        new_rev = int(row.get("state_rev") or 1) + 1
        with st.lock:
            st.db.execute(
                "UPDATE artifacts SET state_json=?, state_rev=?, updated_at=? WHERE id=?",
                (json.dumps(state, ensure_ascii=False), new_rev, now, artifact_id),
            )
        self._send(200, {
            "ok": True,
            "id": artifact_id,
            "state": state,
            "state_rev": new_rev,
            "status": row["status"],
        })

    def r_artifact_submit(self, artifact_id, query):
        st = self.store
        row = st.q1("SELECT * FROM artifacts WHERE id=?", (artifact_id,))
        if not row:
            return self._err(404, "没有这个交互产物。")
        if row["mode"] == "prompt" and row["status"] == "submitted":
            return self._err(409, "该表单已经提交过了。")
        body = self._body()
        state = body.get("state")
        if state is None:
            state = _loads_json(row.get("state_json"), {})
        if not isinstance(state, dict):
            return self._err(400, "state 必须是 JSON 对象。")
        summary = str(body.get("summary") or "").strip()

        target_conv_id = str(body.get("conv_id") or "").strip()
        if target_conv_id and not re.match(rf"^{ID_RE}$", target_conv_id):
            target_conv_id = ""
        if not target_conv_id:
            target_conv_id = (row.get("conv_id") or "").strip()
        conv = st.q1("SELECT * FROM conversations WHERE id=?", (target_conv_id,)) if target_conv_id else None
        if not conv and (row.get("scope") or "session") == "account":
            target_conv_id = target_conv_id or str(uuid.uuid4())
        model = str(body.get("model") or (conv["model"] if conv else "") or "").strip()
        if not model:
            choices: list[dict] = []
            for a in AGENTS:
                choices.extend(a.model_choices(self.user.tools_mode))
            pick = next((c for c in choices if c.get("default")), None) or (choices[0] if choices else None)
            model = pick["id"] if pick else ""
        if not model:
            return self._err(400, "未指定模型。")

        now = time.time()
        new_rev = int(row.get("state_rev") or 1) + 1
        new_status = "submitted" if row["mode"] == "prompt" else row["status"]
        # 故意保持 seen_rev < new_rev，让紧随其后的 dispatch_run 通过 artifact_updates 把最新状态静默喂给智能体
        prev_seen = min(int(row.get("seen_rev") or 1), new_rev - 1)
        with st.lock:
            st.db.execute(
                "UPDATE artifacts SET state_json=?, state_rev=?, seen_rev=?, status=?, updated_at=? WHERE id=?",
                (json.dumps(state, ensure_ascii=False), new_rev, prev_seen, new_status, now, artifact_id),
            )

        code, resp = st.create_artifact_resume(
            conv_id=target_conv_id,
            art_row=row,
            state=state,
            summary=summary,
            model=model,
            system=str(body.get("system") or ""),
            effort=str(body.get("effort") or "").strip().lower(),
            client_device=body.get("client_device") or self.headers.get("X-Client-Device") or "",
        )
        if code == 200:
            resp["artifact"] = {
                "id": artifact_id,
                "status": new_status,
                "state": state,
                "state_rev": new_rev,
            }
        self._send(code, resp)

    def r_upload_file(self, query):
        st = self.store
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            return self._err(400, "上传文件为空。")
        if n > MAX_UPLOAD_BYTES:
            return self._err(413, f"文件不能超过 {MAX_UPLOAD_BYTES // (1024 * 1024)} MB。")

        raw_name = unquote(self.headers.get("X-Filename") or "file")
        name = safe_filename(raw_name)
        mime = (self.headers.get("Content-Type") or "").split(";")[0].strip()
        if not mime or mime == "application/octet-stream":
            mime = mimetypes.guess_type(name)[0] or "application/octet-stream"

        conv_id = (self.headers.get("X-Conv-Id") or "").strip()
        if conv_id and not re.match(rf"^{ID_RE}$", conv_id):
            conv_id = ""

        fid = "f_" + uuid.uuid4().hex[:16]
        if conv_id:
            _, target_dir, _, _ = st.ensure_workspace(conv_id)
        else:
            target_dir = os.path.join(st.workspaces_root, "_staging")
            os.makedirs(target_dir, exist_ok=True)

        abs_path = os.path.join(target_dir, f"{fid}_{name}")
        h = hashlib.sha256()
        remaining = n
        written = 0
        try:
            with open(abs_path, "wb") as f:
                while remaining > 0:
                    chunk = self.rfile.read(min(65536, remaining))
                    if not chunk:
                        break
                    f.write(chunk)
                    h.update(chunk)
                    remaining -= len(chunk)
                    written += len(chunk)
        except Exception:
            if os.path.exists(abs_path):
                os.remove(abs_path)
            raise

        kind = infer_kind(mime, name)
        meta = probe_image_size(abs_path) if kind == "image" else {}
        rel_path = os.path.relpath(abs_path, st.workspaces_root)
        now = time.time()
        with st.lock:
            st.db.execute(
                "INSERT INTO files(id, conv_id, msg_id, direction, kind, name, mime, size, sha256, rel_path, meta_json, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                (fid, conv_id or None, None, "input", kind, name, mime, written, h.hexdigest(), rel_path,
                 json.dumps(meta, ensure_ascii=False), now),
            )
            row = dict(st.db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())
        self._send(201, {"file": file_dto(row)})

    def r_get_file(self, file_id, query):
        st = self.store
        row = st.q1("SELECT * FROM files WHERE id=?", (file_id,))
        if not row:
            return self._err(404, "文件不存在。")
        abs_path = st.resolve_file_path(row["rel_path"])
        if not os.path.isfile(abs_path):
            return self._err(404, "磁盘上的文件已被清理。")

        etag = f'"{row["sha256"] or row["id"]}"'
        if self.headers.get("If-None-Match") == etag:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.end_headers()
            return

        total = os.path.getsize(abs_path)
        start, end = 0, total - 1
        status = 200
        rng = self.headers.get("Range")
        if rng and rng.startswith("bytes=") and total > 0:
            spec = rng[6:].split(",")[0].strip()
            a, _, b = spec.partition("-")
            try:
                if a == "":
                    start = max(0, total - int(b))
                else:
                    start = int(a)
                    if b:
                        end = min(total - 1, int(b))
                if 0 <= start <= end < total:
                    status = 206
                else:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{total}")
                    self.end_headers()
                    return
            except ValueError:
                start, end = 0, total - 1

        length = max(0, end - start + 1) if total > 0 else 0
        self.send_response(status)
        self.send_header("Content-Type", row["mime"] or "application/octet-stream")
        self.send_header("Content-Length", str(length))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("ETag", etag)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "private, max-age=86400")
        self.send_header("Content-Disposition", f"inline; filename*=UTF-8''{quote(row['name'])}")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        self.end_headers()

        if length > 0:
            with open(abs_path, "rb") as f:
                f.seek(start)
                left = length
                while left > 0:
                    chunk = f.read(min(65536, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)

    def r_list(self, query):
        self._send(200, {"data": self.store.list_conversations()})

    def r_get(self, conv_id, query):
        out = self.store.get_conversation(conv_id)
        if not out:
            return self._err(404, "没有这个对话。")
        self._send(200, out)

    def r_rename(self, conv_id, query):
        title = str(self._body().get("title") or "").strip()[:60] or "新对话"
        self.store.x("UPDATE conversations SET title=? WHERE id=?", (title, conv_id))
        self._send(200, {"ok": True, "title": title})

    def r_delete(self, conv_id, query):
        self.store.delete_conversation(conv_id)
        self._send(200, {"ok": True})

    def r_send(self, conv_id, query):
        body = self._body()
        if not body.get("client_device"):
            hdr = self.headers.get("X-Client-Device")
            if hdr:
                body["client_device"] = hdr
        code, obj = self.store.create_message(conv_id, body)
        self._send(code, obj)

    def r_edit_resend(self, conv_id, query):
        body = self._body()
        if not body.get("client_device"):
            hdr = self.headers.get("X-Client-Device")
            if hdr:
                body["client_device"] = hdr
        code, obj = self.store.edit_and_resend(conv_id, body)
        self._send(code, obj)

    def r_list_schedules(self, query):
        self._send(200, {"data": self.store.list_schedules()})

    def r_create_schedule(self, query):
        code, obj = self.store.create_schedule(self._body())
        self._send(code, obj)

    def r_update_schedule(self, sid, query):
        code, obj = self.store.update_schedule(sid, self._body())
        self._send(code, obj)

    def r_delete_schedule(self, sid, query):
        code, obj = self.store.delete_schedule(sid)
        self._send(code, obj)

    def r_run_schedule(self, sid, query):
        code, obj = self.store.trigger_schedule(sid, manual=True)
        self._send(code, obj)

    def r_stop(self, run_id, query):
        submit_coro(self.store.request_stop(run_id))
        self._send(200, {"ok": True})

    def r_get_run(self, run_id, query):
        st = self.store
        snap, live_arts = st.sync_run(run_id)
        run = st.q1("SELECT * FROM runs WHERE id=?", (run_id,))
        if not run:
            return self._err(404, "没有这条任务。")

        if snap is not None and not snap.is_terminal:
            rev = snap.rev
            etag = f'"{snap.status}-{rev}"'
            if self.headers.get("If-None-Match") == etag:
                self.send_response(304)
                self.send_header("ETag", etag)
                self.end_headers()
                return
            t0 = snap.started_at or run.get("started_at") or run.get("created_at") or time.time()
            step_cnt = sum(1 for it in snap.trace if it.get("kind") == "step")
            merged_arts, merged_cards = st.merge_artifact_states(run["asst_msg_id"], live_arts, snap.cards)
            self._send(
                200,
                {
                    "run_id": run["id"],
                    "status": snap.status,
                    "rev": rev,
                    "progress": {
                        "label": snap.progress or ("排队中…" if snap.status == "queued" else "正在处理…"),
                        "step_count": step_cnt,
                        "elapsed_ms": max(0, int((time.time() - t0) * 1000)),
                    },
                    "trace": snap.trace,
                    "artifacts": merged_arts,
                    "cards": merged_cards,
                },
                extra_headers={"ETag": etag},
            )
            return

        rev = int(run.get("rev") or 1)
        etag = f'"{run["status"]}-{rev}"'
        if self.headers.get("If-None-Match") == etag:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.end_headers()
            return

        if run["status"] in ("running", "queued"):
            t0 = run.get("started_at") or run.get("created_at") or time.time()
            label = run.get("progress_text") or ("排队中…" if run["status"] == "queued" else "正在启动…")
            self._send(
                200,
                {
                    "run_id": run["id"],
                    "status": run["status"],
                    "rev": rev,
                    "progress": {
                        "label": label,
                        "step_count": int(run.get("step_count") or 0),
                        "elapsed_ms": max(0, int((time.time() - t0) * 1000)),
                    },
                    "trace": [],
                    "artifacts": [],
                    "cards": [],
                },
                extra_headers={"ETag": etag},
            )
            return

        msg = st.q1("SELECT * FROM messages WHERE id=?", (run["asst_msg_id"],))
        self._send(
            200,
            {
                "run_id": run["id"],
                "status": run["status"],
                "rev": rev,
                "error": run["error"],
                "message": st.message_out(msg) if msg else None,
            },
            extra_headers={"ETag": etag},
        )

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PATCH(self):
        self._handle("PATCH")

    def do_DELETE(self):
        self._handle("DELETE")


if __name__ == "__main__":
    migrate_legacy_to_admin()
    AGENTS.extend(build_agents(inspector=MultiUserInspector()))
    users = REGISTRY.all_users()
    log(f"智能体引擎 v2.7（会话/账号工件解耦 + 多账号隔离）：{'、'.join(a.id for a in AGENTS)} | 已注册账号：{len(users)} 个")
    threading.Thread(target=LOOP.run_forever, daemon=True, name="agents").start()
    submit_coro(watch_active_runs())
    for u in users:
        st = get_store(u.id)
        st.maintenance()
        st.recover_after_restart()
    httpd = ThreadingHTTPServer(LISTEN, Handler)
    httpd.daemon_threads = True
    _shutting_down = threading.Event()

    def _on_signal(signum, _frame):
        if _shutting_down.is_set():
            return
        _shutting_down.set()
        log(f"[server] 收到停机信号（{signum}），正在优雅退出…")
        threading.Thread(target=httpd.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _on_signal)
    signal.signal(signal.SIGINT, _on_signal)
    try:
        httpd.serve_forever()
    finally:
        httpd.server_close()

        async def _graceful_loop_shutdown():
            try:
                await asyncio.wait_for(CLOUD_BROWSER.close(), timeout=3.0)
            except BaseException:
                pass
            me = asyncio.current_task()
            pending = [t for t in asyncio.all_tasks() if t is not me and not t.done()]
            for t in pending:
                t.cancel()
            if pending:
                try:
                    await asyncio.wait_for(asyncio.gather(*pending, return_exceptions=True), timeout=8.0)
                except BaseException:
                    pass

        try:
            submit_coro(_graceful_loop_shutdown()).result(timeout=11)
        except Exception:
            pass
        try:
            LOOP.call_soon_threadsafe(LOOP.stop)
        except Exception:
            pass
        with _stores_lock:
            stores_snapshot = list(STORES.values())
        for st in stores_snapshot:
            try:
                with st.lock:
                    st.db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                    st.db.close()
            except Exception as e:
                log(f"[db] user={st.user_id} 退出清理提示：{e}")
        log("[server] 已优雅退出。")
