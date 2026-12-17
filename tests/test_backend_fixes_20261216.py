# -*- coding: utf-8 -*-
"""2026-12-16 后端修复回归（F1/F3/F4/F5/F6/F8/L4 + H2 幂等取证）。

覆盖范围仅限本轮改动语义：
- F1 下游准入：连接数上限、单连接在途 tools/call 上限；
- F3 工具清单变更：initialize 声明 listChanged、变化时广播、无变化不广播；
- F4 工具关闭即结清排队任务；
- F5 取消终答保留真实原因（停用/超时/工具关闭）；
- F6 工具清单快照不沿用陈旧项、不落盘已关闭工具；
- F8 _kill_proc 串行化；
- L4 aio_task_status 缺失 ticket 的结构化错误；
- H2 kill switch 重复开启不覆盖快照（本轮只补回归，不改实现）。
"""
import json
import os
import pathlib
import select
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

import server  # noqa: E402

SERVER = str(ROOT / "server.py")

MOCK_UPSTREAM = r'''#!/usr/bin/env python3
import json
import sys
import threading
import time


def send(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def handle(msg):
    if "id" not in msg:
        return
    rid = msg["id"]
    method = msg.get("method")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "mock", "version": "0"}}})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [
            {"name": "echo", "description": "echo",
             "inputSchema": {"type": "object", "properties": {}}},
            {"name": "slow", "description": "slow",
             "inputSchema": {"type": "object", "properties": {}}}]}})
    elif method == "tools/call":
        name = (msg.get("params") or {}).get("name")

        def later():
            if name == "slow":
                time.sleep(3)
            send({"jsonrpc": "2.0", "id": rid, "result": {
                "content": [{"type": "text", "text": "ok"}], "isError": False}})
        threading.Thread(target=later, daemon=True).start()
    else:
        send({"jsonrpc": "2.0", "id": rid,
              "error": {"code": -32601, "message": "unknown"}})


for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    handle(msg)
'''


class _Logger:
    def __init__(self):
        self.lines = []

    def log(self, msg):
        self.lines.append(str(msg))

    def emit(self, _event, **_kw):
        return 0


class _Up:
    def __init__(self, name="u1", ready=True, ever_ready=True, enabled=True):
        self.name = name
        self.raw_name = name
        self.display_name = name
        self.ready = ready
        self.ever_ready = ever_ready
        self.enabled = enabled
        self.spec = {"enabled": enabled}
        self.tools = []
        self.routes = {}
        self.exposed_tools = []
        self.manifest_tools = []
        self.queue_mode = "fifo"
        self.max_concurrency = 1
        self.queue_timeout = 5.0
        self.queue_priority = 0
        self.waiting = []
        self.active_jobs = {}
        self.transport = "stdio"
        self.stopped = 0

    def stop(self):
        self.stopped += 1
        self.ready = False


class _Pool(_Up):
    def __init__(self, name="p1"):
        super().__init__(name)


class _Limits:
    global_max = 4

    def upstream_limit(self, _up):
        return 1

    def tool_limit(self, _tool, _up_limit):
        return 1


def _job(ticket, pool, tool="t"):
    j = server.Job(ticket, "upstream", tool, tool, {}, None)
    j.pool = pool
    j.upstream = pool
    return j


# ---------------- F4：关闭工具即结清排队 ----------------

class CancelToolsTest(unittest.TestCase):
    def test_cancel_tools_only_hits_named_tools(self):
        sched = server.Scheduler(None, _Limits(), [], _Logger())
        pool = _Pool()
        victim = _job(1, pool, tool="mock_echo")
        victim2 = _job(2, pool, tool="mock_echo")
        victim2.group = "g"
        sched.group_owner["g"] = victim2
        survivor = _job(3, pool, tool="mock_other")
        sched.waiting = [victim, victim2, survivor]

        n = sched.cancel_tools(["mock_echo"], "TOOL_DISABLED")

        self.assertEqual(n, 2)
        for j in (victim, victim2):
            self.assertEqual(j.state, "TOOL_DISABLED")
            self.assertTrue(j.cancelled)
            self.assertTrue(j.event.is_set())
            self.assertTrue(j.result["isError"])
            self.assertIsNotNone(j.finished_at)
        self.assertNotIn("g", sched.group_owner)
        self.assertEqual(sched.waiting, [survivor])
        self.assertFalse(survivor.cancelled)


