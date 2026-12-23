"""会话工件与账号常驻工作台工件（Artifact）管理 Mixin。"""
from __future__ import annotations

import hashlib
import json
import mimetypes
import os
import shutil
import time
import uuid

from engines import ArtifactRef

from .config import (
    MAX_UPLOAD_BYTES,
    _loads_json,
    file_dto,
    infer_kind,
    probe_image_size,
    safe_filename,
)


class ArtifactsMixin:
    """交互式 Artifact 与常驻账号工件持久化、升级、固定与合并逻辑。"""

    def register_stateful_artifact(
        self,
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
        scope: str = "session",
        icon: str = "",
        description: str = "",
    ) -> dict:
        now = time.time()
        sc = "account" if scope == "account" else "session"
        with self.lock:
            self.db.execute(
                """INSERT OR IGNORE INTO artifacts(
                       id, conv_id, msg_id, kind, mode, title, file_id,
                       spec_json, state_json, state_rev, seen_rev, status, submit_label,
                       scope, icon, description, content_rev, created_at, updated_at)
                   VALUES(?,?,?,?,?,?,?,?,?,1,1,'open',?,?,?,?,1,?,?)""",
                (
                    aid, conv_id, msg_id, kind, mode, title, file_id,
                    json.dumps(spec or {}, ensure_ascii=False),
                    json.dumps(initial_state or {}, ensure_ascii=False),
                    submit_label or "",
                    sc, icon or "", description or "",
                    now, now,
                ),
            )
            row = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (aid,)).fetchone())
        return row

    def artifact_dto(self, row: dict) -> dict:
        spec = _loads_json(row.get("spec_json"), {})
        state = _loads_json(row.get("state_json"), {})
        sc = row.get("scope") or "session"
        out = {
            "id": row["id"],
            "scope": sc,
            "kind": row["kind"],
            "mode": row["mode"],
            "title": row["title"],
            "description": row.get("description") or "",
            "icon": row.get("icon") or "",
            "status": row["status"],
            "state": state,
            "state_rev": int(row.get("state_rev") or 1),
            "content_rev": int(row.get("content_rev") or 1),
            "conv_id": row.get("conv_id") or "",
            "created_at": row["created_at"],
            "updated_at": row["updated_at"],
        }
        if row.get("file_id"):
            frow = self.q1("SELECT * FROM files WHERE id=?", (row["file_id"],))
            if frow:
                out["file"] = file_dto(frow, row)
        if row["kind"] in ("metrics", "key_value", "checklist", "form", "sdui", "doc"):
            out["card"] = {
                "id": row["id"],
                "type": row["kind"],
                "mode": row["mode"],
                "scope": sc,
                "status": row["status"],
                "title": row["title"],
                "description": (row.get("description") or None),
                "submit_label": (row.get("submit_label") or None),
                "items": spec.get("items") or [],
                "fields": spec.get("fields") or None,
                "ui": spec.get("ui") or None,
                "doc": spec.get("doc") or None,
                "state": state,
                "state_rev": int(row.get("state_rev") or 1),
                "content_rev": int(row.get("content_rev") or 1),
            }
        return out

    def list_account_artifacts(self) -> list[dict]:
        rows = self.q("SELECT * FROM artifacts WHERE scope='account' ORDER BY updated_at DESC LIMIT 200")
        return [self.artifact_dto(r) for r in rows]

    def get_account_artifact(self, aid: str) -> dict | None:
        row = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (aid,))
        return self.artifact_dto(row) if row else None

    def update_account_artifact(self, aid: str, body: dict) -> tuple[int, dict]:
        row = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (aid,))
        if not row:
            return 404, {"error": {"message": "没有这个账号工件。"}}
        title = str(body.get("title")).strip()[:80] if body.get("title") is not None else row["title"]
        if not title:
            title = row["title"]
        desc = str(body.get("description")).strip()[:160] if body.get("description") is not None else (row.get("description") or "")
        icon = str(body.get("icon")).strip()[:40] if body.get("icon") is not None else (row.get("icon") or "")
        now = time.time()
        with self.lock:
            self.db.execute(
                "UPDATE artifacts SET title=?, description=?, icon=?, updated_at=? WHERE id=?",
                (title, desc, icon, now, aid),
            )
            if row.get("file_id"):
                frow = self.q1("SELECT meta_json FROM files WHERE id=?", (row["file_id"],))
                if frow:
                    meta = _loads_json(frow.get("meta_json"), {})
                    meta["title"] = title
                    self.db.execute("UPDATE files SET meta_json=? WHERE id=?", (json.dumps(meta, ensure_ascii=False), row["file_id"]))
            fresh = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (aid,)).fetchone())
        return 200, {"artifact": self.artifact_dto(fresh)}

    def delete_account_artifact(self, aid: str) -> tuple[int, dict]:
        row = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (aid,))
        if not row:
            return 404, {"error": {"message": "没有这个账号工件。"}}
        fid = row.get("file_id")
        with self.lock:
            self.db.execute("DELETE FROM artifacts WHERE id=?", (aid,))
            if fid:
                frow = self.q1("SELECT rel_path FROM files WHERE id=?", (fid,))
                if frow and (frow.get("rel_path") or "").startswith("account_artifacts/"):
                    self.db.execute("DELETE FROM files WHERE id=?", (fid,))
        art_dir = os.path.join(self.account_artifacts_root, aid)
        if os.path.isdir(art_dir):
            shutil.rmtree(art_dir, ignore_errors=True)
        return 200, {"ok": True}

    def unpromote_artifact(self, aid: str) -> tuple[int, dict]:
        """取消保存到「我的工件」，仅将 scope 改回会话内，不删除原对话里的文件与记录。"""
        row = self.q1("SELECT * FROM artifacts WHERE id=?", (aid,))
        if not row:
            return 404, {"error": {"message": "没有这个工件。"}}
        if row.get("scope") != "account":
            return 200, {"ok": True, "scope": "conversation"}
        now = time.time()
        with self.lock:
            self.db.execute(
                "UPDATE artifacts SET scope='conversation', updated_at=? WHERE id=?",
                (now, aid),
            )
        return 200, {"ok": True, "scope": "conversation"}

    def promote_artifact(self, aid: str, title: str = "", description: str = "", icon: str = "") -> tuple[int, dict]:
        """将会话工件（HTML/SVG/文件或原生卡片）一键固定为账号常驻工件，迁移到独立目录，删对话不丢。"""
        now = time.time()
        row = self.q1("SELECT * FROM artifacts WHERE id=?", (aid,))
        if row:
            if row.get("scope") == "account":
                if title or description or icon:
                    return self.update_account_artifact(aid, {
                        "title": title or row["title"],
                        "description": description if description else row.get("description") or "",
                        "icon": icon if icon else row.get("icon") or "",
                    })
                return 200, {"artifact": self.artifact_dto(row)}
            if row["kind"] == "form" and row["mode"] == "prompt":
                return 400, {"error": {"message": "一次性提问表单不支持固定为账号工件。"}}

            fid = row.get("file_id")
            if fid:
                frow = self.q1("SELECT * FROM files WHERE id=?", (fid,))
                if frow:
                    src_abs = self.resolve_file_path(frow["rel_path"])
                    if os.path.isfile(src_abs):
                        dest_dir = os.path.join(self.account_artifacts_root, aid)
                        os.makedirs(dest_dir, exist_ok=True)
                        orig_name = safe_filename(frow["name"])
                        dst_abs = os.path.join(dest_dir, orig_name)
                        if os.path.abspath(src_abs) != os.path.abspath(dst_abs):
                            shutil.copy2(src_abs, dst_abs)
                        new_rel = os.path.relpath(dst_abs, self.root_dir)
                        meta = _loads_json(frow.get("meta_json"), {})
                        if title:
                            meta["title"] = title[:80]
                        with self.lock:
                            self.db.execute(
                                "UPDATE files SET conv_id=NULL, rel_path=?, meta_json=? WHERE id=?",
                                (new_rel, json.dumps(meta, ensure_ascii=False), fid),
                            )

            new_title = title[:80] if title else row["title"]
            new_desc = description[:160] if description else (row.get("description") or "")
            new_icon = icon[:40] if icon else (row.get("icon") or "")
            with self.lock:
                self.db.execute(
                    "UPDATE artifacts SET scope='account', title=?, description=?, icon=?, updated_at=? WHERE id=?",
                    (new_title, new_desc, new_icon, now, aid),
                )
                fresh = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (aid,)).fetchone())
            return 200, {"artifact": self.artifact_dto(fresh)}

        # 回退 1：旧版未入 artifacts 表的静态文件（如 SVG/PDF/文档）
        frow = self.q1("SELECT * FROM files WHERE id=?", (aid,))
        if frow:
            src_abs = self.resolve_file_path(frow["rel_path"])
            if not os.path.isfile(src_abs):
                return 404, {"error": {"message": "源文件已不存在，无法固定。"}}
            dest_dir = os.path.join(self.account_artifacts_root, aid)
            os.makedirs(dest_dir, exist_ok=True)
            orig_name = safe_filename(frow["name"])
            dst_abs = os.path.join(dest_dir, orig_name)
            if os.path.abspath(src_abs) != os.path.abspath(dst_abs):
                shutil.copy2(src_abs, dst_abs)
            new_rel = os.path.relpath(dst_abs, self.root_dir)
            meta = _loads_json(frow.get("meta_json"), {})
            new_title = title[:80] if title else (meta.get("title") or frow["name"])
            meta["title"] = new_title
            mode = "synced" if frow["kind"] == "html" else "static"
            with self.lock:
                self.db.execute(
                    "UPDATE files SET conv_id=NULL, rel_path=?, meta_json=? WHERE id=?",
                    (new_rel, json.dumps(meta, ensure_ascii=False), aid),
                )
            fresh = self.register_stateful_artifact(
                aid=aid,
                conv_id=frow.get("conv_id") or "",
                msg_id=frow.get("msg_id") or "",
                kind=frow["kind"],
                mode=mode,
                title=new_title,
                file_id=aid,
                spec={"name": orig_name, "mime": frow["mime"]},
                scope="account",
                icon=icon[:40],
                description=description[:160],
            )
            return 200, {"artifact": self.artifact_dto(fresh)}

        # 回退 2：静态卡片（metrics / key_value）
        msgs = self.q("SELECT id, conv_id, cards_json FROM messages WHERE cards_json LIKE ? ORDER BY created_at DESC LIMIT 10", (f"%{aid}%",))
        for m in msgs:
            for c in _loads_json(m.get("cards_json"), []):
                if isinstance(c, dict) and c.get("id") == aid:
                    ctype = c.get("type") or "key_value"
                    if ctype == "form":
                        return 400, {"error": {"message": "一次性提问表单不支持固定为账号工件。"}}
                    if ctype == "sdui":
                        spec_obj = {"ui": c.get("ui"), "version": 1}
                    elif ctype == "doc":
                        spec_obj = {"doc": c.get("doc") or {}, "version": 1}
                    else:
                        spec_obj = {"items": c.get("items") or []}
                    fresh = self.register_stateful_artifact(
                        aid=aid,
                        conv_id=m["conv_id"],
                        msg_id=m["id"],
                        kind=ctype,
                        mode="synced" if ctype in ("checklist", "sdui", "doc") else "static",
                        title=title[:80] if title else (c.get("title") or "卡片"),
                        spec=spec_obj,
                        initial_state=c.get("state") or {},
                        scope="account",
                        icon=icon[:40],
                        description=description[:160],
                    )
                    return 200, {"artifact": self.artifact_dto(fresh)}

        return 404, {"error": {"message": "找不到该工件，无法固定。"}}

    def merge_artifact_states(self, msg_id: str, artifacts: list[dict], cards: list[dict]) -> tuple[list[dict], list[dict]]:
        ids = [a.get("id") for a in artifacts if isinstance(a, dict) and a.get("id")]
        ids += [c.get("id") for c in cards if isinstance(c, dict) and c.get("id")]
        rows = self.q("SELECT * FROM artifacts WHERE msg_id=?", (msg_id,))
        by_id = {r["id"]: r for r in rows}
        missing = [i for i in set(ids) if i not in by_id]
        if missing:
            ph = ",".join("?" for _ in missing)
            for r in self.q(f"SELECT * FROM artifacts WHERE id IN ({ph})", tuple(missing)):
                by_id[r["id"]] = r
        if not by_id:
            return artifacts, cards

        merged_arts = []
        for a in artifacts:
            a2 = dict(a)
            r = by_id.get(a2.get("id"))
            if r:
                a2["scope"] = r.get("scope") or "session"
                a2["mode"] = r["mode"]
                a2["status"] = r["status"]
                a2["title"] = r["title"] or a2.get("title")
                a2["state"] = _loads_json(r.get("state_json"), {})
                a2["state_rev"] = int(r.get("state_rev") or 1)
                a2["content_rev"] = int(r.get("content_rev") or 1)
                if r.get("description"):
                    a2["description"] = r["description"]
                if r.get("submit_label"):
                    a2["submit_label"] = r["submit_label"]
            merged_arts.append(a2)

        merged_cards = []
        for c in cards:
            c2 = dict(c)
            r = by_id.get(c2.get("id"))
            if r:
                c2["scope"] = r.get("scope") or "session"
                c2["mode"] = r["mode"]
                c2["status"] = r["status"]
                c2["title"] = r["title"] or c2.get("title")
                c2["state"] = _loads_json(r.get("state_json"), {})
                c2["state_rev"] = int(r.get("state_rev") or 1)
                c2["content_rev"] = int(r.get("content_rev") or 1)
                if r.get("submit_label"):
                    c2["submit_label"] = r["submit_label"]
                if r.get("kind") == "sdui":
                    r_spec = _loads_json(r.get("spec_json"), {})
                    if isinstance(r_spec, dict) and r_spec.get("ui"):
                        c2["ui"] = r_spec["ui"]
                elif r.get("kind") == "doc":
                    r_spec = _loads_json(r.get("spec_json"), {})
                    if isinstance(r_spec, dict) and r_spec.get("doc"):
                        c2["doc"] = r_spec["doc"]
            merged_cards.append(c2)

        return merged_arts, merged_cards

    def ingest_artifact_ref(self, conv_id: str, asst_msg_id: str, ref: ArtifactRef) -> dict | None:
        src = ref.path
        if not src or not os.path.isfile(src):
            return None
        size = os.path.getsize(src)
        if size > MAX_UPLOAD_BYTES:
            return None

        orig_name = safe_filename(os.path.basename(src))
        mime = mimetypes.guess_type(orig_name)[0] or "application/octet-stream"
        kind = ref.kind if ref.kind in ("image", "svg", "html", "pdf", "audio", "video", "file") else infer_kind(mime, orig_name)
        now = time.time()

        # 1) 原地升级已有账号工件（更新文件并递增 content_rev，100% 保留用户已有 state 数据）
        target_aid = (ref.artifact_id or "").strip()
        if target_aid:
            existing = self.q1("SELECT * FROM artifacts WHERE id=? AND scope='account'", (target_aid,))
            if existing:
                dest_dir = os.path.join(self.account_artifacts_root, target_aid)
                os.makedirs(dest_dir, exist_ok=True)
                dst_abs = os.path.join(dest_dir, orig_name)
                if os.path.abspath(src) != os.path.abspath(dst_abs):
                    shutil.copy2(src, dst_abs)
                h = hashlib.sha256()
                with open(dst_abs, "rb") as f:
                    while True:
                        chunk = f.read(65536)
                        if not chunk:
                            break
                        h.update(chunk)
                sha = h.hexdigest()
                meta = probe_image_size(dst_abs) if kind == "image" else {}
                new_title = ref.title or existing["title"]
                meta["title"] = new_title
                rel_path = os.path.relpath(dst_abs, self.root_dir)
                fid = existing.get("file_id") or target_aid
                with self.lock:
                    frow = self.q1("SELECT id FROM files WHERE id=?", (fid,))
                    if frow:
                        self.db.execute(
                            "UPDATE files SET conv_id=NULL, kind=?, name=?, mime=?, size=?, sha256=?, rel_path=?, meta_json=? WHERE id=?",
                            (kind, orig_name, mime, size, sha, rel_path, json.dumps(meta, ensure_ascii=False), fid),
                        )
                    else:
                        self.db.execute(
                            "INSERT INTO files(id, conv_id, msg_id, direction, kind, name, mime, size, sha256, rel_path, meta_json, created_at) "
                            "VALUES(?,NULL,?,'output',?,?,?,?,?,?,?,?)",
                            (fid, asst_msg_id, kind, orig_name, mime, size, sha, rel_path, json.dumps(meta, ensure_ascii=False), now),
                        )
                    new_desc = ref.description or existing.get("description") or ""
                    new_icon = ref.icon or existing.get("icon") or ""
                    self.db.execute(
                        """UPDATE artifacts
                           SET kind=?, title=?, file_id=?, spec_json=?, description=?, icon=?,
                               content_rev=COALESCE(content_rev,1)+1, updated_at=?
                           WHERE id=?""",
                        (kind, new_title, fid, json.dumps({"name": orig_name, "mime": mime}, ensure_ascii=False),
                         new_desc, new_icon, now, target_aid),
                    )
                    file_row = dict(self.db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())
                    art_row = dict(self.db.execute("SELECT * FROM artifacts WHERE id=?", (target_aid,)).fetchone())
                return file_dto(file_row, art_row)

        # 2) 新建常驻账号工件（直接存入 account_artifacts/{aid}/，与会话生命周期解耦）
        is_account = (ref.scope == "account")
        if is_account:
            fid = "a_" + uuid.uuid4().hex[:14]
            dest_dir = os.path.join(self.account_artifacts_root, fid)
            os.makedirs(dest_dir, exist_ok=True)
            dst_abs = os.path.join(dest_dir, orig_name)
            shutil.copy2(src, dst_abs)
            rel_path = os.path.relpath(dst_abs, self.root_dir)
            file_conv_id = None
        else:
            _, _, outbox_dir, _ = self.ensure_workspace(conv_id)
            fid = "f_" + uuid.uuid4().hex[:16]
            dst_abs = os.path.join(outbox_dir, f"{fid}_{orig_name}")
            shutil.copy2(src, dst_abs)
            rel_path = os.path.relpath(dst_abs, self.workspaces_root)
            file_conv_id = conv_id

        h = hashlib.sha256()
        with open(dst_abs, "rb") as f:
            while True:
                chunk = f.read(65536)
                if not chunk:
                    break
                h.update(chunk)
        sha = h.hexdigest()

        meta = probe_image_size(dst_abs) if kind == "image" else {}
        if ref.title:
            meta["title"] = ref.title
        with self.lock:
            self.db.execute(
                "INSERT INTO files(id, conv_id, msg_id, direction, kind, name, mime, size, sha256, rel_path, meta_json, created_at) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                (fid, file_conv_id, asst_msg_id, "output", kind, orig_name, mime, size, sha, rel_path,
                 json.dumps(meta, ensure_ascii=False), now),
            )
            row = dict(self.db.execute("SELECT * FROM files WHERE id=?", (fid,)).fetchone())

        mode = ref.mode if ref.mode in ("static", "synced", "prompt") else ("synced" if kind == "html" else "static")
        art_row = None
        if is_account or mode in ("synced", "prompt") or kind in ("html", "svg"):
            art_row = self.register_stateful_artifact(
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
                scope="account" if is_account else "session",
                icon=ref.icon,
                description=ref.description,
            )
        return file_dto(row, art_row)
