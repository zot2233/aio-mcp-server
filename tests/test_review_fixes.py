# -*- coding: utf-8 -*-
"""2026-12-05 审查七项修复的回归用例。

覆盖：HTTP 超时票据读 params._meta.ticket、stdin 半写丢弃连接、健康检查
不误杀忙碌/不支持 ping 的上游、自定义 socket 目录自动创建、进程组残留强杀。
"""
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import server  # noqa: E402


class _NullLogger:
    def __init__(self):
        self.lines = []

    def log(self, msg):
        self.lines.append(str(msg))

    def emit(self, *a, **k):
        pass


class MetaTicketTest(unittest.TestCase):
    """HTTP 超时票据必须在 params._meta 里取（与中枢实际发出的结构一致）。"""

    def _server(self):
        srv = object.__new__(server.AioServer)
        srv.wait_limit = -9.9
        srv.logger = _NullLogger()
        return srv

    def test_meta_ticket_is_picked_up(self):
        srv = self._server()

        def fake(req, send, conn_ctx):
            send({"jsonrpc": "2.0", "method": "notifications/progress",
                  "params": {"progressToken": "t1", "_meta": {"ticket": 42}}})

        srv.process_message = fake
        resp = srv.dispatch_sync({"jsonrpc": "2.0", "id": 1,
                                  "method": "tools/call", "params": {}})
        self.assertEqual(resp["error"]["code"], -32000)
        self.assertEqual(resp["error"]["data"]["ticket"], 42)

    def test_legacy_top_level_ticket_still_works(self):
        srv = self._server()

        def fake(req, send, conn_ctx):
            send({"jsonrpc": "2.0", "method": "notifications/progress",
                  "params": {"ticket": 7}})

        srv.process_message = fake
        resp = srv.dispatch_sync({"jsonrpc": "2.0", "id": 1,
                                  "method": "tools/call", "params": {}})
        self.assertEqual(resp["error"]["data"]["ticket"], 7)


class PartialStdinWriteTest(unittest.TestCase):
    """stdin 半写必须丢弃连接：半行 JSON 会毒化后续所有请求。"""

    class _Proc:
        def __init__(self):
            self.stdin = type("S", (), {"fileno": lambda self: 7})()

        def poll(self):
            return None

    def _upstream(self):
        up = object.__new__(server.Upstream)
        up.proc = self._Proc()
        up.proc_pgid = None
        up.write_lock = threading.Lock()
        up.ready = True
        up.name = "fake"
        up.logger = _NullLogger()
        up.killed = []
        up.restarts = []
        up._kill_proc = lambda: up.killed.append("killed")
        up.restart_async = lambda reason: up.restarts.append(reason)
        return up

    def test_partial_write_kills_connection(self):
        up = self._upstream()
        orig_select = server.select.select
        orig_write = server.os.write
        calls = {"n": 0}

        def fake_select(r, w, x, timeout):
            return ([], list(w), [])

        def fake_write(fd, data):
            calls["n"] += 1
            if calls["n"] == 1:
                return 5          # 只写进去半行
            raise OSError(32, "Broken pipe")

        server.select.select = fake_select
        server.os.write = fake_write
        try:
            with self.assertRaises(server.UpstreamDown):
                up._write({"jsonrpc": "2.0", "id": 1,
                           "method": "ping", "params": {}})
        finally:
            server.select.select = orig_select
            server.os.write = orig_write
        self.assertTrue(up.killed, "半写之后必须丢弃这条连接")
        self.assertFalse(up.ready)
        # _kill_proc 把 proc 置空，watchdog 不会拉起 → 必须显式排重启。
        self.assertTrue(up.restarts, "丢弃连接后必须排一次重启")