class SetToolsEnabledWiringTest(unittest.TestCase):
    """F4 的调用点：关闭开关必须真的走到 scheduler.cancel_tools。"""

    class _Sched:
        def __init__(self):
            self.calls = []

        def cancel_tools(self, names, reason):
            self.calls.append((tuple(names), reason))
            return len(names)

    def _srv(self):
        srv = object.__new__(server.AioServer)
        srv.disabled_tools = set()
        srv.tool_aliases = {}
        srv.logger = _Logger()
        srv.scheduler = self._Sched()
        srv.all_tool_names = lambda: ["t1", "t2"]
        srv.resolve_tool_alias = lambda n: (n, None)
        srv.persist_tool_switches = lambda: None
        srv.tools_list = lambda: []
        srv.notifications = []
        srv.notify_tools_changed = lambda reason="": srv.notifications.append(reason)
        return srv

    def test_disable_cancels_queue(self):
        srv = self._srv()
        srv._set_tools_enabled(["t1"], False)
        self.assertIn("t1", srv.disabled_tools)
        self.assertEqual(srv.scheduler.calls, [(("t1",), "TOOL_DISABLED")])
        self.assertEqual(srv.notifications, ["tool_switches"])

    def test_enable_does_not_cancel(self):
        srv = self._srv()
        srv.disabled_tools.add("t1")
        srv._set_tools_enabled(["t1"], True)
        self.assertNotIn("t1", srv.disabled_tools)
        self.assertEqual(srv.scheduler.calls, [])


# ---------------- F5：取消原因不被抹成「已取消」 ----------------
class CancelOutcomeTest(unittest.TestCase):
    def setUp(self):
        self.srv = object.__new__(server.AioServer)

    def _job(self, state, text=None, error=None):
        j = _job(9, _Pool())
        j.state = state
        j.cancelled = True
        if text:
            j.result = {"content": [{"type": "text", "text": text}], "isError": True}
        j.error = error
        return j

    def test_upstream_disabled_reason_kept(self):
        out = self.srv._cancel_outcome(
            self._job("UPSTREAM_DISABLED", "t 未执行：上游 u1 不可用"))
        self.assertEqual(out["code"], "UPSTREAM_DISABLED")
        self.assertIn("不可用", out["text"])

    def test_kill_switch_and_tool_disabled_codes(self):
        self.assertEqual(
            self.srv._cancel_outcome(self._job("KILL_SWITCH", "kill"))["code"],
            "KILL_SWITCH")
        self.assertEqual(
            self.srv._cancel_outcome(self._job("TOOL_DISABLED", "off"))["code"],
            "TOOL_DISABLED")

    def test_queue_timeout_maps_to_queue_timeout(self):
        out = self.srv._cancel_outcome(
            self._job("error", error="queue timeout after 1800s"))
        self.assertEqual(out["code"], "QUEUE_TIMEOUT")
        self.assertIn("queue timeout", out["text"])

    def test_explicit_cancel_keeps_generic_text(self):
        self.assertIsNone(self.srv._cancel_outcome(self._job("cancelled")))


# ---------------- F6：清单快照不残留 ----------------

