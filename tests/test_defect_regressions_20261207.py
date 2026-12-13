# -*- coding: utf-8 -*-
"""2026-12-07 缺陷修复的最小回归护栏。

只覆盖异常输入、失败结果、资源回收和并发写；不改变公开 MCP 契约。
"""
import json
import os
import queue
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import auth  # noqa: E402
import http_transport  # noqa: E402
import server  # noqa: E402


class _Logger:
    def log(self, *_args, **_kwargs):
        pass

    def emit(self, *_args, **_kwargs):
        pass

    def summarize_error(self, value):
        return str(value)

    def summarize_result(self, value, redact_all=False):
        return {}


class _ProcessPool:
    def __init__(self):
        self.durations = {}


def _process_job(args, spec=None):
    spec = dict(spec or {})
    spec.setdefault("id", "probe")
    spec.setdefault("executablePath", sys.executable)
    spec.setdefault("argumentPattern", ["-c", "{code}"])
    spec.setdefault("timeoutSeconds", 1)
    job = server.Job(1, "process", "probe", "probe", args, lambda *_: None)
    job.spec = spec
    job.pool = None
    return job


def _process_server():
    srv = object.__new__(server.AioServer)
    srv.logger = _Logger()
    srv.process_pool = _ProcessPool()
    return srv


class ProcessDefectTest(unittest.TestCase):
    def test_non_string_stdin_is_rejected_before_spawn(self):
        srv = _process_server()
        job = _process_job({"code": "print('must not run')", "stdin": {"x": 1}})
        with mock.patch.object(server.subprocess, "Popen") as popen:
            srv._run_process(job)
        popen.assert_not_called()
        self.assertEqual(job.state, "error")
        self.assertIn("stdin", job.error)
        self.assertTrue(job.result["isError"])

    def test_timeout_kills_saved_process_group_without_unbounded_wait(self):
        srv = _process_server()
        code = (
            "import os, signal, time\n"
            "pid = os.fork()\n"
            "if pid == 0:\n"
            "    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "    time.sleep(8)\n"
            "    os._exit(0)\n"
            "else:\n"
            "    time.sleep(0.1)\n"
            "    os._exit(0)\n"
        )
        job = _process_job({"code": code})
        job.spec["timeoutSeconds"] = 0.3
        started = time.monotonic()
        srv._run_process(job)
        elapsed = time.monotonic() - started
        self.assertEqual(job.state, "error")
        self.assertIn("timeout after", job.error)
        self.assertLess(elapsed, 5.0, "孙进程持有管道时也不能无限 communicate")


class TaskResultDefectTest(unittest.TestCase):
    def _srv(self, job):
        srv = object.__new__(server.AioServer)
        srv.logger = _Logger()
        srv.wait_limit = 1
        srv.limits = None
        srv.scheduler = None
        srv.process_pool = None
        srv.upstreams = []
        srv.oauth = None
        srv.cfg = {}
        srv.sock_path = ""
        srv.started_at = time.time()
        srv.disabled_tools = set()
        srv.proc_routes = {}
        srv.proc_defs = []
        srv.tool_aliases = {}
        srv._base_names = set()
        srv.routes = {}
        srv._resource_defs = []
        with server.TASKS_LOCK:
            server.TASKS[job.ticket] = job
        return srv

    def test_process_tool_error_remains_error_on_result_retrieval(self):
        job = server.Job(71, "process", "probe", "probe", {}, lambda *_: None)
        job.state = "done"
        job.result = {"content": [{"type": "text", "text": "failed"}], "isError": True}
        job.pool = None
        srv = self._srv(job)
        sent = []
        srv._task_result(sent.append, 1, {"ticket": 71, "offset": 0, "limit": 1000})
        result = sent[-1]["result"]
        self.assertTrue(result["isError"])
        self.assertFalse(result["structuredContent"]["ok"])

    def test_upstream_tool_error_remains_error_on_result_retrieval(self):
        job = server.Job(72, "upstream", "remote", "remote", {}, lambda *_: None)
        job.state = "done"
        job.result = {"result": {"content": [{"type": "text", "text": "failed"}],
                                  "isError": True}}
        job.pool = mock.Mock()
        job.pool.name = "remote"
        srv = self._srv(job)
        sent = []
        srv._task_result(sent.append, 1, {"ticket": 72, "offset": 0, "limit": 1000})
        result = sent[-1]["result"]
        self.assertTrue(result["isError"])
        self.assertFalse(result["structuredContent"]["ok"])


