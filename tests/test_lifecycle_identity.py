#!/usr/bin/env python3
"""Regression tests for lifecycle generation and audited admin identity.

These tests construct pools without starting watchdog threads and never touch
the production socket, configuration, or service.
"""
import collections
import os
import sys
import threading
import time
import types
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import server  # noqa: E402


class FakeLogger:
    def __init__(self):
        self.lines = []

    def log(self, msg):
        self.lines.append(str(msg))

    def emit(self, event, **fields):
        self.lines.append((event, fields))

    def summarize_error(self, err):
        return str(err)[:300]

    def summarize_result(self, result):
        return {}


def make_upstream():
    up = object.__new__(server.Upstream)
    up.name = "mock"
    up.raw_name = "mock"
    up.remote_rpc = None
    up.tools = []
    up.routes = {}
    up.ready = False
    up.ever_ready = False
    up.stopping = False
    up.restarting = False
    up.restart_gen = 0
    up.restart_lock = threading.RLock()
    up.start_lock = threading.RLock()
    up.life_lock = threading.RLock()
    up.lifecycle_gen = 0
    up.on_ready = None
    up.logger = FakeLogger()
    up.proc = None
    return up


class LifecycleGenerationTest(unittest.TestCase):
    def test_start_once_refuses_stopped_upstream(self):
        up = make_upstream()
        up.stopping = True
        started = []
        up._start_proc = lambda: started.append(True)

        ok = up.start_once()

        self.assertFalse(ok)
        self.assertEqual(started, [], "stopped upstream must not spawn a process")
        self.assertFalse(up.ready)

    def test_resume_during_start_invalidates_old_attempt(self):
        up = make_upstream()
        first_entered = threading.Event()
        release_first = threading.Event()
        calls = []
        killed = []

        def fake_start():
            calls.append("start")
            if len(calls) == 1:
                first_entered.set()
                self.assertTrue(release_first.wait(3), "first start was not released")
                up.proc = "old-proc"
            else:
                up.proc = "new-proc"
            up.tools = []

        def fake_kill():
            killed.append(up.proc)
            up.proc = None

        up._start_proc = fake_start
        up._kill_proc = fake_kill

        result = {}

        def run_first():
            result["old"] = up.start_once()

        old_thread = threading.Thread(target=run_first)
        old_thread.start()
        self.assertTrue(first_entered.wait(2), "first start did not enter _start_proc")

        # stop + resume land while the first start is still initializing.
        up.stop()
        up.resume()
        release_first.set()
        old_thread.join(timeout=3)
        self.assertFalse(old_thread.is_alive())

        self.assertFalse(result["old"], "stale start attempt must report failure")
        self.assertIn("old-proc", killed, "stale attempt must kill its own child")

        self.assertTrue(up.start_once(), "a fresh attempt after resume must succeed")
        self.assertEqual(up.proc, "new-proc")
        self.assertTrue(up.ready)
        self.assertNotIn("new-proc", killed)


