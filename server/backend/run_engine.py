"""智能体任务调度、轮询同步、排队撤回与中途 steer 注入 Mixin。"""
from __future__ import annotations

import asyncio
import json
import os
import time
import traceback

from engines import AgentInput, InputFile
from engines.voice_fast import VoiceFastEngine

from .auth import REGISTRY
from .config import VOICE_FAST_ENABLED, _loads_json, _norm_client_device, log, strip_hidden
from .memory_extractor import schedule_extraction, schedule_title_generation
from .pricing import enrich_stats_with_cost
from .runtime import LOOP, agent_for, submit_coro

VOICE_FAST_ENGINE = VoiceFastEngine()


class RunEngineMixin:
    """与具体智能体引擎单向解耦：只传纯数据、只查快照。"""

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
        slow_engine = agent_for(run["model"], tools_mode=tools_mode)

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

        st_row = self.q1("SELECT state FROM agent_state WHERE conv_id=? AND agent=?", (run["conv_id"], slow_engine.id))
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
            if ar["kind"] == "doc":
                from engines.live_doc import compose_effective_markdown
                spec_obj = _loads_json(ar.get("spec_json"), {})
                e["markdown"] = compose_effective_markdown(spec_obj, st_obj, title=ar["title"])[:16000]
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
        conv_exec_mode = "local" if (tools_mode == "full" and str((conv or {}).get("execution_mode") or "cloud") == "local") else "cloud"
        conv_local_cwd = str((conv or {}).get("local_cwd") or "") if conv_exec_mode == "local" else ""
        inp = AgentInput(
            session_key=f"{self.user_id}:{run['conv_id']}",
            title=conv["title"] if conv else "新对话",
            text=run["user_text"] or "",
            model=run["model"],
            user_id=self.user_id,
            tools_mode=tools_mode,
            execution_mode=conv_exec_mode,
            local_cwd=conv_local_cwd,
            cwd=user_cwd,
            files=input_files,
            workspace_dir=ws,
            inbox_dir=inbox,
            outbox_dir=outbox,
            scratch_dir=scratch,
            account_artifacts_dir=self.account_artifacts_root,
            user_skills_dir=self.skills_root,
            disabled_skills=self.get_disabled_skills(),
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
            voice_mode=bool(run.get("voice_mode")),
        )

        now = time.time()
        self.x("UPDATE runs SET started_at=?, progress_text='正在启动…', rev=COALESCE(rev,1)+1 WHERE id=?", (now, run_id))
        use_fast = bool(run.get("voice_mode")) and VOICE_FAST_ENABLED and not input_files and not artifact_updates
        if use_fast:
            engine = VOICE_FAST_ENGINE
            task_id = await VOICE_FAST_ENGINE.submit(inp, slow_engine=slow_engine)
        else:
            engine = slow_engine
            task_id = await engine.submit(inp)
        with self.lock:
            self.live_runs[run_id] = {
                "task_id": task_id,
                "engine": engine,
                "state_agent_id": slow_engine.id,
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
                    (meta["conv_id"], meta.get("state_agent_id") or engine.id, json.dumps(st_upd, ensure_ascii=False)),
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
                cmode = c.get("mode") or ("prompt" if ctype == "form" else ("synced" if ctype in ("checklist", "sdui", "doc") else "static"))
                cscope = "account" if c.get("scope") == "account" else "session"
                if cscope == "account" or cmode in ("synced", "prompt"):
                    if ctype == "sdui":
                        spec_payload = {"ui": c.get("ui"), "version": 1}
                    elif ctype == "doc":
                        spec_payload = {"doc": c.get("doc") or {}, "version": 1}
                    else:
                        spec_payload = {"fields": c.get("fields") or [], "items": c.get("items") or []}
                    existing = self.q1("SELECT * FROM artifacts WHERE id=?", (cid,))
                    if existing and (existing.get("scope") == "account" or ctype == "doc"):
                        if ctype == "doc":
                            # 活文档原地修订升级：递增 content_rev / state_rev，清空已采纳的旧批注与手改
                            self.db.execute(
                                """UPDATE artifacts
                                   SET kind=?, title=?, description=?, spec_json=?,
                                       state_json=?, content_rev=COALESCE(content_rev,1)+1,
                                       state_rev=COALESCE(state_rev,1)+1, seen_rev=COALESCE(state_rev,1)+1,
                                       updated_at=?
                                   WHERE id=?""",
                                (ctype, c.get("title") or existing["title"],
                                 c.get("description") if c.get("description") is not None else (existing.get("description") or ""),
                                 json.dumps(spec_payload, ensure_ascii=False),
                                 json.dumps({"edits": {}, "annotations": []}, ensure_ascii=False),
                                 time.time(), cid),
                            )
                        else:
                            self.db.execute(
                                "UPDATE artifacts SET kind=?, title=?, description=?, spec_json=?, content_rev=COALESCE(content_rev,1)+1, updated_at=? WHERE id=?",
                                (ctype, c.get("title") or existing["title"],
                                 c.get("description") if c.get("description") is not None else (existing.get("description") or ""),
                                 json.dumps(spec_payload, ensure_ascii=False),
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
                            spec=spec_payload,
                            initial_state=c.get("state") or {},
                            submit_label=c.get("submit_label") or "",
                            scope=cscope,
                            description=str(c.get("description") or ""),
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

    async def abort_unspoken_voice_turn(self, run_id: str) -> bool:
        """在 AI 尚未开口播报前，中止并撤回半截语音轮次（供全双工续句合并使用），保持聊天记录整洁。"""
        with self.lock:
            run = self.q1("SELECT * FROM runs WHERE id=?", (run_id,))
            if not run:
                return False
            conv_id = run["conv_id"]
            asst_msg_id = run["asst_msg_id"]
            asst_msg = self.q1("SELECT id, ord FROM messages WHERE id=?", (asst_msg_id,))
            meta = self.live_runs.pop(run_id, None)

        if meta:
            try:
                await meta["engine"].stop(meta["task_id"])
            except Exception:
                pass
            try:
                meta["engine"].release(meta["task_id"])
            except Exception:
                pass

        with self.lock:
            if asst_msg:
                asst_ord = int(asst_msg["ord"] or 0)
                user_msg = self.q1(
                    "SELECT id FROM messages WHERE conv_id=? AND role='user' AND ord<? ORDER BY ord DESC LIMIT 1",
                    (conv_id, asst_ord),
                )
                self.db.execute("DELETE FROM messages WHERE id=?", (asst_msg_id,))
                if user_msg:
                    self.db.execute("DELETE FROM messages WHERE id=?", (user_msg["id"],))
            self.db.execute("DELETE FROM runs WHERE id=?", (run_id,))
        return True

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
