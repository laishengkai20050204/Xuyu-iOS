#!/usr/bin/env python3
"""絮语后端 v2.7：双引擎分流（Codex SDK / Claude Agent SDK）+ 会话/账号工件解耦 + 多账号物理隔离。

模块拆分（server/backend/）：
  config.py            配置常量、通用辅助与 DTO 格式化
  runtime.py           全局引擎列表 AGENTS 与异步事件循环 LOOP
  auth.py              多账号密码认证、限流、UserRegistry 热加载与迁移
  notifications.py     Bark 推送与用户通知偏好 Mixin
  mcp_store.py         自定义 MCP 校验、探测、持久化与 OAuth 桥接 Mixin
  artifacts_store.py   会话与常驻账号工件管理 Mixin
  schedules_store.py   定时任务与周期提醒 Mixin
  search_store.py      跨对话 SQLite 检索与任务只读视图 Mixin
  store.py             核心 UserStore（对话/消息/运行调度）、MultiUserInspector 与监控循环
  xuyu_backend.py      HTTP 路由 Handler 与服务启停入口
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import mimetypes
import os
import re
import signal
import sys
import threading
import time
import traceback
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlsplit

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from backend.auth import (
    LOGIN_LIMITER,
    REGISTRY,
    UserProfile,
    UserRegistry,
    migrate_legacy_to_admin,
)
from backend.config import (
    DATA_ROOT,
    ID_RE,
    LISTEN,
    MAX_JSON_BODY,
    MAX_UPLOAD_BYTES,
    USERS_DIR,
    USERS_FILE,
    _loads_json,
    _norm_client_device,
    file_dto,
    format_artifact_submission,
    infer_kind,
    log,
    probe_image_size,
    safe_filename,
)
from backend.local_bridge import LOCAL_BRIDGE
from backend.media_player import PHONE_MEDIA
from backend.mcp_store import normalize_mcp_payload, probe_mcp_server
from backend.runtime import AGENTS, LOOP, agent_for, submit_coro
from backend.store import (
    STORES,
    MultiUserInspector,
    UserStore,
    _stores_lock,
    get_store,
    watch_active_runs,
)
from cloud_browser import CLOUD_BROWSER
from engines import build_agents
from mcp_oauth import (
    consume_pending_state,
    exchange_code_for_token,
    render_callback_html,
)

# ================= HTTP =================

PUBLIC_ROUTES = [
    ("POST", re.compile(r"^/v2/auth/login$"), "auth_login"),
    ("POST", re.compile(r"^/v2/auth/register$"), "auth_register"),
    ("GET", re.compile(r"^/v2/mcp/oauth/callback$"), "mcp_oauth_callback"),
    ("GET", re.compile(rf"^/v2/media/stream/{ID_RE}$"), "media_stream"),
]
ROUTES = [
    ("GET", re.compile(r"^/v2/me$"), "me"),
    ("GET", re.compile(r"^/v2/notifications$"), "get_notifications"),
    ("PATCH", re.compile(r"^/v2/notifications$"), "update_notifications"),
    ("POST", re.compile(r"^/v2/notifications/test$"), "test_notification"),
    ("GET", re.compile(r"^/v2/memories$"), "list_memories"),
    ("POST", re.compile(r"^/v2/memories$"), "create_memory"),
    ("DELETE", re.compile(r"^/v2/memories$"), "clear_memories"),
    ("PATCH", re.compile(r"^/v2/memories/settings$"), "update_memory_settings"),
    ("POST", re.compile(r"^/v2/memories/extract$"), "extract_memories"),
    ("PATCH", re.compile(rf"^/v2/memories/{ID_RE}$"), "update_memory"),
    ("DELETE", re.compile(rf"^/v2/memories/{ID_RE}$"), "delete_memory"),
    ("GET", re.compile(r"^/v2/skills$"), "list_skills"),
    ("POST", re.compile(r"^/v2/skills$"), "save_skill"),
    ("GET", re.compile(rf"^/v2/skills/{ID_RE}$"), "get_skill"),
    ("PATCH", re.compile(rf"^/v2/skills/{ID_RE}$"), "toggle_skill"),
    ("DELETE", re.compile(rf"^/v2/skills/{ID_RE}$"), "delete_skill"),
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
    ("GET", re.compile(r"^/v2/local-bridge/status$"), "local_bridge_status"),
    ("POST", re.compile(r"^/v2/local-bridge/register$"), "local_bridge_register"),
    ("GET", re.compile(r"^/v2/local-bridge/poll$"), "local_bridge_poll"),
    ("POST", re.compile(r"^/v2/local-bridge/result$"), "local_bridge_result"),
    ("POST", re.compile(r"^/v2/auth/password$"), "auth_password"),
    ("GET", re.compile(r"^/v2/models$"), "models"),
    ("GET", re.compile(r"^/v2/usage$"), "get_usage"),
    ("PATCH", re.compile(r"^/v2/usage/budget$"), "update_usage_budget"),
    ("GET", re.compile(r"^/v2/projects$"), "list_projects"),
    ("POST", re.compile(r"^/v2/projects$"), "create_project"),
    ("GET", re.compile(rf"^/v2/projects/{ID_RE}$"), "get_project"),
    ("PATCH", re.compile(rf"^/v2/projects/{ID_RE}$"), "update_project"),
    ("DELETE", re.compile(rf"^/v2/projects/{ID_RE}$"), "delete_project"),
    ("POST", re.compile(rf"^/v2/projects/{ID_RE}/files$"), "add_project_file"),
    ("DELETE", re.compile(rf"^/v2/projects/{ID_RE}/files/{ID_RE}$"), "delete_project_file"),
    ("POST", re.compile(rf"^/v2/projects/{ID_RE}/memories$"), "add_project_memory"),
    ("POST", re.compile(rf"^/v2/projects/{ID_RE}/memories/clear$"), "clear_project_memories"),
    ("PATCH", re.compile(rf"^/v2/projects/{ID_RE}/memories/{ID_RE}$"), "update_project_memory"),
    ("DELETE", re.compile(rf"^/v2/projects/{ID_RE}/memories/{ID_RE}$"), "delete_project_memory"),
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
    ("GET", re.compile(rf"^/v2/artifacts/{ID_RE}/export$"), "artifact_export"),
    ("GET", re.compile(r"^/v2/conversations$"), "list"),
    ("GET", re.compile(r"^/v2/search$"), "search_conversations"),
    ("GET", re.compile(rf"^/v2/conversations/{ID_RE}$"), "get"),
    ("GET", re.compile(rf"^/v2/conversations/{ID_RE}/workspace-files$"), "list_workspace_files"),
    ("GET", re.compile(rf"^/v2/conversations/{ID_RE}/workspace-file$"), "get_workspace_file"),
    ("PATCH", re.compile(rf"^/v2/conversations/{ID_RE}$"), "rename"),
    ("DELETE", re.compile(rf"^/v2/conversations/{ID_RE}$"), "delete"),
    ("POST", re.compile(rf"^/v2/conversations/{ID_RE}/messages$"), "send"),
    ("POST", re.compile(rf"^/v2/conversations/{ID_RE}/edit-resend$"), "edit_resend"),
    ("GET", re.compile(r"^/v2/schedules$"), "list_schedules"),
    ("POST", re.compile(r"^/v2/schedules$"), "create_schedule"),
    ("PATCH", re.compile(rf"^/v2/schedules/{ID_RE}$"), "update_schedule"),
    ("DELETE", re.compile(rf"^/v2/schedules/{ID_RE}$"), "delete_schedule"),
    ("POST", re.compile(rf"^/v2/schedules/{ID_RE}/run$"), "run_schedule"),
    ("GET", re.compile(rf"^/v2/schedules/{ID_RE}/runs$"), "list_schedule_runs"),
    ("GET", re.compile(rf"^/v2/runs/{ID_RE}$"), "get_run"),
    ("POST", re.compile(rf"^/v2/runs/{ID_RE}/stop$"), "stop"),
    ("POST", re.compile(rf"^/v2/runs/{ID_RE}/recall$"), "recall_run"),
    ("POST", re.compile(rf"^/v2/runs/{ID_RE}/send-now$"), "send_now_run"),
    ("POST", re.compile(r"^/v2/audio/transcribe$"), "transcribe_audio"),
    ("GET", re.compile(r"^/v2/audio/voices$"), "audio_voices"),
    ("POST", re.compile(r"^/v2/audio/tts$"), "audio_tts"),
    ("GET", re.compile(rf"^/v2/runs/{ID_RE}/voice-stream$"), "run_voice_stream"),
    ("GET", re.compile(r"^/v2/media/commands$"), "media_commands"),
    ("POST", re.compile(r"^/v2/media/state$"), "media_state"),
    ("POST", re.compile(r"^/v2/media/control$"), "media_control"),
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

    def r_list_memories(self, query):
        q = (query.get("q") or [""])[0].strip()
        cat = (query.get("category") or [""])[0].strip()
        items = self.store.list_memories(query=q, category=cat)
        self._send(200, {
            "data": items,
            "settings": self.store.get_memory_settings(),
        })

    def r_list_skills(self, query):
        from engines.skills import list_skills_dto
        items = list_skills_dto(
            tools_mode=self.user.tools_mode,
            user_skills_dir=self.store.skills_root,
            include_disabled=True,
            disabled_skills=set(self.store.get_disabled_skills()),
        )
        self._send(200, {"data": items})

    def r_get_skill(self, name, query):
        from engines.skills import get_skill_detail_dto
        item = get_skill_detail_dto(
            name,
            tools_mode=self.user.tools_mode,
            user_skills_dir=self.store.skills_root,
            disabled_skills=set(self.store.get_disabled_skills()),
        )
        if item is None:
            return self._err(404, f"找不到名为「{name}」的技能。")
        self._send(200, {"skill": item})

    def r_toggle_skill(self, name, query):
        from engines.skills import get_skill_detail_dto
        body = self._body()
        enabled = bool(body.get("enabled", True))
        disabled_list = self.store.set_skill_enabled(name, enabled)
        item = get_skill_detail_dto(
            name,
            tools_mode=self.user.tools_mode,
            user_skills_dir=self.store.skills_root,
            disabled_skills=set(disabled_list),
        )
        if item is None:
            return self._err(404, f"找不到名为「{name}」的技能。")
        self._send(200, {"ok": True, "skill": item})

    def r_save_skill(self, query):
        from engines.skills import save_user_skill
        body = self._body()
        req_enabled = bool(body.get("enabled", True))
        ok, msg, dto = save_user_skill(
            self.store.skills_root,
            name=str(body.get("name") or ""),
            description=str(body.get("description") or ""),
            content=str(body.get("content") or ""),
            aliases=str(body.get("aliases") or ""),
            requires_full=bool(body.get("requires_full", False)),
            enabled=req_enabled,
        )
        if not ok:
            return self._err(400, msg)
        if dto and dto.get("name"):
            self.store.set_skill_enabled(dto["name"], req_enabled)
        self._send(200, {"ok": True, "message": msg, "skill": dto})

    def r_delete_skill(self, name, query):
        from engines.skills import delete_user_skill
        ok, msg = delete_user_skill(self.store.skills_root, name)
        if not ok:
            return self._err(404, msg)
        self.store.set_skill_enabled(name, True)
        self._send(200, {"ok": True, "message": msg})

    def r_create_memory(self, query):
        body = self._body()
        code, resp = self.store.create_or_update_memory(
            content=str(body.get("content") or ""),
            category=str(body.get("category") or "profile"),
            pinned=bool(body.get("pinned", False)),
            source="manual",
        )
        self._send(code, resp)

    def r_update_memory(self, mem_id, query):
        code, resp = self.store.patch_memory(mem_id, self._body())
        self._send(code, resp)

    def r_delete_memory(self, mem_id, query):
        code, resp = self.store.delete_memory(mem_id)
        self._send(code, resp)

    def r_clear_memories(self, query):
        code, resp = self.store.clear_memories()
        self._send(code, resp)

    def r_update_memory_settings(self, query):
        settings = self.store.update_memory_settings(self._body())
        self._send(200, {"settings": settings})

    def r_extract_memories(self, query):
        from backend.memory_extractor import extract_and_apply
        body = self._body()
        conv_id = str(body.get("conv_id") or "").strip()
        if not conv_id:
            row = self.store.q1(
                "SELECT id FROM conversations WHERE COALESCE(ephemeral, 0)=0 ORDER BY updated_at DESC LIMIT 1"
            )
            conv_id = row["id"] if row else ""
        if not conv_id:
            return self._err(404, "没有可提炼的对话。")
        res = extract_and_apply(self.store, conv_id, force=bool(body.get("force", True)))
        self._send(200 if res.get("ok") else 502, res)

    def r_transcribe_audio(self, query):
        import base64
        from backend.speech_transcriber import MAX_AUDIO_BYTES, transcribe_audio

        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            return self._err(400, "音频内容为空，请重新录音。")

        if ctype == "application/json":
            if n > MAX_JSON_BODY:
                return self._err(413, "录音文件太大，请缩短后重试。")
            try:
                body = json.loads(self.rfile.read(n) or b"{}")
            except ValueError:
                return self._err(400, "JSON 格式无效。")
            if not isinstance(body, dict):
                return self._err(400, "请求体必须是 JSON 对象。")
            raw_b64 = str(body.get("audio_b64") or "").strip()
            if not raw_b64:
                return self._err(400, "缺少音频数据。")
            try:
                audio_bytes = base64.b64decode(raw_b64)
            except Exception:
                return self._err(400, "音频编码无效。")
            if len(audio_bytes) > MAX_AUDIO_BYTES:
                return self._err(413, "录音文件太大，请控制在 6 分钟以内。")
            mime = str(body.get("mime") or "audio/wav")
            hint = str(body.get("hint") or "")
        else:
            if n > MAX_AUDIO_BYTES:
                return self._err(413, "录音文件太大，请控制在 6 分钟以内。")
            audio_bytes = self.rfile.read(n)
            mime = ctype or "audio/wav"
            hint = unquote(self.headers.get("X-Speech-Hint") or "").strip()

        try:
            res = transcribe_audio(self.store, audio_bytes, mime=mime, hint=hint)
        except RuntimeError as e:
            return self._err(502, str(e))
        self._send(200, res)

    def r_audio_voices(self, query):
        from backend.tts_engine import get_voices_payload
        self._send(200, get_voices_payload())

    def r_audio_tts(self, query):
        from backend.tts_engine import synthesize_once
        body = self._body()
        if not isinstance(body, dict):
            return self._err(400, "请求体必须是 JSON 对象。")
        text = str(body.get("text") or "").strip()
        if not text:
            return self._err(400, "待合成的文本为空。")
        voice = str(body.get("voice") or "").strip()
        fmt = str(body.get("format") or "mp3").strip().lower()
        if fmt not in ("mp3", "pcm", "wav"):
            fmt = "mp3"
        try:
            rate = float(body.get("rate") if body.get("rate") is not None else 1.0)
        except (TypeError, ValueError):
            rate = 1.0
        try:
            sample_rate = int(body.get("sample_rate") or 24000)
        except (TypeError, ValueError):
            sample_rate = 24000
        try:
            audio = submit_coro(
                synthesize_once(text, voice=voice, rate=rate, fmt=fmt, sample_rate=sample_rate)
            ).result(timeout=35)
        except ValueError as e:
            return self._err(400, str(e))
        except Exception as e:
            log(f"[tts] synthesize_once error: {type(e).__name__}: {e}")
            return self._err(502, str(e) or "语音合成失败。")
        mime = {"mp3": "audio/mpeg", "pcm": "audio/pcm", "wav": "audio/wav"}.get(fmt, "audio/mpeg")
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(audio)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(audio)

    def r_run_voice_stream(self, run_id, query):
        import queue as py_queue
        from backend.tts_engine import stream_run_voice

        run = self.store.q1("SELECT id FROM runs WHERE id=?", (run_id,))
        if not run:
            return self._err(404, "没有这条任务。")

        voice = (query.get("voice") or [""])[0].strip()
        try:
            rate = float((query.get("rate") or ["1.0"])[0] or 1.0)
        except (TypeError, ValueError):
            rate = 1.0
        try:
            sample_rate = int((query.get("sample_rate") or ["24000"])[0] or 24000)
        except (TypeError, ValueError):
            sample_rate = 24000

        self.close_connection = True
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache, no-transform")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Connection", "close")
        self.end_headers()

        out_q: py_queue.Queue = py_queue.Queue(maxsize=64)
        cancel_ev = threading.Event()
        sentinel = object()
        store_ref = self.store

        async def _pump():
            try:
                async for ev_name, payload in stream_run_voice(
                    store_ref,
                    run_id,
                    voice=voice,
                    rate=rate,
                    sample_rate=sample_rate,
                    cancel_event=cancel_ev,
                ):
                    if cancel_ev.is_set():
                        break
                    item = (ev_name, payload)
                    while not cancel_ev.is_set():
                        try:
                            out_q.put_nowait(item)
                            break
                        except py_queue.Full:
                            await asyncio.sleep(0.02)
            except Exception as e:
                log(f"[tts] stream_run_voice error: {type(e).__name__}: {e}")
                try:
                    out_q.put_nowait(("error", {"message": f"语音流异常：{type(e).__name__}: {e}"}))
                except py_queue.Full:
                    pass
            finally:
                while not cancel_ev.is_set():
                    try:
                        out_q.put_nowait(sentinel)
                        break
                    except py_queue.Full:
                        await asyncio.sleep(0.02)

        fut = submit_coro(_pump())
        try:
            while True:
                try:
                    item = out_q.get(timeout=15.0)
                except py_queue.Empty:
                    self.wfile.write(b": ping\n\n")
                    self.wfile.flush()
                    continue
                if item is sentinel:
                    break
                ev_name, payload = item
                frame = f"event: {ev_name}\ndata: {json.dumps(payload, ensure_ascii=False)}\n\n".encode("utf-8")
                self.wfile.write(frame)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            cancel_ev.set()
        finally:
            cancel_ev.set()
            try:
                fut.cancel()
            except Exception:
                pass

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

    def r_local_bridge_status(self, query):
        if self.user.tools_mode != "full":
            return self._err(403, "仅完整权限账号可使用本地电脑模式。")
        self._send(200, LOCAL_BRIDGE.status(self.user.id))

    def r_local_bridge_register(self, query):
        if self.user.tools_mode != "full":
            return self._err(403, "仅完整权限账号可使用本地电脑模式。")
        body = self._body()
        if not isinstance(body, dict):
            return self._err(400, "请求格式不对。")
        self._send(200, LOCAL_BRIDGE.register(self.user.id, body))

    def r_local_bridge_poll(self, query):
        if self.user.tools_mode != "full":
            return self._err(403, "仅完整权限账号可使用本地电脑模式。")
        bridge_id = (query.get("bridge_id") or [""])[0].strip()
        if not bridge_id:
            return self._err(400, "缺少 bridge_id。")
        raw_wait = (query.get("wait") or ["25"])[0]
        try:
            wait_sec = float(raw_wait)
        except ValueError:
            wait_sec = 25.0
        code, resp = LOCAL_BRIDGE.poll(self.user.id, bridge_id, wait_sec=wait_sec)
        self._send(code, resp)

    def r_local_bridge_result(self, query):
        if self.user.tools_mode != "full":
            return self._err(403, "仅完整权限账号可使用本地电脑模式。")
        body = self._body()
        if not isinstance(body, dict):
            return self._err(400, "请求格式不对。")
        bridge_id = str(body.get("bridge_id") or "").strip()
        call_id = str(body.get("call_id") or "").strip()
        if not bridge_id or not call_id:
            return self._err(400, "缺少 bridge_id 或 call_id。")
        ok = bool(body.get("ok", False))
        output = str(body.get("output") if body.get("output") is not None else "")
        code, resp = LOCAL_BRIDGE.submit_result(self.user.id, bridge_id, call_id, ok, output)
        self._send(code, resp)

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

        ok_budget, budget_msg = st.check_weekly_budget()
        if not ok_budget:
            return self._send(429, {"error": {"message": budget_msg, "code": "weekly_budget_exceeded"}})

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
                    chunk = self.rfile.read(min(524288, remaining))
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

    def r_artifact_export(self, artifact_id, query):
        from urllib.parse import quote
        from engines.live_doc import compose_effective_markdown, export_live_doc

        st = self.store
        row = st.q1("SELECT * FROM artifacts WHERE id=?", (artifact_id,))
        if not row or row.get("kind") != "doc":
            return self._err(404, "找不到对应的活文档。")
        fmt = ((query.get("format") or ["docx"])[0] or "docx").strip().lower()
        spec = _loads_json(row.get("spec_json"), {})
        state = _loads_json(row.get("state_json"), {})
        title = row.get("title") or "未命名文档"
        md = compose_effective_markdown(spec, state, title=title)
        try:
            data, mime, filename = export_live_doc(title, md, fmt=fmt)
        except ValueError as ve:
            return self._err(400, str(ve))
        except Exception as e:
            log(f"[export] artifact={artifact_id} fmt={fmt} err={e}")
            return self._err(500, f"导出失败：{e}")

        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Content-Disposition", f"attachment; filename*=UTF-8''{quote(filename)}")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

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
                    chunk = f.read(min(524288, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)

    def r_media_stream(self, track_id, query):
        exp_raw = (query.get("exp") or [""])[0].strip()
        sig = (query.get("sig") or [""])[0].strip()
        if not PHONE_MEDIA.verify_stream_sig(track_id, exp_raw, sig):
            return self._err(403, "音频签名无效或已过期。")
        abs_path, mime = PHONE_MEDIA.get_track_file(track_id)
        if not abs_path or not os.path.isfile(abs_path):
            return self._err(404, "音频缓存已过期。")

        total = os.path.getsize(abs_path)
        start, end = 0, max(0, total - 1)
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
        self.send_header("Content-Type", mime or "audio/mpeg")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "private, max-age=3600")
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
        self.end_headers()
        if length <= 0:
            return
        try:
            with open(abs_path, "rb") as f:
                f.seek(start)
                left = length
                while left > 0:
                    chunk = f.read(min(65536, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def r_media_commands(self, query):
        try:
            after = int((query.get("after") or ["0"])[0] or 0)
        except (TypeError, ValueError):
            after = 0
        seq, cmds = PHONE_MEDIA.get_commands_after(self.user.id, after)
        self._send(200, {"seq": seq, "commands": cmds})

    def r_media_state(self, query):
        body = self._body()
        st = PHONE_MEDIA.update_client_state(self.user.id, body if isinstance(body, dict) else {})
        self._send(200, {"ok": True, "state": st})

    def r_media_control(self, query):
        body = self._body()
        action = str((body or {}).get("action") or "").strip().lower()
        if action in ("play", "enqueue"):
            q = str((body or {}).get("query") or "").strip()
            ok, msg, track = PHONE_MEDIA.play_music(self.user.id, q, mode=action)
            return self._send(200 if ok else 400, {"ok": ok, "message": msg, "track": track})
        raw_val = (body or {}).get("value")
        val = float(raw_val) if isinstance(raw_val, (int, float)) else None
        ok, msg = PHONE_MEDIA.control_music(self.user.id, action, value=val)
        self._send(200 if ok else 400, {"ok": ok, "message": msg})

    def r_list(self, query):
        etag = self.store.conversations_etag()
        inm = (self.headers.get("If-None-Match") or "").strip()
        if etag and inm == etag:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.send_header("Cache-Control", "no-cache")
            self.end_headers()
            return
        self._send(200, {"data": self.store.list_conversations()}, extra_headers={"ETag": etag})

    def r_search_conversations(self, query):
        q = (query.get("q") or [""])[0].strip()
        try:
            lim = int((query.get("limit") or ["20"])[0] or 20)
        except ValueError:
            lim = 20
        self._send(200, {"query": q, "data": self.store.search_conversations_json(q, limit=lim)})

    def r_list_workspace_files(self, conv_id, query):
        self._send(200, {"data": self.store.list_workspace_files(conv_id)})

    def r_get_workspace_file(self, conv_id, query):
        rel = (query.get("path") or [""])[0]
        resolved = self.store.resolve_workspace_file(conv_id, rel)
        if not resolved:
            return self._err(404, "文件不存在或路径无效。")
        abs_path, fname, mime = resolved
        total = os.path.getsize(abs_path)
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(total))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "private, max-age=30")
        self.send_header("Content-Disposition", f"inline; filename*=UTF-8''{quote(fname)}")
        self.end_headers()
        if total > 0:
            with open(abs_path, "rb") as f:
                while True:
                    chunk = f.read(524288)
                    if not chunk:
                        break
                    self.wfile.write(chunk)

    def r_list_schedule_runs(self, schedule_id, query):
        try:
            lim = int((query.get("limit") or ["15"])[0] or 15)
        except ValueError:
            lim = 15
        code, resp = self.store.list_schedule_runs(schedule_id, limit=lim)
        self._send(code, resp)

    def r_get(self, conv_id, query):
        out = self.store.get_conversation(conv_id)
        if not out:
            return self._err(404, "没有这个对话。")
        self._send(200, out)

    def r_rename(self, conv_id, query):
        body = self._body()
        row = self.store.q1(
            "SELECT title, COALESCE(pinned, 0) AS pinned, COALESCE(title_source, 'default') AS title_source, COALESCE(project_id, '') AS project_id FROM conversations WHERE id=?",
            (conv_id,),
        )
        if not row:
            return self._err(404, "没有这个对话。")
        title = str(row.get("title") or "新对话")
        title_source = str(row.get("title_source") or "default")
        pinned = int(bool(row.get("pinned")))
        project_id = str(row.get("project_id") or "")
        if "title" in body and body.get("title") is not None:
            title = str(body.get("title") or "").strip()[:60] or "新对话"
            title_source = "manual"
        if "pinned" in body and body.get("pinned") is not None:
            pinned = 1 if body.get("pinned") else 0
        if "project_id" in body:
            raw_pid = str(body.get("project_id") or "").strip()
            if raw_pid:
                if not self.store.q1("SELECT id FROM projects WHERE id=?", (raw_pid,)):
                    return self._err(404, "目标项目不存在。")
                project_id = raw_pid
                self.store.x("UPDATE projects SET updated_at=? WHERE id=?", (time.time(), raw_pid))
            else:
                project_id = ""
        self.store.x(
            "UPDATE conversations SET title=?, title_source=?, pinned=?, project_id=? WHERE id=?",
            (title, title_source, pinned, project_id, conv_id),
        )
        self._send(200, {"ok": True, "title": title, "pinned": bool(pinned), "project_id": project_id})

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

    def r_get_usage(self, query):
        try:
            days = int((query.get("days") or ["30"])[0] or 30)
        except ValueError:
            days = 30
        self._send(200, self.store.get_usage_summary(days=days))

    def r_update_usage_budget(self, query):
        if self.user.role != "admin":
            return self._err(403, "仅管理员可修改每周额度上限与计费分组。")
        code, obj = self.store.update_usage_budget(self._body())
        self._send(code, obj)

    def r_list_projects(self, query):
        self._send(200, {"data": self.store.list_projects()})

    def r_create_project(self, query):
        code, obj = self.store.create_project(self._body())
        self._send(code, obj)

    def r_get_project(self, pid, query):
        obj = self.store.get_project(pid)
        if not obj:
            return self._err(404, "项目不存在。")
        self._send(200, obj)

    def r_update_project(self, pid, query):
        code, obj = self.store.update_project(pid, self._body())
        self._send(code, obj)

    def r_delete_project(self, pid, query):
        code, obj = self.store.delete_project(pid)
        self._send(code, obj)

    def r_add_project_file(self, pid, query):
        code, obj = self.store.add_project_file(pid, self._body())
        self._send(code, obj)

    def r_delete_project_file(self, pid, fid, query):
        code, obj = self.store.delete_project_file(pid, fid)
        self._send(code, obj)

    def r_add_project_memory(self, pid, query):
        body = self._body()
        code, obj = self.store.create_or_update_project_memory(
            pid,
            content=str(body.get("content") or ""),
            pinned=body.get("pinned") if "pinned" in body else None,
            source="manual",
        )
        self._send(code, obj)

    def r_update_project_memory(self, pid, mid, query):
        code, obj = self.store.update_project_memory(pid, mid, self._body())
        self._send(code, obj)

    def r_delete_project_memory(self, pid, mid, query):
        code, obj = self.store.delete_project_memory(pid, mid)
        self._send(code, obj)

    def r_clear_project_memories(self, pid, query):
        code, obj = self.store.clear_project_memories(pid)
        self._send(code, obj)

    def r_stop(self, run_id, query):
        submit_coro(self.store.request_stop(run_id))
        self._send(200, {"ok": True})

    def r_recall_run(self, run_id, query):
        code, obj = self.store.recall_queued_run(run_id)
        self._send(code, obj)

    def r_send_now_run(self, run_id, query):
        code, obj = submit_coro(self.store.send_queued_now(run_id)).result(timeout=18)
        self._send(code, obj)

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
    try:
        from backend.voice_ws import start_voice_ws_server
        submit_coro(start_voice_ws_server(get_store))
    except Exception as e:
        log(f"[voice-ws] 启动失败：{type(e).__name__}: {e}")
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
            try:
                from backend.voice_ws import stop_voice_ws_server
                await asyncio.wait_for(stop_voice_ws_server(), timeout=3.0)
            except BaseException:
                pass
            try:
                from backend.run_engine import VOICE_FAST_ENGINE
                if VOICE_FAST_ENGINE is not None:
                    await asyncio.wait_for(VOICE_FAST_ENGINE.close(), timeout=2.0)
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
