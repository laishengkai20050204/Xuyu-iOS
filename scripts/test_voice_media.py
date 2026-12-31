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


if __name__ == "__main__":
    unittest.main()
