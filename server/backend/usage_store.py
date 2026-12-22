"""API 调用消耗与费用账本 Mixin。"""
from __future__ import annotations

import datetime
import os
import time
import uuid

from .config import _loads_json
from .pricing import (
    enrich_stats_with_cost,
    estimate_cost_usd,
    get_usd_to_cny,
    is_modelflare_upstream,
    lookup_group_ratio,
    normalize_model_name,
)

_USAGE_PRICING_VERSION = "modelflare-v2"
_DEFAULT_WEEKLY_LIMIT_USD = 5.0


def _current_week_bounds(now_dt: datetime.datetime | None = None) -> tuple[float, float]:
    """返回当前自然周（周一 00:00:00 至下周一 00:00:00，本地时区）时间戳区间。"""
    dt = now_dt or datetime.datetime.now()
    monday = datetime.datetime(dt.year, dt.month, dt.day) - datetime.timedelta(days=dt.weekday())
    next_monday = monday + datetime.timedelta(days=7)
    return monday.timestamp(), next_monday.timestamp()

SOURCE_LABELS: dict[str, str] = {
    "chat": "主对话",
    "side_chat": "临时对话",
    "schedule": "定时任务",
    "memory": "长期记忆",
    "title": "生成标题",
    "stt": "语音转写",
}


