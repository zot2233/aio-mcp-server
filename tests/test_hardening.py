# -*- coding: utf-8 -*-
"""2026-12-05 加固批次：迟到表 LRU/TTL、HTTP 超时 ticket、单实例/写超时/进程组守卫。"""
import os
import sys
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import auth  # noqa: E402
import server  # noqa: E402


class PriorityScaleTest(unittest.TestCase):
    """队列优先级统一为 1..5 连续整数（2026-12-06）。"""

    def test_new_scale_passthrough(self):
        for v in range(1, 6):
            self.assertEqual(server.normalize_priority(v), v)

    def test_legacy_scale_maps_proportionally(self):
        self.assertEqual(server.normalize_priority(10), 1)
        self.assertEqual(server.normalize_priority(40), 2)
        self.assertEqual(server.normalize_priority(50), 3)
        self.assertEqual(server.normalize_priority(70), 4)
        self.assertEqual(server.normalize_priority(100), 5)

    def test_invalid_inputs_clamp_or_default(self):
        self.assertEqual(server.normalize_priority(0), 1)
        self.assertEqual(server.normalize_priority(-9), 1)
        self.assertEqual(server.normalize_priority("bad"), server.PRIORITY_MAX)


class AdminSetQueuePriorityTest(unittest.TestCase):
    """admin/set_queue 写入前统一夹到 1..5，并回写 spec（全链路存储面）。"""

    def _stub(self):
        class Scheduler:
            def refresh(self):
                pass

        class Logger:
            def log(self, msg):
                pass

        class Up:
            name = "demo"
            queue_mode = "fifo"
            max_concurrency = 1
            queue_timeout = 60.0
            queue_priority = 3
            spec = {}

        class Stub:
            def __init__(self):
                self.up = Up()
                self.scheduler = Scheduler()
                self.logger = Logger()

            def _find_upstream(self, name):
                return self.up

            def save_config(self):
                self.saved = True

            @staticmethod
            def _admin_actor(conn_ctx):
                return server.AioServer._admin_actor(conn_ctx)

        return Stub()

    def test_high_legacy_value_clamps_to_five(self):
        stub = self._stub()
        res = server.AioServer._admin(
            stub, "admin/set_queue", {"upstream": "demo", "queue": {"priority": 99}})
        self.assertEqual(res["queue"]["priority"], 5)
        self.assertEqual(stub.up.queue_priority, 5)
        self.assertEqual(stub.up.spec["queue"]["priority"], 5)
        self.assertTrue(getattr(stub, "saved", False))

    def test_zero_and_negative_clamp_to_one(self):
        stub = self._stub()
        res = server.AioServer._admin(
            stub, "admin/set_queue", {"upstream": "demo", "queue": {"priority": 0}})
        self.assertEqual(res["queue"]["priority"], 1)
        res = server.AioServer._admin(
            stub, "admin/set_queue", {"upstream": "demo", "queue": {"priority": -5}})
        self.assertEqual(res["queue"]["priority"], 1)

    def test_values_inside_scale_pass_through(self):
        stub = self._stub()
        for v in range(1, 6):
            res = server.AioServer._admin(
                stub, "admin/set_queue", {"upstream": "demo", "queue": {"priority": v}})
            self.assertEqual(res["queue"]["priority"], v)


class LateResultsTest(unittest.TestCase):
    def _upstream(self):
        up = object.__new__(server.Upstream)
        up.late_results = {}
        up.late_gen = {}
        up.late_ts = {}
        up.proc_gen = 1
        return up

    def test_eviction_is_lru_not_fifo(self):
        up = self._upstream()
        for i in range(70):
            up._remember_late(i, {"id": i}, 1)
        self.assertEqual(len(up.late_results), 64)
        self.assertNotIn(0, up.late_results)
        self.assertIn(69, up.late_results)
        # 重新写入 10 表示最近使用；再插入新项时 6 才是最早未用的。
        up._remember_late(10, {"id": 10}, 1)
        up._remember_late(100, {"id": 100}, 1)
        self.assertIn(10, up.late_results)
        self.assertNotIn(6, up.late_results)
        self.assertIn(11, up.late_results)

    def test_expired_or_wrong_generation_is_dropped(self):
        up = self._upstream()
        up._remember_late(1, {"id": 1}, 1)
        self.assertEqual(up._take_late(1), {"id": 1})
        up._remember_late(2, {"id": 2}, 1)
        up.late_ts[2] = time.time() - up.LATE_TTL - 1
        self.assertIsNone(up._take_late(2))
        up._remember_late(3, {"id": 3}, 9)
        self.assertIsNone(up._take_late(3))


class DispatchTimeoutTicketTest(unittest.TestCase):
    def _server(self):
        srv = object.__new__(server.AioServer)
        srv.wait_limit = -9.9  # 约 0.1 秒后超时
        return srv

    def test_timeout_error_carries_last_ticket(self):
        srv = self._server()

        def fake(req, send, conn_ctx):
            send({"jsonrpc": "2.0", "method": "notifications/progress",
                  "params": {"ticket": 42, "progress": 0.1}})

        srv.process_message = fake
        resp = srv.dispatch_sync({"jsonrpc": "2.0", "id": 1,
                                  "method": "tools/call", "params": {}})
        self.assertEqual(resp["error"]["code"], -32000)
        self.assertEqual(resp["error"]["data"]["ticket"], 42)

    def test_timeout_without_ticket_stays_plain(self):
        srv = self._server()
        srv.process_message = lambda req, send, conn_ctx: None
        resp = srv.dispatch_sync({"jsonrpc": "2.0", "id": 1,
                                  "method": "tools/call", "params": {}})
        self.assertNotIn("data", resp["error"])


class AuthKeychainTest(unittest.TestCase):
    def test_secret_never_goes_through_argv(self):
        src = (ROOT / "auth.py").read_text(encoding="utf-8")
        self.assertIn("SecKeychainAddGenericPassword", src)
        self.assertNotIn('"-w", value', src)

    def test_keychain_set_uses_native_writer(self):
        calls = []
        orig = auth._keychain_set_native
        auth._keychain_set_native = lambda s, a, v: calls.append((s, a, v))
        try:
            auth.CredentialStore().keychain_set("svc", "acct", "top-secret")
        finally:
            auth._keychain_set_native = orig
        self.assertEqual(calls, [("svc", "acct", "top-secret")])


class StaticGuardsTest(unittest.TestCase):
    def test_guards_are_present(self):
        src = (ROOT / "server.py").read_text(encoding="utf-8")
        self.assertIn("fcntl.flock", src)
        self.assertIn("stdin write timeout", src)
        self.assertIn("os.killpg(pgid, signal.SIGTERM)", src)
        self.assertIn("accept failed", src)
        self.assertIn("start_new_session=True", src)


if __name__ == "__main__":
    unittest.main()
