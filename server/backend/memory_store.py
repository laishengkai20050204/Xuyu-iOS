"""账号级结构化长期记忆（SQLite + FTS5 + 核心画像注入 + 兼容镜像 MEMORY.md）。"""
from __future__ import annotations

import os
import re
import threading
import time
import uuid

MEMORY_CATEGORIES = ("profile", "preference", "project", "rule")
MEMORY_CATEGORY_LABELS = {
    "profile": "背景",
    "preference": "偏好",
    "project": "项目",
    "rule": "约定",
}
_CATEGORY_ALIASES = {
    "profile": "profile",
    "background": "profile",
    "背景": "profile",
    "个人": "profile",
    "preference": "preference",
    "pref": "preference",
    "偏好": "preference",
    "习惯": "preference",
    "风格": "preference",
    "project": "project",
    "项目": "project",
    "工作": "project",
    "技术": "project",
    "rule": "rule",
    "约定": "rule",
    "规则": "rule",
    "要求": "rule",
}

MAX_MEMORY_LEN = 500
MAX_MEMORIES_PER_USER = 300
PROMPT_MAX_ITEMS = 30
PROMPT_MAX_CHARS = 3000

_PREF_ENABLED = "memory.enabled"
_PREF_AUTO_SAVE = "memory.auto_save"

# 拒绝明显像密钥/令牌/私钥的内容被 AI 自动写入长期记忆
_SECRET_RE = re.compile(
    r"(?:"
    r"sk-[A-Za-z0-9_-]{16,}"
    r"|ghp_[A-Za-z0-9]{20,}"
    r"|github_pat_[A-Za-z0-9_]{20,}"
    r"|AKIA[0-9A-Z]{16}"
    r"|xox[baprs]-[A-Za-z0-9-]{16,}"
    r"|AIza[0-9A-Za-z_-]{20,}"
    r"|Bearer\s+[A-Za-z0-9._-]{20,}"
    r"|-----BEGIN\s+(?:[A-Z]+\s+)?PRIVATE KEY-----"
    r")",
    re.IGNORECASE,
)


def _norm_category(raw: str) -> str:
    key = (raw or "").strip().lower()
    return _CATEGORY_ALIASES.get(key, "profile")


def _clean_content(raw: str) -> str:
    txt = re.sub(r"\s+", " ", (raw or "").strip())
    return txt


def _escape_like(s: str) -> str:
    return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