class AuthRecordDefectTest(unittest.TestCase):
    def test_corrupt_records_are_not_silently_replaced(self):
        with tempfile.TemporaryDirectory() as td:
            path = os.path.join(td, "oauth_records.json")
            original = b'{"github": {"refresh_ref": "keychain://aio-mcp/github"}}\n'
            Path(path).write_bytes(original)
            store = auth.OAuthRecordStore(path=path)
            # 先证明损坏会被识别，再验证写路径拒绝覆盖原字节。
            Path(path).write_text("{not-json", encoding="utf-8")
            with self.assertRaises(Exception):
                store.upsert("other", {"access_ref": "keychain://aio-mcp/other"})
            self.assertEqual(Path(path).read_text(encoding="utf-8"), "{not-json")
            self.assertNotEqual(Path(path).read_bytes(), b"{}")
            # 正常 JSON 的更新语义不变。
            Path(path).write_bytes(original)
            store.upsert("other", {"access_ref": "keychain://aio-mcp/other"})
            records = json.loads(Path(path).read_text(encoding="utf-8"))
            self.assertIn("github", records)
            self.assertIn("other", records)

    def test_valid_access_token_without_refresh_is_used_until_expiry(self):
        manager = object.__new__(auth.OAuthManager)
        manager.store = mock.Mock()
        manager.records = mock.Mock()
        manager.records.get.return_value = {
            "access_ref": "keychain://aio-mcp/github",
            "expires_at": time.time() + 60,
        }
        manager.store.resolve.return_value = "access-token"
        token = manager.access_token("github")
        self.assertEqual(token, "access-token")
        manager.store.resolve.assert_called_once_with("keychain://aio-mcp/github")


