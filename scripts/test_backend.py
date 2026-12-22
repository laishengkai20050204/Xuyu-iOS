#!/usr/bin/env python3
"""絮语后端隔离回归测试（完全运行在临时目录，绝不触碰 /var/lib/xuyu）。"""
from __future__ import annotations

import os
import shutil
import sys
import tempfile
import time
from types import SimpleNamespace

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SERVER_DIR = os.path.join(REPO_ROOT, "server")


def run_tests() -> None:
    tmp = tempfile.mkdtemp(prefix="xuyu-regtest-")
    try:
        os.environ["XUYU_DATA_DIR"] = tmp
        os.environ["XUYU_USERS_FILE"] = os.path.join(tmp, "users.json")
        os.environ["XUYU_ACCESS_CODE"] = ""
        sys.path.insert(0, SERVER_DIR)

        import json
        import backend.notifications as notif_mod
        from backend.auth import UserRegistry, hash_password
        from backend.store import UserStore

        # 预置隔离 users.json（含 admin 与 safe 邀请码）
        users_seed = {
            "version": 1,
            "users": [
                {
                    "id": "admin",
                    "username": "admin",
                    "name": "Admin",
                    "role": "admin",
                    "tools_mode": "full",
                    "token": "tok_admin_regtest_123456",
                    "password_hash": hash_password("AdminPass1!"),
                }
            ],
            "invites": [
                {
                    "code": "INVTEST1",
                    "role": "member",
                    "tools_mode": "safe",
                    "max_uses": 5,
                    "used_count": 0,
                }
            ],
        }
        with open(os.environ["XUYU_USERS_FILE"], "w", encoding="utf-8") as f:
            json.dump(users_seed, f, ensure_ascii=False)

        # 1) 多账号鉴权隔离
        reg = UserRegistry(os.environ["XUYU_USERS_FILE"])
        admin = reg.get("admin")
        assert admin is not None and admin.tools_mode == "full", "admin 缺失"
        u2, err = reg.register("tester", "Passw0rd!", "Tester", "INVTEST1")
        assert u2 is not None and u2.tools_mode == "safe", f"注册失败: {err}"
        assert reg.login("tester", "wrong")[0] is None
        assert reg.login("tester", "Passw0rd!")[0].id == u2.id
        print("[PASS] auth & multi-user isolation")

        # 预置旧版 MEMORY.md 验证平滑迁移
        admin_dir = os.path.join(tmp, "users", "admin")
        os.makedirs(admin_dir, exist_ok=True)
        with open(os.path.join(admin_dir, "MEMORY.md"), "w", encoding="utf-8") as f:
            f.write("# 索引\n\n- [kai-profile](kai-profile.md) — 喜欢量化交易和打游戏。\n")

        st = UserStore("admin")
        st_safe = UserStore(u2.id)

        # 2) 对话置顶与排序
        now = time.time()
        st.x("INSERT INTO conversations(id,title,model,created_at,updated_at,pinned) VALUES(?,?,?,?,?,?)",
             ("conv_old", "旧对话", "gpt", now - 100, now - 100, 0))
        st.x("INSERT INTO conversations(id,title,model,created_at,updated_at,pinned) VALUES(?,?,?,?,?,?)",
             ("conv_new", "新对话", "gpt", now, now, 0))
        st.x("UPDATE conversations SET pinned=1 WHERE id=?", ("conv_old",))
        convs = st.list_conversations()
        assert convs[0]["id"] == "conv_old" and convs[0]["pinned"] is True, convs
        assert convs[1]["id"] == "conv_new" and convs[1]["pinned"] is False, convs
        detail = st.get_conversation("conv_old")
        assert detail["conversation"]["pinned"] is True
        st.x("UPDATE conversations SET pinned=0 WHERE id=?", ("conv_old",))
        assert st.list_conversations()[0]["id"] == "conv_new"
        print("[PASS] conversation pin & ordering")

        # 3) 账号工件 promote / unpromote / delete
        ws_file = os.path.join(st.workspaces_root, "conv_new", "outbox", "demo.html")
        os.makedirs(os.path.dirname(ws_file), exist_ok=True)
        with open(ws_file, "w", encoding="utf-8") as f:
            f.write("<h1>ok</h1>")
        rel = os.path.relpath(ws_file, st.root_dir)
        st.x("INSERT INTO files(id,conv_id,msg_id,direction,kind,name,mime,size,rel_path,created_at) VALUES(?,?,?,?,?,?,?,?,?,?)",
             ("file_01", "conv_new", "msg_01", "out", "html", "demo.html", "text/html", 11, rel, now))
        st.x("INSERT INTO artifacts(id,conv_id,msg_id,kind,mode,title,file_id,scope,created_at,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?)",
             ("art_01", "conv_new", "msg_01", "html", "static", "示例网页", "file_01", "session", now, now))
        c, resp = st.promote_artifact("art_01")
        assert c == 200 and resp["artifact"]["scope"] == "account", (c, resp)
        c, resp = st.unpromote_artifact("art_01")
        assert c == 200 and resp["scope"] == "conversation", (c, resp)
        assert st.q1("SELECT id FROM artifacts WHERE id='art_01'") is not None
        print("[PASS] artifacts promote & unpromote")

        # 4) 长期记忆：迁移、去重、密钥拦截、中文检索、只读隔离
        mems = st.list_memories()
        assert len(mems) == 1 and mems[0]["source"] == "migrated" and "量化" in mems[0]["content"]
        c, r = st.create_or_update_memory("默认用中文回复", category="偏好", pinned=True, source="ai", reject_secrets=True)
        assert c == 201 and r["memory"]["category"] == "preference" and r["memory"]["pinned"] is True
        c2, r2 = st.create_or_update_memory("默认用中文回复", category="preference", source="ai", reject_secrets=True)
        assert c2 == 200 and r2.get("updated") is True
        c3, _ = st.create_or_update_memory("我的 key 是 sk-1234567890abcdefghijklmnop", reject_secrets=True)
        assert c3 == 400
        assert len(st.list_memories(query="量化")) == 1
        ctx, en, auto = st.build_memory_prompt(is_ephemeral=True)
        assert en is True and auto is False and "★" in ctx
        assert st.delete_memory(r["memory"]["id"])[0] == 200
        assert st.clear_memories()[0] == 200 and len(st.list_memories()) == 0
        print("[PASS] memories migration, dedupe, secret filter, search & clear")

        # 5) 定时任务 CRUD 与 target_conv_id
        c, sc = st.create_schedule({
            "name": "早报",
            "prompt": "总结新闻",
            "schedule_kind": "daily",
            "time_spec": "08:30",
            "target_conv_id": "conv_new",
        })
        assert c == 201 and sc["schedule"]["target_conv_id"] == "conv_new", (c, sc)
        sid = sc["schedule"]["id"]
        assert len(st.list_schedules()) == 1
        assert st.delete_schedule(sid)[0] == 200
        assert len(st.list_schedules()) == 0
        print("[PASS] schedules CRUD & target_conv_id")

        # 6) MCP 安全模式拦截 stdio
        c_safe, _ = st_safe.create_mcp_server({"name": "bad", "transport": "stdio", "command": "ls"}, tools_mode="safe")
        assert c_safe == 403, f"safe 模式应拒绝 stdio: {c_safe}"
        c_full, _ = st.create_mcp_server({"name": "ok_stdio", "transport": "stdio", "command": "echo"}, tools_mode="full")
        assert c_full == 201, f"full 模式应允许 stdio: {c_full}"
        print("[PASS] MCP safe vs full stdio policy")

        # 7) 磁盘空间告警阈值与冷却
        pushed: list[tuple] = []
        orig_push = notif_mod.send_bark_push
        orig_du = notif_mod.shutil.disk_usage
        try:
            notif_mod.send_bark_push = lambda url, title, body, **kw: (pushed.append((title, body)) or (True, "ok"))
            notif_mod.shutil.disk_usage = lambda path: SimpleNamespace(total=40 * 1024**3, used=36 * 1024**3, free=4 * 1024**3)
            st.update_notification_settings({"bark_enabled": True, "bark_url": "https://api.day.app/demo123456"}, tools_mode="full")
            ok1, msg1 = st.check_disk_alert(threshold_pct=85, cooldown_sec=3600)
            ok2, msg2 = st.check_disk_alert(threshold_pct=85, cooldown_sec=3600)
            assert ok1 is True and len(pushed) == 1, (ok1, msg1, pushed)
            assert ok2 is False and msg2 == "cooldown", (ok2, msg2)
        finally:
            notif_mod.send_bark_push = orig_push
            notif_mod.shutil.disk_usage = orig_du
        print("[PASS] disk alert threshold & cooldown")

        # 8) 自动生成标题与尊重手动重命名
        import backend.memory_extractor as ext_mod
        orig_llm = ext_mod.call_fast_llm
        try:
            ext_mod.call_fast_llm = lambda sys_p, usr_p, **kw: ("「量化回测框架选择」。", "mock/fast", "")
            tr1 = ext_mod.generate_and_apply_title(st, "conv_new", user_text="帮我对比一下 Python 量化回测框架")
            assert tr1.get("ok") is True and tr1.get("title") == "量化回测框架选择", tr1
            c_row = st.q1("SELECT title, title_source FROM conversations WHERE id='conv_new'")
            assert c_row["title"] == "量化回测框架选择" and c_row["title_source"] == "ai", c_row

            st.x("UPDATE conversations SET title='我的自定义标题', title_source='manual' WHERE id='conv_new'")
            tr2 = ext_mod.generate_and_apply_title(st, "conv_new", user_text="新的提问")
            assert tr2.get("skipped") == "manual", tr2
            c_row2 = st.q1("SELECT title FROM conversations WHERE id='conv_new'")
            assert c_row2["title"] == "我的自定义标题", c_row2
        finally:
            ext_mod.call_fast_llm = orig_llm
        print("[PASS] auto title generation & manual lock")

        # 9) 实时语音陪伴：文本清理、分句、多轮上下文、长期记忆注入与 MP3 返回
        import base64
        import backend.voice_companion as voice_mod
        assert voice_mod.clean_for_tts("**你好**（轻笑），看 [这里](https://example.com)！```py\nx=1\n```") == "你好，看 这里！"
        chunks = voice_mod.split_spoken_sentences("今天天气真不错。晚上想去公园散步吗？顺便买杯热饮吧。")
        assert len(chunks) >= 2 and "今天天气真不错。" in chunks[0], chunks

        st.create_or_update_memory("喜欢晚上散步", category="preference", pinned=True, source="manual")
        captured_prompts: list[tuple[str, list[dict]]] = []
        orig_voice_llm = voice_mod.call_voice_llm
        orig_voice_tts = voice_mod.synthesize_speech
        orig_sched_title = voice_mod.schedule_title_generation
        orig_sched_ext = voice_mod.schedule_extraction
        try:
            def _fake_llm(sys_p, msgs):
                captured_prompts.append((sys_p, list(msgs)))
                return "听起来很惬意呀。**晚上散步**挺解压的。", "mock/voice-fast"

            voice_mod.call_voice_llm = _fake_llm
            voice_mod.synthesize_speech = lambda text, voice="", rate="": b"ID3\x03\x00\x00\x00fake-mp3-data"
            voice_mod.schedule_title_generation = lambda *a, **kw: None
            voice_mod.schedule_extraction = lambda *a, **kw: None

            r1 = voice_mod.handle_voice_turn(
                st,
                conv_id="",
                text="今天好累啊",
                voice="zh-CN-YunxiNeural",
                persona="warm",
            )
            assert r1["conv_id"].startswith("c_"), r1
            assert r1["voice"] == "zh-CN-YunxiNeural"
            assert "**" not in r1["reply"], r1["reply"]
            assert base64.b64decode(r1["first_audio_b64"]).startswith(b"ID3"), r1
            assert r1["first_audio_covers_all"] is True
            assert "喜欢晚上散步" in captured_prompts[0][0], captured_prompts[0][0]

            r2 = voice_mod.handle_voice_turn(
                st,
                conv_id=r1["conv_id"],
                text="那我一会儿出门走走",
                voice="invalid-voice-id",
                persona="casual",
            )
            assert r2["conv_id"] == r1["conv_id"]
            assert r2["voice"] == voice_mod.DEFAULT_VOICE_ID
            assert len(captured_prompts[1][1]) == 3, captured_prompts[1][1]
            assert captured_prompts[1][1][0]["content"] == "今天好累啊"
            assert captured_prompts[1][1][1]["role"] == "assistant"
            assert captured_prompts[1][1][2]["content"] == "那我一会儿出门走走"
        finally:
            voice_mod.call_voice_llm = orig_voice_llm
            voice_mod.synthesize_speech = orig_voice_tts
            voice_mod.schedule_title_generation = orig_sched_title
            voice_mod.schedule_extraction = orig_sched_ext

        assert len(voice_mod.VOICE_PRESETS) == 5 and len(voice_mod.PERSONA_PRESETS) == 3
        print("[PASS] voice companion cleaning, multi-turn history, memory & TTS")

        st.db.close()
        st_safe.db.close()
        print("ALL BACKEND REGRESSION TESTS PASSED.")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    run_tests()
