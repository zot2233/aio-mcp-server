# -*- coding: utf-8 -*-
"""2026-12-17 后端 loop 回归：F5 e2e 暴露的取消原因 + shim 终帧缺口。

覆盖：
- SHIM-1：hub 完全不可达时，带 id 的请求必须收到 -32000 终帧；
- SHIM-2：同一 id 收到 connection lost 后重试，真实终答不得被 failed 表吞掉；
- STOP-REASON：Upstream.stop() 必须把具体取消原因传给 Scheduler.cancel_pool。
"""
import collections
import json
import pathlib
import sys
import threading
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

import server  # noqa: E402
import shim  # noqa: E402


def _bare_bridge():
    b = object.__new__(shim.Bridge)
    b.sock = None
    b.lock = threading.RLock()
    b.generation = 0
    b.stop = False
    b.pending = {}
    b.failed = collections.OrderedDict()
    b.stdout_lock = threading.Lock()
    b.frames = []
    b.write_stdout = lambda data: b.frames.append(data)
    return b


class ShimTerminalFrameTest(unittest.TestCase):
    def test_hub_unavailable_request_gets_error_frame(self):
        b = _bare_bridge()
        b.connect = lambda timeout: False

        rc = b.send_line('{"jsonrpc":"2.0","id":7,"method":"ping"}\n')

        self.assertFalse(rc)
        payload = b"".join(b.frames).decode().strip()
        self.assertIn('"id": 7', payload)
        self.assertIn('"code": -32000', payload)
        self.assertIn("hub unavailable", payload)

    def test_notification_still_gets_no_frame(self):
        b = _bare_bridge()
        b.connect = lambda timeout: False

        rc = b.send_line('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')

        self.assertFalse(rc)
        self.assertEqual(b.frames, [])

    def test_retry_with_same_id_delivers_terminal(self):
        b = _bare_bridge()
        b.failed[1] = time.time()

        class FakeSock:
            def __init__(self):
                self.calls = 0

            def sendall(self, _data):
                pass

            def recv(self, _n):
                self.calls += 1
                if self.calls == 1:
                    return b'{"jsonrpc":"2.0","id":1,"result":{"ok":true}}\n'
                b.stop = True
                return b""

            def close(self):
                pass

        fake = FakeSock()
        b.sock = fake
        b.generation = 1
        b.connect = lambda timeout: False

        self.assertTrue(b.send_line('{"jsonrpc":"2.0","id":1,"method":"ping"}\n'))
        self.assertNotIn(1, b.failed, "重试发出后必须清掉旧的失败标记")

        th = threading.Thread(target=b.read_loop, daemon=True)
        th.start()
        th.join(3)
        payload = b"".join(b.frames).decode().strip()
        msg = json.loads(payload)
        self.assertEqual(msg["id"], 1)
        self.assertTrue(msg["result"]["ok"])


class UpstreamStopReasonTest(unittest.TestCase):
    def test_stop_passes_reason_to_cancel_pool(self):
        up = object.__new__(server.Upstream)
        up.name = "u1"
        up.life_lock = threading.RLock()
        up.stopping = False
        up.ready = True
        up.lifecycle_gen = 0
        up.remote_rpc = None
        up._kill_proc = lambda: None
        calls = []
        up.scheduler = type("S", (), {
            "cancel_pool": lambda _self, name, reason: calls.append((name, reason)),
        })()

        up.stop("KILL_SWITCH")

        self.assertEqual(calls, [("u1", "KILL_SWITCH")])


class SubmitPreservesCancelReasonTest(unittest.TestCase):
    """F5-RACE：reserve 后被 cancel_pool 取消，submit 不得改回 cancelled。"""

    def test_submit_keeps_specific_cancel_reason(self):
        logger = type("L", (), {"log": lambda _self, _msg: None})()
        sched = server.Scheduler(None, None, [], logger)
        job = server.Job(1, "upstream", "mock_slow", "slow", {}, None)
        job.pool = type("P", (), {"name": "mock"})()
        sched.reserve(job)

        # 走真实 cancel_pool 路径，而不是手工改 state。
        n = sched.cancel_pool("mock", "UPSTREAM_DISABLED")
        self.assertEqual(n, 1)
        self.assertEqual(job.state, "UPSTREAM_DISABLED")

        ret = sched.submit(job, 1, 1)

        self.assertFalse(ret)
        self.assertEqual(job.state, "UPSTREAM_DISABLED")
        self.assertTrue(job.result["isError"])


if __name__ == "__main__":
    unittest.main()