class ManifestResidualTest(unittest.TestCase):
    def _srv(self, ups, disabled):
        srv = object.__new__(server.AioServer)
        srv.upstreams = ups
        srv.disabled_tools = set(disabled)
        srv.logger = _Logger()
        srv.manifest_lock = threading.Lock()
        srv.manifest_path = os.path.join(self.tmp.name, "manifest.json")
        return srv

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-manifest-fix-")

    def tearDown(self):
        self.tmp.cleanup()

    def _payload(self):
        with open(os.path.join(self.tmp.name, "manifest.json"),
                  encoding="utf-8") as f:
            return json.load(f)

    def test_ready_upstream_with_empty_tools_drops_stale_snapshot(self):
        up = _Up(ever_ready=True)
        up.manifest_tools = [{"name": "old_tool", "description": "",
                              "inputSchema": {}}]
        srv = self._srv([up], [])
        srv._save_tool_manifest()
        self.assertEqual(self._payload()["upstreams"], {})
        self.assertEqual(up.manifest_tools, [])

    def test_disabled_tools_not_persisted(self):
        up = _Up(ever_ready=True)
        up.exposed_tools = [("keep_tool", {"description": "", "inputSchema": {}}),
                            ("off_tool", {"description": "", "inputSchema": {}})]
        srv = self._srv([up], ["off_tool"])
        srv._save_tool_manifest()
        names = [t["name"] for t in
                 self._payload()["upstreams"]["u1"]["tools"]]
        self.assertEqual(names, ["keep_tool"])

    def test_not_ready_upstream_keeps_snapshot_but_filters_disabled(self):
        up = _Up(ever_ready=False, ready=False)
        up.manifest_tools = [{"name": "a", "description": "", "inputSchema": {}},
                             {"name": "b", "description": "", "inputSchema": {}}]
        srv = self._srv([up], ["b"])
        srv._save_tool_manifest()
        names = [t["name"] for t in
                 self._payload()["upstreams"]["u1"]["tools"]]
        self.assertEqual(names, ["a"])


# ---------------- F3：list_changed 指纹与广播 ----------------

class ToolsChangedBroadcastTest(unittest.TestCase):
    def _srv(self):
        srv = object.__new__(server.AioServer)
        srv.upstreams = []
        srv.proc_defs = []
        srv.proc_routes = {}
        srv.disabled_tools = set()
        srv.logger = _Logger()
        srv.client_senders = {}
        srv.client_senders_lock = threading.RLock()
        srv.tools_fp_lock = threading.Lock()
        srv._tools_fingerprint = None
        return srv

    def test_broadcast_once_per_change(self):
        srv = self._srv()
        frames = []
        srv.register_client_sender("c1", frames.append)
        self.assertTrue(srv.notify_tools_changed("first"))
        self.assertEqual(len(frames), 1)
        self.assertEqual(frames[0]["method"], "notifications/tools/list_changed")
        # 无变化不重复广播
        self.assertFalse(srv.notify_tools_changed("again"))
        self.assertEqual(len(frames), 1)
        # 工具集合变化（关闭 aio_cancel）后再次广播
        srv.disabled_tools.add("aio_cancel")
        self.assertTrue(srv.notify_tools_changed("disabled"))
        self.assertEqual(len(frames), 2)

    def test_unregistered_sender_stops_receiving(self):
        srv = self._srv()
        frames = []
        srv.register_client_sender("c1", frames.append)
        srv.unregister_client_sender("c1")
        srv.notify_tools_changed("x")
        self.assertEqual(frames, [])


# ---------------- F8：_kill_proc 串行化 ----------------

class KillProcLockTest(unittest.TestCase):
    def test_kill_proc_serialized(self):
        up = object.__new__(server.Upstream)
        up.kill_lock = threading.Lock()
        calls = []
        up._kill_proc_locked = lambda: calls.append(1)
        up._kill_proc()
        up._kill_proc()
        self.assertEqual(calls, [1, 1])
        # 锁不被永久占用
        self.assertTrue(up.kill_lock.acquire(blocking=False))
        up.kill_lock.release()


# ---------------- F9：shim 投递失败不退出 ----------------