class HealthCheckTest(unittest.TestCase):
    """健康检查不得误杀：忙碌上游不探测，不支持 ping 的上游不重启。"""

    class _Upstream:
        def __init__(self, ping_error=None):
            self.enabled = True
            self.ready = True
            self.remote_rpc = None
            self.ping_supported = True
            self.name = "fake"
            self.active_jobs = {}
            self.proc = type("P", (), {"poll": lambda self: None})()
            self.pings = 0
            self.restarts = []
            self.ping_error = ping_error

        @property
        def busy(self):
            return bool(self.active_jobs)

        def _rpc(self, method, params, timeout=None):
            self.pings += 1
            if self.ping_error:
                raise self.ping_error
            return {"result": {}}

        def restart_async(self, reason):
            self.restarts.append(reason)

    def _server(self):
        srv = object.__new__(server.AioServer)
        srv.logger = _NullLogger()
        srv.upstreams = []
        return srv

    def test_busy_upstream_is_not_probed(self):
        u = self._Upstream()
        u.active_jobs = {1: object()}
        srv = self._server()
        srv._health_check_upstream(u)
        self.assertEqual(u.pings, 0)
        self.assertEqual(u.restarts, [])

    def test_ping_unsupported_disables_probe_without_restart(self):
        e = server.UpstreamError("ping error: method not found")
        e.code = -32601
        u = self._Upstream(ping_error=e)
        srv = self._server()
        srv._health_check_upstream(u)
        self.assertFalse(u.ping_supported)
        self.assertEqual(u.restarts, [])
        self.assertTrue(u.ready)

    def test_ping_failure_while_busy_does_not_restart(self):
        u = self._Upstream()

        def rpc(method, params, timeout=None):
            u.pings += 1
            u.active_jobs = {1: object()}   # 探测期间它开始干活了
            raise server.UpstreamDown("boom")

        u._rpc = rpc
        srv = self._server()
        srv._health_check_upstream(u)
        self.assertEqual(u.restarts, [])
        self.assertTrue(u.ready)


class InstanceLockDirTest(unittest.TestCase):
    """自定义 socket 目录不存在时必须先建目录，而不是误报「另一个实例在跑」。"""

    def test_missing_socket_dir_is_created(self):
        srv = object.__new__(server.AioServer)
        srv.logger = _NullLogger()
        with tempfile.TemporaryDirectory() as td:
            sock = os.path.join(td, "nested", "dir", "server.sock")
            srv.sock_path = sock
            self.assertTrue(srv._acquire_instance_lock())
            self.assertTrue(os.path.isdir(os.path.dirname(sock)))
            self.assertTrue(os.path.exists(sock + ".lock"))
            fd = getattr(srv, "_instance_lock_fd", None)
            if fd is not None:
                os.close(fd)

    def test_real_error_is_not_blamed_on_other_instance(self):
        srv = object.__new__(server.AioServer)
        srv.logger = _NullLogger()
        srv.sock_path = "/proc/nonexistent-dir-xyz/server.sock"
        self.assertFalse(srv._acquire_instance_lock())
        self.assertNotIn("another instance", getattr(srv, "_lock_failure", ""))


class ProcessGroupKillTest(unittest.TestCase):
    """直接子进程已退出时，同组的孙进程也必须被整组回收。"""

    def test_grandchild_is_reaped_even_when_child_exited(self):
        r_fd, w_fd = os.pipe()
        code = (
            "import os, signal, time\n"
            "pid = os.fork()\n"
            "if pid == 0:\n"
            "    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "    time.sleep(30)\n"
            "    os._exit(0)\n"
            "else:\n"
            "    print(pid, flush=True)\n"
            "    os._exit(0)\n"
        )
        p = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE,
                             text=True, start_new_session=True, pass_fds=(w_fd,))
        os.close(w_fd)
        int(p.stdout.readline().strip())
        # start_new_session=True：子进程自成组长，pgid == pid。
        # 不能用 os.getpgid(p.pid)——子进程可能已经退出，取不到。
        pgid = p.pid
        p.wait()   # 直接子进程退出，孙进程还活着（忽略 SIGTERM）

        up = object.__new__(server.Upstream)
        up.proc = p
        up.proc_pgid = pgid
        up.logger = _NullLogger()
        up.name = "fake"
        up._kill_proc()

        os.set_blocking(r_fd, False)
        deadline = time.time() + 5
        eof = False
        while time.time() < deadline:
            try:
                data = os.read(r_fd, 16)
            except BlockingIOError:
                data = None
            if data == b"":
                eof = True
                break
            time.sleep(0.05)
        os.close(r_fd)
        self.assertTrue(eof, "孙进程必须被整组 SIGKILL 回收（管道写端应关闭）")


if __name__ == "__main__":
    unittest.main()
