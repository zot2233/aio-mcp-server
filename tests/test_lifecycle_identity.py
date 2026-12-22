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
from unittest import mock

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

    def summarize_result(self, result, redact_all=False):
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


class CommandPathResolutionTest(unittest.TestCase):
    def test_local_bin_is_added_and_bare_command_resolved(self):
        up = object.__new__(server.Upstream)
        up.env_spec = {}
        up.spec = {}
        up.token_provider = None
        env = up._env()
        self.assertIn(os.path.expanduser("~/.local/bin"), env["PATH"].split(":"))
        resolved = server.shutil.which("github-mcp-server", path=env["PATH"])
        self.assertTrue(resolved and os.path.isabs(resolved), resolved)


class ActiveClientIdentityTest(unittest.TestCase):
    def test_register_rows_and_disconnect(self):
        hub = object.__new__(server.AioServer)
        hub.active_clients = {}
        hub.active_clients_lock = threading.RLock()
        hub._client_app_cache = {4242: (time.time(), "Trae CN")}
        ctx = {"connection_id": "c1", "client_name": "Trae CN",
               "client_version": "3.4.28", "peer_pid": 4242,
               "transport": "unix"}
        hub._register_active_client(ctx)
        rows = server.AioServer._active_client_rows(hub)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["client_name"], "Trae CN")
        self.assertEqual(rows[0]["app_name"], "Trae CN")
        self.assertEqual(rows[0]["identity_source"], "clientInfo")
        self.assertIn("initialized_at", rows[0])
        with hub.active_clients_lock:
            hub.active_clients.pop("c1", None)
        self.assertEqual(hub._active_client_rows(), [])

    def test_missing_app_name_is_explicit_not_fabricated(self):
        hub = object.__new__(server.AioServer)
        hub.active_clients = {}
        hub.active_clients_lock = threading.RLock()
        hub._client_app_cache = {42: (time.time(), None)}
        ctx = {"connection_id": "c2", "client_name": "unknown",
               "client_version": "", "peer_pid": 42, "transport": "unix"}
        hub._register_active_client(ctx)
        row = hub._active_client_rows()[0]
        self.assertIsNone(row["app_name"])
        self.assertEqual(row["identity_source"], "unknown")

    def test_process_fallback_only_for_unknown_protocol_identity(self):
        hub = object.__new__(server.AioServer)
        hub.active_clients = {}
        hub.active_clients_lock = threading.RLock()
        hub._client_app_name = lambda pid: "Trae CN"
        sent = []

        unknown = {"connection_id": "c3", "client_name": "unknown",
                   "client_version": "", "peer_pid": 42}
        server.AioServer.process_message(
            hub, {"jsonrpc": "2.0", "id": 1, "method": "ping"},
            sent.append, unknown)
        self.assertEqual(unknown["client_name"], "Trae CN")
        self.assertEqual(unknown["identity_source"], "process")

        reported = {"connection_id": "c4", "client_name": "deploy-verify",
                    "client_version": "1", "peer_pid": 42}
        server.AioServer.process_message(
            hub, {"jsonrpc": "2.0", "id": 2, "method": "ping"},
            sent.append, reported)
        self.assertEqual(reported["client_name"], "deploy-verify")
        self.assertNotEqual(reported.get("identity_source"), "process")

    def test_process_app_name_from_real_shim_pid(self):
        # 只验证当前测试进程的祖先进程链可安全读取；不依赖生产 socket。
        hub = object.__new__(server.AioServer)
        name = hub._client_app_name(os.getpid())
        self.assertTrue(name is None or isinstance(name, str))
        if name is not None:
            self.assertNotIn("/Users/", name)
            self.assertNotIn("python", name.lower())


class ClientAppCacheConcurrencyTest(unittest.TestCase):
    def test_concurrent_eviction_and_writes_over_512(self):
        hub = object.__new__(server.AioServer)
        now = time.time()
        hub._client_app_cache = {i: (now - 1000, "stale") for i in range(600)}
        fake = types.SimpleNamespace(
            stdout="123 /Applications/TestApp.app/Contents/MacOS/Test\n")
        errors = []
        seen = []
        barrier = threading.Barrier(16)

        def worker(worker_id):
            try:
                barrier.wait(timeout=5)
                for n in range(8):
                    pid = (worker_id + 1) * 1000 + n
                    name = hub._client_app_name(pid)
                    if name != "TestApp":
                        errors.append("unexpected app name %r for %r" % (name, pid))
                    seen.append(pid)
            except Exception as exc:  # noqa: BLE001
                errors.append(repr(exc))

        with mock.patch.object(server.subprocess, "run", return_value=fake):
            threads = [threading.Thread(target=worker, args=(i,)) for i in range(16)]
            for t in threads:
                t.start()
            for t in threads:
                t.join(timeout=10)
        self.assertFalse(any(t.is_alive() for t in threads), "worker thread 未退出")
        self.assertEqual(errors, [])
        self.assertEqual(len(seen), 16 * 8)
        with hub._client_app_cache_lock:
            cached = set(hub._client_app_cache)
        self.assertTrue(set(seen).issubset(cached), "并发写入丢失")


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
