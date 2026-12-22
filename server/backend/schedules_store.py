"""账号级定时任务与周期提醒引擎 Mixin。"""
from __future__ import annotations

import re
import time
import uuid
from datetime import datetime, timedelta

from .auth import REGISTRY
from .config import ID_RE, log
from .runtime import AGENTS, submit_coro


class SchedulesMixin:
    """定时任务 CRUD、到期扫描触发与智能体文本工具接口。"""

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
        rows = self.q(
            """SELECT s.*,
                      COALESCE((
                          SELECT r.status FROM schedule_runs sr
                          LEFT JOIN runs r ON r.id = sr.run_id
                          WHERE sr.schedule_id = s.id
                          ORDER BY sr.created_at DESC LIMIT 1
                      ), '') AS last_status
               FROM scheduled_tasks s
               ORDER BY s.enabled DESC, COALESCE(s.next_run_at, 9999999999) ASC, s.created_at DESC"""
        )
        out: list[dict] = []
        for r in rows:
            d = self._schedule_dto(r)
            d["last_status"] = str(r.get("last_status") or "")
            out.append(d)
        return out

    def list_schedule_runs(self, sid: str, limit: int = 15) -> tuple[int, dict]:
        if not self.q1("SELECT id FROM scheduled_tasks WHERE id=?", (sid,)):
            return 404, {"error": {"message": "定时任务不存在。"}}
        lim = max(1, min(int(limit or 15), 50))
        rows = self.q(
            """SELECT sr.id, sr.schedule_id, sr.conv_id, sr.run_id, sr.trigger_type, sr.created_at,
                      COALESCE(r.status, 'done') AS status,
                      COALESCE(r.error, '') AS error,
                      r.finished_at,
                      COALESCE(c.title, '') AS conv_title
               FROM schedule_runs sr
               LEFT JOIN runs r ON r.id = sr.run_id
               LEFT JOIN conversations c ON c.id = sr.conv_id
               WHERE sr.schedule_id = ?
               ORDER BY sr.created_at DESC
               LIMIT ?""",
            (sid, lim),
        )
        return 200, {
            "data": [
                {
                    "id": str(r["id"]),
                    "schedule_id": str(r["schedule_id"]),
                    "conv_id": str(r["conv_id"]),
                    "conv_title": str(r.get("conv_title") or ""),
                    "run_id": str(r["run_id"]),
                    "trigger_type": str(r.get("trigger_type") or "auto"),
                    "status": str(r.get("status") or ""),
                    "error": str(r.get("error") or ""),
                    "created_at": r.get("created_at"),
                    "finished_at": r.get("finished_at"),
                }
                for r in rows
            ]
        }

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
        with self.lock:
            self.db.execute("DELETE FROM schedule_runs WHERE schedule_id=?", (sid,))
            self.db.execute("DELETE FROM scheduled_tasks WHERE id=?", (sid,))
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

        ok_budget, budget_msg = self.check_weekly_budget()
        if not ok_budget:
            if not manual:
                self.x(
                    "UPDATE scheduled_tasks SET next_run_at=?, enabled=?, updated_at=? WHERE id=?",
                    (next_ts, new_enabled, now, sid),
                )
            return 429, {"error": {"message": budget_msg, "code": "weekly_budget_exceeded"}}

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
                self.db.execute(
                    "INSERT INTO schedule_runs(id, schedule_id, conv_id, run_id, trigger_type, created_at) VALUES(?,?,?,?,?,?)",
                    ("srun_" + uuid.uuid4().hex[:12], sid, conv_id, run_id, "manual" if manual else "auto", now),
                )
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
        self.x(
            "INSERT INTO schedule_runs(id, schedule_id, conv_id, run_id, trigger_type, created_at) VALUES(?,?,?,?,?,?)",
            ("srun_" + uuid.uuid4().hex[:12], sid, conv_id, str(resp.get("run_id") or ""), "manual" if manual else "auto", now),
        )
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