class ShimKeepAliveTest(unittest.TestCase):
    def test_main_does_not_exit_on_delivery_failure(self):
        import io
        import shim

        class FakeBridge:
            sock = None

            def __init__(self):
                self.sent = []

            def send_line(self, line):
                self.sent.append(line)
                return False

            def close(self):
                pass

        fake = FakeBridge()
        stdin = io.TextIOWrapper(
            io.BytesIO(b'{"jsonrpc":"2.0","id":1,"method":"ping"}\n'))
        with mock.patch.object(shim, "Bridge", lambda: fake), \
                mock.patch.object(sys, "stdin", stdin), \
                mock.patch.object(sys, "stderr", io.StringIO()):
            # 回归成 sys.exit(1) 时这里会抛 SystemExit，测试即失败。
            shim.main()
        self.assertEqual(len(fake.sent), 1)


# ---------------- L4：aio_task_status 缺失 ticket ----------------

class TaskStatusMissingTicketTest(unittest.TestCase):
    def test_missing_ticket_is_error(self):
        srv = object.__new__(server.AioServer)
        sent = []
        srv._task_status(sent.append, 7, {"ticket": 987654321})
        self.assertEqual(len(sent), 1)
        result = sent[0]["result"]
        self.assertTrue(result["isError"])
        self.assertEqual(result["structuredContent"]["state"], "missing")


# ---------------- H2：kill switch 幂等（取证回归） ----------------

class KillSwitchIdempotentTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-killswitch-")
        cfg = {
            "http": {"enabled": False},
            "settings": {"wait_limit_sec": 2, "process_tools_enabled": False,
                         "log_dir": os.path.join(self.tmp.name, "logs"),
                         "restart_backoff_sec": 60},
            "upstreams": [
                {"name": "u1", "prefix": "u1_", "command": sys.executable,
                 "args": ["-c", "pass"], "enabled": True},
                {"name": "u2", "prefix": "u2_", "command": sys.executable,
                 "args": ["-c", "pass"], "enabled": True},
            ],
        }
        self.cfg_path = os.path.join(self.tmp.name, "upstreams.json")
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)
        self.srv = server.AioServer(
            self.cfg_path, os.path.join(self.tmp.name, "process_tools.json"),
            os.path.join(self.tmp.name, "server.sock"))
        # 还原阶段不真的拉起进程，也不起重试线程。
        for up in self.srv.upstreams:
            up.start_once = lambda: False
            up.retry_async = lambda _why=None: None

    def tearDown(self):
        self.srv.scheduler.stop()
        self.tmp.cleanup()

    def test_repeat_on_does_not_overwrite_snapshot(self):
        first = self.srv._admin("admin/kill_switch", {"enabled": True}, None)
        self.assertTrue(first["changed"])
        snap1 = dict(self.srv.kill_switch_snapshot)
        self.assertEqual(snap1, {"u1": True, "u2": True})

        second = self.srv._admin("admin/kill_switch", {"enabled": True}, None)
        self.assertFalse(second["changed"])
        self.assertEqual(self.srv.kill_switch_snapshot, snap1)

        off = self.srv._admin("admin/kill_switch", {"enabled": False}, None)
        self.assertTrue(off["changed"])
        self.assertEqual([u.enabled for u in self.srv.upstreams], [True, True])
        self.assertEqual(self.srv.kill_switch_snapshot, {})
        self.assertNotIn("snapshot", self.srv.cfg.get("kill_switch", {}))


# ---------------- F1/F3：真实 socket 集成 ----------------

def _read_until(sock, stream, pred, timeout):
    end = time.time() + timeout
    while time.time() < end:
        left = max(0.0, end - time.time())
        ready, _, _ = select.select([sock], [], [], left)
        if not ready:
            break
        try:
            line = stream.readline()
        except OSError:
            break
        if not line:
            break
        try:
            msg = json.loads(line)
        except Exception:
            continue
        if pred(msg):
            return msg
    return None


