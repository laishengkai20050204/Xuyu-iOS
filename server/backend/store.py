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
from engines._common import clean_thinking_text

from .artifacts_store import ArtifactsMixin
from .auth import REGISTRY
from .config import (
    USERS_DIR,
    VOICE_EFFORT,
    VOICE_FAST_ENABLED,
    VOICE_MODEL,
    VOICE_SLOW_EFFORT,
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
from .run_engine import RunEngineMixin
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
    RunEngineMixin,
):
    def __init__(self, user_id: str):
        self.user_id = user_id
        self.root_dir = os.path.join(USERS_DIR, user_id)
        self.db_path = os.path.join(self.root_dir, "xuyu.db")
        self.workspaces_root = os.path.join(self.root_dir, "workspaces")
        self.account_artifacts_root = os.path.join(self.root_dir, "account_artifacts")
        self.skills_root = os.path.join(self.root_dir, "skills")
        self.memory_path = os.path.join(self.root_dir, "MEMORY.md")
        self.lock = threading.RLock()
        self.live_runs: dict[str, dict] = {}
        self._init_db()

    def get_disabled_skills(self) -> list[str]:
        row = self.q1("SELECT value FROM user_prefs WHERE key='skills.disabled'")
        if not row:
            return []
        try:
            arr = json.loads(row["value"])
            if isinstance(arr, list):
                return sorted({str(x).strip().lower() for x in arr if str(x).strip()})
        except Exception:
            pass
        return []

    def set_skill_enabled(self, name: str, enabled: bool) -> list[str]:
        slug = (name or "").strip().lower()
        cur = set(self.get_disabled_skills())
        if slug:
            if enabled:
                cur.discard(slug)
            else:
                cur.add(slug)
        ordered = sorted(cur)
        self.x(
            "INSERT OR REPLACE INTO user_prefs(key, value, updated_at) VALUES(?,?,?)",
            ("skills.disabled", json.dumps(ordered, ensure_ascii=False), time.time()),
        )
        return ordered

    def _init_db(self):
        os.makedirs(self.root_dir, exist_ok=True)
        os.makedirs(os.path.join(self.workspaces_root, "_staging"), exist_ok=True)
        os.makedirs(self.account_artifacts_root, exist_ok=True)
        os.makedirs(self.skills_root, exist_ok=True)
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
            ("voice_mode", "INTEGER NOT NULL DEFAULT 0"),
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
            ("execution_mode", "TEXT NOT NULL DEFAULT 'cloud'"),
            ("local_cwd", "TEXT NOT NULL DEFAULT ''"),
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
        out["execution_mode"] = "local" if str(out.get("execution_mode") or "cloud") == "local" else "cloud"
        out["local_cwd"] = str(out.get("local_cwd") or "")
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
    def _clean_trace(trace: list[dict]) -> list[dict]:
        cleaned: list[dict] = []
        for it in trace or []:
            if not isinstance(it, dict):
                continue
            if it.get("kind") == "thinking":
                txt = clean_thinking_text(str(it.get("text") or ""))
                if not txt:
                    continue
                cleaned.append({**it, "text": txt})
            else:
                cleaned.append(it)
        return cleaned

    @staticmethod
    def _synthesize_trace(m: dict) -> list[dict]:
        trace = _loads_json(m.get("trace_json"), [])
        if trace:
            return UserStore._clean_trace(trace)
        out = []
        thinking = clean_thinking_text(m.get("thinking_text") or "")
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
            "trace": self._clean_trace(live_trace) if live_trace is not None else self._synthesize_trace(m),
            "thinking": clean_thinking_text(m.get("thinking_text") or ""),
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
        orig_model = str(body.get("model") or "").strip()
        model = orig_model
        system = str(body.get("system") or "").strip()
        effort = str(body.get("effort") or "").strip().lower()
        voice_mode = 1 if bool(body.get("voice_mode")) else 0
        run_model = orig_model
        if voice_mode == 1:
            if VOICE_FAST_ENABLED:
                effort = VOICE_SLOW_EFFORT or "low"
                # 保留用户选择的旗舰模型供慢脑升级调用；快脑内部使用 VOICE_FAST_MODEL
                run_model = orig_model
            else:
                effort = VOICE_EFFORT or "none"
                if VOICE_MODEL:
                    run_model = VOICE_MODEL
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
        profile = REGISTRY.get(self.user_id)
        can_local = bool(profile and profile.tools_mode == "full")
        req_exec_mode = str(body.get("execution_mode") or "").strip().lower()
        new_exec_mode = "local" if (can_local and req_exec_mode == "local") else "cloud"
        req_local_cwd = str(body.get("local_cwd") or "").strip()[:500]
        with self.lock:
            conv = self.q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
            title_override = str(body.get("title_override") or "").strip()[:60]
            raw_pid = str(body.get("project_id") or "").strip()[:64]
            valid_pid = ""
            if raw_pid and self.q1("SELECT id FROM projects WHERE id=?", (raw_pid,)):
                valid_pid = raw_pid
            if not conv:
                tsrc = "manual" if title_override else "default"
                init_local_cwd = req_local_cwd if new_exec_mode == "local" else ""
                self.db.execute(
                    "INSERT INTO conversations(id, title, model, created_at, updated_at, ephemeral, parent_conv_id, title_source, project_id, execution_mode, local_cwd) VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    (conv_id, title_override or self._conv_title(text, attachments), model, now, now, ephemeral, parent_conv_id, tsrc, valid_pid, new_exec_mode, init_local_cwd),
                )
                if valid_pid:
                    self.db.execute("UPDATE projects SET updated_at=? WHERE id=?", (now, valid_pid))
                if not ephemeral and not title_override and len(text.strip()) >= 4:
                    should_gen_title = True
            else:
                cur_pid = str(conv.get("project_id") or "").strip()
                attach_pid = valid_pid if (valid_pid and not cur_pid) else cur_pid
                cur_exec_mode = "local" if str(conv.get("execution_mode") or "cloud") == "local" else "cloud"
                cur_local_cwd = str(conv.get("local_cwd") or "")
                next_local_cwd = req_local_cwd if (cur_exec_mode == "local" and req_local_cwd) else cur_local_cwd
                if ephemeral and parent_conv_id and not (conv.get("parent_conv_id") or ""):
                    self.db.execute(
                        "UPDATE conversations SET model=?, updated_at=?, parent_conv_id=?, project_id=?, local_cwd=? WHERE id=?",
                        (model, now, parent_conv_id, attach_pid, next_local_cwd, conv_id),
                    )
                else:
                    self.db.execute(
                        "UPDATE conversations SET model=?, updated_at=?, project_id=?, local_cwd=? WHERE id=?",
                        (model, now, attach_pid, next_local_cwd, conv_id),
                    )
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
                (asst_id, conv_id, n + 2, "assistant", "", status, run_model, run_id, now),
            )
            self.db.execute(
                "INSERT INTO runs(id, conv_id, asst_msg_id, model, request, status, error, created_at, finished_at, "
                "user_text, system, attachments_json, progress_text, step_count, rev, effort, referenced_artifacts_json, client_device, is_scheduled, voice_mode) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,1,?,?,?,?,?)",
                (run_id, conv_id, asst_id, run_model, None, status, None, now, None, text, system, att_id_json, progress_init, effort, ref_art_json, client_device, 1 if body.get("is_scheduled") else 0, voice_mode),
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
        orig_model = str(body.get("model") or "").strip()
        model = orig_model
        system = str(body.get("system") or "").strip()
        effort = str(body.get("effort") or "").strip().lower()
        voice_mode = 1 if bool(body.get("voice_mode")) else 0
        run_model = orig_model
        if voice_mode == 1:
            if VOICE_FAST_ENABLED:
                effort = VOICE_SLOW_EFFORT or "low"
                # 保留用户选择的旗舰模型供慢脑升级调用；快脑内部使用 VOICE_FAST_MODEL
                run_model = orig_model
            else:
                effort = VOICE_EFFORT or "none"
                if VOICE_MODEL:
                    run_model = VOICE_MODEL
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
        ok_budget, budget_msg = self.check_weekly_budget()
        if not ok_budget:
            return 429, {"error": {"message": budget_msg, "code": "weekly_budget_exceeded"}}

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
            "conversation": self._conv_out(conv),
            "assistant_message": self.message_out(asst_m),
            "run_id": run_id,
        }

    def conversations_etag(self) -> str:
        """基于会话列表元数据与运行状态生成轻量 ETag，避免前台 13s 轮询反复回传全量 JSON。"""
        rows = self.q(
            """SELECT c.id, c.title, c.updated_at, COALESCE(c.pinned, 0) AS pinned,
                      COALESCE(c.project_id, '') AS project_id,
                      COALESCE(c.execution_mode, 'cloud') AS execution_mode,
                      (SELECT COUNT(*) FROM runs r WHERE r.conv_id=c.id AND r.status IN ('running','queued')) AS running
               FROM conversations c
               WHERE COALESCE(c.ephemeral, 0) = 0
               ORDER BY COALESCE(c.pinned, 0) DESC, updated_at DESC
               LIMIT 500"""
        )
        parts = [
            f"{r['id']}|{r['title']}|{r['updated_at']}|{r['pinned']}|{r['project_id']}|{r['execution_mode']}|{int(bool(r['running']))}"
            for r in rows
        ]
        import hashlib
        digest = hashlib.sha1("\n".join(parts).encode("utf-8", errors="ignore")).hexdigest()[:20]
        return f'"cv-{len(rows)}-{digest}"'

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
            r["execution_mode"] = "local" if str(r.get("execution_mode") or "cloud") == "local" else "cloud"
            r["local_cwd"] = str(r.get("local_cwd") or "")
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
