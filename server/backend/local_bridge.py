"""本地电脑模式（Local PC Mode）反向长轮询桥接管理器。

桌面端主动长轮询本服务器（零入站端口、复用现有 HTTPS + Bearer Token），
云端智能体调用 local_* 工具时将请求入队并阻塞等待桌面端回传执行结果。
"""
from __future__ import annotations

import asyncio
import threading
import time
import uuid
from collections import deque
from dataclasses import dataclass, field
from typing import Any

ONLINE_TTL_SEC = 45.0
PRUNE_TTL_SEC = 90.0
MIN_WAIT_SEC = 1.0
MAX_WAIT_SEC = 30.0
DEFAULT_WAIT_SEC = 25.0
DEFAULT_CALL_TIMEOUT_SEC = 180.0


@dataclass
class _PendingCall:
    call_id: str
    event: threading.Event = field(default_factory=threading.Event)
    ok: bool = False
    output: str = ""
    created_at: float = field(default_factory=time.time)


@dataclass
class _BridgeSession:
    bridge_id: str
    user_id: str
    device_name: str = ""
    os: str = ""
    home_dir: str = ""
    last_seen: float = field(default_factory=time.time)
    queue: deque[dict[str, Any]] = field(default_factory=deque)
    pending: dict[str, _PendingCall] = field(default_factory=dict)


