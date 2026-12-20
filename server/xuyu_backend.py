#!/usr/bin/env python3
"""絮语后端 v2.4：极简内部智能体（submit/query/stop）+ 双向同步 Artifact 状态表 + 提问表单续跑。

新增接口（v2.4）：
  PATCH  /v2/artifacts/{id}/state                同步交互式 Artifact 状态（checklist / HTML / 表单草稿）
  POST   /v2/artifacts/{id}/submit               提交表单或交互式 HTML 结果，锁定并自动续跑智能体会话
"""
from __future__ import annotations

import asyncio
import hashlib
import hmac
import json
import mimetypes
import os
import re
import shutil
import sqlite3
import struct
import sys
import threading
import time
import traceback
import unicodedata
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlsplit

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from agents import AgentEngine, AgentInput, AgentSnapshot, ArtifactRef, InputFile, build_agents

os.environ.pop("AGENT_API_KEY", None)
ACCESS = os.environ.pop("XUYU_ACCESS_CODE").strip()
os.environ.pop("ATOMIC_SERVE_KEY", None)

LISTEN = ("127.0.0.1", int(os.getenv("XUYU_PORT", "8095")))
DB_PATH = os.getenv("XUYU_DB", "/var/lib/xuyu/xuyu.db")
WORKSPACES_ROOT = os.getenv("XUYU_WORKSPACES", os.path.join(os.path.dirname(DB_PATH), "workspaces"))
MEMORY_PATH = os.getenv("XUYU_MEMORY", os.path.join(os.path.dirname(DB_PATH), "MEMORY.md"))
MAX_JSON_BODY = 20 * 1024 * 1024
MAX_UPLOAD_BYTES = int(os.getenv("XUYU_MAX_UPLOAD", str(100 * 1024 * 1024)))
WATCH_INTERVAL = 0.5


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def strip_hidden(s: str) -> str:
    return "".join(ch for ch in s if unicodedata.category(ch) != "Cf" or ch == "\u200d")


def safe_filename(name: str) -> str:
    name = os.path.basename((name or "").replace("\\", "/")).strip()
    name = re.sub(r"[\x00-\x1f<>:\"/\\|?*]+", "_", name)
    name = name.strip(". ")
    if not name:
        return "file"
    if len(name) > 120:
        stem, ext = os.path.splitext(name)
        name = stem[:100] + ext[:20]
    return name


def infer_kind(mime: str, name: str) -> str:
    m = (mime or "").lower().split(";")[0].strip()
    ext = os.path.splitext(name or "")[1].lower()
    if m == "image/svg+xml" or ext == ".svg":
        return "svg"
    if m.startswith("image/") or ext in (".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic", ".bmp"):
        return "image"
    if m == "text/html" or ext in (".html", ".htm"):
        return "html"
    if m == "application/pdf" or ext == ".pdf":
        return "pdf"
    if m.startswith("audio/") or ext in (".mp3", ".m4a", ".wav", ".aac", ".ogg", ".flac"):
        return "audio"
    if m.startswith("video/") or ext in (".mp4", ".mov", ".m4v", ".webm", ".mkv"):
        return "video"
    return "file"


def probe_image_size(path: str) -> dict:
    try:
        with open(path, "rb") as f:
            head = f.read(32)
            if len(head) >= 24 and head[:8] == b"\x89PNG\r\n\x1a\n":
                w, h = struct.unpack(">II", head[16:24])
                return {"width": w, "height": h}
            if len(head) >= 10 and head[:6] in (b"GIF87a", b"GIF89a"):
                w, h = struct.unpack("<HH", head[6:10])
                return {"width": w, "height": h}
            if len(head) >= 30 and head[:4] == b"RIFF" and head[8:12] == b"WEBP":
                chunk = head[12:16]
                if chunk == b"VP8X" and len(head) >= 30:
                    w = 1 + int.from_bytes(head[24:27], "little")
                    h = 1 + int.from_bytes(head[27:30], "little")
                    return {"width": w, "height": h}
                if chunk == b"VP8 " and len(head) >= 30:
                    w = struct.unpack("<H", head[26:28])[0] & 0x3FFF
                    h = struct.unpack("<H", head[28:30])[0] & 0x3FFF
                    return {"width": w, "height": h}
                if chunk == b"VP8L" and len(head) >= 25:
                    b0, b1, b2, b3 = head[21:25]
                    w = 1 + (((b1 & 0x3F) << 8) | b0)
                    h = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6))
                    return {"width": w, "height": h}
            if head[:2] == b"\xff\xd8":
                f.seek(2)
                while True:
                    marker_start = f.read(1)
                    if not marker_start:
                        break
                    if marker_start != b"\xff":
                        continue
                    marker = f.read(1)
                    while marker == b"\xff":
                        marker = f.read(1)
                    if not marker:
                        break
                    m = marker[0]
                    if m in (0xD8, 0xD9, 0x01) or (0xD0 <= m <= 0xD7):
                        continue
                    size_bytes = f.read(2)
                    if len(size_bytes) < 2:
                        break
                    seg_len = struct.unpack(">H", size_bytes)[0]
                    if m in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
                        sof = f.read(5)
                        if len(sof) == 5:
                            h, w = struct.unpack(">HH", sof[1:5])
                            return {"width": w, "height": h}
                        break
                    f.seek(max(0, seg_len - 2), 1)
    except Exception:
        pass
    return {}