class AdmissionAndBroadcastTest(unittest.TestCase):
    """max_connections=1 / max_inflight_calls=1 的真实 socket 用例。"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-admission-")
        d = self.tmp.name
        mock = os.path.join(d, "mock.py")
        with open(mock, "w", encoding="utf-8") as f:
            f.write(MOCK_UPSTREAM)
        self.sock_path = os.path.join(d, "server.sock")
        cfg = {
            "http": {"enabled": False},
            "settings": {"wait_limit_sec": 8, "process_tools_enabled": False,
                         "start_timeout_sec": 3, "restart_backoff_sec": 0.2,
                         "log_dir": os.path.join(d, "logs"),
                         "max_connections": 1, "max_inflight_calls": 1},
            "upstreams": [{"name": "mock", "prefix": "mock_",
                           "command": sys.executable, "args": [mock],
                           "enabled": True,
                           "queue": {"mode": "fifo", "max_concurrency": 1,
                                     "timeout_sec": 8, "priority": 10}}],
        }
        self.cfg_path = os.path.join(d, "upstreams.json")
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)
        self.proc = subprocess.Popen(
            [sys.executable, SERVER, "--config", self.cfg_path,
             "--socket", self.sock_path, "--log-dir", os.path.join(d, "logs")],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        deadline = time.time() + 15
        while time.time() < deadline and not os.path.exists(self.sock_path):
            time.sleep(0.05)
        self.assertTrue(os.path.exists(self.sock_path), "server socket missing")

    def tearDown(self):
        try:
            self.proc.terminate()
            self.proc.wait(timeout=5)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass
        if self.proc.stderr is not None:
            try:
                self.proc.stderr.close()
            except Exception:
                pass
        self.tmp.cleanup()

    def _connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(5)
        s.connect(self.sock_path)
        return s, s.makefile("rw", encoding="utf-8", buffering=1)

    def test_connection_limit_rejects_extra(self):
        first, f1 = self._connect()
        try:
            # 等服务端 accept 第一条并占住槽位（全量跑时启动可能偏慢）。
            deadline = time.time() + 20
            got = None
            while time.time() < deadline and got is None:
                f1.write(json.dumps({"jsonrpc": "2.0", "id": 1,
                                     "method": "ping"}) + "\n")
                f1.flush()
                got = _read_until(first, f1, lambda m: m.get("id") == 1, 1.5)
            self.assertIsNotNone(got, "首条连接未收到 ping 响应")

            second, _f2 = self._connect()
            second.settimeout(3)
            self.assertEqual(second.recv(1), b"", "超限连接必须被立即关闭")
            second.close()

            # 释放槽位后新连接可正常服务；槽位归还走 handle 的 finally，
            # 可能要做 wait_empty，重连重试直到服务端真正接客。
            f1.close()
            first.close()
            deadline = time.time() + 20
            got = None
            while time.time() < deadline and got is None:
                third, f3 = self._connect()
                try:
                    f3.write(json.dumps({"jsonrpc": "2.0", "id": 2,
                                         "method": "ping"}) + "\n")
                    f3.flush()
                    got = _read_until(third, f3, lambda m: m.get("id") == 2, 1.5)
                finally:
                    third.close()
                if got is None:
                    time.sleep(0.2)
            self.assertIsNotNone(got, "槽位释放后新连接仍不可用")
        finally:
            try:
                first.close()
            except Exception:
                pass

    def test_inflight_call_limit_rejects_second(self):
        s, f = self._connect()
        try:
            init = {"jsonrpc": "2.0", "id": 10, "method": "initialize",
                    "params": {"protocolVersion": "2025-06-18",
                               "clientInfo": {"name": "limit-test", "version": "1"}}}
            f.write(json.dumps(init) + "\n")
            f.flush()
            msg = _read_until(s, f, lambda m: m.get("id") == 10, 8)
            self.assertIsNotNone(msg)
            self.assertTrue(msg["result"]["capabilities"]["tools"]["listChanged"])

            # 等上游就绪后再发并发调用。
            deadline = time.time() + 20
            ready = False
            while time.time() < deadline and not ready:
                f.write(json.dumps({"jsonrpc": "2.0", "id": 11,
                                    "method": "tools/list", "params": {}}) + "\n")
                f.flush()
                tl = _read_until(s, f, lambda m: m.get("id") == 11, 3)
                ready = bool(tl and any(t["name"] == "mock_slow"
                                        for t in tl["result"]["tools"]))
                if not ready:
                    time.sleep(0.2)
            self.assertTrue(ready, "mock upstream not ready")

            f.write(json.dumps({"jsonrpc": "2.0", "id": 12, "method": "tools/call",
                                "params": {"name": "mock_slow", "arguments": {}}}) + "\n")
            f.write(json.dumps({"jsonrpc": "2.0", "id": 13, "method": "tools/call",
                                "params": {"name": "mock_slow", "arguments": {}}}) + "\n")
            f.flush()
            rejected = _read_until(
                s, f, lambda m: m.get("id") in (12, 13) and "error" in m, 5)
            self.assertIsNotNone(rejected, "第二条在途调用未被拒绝")
            self.assertEqual(rejected["error"]["code"], -32000)
            self.assertIn("too many concurrent calls", rejected["error"]["message"])
        finally:
            try:
                s.close()
            except Exception:
                pass

    def test_tools_list_changed_broadcast_on_switch(self):
        s, f = self._connect()
        try:
            init = {"jsonrpc": "2.0", "id": 20, "method": "initialize",
                    "params": {"protocolVersion": "2025-06-18",
                               "clientInfo": {"name": "list-change", "version": "1"}}}
            f.write(json.dumps(init) + "\n")
            f.flush()
            self.assertIsNotNone(_read_until(s, f, lambda m: m.get("id") == 20, 8))

            # 等上游就绪，避免 on_ready 的重建与开关广播交织干扰计数。
            deadline = time.time() + 20
            ready = False
            rid = 30
            while time.time() < deadline and not ready:
                f.write(json.dumps({"jsonrpc": "2.0", "id": rid,
                                    "method": "tools/list", "params": {}}) + "\n")
                f.flush()
                tl = _read_until(s, f, lambda m, r=rid: m.get("id") == r, 3)
                rid += 1
                ready = bool(tl and any(t["name"] == "mock_slow"
                                        for t in tl["result"]["tools"]))
                if not ready:
                    time.sleep(0.2)
            self.assertTrue(ready, "mock upstream not ready")
            # 清掉就绪阶段可能已排队的 list_changed，之后只统计开关触发的广播。
            while _read_until(s, f, lambda m: True, 0.3) is not None:
                pass

            f.write(json.dumps({"jsonrpc": "2.0", "id": 21,
                                "method": "admin/set_tool_enabled",
                                "params": {"tool": "aio_cancel",
                                           "enabled": False}}) + "\n")
            f.flush()
            note = _read_until(
                s, f, lambda m: m.get("method") == "notifications/tools/list_changed",
                5)
            self.assertIsNotNone(note, "工具开关变化后未收到 list_changed")
            self.assertIsNotNone(_read_until(s, f, lambda m: m.get("id") == 21, 5))

            # 重复同一操作，可见集合不变 → 不得重复广播。
            f.write(json.dumps({"jsonrpc": "2.0", "id": 22,
                                "method": "admin/set_tool_enabled",
                                "params": {"tool": "aio_cancel",
                                           "enabled": False}}) + "\n")
            f.flush()
            self.assertIsNotNone(_read_until(s, f, lambda m: m.get("id") == 22, 5))
            extra = _read_until(
                s, f, lambda m: m.get("method") == "notifications/tools/list_changed",
                0.8)
            self.assertIsNone(extra, "无变化时不应重复广播")
        finally:
            try:
                s.close()
            except Exception:
                pass


class F5SocketEndToEndTest(unittest.TestCase):
    """F5 真 socket 注入：慢调用占上游 → 第二条排队 → 停用上游 → 读终答。

    修复前只做了 `_cancel_outcome` 单元测试；本用例从 Unix socket 发起真实
    tools/call，经 Scheduler/Upstream.stop/cancel_pool 全链路，验证排队任务
    拿到的是 UPSTREAM_DISABLED，而不是通用 CANCELLED。
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-f5-e2e-")
        d = self.tmp.name
        mock = os.path.join(d, "mock.py")
        with open(mock, "w", encoding="utf-8") as f:
            # F5 用例要把“一跑一等”的窗口拉长，避免慢机上第一条 3s 内就跑完。
            f.write(MOCK_UPSTREAM.replace("time.sleep(3)", "time.sleep(10)"))
        self.sock_path = os.path.join(d, "server.sock")
        cfg = {
            "http": {"enabled": False},
            "settings": {"wait_limit_sec": 12, "process_tools_enabled": False,
                         "start_timeout_sec": 3, "restart_backoff_sec": 0.2,
                         "log_dir": os.path.join(d, "logs"),
                         "max_connections": 8, "max_inflight_calls": 8},
            "upstreams": [{"name": "mock", "prefix": "mock_",
                           "command": sys.executable, "args": [mock],
                           "enabled": True,
                           "queue": {"mode": "fifo", "max_concurrency": 1,
                                     "timeout_sec": 12, "priority": 10}}],
        }
        self.cfg_path = os.path.join(d, "upstreams.json")
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)
        self.proc = subprocess.Popen(
            [sys.executable, SERVER, "--config", self.cfg_path,
             "--socket", self.sock_path, "--log-dir", os.path.join(d, "logs")],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        deadline = time.time() + 15
        while time.time() < deadline and not os.path.exists(self.sock_path):
            time.sleep(0.05)
        self.assertTrue(os.path.exists(self.sock_path), "server socket missing")

    def tearDown(self):
        try:
            self.proc.terminate()
            self.proc.wait(timeout=5)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass
        if self.proc.stderr is not None:
            try:
                self.proc.stderr.close()
            except Exception:
                pass
        self.tmp.cleanup()

    def _connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(8)
        s.connect(self.sock_path)
        return s, s.makefile("rw", encoding="utf-8", buffering=1)

    def _send(self, f, obj):
        f.write(json.dumps(obj) + "\n")
        f.flush()

    def _read_ids(self, s, f, wanted, timeout):
        """读到 wanted 里的 id 都出现为止；其它通知/无关帧丢弃。"""
        left = set(wanted)
        got = {}
        end = time.time() + timeout
        while left and time.time() < end:
            s.settimeout(max(0.1, end - time.time()))
            try:
                line = f.readline()
            except (OSError, socket.timeout):
                break
            if not line:
                break
            try:
                msg = json.loads(line)
            except Exception:
                continue
            mid = msg.get("id")
            if mid in left:
                left.discard(mid)
                got[mid] = msg
        return got

    def _init_ready(self, s, f):
        self._send(f, {"jsonrpc": "2.0", "id": 10, "method": "initialize",
                       "params": {"protocolVersion": "2025-06-18",
                                  "clientInfo": {"name": "f5-e2e",
                                                 "version": "1"}}})
        self.assertIsNotNone(_read_until(s, f, lambda m: m.get("id") == 10, 8))
        deadline = time.time() + 20
        ready = False
        rid = 20
        while time.time() < deadline and not ready:
            self._send(f, {"jsonrpc": "2.0", "id": rid, "method": "tools/list",
                           "params": {}})
            tl = _read_until(s, f, lambda m, r=rid: m.get("id") == r, 3)
            rid += 1
            ready = bool(tl and any(t["name"] == "mock_slow"
                                    for t in tl["result"]["tools"]))
            if not ready:
                time.sleep(0.2)
        self.assertTrue(ready, "mock upstream not ready")

    def _queue_one_running_one_waiting(self, s, f):
        # 第一条占住唯一的上游并发，第二条进入 waiting。
        self._send(f, {"jsonrpc": "2.0", "id": 40, "method": "tools/call",
                       "params": {"name": "mock_slow", "arguments": {}}})
        time.sleep(0.2)
        self._send(f, {"jsonrpc": "2.0", "id": 41, "method": "tools/call",
                       "params": {"name": "mock_slow", "arguments": {}}})

        # 用 aio_queue_stats 证明“一跑一等”，避免只凭 sleep 猜。
        stats_text = ""
        deadline = time.time() + 10
        stat_id = 60
        while time.time() < deadline:
            self._send(f, {"jsonrpc": "2.0", "id": stat_id,
                           "method": "tools/call",
                           "params": {"name": "aio_queue_stats", "arguments": {}}})
            msg = _read_until(s, f, lambda m, r=stat_id: m.get("id") == r, 3)
            stat_id += 1
            if msg:
                stats_text = msg["result"]["content"][0]["text"]
                if ("mock:" in stats_text and "active=1" in stats_text
                        and "qlen=1" in stats_text):
                    break
            time.sleep(0.1)
        self.assertIn("mock:", stats_text)
        self.assertIn("active=1", stats_text, f"首条调用未在运行：{stats_text}")
        self.assertIn("qlen=1", stats_text, f"第二条未在排队：{stats_text}")

    def test_queued_call_keeps_upstream_disabled_terminal(self):
        s, f = self._connect()
        try:
            self._init_ready(s, f)
            self._queue_one_running_one_waiting(s, f)

            # 停用上游：running 被 kill，waiting 走 cancel_pool(UPSTREAM_DISABLED)。
            self._send(f, {"jsonrpc": "2.0", "id": 50, "method": "admin/set_enabled",
                           "params": {"upstream": "mock", "enabled": False}})
            got = self._read_ids(s, f, {40, 41, 50}, 12)

            self.assertIn(40, got, "运行中的慢调用没有终答")
            self.assertIn(41, got, "排队中的调用没有终答")
            self.assertIn(50, got, "admin/set_enabled 没有终答")
            self.assertFalse(got[50]["result"].get("enabled", True))

            queued = got[41]
            self.assertTrue(queued["result"]["isError"])
            err = queued["result"]["structuredContent"]["error"]
            self.assertEqual(err["code"], "UPSTREAM_DISABLED",
                             f"排队终答丢失真实原因：{queued}")
            self.assertNotEqual(err["code"], "CANCELLED")
            self.assertNotIn("已取消", queued["result"]["content"][0]["text"])

            running = got[40]
            self.assertTrue("result" in running or "error" in running,
                            "运行中的慢调用终答形状异常")

            # 停用后服务仍可响应。
            self._send(f, {"jsonrpc": "2.0", "id": 70, "method": "ping"})
            self.assertIsNotNone(_read_until(s, f, lambda m: m.get("id") == 70, 5))
        finally:
            try:
                s.close()
            except Exception:
                pass

    def test_queued_call_keeps_kill_switch_terminal(self):
        s, f = self._connect()
        try:
            self._init_ready(s, f)
            self._queue_one_running_one_waiting(s, f)

            self._send(f, {"jsonrpc": "2.0", "id": 51,
                           "method": "admin/kill_switch",
                           "params": {"enabled": True}})
            got = self._read_ids(s, f, {40, 41, 51}, 12)

            self.assertIn(41, got, "kill switch 后排队调用没有终答")
            queued = got[41]
            err = queued["result"]["structuredContent"]["error"]
            self.assertEqual(err["code"], "KILL_SWITCH",
                             f"kill switch 终答丢失真实原因：{queued}")
            self.assertIn(51, got, "admin/kill_switch 没有终答")
            self.assertTrue(got[51]["result"].get("enabled"))

            self._send(f, {"jsonrpc": "2.0", "id": 71, "method": "ping"})
            self.assertIsNotNone(_read_until(s, f, lambda m: m.get("id") == 71, 5))
        finally:
            try:
                s.close()
            except Exception:
                pass


if __name__ == "__main__":
    unittest.main()