class UsageMixin:
    def _init_usage_schema(self):
        with self.lock:
            self.db.execute(
                """CREATE TABLE IF NOT EXISTS api_usage(
                    id TEXT PRIMARY KEY,
                    source TEXT NOT NULL,
                    conv_id TEXT DEFAULT '',
                    run_id TEXT DEFAULT '',
                    msg_id TEXT DEFAULT '',
                    model TEXT DEFAULT '',
                    input_tokens INTEGER NOT NULL DEFAULT 0,
                    cached_input_tokens INTEGER NOT NULL DEFAULT 0,
                    output_tokens INTEGER NOT NULL DEFAULT 0,
                    cost_usd REAL NOT NULL DEFAULT 0.0,
                    estimated INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL
                )"""
            )
            self.db.execute("CREATE INDEX IF NOT EXISTS idx_api_usage_created ON api_usage(created_at DESC)")
            self.db.execute("CREATE INDEX IF NOT EXISTS idx_api_usage_msg ON api_usage(msg_id)")
            self._backfill_api_usage_locked()
            self._reprice_api_usage_locked()

    def get_modelflare_group(self) -> str:
        """读取账号级 Modelflare 分组倍率覆盖（回退至环境变量 XUYU_MODELFLARE_GROUP）。"""
        row = self.q1("SELECT value FROM user_prefs WHERE key='modelflare_group'")
        val = str(row["value"]).strip() if row and row.get("value") is not None else ""
        return val or (os.getenv("XUYU_MODELFLARE_GROUP") or "").strip()

    def set_modelflare_group(self, groups: str) -> None:
        """设置账号级 Modelflare 分组倍率并立即重算历史含 token 记录。"""
        val = (groups or "").strip().lower()
        with self.lock:
            self.db.execute(
                "INSERT OR REPLACE INTO user_prefs(key, value, updated_at) VALUES('modelflare_group', ?, ?)",
                (val, time.time()),
            )
            self._reprice_api_usage_locked(force=True)

    def _reprice_api_usage_locked(self, force: bool = False):
        """按 Modelflare v2 定价（含分组倍率与长上下文阶梯）重算历史记录，并清理旧版无 token 的虚高官方原价行。"""
        row = self.db.execute("SELECT value FROM user_prefs WHERE key='usage_pricing_ver'").fetchone()
        if not force and row and str(row["value"]) == _USAGE_PRICING_VERSION:
            return
        if is_modelflare_upstream():
            self.db.execute(
                "DELETE FROM api_usage WHERE estimated=0 AND input_tokens=0 AND output_tokens=0"
            )
        group_override = self.get_modelflare_group()
        rows = self.db.execute(
            """SELECT u.id, u.model, u.input_tokens, u.cached_input_tokens, u.output_tokens, m.stats_json
               FROM api_usage u
               LEFT JOIN messages m ON m.id = u.msg_id
               WHERE u.input_tokens > 0 OR u.output_tokens > 0"""
        ).fetchall()
        for r in rows:
            stats = _loads_json(r["stats_json"], {}) if r["stats_json"] else {}
            if not isinstance(stats, dict):
                stats = {}
            base_cost = float(stats.get("base_cost_usd") or 0.0)
            in_tok = int(r["input_tokens"] or 0)
            cached_tok = int(r["cached_input_tokens"] or 0)
            out_tok = int(r["output_tokens"] or 0)
            turns = max(1, int(stats.get("turns") or 1))
            if base_cost > 0.0:
                _, ratio = lookup_group_ratio(str(r["model"] or ""), group_override=group_override)
                new_cost = round(base_cost * ratio, 6)
            else:
                new_cost = estimate_cost_usd(
                    str(r["model"] or ""),
                    input_tokens=in_tok,
                    cached_input_tokens=cached_tok,
                    output_tokens=out_tok,
                    cached_included_in_input=True,
                    context_tokens=in_tok // turns,
                    group_override=group_override,
                )
            if new_cost > 0.0:
                self.db.execute(
                    "UPDATE api_usage SET cost_usd=?, estimated=1 WHERE id=?",
                    (new_cost, r["id"]),
                )
        self.db.execute(
            "INSERT OR REPLACE INTO user_prefs(key, value, updated_at) VALUES('usage_pricing_ver', ?, ?)",
            (_USAGE_PRICING_VERSION, time.time()),
        )

    def _backfill_api_usage_locked(self):
        """幂等补齐历史消息中已有的 stats_json 用量与费用记录。"""
        group_override = self.get_modelflare_group()
        mf_mode = is_modelflare_upstream()
        rows = self.db.execute(
            """SELECT m.id AS msg_id, m.conv_id, m.run_id, m.model, m.stats_json, m.created_at,
                      COALESCE(c.ephemeral, 0) AS ephemeral,
                      COALESCE(r.is_scheduled, 0) AS is_scheduled
               FROM messages m
               LEFT JOIN conversations c ON c.id = m.conv_id
               LEFT JOIN runs r ON r.id = m.run_id
               WHERE m.role = 'assistant'
                 AND m.stats_json IS NOT NULL
                 AND m.stats_json != ''
                 AND m.stats_json != '{}'
                 AND NOT EXISTS (SELECT 1 FROM api_usage u WHERE u.msg_id = m.id)"""
        ).fetchall()
        for row in rows:
            stats = _loads_json(row["stats_json"], {})
            if not isinstance(stats, dict) or not stats:
                continue
            enriched = enrich_stats_with_cost(
                stats,
                fallback_model=str(row["model"] or ""),
                group_override=group_override,
            )
            if not enriched:
                continue
            in_tok = max(0, int(enriched.get("input_tokens") or 0))
            cached_tok = max(0, int(enriched.get("cached_input_tokens") or 0))
            out_tok = max(0, int(enriched.get("output_tokens") or 0))
            cost_usd = max(0.0, float(enriched.get("cost_usd") or 0.0))
            if mf_mode and in_tok <= 0 and out_tok <= 0:
                continue
            if cost_usd <= 0.0 and in_tok <= 0 and out_tok <= 0:
                continue
            source = "schedule" if row["is_scheduled"] else ("side_chat" if row["ephemeral"] else "chat")
            model_norm = normalize_model_name(str(enriched.get("model") or row["model"] or ""))
            estimated = 1 if enriched.get("cost_estimated") else 0
            self.db.execute(
                """INSERT OR IGNORE INTO api_usage(
                    id, source, conv_id, run_id, msg_id, model,
                    input_tokens, cached_input_tokens, output_tokens,
                    cost_usd, estimated, created_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    "usg_" + uuid.uuid4().hex[:14],
                    source,
                    str(row["conv_id"] or ""),
                    str(row["run_id"] or ""),
                    str(row["msg_id"] or ""),
                    model_norm,
                    in_tok,
                    cached_tok,
                    out_tok,
                    round(cost_usd, 6),
                    estimated,
                    float(row["created_at"] or time.time()),
                ),
            )

    def record_api_usage(
        self,
        *,
        source: str,
        model: str,
        input_tokens: int = 0,
        cached_input_tokens: int = 0,
        output_tokens: int = 0,
        cost_usd: float = 0.0,
        estimated: bool = False,
        conv_id: str = "",
        run_id: str = "",
        msg_id: str = "",
        created_at: float | None = None,
    ) -> None:
        in_tok = max(0, int(input_tokens or 0))
        cached_tok = max(0, int(cached_input_tokens or 0))
        out_tok = max(0, int(output_tokens or 0))
        cost = round(max(0.0, float(cost_usd or 0.0)), 6)
        if cost <= 0.0 and in_tok <= 0 and out_tok <= 0:
            return
        src = source if source in SOURCE_LABELS else "chat"
        model_norm = normalize_model_name(model)
        ts = float(created_at if created_at is not None else time.time())
        with self.lock:
            if msg_id:
                existing = self.db.execute("SELECT id FROM api_usage WHERE msg_id=? LIMIT 1", (msg_id,)).fetchone()
                if existing:
                    return
            self.db.execute(
                """INSERT INTO api_usage(
                    id, source, conv_id, run_id, msg_id, model,
                    input_tokens, cached_input_tokens, output_tokens,
                    cost_usd, estimated, created_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    "usg_" + uuid.uuid4().hex[:14],
                    src,
                    str(conv_id or ""),
                    str(run_id or ""),
                    str(msg_id or ""),
                    model_norm,
                    in_tok,
                    cached_tok,
                    out_tok,
                    cost,
                    1 if estimated else 0,
                    ts,
                ),
            )

    def _usage_bucket(self, since_ts: float | None = None) -> dict:
        if since_ts is None:
            row = self.q1(
                """SELECT COALESCE(SUM(cost_usd), 0) AS cost_usd,
                          COUNT(*) AS calls,
                          COALESCE(SUM(input_tokens), 0) AS input_tokens,
                          COALESCE(SUM(cached_input_tokens), 0) AS cached_input_tokens,
                          COALESCE(SUM(output_tokens), 0) AS output_tokens
                   FROM api_usage"""
            )
        else:
            row = self.q1(
                """SELECT COALESCE(SUM(cost_usd), 0) AS cost_usd,
                          COUNT(*) AS calls,
                          COALESCE(SUM(input_tokens), 0) AS input_tokens,
                          COALESCE(SUM(cached_input_tokens), 0) AS cached_input_tokens,
                          COALESCE(SUM(output_tokens), 0) AS output_tokens
                   FROM api_usage WHERE created_at >= ?""",
                (since_ts,),
            )
        row = row or {}
        return {
            "cost_usd": round(float(row.get("cost_usd") or 0.0), 6),
            "calls": int(row.get("calls") or 0),
            "input_tokens": int(row.get("input_tokens") or 0),
            "cached_input_tokens": int(row.get("cached_input_tokens") or 0),
            "output_tokens": int(row.get("output_tokens") or 0),
        }

    def get_weekly_budget_config(self) -> tuple[float, bool]:
        """返回 (weekly_limit_usd, enforced)；limit<=0 表示不限额度。"""
        row_lim = self.q1("SELECT value FROM user_prefs WHERE key='weekly_limit_usd'")
        row_enf = self.q1("SELECT value FROM user_prefs WHERE key='weekly_limit_enforced'")
        limit = _DEFAULT_WEEKLY_LIMIT_USD
        if row_lim and row_lim.get("value") is not None:
            try:
                parsed = float(row_lim["value"])
                if 0.0 <= parsed <= 10_000.0:
                    limit = parsed
            except (TypeError, ValueError):
                pass
        enforced = True
        if row_enf and row_enf.get("value") is not None:
            raw = str(row_enf["value"]).strip().lower()
            enforced = raw not in ("0", "false", "no", "off")
        return limit, enforced

    def get_weekly_quota(self) -> dict:
        week_start, reset_at = _current_week_bounds()
        limit, enforced = self.get_weekly_budget_config()
        bucket = self._usage_bucket(week_start)
        used = round(float(bucket["cost_usd"] or 0.0), 6)
        remaining = round(max(0.0, limit - used), 6) if limit > 0 else 0.0
        used_ratio = round(used / limit, 6) if limit > 0 else 0.0
        exceeded = bool(enforced and limit > 0 and used >= limit)
        return {
            "limit_usd": round(limit, 4),
            "used_usd": used,
            "remaining_usd": remaining,
            "used_ratio": used_ratio,
            "enforced": enforced,
            "exceeded": exceeded,
            "week_start": week_start,
            "reset_at": reset_at,
            "calls": bucket["calls"],
            "input_tokens": bucket["input_tokens"],
            "cached_input_tokens": bucket["cached_input_tokens"],
            "output_tokens": bucket["output_tokens"],
        }

    def check_weekly_budget(self) -> tuple[bool, str]:
        q = self.get_weekly_quota()
        if q["exceeded"]:
            return (
                False,
                f"本周额度已用完（${q['used_usd']:.2f} / ${q['limit_usd']:.2f}），将于下周一 00:00 自动重置；可在「设置 → 额度与用量」中调整上限或关闭拦截。",
            )
        return True, ""

    def update_usage_budget(self, body: dict) -> tuple[int, dict]:
        if not isinstance(body, dict):
            return 400, {"error": {"message": "请求体格式无效。"}}
        now = time.time()
        with self.lock:
            if "weekly_limit_usd" in body and body["weekly_limit_usd"] is not None:
                try:
                    val = float(body["weekly_limit_usd"])
                except (TypeError, ValueError):
                    return 400, {"error": {"message": "每周额度上限必须是数字。"}}
                if val < 0.0 or val > 10_000.0:
                    return 400, {"error": {"message": "每周额度上限需在 0 ~ 10000 美元之间。"}}
                self.db.execute(
                    "INSERT OR REPLACE INTO user_prefs(key, value, updated_at) VALUES('weekly_limit_usd', ?, ?)",
                    (f"{val:.4f}", now),
                )
            if "enforced" in body and body["enforced"] is not None:
                enf = "1" if bool(body["enforced"]) else "0"
                self.db.execute(
                    "INSERT OR REPLACE INTO user_prefs(key, value, updated_at) VALUES('weekly_limit_enforced', ?, ?)",
                    (enf, now),
                )
        if "modelflare_group" in body and body["modelflare_group"] is not None:
            grp = str(body["modelflare_group"]).strip()
            self.set_modelflare_group(grp)
        return 200, self.get_usage_summary(days=30)

    def get_usage_summary(self, days: int = 30) -> dict:
        days = max(1, min(int(days or 30), 365))
        now_dt = datetime.datetime.now()
        today_start = datetime.datetime(now_dt.year, now_dt.month, now_dt.day).timestamp()
        now_ts = time.time()
        last_7d_ts = now_ts - 7 * 86400
        last_30d_ts = now_ts - days * 86400

        by_model_rows = self.q(
            """SELECT CASE WHEN model='' THEN 'unknown' ELSE model END AS model,
                      COALESCE(SUM(cost_usd), 0) AS cost_usd,
                      COUNT(*) AS calls,
                      COALESCE(SUM(input_tokens), 0) AS input_tokens,
                      COALESCE(SUM(cached_input_tokens), 0) AS cached_input_tokens,
                      COALESCE(SUM(output_tokens), 0) AS output_tokens
               FROM api_usage
               GROUP BY model
               ORDER BY cost_usd DESC, calls DESC
               LIMIT 12"""
        )
        by_model = [
            {
                "model": r["model"],
                "cost_usd": round(float(r["cost_usd"] or 0.0), 6),
                "calls": int(r["calls"] or 0),
                "input_tokens": int(r["input_tokens"] or 0),
                "cached_input_tokens": int(r["cached_input_tokens"] or 0),
                "output_tokens": int(r["output_tokens"] or 0),
            }
            for r in by_model_rows
        ]

        by_source_rows = self.q(
            """SELECT source,
                      COALESCE(SUM(cost_usd), 0) AS cost_usd,
                      COUNT(*) AS calls,
                      COALESCE(SUM(input_tokens), 0) AS input_tokens,
                      COALESCE(SUM(output_tokens), 0) AS output_tokens
               FROM api_usage
               GROUP BY source
               ORDER BY cost_usd DESC, calls DESC"""
        )
        by_source = [
            {
                "source": r["source"],
                "label": SOURCE_LABELS.get(r["source"], r["source"]),
                "cost_usd": round(float(r["cost_usd"] or 0.0), 6),
                "calls": int(r["calls"] or 0),
                "input_tokens": int(r["input_tokens"] or 0),
                "output_tokens": int(r["output_tokens"] or 0),
            }
            for r in by_source_rows
        ]

        daily_start_dt = datetime.datetime(now_dt.year, now_dt.month, now_dt.day) - datetime.timedelta(days=13)
        daily_rows = self.q(
            """SELECT cost_usd, created_at FROM api_usage WHERE created_at >= ?""",
            (daily_start_dt.timestamp(),),
        )
        daily_map: dict[str, dict] = {}
        for i in range(14):
            d = (daily_start_dt + datetime.timedelta(days=i)).strftime("%m-%d")
            daily_map[d] = {"date": d, "cost_usd": 0.0, "calls": 0}
        for r in daily_rows:
            d_key = datetime.datetime.fromtimestamp(float(r["created_at"])).strftime("%m-%d")
            if d_key in daily_map:
                daily_map[d_key]["cost_usd"] += float(r["cost_usd"] or 0.0)
                daily_map[d_key]["calls"] += 1
        daily = [
            {
                "date": v["date"],
                "cost_usd": round(v["cost_usd"], 6),
                "calls": v["calls"],
            }
            for v in daily_map.values()
        ]

        recent_rows = self.q(
            """SELECT id, source, model, input_tokens, cached_input_tokens, output_tokens,
                      cost_usd, estimated, conv_id, created_at
               FROM api_usage
               ORDER BY created_at DESC
               LIMIT 25"""
        )
        recent = [
            {
                "id": r["id"],
                "source": r["source"],
                "source_label": SOURCE_LABELS.get(r["source"], r["source"]),
                "model": r["model"] or "unknown",
                "input_tokens": int(r["input_tokens"] or 0),
                "cached_input_tokens": int(r["cached_input_tokens"] or 0),
                "output_tokens": int(r["output_tokens"] or 0),
                "cost_usd": round(float(r["cost_usd"] or 0.0), 6),
                "estimated": bool(r["estimated"]),
                "conv_id": r["conv_id"] or "",
                "created_at": float(r["created_at"] or 0.0),
            }
            for r in recent_rows
        ]

        return {
            "usd_to_cny": get_usd_to_cny(),
            "pricing_group": self.get_modelflare_group() or "default (*-stable)",
            "weekly_quota": self.get_weekly_quota(),
            "today": self._usage_bucket(today_start),
            "last_7d": self._usage_bucket(last_7d_ts),
            "last_30d": self._usage_bucket(last_30d_ts),
            "all_time": self._usage_bucket(None),
            "by_model": by_model,
            "by_source": by_source,
            "daily": daily,
            "recent": recent,
        }