def ensure_workspace(conv_id: str) -> tuple[str, str, str, str]:
    ws = os.path.join(WORKSPACES_ROOT, conv_id)
    inbox = os.path.join(ws, "inbox")
    outbox = os.path.join(ws, "outbox")
    scratch = os.path.join(ws, "scratch")
    for d in (ws, inbox, outbox, scratch):
        os.makedirs(d, exist_ok=True)
    return ws, inbox, outbox, scratch


def _loads_json(raw, default):
    if not raw:
        return default
    try:
        return json.loads(raw)
    except ValueError:
        return default


def file_dto(row: dict, art_row: dict | None = None) -> dict:
    meta = _loads_json(row.get("meta_json"), {})
    out = {
        "id": row["id"],
        "kind": row["kind"],
        "title": meta.get("title") or row["name"],
        "name": row["name"],
        "mime": row["mime"],
        "size": row["size"],
        "url": f"/v2/files/{row['id']}",
        "meta": meta,
    }
    if art_row is not None:
        out["mode"] = art_row["mode"]
        out["status"] = art_row["status"]
        out["state"] = _loads_json(art_row.get("state_json"), {})
        out["state_rev"] = int(art_row.get("state_rev") or 1)
        if art_row.get("submit_label"):
            out["submit_label"] = art_row["submit_label"]
    return out


# ================= 数据库 =================

db_lock = threading.RLock()
db = None


