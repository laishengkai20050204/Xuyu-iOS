"""Offline regression tests for voice streaming helpers and phone media bus."""
from __future__ import annotations

import os
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "server"))
sys.path.insert(0, ROOT)

from backend import media_player
from backend.tts_engine import SpokenTextFilter, _missing_terminal_tail


class TestVoiceAndMedia(unittest.TestCase):
    def test_spoken_text_filter_strips_markdown_and_code(self) -> None:
        flt = SpokenTextFilter()
        out = flt.feed("**你好**，看这里：[文档](https://example.com) ```python\nprint(1)\n``` 结束。") + flt.finish()
        self.assertNotIn("**", out)
        self.assertNotIn("https://", out)
        self.assertNotIn("print(1)", out)
        self.assertIn("文档", out)
        self.assertIn("代码已放在屏幕上", out)
        self.assertIn("结束。", out)

    def test_missing_terminal_tail_cases(self) -> None:
        self.assertEqual(_missing_terminal_tail("", "你好世界"), "你好世界")
        self.assertEqual(_missing_terminal_tail("你好", "你好世界！"), "世界！")
        self.assertEqual(_missing_terminal_tail("好，我查一下。\n今天", "今天晴天。"), "晴天。")
        self.assertEqual(_missing_terminal_tail("好，我查一下。\n今天晴天。", "今天晴天。"), "")
        self.assertEqual(_missing_terminal_tail("完整回复", "完整回复"), "")
        self.assertEqual(_missing_terminal_tail("前缀ABCD", "ABCD后续EFG"), "后续EFG")

    def test_media_hmac_signing_and_verification(self) -> None:
        mgr = media_player.PhoneMediaManager()
        signed = mgr.sign_stream_path("abc123", ttl=120)
        self.assertTrue(signed.startswith("/v2/media/stream/abc123?"))
        query = dict(kv.split("=", 1) for kv in signed.split("?", 1)[1].split("&"))
        self.assertTrue(mgr.verify_stream_sig("abc123", query["exp"], query["sig"]))
        self.assertFalse(mgr.verify_stream_sig("tampered", query["exp"], query["sig"]))
        self.assertFalse(mgr.verify_stream_sig("abc123", "1000", query["sig"]))

    def test_media_command_queue_and_state(self) -> None:
        mgr = media_player.PhoneMediaManager()
        self.assertEqual(mgr.current_seq("u_test"), 0)
        ok, msg = mgr.control_music("u_test", "pause")
        self.assertTrue(ok)
        self.assertIn("暂停", msg)
        ok2, _ = mgr.control_music("u_test", "volume", value=60)
        self.assertTrue(ok2)
        seq, cmds = mgr.get_commands_after("u_test", 0)
        self.assertEqual(seq, 2)
        self.assertEqual([c["action"] for c in cmds], ["pause", "volume"])
        self.assertAlmostEqual(cmds[1]["volume"], 0.6)
        _, empty = mgr.get_commands_after("u_test", seq)
        self.assertEqual(empty, [])

        mgr.update_client_state("u_test", {"playing": True, "title": "晴天", "artist": "周杰伦"})
        ok3, status_msg = mgr.control_music("u_test", "status")
        self.assertTrue(ok3)
        self.assertIn("晴天", status_msg)

    def test_is_full_audio_filters_vip_stubs(self) -> None:
        self.assertFalse(media_player._is_full_audio(181_521, 269))
        self.assertTrue(media_player._is_full_audio(3_157_877, 197))
        self.assertTrue(media_player._is_full_audio(8_100_863, 506))

    def test_normalize_play_mode_aliases(self) -> None:
        self.assertEqual(media_player.normalize_play_mode("shuffle"), "shuffle")
        self.assertEqual(media_player.normalize_play_mode("随机播放"), "shuffle")
        self.assertEqual(media_player.normalize_play_mode("order"), "sequence")
        self.assertEqual(media_player.normalize_play_mode("顺序"), "sequence")
        self.assertEqual(media_player.normalize_play_mode("repeat_one"), "single_loop")
        self.assertEqual(media_player.normalize_play_mode("单曲循环"), "single_loop")
        self.assertEqual(media_player.normalize_play_mode("loop"), "list_loop")
        self.assertEqual(media_player.normalize_play_mode("列表循环"), "list_loop")
        self.assertIsNone(media_player.normalize_play_mode("invalid_xyz"))

    def test_playlist_and_play_modes(self) -> None:
        mgr = media_player.PhoneMediaManager()
        fake_db = {
            "晴天": {"id": "t1", "title": "晴天", "artist": "周杰伦", "duration": 269, "cover_url": "", "source": "kuwo", "mime": "audio/mpeg", "stream_path": "/v2/media/stream/t1"},
            "七里香": {"id": "t2", "title": "七里香", "artist": "周杰伦", "duration": 299, "cover_url": "", "source": "kuwo", "mime": "audio/mpeg", "stream_path": "/v2/media/stream/t2"},
            "稻香": {"id": "t3", "title": "稻香", "artist": "周杰伦", "duration": 223, "cover_url": "", "source": "kuwo", "mime": "audio/mpeg", "stream_path": "/v2/media/stream/t3"},
        }
        def fake_resolve(q: str):
            if q in fake_db:
                return dict(fake_db[q])
            raise RuntimeError(f"not found: {q}")
        mgr.resolve_track = fake_resolve  # type: ignore[method-assign]

        ok, msg, tracks = mgr.set_playlist("u_pl", ["晴天", "七里香", "不存在"], replace=True, play_mode="随机播放")
        self.assertTrue(ok)
        self.assertEqual(len(tracks), 2)
        self.assertIn("随机播放", msg)
        self.assertIn("不存在", msg)

        ok_enq, _, enq_tracks = mgr.play_music("u_pl", mode="enqueue", queries=["稻香"])
        self.assertTrue(ok_enq)
        self.assertEqual([t["id"] for t in enq_tracks] if isinstance(enq_tracks, list) else [enq_tracks["id"]], ["t3"])

        ok_m, msg_m = mgr.control_music("u_pl", "mode", play_mode="顺序播放")
        self.assertTrue(ok_m)
        self.assertIn("顺序播放", msg_m)

        ok_pi, _ = mgr.control_music("u_pl", "play_index", value=2)
        self.assertTrue(ok_pi)

        ok_st, st_msg = mgr.control_music("u_pl", "status")
        self.assertTrue(ok_st)
        self.assertIn("顺序播放", st_msg)
        self.assertIn("晴天", st_msg)
        self.assertIn("七里香", st_msg)
        self.assertIn("稻香", st_msg)

        ok_rm, _ = mgr.control_music("u_pl", "remove", value=2)
        self.assertTrue(ok_rm)
        self.assertEqual(len(mgr.get_client_state("u_pl")["queue"]), 2)

        ok_clr, _ = mgr.control_music("u_pl", "clear")
        self.assertTrue(ok_clr)
        self.assertEqual(len(mgr.get_client_state("u_pl")["queue"]), 0)

        seq, cmds = mgr.get_commands_after("u_pl", 0)
        self.assertEqual(seq, 6)
        self.assertEqual(
            [c["action"] for c in cmds],
            ["set_playlist", "enqueue_batch", "set_mode", "play_index", "remove_track", "clear_queue"],
        )
        self.assertEqual(cmds[0]["play_mode"], "shuffle")
        self.assertEqual(cmds[2]["play_mode"], "sequence")
        self.assertEqual(cmds[3]["index"], 1)
        self.assertEqual(cmds[4]["index"], 1)

    def test_noise_hallucination_filter(self) -> None:
        from backend.speech_transcriber import _is_noise_hallucination

        self.assertTrue(_is_noise_hallucination("Do.", 0.8, 0.01))
        self.assertTrue(_is_noise_hallucination("I.", 0.6, 0.01))
        self.assertTrue(_is_noise_hallucination("la", 0.5, 0.01))
        self.assertFalse(_is_noise_hallucination("OK", 0.8, 0.02))
        self.assertFalse(_is_noise_hallucination("晴天", 0.8, 0.02))

    def test_voice_ws_preserves_in_flight_turn_on_noise(self) -> None:
        import asyncio
        import threading
        from types import SimpleNamespace
        from unittest.mock import patch

        from backend import voice_ws

        class FakeWS:
            def __init__(self) -> None:
                self.sent = []

            async def send(self, data) -> None:
                self.sent.append(data)

        class FakeStore:
            def __init__(self) -> None:
                self.aborted = []
                self.stopped = []

            async def abort_unspoken_voice_turn(self, run_id: str) -> bool:
                self.aborted.append(run_id)
                return True

            async def request_stop(self, run_id: str) -> None:
                self.stopped.append(run_id)

        async def _scenario() -> None:
            ws = FakeWS()
            store = FakeStore()
            with patch.object(voice_ws, "_create_vad", return_value=None), patch.object(
                voice_ws, "_get_online_recognizer", return_value=None
            ):
                sess = voice_ws.VoiceWSSession(ws, SimpleNamespace(id="u_test"), store)

            cancelled_first = False

            async def fake_first_turn():
                nonlocal cancelled_first
                try:
                    await asyncio.sleep(5)
                except asyncio.CancelledError:
                    cancelled_first = True
                    raise

            sess.turn_counter = 1
            sess.latest_turn_gen = 1
            sess.active_turn_id = 1
            sess.active_run_id = "run-1"
            sess.active_turn_text = "今天天气怎么样？"
            sess.last_commit_text = "今天天气怎么样？"
            sess.last_commit_ts = voice_ws.time.monotonic()
            sess.ai_emitted_audio = False
            sess.active_cancel_event = threading.Event()
            sess.active_turn_task = asyncio.create_task(fake_first_turn())
            await asyncio.sleep(0)

            # 1) Short <300ms VAD blip must NOT cancel in-flight turn
            sess.in_speech = True
            sess.utterance_pcm = bytearray(b"\x01\x00" * 1000)  # ~62ms
            await sess._commit_utterance(forced=False)
            await asyncio.sleep(0.02)
            self.assertFalse(cancelled_first)
            self.assertEqual(store.aborted, [])

            # 2) Longer noise filtered out by SenseVoice ("") must NOT cancel in-flight turn
            with patch.object(voice_ws, "call_local_sense_voice", return_value=("", "local")):
                await sess._verify_and_dispatch_utterance(b"wav", "")
            self.assertFalse(cancelled_first)
            self.assertEqual(store.aborted, [])
            self.assertEqual(sess.active_turn_text, "今天天气怎么样？")

            # 3) Genuine continuation within merge window cancels (abort_db=True) and merges
            dispatched = []

            async def fake_run_turn(turn_id, final_text, merged, cancel_ev):
                dispatched.append((turn_id, final_text, merged))

            sess._run_turn = fake_run_turn  # type: ignore[method-assign]
            with patch.object(voice_ws, "call_local_sense_voice", return_value=("我在厦门。", "local")):
                await sess._verify_and_dispatch_utterance(b"wav", "我在厦门")
            await asyncio.sleep(0.02)
            self.assertTrue(cancelled_first)
            self.assertEqual(store.aborted, ["run-1"])
            self.assertEqual(dispatched, [(2, "今天天气怎么样，我在厦门。", True)])

            await sess.close()

        asyncio.run(_scenario())


if __name__ == "__main__":
    unittest.main()
