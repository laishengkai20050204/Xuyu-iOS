"""项目（Projects）系统 Mixin：专属指令、项目记忆、项目知识库文件、对话归属分组与上下文注入。"""
from __future__ import annotations

import time
import uuid

from .memory_store import _SECRET_RE, _clean_content

_MAX_PROJECT_NAME = 80
_MAX_PROJECT_DESC = 500
_MAX_PROJECT_INSTRUCTIONS = 24_000
_MAX_PROJECT_FILE_CHARS = 200_000
_MAX_PROJECT_MEMORY_LEN = 500
_MAX_PROJECT_MEMORIES = 150
_PROMPT_MEMORY_MAX_ITEMS = 30
_PROMPT_MEMORY_MAX_CHARS = 3_500
_PROMPT_FILES_BUDGET = 24_000


class ProjectMixin:
    def _init_project_schema(self):
        with self.lock:
            self.db.execute(
                """CREATE TABLE IF NOT EXISTS projects(
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    description TEXT DEFAULT '',
                    instructions TEXT DEFAULT '',
                    icon TEXT DEFAULT 'folder',
                    pinned INTEGER NOT NULL DEFAULT 0,
                    memory_enabled INTEGER NOT NULL DEFAULT 1,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )"""
            )
            pcols = {r["name"] for r in self.db.execute("PRAGMA table_info(projects)").fetchall()}
            if "memory_enabled" not in pcols:
                self.db.execute("ALTER TABLE projects ADD COLUMN memory_enabled INTEGER NOT NULL DEFAULT 1")

            self.db.execute(
                """CREATE TABLE IF NOT EXISTS project_files(
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    content TEXT NOT NULL,
                    mime TEXT DEFAULT 'text/plain',
                    size INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )"""
            )
            self.db.execute("CREATE INDEX IF NOT EXISTS idx_project_files_project ON project_files(project_id, updated_at DESC)")

            self.db.execute(
                """CREATE TABLE IF NOT EXISTS project_memories(
                    id TEXT PRIMARY KEY,
                    project_id TEXT NOT NULL,
                    content TEXT NOT NULL,
                    pinned INTEGER NOT NULL DEFAULT 0,
                    source TEXT NOT NULL DEFAULT 'manual',
                    source_conv_id TEXT DEFAULT '',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )"""
            )
            self.db.execute(
                "CREATE INDEX IF NOT EXISTS idx_project_memories_project ON project_memories(project_id, pinned DESC, updated_at DESC)"
            )

            cols = {r["name"] for r in self.db.execute("PRAGMA table_info(conversations)").fetchall()}
            if "project_id" not in cols:
                self.db.execute("ALTER TABLE conversations ADD COLUMN project_id TEXT DEFAULT ''")
            self.db.execute("CREATE INDEX IF NOT EXISTS idx_conversations_project ON conversations(project_id, updated_at DESC)")

    @staticmethod
    def _project_out(row: dict | None) -> dict | None:
        if not row:
            return None
        mem_en = row.get("memory_enabled")
        return {
            "id": str(row["id"]),
            "name": str(row.get("name") or ""),
            "description": str(row.get("description") or ""),
            "instructions": str(row.get("instructions") or ""),
            "icon": str(row.get("icon") or "folder"),
            "pinned": bool(row.get("pinned")),
            "memory_enabled": True if mem_en is None else bool(mem_en),
            "created_at": float(row.get("created_at") or 0.0),
            "updated_at": float(row.get("updated_at") or 0.0),
            "conv_count": int(row.get("conv_count") or 0),
            "file_count": int(row.get("file_count") or 0),
            "memory_count": int(row.get("memory_count") or 0),
        }

    @staticmethod
    def _project_file_out(row: dict) -> dict:
        return {
            "id": str(row["id"]),
            "project_id": str(row.get("project_id") or ""),
            "title": str(row.get("title") or ""),
            "content": str(row.get("content") or ""),
            "mime": str(row.get("mime") or "text/plain"),
            "size": int(row.get("size") or len((row.get("content") or "").encode("utf-8"))),
            "created_at": float(row.get("created_at") or 0.0),
            "updated_at": float(row.get("updated_at") or 0.0),
        }

    @staticmethod
    def _project_memory_out(row: dict) -> dict:
        return {
            "id": str(row["id"]),
            "project_id": str(row.get("project_id") or ""),
            "content": str(row.get("content") or ""),
            "pinned": bool(row.get("pinned")),
            "source": str(row.get("source") or "manual"),
            "source_conv_id": str(row.get("source_conv_id") or ""),
            "created_at": float(row.get("created_at") or 0.0),
            "updated_at": float(row.get("updated_at") or 0.0),
        }

    def list_projects(self) -> list[dict]:
        rows = self.q(
            """SELECT p.*,
                      (SELECT COUNT(*) FROM conversations c WHERE c.project_id = p.id AND COALESCE(c.ephemeral, 0) = 0) AS conv_count,
                      (SELECT COUNT(*) FROM project_files f WHERE f.project_id = p.id) AS file_count,
                      (SELECT COUNT(*) FROM project_memories m WHERE m.project_id = p.id) AS memory_count
               FROM projects p
               ORDER BY COALESCE(p.pinned, 0) DESC, p.updated_at DESC"""
        )
        return [self._project_out(r) for r in rows if r]

    def _get_project_row(self, project_id: str) -> dict | None:
        return self.q1(
            """SELECT p.*,
                      (SELECT COUNT(*) FROM conversations c WHERE c.project_id = p.id AND COALESCE(c.ephemeral, 0) = 0) AS conv_count,
                      (SELECT COUNT(*) FROM project_files f WHERE f.project_id = p.id) AS file_count,
                      (SELECT COUNT(*) FROM project_memories m WHERE m.project_id = p.id) AS memory_count
               FROM projects p WHERE p.id=?""",
            (project_id,),
        )

    def get_project(self, project_id: str) -> dict | None:
        row = self._get_project_row(project_id)
        if not row:
            return None
        files = self.q(
            "SELECT * FROM project_files WHERE project_id=? ORDER BY updated_at DESC",
            (project_id,),
        )
        memories = self.list_project_memories(project_id, limit=_MAX_PROJECT_MEMORIES)
        convs = self.q(
            """SELECT c.*,
                      (SELECT COUNT(*) FROM runs r WHERE r.conv_id=c.id AND r.status IN ('running','queued')) AS running,
                      (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role != 'artifact_event' AND m.content != '' ORDER BY ord DESC LIMIT 1) AS preview
               FROM conversations c
               WHERE c.project_id=? AND COALESCE(c.ephemeral, 0) = 0
               ORDER BY COALESCE(c.pinned, 0) DESC, c.updated_at DESC
               LIMIT 200""",
            (project_id,),
        )
        for c in convs:
            c["running"] = bool(c["running"])
            c["pinned"] = bool(c.get("pinned"))
            c["project_id"] = str(c.get("project_id") or "")
            c["preview"] = (c["preview"] or "")[:120]
        return {
            "project": self._project_out(row),
            "files": [self._project_file_out(f) for f in files],
            "memories": memories,
            "conversations": convs,
        }

    def create_project(self, body: dict) -> tuple[int, dict]:
        if not isinstance(body, dict):
            return 400, {"error": {"message": "请求体格式无效。"}}
        name = str(body.get("name") or "").strip()[:_MAX_PROJECT_NAME]
        if not name:
            return 400, {"error": {"message": "请输入项目名称。"}}
        description = str(body.get("description") or "").strip()[:_MAX_PROJECT_DESC]
        instructions = str(body.get("instructions") or "").strip()[:_MAX_PROJECT_INSTRUCTIONS]
        icon = str(body.get("icon") or "folder").strip()[:40] or "folder"
        pinned = 1 if body.get("pinned") else 0
        mem_en = 0 if body.get("memory_enabled") is False else 1
        pid = "prj_" + uuid.uuid4().hex[:12]
        now = time.time()
        with self.lock:
            self.db.execute(
                """INSERT INTO projects(id, name, description, instructions, icon, pinned, memory_enabled, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,?,?)""",
                (pid, name, description, instructions, icon, pinned, mem_en, now, now),
            )
        return 201, {"project": self._project_out(self._get_project_row(pid))}

    def update_project(self, project_id: str, body: dict) -> tuple[int, dict]:
        if not isinstance(body, dict):
            return 400, {"error": {"message": "请求体格式无效。"}}
        cur = self.q1("SELECT * FROM projects WHERE id=?", (project_id,))
        if not cur:
            return 404, {"error": {"message": "项目不存在。"}}
        name = str(cur.get("name") or "")
        if "name" in body and body.get("name") is not None:
            candidate = str(body.get("name") or "").strip()[:_MAX_PROJECT_NAME]
            if not candidate:
                return 400, {"error": {"message": "项目名称不能为空。"}}
            name = candidate
        description = str(cur.get("description") or "")
        if "description" in body and body.get("description") is not None:
            description = str(body.get("description") or "").strip()[:_MAX_PROJECT_DESC]
        instructions = str(cur.get("instructions") or "")
        if "instructions" in body and body.get("instructions") is not None:
            instructions = str(body.get("instructions") or "").strip()[:_MAX_PROJECT_INSTRUCTIONS]
        icon = str(cur.get("icon") or "folder")
        if "icon" in body and body.get("icon") is not None:
            icon = str(body.get("icon") or "folder").strip()[:40] or "folder"
        pinned = int(bool(cur.get("pinned")))
        if "pinned" in body and body.get("pinned") is not None:
            pinned = 1 if body.get("pinned") else 0
        mem_en = 1 if (cur.get("memory_enabled") is None or bool(cur.get("memory_enabled"))) else 0
        if "memory_enabled" in body and body.get("memory_enabled") is not None:
            mem_en = 1 if body.get("memory_enabled") else 0
        now = time.time()
        with self.lock:
            self.db.execute(
                """UPDATE projects SET name=?, description=?, instructions=?, icon=?, pinned=?, memory_enabled=?, updated_at=? WHERE id=?""",
                (name, description, instructions, icon, pinned, mem_en, now, project_id),
            )
        return 200, {"project": self._project_out(self._get_project_row(project_id))}

    def delete_project(self, project_id: str) -> tuple[int, dict]:
        with self.lock:
            cur = self.q1("SELECT id FROM projects WHERE id=?", (project_id,))
            if not cur:
                return 404, {"error": {"message": "项目不存在。"}}
            self.db.execute("UPDATE conversations SET project_id='' WHERE project_id=?", (project_id,))
            self.db.execute("DELETE FROM project_files WHERE project_id=?", (project_id,))
            self.db.execute("DELETE FROM project_memories WHERE project_id=?", (project_id,))
            self.db.execute("DELETE FROM projects WHERE id=?", (project_id,))
        return 200, {"ok": True}

    # ---- 项目知识库资料 ----

    def add_project_file(self, project_id: str, body: dict) -> tuple[int, dict]:
        if not isinstance(body, dict):
            return 400, {"error": {"message": "请求体格式无效。"}}
        if not self.q1("SELECT id FROM projects WHERE id=?", (project_id,)):
            return 404, {"error": {"message": "项目不存在。"}}
        title = str(body.get("title") or "").strip()[:120]
        content = str(body.get("content") or "")[:_MAX_PROJECT_FILE_CHARS]
        if not title:
            return 400, {"error": {"message": "请填写资料标题。"}}
        if not content.strip():
            return 400, {"error": {"message": "资料内容不能为空。"}}
        mime = str(body.get("mime") or "text/plain").strip()[:80] or "text/plain"
        size = len(content.encode("utf-8"))
        fid = "pf_" + uuid.uuid4().hex[:12]
        now = time.time()
        with self.lock:
            self.db.execute(
                """INSERT INTO project_files(id, project_id, title, content, mime, size, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,?)""",
                (fid, project_id, title, content, mime, size, now, now),
            )
            self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, project_id))
        row = self.q1("SELECT * FROM project_files WHERE id=?", (fid,))
        return 201, {"file": self._project_file_out(row)}

    def delete_project_file(self, project_id: str, file_id: str) -> tuple[int, dict]:
        with self.lock:
            cur = self.q1("SELECT id FROM project_files WHERE id=? AND project_id=?", (file_id, project_id))
            if not cur:
                return 404, {"error": {"message": "资料不存在。"}}
            self.db.execute("DELETE FROM project_files WHERE id=? AND project_id=?", (file_id, project_id))
            self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (time.time(), project_id))
        return 200, {"ok": True}

    # ---- 项目级专属记忆 ----

    def list_project_memories(self, project_id: str, limit: int = 100) -> list[dict]:
        lim = max(1, min(int(limit or 100), _MAX_PROJECT_MEMORIES))
        rows = self.q(
            """SELECT * FROM project_memories
               WHERE project_id=?
               ORDER BY COALESCE(pinned, 0) DESC, updated_at DESC
               LIMIT ?""",
            (project_id, lim),
        )
        return [self._project_memory_out(r) for r in rows]

    def create_or_update_project_memory(
        self,
        project_id: str,
        *,
        content: str,
        memory_id: str = "",
        pinned: bool | None = None,
        source: str = "manual",
        source_conv_id: str = "",
    ) -> tuple[int, dict]:
        if not self.q1("SELECT id FROM projects WHERE id=?", (project_id,)):
            return 404, {"error": {"message": "项目不存在。"}}
        cleaned = _clean_content(content)[:_MAX_PROJECT_MEMORY_LEN]
        if not cleaned or len(cleaned) < 2:
            return 400, {"error": {"message": "记忆内容不能为空。"}}
        if source == "ai" and _SECRET_RE.search(cleaned):
            return 400, {"error": {"message": "已拦截疑似密钥或令牌内容。"}}
        now = time.time()
        with self.lock:
            target_id = (memory_id or "").strip()
            if target_id:
                existing = self.q1(
                    "SELECT * FROM project_memories WHERE id=? AND project_id=?",
                    (target_id, project_id),
                )
                if existing:
                    new_pin = int(bool(existing.get("pinned"))) if pinned is None else (1 if pinned else 0)
                    self.db.execute(
                        "UPDATE project_memories SET content=?, pinned=?, updated_at=? WHERE id=? AND project_id=?",
                        (cleaned, new_pin, now, target_id, project_id),
                    )
                    self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, project_id))
                    row = self.q1("SELECT * FROM project_memories WHERE id=?", (target_id,))
                    return 200, {"memory": self._project_memory_out(row), "updated": True}

            # 去重：忽略大小写完全一致的记忆仅刷新时间戳
            dup = self.q1(
                "SELECT * FROM project_memories WHERE project_id=? AND LOWER(content)=LOWER(?) LIMIT 1",
                (project_id, cleaned),
            )
            if dup:
                new_pin = int(bool(dup.get("pinned"))) if pinned is None else (1 if pinned else 0)
                self.db.execute(
                    "UPDATE project_memories SET pinned=?, updated_at=? WHERE id=?",
                    (new_pin, now, dup["id"]),
                )
                self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, project_id))
                row = self.q1("SELECT * FROM project_memories WHERE id=?", (dup["id"],))
                return 200, {"memory": self._project_memory_out(row), "deduped": True}

            cnt = self.q1("SELECT COUNT(*) AS c FROM project_memories WHERE project_id=?", (project_id,))
            if cnt and int(cnt["c"]) >= _MAX_PROJECT_MEMORIES:
                oldest = self.q1(
                    "SELECT id FROM project_memories WHERE project_id=? AND COALESCE(pinned, 0)=0 ORDER BY updated_at ASC LIMIT 1",
                    (project_id,),
                )
                if oldest:
                    self.db.execute("DELETE FROM project_memories WHERE id=?", (oldest["id"],))

            mid = "pm_" + uuid.uuid4().hex[:12]
            pin_val = 1 if pinned else 0
            self.db.execute(
                """INSERT INTO project_memories(id, project_id, content, pinned, source, source_conv_id, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,?)""",
                (mid, project_id, cleaned, pin_val, source or "manual", source_conv_id or "", now, now),
            )
            self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, project_id))
        row = self.q1("SELECT * FROM project_memories WHERE id=?", (mid,))
        return 201, {"memory": self._project_memory_out(row)}

    def update_project_memory(self, project_id: str, memory_id: str, body: dict) -> tuple[int, dict]:
        if not isinstance(body, dict):
            return 400, {"error": {"message": "请求体格式无效。"}}
        cur = self.q1("SELECT * FROM project_memories WHERE id=? AND project_id=?", (memory_id, project_id))
        if not cur:
            return 404, {"error": {"message": "项目记忆不存在。"}}
        content = str(cur.get("content") or "")
        if "content" in body and body.get("content") is not None:
            cleaned = _clean_content(str(body.get("content") or ""))[:_MAX_PROJECT_MEMORY_LEN]
            if not cleaned or len(cleaned) < 2:
                return 400, {"error": {"message": "记忆内容不能为空。"}}
            content = cleaned
        pinned = int(bool(cur.get("pinned")))
        if "pinned" in body and body.get("pinned") is not None:
            pinned = 1 if body.get("pinned") else 0
        now = time.time()
        with self.lock:
            self.db.execute(
                "UPDATE project_memories SET content=?, pinned=?, updated_at=? WHERE id=? AND project_id=?",
                (content, pinned, now, memory_id, project_id),
            )
            self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, project_id))
        row = self.q1("SELECT * FROM project_memories WHERE id=?", (memory_id,))
        return 200, {"memory": self._project_memory_out(row)}

    def delete_project_memory(self, project_id: str, memory_id: str) -> tuple[int, dict]:
        with self.lock:
            cur = self.q1("SELECT id FROM project_memories WHERE id=? AND project_id=?", (memory_id, project_id))
            if not cur:
                return 404, {"error": {"message": "项目记忆不存在。"}}
            self.db.execute("DELETE FROM project_memories WHERE id=? AND project_id=?", (memory_id, project_id))
            self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (time.time(), project_id))
        return 200, {"ok": True}

    def clear_project_memories(self, project_id: str) -> tuple[int, dict]:
        with self.lock:
            if not self.q1("SELECT id FROM projects WHERE id=?", (project_id,)):
                return 404, {"error": {"message": "项目不存在。"}}
            self.db.execute("DELETE FROM project_memories WHERE project_id=?", (project_id,))
            self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (time.time(), project_id))
        return 200, {"ok": True}

    # ---- 项目上下文拼接 ----

    def build_project_prompt(self, project_id: str) -> str:
        pid = (project_id or "").strip()
        if not pid:
            return ""
        proj = self.q1("SELECT * FROM projects WHERE id=?", (pid,))
        if not proj:
            return ""
        parts = [f"【当前所属项目：{proj.get('name') or ''}】"]
        desc = str(proj.get("description") or "").strip()
        if desc:
            parts.append(f"项目简介：{desc}")
        instr = str(proj.get("instructions") or "").strip()
        if instr:
            parts.append(f"项目专属指令：\n{instr}")

        mem_en = True if proj.get("memory_enabled") is None else bool(proj.get("memory_enabled"))
        if mem_en:
            mems = self.list_project_memories(pid, limit=_PROMPT_MEMORY_MAX_ITEMS)
            if mems:
                budget = _PROMPT_MEMORY_MAX_CHARS
                lines: list[str] = []
                for m in mems:
                    line = f"- {m['content']}"
                    if budget - len(line) < 0:
                        break
                    budget -= len(line)
                    lines.append(line)
                if lines:
                    parts.append("项目记忆（本项目历史沉淀的结论、决策与约定）：\n" + "\n".join(lines))

        files = self.q(
            "SELECT title, content FROM project_files WHERE project_id=? ORDER BY updated_at DESC LIMIT 30",
            (pid,),
        )
        if files:
            budget = _PROMPT_FILES_BUDGET
            file_blocks: list[str] = []
            for f in files:
                title = str(f.get("title") or "资料")
                body = str(f.get("content") or "").strip()
                if not body or budget <= 0:
                    continue
                if len(body) > budget:
                    body = body[:budget] + "\n…（已截断）"
                budget -= len(body)
                file_blocks.append(f"### {title}\n{body}")
            if file_blocks:
                parts.append("项目知识库资料（回答时优先参考）：\n\n" + "\n\n".join(file_blocks))
        return "\n\n".join(parts)