class OAuthRefreshConcurrencyDefectTest(unittest.TestCase):
    def test_concurrent_access_token_refreshes_once(self):
        with tempfile.TemporaryDirectory() as td:
            records = auth.OAuthRecordStore(path=os.path.join(td, "records.json"))
            records.upsert("github", {
                "provider": "github",
                "access_ref": "keychain://aio-mcp/github-access",
                "refresh_ref": "keychain://aio-mcp/github-refresh",
                "expires_at": time.time() + 60,
                "cfg": {"token_url": "https://example.invalid/token"},
            })
            store = mock.Mock()
            store.service = "aio-mcp"
            store.ref_for.side_effect = lambda account: f"keychain://aio-mcp/{account}"
            store.resolve.side_effect = lambda ref: (
                "refresh-token" if "refresh" in ref else "access-token")
            manager = auth.OAuthManager(store=store, records=records)
            calls = []
            calls_lock = threading.Lock()

            def token_request(*_args, **_kwargs):
                with calls_lock:
                    calls.append(time.time())
                time.sleep(0.1)
                return {"access_token": "new-access", "refresh_token": "new-refresh",
                        "expires_in": 3600}

            manager._token_request = token_request
            errors = []

            def worker():
                try:
                    manager.access_token("github")
                except Exception as exc:  # pragma: no cover - 失败时保留真实异常
                    errors.append(exc)

            threads = [threading.Thread(target=worker) for _ in range(2)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join(timeout=4)
                self.assertFalse(thread.is_alive())
            self.assertEqual(errors, [])
            self.assertEqual(len(calls), 1)


class HttpUpstreamDefectTest(unittest.TestCase):
    def test_sse_rpc_unregisters_when_post_fails(self):
        rpc = object.__new__(http_transport.HttpUpstreamRpc)
        rpc.name = "fake"
        rpc.mode = "sse"
        rpc.timeout = 0.1
        rpc.next_id = 100
        rpc.id_lock = threading.Lock()
        rpc.responses = {}
        rpc.resp_lock = threading.Lock()
        rpc._post = mock.Mock(side_effect=OSError("post failed"))
        with self.assertRaises(OSError):
            rpc._rpc("tools/list", {})
        self.assertEqual(rpc.responses, {})

    def test_resume_clears_remote_stopping(self):
        up = object.__new__(server.Upstream)
        up.stopping = True
        up.enabled = True
        up.restarting = False
        up.restart_lock = threading.Lock()
        up.life_lock = threading.RLock()
        up.lifecycle_gen = 1
        up.restart_gen = 1
        up.ready = False
        up.retry_thread_gen = None
        up.retry_thread = None
        up.proc = None
        up.proc_pgid = None
        up.remote_rpc = http_transport.HttpUpstreamRpc.__new__(http_transport.HttpUpstreamRpc)
        up.remote_rpc.stopping = True
        up.logger = _Logger()
        up.resume()
        self.assertFalse(up.stopping)
        self.assertFalse(up.remote_rpc.stopping)


class HttpRequestDefectTest(unittest.TestCase):
    def test_http_ping_does_not_fail_with_missing_connection_id(self):
        srv = object.__new__(server.AioServer)
        srv.active_clients = {}
        srv.active_clients_lock = threading.RLock()
        srv._client_app_name = lambda _pid: None
        # ping 在登记后立即返回；只补上该路径需要的最小状态。
        ctx = {"peer_pid": None}
        sent = []
        srv.process_message({"jsonrpc": "2.0", "id": 1, "method": "ping"},
                            sent.append, ctx)
        self.assertEqual(sent[-1]["result"], {})
        self.assertIn("connection_id", ctx)
        srv.active_clients.pop(ctx["connection_id"], None)


class HttpServerLifecycleDefectTest(unittest.TestCase):
    def test_post_requests_complete_and_unregister(self):
        srv = object.__new__(server.AioServer)
        srv.active_clients = {}
        srv.active_clients_lock = threading.RLock()
        srv._client_app_name = lambda _pid: None
        srv.logger = _Logger()
        srv.wait_limit = 1
        srv.http_token_provider = None
        srv.http_stopping = False
        srv.sse_sessions = {}
        srv.usage_instructions = lambda: "test"
        srv.process_message = lambda req, send, ctx: server.AioServer.process_message(
            srv, req, send, ctx)
        transport = http_transport.HttpTransport(srv, "127.0.0.1", 0, lambda: None)
        host, port = transport.start()
        try:
            def post(payload):
                req = __import__("urllib.request").request.Request(
                    f"http://{host}:{port}/mcp",
                    data=json.dumps(payload).encode(),
                    headers={"Content-Type": "application/json"}, method="POST")
                with __import__("urllib.request").request.urlopen(req, timeout=3) as resp:
                    return json.loads(resp.read().decode())

            initialized = post({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                                "params": {"clientInfo": {"name": "test", "version": "1"}}})
            self.assertEqual(initialized["result"]["serverInfo"]["name"], "aio-mcp-server")
            self.assertEqual(post({"jsonrpc": "2.0", "id": 2, "method": "ping"})["result"], {})
            deadline = time.time() + 2
            while time.time() < deadline and srv.active_clients:
                time.sleep(0.02)
            self.assertEqual(srv.active_clients, {})
        finally:
            transport.stop()


class ConfigWriteDefectTest(unittest.TestCase):
    def test_save_config_uses_independent_temporary_files(self):
        srv = object.__new__(server.AioServer)
        srv.logger = _Logger()
        srv.config_lock = threading.RLock()
        with tempfile.TemporaryDirectory() as td:
            srv.cfg_path = os.path.join(td, "config.json")
            srv.cfg = {"items": []}
            original_dump = server.json.dump
            temp_paths = []
            paths_lock = threading.Lock()

            def recording_dump(data, f, **kwargs):
                with paths_lock:
                    temp_paths.append(f.name)
                return original_dump(data, f, **kwargs)

            with mock.patch.object(server.json, "dump", side_effect=recording_dump):
                threads = [threading.Thread(target=srv.save_config) for _ in range(2)]
                for thread in threads:
                    thread.start()
                for thread in threads:
                    thread.join(timeout=4)
                    self.assertFalse(thread.is_alive())
            with open(srv.cfg_path, encoding="utf-8") as f:
                self.assertEqual(json.load(f), {"items": []})
            self.assertEqual(len(set(temp_paths)), 2,
                             "并发保存不能共用同一个临时文件")


class CancelScopeDefectTest(unittest.TestCase):
    def test_duplicate_request_ids_are_not_cancelled_across_connections(self):
        scheduler = object.__new__(server.Scheduler)
        scheduler.cv = threading.Condition()
        scheduler.waiting = []
        scheduler.running = {}
        scheduler.up_running = {}
        scheduler.tool_running = {}
        scheduler.group_owner = {}
        scheduler._recompute_locked = lambda: None
        first = server.Job(81, "upstream", "a", "a", {}, lambda *_: None)
        second = server.Job(82, "upstream", "b", "b", {}, lambda *_: None)
        first.request_id = second.request_id = 7
        first.connection_id = "conn-a"
        second.connection_id = "conn-b"
        first.pool = mock.Mock(name="pool-a")
        second.pool = mock.Mock(name="pool-b")
        scheduler.waiting.extend([first, second])
        hit = scheduler.cancel_by_request_id(7, connection_id="conn-a")
        self.assertIs(hit, first)
        self.assertTrue(first.cancelled)
        self.assertFalse(second.cancelled)

        # HTTP 没有 MCP session，connection_id=None 时保留原有按 request id 取消。
        third = server.Job(83, "upstream", "c", "c", {}, lambda *_: None)
        third.request_id = 8
        third.pool = mock.Mock(name="pool-c")
        scheduler.waiting.append(third)
        hit = scheduler.cancel_by_request_id(8)
        self.assertIs(hit, third)


class ProcessEscapeDefectTest(unittest.TestCase):
    def test_escaped_setsid_grandchild_cannot_block_reaping(self):
        srv = _process_server()
        pidfile = tempfile.NamedTemporaryFile(delete=False).name
        code = (
            "import os, signal, time\n"
            "pid = os.fork()\n"
            "if pid == 0:\n"
            "    os.setsid()\n"
            "    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            f"    open({pidfile!r}, 'w').write(str(os.getpid()))\n"
            "    time.sleep(6)\n"
            "    os._exit(0)\n"
            "else:\n"
            "    time.sleep(0.1)\n"
            "    os._exit(0)\n"
        )
        job = _process_job({"code": code})
        job.spec["timeoutSeconds"] = 0.3
        started = time.monotonic()
        try:
            srv._run_process(job)
            elapsed = time.monotonic() - started
            self.assertEqual(job.state, "error")
            self.assertIn("timeout after", job.error)
            self.assertLess(elapsed, 3.0,
                            "setsid 逃出进程组的孙进程持有管道时也不能无限等待")
        finally:
            try:
                with open(pidfile, encoding="utf-8") as fh:
                    os.kill(int(fh.read().strip()), signal.SIGKILL)
            except Exception:
                pass
            try:
                os.unlink(pidfile)
            except OSError:
                pass


class CancelBeforeEnqueueDefectTest(unittest.TestCase):
    def test_cancel_in_reserve_window_prevents_enqueue(self):
        class _Limits:
            global_max = 4

        sched = server.Scheduler(None, _Limits(), [], _Logger())
        job = server.Job(901, "upstream", "t", "t", {}, lambda *_: None)
        job.request_id = 77
        job.connection_id = "conn-a"
        sched.reserve(job)
        # 取消发生在 submit 之前：必须能命中 reserved，且 submit 不得再入队。
        hit = sched.cancel_by_request_id(77, connection_id="conn-a")
        self.assertIs(hit, job)
        self.assertTrue(job.cancelled)
        self.assertTrue(job.event.is_set())
        self.assertFalse(sched.submit(job, 1, 1))
        self.assertEqual(sched.waiting, [])


class OAuthKillSwitchDefectTest(unittest.TestCase):
    def test_oauth_callback_cannot_enable_while_kill_switch_on(self):
        up = mock.Mock()
        up.raw_name = "github"
        up.enabled = True
        up.spec = {}
        hub = object.__new__(server.AioServer)
        hub.upstreams = [up]
        hub.auth_intent = {"github": True}
        hub.kill_switch = True
        hub.logger = _Logger()
        hub.save_config = lambda: None
        hub._clear_auth_failure_after_recovery = lambda _p: None
        hub._enable_after_auth = mock.Mock(return_value=True)
        result = hub._finish_oauth_reload("github")
        self.assertTrue(result.get("blocked_by_kill_switch"))
        self.assertFalse(result["ok"])
        self.assertFalse(up.enabled)
        up.stop.assert_called_once()
        hub._enable_after_auth.assert_not_called()
        self.assertNotIn("github", hub.auth_intent)


class _BlockingSSE:
    """读到给定行后阻塞，模拟旧 SSE 读流尚未收到 EOF。

    2026-12-13 审查 M5 后读流改用 readline()（要能捕获 socket.timeout 区分
    空闲与断流），本桩同步提供 readline 语义：先吐三行，随后阻塞在 hold 上，
    hold 置位后回 EOF。
    """

    def __init__(self):
        self.hold = threading.Event()
        self.closed = False
        self._lines = [b"event: endpoint\n", b"data: /messages\n", b"\n"]

    def __iter__(self):
        for line in self._lines:
            yield line
        self.hold.wait(10)

    def readline(self):
        if self._lines:
            return self._lines.pop(0)
        self.hold.wait(10)
        return b""

    def close(self):
        self.closed = True


class SseStreamGenerationDefectTest(unittest.TestCase):
    def test_old_stream_cannot_clear_new_ready(self):
        spec = {"name": "fake",
                "remote": {"transport": "sse", "url": "http://example.invalid"}}
        rpc = http_transport.HttpUpstreamRpc(spec, _Logger())
        first = _BlockingSSE()
        second = _BlockingSSE()
        try:
            with mock.patch.object(http_transport.urllib.request, "urlopen",
                                   side_effect=[first, second]):
                rpc._start_sse_stream()
                old_thread = rpc.stream_thread
                rpc.ready = True
                rpc.stop()
                rpc.stopping = False
                rpc._start_sse_stream()
                rpc.ready = True
                # 让旧读流在新流就绪之后才退出，验证 finally 不会误清新 ready。
                first.hold.set()
                old_thread.join(timeout=3)
                self.assertFalse(old_thread.is_alive())
                self.assertTrue(rpc.ready, "旧读流的 finally 不得清除新流的 ready")
        finally:
            first.hold.set()
            second.hold.set()
            rpc.stop()


class OAuthRefreshLockDefectTest(unittest.TestCase):
    def test_direct_refresh_and_access_token_do_not_overlap(self):
        with tempfile.TemporaryDirectory() as td:
            records = auth.OAuthRecordStore(path=os.path.join(td, "records.json"))
            records.upsert("github", {
                "provider": "github",
                "access_ref": "keychain://aio-mcp/github-access",
                "refresh_ref": "keychain://aio-mcp/github-refresh",
                "expires_at": time.time() + 60,
                "cfg": {"token_url": "https://example.invalid/token"},
            })
            store = mock.Mock()
            store.service = "aio-mcp"
            store.ref_for.side_effect = lambda account: f"keychain://aio-mcp/{account}"
            store.resolve.side_effect = lambda ref: (
                "refresh-token" if "refresh" in ref else "access-token")
            manager = auth.OAuthManager(store=store, records=records)
            active = 0
            peak = 0
            entered = threading.Event()
            guard = threading.Lock()

            def token_request(*_args, **_kwargs):
                nonlocal active, peak
                with guard:
                    active += 1
                    peak = max(peak, active)
                    entered.set()
                time.sleep(0.2)
                with guard:
                    active -= 1
                return {"access_token": "new-access", "refresh_token": "new-refresh",
                        "expires_in": 3600}

            manager._token_request = token_request
            first = threading.Thread(target=manager.access_token, args=("github",))
            second = threading.Thread(target=manager.refresh, args=("github",))
            first.start()
            self.assertTrue(entered.wait(2))
            second.start()
            first.join(timeout=5)
            second.join(timeout=5)
            self.assertFalse(first.is_alive())
            self.assertFalse(second.is_alive())
            self.assertEqual(peak, 1, "直接 refresh() 必须与 access_token() 串行")


class OAuthDoubleRefreshDefectTest(unittest.TestCase):
    def test_needs_reauth_refresh_returns_new_token_without_second_refresh(self):
        with tempfile.TemporaryDirectory() as td:
            records = auth.OAuthRecordStore(path=os.path.join(td, "records.json"))
            records.upsert("github", {
                "provider": "github",
                "access_ref": "keychain://aio-mcp/github-access",
                "refresh_ref": "keychain://aio-mcp/github-refresh",
                "expires_at": time.time() - 10,
                "state": "needs_reauth",
                "last_refresh_attempt_at": time.time() - 3600,
                "cfg": {"token_url": "https://example.invalid/token"},
            })
            store = mock.Mock()
            store.service = "aio-mcp"
            store.ref_for.side_effect = lambda account: f"keychain://aio-mcp/{account}"
            store.resolve.side_effect = lambda ref: (
                "refresh-token" if "refresh" in ref else "access-token")
            manager = auth.OAuthManager(store=store, records=records)
            calls = []

            def token_request(*_args, **_kwargs):
                calls.append(1)
                return {"access_token": "new-access", "refresh_token": "new-refresh",
                        "expires_in": 60}

            manager._token_request = token_request
            token = manager.access_token("github")
            # store.resolve 是桩：只证明取到了 access_ref 指向的值，不校验令牌内容。
            self.assertEqual(token, "access-token")
            self.assertEqual(len(calls), 1,
                             "needs_reauth 刷新后即使新令牌临期也不能在同一次调用里再刷")


class CancelledTaskResultDefectTest(unittest.TestCase):
    def test_cancelled_job_is_not_reported_as_success(self):
        job = server.Job(73, "process", "probe", "probe", {}, lambda *_: None)
        job.state = "cancelled"
        job.cancelled = True
        job.result = None
        job.error = None
        job.pool = None
        srv = TaskResultDefectTest()._srv(job)
        sent = []
        srv._task_result(sent.append, 1, {"ticket": 73, "offset": 0, "limit": 1000})
        result = sent[-1]["result"]
        self.assertTrue(result["isError"])
        self.assertFalse(result["structuredContent"]["ok"])


if __name__ == "__main__":
    unittest.main()
