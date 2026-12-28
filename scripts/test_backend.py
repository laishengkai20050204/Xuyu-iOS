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
        os.environ["XUYU_PRICING_OFFLINE"] = "1"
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
        assert type(detail["conversation"]["pinned"]) is bool and detail["conversation"]["pinned"] is True
        assert type(st._conv_out({"id": "x", "pinned": 0})["pinned"]) is bool
        assert type(st._conv_out({"id": "x", "pinned": 1, "running": 2})["running"]) is bool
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

        # 8) 自动生成标题与尊重手动重命名（默认首选 gpt-6-luna）
        import backend.memory_extractor as ext_mod
        assert ext_mod._pick_extract_targets()[0] == ("responses", "gpt-6-luna"), ext_mod._pick_extract_targets()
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

        # 9) AI 语音转写：本地 SenseVoice 优先、长音频切分、术语修正与 Gemini 回退
        import io as _io
        import wave as _wave
        import numpy as _np
        import backend.speech_transcriber as stt_mod
        assert stt_mod._clean_transcript("[EMPTY]") == ""
        assert stt_mod._clean_transcript("[SILENCE]") == ""
        assert stt_mod._clean_transcript("（静音）") == ""
        assert stt_mod._clean_transcript("无有效人声。") == ""
        assert stt_mod._clean_transcript("```text\n帮我检查 Docker 和 MCP 配置。\n```") == "帮我检查 Docker 和 MCP 配置。"
        assert stt_mod._clean_transcript("「今天用 SideStore 更新絮语」") == "今天用 SideStore 更新絮语"
        assert stt_mod._polish_tech_terms("帮我看下 docker 和 sidestore 的 api") == "帮我看下 Docker 和 SideStore 的 API"

        # 校验 WAV 解码与长音频切分
        def _make_wav_bytes(secs: float, sr: int = 16000) -> bytes:
            b = _io.BytesIO()
            samples = _np.zeros(int(sr * secs), dtype="<i2")
            with _wave.open(b, "wb") as wf:
                wf.setnchannels(1)
                wf.setsampwidth(2)
                wf.setframerate(sr)
                wf.writeframes(samples.tobytes())
            return b.getvalue()

        short_arr, short_sr = stt_mod._decode_wav_mono_float32(_make_wav_bytes(1.0))
        assert short_sr == 16000 and len(stt_mod._split_audio_chunks(short_arr, short_sr)) == 1
        long_arr, long_sr = stt_mod._decode_wav_mono_float32(_make_wav_bytes(35.0))
        assert len(stt_mod._split_audio_chunks(long_arr, long_sr)) == 2

        st.create_or_update_memory("正在维护 Xuyu-iOS 量化项目", category="project", pinned=True, source="manual")
        captured_stt: list[tuple[bytes, str, str]] = []
        orig_stt = stt_mod.call_gemini_audio_stt
        orig_local = stt_mod.call_local_sense_voice
        orig_has_local = stt_mod._has_local_model
        try:
            # 9a) 本地 SenseVoice 优先（跳过 Gemini）
            stt_mod._has_local_model = lambda: True
            stt_mod.call_local_sense_voice = lambda b: ("本地识别 sidestore 完成。", "local/sense-voice-int8")
            stt_mod.call_gemini_audio_stt = lambda *a, **kw: (_ for _ in ()).throw(AssertionError("不应调用 Gemini"))
            res_local = stt_mod.transcribe_audio(st, b"RIFFfakewavdata", mime="audio/x-wav; charset=binary")
            assert res_local["model"] == "local/sense-voice-int8" and "本地识别" in res_local["text"], res_local

            # 9b) 本地失败自动回退 Gemini
            def _boom(_b):
                raise RuntimeError("local boom")

            def _fake_stt(audio_bytes, mime, vocab_hint=""):
                captured_stt.append((audio_bytes, mime, vocab_hint))
                return "帮我看看 Xuyu-iOS 的 docker 日志。", "gemini-3.5-flash-lite"

            stt_mod.call_local_sense_voice = _boom
            stt_mod.call_gemini_audio_stt = _fake_stt
            res = stt_mod.transcribe_audio(st, b"RIFFfakewavdata", mime="audio/x-wav; charset=binary", hint="部署排查")
            assert res["text"] == "帮我看看 Xuyu-iOS 的 Docker 日志。", res
            assert res["model"] == "gemini-3.5-flash-lite"
            assert res["bytes"] == len(b"RIFFfakewavdata")
            assert captured_stt[0][1] == "audio/wav", captured_stt[0]
            assert "Xuyu-iOS" in captured_stt[0][2] and "部署排查" in captured_stt[0][2], captured_stt[0][2]

            for bad_bytes in (b"", b"x" * (stt_mod.MAX_AUDIO_BYTES + 1)):
                try:
                    stt_mod.transcribe_audio(st, bad_bytes)
                    raise AssertionError("应拒绝空音频或超大音频")
                except ValueError:
                    pass
        finally:
            stt_mod.call_gemini_audio_stt = orig_stt
            stt_mod.call_local_sense_voice = orig_local
            stt_mod._has_local_model = orig_has_local
        print("[PASS] AI audio transcription (local SenseVoice + chunking + Gemini fallback)")

        # 10) 跨对话全文检索 JSON（多词 AND 优先、OR 回退、返回 message_id 与摘要）
        st.x(
            "INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
            ("msg_s1", "conv_new", 1, "user", "帮我排查 Nginx 8443 证书续期问题", "done", "gpt", "", now),
        )
        st.x(
            "INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
            ("msg_s2", "conv_old", 1, "assistant", "量化回测框架推荐 vectorbt", "done", "gpt", "", now - 50),
        )
        sr1 = st.search_conversations_json("Nginx 续期")
        assert len(sr1) == 1 and sr1[0]["conv_id"] == "conv_new" and sr1[0]["hits"][0]["message_id"] == "msg_s1", sr1
        sr2 = st.search_conversations_json("vectorbt 不存在的词")
        assert len(sr2) == 1 and sr2[0]["conv_id"] == "conv_old", sr2
        assert st.search_conversations_json("") == []
        print("[PASS] cross-conversation full-text search JSON")

        # 11) 对话工作区文件列表与路径穿越防护
        ws_c, ws_in, ws_out, ws_sc = st.ensure_workspace("conv_new")
        with open(os.path.join(ws_sc, "notes.txt"), "w", encoding="utf-8") as f:
            f.write("hello")
        with open(os.path.join(ws_sc, ".secret"), "w", encoding="utf-8") as f:
            f.write("hidden")
        wfiles = st.list_workspace_files("conv_new")
        wpaths = {x["path"] for x in wfiles}
        assert "scratch/notes.txt" in wpaths and "outbox/demo.html" in wpaths and "scratch/.secret" not in wpaths, wpaths
        assert st.resolve_workspace_file("conv_new", "scratch/notes.txt") is not None
        assert st.resolve_workspace_file("conv_new", "../conv_old/secret.txt") is None
        assert st.resolve_workspace_file("conv_new", "scratch/../../xuyu.db") is None
        assert st.resolve_workspace_file("conv_new", "/etc/passwd") is None
        print("[PASS] workspace file listing & path traversal guard")

        # 12) 定时任务执行记录查询与级联删除
        c_sc, sc_res = st.create_schedule({
            "name": "测试记录任务",
            "prompt": "你好",
            "schedule_kind": "daily",
            "time_spec": "09:00",
        })
        assert c_sc == 201
        sid2 = sc_res["schedule"]["id"]
        st.x(
            "INSERT INTO runs(id,conv_id,asst_msg_id,model,request,status,error,created_at,finished_at) VALUES(?,?,?,?,?,?,?,?,?)",
            ("run_sch1", "conv_new", "m_sch1", "gpt", None, "done", "", now, now + 3),
        )
        st.x(
            "INSERT INTO schedule_runs(id,schedule_id,conv_id,run_id,trigger_type,created_at) VALUES(?,?,?,?,?,?)",
            ("srun_test1", sid2, "conv_new", "run_sch1", "manual", now),
        )
        sc_list = st.list_schedules()
        hit_sc = next(x for x in sc_list if x["id"] == sid2)
        assert hit_sc["last_status"] == "done", hit_sc
        c_sr, sr_data = st.list_schedule_runs(sid2)
        assert c_sr == 200 and len(sr_data["data"]) == 1 and sr_data["data"][0]["status"] == "done", sr_data
        assert st.delete_schedule(sid2)[0] == 200
        assert st.q1("SELECT id FROM schedule_runs WHERE schedule_id=?", (sid2,)) is None
        print("[PASS] schedule run history & cascade delete")

        # 13) 双引擎子代理遥测（Codex collabAgentToolCall & Claude parent_id）
        from engines import AgentInput, AgentSnapshot
        from engines.codex_sdk import CodexSDKEngine, _CodexTaskState
        from engines.claude_sdk import ClaudeSDKAgent, _TaskState

        dummy_inp = AgentInput(
            session_key="admin:c1", title="test", text="test",
            model="openai-agent/gpt-6.2-sol", user_id="admin", tools_mode="full",
            cwd="/tmp", workspace_dir="/tmp", inbox_dir="/tmp", outbox_dir="/tmp", scratch_dir="/tmp",
        )
        cx = CodexSDKEngine()
        cx_rec = _CodexTaskState(task_id="t1", inp=dummy_inp, snapshot=AgentSnapshot(task_id="t1", status="running"))
        fake_item_start = SimpleNamespace(
            type="collabAgentToolCall", id="call_sub_1", tool="spawnAgent",
            prompt="调研 SQLite WAL 调优参数", model="gpt-6.2-sol", receiver_thread_ids=["th_sub_1"],
        )
        cx._handle_item_started(cx_rec, fake_item_start)
        assert len(cx_rec.snapshot.trace) == 1
        assert cx_rec.snapshot.trace[0]["name"] == "Agent"
        assert "SQLite WAL" in cx_rec.snapshot.trace[0]["detail"]
        fake_item_done = SimpleNamespace(
            type="collabAgentToolCall", id="call_sub_1", status="completed",
            agents_states={"th_sub_1": SimpleNamespace(status="completed", message="建议开启 synchronous=NORMAL")},
        )
        cx._handle_item_completed(cx_rec, fake_item_done)
        assert cx_rec.snapshot.trace[0]["running"] is False
        assert "synchronous=NORMAL" in (cx_rec.snapshot.trace[0]["result"] or "")

        cl = ClaudeSDKAgent()
        cl_rec = _TaskState(task_id="t2", inp=dummy_inp, snapshot=AgentSnapshot(task_id="t2", status="running"))
        cl._add_step(cl_rec, "s_child", "Bash", "ls -la", "{}", sub=True, parent_id="agent_parent_1")
        assert cl_rec.snapshot.trace[0]["parent_id"] == "agent_parent_1" and cl_rec.snapshot.trace[0]["sub"] is True
        print("[PASS] subagent telemetry (Codex collab & Claude parent_id)")

        # 14) Modelflare API 计费估算、分组倍率、补全与账本去重汇总
        from backend.pricing import estimate_cost_usd, enrich_stats_with_cost, get_usd_to_cny
        assert abs(get_usd_to_cny() - 6.64) < 1e-6
        c_codex = estimate_cost_usd(
            "openai-agent/gpt-6.2-sol",
            input_tokens=1_000_000,
            cached_input_tokens=800_000,
            output_tokens=10_000,
            cached_included_in_input=True,
        )
        # Modelflare openai-stable (0.08): (0.2*2 + 0.8*0.1 + 0.01*10) * 0.08 = 0.58 * 0.08 = 0.0464
        assert abs(c_codex - 0.0464) < 1e-6, c_codex
        c_claude = estimate_cost_usd(
            "claude-agent/claude-sonnet-5-6",
            input_tokens=100_000,
            cached_input_tokens=500_000,
            cache_write_tokens=100_000,
            output_tokens=10_000,
            cached_included_in_input=False,
        )
        # Modelflare claude-stable (0.315): (0.1*2 + 0.5*0.1 + 0.1*2.5 + 0.01*10) * 0.315 = 0.60 * 0.315 = 0.189
        assert abs(c_claude - 0.189) < 1e-6, c_claude
        os.environ["XUYU_MODELFLARE_GROUP"] = "openai-award"
        try:
            c_award = estimate_cost_usd(
                "openai-agent/gpt-6.2-sol",
                input_tokens=1_000_000,
                cached_input_tokens=800_000,
                output_tokens=10_000,
                cached_included_in_input=True,
            )
            # openai-award (0.03): 0.58 * 0.03 = 0.0174
            assert abs(c_award - 0.0174) < 1e-6, c_award
        finally:
            os.environ.pop("XUYU_MODELFLARE_GROUP", None)
        enr = enrich_stats_with_cost({"input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 10_000, "turns": 5}, fallback_model="gpt-6.2-sol")
        assert abs(enr["cost_usd"] - 0.0464) < 1e-6 and enr["cost_estimated"] is True and enr["pricing_provider"] == "modelflare-v2", enr
        # openai-first-topup (0.015) + long-context (>272k: input 4, cached 0.2, output 15)
        c_first_lc = estimate_cost_usd(
            "openai-agent/gpt-6.2-sol",
            input_tokens=400_000,
            cached_input_tokens=300_000,
            output_tokens=10_000,
            cached_included_in_input=True,
            context_tokens=400_000,
            group_override="openai-first-topup",
        )
        # (0.1*4 + 0.3*0.2 + 0.01*15) * 0.015 = (0.4 + 0.06 + 0.15) * 0.015 = 0.61 * 0.015 = 0.00915
        assert abs(c_first_lc - 0.00915) < 1e-6, c_first_lc
        enr_base = enrich_stats_with_cost(
            {"input_tokens": 400_000, "output_tokens": 10_000, "base_cost_usd": 0.61, "model": "gpt-6.2-sol"},
            group_override="openai-first-topup",
        )
        assert abs(enr_base["cost_usd"] - 0.00915) < 1e-6 and enr_base["pricing_provider"] == "modelflare-v2", enr_base
        enr_legacy_zero = enrich_stats_with_cost({"cost_usd": 4.17, "model": "gpt-6.2-sol"})
        assert "cost_usd" not in enr_legacy_zero, enr_legacy_zero
        st.record_api_usage(source="chat", model="openai-agent/gpt-6.2-sol", input_tokens=1000, output_tokens=200, cost_usd=0.0123, msg_id="msg_dedup_1")
        st.record_api_usage(source="chat", model="openai-agent/gpt-6.2-sol", input_tokens=1000, output_tokens=200, cost_usd=0.9999, msg_id="msg_dedup_1")
        st.record_api_usage(source="memory", model="gemini/gemini-3.5-flash-lite", input_tokens=500, output_tokens=100, cost_usd=0.0001, estimated=True)
        # 旧版无 token 虚高记录应被清理
        st.record_api_usage(source="chat", model="gpt-6.2-sol", input_tokens=0, output_tokens=0, cost_usd=99.0, estimated=False, msg_id="msg_bogus_0")
        # 历史回填测试
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,created_at,stats_json) VALUES(?,?,?,?,?,?,?,?,?)",
             ("msg_hist_1", "conv_new", 99, "assistant", "hi", "done", "openai-agent/gpt-6.2-sol", now,
              json.dumps({"input_tokens": 1_000_000, "cached_input_tokens": 800_000, "output_tokens": 10_000, "turns": 5})))
        st._reprice_api_usage_locked(force=True)
        st._init_usage_schema()
        usg = st.get_usage_summary(days=30)
        assert usg["all_time"]["calls"] == 3, usg["all_time"]
        assert abs(usg["usd_to_cny"] - 6.64) < 1e-6
        assert len(usg["daily"]) == 14
        st.set_modelflare_group("openai-first-topup")
        usg_ft = st.get_usage_summary(days=30)
        assert usg_ft["pricing_group"] == "openai-first-topup", usg_ft["pricing_group"]
        assert usg_ft["all_time"]["calls"] == 3, usg_ft["all_time"]
        # 每周订阅额度默认 $5 / enforced=True，低于已用金额时应拦截 create_message (429)
        wq_def = usg_ft["weekly_quota"]
        assert abs(wq_def["limit_usd"] - 5.0) < 1e-6 and wq_def["enforced"] is True and wq_def["exceeded"] is False, wq_def
        code_b0, _ = st.update_usage_budget({"weekly_limit_usd": 0.50, "enforced": True, "modelflare_group": "openai-first-topup"})
        assert code_b0 == 200
        st.record_api_usage(source="chat", model="gpt-6.2-sol", input_tokens=1000, output_tokens=100, cost_usd=0.60, estimated=True)
        b_res = st.get_usage_summary(days=30)
        assert b_res["weekly_quota"]["exceeded"] is True, b_res["weekly_quota"]
        c_block, block_err = st.create_message("conv_new", {"text": "超额测试", "model": "openai-agent/gpt-6.2-sol"})
        assert c_block == 429 and block_err["error"]["code"] == "weekly_budget_exceeded", (c_block, block_err)
        code_u, u_res = st.update_usage_budget({"enforced": False})
        assert code_u == 200 and u_res["weekly_quota"]["exceeded"] is False
        ok_b2, _ = st.check_weekly_budget()
        assert ok_b2 is True
        st.update_usage_budget({"weekly_limit_usd": 5.0, "enforced": True})
        print("[PASS] modelflare v2 pricing, long-context tier, group override, weekly $5 quota & zero-token cleanup")

        # 17) 项目系统（CRUD、知识库文件、指令注入、对话归属、删除项目保留对话）
        c_p, p_res = st.create_project({
            "name": "量化研究",
            "description": "策略研发与回测",
            "instructions": "始终用中文给出夏普比率与最大回撤分析",
            "icon": "chart.line.uptrend.xyaxis",
        })
        assert c_p == 201 and p_res["project"]["name"] == "量化研究", (c_p, p_res)
        pid = p_res["project"]["id"]
        c_f, f_res = st.add_project_file(pid, {"title": "风控规范.md", "content": "单笔最大亏损不超过 1.5%"})
        assert c_f == 201 and f_res["file"]["title"] == "风控规范.md", (c_f, f_res)
        # 项目记忆 CRUD、密钥拦截、去重、开关注入与自动提炼
        c_pm, pm_res = st.create_or_update_project_memory(pid, content="回测基准统一使用沪深300", source="manual")
        assert c_pm == 201, (c_pm, pm_res)
        c_dup, dup_res = st.create_or_update_project_memory(pid, content="回测基准统一使用沪深300", source="manual")
        assert c_dup == 200 and dup_res.get("deduped") is True, (c_dup, dup_res)
        c_sec, _ = st.create_or_update_project_memory(pid, content="token sk-1234567890abcdefghijklmnop", source="ai")
        assert c_sec == 400, c_sec
        prompt_txt = st.build_project_prompt(pid)
        assert "量化研究" in prompt_txt and "夏普比率" in prompt_txt and "1.5%" in prompt_txt and "沪深300" in prompt_txt, prompt_txt
        st.update_project(pid, {"memory_enabled": False})
        prompt_off = st.build_project_prompt(pid)
        assert "沪深300" not in prompt_off, prompt_off
        st.update_project(pid, {"memory_enabled": True})
        st.x("UPDATE conversations SET project_id=? WHERE id='conv_new'", (pid,))
        orig_llm_u = ext_mod.call_fast_llm_with_usage
        try:
            ext_mod.call_fast_llm_with_usage = lambda sys_p, usr_p, **kw: (
                '{"actions": [{"op": "add", "content": "滑点参数默认设为千分之一"}]}', "mock/luna", "", {}
            )
            pm_ext = ext_mod.extract_and_apply_project(st, pid, "conv_new")
            assert pm_ext.get("added") == 1, pm_ext
        finally:
            ext_mod.call_fast_llm_with_usage = orig_llm_u
        detail = st.get_project(pid)
        assert detail and detail["project"]["conv_count"] == 1 and detail["project"]["file_count"] == 1 and detail["project"]["memory_count"] == 2, detail
        c_dp, _ = st.delete_project(pid)
        assert c_dp == 200
        assert st.list_project_memories(pid) == []
        surviving = st.q1("SELECT id, project_id FROM conversations WHERE id='conv_new'")
        assert surviving and surviving["project_id"] == "", surviving
        print("[PASS] projects CRUD, project memory, auto-extract, knowledge files, prompt injection & safe delete")

        # 15) 排队撤回（仅 queued 可撤回，running 拒绝 409）
        import asyncio
        st.x("INSERT INTO conversations(id,title,model,created_at,updated_at) VALUES(?,?,?,?,?)",
             ("conv_q", "排队测试", "openai-agent/gpt-6.2-sol", now, now))
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,created_at) VALUES(?,?,?,?,?,?,?,?)",
             ("u_run", "conv_q", 1, "user", "主任务", "done", "openai-agent/gpt-6.2-sol", now))
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
             ("a_run", "conv_q", 2, "assistant", "", "running", "openai-agent/gpt-6.2-sol", "r_run", now))
        st.x("INSERT INTO runs(id,conv_id,asst_msg_id,model,request,status,created_at,user_text) VALUES(?,?,?,?,?,?,?,?)",
             ("r_run", "conv_q", "a_run", "openai-agent/gpt-6.2-sol", None, "running", now, "主任务"))

        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,created_at) VALUES(?,?,?,?,?,?,?,?)",
             ("u_q1", "conv_q", 3, "user", "待撤回消息", "done", "openai-agent/gpt-6.2-sol", now + 1))
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
             ("a_q1", "conv_q", 4, "assistant", "", "queued", "openai-agent/gpt-6.2-sol", "r_q1", now + 1))
        st.x("INSERT INTO runs(id,conv_id,asst_msg_id,model,request,status,created_at,user_text) VALUES(?,?,?,?,?,?,?,?)",
             ("r_q1", "conv_q", "a_q1", "openai-agent/gpt-6.2-sol", None, "queued", now + 1, "待撤回消息"))

        code_409, _ = st.recall_queued_run("r_run")
        assert code_409 == 409, code_409
        code_ok, rec_res = st.recall_queued_run("r_q1")
        assert code_ok == 200 and rec_res["text"] == "待撤回消息", (code_ok, rec_res)
        assert st.q1("SELECT id FROM runs WHERE id='r_q1'") is None
        assert st.q1("SELECT id FROM messages WHERE id='u_q1'") is None
        assert st.q1("SELECT id FROM messages WHERE id='a_q1'") is None
        print("[PASS] recall_queued_run & running 409 guard")

        # 16) 排队直接发送：原生中途注入（不打断当前）+ 回退置顶
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,created_at) VALUES(?,?,?,?,?,?,?,?)",
             ("u_q2", "conv_q", 3, "user", "补充要求A", "done", "openai-agent/gpt-6.2-sol", now + 2))
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
             ("a_q2", "conv_q", 4, "assistant", "", "queued", "openai-agent/gpt-6.2-sol", "r_q2", now + 2))
        st.x("INSERT INTO runs(id,conv_id,asst_msg_id,model,request,status,created_at,user_text) VALUES(?,?,?,?,?,?,?,?)",
             ("r_q2", "conv_q", "a_q2", "openai-agent/gpt-6.2-sol", None, "queued", now + 2, "补充要求A"))

        steered_calls = []
        class FakeSteerEngine:
            id = "fake"
            async def steer(self, task_id, text, files=None):
                steered_calls.append((task_id, text))
                return True
        st.live_runs["r_run"] = {"engine": FakeSteerEngine(), "task_id": "tk_live", "conv_id": "conv_q", "asst_msg_id": "a_run"}
        c_sn, sn_res = asyncio.run(st.send_queued_now("r_q2"))
        assert c_sn == 200 and sn_res["mode"] == "steered" and steered_calls == [("tk_live", "补充要求A")], (c_sn, sn_res, steered_calls)
        assert st.q1("SELECT id FROM runs WHERE id='r_run'")["id"] == "r_run"  # 当前任务未被停止
        assert st.q1("SELECT id FROM runs WHERE id='r_q2'") is None
        assert st.q1("SELECT id FROM messages WHERE id='a_q2'") is None
        ords = [(r["id"], r["ord"]) for r in st.q("SELECT id, ord FROM messages WHERE conv_id='conv_q' ORDER BY ord")]
        assert ords == [("u_run", 1), ("u_q2", 2), ("a_run", 3)], ords

        # 回退置顶测试（引擎不支持 steer 时不打断当前运行，将后排消息置顶）
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,created_at) VALUES(?,?,?,?,?,?,?,?)",
             ("u_q3", "conv_q", 4, "user", "队首", "done", "openai-agent/gpt-6.2-sol", now + 3))
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
             ("a_q3", "conv_q", 5, "assistant", "", "queued", "openai-agent/gpt-6.2-sol", "r_q3", now + 3))
        st.x("INSERT INTO runs(id,conv_id,asst_msg_id,model,request,status,created_at,user_text) VALUES(?,?,?,?,?,?,?,?)",
             ("r_q3", "conv_q", "a_q3", "openai-agent/gpt-6.2-sol", None, "queued", now + 3, "队首"))
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,created_at) VALUES(?,?,?,?,?,?,?,?)",
             ("u_q4", "conv_q", 6, "user", "插队置顶", "done", "openai-agent/gpt-6.2-sol", now + 4))
        st.x("INSERT INTO messages(id,conv_id,ord,role,content,status,model,run_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
             ("a_q4", "conv_q", 7, "assistant", "", "queued", "openai-agent/gpt-6.2-sol", "r_q4", now + 4))
        st.x("INSERT INTO runs(id,conv_id,asst_msg_id,model,request,status,created_at,user_text) VALUES(?,?,?,?,?,?,?,?)",
             ("r_q4", "conv_q", "a_q4", "openai-agent/gpt-6.2-sol", None, "queued", now + 4, "插队置顶"))
        class NoSteerEngine:
            id = "fake"
            async def steer(self, task_id, text, files=None):
                return False
        st.live_runs["r_run"] = {"engine": NoSteerEngine(), "task_id": "tk_live", "conv_id": "conv_q", "asst_msg_id": "a_run"}
        c_pr, pr_res = asyncio.run(st.send_queued_now("r_q4"))
        assert c_pr == 200 and pr_res["mode"] == "prioritized", (c_pr, pr_res)
        first_q = st.q1("SELECT id FROM runs WHERE conv_id='conv_q' AND status='queued' ORDER BY created_at LIMIT 1")
        assert first_q["id"] == "r_q4", first_q
        st.live_runs.pop("r_run", None)
        print("[PASS] send_queued_now (native steer & non-destructive prioritize fallback)")

        # 18) ask_user 选项对象归一化 + create_artifact_resume 续跑（无 NameError）+ 续跑/定时任务周额度拦截
        from engines._common import build_ask_user_card

        card_obj, _ = build_ask_user_card(
            title="想先了解你什么？",
            fields_json=json.dumps([
                {
                    "id": "f1",
                    "type": "radio",
                    "label": "你最近最想聊什么？",
                    "options": [
                        {"label": "考研复试与学习", "value": "study"},
                        {"label": "游戏与娱乐", "value": "games"},
                        {"label": "生活近况", "value": "life"},
                    ],
                    "default": "games",
                },
                {
                    "id": "f2",
                    "type": "multiselect",
                    "label": "偏好风格",
                    "options": ["轻松简短", {"text": "深入一点", "id": "deep"}],
                    "default": ["deep"],
                },
            ], ensure_ascii=False),
        )
        assert card_obj is not None
        assert card_obj["fields"][0]["type"] == "single_choice"
        assert card_obj["fields"][0]["options"] == ["考研复试与学习", "游戏与娱乐", "生活近况"], card_obj["fields"][0]
        assert card_obj["fields"][0]["default"] == "游戏与娱乐" and card_obj["state"]["f1"] == "游戏与娱乐", card_obj
        assert card_obj["fields"][1]["type"] == "multi_choice"
        assert card_obj["fields"][1]["options"] == ["轻松简短", "深入一点"]
        assert card_obj["state"]["f2"] == ["深入一点"]

        # 正常续跑（不报 NameError）
        import backend.store as store_mod
        orig_submit_coro = store_mod.submit_coro
        dispatched_runs = []
        try:
            def _fake_submit(coro):
                dispatched_runs.append(True)
                coro.close()
                return None

            store_mod.submit_coro = _fake_submit
            art_row = {
                "id": card_obj["id"],
                "title": card_obj["title"],
                "scope": "session",
                "mode": "prompt",
                "spec_json": json.dumps({"fields": card_obj["fields"]}, ensure_ascii=False),
            }
            c_res, res_body = st.create_artifact_resume(
                conv_id="conv_new",
                art_row=art_row,
                state={"f1": "游戏与娱乐", "f2": ["深入一点"]},
                summary="",
                model="openai-agent/gpt-6.2-sol",
            )
            assert c_res == 200 and res_body.get("run_id") and len(dispatched_runs) == 1, (c_res, res_body)

            # 超额后应同时拦截 create_artifact_resume 与 trigger_schedule（自动触发仍推进 next_run_at 避免死循环）
            st.update_usage_budget({"weekly_limit_usd": 0.10, "enforced": True})
            c_res429, res429 = st.create_artifact_resume(
                conv_id="conv_new",
                art_row=art_row,
                state={"f1": "生活近况"},
                summary="",
                model="openai-agent/gpt-6.2-sol",
            )
            assert c_res429 == 429 and res429["error"]["code"] == "weekly_budget_exceeded", (c_res429, res429)

            c_sch, sch_body = st.create_schedule({
                "name": "超额测试任务",
                "prompt": "ping",
                "schedule_kind": "once",
                "time_spec": "+10m",
                "target_conv_id": "conv_new",
            })
            assert c_sch == 201
            sch_id = sch_body["schedule"]["id"]
            c_trig_m, trig_m = st.trigger_schedule(sch_id, manual=True)
            assert c_trig_m == 429 and trig_m["error"]["code"] == "weekly_budget_exceeded", (c_trig_m, trig_m)
            # 手动触发失败保持 enabled=1
            assert st.q1("SELECT enabled FROM scheduled_tasks WHERE id=?", (sch_id,))["enabled"] == 1
            # 自动触发失败时 once 任务关闭 enabled=0 防止每 20s 死循环
            c_trig_a, _ = st.trigger_schedule(sch_id, manual=False)
            assert c_trig_a == 429
            assert st.q1("SELECT enabled FROM scheduled_tasks WHERE id=?", (sch_id,))["enabled"] == 0
            st.delete_schedule(sch_id)
            st.update_usage_budget({"weekly_limit_usd": 5.0, "enforced": True})
        finally:
            store_mod.submit_coro = orig_submit_coro
        print("[PASS] ask_user dict-options normalization, create_artifact_resume & schedule/artifact budget guards")

        # 19) SDUI (emit_ui) 校验/归一化、深度与节点数护栏、URL 安全拦截、持久化与原地升级
        from engines.sdui import build_sdui_card

        sdui_card, sdui_msg = build_sdui_card(
            title="策略看板",
            description="极简曜石原生界面",
            scope="account",
            ui_json=json.dumps({
                "state": {"tab": "概览"},
                "root": {
                    "type": "column",
                    "spacing": "md",
                    "children": [
                        {
                            "type": "segmented",
                            "bind": "tab",
                            "options": [{"label": "概览", "value": "overview"}, "明细"],
                        },
                        {
                            "type": "grid",
                            "columns": 2,
                            "when": {"eq": ["tab", "概览"]},
                            "children": [
                                {"type": "kpi", "label": "胜率", "value": "64.2%", "delta": "+3.1%", "tone": "positive"},
                                {"type": "metric", "label": "回撤", "value": "-1.8%", "tone": "secondary"},
                            ],
                        },
                        {
                            "type": "chart",
                            "kind": "area",
                            "when": {"eq": ["tab", "概览"]},
                            "series": [{"x": "Mon", "y": 1.2}, {"x": "Tue", "y": 2.4}],
                        },
                        {
                            "type": "checkbox",
                            "bind": "strict",
                            "label": "启用严格风控",
                            "default": True,
                            "when": {"eq": ["tab", "明细"]},
                        },
                        {
                            "type": "button",
                            "label": "刷新数据",
                            "style": "primary",
                            "action": {"type": "submit", "summary": "刷新看板"},
                        },
                        {
                            "type": "button",
                            "label": "非法链接",
                            "action": {"type": "open_url", "url": "javascript:alert(1)"},
                        },
                    ],
                },
            }, ensure_ascii=False),
        )
        assert sdui_card is not None and sdui_card["type"] == "sdui" and sdui_card["mode"] == "synced", (sdui_card, sdui_msg)
        root_n = sdui_card["ui"]
        assert root_n["type"] == "vstack"
        assert root_n["children"][0]["type"] == "choice" and root_n["children"][0]["options"] == ["概览", "明细"]
        assert root_n["children"][1]["children"][0]["type"] == "metric" and root_n["children"][1]["children"][0]["tone"] == "success"
        assert root_n["children"][2]["type"] == "chart" and len(root_n["children"][2]["series"]) == 2
        assert root_n["children"][3]["type"] == "toggle" and root_n["children"][3]["style"] == "check"
        assert sdui_card["state"]["strict"] is True
        # javascript: URL 按钮应被安全拦截过滤
        assert len(root_n["children"]) == 5, root_n["children"]

        # 深度超限护栏（>6 层拒绝）
        deep = {"type": "text", "text": "leaf"}
        for _ in range(7):
            deep = {"type": "vstack", "children": [deep]}
        bad_card, bad_msg = build_sdui_card(title="太深", ui_json=json.dumps(deep))
        assert bad_card is None and "嵌套深度" in bad_msg, (bad_card, bad_msg)

        # 持久化注册 + artifact_dto 返回 ui 字段 + 原地升级保留 state
        st.register_stateful_artifact(
            aid=sdui_card["id"],
            conv_id="conv_new",
            msg_id="msg_sdui_1",
            kind="sdui",
            mode="synced",
            title=sdui_card["title"],
            spec={"ui": sdui_card["ui"], "version": 1},
            initial_state=sdui_card["state"],
            scope="account",
            description=sdui_card["description"] or "",
        )
        acc_sdui = st.get_account_artifact(sdui_card["id"])
        assert acc_sdui and acc_sdui["kind"] == "sdui" and acc_sdui["card"]["ui"]["type"] == "vstack", acc_sdui
        merged_a, merged_c = st.merge_artifact_states("msg_sdui_1", [], [dict(sdui_card, ui=None)])
        assert merged_c[0]["ui"]["type"] == "vstack", merged_c

        # SDUI 别名改写（choice {label, value} 与 when / set_state 自动对齐）与 toggle_state 动作
        alias_card, alias_msg = build_sdui_card(
            title="视角切换",
            ui_json=json.dumps({
                "state": {"tab": "detail", "expanded": False},
                "root": {
                    "type": "vstack",
                    "children": [
                        {"type": "choice", "bind": "tab", "options": [{"label": "概览", "value": "overview"}, {"label": "详情", "value": "detail"}]},
                        {"type": "text", "text": "详情内容", "when": {"eq": ["tab", "detail"]}},
                        {"type": "button", "label": "回概览", "action": {"type": "set_state", "tab": "overview"}},
                        {"type": "button", "label": "展开", "action": {"type": "toggle_state", "key": "expanded"}},
                    ],
                },
            }, ensure_ascii=False),
        )
        assert alias_card is not None, alias_msg
        assert alias_card["state"]["tab"] == "详情", alias_card["state"]
        assert alias_card["ui"]["children"][1]["when"] == {"eq": ["tab", "详情"]}, alias_card["ui"]["children"][1]
        assert alias_card["ui"]["children"][2]["action"] == {"type": "set_state", "patch": {"tab": "概览"}}, alias_card["ui"]["children"][2]
        assert alias_card["ui"]["children"][3]["action"] == {"type": "toggle_state", "key": "expanded"}, alias_card["ui"]["children"][3]
        print("[PASS] emit_ui (SDUI) validator, alias rewrite, security guardrails & artifact persistence")

        # 12) 可扩展按需技能引擎（渐进式披露、三层发现、自定义增删、防路径穿越）与 Office 工具链实测
        from engines.skills import (
            build_skills_catalog_line,
            delete_user_skill,
            discover_skills,
            get_skill_detail_dto,
            list_skills_dto,
            load_skill_text,
            save_user_skill,
        )
        full_skills = discover_skills(tools_mode="full", user_skills_dir=st.skills_root, global_skills_dir="")
        full_names = {s.name for s in full_skills}
        assert {"docx", "xlsx", "pptx", "pdf"}.issubset(full_names), full_names
        safe_skills = discover_skills(tools_mode="safe", user_skills_dir=st.skills_root, global_skills_dir="")
        assert not ({"docx", "xlsx", "pptx", "pdf"} & {s.name for s in safe_skills}), safe_skills

        cat_line = build_skills_catalog_line(tools_mode="full", tool_prefix="mcp__xuyu__", user_skills_dir=st.skills_root)
        assert "mcp__xuyu__load_skill" in cat_line and "mcp__xuyu__manage_skill" in cat_line
        assert "OOXML" not in cat_line and len(cat_line) < 600, f"技能索引过长，浪费 Token: {len(cat_line)}"

        # 按别名按需加载内置技能（验证占位符替换）
        docx_body, docx_ok = load_skill_text("word", tools_mode="full", user_skills_dir=st.skills_root, global_skills_dir="")
        assert docx_ok and "office_tool.py" in docx_body and "{{OFFICE_TOOL}}" not in docx_body, docx_body[:200]

        # 新增用户自定义技能（safe 模式也可用）+ 附带资源文件 + 路径穿越拦截 + 删除
        ok_save, msg_save, dto_save = save_user_skill(
            st.skills_root,
            name="paper-polish",
            description="学术论文中英文润色与结构检查",
            content="先检查逻辑连贯性，再润色学术表达。",
            aliases="polish, 润色",
            requires_full=False,
        )
        assert ok_save and dto_save and dto_save["name"] == "paper-polish", (ok_save, msg_save)
        with open(os.path.join(st.skills_root, "paper-polish", "checklist.md"), "w", encoding="utf-8") as f:
            f.write("- 摘要明确贡献\n")
        safe_after = discover_skills(tools_mode="safe", user_skills_dir=st.skills_root, global_skills_dir="")
        assert any(s.name == "paper-polish" for s in safe_after), safe_after
        p_txt, p_ok = load_skill_text("润色", tools_mode="safe", user_skills_dir=st.skills_root, global_skills_dir="")
        assert p_ok and "逻辑连贯性" in p_txt and "checklist.md" in p_txt, p_txt
        r_txt, r_ok = load_skill_text("paper-polish", file="checklist.md", tools_mode="safe", user_skills_dir=st.skills_root, global_skills_dir="")
        assert r_ok and "摘要明确贡献" in r_txt, r_txt
        bad_txt, bad_ok = load_skill_text("paper-polish", file="../../xuyu.db", tools_mode="safe", user_skills_dir=st.skills_root, global_skills_dir="")
        assert not bad_ok and "拒绝" in bad_txt, (bad_ok, bad_txt)
        detail_dto = get_skill_detail_dto("paper-polish", tools_mode="safe", user_skills_dir=st.skills_root)
        assert detail_dto and detail_dto["editable"] is True and "checklist.md" in detail_dto["resources"], detail_dto
        assert any(x["name"] == "paper-polish" for x in list_skills_dto(tools_mode="safe", user_skills_dir=st.skills_root))
        ok_del, _ = delete_user_skill(st.skills_root, "paper-polish")
        assert ok_del
        assert not any(s.name == "paper-polish" for s in discover_skills(tools_mode="safe", user_skills_dir=st.skills_root, global_skills_dir=""))

        # 实测 office_tool.py（Excel LibreOffice 公式重算 + 中文 Word 渲染缩略图拼图）
        office_tool = os.path.join(SERVER_DIR, "skills", "scripts", "office_tool.py")
        if os.path.isfile(office_tool) and shutil.which("soffice") and shutil.which("pdftoppm"):
            import subprocess
            import openpyxl
            import docx as py_docx

            off_dir = os.path.join(tmp, "office_test")
            os.makedirs(off_dir, exist_ok=True)

            # Excel 公式重算
            xlsx_path = os.path.join(off_dir, "budget.xlsx")
            wb = openpyxl.Workbook()
            ws = wb.active
            ws.title = "预算"
            ws.append(["项目", "金额"])
            ws.append(["服务器", 120])
            ws.append(["域名", 80])
            ws.append(["合计", "=SUM(B2:B3)"])
            wb.save(xlsx_path)

            res_x = subprocess.run(
                [sys.executable, office_tool, "recalc-xlsx", xlsx_path, "--in-place"],
                capture_output=True, text=True, timeout=60, check=True,
            )
            xr = json.loads(res_x.stdout)
            assert xr["ok"] is True and xr["error_count"] == 0 and xr["total_formulas"] == 1, xr
            wb_check = openpyxl.load_workbook(xlsx_path, data_only=True)
            assert wb_check["预算"]["B4"].value == 200, wb_check["预算"]["B4"].value

            # 中文 Word 转 PDF + 缩略图拼图
            docx_path = os.path.join(off_dir, "report.docx")
            d = py_docx.Document()
            d.add_heading("絮语办公引擎自检", level=1)
            d.add_paragraph("测试 Noto Sans CJK SC 中文渲染与无头排版验收。")
            d.save(docx_path)

            ren_dir = os.path.join(off_dir, "render_out")
            res_d = subprocess.run(
                [sys.executable, office_tool, "render", docx_path, ren_dir, "--grid", "--dpi", "96"],
                capture_output=True, text=True, timeout=60, check=True,
            )
            dr = json.loads(res_d.stdout)
            assert dr["ok"] is True and dr["total_pages"] >= 1 and os.path.isfile(dr["grid"]), dr
            print("[PASS] on-demand skills engine + LibreOffice/Poppler Office pipeline")
        else:
            print("[PASS] on-demand skills engine (office CLI skipped)")

        # 13) 用户级技能启停 + 絮语活文档（emit_doc 解析、手改合并、原地升级、Word/PDF 导出）
        st.set_skill_enabled("pptx", False)
        assert "pptx" in st.get_disabled_skills()
        vis_after_off = discover_skills(
            tools_mode="full",
            user_skills_dir=st.skills_root,
            global_skills_dir="",
            disabled_skills=set(st.get_disabled_skills()),
        )
        assert all(s.name != "pptx" for s in vis_after_off)
        st.set_skill_enabled("pptx", True)
        assert "pptx" not in st.get_disabled_skills()

        from engines.live_doc import build_live_doc_card, compose_effective_markdown, export_live_doc
        doc_md = (
            "## 一、背景目标\n\n"
            "这是第一段正文，介绍絮语活文档的原生协作能力。\n\n"
            "> 核心价值：手机端按段批注，定稿一键导出 Word 与 PDF。\n\n"
            "| 指标 | 当前 | 目标 |\n|---|---|---|\n| 耗时 | 12s | 3s |\n"
        )
        doc_card, doc_msg = build_live_doc_card(title="絮语活文档方案", markdown=doc_md, description="初稿")
        assert doc_card is not None and doc_card["type"] == "doc" and len(doc_card["doc"]["blocks"]) == 4, (doc_card, doc_msg)
        st.register_stateful_artifact(
            aid=doc_card["id"],
            conv_id="conv_new",
            msg_id="msg_doc_1",
            kind="doc",
            mode="synced",
            title=doc_card["title"],
            spec={"doc": doc_card["doc"], "version": 1},
            initial_state=doc_card["state"],
            scope="session",
            description="初稿",
        )
        eff_md = compose_effective_markdown(
            {"doc": doc_card["doc"]},
            {"edits": {"b_2": "这是用户手动润色后的第一段正文。"}, "annotations": []},
            title=doc_card["title"],
        )
        assert "# 絮语活文档方案" in eff_md and "手动润色后" in eff_md, eff_md
        md_bytes, md_mime, md_fn = export_live_doc("絮语活文档方案", eff_md, fmt="md")
        assert md_fn.endswith(".md") and "手动润色后" in md_bytes.decode("utf-8")
        if shutil.which("pandoc"):
            docx_bytes, docx_mime, docx_fn = export_live_doc("絮语活文档方案", eff_md, fmt="docx")
            assert docx_fn.endswith(".docx") and docx_bytes[:2] == b"PK" and len(docx_bytes) > 4000
        if shutil.which("pandoc") and shutil.which("soffice"):
            pdf_bytes, pdf_mime, pdf_fn = export_live_doc("絮语活文档方案", eff_md, fmt="pdf")
            assert pdf_fn.endswith(".pdf") and pdf_bytes[:4] == b"%PDF" and len(pdf_bytes) > 4000
        print("[PASS] skill enable/disable & live-doc (emit_doc) parse, edit merge & docx/pdf export")

        # 14) 思考过程清理（** ** / # 前缀）+ Codex/Claude 中途过程实时流式与保留
        import types
        from engines._common import clean_thinking_text
        from engines.codex_sdk import CodexSDKEngine, _CodexTaskState
        from engines.claude_sdk import ClaudeSDKAgent, _TaskState
        from engines import AgentInput, AgentSnapshot

        assert clean_thinking_text("**Inspecting OS**\n\n### Next step\n**Streaming head") == "Inspecting OS\n\nNext step\nStreaming head"
        assert clean_thinking_text("普通中文说明，保留 *重点*。") == "普通中文说明，保留 *重点*。"

        # CodexSDKEngine: streaming reasoning delta + item/completed dedup + commentary + unphased promotion
        c_eng = CodexSDKEngine()
        c_inp = AgentInput(
            session_key="u:c1", title="test", text="hi", model="openai-agent/gpt-6.2-sol",
            workspace_dir=tmp, inbox_dir=tmp, outbox_dir=tmp, scratch_dir=tmp,
        )
        c_rec = _CodexTaskState(task_id="tc1", inp=c_inp, snapshot=AgentSnapshot(task_id="tc1", status="running"))
        c_eng._append_reasoning_delta(c_rec, "r1", 0, "**Inspect")
        c_eng._append_reasoning_delta(c_rec, "r1", 0, "ing OS**")
        assert len(c_rec.snapshot.trace) == 1 and c_rec.snapshot.trace[0]["text"] == "Inspecting OS", c_rec.snapshot.trace
        c_eng._handle_item_completed(c_rec, types.SimpleNamespace(type="reasoning", id="r1", summary=["**Inspecting OS**"], content=[]))
        assert len(c_rec.snapshot.trace) == 1 and c_rec.snapshot.trace[0]["text"] == "Inspecting OS", c_rec.snapshot.trace
        c_eng._handle_item_completed(c_rec, types.SimpleNamespace(type="agentMessage", id="m1", phase="commentary", text="我先检查一下环境。"))
        assert "我先检查一下环境。" in c_rec.snapshot.trace[0]["text"], c_rec.snapshot.trace
        c_eng._handle_item_completed(c_rec, types.SimpleNamespace(type="agentMessage", id="m2", phase=None, text="接着查看配置。"))
        c_eng._start_step(c_rec, "s1", "Bash", "ls", '{"command":"ls"}')
        assert c_rec.snapshot.trace[0]["kind"] == "thinking" and "接着查看配置。" in c_rec.snapshot.trace[0]["text"], c_rec.snapshot.trace
        assert c_rec.snapshot.trace[1]["kind"] == "step", c_rec.snapshot.trace
        c_eng._handle_item_completed(c_rec, types.SimpleNamespace(type="agentMessage", id="m3", phase="final_answer", text="最终答案。"))
        assert c_eng._best_text(c_rec, allow_commentary_fallback=True) == "最终答案。", c_eng._best_text(c_rec)
        # Stopped case does not duplicate commentary into final content
        c_rec2 = _CodexTaskState(task_id="tc2", inp=c_inp, snapshot=AgentSnapshot(task_id="tc2", status="running"))
        c_eng._handle_item_completed(c_rec2, types.SimpleNamespace(type="agentMessage", id="mc", phase="commentary", text="中途汇报。"))
        assert c_eng._best_text(c_rec2) == "", c_eng._best_text(c_rec2)
        assert c_rec2.snapshot.trace[0]["text"] == "中途汇报。", c_rec2.snapshot.trace

        # ClaudeSDKAgent: pre-tool TextBlock flows into trace cleanly
        cl_eng = ClaudeSDKAgent()
        cl_rec = _TaskState(task_id="tcl1", inp=c_inp, snapshot=AgentSnapshot(task_id="tcl1", status="running"))
        cl_eng._mutate(cl_rec, lambda r: r.pending_texts.append("**先查一下文件**"))
        cl_eng._add_step(cl_rec, "st1", "Read", "a.py", "{}", sub=False)
        assert len(cl_rec.snapshot.trace) == 2
        assert cl_rec.snapshot.trace[0]["kind"] == "thinking" and cl_rec.snapshot.trace[0]["text"] == "先查一下文件", cl_rec.snapshot.trace
        assert cl_rec.snapshot.trace[1]["kind"] == "step", cl_rec.snapshot.trace
        # store._clean_trace cleans historical DB thinking entries
        cleaned_legacy = st._clean_trace([{"id": "k1", "kind": "thinking", "text": "**Old Title**\n\n**Half"}])
        assert cleaned_legacy == [{"id": "k1", "kind": "thinking", "text": "Old Title\n\nHalf"}], cleaned_legacy
        print("[PASS] thinking cleanup, live reasoning deltas & commentary preservation")

        # 15) 云浏览器实时拖拽事件（mouse_down / mouse_move / mouse_up / drag）
        import asyncio
        from cloud_browser import CloudBrowserManager

        cb = CloudBrowserManager()
        cb._frame_w = 1000
        cb._frame_h = 500
        events: list[tuple[str, dict]] = []

        async def _fake_connect(tab_id=None, force=False):
            return [{"id": "t1", "title": "test", "url": "https://example.com"}]

        async def _fake_stream():
            return None

        async def _fake_cdp(method, params=None, timeout=8.0):
            events.append((method, dict(params or {})))
            return {}

        async def _fake_list_tabs():
            return [{"id": "t1", "title": "test", "url": "https://example.com"}]

        cb._ensure_connected_unlocked = _fake_connect
        cb._ensure_streaming_unlocked = _fake_stream
        cb._cdp_unlocked = _fake_cdp
        cb.list_tabs = _fake_list_tabs

        async def _run_cb_tests():
            r1 = await cb.perform_action({"action": "mouse_down", "u": 0.2, "v": 0.5})
            assert r1["available"] is True and cb._mouse_pressed is True
            r2 = await cb.perform_action({"action": "mouse_move", "u": 0.6, "v": 0.5})
            assert r2["available"] is True
            r3 = await cb.perform_action({"action": "mouse_up", "u": 0.6, "v": 0.5})
            assert r3["available"] is True and cb._mouse_pressed is False
            types_seq = [p["type"] for m, p in events if m == "Input.dispatchMouseEvent"]
            assert types_seq == ["mouseMoved", "mousePressed", "mouseMoved", "mouseMoved", "mouseReleased"], types_seq
            assert events[1][1]["x"] == 200.0 and events[2][1]["buttons"] == 1 and events[4][1]["buttons"] == 0

            events.clear()
            r4 = await cb.perform_action({"action": "drag", "from_u": 0.1, "from_v": 0.2, "to_u": 0.5, "to_v": 0.2, "steps": 5})
            assert r4["available"] is True and cb._mouse_pressed is False
            drag_types = [p["type"] for m, p in events if m == "Input.dispatchMouseEvent"]
            assert drag_types[0] == "mouseMoved" and drag_types[1] == "mousePressed" and drag_types[-1] == "mouseReleased", drag_types
            assert len(drag_types) == 8, drag_types

        asyncio.run(_run_cb_tests())
        print("[PASS] cloud browser mouse_down / mouse_move / mouse_up / drag actions")

        st.db.close()
        st_safe.db.close()
        print("ALL BACKEND REGRESSION TESTS PASSED.")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    run_tests()