class LocalBridgeManager:
    """线程安全的 per-user 本地电脑桥接会话池。"""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._sessions: dict[str, _BridgeSession] = {}

    def _prune_unlocked(self, now: float) -> None:
        expired = [bid for bid, sess in self._sessions.items() if now - sess.last_seen > PRUNE_TTL_SEC]
        for bid in expired:
            sess = self._sessions.pop(bid, None)
            if sess is None:
                continue
            for p in sess.pending.values():
                p.ok = False
                p.output = "本地电脑连接已断开（心跳超时）。"
                p.event.set()
            sess.pending.clear()

    def _latest_online_unlocked(self, user_id: str, now: float) -> _BridgeSession | None:
        candidates = [
            s for s in self._sessions.values()
            if s.user_id == user_id and (now - s.last_seen) <= ONLINE_TTL_SEC
        ]
        if not candidates:
            return None
        candidates.sort(key=lambda s: s.last_seen, reverse=True)
        return candidates[0]

    def register(self, user_id: str, body: dict[str, Any] | None) -> dict[str, Any]:
        payload = body if isinstance(body, dict) else {}
        now = time.time()
        raw_id = str(payload.get("bridge_id") or "").strip()[:64]
        bridge_id = raw_id if raw_id else f"br_{uuid.uuid4().hex[:16]}"
        device_name = str(payload.get("device_name") or payload.get("hostname") or "").strip()[:120]
        os_name = str(payload.get("os") or "").strip()[:40]
        home_dir = str(payload.get("home_dir") or "").strip()[:400]

        with self._cond:
            self._prune_unlocked(now)
            existing = self._sessions.get(bridge_id)
            if existing is not None and existing.user_id != user_id:
                bridge_id = f"br_{uuid.uuid4().hex[:16]}"
                existing = None
            if existing is not None:
                existing.device_name = device_name or existing.device_name
                existing.os = os_name or existing.os
                existing.home_dir = home_dir or existing.home_dir
                existing.last_seen = now
                sess = existing
            else:
                sess = _BridgeSession(
                    bridge_id=bridge_id,
                    user_id=user_id,
                    device_name=device_name,
                    os=os_name,
                    home_dir=home_dir,
                    last_seen=now,
                )
                self._sessions[bridge_id] = sess
            return {
                "bridge_id": sess.bridge_id,
                "device_name": sess.device_name,
                "os": sess.os,
                "home_dir": sess.home_dir,
                "online": True,
                "server_time": now,
            }

    def status(self, user_id: str) -> dict[str, Any]:
        now = time.time()
        with self._cond:
            self._prune_unlocked(now)
            sess = self._latest_online_unlocked(user_id, now)
            if sess is None:
                return {
                    "online": False,
                    "bridge_id": "",
                    "device_name": "",
                    "os": "",
                    "home_dir": "",
                    "last_seen": 0.0,
                }
            return {
                "online": True,
                "bridge_id": sess.bridge_id,
                "device_name": sess.device_name,
                "os": sess.os,
                "home_dir": sess.home_dir,
                "last_seen": sess.last_seen,
            }

    def poll(self, user_id: str, bridge_id: str, wait_sec: float = DEFAULT_WAIT_SEC) -> tuple[int, dict[str, Any]]:
        try:
            wait = float(wait_sec)
        except (TypeError, ValueError):
            wait = DEFAULT_WAIT_SEC
        wait = max(MIN_WAIT_SEC, min(MAX_WAIT_SEC, wait))

        deadline = time.time() + wait
        with self._cond:
            now = time.time()
            self._prune_unlocked(now)
            sess = self._sessions.get(bridge_id)
            if sess is None or sess.user_id != user_id:
                return 404, {"error": {"message": "本地桥接会话不存在或已过期，请重新注册。"}}
            sess.last_seen = now

            while not sess.queue:
                remaining = deadline - time.time()
                if remaining <= 0:
                    break
                self._cond.wait(timeout=remaining)
                now = time.time()
                sess = self._sessions.get(bridge_id)
                if sess is None or sess.user_id != user_id:
                    return 404, {"error": {"message": "本地桥接会话已失效。"}}
                sess.last_seen = now

            calls: list[dict[str, Any]] = []
            while sess.queue and len(calls) < 16:
                calls.append(sess.queue.popleft())
            sess.last_seen = time.time()
            return 200, {"calls": calls, "bridge_id": bridge_id, "server_time": sess.last_seen}

    def submit_result(
        self,
        user_id: str,
        bridge_id: str,
        call_id: str,
        ok: bool,
        output: str,
    ) -> tuple[int, dict[str, Any]]:
        now = time.time()
        with self._cond:
            self._prune_unlocked(now)
            sess = self._sessions.get(bridge_id)
            if sess is None or sess.user_id != user_id:
                return 404, {"error": {"message": "本地桥接会话不存在或已过期。"}}
            sess.last_seen = now
            pending = sess.pending.pop(call_id, None)
            if pending is None:
                return 404, {"error": {"message": "调用已超时或不存在。"}}
            pending.ok = bool(ok)
            pending.output = str(output if output is not None else "")
            pending.event.set()
            return 200, {"ok": True}

    def call_tool_sync(
        self,
        user_id: str,
        tool: str,
        args: dict[str, Any] | None = None,
        *,
        default_cwd: str = "",
        timeout: float = DEFAULT_CALL_TIMEOUT_SEC,
    ) -> tuple[str, bool]:
        now = time.time()
        call_id = f"lc_{uuid.uuid4().hex[:16]}"
        pending = _PendingCall(call_id=call_id, created_at=now)

        with self._cond:
            self._prune_unlocked(now)
            sess = self._latest_online_unlocked(user_id, now)
            if sess is None:
                return (
                    "本地电脑当前未连接（桌面端未打开、已退出或网络中断）。"
                    "请先在 Windows 版絮语中保持登录并在线后再试。",
                    False,
                )
            bridge_id = sess.bridge_id
            sess.pending[call_id] = pending
            sess.queue.append({
                "call_id": call_id,
                "tool": str(tool),
                "args": dict(args or {}),
                "default_cwd": str(default_cwd or ""),
                "created_at": now,
            })
            self._cond.notify_all()

        finished = pending.event.wait(timeout=max(1.0, float(timeout)))
        if not finished:
            with self._cond:
                sess = self._sessions.get(bridge_id)
                if sess is not None:
                    sess.pending.pop(call_id, None)
            return f"本地工具 {tool} 执行超时（超过 {int(timeout)} 秒未收到桌面端回传）。", False

        return pending.output, pending.ok

    async def call_tool(
        self,
        user_id: str,
        tool: str,
        args: dict[str, Any] | None = None,
        *,
        default_cwd: str = "",
        timeout: float = DEFAULT_CALL_TIMEOUT_SEC,
    ) -> tuple[str, bool]:
        return await asyncio.to_thread(
            self.call_tool_sync,
            user_id,
            tool,
            args,
            default_cwd=default_cwd,
            timeout=timeout,
        )


LOCAL_BRIDGE = LocalBridgeManager()
