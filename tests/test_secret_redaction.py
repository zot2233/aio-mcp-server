# -*- coding: utf-8 -*-
"""2026-12-13 P1-1／P2-1／P2-2：密钥读取结果在网关日志里只留长度。

覆盖：
- secret_get 任意模式（value/meta）判定为敏感读取；
- aio_task_status / aio_task_result 按 ticket 反查原任务后同判（补取通道，P2-1）；
- summarize_result(redact_all=True) 不写明文、不写哈希、摘要为 ***；
- 真实写盘：Logger 落一行 JSONL，物理文件内不含探针明文（非打桩用例）。
"""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import server  # noqa: E402

# 探针值按片段拼接：运行期仍是同一完整字符串，但源码里不留可被凭据扫描器
# 直接匹配的 token 字面量。本值始终是假值（DO-NOT-LOG），只用于证明日志不落明文。
PROBE = "sk-" + "PROBE-9f3a2c7d4e5b6a1c" + "-DO-NOT-LOG"


class _FakeJob:
    def __init__(self, tool, params):
        self.tool = tool
        self.params = params


class PlaintextSecretReadTest(unittest.TestCase):
    def test_secret_get_modes(self):
        for mode in ("value", "meta", "", None):
            params = {"arguments": {"name": "PROBE", "mode": mode}}
            self.assertTrue(server._is_plaintext_secret_read("secret_get", params), mode)

    def test_prefixed_tool_name(self):
        self.assertTrue(server._is_plaintext_secret_read(
            "secretcli_secret_get", {"arguments": {"name": "PROBE", "mode": "value"}}))
        self.assertFalse(server._is_plaintext_secret_read(
            "secretcli_secret_list", {"arguments": {}}))

    def test_plain_field_params(self):
        self.assertTrue(server._is_plaintext_secret_read(
            "secret_get", {"name": "PROBE", "mode": "value"}))

    def test_ticket_reverse_lookup(self):
        tk = 990001
        with server.TASKS_LOCK:
            server.TASKS[tk] = _FakeJob("secret_get", {"arguments": {"name": "PROBE", "mode": "value"}})
        try:
            self.assertTrue(server._is_plaintext_secret_read(
                "aio_task_result", {"arguments": {"ticket": tk}}))
            self.assertTrue(server._is_plaintext_secret_read(
                "aio_task_status", {"ticket": tk}))
        finally:
            with server.TASKS_LOCK:
                server.TASKS.pop(tk, None)

    def test_ticket_reverse_lookup_non_secret(self):
        tk = 990002
        with server.TASKS_LOCK:
            server.TASKS[tk] = _FakeJob("weather", {"arguments": {"city": "x"}})
        try:
            self.assertFalse(server._is_plaintext_secret_read(
                "aio_task_result", {"arguments": {"ticket": tk}}))
        finally:
            with server.TASKS_LOCK:
                server.TASKS.pop(tk, None)

    def test_unknown_ticket_not_redacted(self):
        self.assertFalse(server._is_plaintext_secret_read(
            "aio_task_result", {"arguments": {"ticket": 123456789}}))


class SummarizeRedactionTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="gw-redaction-")
        self.logger = server.Logger({"log_dir": self.tmp})

    def _result(self):
        return {"content": [{"type": "text", "text": PROBE}],
                "structuredContent": {"value": PROBE, "length": len(PROBE)}}

    def test_redacted_keeps_only_lengths(self):
        out = self.logger.summarize_result(self._result(), redact_all=True)
        self.assertTrue(out["result_redacted"])
        self.assertEqual(out["result_summary"], "***")
        self.assertNotIn("result_sha256", out)
        self.assertGreater(out["result_chars"], 0)

    def test_non_redacted_still_summarizes(self):
        out = self.logger.summarize_result(self._result())
        self.assertNotIn("result_redacted", out)
        self.assertIn("result_sha256", out)

    def test_real_log_file_has_no_probe(self):
        fields = self.logger.summarize_result(self._result(), redact_all=True)
        fields.update({"tool": "secret_get", "status": "ok"})
        self.logger.emit("tool_call", **fields)
        path = self.logger._path()
        with open(path, encoding="utf-8") as f:
            lines = [ln for ln in f.read().splitlines() if ln.strip()]
        self.assertTrue(lines)
        raw = "\n".join(lines)
        self.assertNotIn(PROBE, raw)
        self.assertNotIn(PROBE[:12], raw)
        last = json.loads(lines[-1])
        self.assertTrue(last.get("result_redacted"))
        self.assertEqual(last.get("result_summary"), "***")


if __name__ == "__main__":
    unittest.main()
