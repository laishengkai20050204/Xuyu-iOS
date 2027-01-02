"""Codex SDK 动态业务工具分发器（联网检索、跨对话搜索、工件/卡片/提问、记忆与定时任务）。"""
from __future__ import annotations

import json
from typing import Any

from backend.local_bridge import LOCAL_BRIDGE
from backend.media_player import PHONE_MEDIA

from ._common import (
    build_ask_user_card,
    build_emit_artifact_ref,
    fetch_url_text,
    read_artifact_state_text,
    read_memory_text,
    write_memory_text,
)
from .claude_sdk import modelflare_web_search
from .live_doc import build_live_doc_card
from .sdui import build_sdui_card
from .skills import delete_user_skill, load_skill_text, save_user_skill


def exec_codex_dynamic_tool(engine, rec, tool_name: str, arguments: Any) -> tuple[str, bool]:
    inspector = engine.inspector
    inp = rec.inp
    args = arguments if isinstance(arguments, dict) else {}
    cur_conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""

    try:
        if tool_name == "web_search":
            q = str(args.get("query") or "").strip()
            if not q:
                return "搜索关键词不能为空。", False
            res = modelflare_web_search(q)
            failed = res.startswith("联网搜索失败") or res.startswith("联网搜索未配置")
            return res, not failed

        if tool_name == "fetch_url":
            return fetch_url_text(str(args.get("url") or ""), allow_private=True), True

        if tool_name == "search_conversations":
            if inspector is None:
                return "当前未接入历史对话查询。", False
            return inspector.search_conversations(
                user_id=inp.user_id,
                query=str(args.get("query") or "").strip(),
                limit=args.get("limit", 8),
                exclude_conv_id=cur_conv_id,
            ), True

        if tool_name == "recent_conversations":
            if inspector is None:
                return "当前未接入历史对话查询。", False
            return inspector.recent_conversations(
                user_id=inp.user_id,
                limit=args.get("limit", 10),
                exclude_conv_id=cur_conv_id,
            ), True

        if tool_name == "read_conversation":
            if inspector is None:
                return "当前未接入历史对话查询。", False
            return inspector.read_conversation(
                user_id=inp.user_id,
                conversation=str(args.get("conversation") or "").strip(),
                offset=args.get("offset", 0),
                limit=args.get("limit", 12),
                from_end=bool(args.get("from_end", False)),
            ), True

        if tool_name == "list_tasks":
            if inspector is None:
                return "当前未接入任务查询。", False
            return inspector.describe_tasks(user_id=inp.user_id, current_task=rec.task_id), True

        if tool_name == "task_detail":
            if inspector is None:
                return "当前未接入任务查询。", False
            return inspector.task_detail(user_id=inp.user_id, key=str(args.get("conversation") or "").strip()), True

        if tool_name == "create_schedule":
            if inspector is None:
                return "当前未接入定时任务服务。", False
            conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
            return inspector.create_schedule(
                user_id=inp.user_id,
                name=str(args.get("name") or "").strip(),
                prompt=str(args.get("prompt") or "").strip(),
                schedule_kind=str(args.get("schedule_kind") or "daily").strip(),
                time_spec=str(args.get("time_spec") or "").strip(),
                model=inp.model,
                target_conv_id=conv_id,
            ), True

        if tool_name == "list_schedules":
            if inspector is None:
                return "当前未接入定时任务服务。", False
            return inspector.list_schedules(user_id=inp.user_id), True

        if tool_name == "delete_schedule":
            if inspector is None:
                return "当前未接入定时任务服务。", False
            return inspector.delete_schedule(
                user_id=inp.user_id,
                schedule_id=str(args.get("schedule_id") or "").strip(),
            ), True

        if tool_name == "emit_artifact":
            ref, msg = build_emit_artifact_ref(
                inp,
                file_path=str(args.get("file_path") or ""),
                title=str(args.get("title") or ""),
                kind=str(args.get("kind") or ""),
                mode=str(args.get("mode") or ""),
                scope=str(args.get("scope") or "session"),
                artifact_id=str(args.get("artifact_id") or ""),
                description=str(args.get("description") or ""),
            )
            if ref is None:
                return msg, False
            engine._mutate(rec, lambda r: r.snapshot.artifacts.append(ref))
            return msg, True

        if tool_name == "emit_ui":
            card, msg = build_sdui_card(
                title=str(args.get("title") or "界面卡片"),
                ui_json=str(args.get("ui_json") or "{}"),
                description=str(args.get("description") or ""),
                scope=str(args.get("scope") or "session"),
                artifact_id=str(args.get("artifact_id") or ""),
            )
            if card is None:
                return msg, False
            engine._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return msg, True

        if tool_name == "emit_doc":
            card, msg = build_live_doc_card(
                title=str(args.get("title") or "未命名文档"),
                markdown=str(args.get("markdown") or ""),
                description=str(args.get("description") or ""),
                scope=str(args.get("scope") or "session"),
                artifact_id=str(args.get("artifact_id") or ""),
            )
            if card is None:
                return msg, False
            engine._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return msg, True

        if tool_name == "ask_user":
            card, msg = build_ask_user_card(
                title=str(args.get("title") or "请确认以下信息"),
                fields_json=str(args.get("fields_json") or "[]"),
                description=str(args.get("description") or ""),
                submit_label=str(args.get("submit_label") or "提交并继续"),
            )
            if card is None:
                return msg, False
            engine._mutate(rec, lambda r: r.snapshot.cards.append(card))
            return msg, True

        if tool_name == "read_artifact_state":
            return read_artifact_state_text(inp, str(args.get("artifact_id") or ""))

        if tool_name == "read_memory":
            if inspector is not None:
                return inspector.read_memories(user_id=inp.user_id)
            return read_memory_text(inp.memory_path)

        if tool_name == "search_memory":
            if inspector is None:
                return "当前未接入记忆检索服务。", False
            return inspector.search_memory(
                user_id=inp.user_id,
                query=str(args.get("query") or "").strip(),
                category=str(args.get("category") or "").strip(),
            )

        if tool_name == "save_memory":
            if not inp.memory_enabled:
                return "当前账号已关闭长期记忆功能。", False
            if inp.memory_read_only:
                return "临时对话中长期记忆为只读，无法写入。", False
            if inspector is None:
                return "当前未接入记忆保存服务。", False
            conv_id = inp.session_key.split(":", 1)[1] if ":" in (inp.session_key or "") else ""
            return inspector.save_memory(
                user_id=inp.user_id,
                content=str(args.get("content") or ""),
                category=str(args.get("category") or "profile"),
                memory_id=str(args.get("memory_id") or ""),
                source_conv_id=conv_id,
            )

        if tool_name == "delete_memory":
            if not inp.memory_enabled:
                return "当前账号已关闭长期记忆功能。", False
            if inp.memory_read_only:
                return "临时对话中长期记忆为只读，无法删除。", False
            if inspector is None:
                return "当前未接入记忆删除服务。", False
            return inspector.delete_memory(
                user_id=inp.user_id,
                memory_id=str(args.get("memory_id") or "").strip(),
            )

        if tool_name == "load_skill":
            return load_skill_text(
                str(args.get("name") or ""),
                file=str(args.get("file") or ""),
                tools_mode=inp.tools_mode,
                user_skills_dir=inp.user_skills_dir,
                disabled_skills=set(inp.disabled_skills or ()),
            )

        if tool_name == "manage_skill":
            action = str(args.get("action") or "").strip().lower()
            if action == "list":
                return load_skill_text(
                    "list",
                    tools_mode=inp.tools_mode,
                    user_skills_dir=inp.user_skills_dir,
                    disabled_skills=set(inp.disabled_skills or ()),
                )
            if inp.memory_read_only:
                return "临时对话中无法修改自定义技能。", False
            if action == "save":
                ok, msg, _ = save_user_skill(
                    inp.user_skills_dir,
                    name=str(args.get("name") or ""),
                    description=str(args.get("description") or ""),
                    content=str(args.get("content") or ""),
                    aliases=str(args.get("aliases") or ""),
                    requires_full=bool(args.get("requires_full", False)),
                )
                return msg, ok
            if action == "delete":
                ok, msg = delete_user_skill(inp.user_skills_dir, str(args.get("name") or ""))
                return msg, ok
            return "action 必须是 save、delete 或 list。", False

        if tool_name == "play_music":
            raw_qs = args.get("queries")
            qs = raw_qs if isinstance(raw_qs, list) else None
            ok, msg, _track = PHONE_MEDIA.play_music(
                inp.user_id,
                str(args.get("query") or ""),
                mode=str(args.get("mode") or "play"),
                queries=qs,
                play_mode=(str(args.get("play_mode")) if args.get("play_mode") else None),
            )
            return msg, ok

        if tool_name == "control_music":
            raw_val = args.get("value")
            val = float(raw_val) if isinstance(raw_val, (int, float)) else None
            ok, msg = PHONE_MEDIA.control_music(
                inp.user_id,
                str(args.get("action") or "status"),
                value=val,
                play_mode=(str(args.get("play_mode")) if args.get("play_mode") else None),
                query=(str(args.get("query")) if args.get("query") else None),
            )
            return msg, ok

        if tool_name in (
            "local_exec",
            "local_read",
            "local_write",
            "local_edit",
            "local_list",
            "local_search",
            "local_open",
            "local_browser",
        ):
            if inp.tools_mode != "full" or inp.execution_mode != "local":
                return "当前对话不是本地电脑模式，无法调用本机工具。", False
            timeout = 180.0
            if tool_name == "local_exec":
                try:
                    t = float(args.get("timeout_sec") or 120)
                    timeout = max(30.0, min(320.0, t + 20.0))
                except (TypeError, ValueError):
                    timeout = 180.0
            elif tool_name == "local_search":
                timeout = 90.0
            elif tool_name == "local_open":
                timeout = 30.0
            else:
                timeout = 60.0
            return LOCAL_BRIDGE.call_tool_sync(
                inp.user_id,
                tool_name,
                args,
                default_cwd=inp.local_cwd,
                timeout=timeout,
            )

        return f"未知的动态工具：{tool_name}", False
    except Exception as e:
        return f"工具 {tool_name} 执行失败：{type(e).__name__}: {e}", False