class LateErrorAndAuditTest(unittest.TestCase):
    def test_late_error_at_execute_timeout_is_terminal(self):
        import server

        up = object.__new__(server.Upstream)
        up.name = "mock"
        up.ready = True
        up.forward_client_identity = False
        up.timeout = 0.01
        up.timeout_margin = 0
        up.proc = None
        up.resp_lock = threading.Lock()
        up.proc_gen = 3
        up.late_gen = {77: 3}
        up.late_results = {
            77: {"jsonrpc": "2.0", "id": 77,
                 "error": {"code": -32000, "message": "upstream failed late"}}}
        up.durations = collections.defaultdict(list)
        up.waiting = []
        up.logger = FakeLogger()
        up.restart_async = lambda reason: None

        def timeout_rpc(*args, **kwargs):
            e = server.UpstreamTimeout("tools/call timeout")
            e.rid = 77
            raise e

        up._rpc = timeout_rpc
        job = server.Job(9002, "upstream", "mock_x", "x", {}, None)
        job.client_name = "tester"

        up.execute(job)

        self.assertEqual(job.state, "error")
        self.assertIsNotNone(job.error)
        self.assertIn("upstream failed late", job.error)
        self.assertNotEqual(job.state, "timeout_pending")
        self.assertNotIn(77, up.late_results)

    def test_admin_actor_uses_peer_uid_not_request_param(self):
        import server

        class Limits:
            global_max = 4
            tools = {}

            def tool_limit(self, name, up_limit):
                return up_limit

        hub = object.__new__(server.AioServer)
        hub.cfg = {"limits": {"tools": {}}}
        hub.limits = Limits()
        hub.logger = FakeLogger()
        hub.disabled_tools = set()
        hub.upstreams = []
        hub.save_config = lambda: None
        hub.resolve_tool_alias = lambda raw: (raw, raw)
        hub.tool_owner = lambda name: "native"
        hub._tool_limit_info = lambda name: {
            "configured": 0, "upstream_limit": 4, "effective": 4}
        hub.scheduler = types.SimpleNamespace(refresh=lambda: None)

        ctx = {"peer_uid": 501, "client_name": "self-reported-admin"}
        hub.process_message({
            "jsonrpc": "2.0", "id": 8, "method": "admin/set_tool_limit",
            "params": {"tool": "t", "max_concurrency": 2,
                       "actor": "root-forged"}},
            lambda obj: None, ctx)

        text = "\n".join(str(x) for x in hub.logger.lines)
        self.assertIn("actor=uid:501", text)
        self.assertNotIn("root-forged", text)
        self.assertNotIn("actor=self-reported-admin", text)


class HttpIdentityBoundaryTest(unittest.TestCase):
    def test_http_client_label_is_not_forwarded_as_verified_identity(self):
        import server

        up = object.__new__(server.Upstream)
        up.name = "session-hub"
        up.ready = True
        up.forward_client_identity = True
        up.timeout = 0.01
        up.timeout_margin = 0
        up.proc = None
        up.resp_lock = threading.Lock()
        up.proc_gen = 1
        up.late_results = {}
        up.late_gen = {}
        up.durations = collections.defaultdict(list)
        up.waiting = []
        up.logger = FakeLogger()
        up.restart_async = lambda reason: None
        captured = []

        def fake_rpc(method, params, timeout=None):
            captured.append(params)
            return {"jsonrpc": "2.0", "id": 1, "result": {
                "content": [{"type": "text", "text": "ok"}], "isError": False}}

        up._rpc = fake_rpc
        job = server.Job(9003, "upstream", "session_hub_x", "x", {}, None)
        job.client_name = "http-self-reported"
        job.client_verified = False

        up.execute(job)

        self.assertEqual(len(captured), 1)
        self.assertNotIn("_meta", captured[0],
                         "HTTP self-reported name must not be forwarded as identity")

    def test_unix_peer_label_is_forwarded_when_enabled(self):
        import server

        up = object.__new__(server.Upstream)
        up.name = "session-hub"
        up.ready = True
        up.forward_client_identity = True
        up.timeout = 0.01
        up.timeout_margin = 0
        up.proc = None
        up.resp_lock = threading.Lock()
        up.proc_gen = 1
        up.late_results = {}
        up.late_gen = {}
        up.durations = collections.defaultdict(list)
        up.waiting = []
        up.logger = FakeLogger()
        up.restart_async = lambda reason: None
        captured = []

        def fake_rpc(method, params, timeout=None):
            captured.append(params)
            return {"jsonrpc": "2.0", "id": 1, "result": {
                "content": [{"type": "text", "text": "ok"}], "isError": False}}

        up._rpc = fake_rpc
        job = server.Job(9004, "upstream", "session_hub_x", "x", {}, None)
        job.client_name = "trae-cn"
        job.client_verified = True

        up.execute(job)

        self.assertEqual(captured[0]["_meta"]["aio"]["client"], "trae-cn")


if __name__ == "__main__":
    unittest.main()
