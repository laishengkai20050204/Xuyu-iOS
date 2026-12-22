"""单用户独立 SQLite 数据仓（UserStore）、任务调度、MultiUserInspector 与后台监控循环。"""
from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import sqlite3
import threading
import time
import traceback
import uuid

from engines import AgentEngine, AgentInput, AgentSnapshot, InputFile

from .artifacts_store import ArtifactsMixin
from .auth import REGISTRY
from .config import (
    USERS_DIR,
    WATCH_INTERVAL,
    _loads_json,
    _norm_client_device,
    file_dto,
    format_artifact_submission,
    log,
    safe_filename,
    strip_hidden,
)
from .mcp_store import MCPMixin
from .memory_extractor import schedule_extraction, schedule_title_generation
from .memory_store import MemoryMixin
from .notifications import NotificationsMixin
from .pricing import enrich_stats_with_cost
from .runtime import LOOP, agent_for, submit_coro
from .schedules_store import SchedulesMixin
from .search_store import SearchMixin
from .project_store import ProjectMixin
from .usage_store import UsageMixin

_stores_lock = threading.RLock()
STORES: dict[str, "UserStore"] = {}


class UserStore(
    NotificationsMixin,
    MCPMixin,
    MemoryMixin,
    ArtifactsMixin,
    SchedulesMixin,
    SearchMixin,
    ProjectMixin,
    UsageMixin,
):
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
        CREATE TABLE IF NOT EXISTS schedule_runs(
            id TEXT PRIMARY KEY, schedule_id TEXT NOT NULL, conv_id TEXT NOT NULL,
            run_id TEXT NOT NULL, trigger_type TEXT NOT NULL DEFAULT 'auto',
            created_at REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS idx_schedule_runs_sid ON schedule_runs(schedule_id, created_at DESC);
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
            ("pinned", "INTEGER NOT NULL DEFAULT 0"),
            ("title_source", "TEXT NOT NULL DEFAULT 'default'"),
        ):
            if col not in conv_cols:
                self.db.execute(f"ALTER TABLE conversations ADD COLUMN {col} {typ}")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_conversations_ephemeral ON conversations(ephemeral, updated_at DESC)")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_conversations_parent ON conversations(parent_conv_id)")
        self.db.execute("CREATE INDEX IF NOT EXISTS idx_conversations_pinned ON conversations(pinned DESC, updated_at DESC)")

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

        self._init_memory_schema()
        self._init_project_schema()
        self._init_usage_schema()

    def q(self, sql, args=()):
        with self.lock:
            return [dict(r) for r in self.db.execute(sql, args).fetchall()]

    def q1(self, sql, args=()):
        rows = self.q(sql, args)
        return rows[0] if rows else None

    def x(self, sql, args=()):
        with self.lock:
            self.db.execute(sql, args)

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

    def list_workspace_files(self, conv_id: str) -> list[dict]:
        import mimetypes
        from .config import infer_kind

        if not self.q1("SELECT id FROM conversations WHERE id=?", (conv_id,)):
            return []
        ws = os.path.join(self.workspaces_root, conv_id)
        if not os.path.isdir(ws):
            return []

        skip_dirs = {"__pycache__", "node_modules", ".git", ".venv", "venv"}
        results: list[dict] = []
        for folder in ("outbox", "scratch", "inbox"):
            base_dir = os.path.join(ws, folder)
            if not os.path.isdir(base_dir):
                continue
            for root, dirs, files in os.walk(base_dir, followlinks=False):
                dirs[:] = [d for d in dirs if not d.startswith(".") and d not in skip_dirs]
                for fname in files:
                    if fname.startswith("."):
                        continue
                    abs_path = os.path.join(root, fname)
                    if os.path.islink(abs_path) or not os.path.isfile(abs_path):
                        continue
                    try:
                        st = os.stat(abs_path)
                    except OSError:
                        continue
                    rel = os.path.relpath(abs_path, ws).replace("\\", "/")
                    mime = mimetypes.guess_type(fname)[0] or "application/octet-stream"
                    results.append({
                        "path": rel,
                        "name": fname,
                        "folder": folder,
                        "size": int(st.st_size),
                        "mime": mime,
                        "kind": infer_kind(mime, fname),
                        "modified_at": float(st.st_mtime),
                    })
                    if len(results) >= 200:
                        break
                if len(results) >= 200:
                    break
        results.sort(key=lambda x: x["modified_at"], reverse=True)
        return results

    def resolve_workspace_file(self, conv_id: str, rel_path: str) -> tuple[str, str, str] | None:
        import mimetypes

        rp = (rel_path or "").strip()
        if not rp or rp.startswith("/") or "\\" in rp:
            return None
        parts = [p for p in rp.split("/") if p]
        if not parts or any(p in (".", "..") for p in parts):
            return None
        if parts[0] not in ("outbox", "scratch", "inbox"):
            return None

        ws = os.path.realpath(os.path.join(self.workspaces_root, conv_id))
        target = os.path.realpath(os.path.join(ws, *parts))
        if not target.startswith(ws + os.sep):
            return None
        if not os.path.isfile(target):
            return None
        fname = os.path.basename(target)
        mime = mimetypes.guess_type(fname)[0] or "application/octet-stream"
        return target, fname, mime

    @staticmethod
    def _conv_out(conv: dict | None) -> dict | None:
        if conv is None:
            return None
        out = dict(conv)
        out["pinned"] = bool(out.get("pinned"))
        out["project_id"] = str(out.get("project_id") or "")
        if "running" in out:
            out["running"] = bool(out.get("running"))
        return out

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
        if self.user_id == "admin":
            try:
                self.check_disk_alert()
            except Exception as e:
                log(f"[disk] 磁盘巡检提示：{e}")
        try:
            with self.lock:
                self.db.execute("PRAGMA wal_checkpoint(PASSIVE)")
        except Exception as e:
            log(f"[db] user={self.user_id} WAL checkpoint 提示：{e}")

    # ---- 调度智能体引擎（与具体引擎单向解耦：只传纯数据、只查快照） ----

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
        effective_project_id = str((conv or {}).get("project_id") or "").strip()
        if is_ephemeral and not effective_project_id:
            p_cid = str((conv or {}).get("parent_conv_id") or "").strip()
            if p_cid:
                p_row = self.q1("SELECT project_id FROM conversations WHERE id=?", (p_cid,))
                effective_project_id = str((p_row or {}).get("project_id") or "").strip()
        proj_prompt = self.build_project_prompt(effective_project_id) if effective_project_id else ""
        if proj_prompt:
            effective_system = f"{proj_prompt}\n\n{effective_system}".strip() if effective_system else proj_prompt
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

        mem_ctx, mem_enabled, mem_auto = self.build_memory_prompt(is_ephemeral=is_ephemeral)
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
            memory_context=mem_ctx,
            memory_enabled=mem_enabled,
            memory_auto_save=mem_auto,
            memory_read_only=is_ephemeral,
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
        extract_conv_id: str | None = None
        title_payload: tuple[str, str, str] | None = None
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
                st_upd = dict(snap.state_update)
                if "synced_ord" in st_upd:
                    cur_asst = self.q1("SELECT ord FROM messages WHERE id=?", (meta["asst_msg_id"],))
                    if cur_asst and cur_asst.get("ord") is not None:
                        st_upd["synced_ord"] = max(int(st_upd.get("synced_ord") or 0), int(cur_asst["ord"]))
                meta["last_state"] = dict(snap.state_update)
                self.db.execute(
                    "INSERT OR REPLACE INTO agent_state VALUES(?,?,?)",
                    (meta["conv_id"], engine.id, json.dumps(st_upd, ensure_ascii=False)),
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
                final_stats = enrich_stats_with_cost(
                    snap.stats or {},
                    fallback_model=str(run_row.get("model") or ""),
                    group_override=self.get_modelflare_group(),
                ) or {}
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
                        json.dumps(final_stats, ensure_ascii=False),
                        snap.error,
                        meta["asst_msg_id"],
                    ),
                )
                self.db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (now, meta["conv_id"]))
                conv_meta_usage = self.q1(
                    "SELECT COALESCE(ephemeral, 0) AS ephemeral FROM conversations WHERE id=?",
                    (meta["conv_id"],),
                )
                usage_src = "schedule" if run_row.get("is_scheduled") else ("side_chat" if (conv_meta_usage and conv_meta_usage.get("ephemeral")) else "chat")
                self.record_api_usage(
                    source=usage_src,
                    model=str(final_stats.get("model") or run_row.get("model") or ""),
                    input_tokens=int(final_stats.get("input_tokens") or 0),
                    cached_input_tokens=int(final_stats.get("cached_input_tokens") or 0),
                    output_tokens=int(final_stats.get("output_tokens") or 0),
                    cost_usd=float(final_stats.get("cost_usd") or 0.0),
                    estimated=bool(final_stats.get("cost_estimated")),
                    conv_id=meta["conv_id"],
                    run_id=run_id,
                    msg_id=meta["asst_msg_id"],
                    created_at=now,
                )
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
                if snap.status == "done" and not run_row.get("is_scheduled"):
                    conv_meta = self.q1(
                        "SELECT COALESCE(ephemeral, 0) AS ephemeral, COALESCE(title_source, 'default') AS title_source FROM conversations WHERE id=?",
                        (meta["conv_id"],),
                    )
                    is_ephem = bool(conv_meta and conv_meta.get("ephemeral"))
                    wrote_memory = any(
                        any(k in str(st.get("name") or "").lower() for k in ("save_memory", "delete_memory", "update_memory"))
                        for st in steps
                    )
                    if not is_ephem and not wrote_memory:
                        extract_conv_id = meta["conv_id"]
                    if not is_ephem and conv_meta and conv_meta.get("title_source") == "default":
                        first_u = self.q1(
                            "SELECT content FROM messages WHERE conv_id=? AND role='user' ORDER BY ord ASC LIMIT 1",
                            (meta["conv_id"],),
                        )
                        u_txt = str((first_u or {}).get("content") or "")
                        if u_txt or content:
                            title_payload = (meta["conv_id"], u_txt, content)

        if bark_payload is not None:
            try:
                self._dispatch_bark_for_run(*bark_payload)
            except Exception:
                log(traceback.format_exc())
        if extract_conv_id:
            try:
                schedule_extraction(self, extract_conv_id, run_id=run_id)
            except Exception:
                log(traceback.format_exc())
        if title_payload is not None:
            try:
                schedule_title_generation(self, title_payload[0], title_payload[1], assistant_text=title_payload[2])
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

    def recall_queued_run(self, run_id: str) -> tuple[int, dict]:
        """真正撤回尚未开始的排队任务：移除 run 与对应消息气泡，返回原文供前端回填输入框。"""
        with self.lock:
            run = self.q1("SELECT * FROM runs WHERE id=?", (run_id,))
            if not run:
                return 404, {"error": {"message": "找不到这条排队任务。"}}
            if run["status"] != "queued":
                return 409, {"error": {"message": "这条消息已经开始执行，无法撤回。"}}

            conv_id = run["conv_id"]
            asst_msg = self.q1("SELECT * FROM messages WHERE id=?", (run["asst_msg_id"],))
            user_msg = None
            recalled_text = str(run.get("user_text") or "")
            recalled_atts: list[dict] = []
            if asst_msg is not None:
                prev_ord = int(asst_msg.get("ord") or 0) - 1
                if prev_ord >= 1:
                    cand = self.q1(
                        "SELECT * FROM messages WHERE conv_id=? AND ord=? AND role='user'",
                        (conv_id, prev_ord),
                    )
                    if cand:
                        user_msg = cand
                        if not recalled_text:
                            recalled_text = str(cand.get("content") or "")
                        recalled_atts = _loads_json(cand.get("attachments_json"), [])

            self.db.execute("DELETE FROM events WHERE run_id=?", (run_id,))
            self.db.execute("DELETE FROM runs WHERE id=?", (run_id,))
            if asst_msg is not None:
                self.db.execute("DELETE FROM messages WHERE id=?", (asst_msg["id"],))
            if user_msg is not None:
                self.db.execute("DELETE FROM messages WHERE id=?", (user_msg["id"],))
            self.db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (time.time(), conv_id))

            return 200, {
                "ok": True,
                "conv_id": conv_id,
                "run_id": run_id,
                "user_msg_id": user_msg["id"] if user_msg else None,
                "asst_msg_id": asst_msg["id"] if asst_msg else run["asst_msg_id"],
                "text": recalled_text,
                "attachments": recalled_atts,
            }

    def _resolve_input_files(self, attachments_json: str | None) -> list[InputFile]:
        att_ids = _loads_json(attachments_json, [])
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
        return input_files

    async def send_queued_now(self, run_id: str) -> tuple[int, dict]:
        """直接发送排队消息：优先原生中途注入（不打断当前任务），不支持时置顶排队顺位。"""
        with self.lock:
            run = self.q1("SELECT * FROM runs WHERE id=?", (run_id,))
            if not run:
                return 404, {"error": {"message": "找不到这条排队任务。"}}
            if run["status"] != "queued":
                return 200, {"ok": True, "mode": "already_started", "status": run["status"], "conv_id": run["conv_id"], "run_id": run_id}
            conv_id = run["conv_id"]
            active_run = self.q1(
                "SELECT * FROM runs WHERE conv_id=? AND status='running' ORDER BY created_at LIMIT 1",
                (conv_id,),
            )
            active_meta = self.live_runs.get(active_run["id"]) if active_run else None
            steer_text = str(run.get("user_text") or "").strip()
            input_files = self._resolve_input_files(run.get("attachments_json"))

        if active_run and active_meta:
            steered = await active_meta["engine"].steer(active_meta["task_id"], steer_text, input_files)
            if steered:
                with self.lock:
                    fresh = self.q1("SELECT * FROM runs WHERE id=?", (run_id,))
                    if not fresh or fresh["status"] != "queued":
                        return 200, {"ok": True, "mode": "steered", "conv_id": conv_id, "run_id": run_id, "target_run_id": active_run["id"]}
                    asst_msg = self.q1("SELECT * FROM messages WHERE id=?", (fresh["asst_msg_id"],))
                    user_msg = None
                    if asst_msg is not None:
                        prev_ord = int(asst_msg.get("ord") or 0) - 1
                        if prev_ord >= 1:
                            user_msg = self.q1(
                                "SELECT * FROM messages WHERE conv_id=? AND ord=? AND role='user'",
                                (conv_id, prev_ord),
                            )
                    self.db.execute("DELETE FROM events WHERE run_id=?", (run_id,))
                    self.db.execute("DELETE FROM runs WHERE id=?", (run_id,))
                    if asst_msg is not None:
                        self.db.execute("DELETE FROM messages WHERE id=?", (asst_msg["id"],))
                    if user_msg is not None:
                        all_msgs = self.q(
                            "SELECT id FROM messages WHERE conv_id=? ORDER BY ord ASC, created_at ASC",
                            (conv_id,),
                        )
                        ids = [r["id"] for r in all_msgs if r["id"] != user_msg["id"]]
                        try:
                            insert_idx = ids.index(active_run["asst_msg_id"])
                            ids.insert(insert_idx, user_msg["id"])
                        except ValueError:
                            ids.append(user_msg["id"])
                        for new_ord, mid in enumerate(ids, start=1):
                            self.db.execute("UPDATE messages SET ord=? WHERE id=?", (new_ord, mid))
                    self.db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (time.time(), conv_id))
                return 200, {
                    "ok": True,
                    "mode": "steered",
                    "conv_id": conv_id,
                    "run_id": run_id,
                    "target_run_id": active_run["id"],
                    "removed_asst_msg_id": asst_msg["id"] if asst_msg else fresh["asst_msg_id"],
                    "moved_user_msg_id": user_msg["id"] if user_msg else None,
                }

        # 回退方案：不打断当前运行，将此条置顶到队首，待当前完成后第一时间执行
        should_start = False
        with self.lock:
            fresh = self.q1("SELECT * FROM runs WHERE id=?", (run_id,))
            if not fresh or fresh["status"] != "queued":
                return 200, {"ok": True, "mode": "already_started", "conv_id": conv_id, "run_id": run_id}
            min_row = self.q1("SELECT MIN(created_at) AS min_t FROM runs WHERE conv_id=? AND status='queued'", (conv_id,))
            new_created = min(float(fresh["created_at"] or time.time()), float((min_row or {}).get("min_t") or time.time())) - 1.0
            self.db.execute(
                "UPDATE runs SET created_at=?, progress_text='已置顶，当前步骤完成后立即执行…', rev=COALESCE(rev,1)+1 WHERE id=?",
                (new_created, run_id),
            )
            still_running = self.q1("SELECT id FROM runs WHERE conv_id=? AND status='running'", (conv_id,))
            should_start = not bool(still_running)
        if should_start:
            self.start_next(conv_id)
        return 200, {"ok": True, "mode": "prioritized", "conv_id": conv_id, "run_id": run_id}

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
            "stats": enrich_stats_with_cost(
                _loads_json(m.get("stats_json"), None) or None,
                fallback_model=str(m.get("model") or ""),
                group_override=self.get_modelflare_group(),
            ),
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
        ok_budget, budget_msg = self.check_weekly_budget()
        if not ok_budget:
            return 429, {"error": {"message": budget_msg, "code": "weekly_budget_exceeded"}}

        now = time.time()
        user_id_msg, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        attachments = self.bind_attachments(conv_id, user_id_msg, att_ids)
        if not text and not attachments:
            return 400, {"error": {"message": "找不到有效的附件文件。"}}

        should_gen_title = False
        with self.lock:
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            title_override = str(body.get("title_override") or "").strip()[:60]
            raw_pid = str(body.get("project_id") or "").strip()[:64]
            valid_pid = ""
            if raw_pid and self.q1("SELECT id FROM projects WHERE id=?", (raw_pid,)):
                valid_pid = raw_pid
            if not conv:
                tsrc = "manual" if title_override else "default"
                self.db.execute(
                    "INSERT INTO conversations(id, title, model, created_at, updated_at, ephemeral, parent_conv_id, title_source, project_id) VALUES(?,?,?,?,?,?,?,?,?)",
                    (conv_id, title_override or self._conv_title(text, attachments), model, now, now, ephemeral, parent_conv_id, tsrc, valid_pid),
                )
                if valid_pid:
                    self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, valid_pid))
                if not ephemeral and not title_override and len(text.strip()) >= 4:
                    should_gen_title = True
            else:
                cur_pid = str(conv.get("project_id") or "").strip()
                attach_pid = valid_pid if (valid_pid and not cur_pid) else cur_pid
                if ephemeral and parent_conv_id and not (conv.get("parent_conv_id") or ""):
                    self.db.execute(
                        "UPDATE conversations SET model=?, updated_at=?, parent_conv_id=?, project_id=? WHERE id=?",
                        (model, now, parent_conv_id, attach_pid, conv_id),
                    )
                else:
                    self.db.execute("UPDATE conversations SET model=?, updated_at=?, project_id=? WHERE id=?", (model, now, attach_pid, conv_id))
                if attach_pid:
                    self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, attach_pid))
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
        if should_gen_title:
            try:
                schedule_title_generation(self, conv_id, text, attachments=attachments)
            except Exception:
                log(traceback.format_exc())

        return 200, {
            "conversation": self._conv_out(conv),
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
        ok_budget, budget_msg = self.check_weekly_budget()
        if not ok_budget:
            return 429, {"error": {"message": budget_msg, "code": "weekly_budget_exceeded"}}

        now = time.time()
        new_user_id, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        to_stop: list[tuple[AgentEngine, str]] = []
        regen_title = False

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
                cur_conv = self.q1("SELECT COALESCE(title_source, 'default') AS title_source, COALESCE(ephemeral, 0) AS ephemeral FROM conversations WHERE id=?", (conv_id,))
                if cur_conv and cur_conv.get("title_source") == "manual":
                    self.db.execute("UPDATE conversations SET model=?, updated_at=? WHERE id=?", (model, now, conv_id))
                else:
                    new_title = self._conv_title(text, preserved_atts)
                    self.db.execute("UPDATE conversations SET title=?, title_source='default', model=?, updated_at=? WHERE id=?", (new_title, model, now, conv_id))
                    regen_title = bool(not (cur_conv and cur_conv.get("ephemeral")) and len(text.strip()) >= 4)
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
        if regen_title:
            try:
                schedule_title_generation(self, conv_id, text, attachments=preserved_atts)
            except Exception:
                log(traceback.format_exc())

        return 200, {
            "conversation": self._conv_out(conv),
            "user_message": self.message_out(user_m),
            "assistant_message": self.message_out(asst_m),
            "run_id": run_id,
            "truncated_from_ord": target_ord,
        }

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
        if should_gen_title:
            try:
                schedule_title_generation(self, conv_id, text, attachments=attachments)
            except Exception:
                log(traceback.format_exc())

        return 200, {
            "conversation": self._conv_out(conv),
            "assistant_message": self.message_out(asst_m),
            "run_id": run_id,
        }

    def list_conversations(self):
        rows = self.q(
            """SELECT c.*,
               (SELECT COUNT(*) FROM runs r WHERE r.conv_id=c.id AND r.status IN ('running','queued')) AS running,
               (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.role != 'artifact_event' AND m.content != '' ORDER BY ord DESC LIMIT 1) AS preview
               FROM conversations c WHERE COALESCE(c.ephemeral, 0) = 0 ORDER BY COALESCE(c.pinned, 0) DESC, updated_at DESC LIMIT 500"""
        )
        for r in rows:
            r["running"] = bool(r["running"])
            r["pinned"] = bool(r.get("pinned"))
            r["project_id"] = str(r.get("project_id") or "")
            r["preview"] = (r["preview"] or "")[:120]
        return rows

    def get_conversation(self, conv_id: str):
        conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
        if not conv:
            return None
        msgs = self.q("SELECT * FROM messages WHERE conv_id=? AND role != 'artifact_event' ORDER BY ord", (conv_id,))
        return {"conversation": self._conv_out(conv), "messages": [self.message_out(m) for m in msgs]}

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

    def read_memories(self, user_id: str = "admin") -> tuple[str, bool]:
        return get_store(user_id).read_memories_text()

    def search_memory(self, user_id: str = "admin", query: str = "", category: str = "", limit: int = 12) -> tuple[str, bool]:
        return get_store(user_id).search_memory_text(query=query, category=category, limit=limit)

    def save_memory(self, user_id: str = "admin", content: str = "", category: str = "profile", memory_id: str = "", source_conv_id: str = "") -> tuple[str, bool]:
        return get_store(user_id).save_memory_text(content=content, category=category, memory_id=memory_id, source_conv_id=source_conv_id)

    def delete_memory(self, user_id: str = "admin", memory_id: str = "") -> tuple[str, bool]:
        return get_store(user_id).delete_memory_text(memory_id=memory_id)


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
