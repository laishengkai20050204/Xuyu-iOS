"""Minimalist CDP bridge connecting the in-app Cloud Browser to Chromium."""

from __future__ import annotations

import asyncio
import base64
import json
import os
import time
from typing import Any
from urllib.parse import quote

import httpx2 as httpx
import websockets

CDP_BASE = os.getenv("XUYU_CDP_URL", "http://127.0.0.1:9222").rstrip("/")
IDLE_STOP_SECONDS = 15.0
MAX_WS_SIZE = 12 * 1024 * 1024

_SPECIAL_KEYS: dict[str, tuple[str, int, str]] = {
    "Enter": ("Enter", 13, "\r"),
    "Backspace": ("Backspace", 8, ""),
    "Tab": ("Tab", 9, ""),
    "Escape": ("Escape", 27, ""),
    "ArrowUp": ("ArrowUp", 38, ""),
    "ArrowDown": ("ArrowDown", 40, ""),
    "ArrowLeft": ("ArrowLeft", 37, ""),
    "ArrowRight": ("ArrowRight", 39, ""),
}


def _normalize_url(raw: str) -> str:
    text = (raw or "").strip()
    if not text:
        return "about:blank"
    low = text.lower()
    if low.startswith(("http://", "https://", "chrome://", "about:")):
        return text
    if " " not in text and "." in text:
        return "https://" + text
    return f"https://www.google.com/search?q={quote(text, safe='')}"