def db_init():
    global db
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    os.makedirs(os.path.join(WORKSPACES_ROOT, "_staging"), exist_ok=True)
    db = sqlite3.connect(DB_PATH, check_same_thread=False, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=NORMAL")
    db.executescript("""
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
    """)

    run_cols = {r[1] for r in db.execute("PRAGMA table_info(runs)")}
    for col, typ in (
        ("user_text", "TEXT"),
        ("system", "TEXT"),
        ("started_at", "REAL"),
        ("attachments_json", "TEXT DEFAULT '[]'"),
        ("progress_text", "TEXT DEFAULT ''"),
        ("step_count", "INTEGER DEFAULT 0"),
        ("rev", "INTEGER DEFAULT 1"),
        ("effort", "TEXT DEFAULT ''"),
    ):
        if col not in run_cols:
            db.execute(f"ALTER TABLE runs ADD COLUMN {col} {typ}")

    msg_cols = {r[1] for r in db.execute("PRAGMA table_info(messages)")}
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
            db.execute(f"ALTER TABLE messages ADD COLUMN {col} {typ}")


def q(sql, args=()):
    with db_lock:
        return [dict(r) for r in db.execute(sql, args).fetchall()]


def q1(sql, args=()):
    rows = q(sql, args)
    return rows[0] if rows else None


def x(sql, args=()):
    with db_lock:
        db.execute(sql, args)


def cleanup_staging():
    cutoff = time.time() - 86400
    stale = q("SELECT id, rel_path FROM files WHERE msg_id IS NULL AND direction='input' AND created_at < ?", (cutoff,))
    for f in stale:
        abs_p = os.path.join(WORKSPACES_ROOT, f["rel_path"])
        try:
            if os.path.exists(abs_p):
                os.remove(abs_p)
        except OSError:
            pass
        x("DELETE FROM files WHERE id=?", (f["id"],))


# ================= 双向 Artifact 状态存储辅助 =================

def register_stateful_artifact(
    aid: str,
    conv_id: str,
    msg_id: str,
    kind: str,
    mode: str,
    title: str,
    file_id: str | None = None,
    spec: dict | None = None,
    initial_state: dict | None = None,
    submit_label: str = "",
) -> dict:
    now = time.time()
    with db_lock:
        db.execute(
            """INSERT OR IGNORE INTO artifacts(
                   id, conv_id, msg_id, kind, mode, title, file_id,
                   spec_json, state_json, state_rev, seen_rev, status, submit_label, created_at, updated_at)
               VALUES(?,?,?,?,?,?,?,?,?,1,1,'open',?,?,?)""",
            (
                aid, conv_id, msg_id, kind, mode, title, file_id,
                json.dumps(spec or {}, ensure_ascii=False),
                json.dumps(initial_state or {}, ensure_ascii=False),
                submit_label or "",
                now, now,
            ),
        )
        row = dict(db.execute("SELECT * FROM artifacts WHERE id=?", (aid,)).fetchone())
    return row


def merge_artifact_states(msg_id: str, artifacts: list[dict], cards: list[dict]) -> tuple[list[dict], list[dict]]:
    rows = q("SELECT * FROM artifacts WHERE msg_id=?", (msg_id,))
    if not rows:
        return artifacts, cards
    by_id = {r["id"]: r for r in rows}

    merged_arts = []
    for a in artifacts:
        a2 = dict(a)
        r = by_id.get(a2.get("id"))
        if r:
            a2["mode"] = r["mode"]
            a2["status"] = r["status"]
            a2["state"] = _loads_json(r.get("state_json"), {})
            a2["state_rev"] = int(r.get("state_rev") or 1)
            if r.get("submit_label"):
                a2["submit_label"] = r["submit_label"]
        merged_arts.append(a2)

    merged_cards = []
    for c in cards:
        c2 = dict(c)
        r = by_id.get(c2.get("id"))
        if r:
            c2["mode"] = r["mode"]
            c2["status"] = r["status"]
            c2["state"] = _loads_json(r.get("state_json"), {})
            c2["state_rev"] = int(r.get("state_rev") or 1)
            if r.get("submit_label"):
                c2["submit_label"] = r["submit_label"]
        merged_cards.append(c2)

    return merged_arts, merged_cards


def format_artifact_submission(art_row: dict, state: dict, custom_summary: str) -> str:
    title = art_row.get("title") or "交互提交"
    if custom_summary:
        body = custom_summary.strip()
        if state:
            raw_json = json.dumps(state, ensure_ascii=False)
            if len(raw_json) <= 1500:
                return f"{body}\n\n（来源：{title}，数据：`{raw_json}`）"
        return body

    spec = _loads_json(art_row.get("spec_json"), {})
    fields = spec.get("fields") if isinstance(spec, dict) else None
    lines = [f"【{title}】"]
    if isinstance(fields, list) and fields:
        for f in fields:
            fid = f.get("id")
            if fid not in state:
                continue
            val = state[fid]
            label = f.get("label") or fid
            unit = f.get("unit") or ""
            if isinstance(val, list):
                disp = "、".join(str(x) for x in val) if val else "（未选）"
            elif isinstance(val, bool):
                disp = "是" if val else "否"
            elif isinstance(val, float) and val.is_integer():
                disp = f"{int(val)}{unit}"
            else:
                disp = f"{val}{unit}"
            lines.append(f"- {label}：{disp}")
    else:
        for k, v in state.items():
            lines.append(f"- {k}：{json.dumps(v, ensure_ascii=False) if isinstance(v, (dict, list)) else v}")
    return "\n".join(lines)


# ================= 活跃运行登记与后台巡检 =================

AGENTS: list[AgentEngine] = []
LOOP = asyncio.new_event_loop()
live_runs: dict[str, dict] = {}


def agent_for(model: str) -> AgentEngine:
    return next(a for a in AGENTS if a.handles(model))


class TaskInspector:
    @staticmethod
    def _ago(t):
        if not t:
            return "?"
        s = int(time.time() - t)
        if s < 60:
            return f"{s}秒"
        if s < 3600:
            return f"{s // 60}分{s % 60}秒"
        return f"{s // 3600}小时{s % 3600 // 60}分"

    def describe_tasks(self, current_task=None, brief=False):
        with db_lock:
            cur_run_id = next((rid for rid, meta in live_runs.items() if meta.get("task_id") == current_task), None)
        rows = q(
            """SELECT r.id, r.status, r.model, r.created_at, r.started_at, r.finished_at,
                      r.user_text, r.progress_text, c.title
               FROM runs r LEFT JOIN conversations c ON c.id=r.conv_id
               WHERE r.status IN ('running','queued') OR r.finished_at > ?
               ORDER BY r.created_at DESC LIMIT 20""",
            (time.time() - 6 * 3600,),
        )
        if brief:
            active_rows = [r for r in rows if r["status"] in ("running", "queued") and r["id"] != cur_run_id]
            return "\n".join(
                f"- 「{r['title']}」{'在跑' if r['status'] == 'running' else '排队中'}，"
                f"已 {self._ago(r['started_at'] or r['created_at'])}：{(r['user_text'] or '')[:40]}"
                for r in active_rows
            )
        lines = []
        for r in rows:
            mark = "（就是你现在这条）" if r["id"] == cur_run_id else ""
            if r["status"] == "running":
                head = f"● 在跑 {self._ago(r['started_at'] or r['created_at'])}"
                if r.get("progress_text"):
                    head += f"（{r['progress_text']}）"
            elif r["status"] == "queued":
                head = "○ 排队中"
            else:
                head = {"done": "✓ 完成", "stopped": "■ 已停止", "error": "✗ 出错"}.get(r["status"], r["status"])
                head += f"（{self._ago(r['finished_at'])}前）"
            lines.append(f"{head} 对话「{r['title']}」{mark} 模型 {r['model']}\n  用户说：{(r['user_text'] or '')[:80]}")
        return "\n".join(lines) or "最近 6 小时没有任务。"

    def task_detail(self, key: str):
        key = key.strip()
        conv = q1("SELECT * FROM conversations WHERE id=?", (key,)) or \
            q1("SELECT * FROM conversations WHERE title LIKE ? ORDER BY updated_at DESC LIMIT 1", (f"%{key}%",))
        if not conv:
            return f"没找到标题包含“{key}”的对话。"
        run = q1("SELECT * FROM runs WHERE conv_id=? ORDER BY created_at DESC LIMIT 1", (conv["id"],))
        if not run:
            return f"对话「{conv['title']}」还没有任务。"
        out = [
            f"对话「{conv['title']}」最近一次任务：{run['status']}，模型 {run['model']}",
            f"用户说：{(run['user_text'] or '')[:300]}",
        ]
        if run.get("progress_text"):
            out.append(f"当前进度：{run['progress_text']}")
        msg = q1("SELECT content, trace_json, steps_json FROM messages WHERE id=?", (run["asst_msg_id"],))
        if msg:
            steps = _loads_json(msg.get("steps_json"), [])
            if steps:
                out.append("步骤：")
                for st in steps[-20:]:
                    out.append(f"  · {st.get('name')} {st.get('detail') or ''}".rstrip())
            if msg.get("content"):
                out.append("回答：" + msg["content"][:1500])
        if run["error"]:
            out.append("错误：" + run["error"])
        return "\n".join(out)


def ingest_artifact_ref(conv_id: str, asst_msg_id: str, ref: ArtifactRef) -> dict | None:
    src = ref.path
    if not src or not os.path.isfile(src):
        return None
    size = os.path.getsize(src)
    if size > MAX_UPLOAD_BYTES:
        return None
    _, _, outbox_dir, _ = ensure_workspace(conv_id)
    orig_name = safe_filename(os.path.basename(src))
    fid = "f_" + uuid.uuid4().hex[:16]
    dst_abs = os.path.join(outbox_dir, f"{fid}_{orig_name}")
    shutil.copy2(src, dst_abs)

    h = hashlib.sha256()
    with open(dst_abs, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    sha = h.hexdigest()

    mime = mimetypes.guess_type(orig_name)[0] or "application/octet-stream"
    kind = ref.kind if ref.kind in ("image", "svg", "html", "pdf", "audio", "video", "file") else infer_kind(mime, orig_name)
    meta = probe_image_size(dst_abs) if kind == "image" else {}
    if ref.title:
        meta["title"] = ref.title
    rel_path = os.path.relpath(dst_abs, WORKSPACES_ROOT)
    now = time.time()
    with db_lock:
        db.execute(
            "INSERT INTO files(id, conv_id, msg_id, direction, kind, name, mime, size, sha256, rel_path, meta_json, created_at) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
            (fid, conv_id, asst_msg_id, "output", kind, orig_name, mime, size, sha, rel_path,
             json.dumps(meta, ensure_ascii=False), now),
        )
        row = dict(db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())

    mode = ref.mode if ref.mode in ("static", "synced", "prompt") else ("synced" if kind == "html" else "static")
    art_row = None
    if mode in ("synced", "prompt") or kind == "html":
        art_row = register_stateful_artifact(
            aid=fid,
            conv_id=conv_id,
            msg_id=asst_msg_id,
            kind=kind,
            mode=mode,
            title=ref.title or orig_name,
            file_id=fid,
            spec={"name": orig_name, "mime": mime},
            initial_state=ref.initial_state,
            submit_label=ref.submit_label,
        )
    return file_dto(row, art_row)


def history_before(conv_id: str, ord_: int) -> list[dict]:
    rows = q(
        "SELECT role, content FROM messages WHERE conv_id=? AND ord<? AND status IN ('done','stopped') "
        "AND content != '' ORDER BY ord",
        (conv_id, ord_),
    )
    return [{"role": r["role"], "content": r["content"]} for r in rows]


async def dispatch_run(run_id: str):
    run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
    if not run:
        return
    conv = q1("SELECT * FROM conversations WHERE id=?", (run["conv_id"],))
    asst = q1("SELECT ord FROM messages WHERE id=?", (run["asst_msg_id"],))
    engine = agent_for(run["model"])

    ws, inbox, outbox, scratch = ensure_workspace(run["conv_id"])
    att_ids = _loads_json(run.get("attachments_json"), [])
    input_files: list[InputFile] = []
    for fid in att_ids:
        row = q1("SELECT * FROM files WHERE id=?", (fid,))
        if row:
            abs_p = os.path.join(WORKSPACES_ROOT, row["rel_path"])
            if os.path.isfile(abs_p):
                input_files.append(InputFile(
                    name=row["name"],
                    path=abs_p,
                    mime=row["mime"],
                    size=row["size"],
                    meta=_loads_json(row.get("meta_json"), {}),
                ))

    st_row = q1("SELECT state FROM agent_state WHERE conv_id=? AND agent=?", (run["conv_id"], engine.id))
    prior_state = _loads_json(st_row["state"], {}) if st_row else {}

    # 收集本对话所有有状态 Artifact 的最新快照与自上轮以来的增量用户变更
    art_rows = q("SELECT * FROM artifacts WHERE conv_id=? ORDER BY updated_at ASC", (run["conv_id"],))
    artifacts_state: dict[str, dict] = {}
    artifact_updates: list[dict] = []
    updated_ids: list[tuple[int, str]] = []
    for ar in art_rows:
        st_obj = _loads_json(ar.get("state_json"), {})
        entry = {
            "id": ar["id"],
            "kind": ar["kind"],
            "mode": ar["mode"],
            "title": ar["title"],
            "status": ar["status"],
            "state_rev": int(ar.get("state_rev") or 1),
            "state": st_obj,
        }
        artifacts_state[ar["id"]] = entry
        if int(ar.get("state_rev") or 1) > int(ar.get("seen_rev") or 1):
            artifact_updates.append(entry)
            updated_ids.append((int(ar.get("state_rev") or 1), ar["id"]))
    if updated_ids:
        with db_lock:
            for rev_val, aid in updated_ids:
                db.execute("UPDATE artifacts SET seen_rev=? WHERE id=?", (rev_val, aid))

    inp = AgentInput(
        session_key=run["conv_id"],
        title=conv["title"] if conv else "新对话",
        text=run["user_text"] or "",
        model=run["model"],
        files=input_files,
        workspace_dir=ws,
        inbox_dir=inbox,
        outbox_dir=outbox,
        scratch_dir=scratch,
        system_prompt=run["system"] or "",
        effort=run.get("effort") or "",
        memory_path=MEMORY_PATH,
        history=history_before(run["conv_id"], (asst or {"ord": 1})["ord"] - 1),
        prior_state=prior_state,
        artifact_updates=artifact_updates,
        artifacts_state=artifacts_state,
    )

    now = time.time()
    x("UPDATE runs SET started_at=?, progress_text='正在启动…', rev=COALESCE(rev,1)+1 WHERE id=?", (now, run_id))
    task_id = await engine.submit(inp)
    with db_lock:
        live_runs[run_id] = {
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


def sync_run(run_id: str) -> tuple[AgentSnapshot | None, list[dict]]:
    next_conv_to_start: str | None = None
    with db_lock:
        meta = live_runs.get(run_id)
        if not meta:
            return None, []
        engine: AgentEngine = meta["engine"]
        task_id: str = meta["task_id"]
        snap = engine.query(task_id)
        if snap is None:
            live_runs.pop(run_id, None)
            return None, []

        run_row = q1("SELECT id, conv_id, asst_msg_id FROM runs WHERE id=?", (run_id,))
        if not run_row:
            live_runs.pop(run_id, None)
            engine.release(task_id)
            return None, []

        if snap.state_update is not None and snap.state_update != meta["last_state"]:
            meta["last_state"] = dict(snap.state_update)
            db.execute(
                "INSERT OR REPLACE INTO agent_state VALUES(?,?,?)",
                (meta["conv_id"], engine.id, json.dumps(snap.state_update, ensure_ascii=False)),
            )

        # 增量登记文件产物
        ingested = meta["ingested_count"]
        if len(snap.artifacts) > ingested:
            for ref in snap.artifacts[ingested:]:
                dto = ingest_artifact_ref(meta["conv_id"], meta["asst_msg_id"], ref)
                if dto:
                    meta["artifacts"].append(dto)
            meta["ingested_count"] = len(snap.artifacts)

        # 增量登记交互式原生卡片（form / checklist）至 artifacts 状态表
        reg_cards = meta["registered_cards"]
        for c in snap.cards:
            cid = c.get("id")
            if not cid or cid in reg_cards:
                continue
            ctype = c.get("type") or "key_value"
            cmode = c.get("mode") or ("prompt" if ctype == "form" else ("synced" if ctype == "checklist" else "static"))
            if cmode in ("synced", "prompt"):
                register_stateful_artifact(
                    aid=cid,
                    conv_id=meta["conv_id"],
                    msg_id=meta["asst_msg_id"],
                    kind=ctype,
                    mode=cmode,
                    title=c.get("title") or "卡片",
                    spec={"fields": c.get("fields") or [], "items": c.get("items") or []},
                    initial_state=c.get("state") or {},
                    submit_label=c.get("submit_label") or "",
                )
            reg_cards.add(cid)

        artifacts_copy = list(meta["artifacts"])
        step_count = sum(1 for it in snap.trace if it.get("kind") == "step")

        if snap.rev != meta["last_rev"] and not snap.is_terminal:
            meta["last_rev"] = snap.rev
            db.execute(
                "UPDATE runs SET progress_text=?, step_count=?, rev=? WHERE id=?",
                (snap.progress, step_count, snap.rev, run_id),
            )

        if snap.is_terminal:
            live_runs.pop(run_id, None)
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
            db.execute(
                "UPDATE runs SET status=?, error=?, finished_at=?, progress_text='', step_count=?, rev=? WHERE id=?",
                (snap.status, snap.error, now, len(steps), snap.rev, run_id),
            )
            db.execute(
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
                    json.dumps(snap.stats or {}, ensure_ascii=False),
                    snap.error,
                    meta["asst_msg_id"],
                ),
            )
            db.execute("UPDATE conversations SET updated_at=? WHERE id=?", (now, meta["conv_id"]))
            engine.release(task_id)
            next_conv_to_start = meta["conv_id"]

    if next_conv_to_start:
        LOOP.call_soon_threadsafe(start_next, next_conv_to_start)
    return snap, artifacts_copy


async def watch_active_runs():
    while True:
        await asyncio.sleep(WATCH_INTERVAL)
        with db_lock:
            rids = list(live_runs.keys())
        for rid in rids:
            try:
                sync_run(rid)
            except Exception:
                log(traceback.format_exc())


def start_next(conv_id: str):
    nxt = q1("SELECT id FROM runs WHERE conv_id=? AND status='queued' ORDER BY created_at LIMIT 1", (conv_id,))
    if nxt and not q1("SELECT id FROM runs WHERE conv_id=? AND status='running'", (conv_id,)):
        with db_lock:
            db.execute("UPDATE runs SET status='running', progress_text='正在启动…', rev=COALESCE(rev,1)+1 WHERE id=?", (nxt["id"],))
            db.execute("UPDATE messages SET status='running' WHERE run_id=?", (nxt["id"],))
        LOOP.create_task(dispatch_run(nxt["id"]))


async def request_stop(run_id: str):
    run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
    if not run:
        return
    if run["status"] == "queued":
        with db_lock:
            db.execute("UPDATE runs SET status='stopped', finished_at=?, progress_text='', rev=COALESCE(rev,1)+1 WHERE id=?",
                       (time.time(), run_id))
            db.execute("UPDATE messages SET status='stopped', content='（已取消）' WHERE id=?", (run["asst_msg_id"],))
        return
    with db_lock:
        meta = live_runs.get(run_id)
    if meta:
        await meta["engine"].stop(meta["task_id"])


def submit_coro(coro):
    return asyncio.run_coroutine_threadsafe(coro, LOOP)


def recover_after_restart():
    now = time.time()
    interrupted = q("SELECT id, asst_msg_id, conv_id FROM runs WHERE status='running'")
    for r in interrupted:
        err = "服务器重启，这条回复被中断了，请重发一次。"
        with db_lock:
            db.execute("UPDATE runs SET status='error', error=?, finished_at=?, progress_text='' WHERE id=?", (err, now, r["id"]))
            db.execute("UPDATE messages SET status='error', error_text=? WHERE id=?", (err, r["asst_msg_id"]))
    for c in q("SELECT DISTINCT conv_id FROM runs WHERE status='queued'"):
        LOOP.call_soon_threadsafe(start_next, c["conv_id"])


# ================= 对话与消息序列化 =================

def conv_title(text: str, attachments: list[dict]) -> str:
    t = " ".join(text.split())[:24]
    if t:
        return t
    if attachments:
        return f"文件：{attachments[0]['name']}"[:24]
    return "新对话"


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


def message_out(m: dict) -> dict:
    run = q1("SELECT status, error, progress_text, step_count, started_at, created_at FROM runs WHERE id=?", (m["run_id"],)) if m.get("run_id") else None
    progress = None
    live_trace = None
    live_artifacts = None
    live_cards = None

    if m.get("run_id") and run and run["status"] in ("running", "queued"):
        snap, arts = sync_run(m["run_id"])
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
            fresh_m = q1("SELECT * FROM messages WHERE id=?", (m["id"],))
            if fresh_m:
                m = fresh_m
            run = q1("SELECT status, error, progress_text, step_count, started_at, created_at FROM runs WHERE id=?", (m["run_id"],))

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
    arts, cards = merge_artifact_states(m["id"], arts, cards)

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
        "trace": live_trace if live_trace is not None else _synthesize_trace(m),
        "thinking": m.get("thinking_text") or "",
        "stats": _loads_json(m.get("stats_json"), None) or None,
        "error": error_text,
        "progress": progress,
    }


def bind_attachments(conv_id: str, msg_id: str, file_ids: list) -> list[dict]:
    if not file_ids:
        return []
    _, inbox, _, _ = ensure_workspace(conv_id)
    bound = []
    seen = set()
    for fid in file_ids:
        if not isinstance(fid, str) or fid in seen:
            continue
        seen.add(fid)
        row = q1("SELECT * FROM files WHERE id=? AND direction='input'", (fid,))
        if not row:
            continue
        rel = row["rel_path"]
        abs_cur = os.path.join(WORKSPACES_ROOT, rel)
        target_name = f"{fid}_{safe_filename(row['name'])}"
        abs_target = os.path.join(inbox, target_name)
        if os.path.exists(abs_cur) and os.path.abspath(abs_cur) != os.path.abspath(abs_target):
            shutil.move(abs_cur, abs_target)
            rel = os.path.relpath(abs_target, WORKSPACES_ROOT)
        with db_lock:
            db.execute("UPDATE files SET conv_id=?, msg_id=COALESCE(msg_id, ?), rel_path=? WHERE id=?", (conv_id, msg_id, rel, fid))
            fresh = dict(db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())
        bound.append(file_dto(fresh))
    return bound


def create_message(conv_id: str, body: dict):
    text = str(body.get("text") or "").strip()
    model = str(body.get("model") or "").strip()
    system = str(body.get("system") or "").strip()
    effort = str(body.get("effort") or "").strip().lower()
    att_ids = body.get("attachments") or []
    if not isinstance(att_ids, list):
        att_ids = []
    if not text and not att_ids:
        return 400, {"error": {"message": "消息和附件不能同时为空。"}}
    if not model:
        return 400, {"error": {"message": "还没选模型。"}}

    now = time.time()
    user_id, asst_id, run_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
    attachments = bind_attachments(conv_id, user_id, att_ids)
    if not text and not attachments:
        return 400, {"error": {"message": "找不到有效的附件文件。"}}

    with db_lock:
        conv = q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
        if not conv:
            db.execute(
                "INSERT INTO conversations(id, title, model, created_at, updated_at) VALUES(?,?,?,?,?)",
                (conv_id, conv_title(text, attachments), model, now, now),
            )
        else:
            db.execute("UPDATE conversations SET model=?, updated_at=? WHERE id=?", (model, now, conv_id))
        busy = q1("SELECT id FROM runs WHERE conv_id=? AND status IN ('running','queued')", (conv_id,))
        status = "queued" if busy else "running"
        progress_init = "排队中，等待上一条完成…" if busy else "正在启动…"
        n = q1("SELECT COALESCE(MAX(ord), 0) AS n FROM messages WHERE conv_id=?", (conv_id,))["n"]
        att_json = json.dumps(attachments, ensure_ascii=False)
        att_id_json = json.dumps([a["id"] for a in attachments], ensure_ascii=False)
        db.execute(
            "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at, attachments_json) "
            "VALUES(?,?,?,?,?,?,?,?,?,?)",
            (user_id, conv_id, n + 1, "user", text, "done", model, None, now, att_json),
        )
        db.execute(
            "INSERT INTO messages(id, conv_id, ord, role, content, status, model, run_id, created_at) "
            "VALUES(?,?,?,?,?,?,?,?,?)",
            (asst_id, conv_id, n + 2, "assistant", "", status, model, run_id, now),
        )
        db.execute(
            "INSERT INTO runs(id, conv_id, asst_msg_id, model, request, status, error, created_at, finished_at, "
            "user_text, system, attachments_json, progress_text, step_count, rev, effort) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,1,?)",
            (run_id, conv_id, asst_id, model, None, status, None, now, None, text, system, att_id_json, progress_init, effort),
        )
        conv = q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
        user_m = q1("SELECT * FROM messages WHERE id=?", (user_id,))
        asst_m = q1("SELECT * FROM messages WHERE id=?", (asst_id,))

    if status == "running":
        submit_coro(dispatch_run(run_id))

    return 200, {
        "conversation": conv,
        "user_message": message_out(user_m),
        "assistant_message": message_out(asst_m),
        "run_id": run_id,
    }


def list_conversations():
    rows = q(
        """SELECT c.*,
           (SELECT COUNT(*) FROM runs r WHERE r.conv_id=c.id AND r.status IN ('running','queued')) AS running,
           (SELECT content FROM messages m WHERE m.conv_id=c.id AND m.content != '' ORDER BY ord DESC LIMIT 1) AS preview
           FROM conversations c ORDER BY updated_at DESC LIMIT 500"""
    )
    for r in rows:
        r["running"] = bool(r["running"])
        r["preview"] = (r["preview"] or "")[:120]
    return rows


def get_conversation(conv_id: str):
    conv = q1("SELECT * FROM conversations WHERE id=?", (conv_id,))
    if not conv:
        return None
    msgs = q("SELECT * FROM messages WHERE conv_id=? ORDER BY ord", (conv_id,))
    return {"conversation": conv, "messages": [message_out(m) for m in msgs]}


def delete_conversation(conv_id: str):
    runs = q("SELECT id FROM runs WHERE conv_id=?", (conv_id,))
    to_stop = []
    with db_lock:
        for r in runs:
            meta = live_runs.pop(r["id"], None)
            if meta:
                to_stop.append((meta["engine"], meta["task_id"]))
            db.execute("DELETE FROM events WHERE run_id=?", (r["id"],))
        db.execute("DELETE FROM runs WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM messages WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM files WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM artifacts WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM agent_state WHERE conv_id=?", (conv_id,))
        db.execute("DELETE FROM conversations WHERE id=?", (conv_id,))
    ws = os.path.join(WORKSPACES_ROOT, conv_id)
    if os.path.isdir(ws):
        shutil.rmtree(ws, ignore_errors=True)
    for engine, task_id in to_stop:
        async def _stop_and_release(eng=engine, tid=task_id):
            await eng.stop(tid)
            eng.release(tid)
        submit_coro(_stop_and_release())


# ================= HTTP =================

ID_RE = r"([A-Za-z0-9_-]{6,64})"
ROUTES = [
    ("GET", re.compile(r"^/v2/models$"), "models"),
    ("POST", re.compile(r"^/v2/files$"), "upload_file"),
    ("GET", re.compile(rf"^/v2/files/{ID_RE}$"), "get_file"),
    ("PATCH", re.compile(rf"^/v2/artifacts/{ID_RE}/state$"), "artifact_state"),
    ("POST", re.compile(rf"^/v2/artifacts/{ID_RE}/submit$"), "artifact_submit"),
    ("GET", re.compile(r"^/v2/conversations$"), "list"),
    ("GET", re.compile(rf"^/v2/conversations/{ID_RE}$"), "get"),
    ("PATCH", re.compile(rf"^/v2/conversations/{ID_RE}$"), "rename"),
    ("DELETE", re.compile(rf"^/v2/conversations/{ID_RE}$"), "delete"),
    ("POST", re.compile(rf"^/v2/conversations/{ID_RE}/messages$"), "send"),
    ("GET", re.compile(rf"^/v2/runs/{ID_RE}$"), "get_run"),
    ("GET", re.compile(rf"^/v2/runs/{ID_RE}/events$"), "legacy_events"),
    ("POST", re.compile(rf"^/v2/runs/{ID_RE}/stop$"), "stop"),
]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "xuyu-backend/2.4"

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

    def _authorized(self):
        got = self.headers.get("Authorization", "")
        if got.lower().startswith("bearer "):
            got = got[7:].strip()
        return hmac.compare_digest(got.encode(), ACCESS.encode())

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n <= 0:
            return {}
        if n > MAX_JSON_BODY:
            raise ValueError("请求内容太大。")
        return json.loads(self.rfile.read(n) or b"{}")

    def _handle(self, method):
        url = urlsplit(self.path)
        path = url.path
        if path == "/health":
            return self._send(200, {"ok": True, "version": "2.4"})
        if path.startswith("/v1/"):
            return self._err(410, "这个版本的絮语太旧了，请在 SideStore 里更新。")
        for m, rx, name in ROUTES:
            mt = rx.match(path)
            if m == method and mt:
                if not self._authorized():
                    return self._err(401, "访问密码不对，请到设置里重新填写。")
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

    def r_models(self, query):
        out = []
        for a in AGENTS:
            out += a.model_choices()
        if not out:
            return self._err(502, "读不到模型列表。")
        self._send(200, {"data": out})

    def r_artifact_state(self, artifact_id, query):
        row = q1("SELECT * FROM artifacts WHERE id=?", (artifact_id,))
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
        with db_lock:
            db.execute(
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
        row = q1("SELECT * FROM artifacts WHERE id=?", (artifact_id,))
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

        conv = q1("SELECT * FROM conversations WHERE id=?", (row["conv_id"],))
        model = str(body.get("model") or (conv["model"] if conv else "") or "").strip()
        if not model:
            choices = AGENTS[0].model_choices() if AGENTS else []
            model = choices[0]["id"] if choices else ""
        if not model:
            return self._err(400, "未指定模型。")

        now = time.time()
        new_rev = int(row.get("state_rev") or 1) + 1
        new_status = "submitted" if row["mode"] == "prompt" else row["status"]
        with db_lock:
            db.execute(
                "UPDATE artifacts SET state_json=?, state_rev=?, seen_rev=?, status=?, updated_at=? WHERE id=?",
                (json.dumps(state, ensure_ascii=False), new_rev, new_rev, new_status, now, artifact_id),
            )

        submit_text = format_artifact_submission(row, state, summary)
        code, resp = create_message(row["conv_id"], {
            "text": submit_text,
            "model": model,
            "system": str(body.get("system") or ""),
            "effort": str(body.get("effort") or ""),
        })
        if code == 200:
            resp["artifact"] = {
                "id": artifact_id,
                "status": new_status,
                "state": state,
                "state_rev": new_rev,
            }
        self._send(code, resp)

    def r_upload_file(self, query):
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
            _, target_dir, _, _ = ensure_workspace(conv_id)
        else:
            target_dir = os.path.join(WORKSPACES_ROOT, "_staging")
            os.makedirs(target_dir, exist_ok=True)

        abs_path = os.path.join(target_dir, f"{fid}_{name}")
        h = hashlib.sha256()
        remaining = n
        written = 0
        try:
            with open(abs_path, "wb") as f:
                while remaining > 0:
                    chunk = self.rfile.read(min(65536, remaining))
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
        rel_path = os.path.relpath(abs_path, WORKSPACES_ROOT)
        now = time.time()
        with db_lock:
            db.execute(
                "INSERT INTO files(id, conv_id, msg_id, direction, kind, name, mime, size, sha256, rel_path, meta_json, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                (fid, conv_id or None, None, "input", kind, name, mime, written, h.hexdigest(), rel_path,
                 json.dumps(meta, ensure_ascii=False), now),
            )
            row = dict(db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())
        self._send(201, {"file": file_dto(row)})

    def r_get_file(self, file_id, query):
        row = q1("SELECT * FROM files WHERE id=?", (file_id,))
        if not row:
            return self._err(404, "文件不存在。")
        abs_path = os.path.join(WORKSPACES_ROOT, row["rel_path"])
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
                    chunk = f.read(min(65536, left))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)

    def r_list(self, query):
        self._send(200, {"data": list_conversations()})

    def r_get(self, conv_id, query):
        out = get_conversation(conv_id)
        if not out:
            return self._err(404, "没有这个对话。")
        self._send(200, out)

    def r_rename(self, conv_id, query):
        title = str(self._body().get("title") or "").strip()[:60] or "新对话"
        x("UPDATE conversations SET title=? WHERE id=?", (title, conv_id))
        self._send(200, {"ok": True, "title": title})

    def r_delete(self, conv_id, query):
        delete_conversation(conv_id)
        self._send(200, {"ok": True})

    def r_send(self, conv_id, query):
        code, obj = create_message(conv_id, self._body())
        self._send(code, obj)

    def r_stop(self, run_id, query):
        submit_coro(request_stop(run_id))
        self._send(200, {"ok": True})

    def r_get_run(self, run_id, query):
        snap, live_arts = sync_run(run_id)
        run = q1("SELECT * FROM runs WHERE id=?", (run_id,))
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
            merged_arts, merged_cards = merge_artifact_states(run["asst_msg_id"], live_arts, snap.cards)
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

        msg = q1("SELECT * FROM messages WHERE id=?", (run["asst_msg_id"],))
        self._send(
            200,
            {
                "run_id": run["id"],
                "status": run["status"],
                "rev": rev,
                "error": run["error"],
                "message": message_out(msg) if msg else None,
            },
            extra_headers={"ETag": etag},
        )

    def r_legacy_events(self, run_id, query):
        if not q1("SELECT id FROM runs WHERE id=?", (run_id,)):
            return self._err(404, "没有这条任务。")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()
        self.wfile.write(b": ok\n\n")
        self.wfile.flush()
        for _ in range(300):
            sync_run(run_id)
            run = q1("SELECT status, error, asst_msg_id FROM runs WHERE id=?", (run_id,))
            if not run or run["status"] not in ("running", "queued"):
                status = run["status"] if run else "done"
                err = run["error"] if run else None
                msg = q1("SELECT content FROM messages WHERE id=?", (run["asst_msg_id"],)) if run else None
                if msg and msg.get("content"):
                    ev1 = json.dumps({"seq": 1, "type": "content", "data": {"text": msg["content"]}}, ensure_ascii=False)
                    self.wfile.write(f"data: {ev1}\n\n".encode())
                ev2 = json.dumps({"seq": 2, "type": "end", "data": {"status": status, "error": err}}, ensure_ascii=False)
                self.wfile.write(f"data: {ev2}\n\n".encode())
                self.wfile.flush()
                return
            time.sleep(1.5)
            self.wfile.write(b": ping\n\n")
            self.wfile.flush()

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def do_PATCH(self):
        self._handle("PATCH")

    def do_DELETE(self):
        self._handle("DELETE")


if __name__ == "__main__":
    db_init()
    cleanup_staging()
    AGENTS.extend(build_agents(inspector=TaskInspector()))
    log("智能体引擎 v2.4（双向 Artifact + 提问续跑）：" + "、".join(a.id for a in AGENTS))
    threading.Thread(target=LOOP.run_forever, daemon=True, name="agents").start()
    submit_coro(watch_active_runs())
    recover_after_restart()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(LISTEN, Handler).serve_forever()