class MemoryMixin:
    """按账号严格隔离的结构化长期记忆 Mixin（混入 UserStore）。"""

    def _init_memory_schema(self):
        with self.lock:
            self.db.executescript(
                """
                CREATE TABLE IF NOT EXISTS memories(
                    id TEXT PRIMARY KEY,
                    category TEXT NOT NULL DEFAULT 'profile',
                    content TEXT NOT NULL,
                    pinned INTEGER NOT NULL DEFAULT 0,
                    source TEXT NOT NULL DEFAULT 'manual',
                    source_conv_id TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_memories_order
                    ON memories(pinned DESC, updated_at DESC);
                CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts
                    USING fts5(mem_id UNINDEXED, category, content, tokenize='unicode61');
                """
            )
            self._migrate_legacy_memory_md()

    def _migrate_legacy_memory_md(self):
        """首次启用结构化记忆时，平滑导入既有 MEMORY.md（只导入一次）。"""
        row = self.db.execute("SELECT COUNT(*) AS c FROM memories").fetchone()
        if row and int(row["c"]) > 0:
            return
        if not self.memory_path or not os.path.isfile(self.memory_path):
            return
        try:
            raw = open(self.memory_path, encoding="utf-8").read().strip()
        except Exception:
            return
        if not raw:
            return
        now = time.time()
        imported = 0
        for line in raw.splitlines():
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            s = re.sub(r"^[-*+]\s+", "", s).strip()
            # 清理类似 "[kai-profile](kai-profile.md) — 内容" 的索引包装
            s = re.sub(r"^\[[^\]]+\]\([^)]+\)\s*[—–\-:]+\s*", "", s).strip()
            s = _clean_content(s)
            if not s or len(s) < 2:
                continue
            if len(s) > MAX_MEMORY_LEN:
                s = s[:MAX_MEMORY_LEN]
            mid = "mem_" + uuid.uuid4().hex[:12]
            cat = "profile"
            self.db.execute(
                """INSERT INTO memories(id, category, content, pinned, source, source_conv_id, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,?)""",
                (mid, cat, s, 0, "migrated", "", now, now),
            )
            self._sync_memory_fts_locked(mid, cat, s)
            imported += 1
        if imported > 0:
            self._mirror_memory_md_locked()

    def _sync_memory_fts_locked(self, mem_id: str, category: str, content: str):
        self.db.execute("DELETE FROM memories_fts WHERE mem_id=?", (mem_id,))
        self.db.execute(
            "INSERT INTO memories_fts(mem_id, category, content) VALUES(?,?,?)",
            (mem_id, category, content),
        )

    def _delete_memory_fts_locked(self, mem_id: str):
        self.db.execute("DELETE FROM memories_fts WHERE mem_id=?", (mem_id,))

    def _memory_dto(self, row: dict) -> dict:
        cat = row.get("category") or "profile"
        if cat not in MEMORY_CATEGORIES:
            cat = "profile"
        return {
            "id": row["id"],
            "category": cat,
            "content": row["content"],
            "pinned": bool(row.get("pinned")),
            "source": row.get("source") or "manual",
            "source_conv_id": row.get("source_conv_id") or "",
            "created_at": float(row.get("created_at") or 0),
            "updated_at": float(row.get("updated_at") or 0),
        }

    def _mirror_memory_md_locked(self):
        """同步写一份精简可读的 MEMORY.md，兼容统计、备份与外部查看。"""
        if not self.memory_path:
            return
        try:
            rows = [
                dict(r)
                for r in self.db.execute(
                    "SELECT * FROM memories ORDER BY pinned DESC, updated_at DESC"
                ).fetchall()
            ]
            if not rows:
                os.makedirs(os.path.dirname(self.memory_path), exist_ok=True)
                tmp = f"{self.memory_path}.tmp.{os.getpid()}.{threading.get_ident()}"
                with open(tmp, "w", encoding="utf-8") as f:
                    f.write("")
                os.replace(tmp, self.memory_path)
                return

            lines = ["# 长期记忆（自动同步镜像）", ""]
            for cat in MEMORY_CATEGORIES:
                items = [r for r in rows if (r.get("category") or "profile") == cat]
                if not items:
                    continue
                lines.append(f"## {MEMORY_CATEGORY_LABELS[cat]}")
                for r in items:
                    pin = "★ " if r.get("pinned") else ""
                    lines.append(f"- {pin}{r['content']}")
                lines.append("")
            os.makedirs(os.path.dirname(self.memory_path), exist_ok=True)
            tmp = f"{self.memory_path}.tmp.{os.getpid()}.{threading.get_ident()}"
            with open(tmp, "w", encoding="utf-8") as f:
                f.write("\n".join(lines).strip() + "\n")
            os.replace(tmp, self.memory_path)
        except Exception:
            pass

    def _get_pref_bool(self, key: str, default: bool = True) -> bool:
        row = self.q1("SELECT value FROM user_prefs WHERE key=?", (key,))
        if not row:
            return default
        val = str(row.get("value") or "").strip().lower()
        if val in ("1", "true", "yes", "on"):
            return True
        if val in ("0", "false", "no", "off"):
            return False
        return default

    def _set_pref_bool(self, key: str, value: bool):
        now = time.time()
        self.x(
            "INSERT OR REPLACE INTO user_prefs(key, value, updated_at) VALUES(?,?,?)",
            (key, "1" if value else "0", now),
        )

    def get_memory_settings(self) -> dict:
        return {
            "enabled": self._get_pref_bool(_PREF_ENABLED, True),
            "auto_save": self._get_pref_bool(_PREF_AUTO_SAVE, True),
        }

    def update_memory_settings(self, body: dict) -> dict:
        if "enabled" in body:
            self._set_pref_bool(_PREF_ENABLED, bool(body.get("enabled")))
        if "auto_save" in body:
            self._set_pref_bool(_PREF_AUTO_SAVE, bool(body.get("auto_save")))
        return self.get_memory_settings()

    def list_memories(self, query: str = "", category: str = "", limit: int = 200) -> list[dict]:
        lim = max(1, min(int(limit or 200), MAX_MEMORIES_PER_USER))
        cat_filter = ""
        if (category or "").strip() and (category or "").strip().lower() not in ("all", "全部"):
            cat_filter = _norm_category(category)
        q = (query or "").strip()

        if not q:
            if cat_filter:
                rows = self.q(
                    "SELECT * FROM memories WHERE category=? ORDER BY pinned DESC, updated_at DESC LIMIT ?",
                    (cat_filter, lim),
                )
            else:
                rows = self.q(
                    "SELECT * FROM memories ORDER BY pinned DESC, updated_at DESC LIMIT ?",
                    (lim,),
                )
            return [self._memory_dto(r) for r in rows]

        terms = [t for t in re.split(r"[\s,，、]+", q) if t][:6]
        if not terms:
            return []

        def _search(match_all: bool) -> list[dict]:
            # 先尝试 FTS5，再叠加 LIKE 兜底，保证 1-2 字中文（如「量化」）100% 命中
            found: dict[str, dict] = {}
            joiner = " AND " if match_all else " OR "

            try:
                fts_q = joiner.join('"' + t.replace('"', '""') + '"' for t in terms)
                sql = (
                    "SELECT m.* FROM memories_fts f JOIN memories m ON m.id = f.mem_id "
                    "WHERE memories_fts MATCH ?"
                )
                args: list = [fts_q]
                if cat_filter:
                    sql += " AND m.category=?"
                    args.append(cat_filter)
                sql += " ORDER BY m.pinned DESC, m.updated_at DESC LIMIT ?"
                args.append(lim)
                for r in self.q(sql, tuple(args)):
                    found[r["id"]] = r
            except Exception:
                pass

            like_conds = []
            like_args: list = []
            for t in terms:
                like_conds.append("content LIKE ? ESCAPE '\\'")
                like_args.append(f"%{_escape_like(t)}%")
            sql = f"SELECT * FROM memories WHERE ({joiner.join(like_conds)})"
            if cat_filter:
                sql += " AND category=?"
                like_args.append(cat_filter)
            sql += " ORDER BY pinned DESC, updated_at DESC LIMIT ?"
            like_args.append(lim)
            for r in self.q(sql, tuple(like_args)):
                found[r["id"]] = r

            rows = sorted(
                found.values(),
                key=lambda x: (1 if x.get("pinned") else 0, float(x.get("updated_at") or 0)),
                reverse=True,
            )
            return rows[:lim]

        rows = _search(match_all=True)
        if not rows and len(terms) > 1:
            rows = _search(match_all=False)
        return [self._memory_dto(r) for r in rows]

    def create_or_update_memory(
        self,
        content: str,
        category: str = "profile",
        memory_id: str = "",
        pinned: bool | None = None,
        source: str = "manual",
        source_conv_id: str = "",
        reject_secrets: bool = False,
    ) -> tuple[int, dict]:
        cleaned = _clean_content(content)
        if not cleaned:
            return 400, {"error": {"message": "记忆内容不能为空。"}}
        if len(cleaned) > MAX_MEMORY_LEN:
            return 400, {"error": {"message": f"单条记忆请控制在 {MAX_MEMORY_LEN} 字以内。"}}
        if reject_secrets and _SECRET_RE.search(cleaned):
            return 400, {"error": {"message": "检测到疑似密钥或令牌，已拒绝写入长期记忆。"}}

        cat = _norm_category(category)
        now = time.time()
        mid = (memory_id or "").strip()

        with self.lock:
            if mid:
                existing = self.q1("SELECT * FROM memories WHERE id=?", (mid,))
                if existing:
                    new_pinned = int(existing["pinned"]) if pinned is None else (1 if pinned else 0)
                    self.db.execute(
                        "UPDATE memories SET category=?, content=?, pinned=?, updated_at=? WHERE id=?",
                        (cat, cleaned, new_pinned, now, mid),
                    )
                    self._sync_memory_fts_locked(mid, cat, cleaned)
                    self._mirror_memory_md_locked()
                    fresh = dict(self.db.execute("SELECT * FROM memories WHERE id=?", (mid,)).fetchone())
                    return 200, {"memory": self._memory_dto(fresh), "updated": True}

            # 去重：内容完全相同（忽略首尾空白与大小写）则原地刷新时间
            dup = self.db.execute(
                "SELECT * FROM memories WHERE LOWER(TRIM(content)) = LOWER(?)",
                (cleaned,),
            ).fetchone()
            if dup:
                dup_id = dup["id"]
                new_pinned = int(dup["pinned"]) if pinned is None else (1 if pinned else 0)
                self.db.execute(
                    "UPDATE memories SET category=?, content=?, pinned=?, updated_at=? WHERE id=?",
                    (cat, cleaned, new_pinned, now, dup_id),
                )
                self._sync_memory_fts_locked(dup_id, cat, cleaned)
                self._mirror_memory_md_locked()
                fresh = dict(self.db.execute("SELECT * FROM memories WHERE id=?", (dup_id,)).fetchone())
                return 200, {"memory": self._memory_dto(fresh), "updated": True}

            # 超过上限时自动清理最早的未置顶条目
            cnt_row = self.db.execute("SELECT COUNT(*) AS c FROM memories").fetchone()
            total = int(cnt_row["c"]) if cnt_row else 0
            if total >= MAX_MEMORIES_PER_USER:
                to_drop = total - MAX_MEMORIES_PER_USER + 1
                old_rows = self.db.execute(
                    "SELECT id FROM memories WHERE pinned=0 ORDER BY updated_at ASC LIMIT ?",
                    (to_drop,),
                ).fetchall()
                for r in old_rows:
                    self.db.execute("DELETE FROM memories WHERE id=?", (r["id"],))
                    self._delete_memory_fts_locked(r["id"])

            new_id = "mem_" + uuid.uuid4().hex[:12]
            pin_val = 1 if pinned else 0
            self.db.execute(
                """INSERT INTO memories(id, category, content, pinned, source, source_conv_id, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,?)""",
                (new_id, cat, cleaned, pin_val, source or "manual", source_conv_id or "", now, now),
            )
            self._sync_memory_fts_locked(new_id, cat, cleaned)
            self._mirror_memory_md_locked()
            fresh = dict(self.db.execute("SELECT * FROM memories WHERE id=?", (new_id,)).fetchone())
            return 201, {"memory": self._memory_dto(fresh), "updated": False}

    def patch_memory(self, mem_id: str, body: dict) -> tuple[int, dict]:
        with self.lock:
            existing = self.q1("SELECT * FROM memories WHERE id=?", (mem_id,))
            if not existing:
                return 404, {"error": {"message": "没有这条记忆。"}}
            new_content = existing["content"]
            if "content" in body:
                cleaned = _clean_content(str(body.get("content") or ""))
                if not cleaned:
                    return 400, {"error": {"message": "记忆内容不能为空。"}}
                if len(cleaned) > MAX_MEMORY_LEN:
                    return 400, {"error": {"message": f"单条记忆请控制在 {MAX_MEMORY_LEN} 字以内。"}}
                new_content = cleaned
            new_cat = _norm_category(str(body.get("category"))) if "category" in body else existing["category"]
            new_pinned = (1 if body.get("pinned") else 0) if "pinned" in body else int(existing["pinned"])
            now = time.time()
            self.db.execute(
                "UPDATE memories SET category=?, content=?, pinned=?, updated_at=? WHERE id=?",
                (new_cat, new_content, new_pinned, now, mem_id),
            )
            self._sync_memory_fts_locked(mem_id, new_cat, new_content)
            self._mirror_memory_md_locked()
            fresh = dict(self.db.execute("SELECT * FROM memories WHERE id=?", (mem_id,)).fetchone())
            return 200, {"memory": self._memory_dto(fresh)}

    def delete_memory(self, mem_id: str) -> tuple[int, dict]:
        with self.lock:
            existing = self.q1("SELECT id FROM memories WHERE id=?", (mem_id,))
            if not existing:
                return 404, {"error": {"message": "没有这条记忆。"}}
            self.db.execute("DELETE FROM memories WHERE id=?", (mem_id,))
            self._delete_memory_fts_locked(mem_id)
            self._mirror_memory_md_locked()
            return 200, {"ok": True}

    def clear_memories(self) -> tuple[int, dict]:
        with self.lock:
            self.db.execute("DELETE FROM memories")
            self.db.execute("DELETE FROM memories_fts")
            self._mirror_memory_md_locked()
            return 200, {"ok": True}

    def build_memory_prompt(self, is_ephemeral: bool = False) -> tuple[str, bool, bool]:
        """生成精炼的核心长期记忆注入块（置顶优先、总量限额，避免上下文膨胀）。"""
        settings = self.get_memory_settings()
        enabled = bool(settings["enabled"])
        auto_save = bool(settings["auto_save"]) and not is_ephemeral
        if not enabled:
            return "", False, False

        total_row = self.q1("SELECT COUNT(*) AS c FROM memories")
        total = int(total_row["c"]) if total_row else 0
        if total == 0:
            return "", True, auto_save

        rows = self.q(
            "SELECT * FROM memories ORDER BY pinned DESC, updated_at DESC LIMIT ?",
            (PROMPT_MAX_ITEMS,),
        )
        lines = []
        used = 0
        for r in rows:
            cat_label = MEMORY_CATEGORY_LABELS.get(r.get("category") or "profile", "背景")
            pin = "★" if r.get("pinned") else ""
            line = f"- [{r['id']}] [{cat_label}]{pin} {r['content']}"
            if used + len(line) > PROMPT_MAX_CHARS and lines:
                break
            lines.append(line)
            used += len(line) + 1

        hidden = max(0, total - len(lines))
        header = "【账号长期记忆（跨对话持续生效）】"
        body = "\n".join(lines)
        if hidden > 0:
            body += f"\n（另有 {hidden} 条更早记忆未展开，需要时请调用 search_memory 检索）"
        return header + "\n" + body, True, auto_save

    # ---- 双引擎工具文本接口 ----

    def save_memory_text(
        self,
        content: str,
        category: str = "profile",
        memory_id: str = "",
        source_conv_id: str = "",
    ) -> tuple[str, bool]:
        settings = self.get_memory_settings()
        if not settings["enabled"]:
            return "当前账号已关闭长期记忆功能，未保存。", False
        code, resp = self.create_or_update_memory(
            content=content,
            category=category,
            memory_id=memory_id,
            source="ai",
            source_conv_id=source_conv_id,
            reject_secrets=True,
        )
        if code >= 400:
            return resp.get("error", {}).get("message", "保存记忆失败。"), False
        m = resp["memory"]
        verb = "已更新" if resp.get("updated") else "已记住"
        cat_label = MEMORY_CATEGORY_LABELS.get(m["category"], "背景")
        return f"{verb}（id={m['id']}，[{cat_label}]）：{m['content']}", True

    def delete_memory_text(self, memory_id: str) -> tuple[str, bool]:
        settings = self.get_memory_settings()
        if not settings["enabled"]:
            return "当前账号已关闭长期记忆功能。", False
        mid = (memory_id or "").strip()
        if not mid:
            return "请提供要删除的记忆 id（如 mem_xxx）。", False
        code, resp = self.delete_memory(mid)
        if code >= 400:
            return resp.get("error", {}).get("message", "删除记忆失败。"), False
        return f"已从长期记忆中遗忘（id={mid}）。", True

    def search_memory_text(self, query: str, category: str = "", limit: int = 12) -> tuple[str, bool]:
        settings = self.get_memory_settings()
        if not settings["enabled"]:
            return "当前账号已关闭长期记忆功能。", False
        items = self.list_memories(query=query, category=category, limit=limit)
        if not items:
            return "未找到匹配的长期记忆。", True
        lines = []
        for m in items:
            cat_label = MEMORY_CATEGORY_LABELS.get(m["category"], "背景")
            pin = "★" if m["pinned"] else ""
            lines.append(f"- [{m['id']}] [{cat_label}]{pin} {m['content']}")
        return f"找到 {len(items)} 条记忆：\n" + "\n".join(lines), True

    def read_memories_text(self) -> tuple[str, bool]:
        settings = self.get_memory_settings()
        if not settings["enabled"]:
            return "当前账号已关闭长期记忆功能。", False
        items = self.list_memories(limit=60)
        if not items:
            return "当前账号暂无长期记忆。", True
        lines = []
        for m in items:
            cat_label = MEMORY_CATEGORY_LABELS.get(m["category"], "背景")
            pin = "★" if m["pinned"] else ""
            lines.append(f"- [{m['id']}] [{cat_label}]{pin} {m['content']}")
        return f"当前共有 {len(items)} 条长期记忆：\n" + "\n".join(lines), True