class CloudBrowserManager:
    """Maintains a single lazy CDP WebSocket session shared with KasmVNC & MCP."""

    def __init__(self, cdp_base: str = CDP_BASE) -> None:
        self.cdp_base = cdp_base.rstrip("/")
        self._lock = asyncio.Lock()
        self._ws: Any = None
        self._recv_task: asyncio.Task[None] | None = None
        self._idle_task: asyncio.Task[None] | None = None
        self._next_id = 0
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}

        self._active_tab_id: str | None = None
        self._page_url: str = ""
        self._page_title: str = ""
        self._meta_refreshed_at: float = 0.0

        self._streaming: bool = False
        self._last_client_poll: float = 0.0
        self._frame_bytes: bytes | None = None
        self._frame_seq: int = 0
        self._frame_w: int = 1280
        self._frame_h: int = 720
        self._frame_event: asyncio.Event | None = None
        self._mouse_pressed: bool = False

    def _get_frame_event(self) -> asyncio.Event:
        if self._frame_event is None:
            self._frame_event = asyncio.Event()
        return self._frame_event

    async def _http_request(self, method: str, path: str, timeout: float = 5.0) -> httpx.Response:
        async with httpx.AsyncClient(timeout=timeout, trust_env=False) as client:
            return await client.request(method, f"{self.cdp_base}{path}")

    async def list_tabs(self) -> list[dict[str, str]]:
        resp = await self._http_request("GET", "/json/list", timeout=4.0)
        resp.raise_for_status()
        raw_tabs = resp.json()
        tabs: list[dict[str, str]] = []
        if not isinstance(raw_tabs, list):
            return tabs
        for item in raw_tabs:
            if not isinstance(item, dict):
                continue
            if item.get("type") != "page":
                continue
            url = str(item.get("url") or "")
            if url.startswith("chrome://omnibox-popup"):
                continue
            tid = str(item.get("id") or "").strip()
            ws_url = str(item.get("webSocketDebuggerUrl") or "").strip()
            if not tid:
                continue
            tabs.append(
                {
                    "id": tid,
                    "title": str(item.get("title") or "").strip() or url or "新标签页",
                    "url": url,
                    "ws_url": ws_url,
                }
            )
        return tabs

    def _public_tabs(self, tabs: list[dict[str, str]]) -> list[dict[str, str]]:
        return [
            {"id": t["id"], "title": t["title"], "url": t["url"]}
            for t in tabs
        ]

    async def _disconnect_unlocked(self) -> None:
        ws = self._ws
        self._ws = None
        self._streaming = False
        self._mouse_pressed = False
        recv_task = self._recv_task
        self._recv_task = None
        if recv_task and not recv_task.done():
            recv_task.cancel()
        idle_task = self._idle_task
        self._idle_task = None
        if idle_task and not idle_task.done():
            idle_task.cancel()
        for fut in list(self._pending.values()):
            if not fut.done():
                fut.set_exception(ConnectionError("CDP 连接已断开"))
        self._pending.clear()
        if ws is not None:
            try:
                await ws.close()
            except Exception:
                pass

    async def _ensure_connected_unlocked(self, tab_id: str | None = None, force: bool = False) -> list[dict[str, str]]:
        tabs = await self.list_tabs()
        if not tabs:
            resp = await self._http_request("PUT", "/json/new?about:blank", timeout=5.0)
            resp.raise_for_status()
            tabs = await self.list_tabs()
        if not tabs:
            raise RuntimeError("云浏览器当前没有可用的标签页。")

        target: dict[str, str] | None = None
        if tab_id:
            target = next((t for t in tabs if t["id"] == tab_id), None)
        if target is None and self._active_tab_id:
            target = next((t for t in tabs if t["id"] == self._active_tab_id), None)
        if target is None:
            target = tabs[0]

        ws_open = self._ws is not None and getattr(self._ws, "close_code", None) is None
        if ws_open and not force and self._active_tab_id == target["id"]:
            self._page_url = target["url"]
            self._page_title = target["title"]
            self._meta_refreshed_at = time.monotonic()
            return tabs

        await self._disconnect_unlocked()
        ws_url = target.get("ws_url") or ""
        if not ws_url:
            raise RuntimeError("无法获取浏览器标签页的调试地址。")

        # Connect directly without inheriting proxy environment variables.
        ws = await websockets.connect(
            ws_url,
            max_size=MAX_WS_SIZE,
            open_timeout=5,
            close_timeout=2,
            proxy=None,
        )
        self._ws = ws
        self._active_tab_id = target["id"]
        self._page_url = target["url"]
        self._page_title = target["title"]
        self._meta_refreshed_at = time.monotonic()
        self._frame_bytes = None
        self._streaming = False
        self._recv_task = asyncio.create_task(self._recv_loop(ws))

        try:
            await self._cdp_unlocked("Page.enable", timeout=4.0)
        except Exception:
            pass
        return tabs

    async def _recv_loop(self, ws: Any) -> None:
        try:
            async for raw in ws:
                try:
                    msg = json.loads(raw)
                except Exception:
                    continue
                if "id" in msg:
                    req_id = msg.get("id")
                    fut = self._pending.pop(req_id, None)
                    if fut and not fut.done():
                        if "error" in msg and msg["error"]:
                            err = msg["error"]
                            text = err.get("message") if isinstance(err, dict) else str(err)
                            fut.set_exception(RuntimeError(text or "CDP 指令失败"))
                        else:
                            fut.set_result(msg.get("result") or {})
                    continue

                method = msg.get("method")
                params = msg.get("params") or {}
                if method == "Page.screencastFrame":
                    b64 = params.get("data") or ""
                    session_id = params.get("sessionId")
                    meta = params.get("metadata") or {}
                    if b64:
                        try:
                            data = base64.b64decode(b64)
                            self._frame_bytes = data
                            self._frame_seq += 1
                            dw = int(meta.get("deviceWidth") or 0)
                            dh = int(meta.get("deviceHeight") or 0)
                            if dw > 0 and dh > 0:
                                self._frame_w = dw
                                self._frame_h = dh
                            self._get_frame_event().set()
                        except Exception:
                            pass
                    if session_id is not None and self._ws is ws:
                        asyncio.create_task(self._ack_frame(ws, session_id))
                elif method == "Page.frameNavigated":
                    frame = params.get("frame") or {}
                    if not frame.get("parentId"):
                        new_url = str(frame.get("url") or "")
                        if new_url:
                            self._page_url = new_url
                            self._meta_refreshed_at = 0.0
                elif method == "Page.navigatedWithinDocument":
                    new_url = str(params.get("url") or "")
                    if new_url:
                        self._page_url = new_url
                        self._meta_refreshed_at = 0.0
        except asyncio.CancelledError:
            raise
        except Exception:
            pass
        finally:
            if self._ws is ws:
                self._ws = None
                self._streaming = False
                for fut in list(self._pending.values()):
                    if not fut.done():
                        fut.set_exception(ConnectionError("CDP 连接已中断"))
                self._pending.clear()

    async def _ack_frame(self, ws: Any, session_id: int) -> None:
        if self._ws is not ws:
            return
        try:
            self._next_id += 1
            payload = {
                "id": self._next_id,
                "method": "Page.screencastFrameAck",
                "params": {"sessionId": session_id},
            }
            await ws.send(json.dumps(payload))
        except Exception:
            pass

    async def _cdp_unlocked(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        timeout: float = 8.0,
    ) -> dict[str, Any]:
        ws = self._ws
        if ws is None:
            raise ConnectionError("CDP 未连接")
        self._next_id += 1
        req_id = self._next_id
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[dict[str, Any]] = loop.create_future()
        self._pending[req_id] = fut
        payload: dict[str, Any] = {"id": req_id, "method": method}
        if params is not None:
            payload["params"] = params
        try:
            await ws.send(json.dumps(payload))
            return await asyncio.wait_for(fut, timeout=timeout)
        except Exception:
            self._pending.pop(req_id, None)
            raise

    async def _ensure_streaming_unlocked(self) -> None:
        self._last_client_poll = time.monotonic()
        if not self._streaming and self._ws is not None:
            await self._cdp_unlocked(
                "Page.startScreencast",
                {
                    "format": "jpeg",
                    "quality": 82,
                    "maxWidth": 1920,
                    "maxHeight": 2000,
                    "everyNthFrame": 1,
                },
                timeout=5.0,
            )
            self._streaming = True
        if self._idle_task is None or self._idle_task.done():
            self._idle_task = asyncio.create_task(self._idle_watch())

    async def _idle_watch(self) -> None:
        try:
            while True:
                await asyncio.sleep(3.0)
                async with self._lock:
                    if not self._streaming or self._ws is None:
                        return
                    if time.monotonic() - self._last_client_poll > IDLE_STOP_SECONDS:
                        try:
                            await self._cdp_unlocked("Page.stopScreencast", timeout=3.0)
                        except Exception:
                            pass
                        self._streaming = False
                        return
        except asyncio.CancelledError:
            raise

    async def _refresh_meta_if_needed_unlocked(self, tabs: list[dict[str, str]] | None = None) -> None:
        now = time.monotonic()
        if tabs is None and now - self._meta_refreshed_at < 0.8:
            return
        try:
            tab_list = tabs if tabs is not None else await self.list_tabs()
            cur = next((t for t in tab_list if t["id"] == self._active_tab_id), None)
            if cur:
                self._page_url = cur["url"]
                self._page_title = cur["title"]
            self._meta_refreshed_at = now
        except Exception:
            pass

    async def _capture_fallback_unlocked(self) -> None:
        metrics_w, metrics_h = self._frame_w, self._frame_h
        try:
            metrics = await self._cdp_unlocked("Page.getLayoutMetrics", timeout=4.0)
            vp = metrics.get("cssLayoutViewport") or metrics.get("layoutViewport") or {}
            mw = int(vp.get("clientWidth") or 0)
            mh = int(vp.get("clientHeight") or 0)
            if mw > 0 and mh > 0:
                metrics_w, metrics_h = mw, mh
        except Exception:
            pass
        res = await self._cdp_unlocked(
            "Page.captureScreenshot",
            {"format": "jpeg", "quality": 82},
            timeout=6.0,
        )
        b64 = res.get("data") or ""
        if b64:
            self._frame_bytes = base64.b64decode(b64)
            self._frame_seq += 1
            self._frame_w = metrics_w
            self._frame_h = metrics_h

    async def _send_key_unlocked(self, key_name: str) -> None:
        spec = _SPECIAL_KEYS.get(key_name)
        if not spec:
            return
        code, vk, text = spec
        down_params: dict[str, Any] = {
            "type": "keyDown",
            "key": key_name,
            "code": code,
            "windowsVirtualKeyCode": vk,
            "nativeVirtualKeyCode": vk,
        }
        if text:
            down_params["text"] = text
            down_params["unmodifiedText"] = text
        await self._cdp_unlocked("Input.dispatchKeyEvent", down_params, timeout=4.0)
        await self._cdp_unlocked(
            "Input.dispatchKeyEvent",
            {
                "type": "keyUp",
                "key": key_name,
                "code": code,
                "windowsVirtualKeyCode": vk,
                "nativeVirtualKeyCode": vk,
            },
            timeout=4.0,
        )

    def _meta_dict(self) -> dict[str, Any]:
        return {
            "available": True,
            "active_tab_id": self._active_tab_id or "",
            "url": self._page_url,
            "title": self._page_title,
            "width": self._frame_w,
            "height": self._frame_h,
            "seq": self._frame_seq,
        }

    async def get_state(self, tab_id: str | None = None) -> dict[str, Any]:
        try:
            async with self._lock:
                tabs = await self._ensure_connected_unlocked(tab_id=tab_id)
                out = self._meta_dict()
                out["tabs"] = self._public_tabs(tabs)
                return out
        except Exception as e:
            return {"available": False, "error": str(e) or "云浏览器暂不可用"}

    async def get_frame(
        self,
        tab_id: str | None = None,
        last_seq: int = 0,
    ) -> tuple[bytes | None, dict[str, Any]]:
        async with self._lock:
            tabs = await self._ensure_connected_unlocked(tab_id=tab_id)
            await self._refresh_meta_if_needed_unlocked(tabs)
            await self._ensure_streaming_unlocked()
            need_initial = self._frame_bytes is None
            ev = self._get_frame_event()
            if need_initial:
                ev.clear()

        if need_initial:
            try:
                await asyncio.wait_for(ev.wait(), timeout=0.35)
            except asyncio.TimeoutError:
                pass
            async with self._lock:
                if self._frame_bytes is None:
                    await self._capture_fallback_unlocked()
                meta = self._meta_dict()
                if last_seq > 0 and self._frame_seq == last_seq:
                    return None, meta
                return self._frame_bytes, meta

        async with self._lock:
            await self._refresh_meta_if_needed_unlocked()
            meta = self._meta_dict()
            if last_seq > 0 and self._frame_seq == last_seq:
                return None, meta
            return self._frame_bytes, meta

    async def perform_action(self, payload: dict[str, Any]) -> dict[str, Any]:
        action = str(payload.get("action") or "").strip().lower()
        tab_id = str(payload.get("tab_id") or "").strip() or None
        target_tab_id = str(payload.get("target_tab_id") or tab_id or "").strip() or None

        try:
            async with self._lock:
                if action == "new_tab":
                    target_url = _normalize_url(str(payload.get("url") or "about:blank"))
                    encoded = quote(target_url, safe=":/?#[]@!$&'()*+,;=")
                    resp = await self._http_request("PUT", f"/json/new?{encoded}", timeout=6.0)
                    resp.raise_for_status()
                    new_info = resp.json() if resp.content else {}
                    new_id = str(new_info.get("id") or "").strip() or None
                    await asyncio.sleep(0.1)
                    tabs = await self._ensure_connected_unlocked(tab_id=new_id, force=True)
                    await self._ensure_streaming_unlocked()
                    out = self._meta_dict()
                    out["tabs"] = self._public_tabs(tabs)
                    return out

                if action == "close_tab" and target_tab_id:
                    was_active = target_tab_id == self._active_tab_id
                    await self._http_request("GET", f"/json/close/{quote(target_tab_id, safe='')}", timeout=5.0)
                    if was_active:
                        await self._disconnect_unlocked()
                        self._active_tab_id = None
                    await asyncio.sleep(0.08)
                    tabs = await self._ensure_connected_unlocked(force=was_active)
                    await self._ensure_streaming_unlocked()
                    out = self._meta_dict()
                    out["tabs"] = self._public_tabs(tabs)
                    return out

                if action == "select_tab" and target_tab_id:
                    await self._http_request("GET", f"/json/activate/{quote(target_tab_id, safe='')}", timeout=5.0)
                    tabs = await self._ensure_connected_unlocked(tab_id=target_tab_id, force=True)
                    await self._ensure_streaming_unlocked()
                    out = self._meta_dict()
                    out["tabs"] = self._public_tabs(tabs)
                    return out

                tabs = await self._ensure_connected_unlocked(tab_id=tab_id)
                await self._ensure_streaming_unlocked()

                if action == "tap":
                    self._mouse_pressed = False
                    u = max(0.0, min(1.0, float(payload.get("u", 0.5))))
                    v = max(0.0, min(1.0, float(payload.get("v", 0.5))))
                    x = round(u * max(self._frame_w, 1), 1)
                    y = round(v * max(self._frame_h, 1), 1)
                    await self._cdp_unlocked("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": x, "y": y})
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mousePressed", "x": x, "y": y, "button": "left", "clickCount": 1},
                    )
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mouseReleased", "x": x, "y": y, "button": "left", "clickCount": 1},
                    )
                    await asyncio.sleep(0.05)

                elif action == "mouse_down":
                    u = max(0.0, min(1.0, float(payload.get("u", 0.5))))
                    v = max(0.0, min(1.0, float(payload.get("v", 0.5))))
                    x = round(u * max(self._frame_w, 1), 1)
                    y = round(v * max(self._frame_h, 1), 1)
                    await self._cdp_unlocked("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": x, "y": y})
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mousePressed", "x": x, "y": y, "button": "left", "buttons": 1, "clickCount": 1},
                    )
                    self._mouse_pressed = True
                    return {"available": True, **self._meta_dict()}

                elif action == "mouse_move":
                    u = max(0.0, min(1.0, float(payload.get("u", 0.5))))
                    v = max(0.0, min(1.0, float(payload.get("v", 0.5))))
                    x = round(u * max(self._frame_w, 1), 1)
                    y = round(v * max(self._frame_h, 1), 1)
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {
                            "type": "mouseMoved",
                            "x": x,
                            "y": y,
                            "button": "left" if self._mouse_pressed else "none",
                            "buttons": 1 if self._mouse_pressed else 0,
                        },
                    )
                    return {"available": True, **self._meta_dict()}

                elif action == "mouse_up":
                    u = max(0.0, min(1.0, float(payload.get("u", 0.5))))
                    v = max(0.0, min(1.0, float(payload.get("v", 0.5))))
                    x = round(u * max(self._frame_w, 1), 1)
                    y = round(v * max(self._frame_h, 1), 1)
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mouseMoved", "x": x, "y": y, "button": "left", "buttons": 1},
                    )
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mouseReleased", "x": x, "y": y, "button": "left", "buttons": 0, "clickCount": 1},
                    )
                    self._mouse_pressed = False
                    await asyncio.sleep(0.04)

                elif action == "drag":
                    u0 = max(0.0, min(1.0, float(payload.get("from_u", 0.5))))
                    v0 = max(0.0, min(1.0, float(payload.get("from_v", 0.5))))
                    u1 = max(0.0, min(1.0, float(payload.get("to_u", u0))))
                    v1 = max(0.0, min(1.0, float(payload.get("to_v", v0))))
                    steps = max(4, min(30, int(payload.get("steps", 12))))
                    w = max(self._frame_w, 1)
                    h = max(self._frame_h, 1)
                    x0, y0 = round(u0 * w, 1), round(v0 * h, 1)
                    x1, y1 = round(u1 * w, 1), round(v1 * h, 1)
                    await self._cdp_unlocked("Input.dispatchMouseEvent", {"type": "mouseMoved", "x": x0, "y": y0})
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mousePressed", "x": x0, "y": y0, "button": "left", "buttons": 1, "clickCount": 1},
                    )
                    for i in range(1, steps + 1):
                        t = i / steps
                        xi = round(x0 + (x1 - x0) * t, 1)
                        yi = round(y0 + (y1 - y0) * t, 1)
                        await self._cdp_unlocked(
                            "Input.dispatchMouseEvent",
                            {"type": "mouseMoved", "x": xi, "y": yi, "button": "left", "buttons": 1},
                        )
                        await asyncio.sleep(0.015)
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mouseReleased", "x": x1, "y": y1, "button": "left", "buttons": 0, "clickCount": 1},
                    )
                    self._mouse_pressed = False
                    await asyncio.sleep(0.05)

                elif action == "scroll":
                    u = max(0.0, min(1.0, float(payload.get("u", 0.5))))
                    v = max(0.0, min(1.0, float(payload.get("v", 0.5))))
                    dx = float(payload.get("delta_x", 0.0))
                    dy = float(payload.get("delta_y", 0.0))
                    x = round(u * max(self._frame_w, 1), 1)
                    y = round(v * max(self._frame_h, 1), 1)
                    await self._cdp_unlocked(
                        "Input.dispatchMouseEvent",
                        {"type": "mouseWheel", "x": x, "y": y, "deltaX": dx, "deltaY": dy},
                    )
                    return {"available": True, **self._meta_dict()}

                elif action == "text":
                    text = str(payload.get("text") or "")
                    submit = bool(payload.get("submit"))
                    if text:
                        await self._cdp_unlocked("Input.insertText", {"text": text})
                    if submit:
                        await self._send_key_unlocked("Enter")

                elif action == "key":
                    key_name = str(payload.get("key") or "")
                    if key_name not in _SPECIAL_KEYS:
                        return {"available": True, "error": f"不支持的按键：{key_name}", "tabs": self._public_tabs(tabs), **self._meta_dict()}
                    await self._send_key_unlocked(key_name)

                elif action == "navigate":
                    target_url = _normalize_url(str(payload.get("url") or ""))
                    await self._cdp_unlocked("Page.navigate", {"url": target_url}, timeout=10.0)
                    self._page_url = target_url
                    self._meta_refreshed_at = 0.0
                    await asyncio.sleep(0.15)

                elif action in ("back", "forward"):
                    hist = await self._cdp_unlocked("Page.getNavigationHistory", timeout=5.0)
                    idx = int(hist.get("currentIndex") or 0)
                    entries = hist.get("entries") or []
                    nxt = idx - 1 if action == "back" else idx + 1
                    if 0 <= nxt < len(entries):
                        entry = entries[nxt]
                        await self._cdp_unlocked(
                            "Page.navigateToHistoryEntry",
                            {"entryId": entry["id"]},
                            timeout=6.0,
                        )
                        self._page_url = str(entry.get("url") or self._page_url)
                        self._page_title = str(entry.get("title") or self._page_title)
                        self._meta_refreshed_at = 0.0

                elif action == "reload":
                    await self._cdp_unlocked("Page.reload", {"ignoreCache": False}, timeout=6.0)
                    self._meta_refreshed_at = 0.0

                else:
                    return {"available": True, "error": f"未知操作：{action}", "tabs": self._public_tabs(tabs), **self._meta_dict()}

                await self._refresh_meta_if_needed_unlocked()
                tabs = await self.list_tabs()
                out = self._meta_dict()
                out["tabs"] = self._public_tabs(tabs)
                return out
        except Exception as e:
            return {"available": False, "error": str(e) or "云浏览器操作失败"}

    async def close(self) -> None:
        async with self._lock:
            if self._streaming and self._ws is not None:
                try:
                    await self._cdp_unlocked("Page.stopScreencast", timeout=2.0)
                except Exception:
                    pass
                self._streaming = False
            await self._disconnect_unlocked()


CLOUD_BROWSER = CloudBrowserManager()
