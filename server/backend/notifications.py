"""Bark 后台任务完成推送与用户级通知偏好 Mixin。"""
from __future__ import annotations

import json
import os
import re
import shutil
import threading
import time
import urllib.error
import urllib.request
from urllib.parse import urlsplit

from engines._common import safe_urlopen, validate_url_target

from .auth import REGISTRY
from .config import BARK_ICON_URL, log, strip_hidden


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



class NotificationsMixin:
    """用户级通知偏好（Bark 后台推送，按账号严格隔离）。"""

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

    def check_disk_alert(
        self,
        path: str = "/",
        threshold_pct: int | None = None,
        cooldown_sec: float = 43200.0,
    ) -> tuple[bool, str]:
        """检查磁盘使用率，超过阈值且开启 Bark 通知时推送告警（带 12 小时冷却）。"""
        usage = shutil.disk_usage(path)
        if usage.total <= 0:
            return False, "invalid_disk"
        used_pct = int(round((usage.used / usage.total) * 100))
        limit = int(os.getenv("XUYU_DISK_ALERT_PCT", "85")) if threshold_pct is None else int(threshold_pct)
        if used_pct < limit:
            return False, f"ok ({used_pct}% < {limit}%)"

        cfg = self.get_notification_settings()
        if not cfg.get("bark_enabled") or not cfg.get("bark_url"):
            return False, "bark_disabled"

        now = time.time()
        try:
            last_sent = float(self._get_pref("sys.disk_alert_at", "0") or 0)
        except ValueError:
            last_sent = 0.0
        if cooldown_sec > 0 and now - last_sent < cooldown_sec:
            return False, "cooldown"

        free_gb = usage.free / (1024 ** 3)
        total_gb = usage.total / (1024 ** 3)
        prof = REGISTRY.get(self.user_id)
        allow_priv = bool(prof and prof.tools_mode == "full")
        ok, msg = send_bark_push(
            cfg["bark_url"],
            "服务器磁盘空间告警",
            f"根分区已使用 {used_pct}%（剩余 {free_gb:.1f} GB / 总计 {total_gb:.1f} GB），建议清理旧缓存或备份。",
            group=cfg.get("bark_group") or "絮语",
            allow_private=allow_priv,
        )
        if ok:
            self._set_pref("sys.disk_alert_at", str(now))
            log(f"[disk] 磁盘告警已推送：{used_pct}%（剩余 {free_gb:.1f} GB）")
            return True, f"alerted ({used_pct}%)"
        log(f"[disk] 磁盘告警推送失败：{msg}")
        return False, msg
