#!/usr/bin/env python3
"""Wire-level regression tests for the AIO MCP hub.

Covers the Qoder incident of 2026-12-03: every successful upstream response
carried a top-level JSON-RPC `_meta`, which Qoder's strict MCP client rejected
with `unrecognized_keys ["_meta"], path: []`; the call then idled for
1,800,000 ms. These tests use a temporary socket, log dir and mock stdio
upstream only. They never touch the production socket or service.
"""
import json
import os
import pathlib
import queue
import select
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
SERVER = os.environ.get("AIO_SERVER_PATH", str(ROOT / "server.py"))
SHIM = os.environ.get("AIO_SHIM_PATH", str(ROOT / "shim.py"))

MOCK_UPSTREAM = r'''#!/usr/bin/env python3
import json
import os
import sys
import threading
import time

LOCK = threading.Lock()
CANCEL_LOG = os.environ.get("MOCK_CANCEL_LOG")

def send(obj):
    with LOCK:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()

def log_cancel(msg):
    if not CANCEL_LOG:
        return
    try:
        with open(CANCEL_LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps(msg, ensure_ascii=False) + "\n")
    except OSError:
        pass

def handle(msg):
    if "id" not in msg:
        if msg.get("method") == "notifications/cancelled":
            log_cancel(msg)
        return
    rid = msg["id"]
    method = msg.get("method")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": rid, "result": {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "mock-upstream", "version": "0"}}})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": rid, "result": {"tools": [
            {"name": "echo", "description": "echo",
             "inputSchema": {"type": "object", "properties": {}}},
            {"name": "slow", "description": "slow",
             "inputSchema": {"type": "object", "properties": {}}}]}})
    elif method == "tools/call":
        name = (msg.get("params") or {}).get("name")
        if name == "slow":
            def later():
                time.sleep(8)
                send({"jsonrpc": "2.0", "id": rid, "result": {
                    "content": [{"type": "text", "text": "slow-ok"}],
                    "isError": False}})
            threading.Thread(target=later, daemon=True).start()
        else:
            send({"jsonrpc": "2.0", "id": rid, "result": {
                "content": [{"type": "text", "text": "echo-ok"}],
                "isError": False}})
    else:
        send({"jsonrpc": "2.0", "id": rid,
              "error": {"code": -32601, "message": "unknown method"}})

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    if msg.get("method") == "notifications/initialized":
        continue
    handle(msg)
'''


def wait_for(path, timeout=15):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.05)
    return False


def read_until_id(proc, wanted_id, timeout):
    end = time.time() + timeout
    while time.time() < end:
        remaining = max(0.0, end - time.time())
        ready, _, _ = select.select([proc.stdout], [], [], remaining)
        if not ready:
            break
        line = proc.stdout.readline()
        if not line:
            break
        try:
            msg = json.loads(line)
        except Exception:
            continue
        if msg.get("id") == wanted_id:
            return msg
    return None


class WireTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-wire-test-")
        d = self.tmp.name
        self.sock = os.path.join(d, "server.sock")
        self.log_dir = os.path.join(d, "logs")
        self.cancel_log = os.path.join(d, "cancel.log")
        mock = os.path.join(d, "mock_upstream.py")
        with open(mock, "w", encoding="utf-8") as f:
            f.write(MOCK_UPSTREAM)

        cfg = {
            "http": {"enabled": False},
            "settings": {
                "wait_limit_sec": 5,
                "process_tools_enabled": False,
                "start_timeout_sec": 3,
                "restart_backoff_sec": 0.2,
                "log_dir": self.log_dir,
            },
            "upstreams": [{
                "name": "mock",
                "prefix": "mock_",
                "command": sys.executable,
                "args": [mock],
                "timeout_sec": 2,
                "enabled": True,
                "queue": {"mode": "fifo", "max_concurrency": 1,
                          "timeout_sec": 5, "priority": 10},
            }],
        }
        self.cfg_path = os.path.join(d, "upstreams.json")
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)

        env = os.environ.copy()
        env["MOCK_CANCEL_LOG"] = self.cancel_log
        self.server = subprocess.Popen(
            [sys.executable, SERVER, "--config", self.cfg_path,
             "--socket", self.sock, "--log-dir", self.log_dir],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=env)
        self.assertTrue(wait_for(self.sock), "server socket did not appear")

        shim_env = os.environ.copy()
        shim_env["AIO_MCP_SOCK"] = self.sock
        self.shim = subprocess.Popen(
            [sys.executable, SHIM], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, bufsize=1, env=shim_env)

    def tearDown(self):
        for p in (getattr(self, "shim", None), getattr(self, "server", None)):
            if p is None:
                continue
            try:
                p.terminate()
                p.wait(timeout=5)
            except Exception:
                try:
                    p.kill()
                except Exception:
                    pass
        for p in (getattr(self, "shim", None), getattr(self, "server", None)):
            if p is None:
                continue
            for stream in (p.stdin, p.stdout, p.stderr):
                if stream is not None:
                    try:
                        stream.close()
                    except Exception:
                        pass
        self.tmp.cleanup()

    def rpc(self, mid, method, params=None, timeout=10):
        req = {"jsonrpc": "2.0", "id": mid, "method": method,
               "params": params or {}}
        self.shim.stdin.write(json.dumps(req, ensure_ascii=False) + "\n")
        self.shim.stdin.flush()
        return read_until_id(self.shim, mid, timeout)

    def assert_envelope(self, msg):
        self.assertIsNotNone(msg, "no response for request id")
        self.assertEqual(msg.get("jsonrpc"), "2.0")
        self.assertNotIn("_meta", msg,
                         "top-level _meta violates strict MCP JSON-RPC schema")
        self.assertLessEqual(set(msg), {"jsonrpc", "id", "result", "error"})
        self.assertTrue("result" in msg or "error" in msg)

    def test_upstream_success_envelope_is_standard(self):
        self.assert_envelope(self.rpc(1, "initialize", timeout=8))
        self.shim.stdin.write(json.dumps({
            "jsonrpc": "2.0", "method": "notifications/initialized",
            "params": {}}) + "\n")
        self.shim.stdin.flush()
        self.assert_envelope(self.rpc(2, "tools/list", timeout=8))
        msg = self.rpc(3, "tools/call", {"name": "mock_echo", "arguments": {}},
                       timeout=8)
        self.assert_envelope(msg)
        self.assertEqual(msg["result"]["content"][0]["text"], "echo-ok")
        # Qoder's schema allows _meta on the CallToolResult object, not on the
        # JSON-RPC envelope; keep the in-result diagnostic metadata.
        self.assertEqual(msg["result"]["_meta"]["aio"]["status"], "ok")

    def test_slow_call_returns_ticket_and_late_result_can_be_fetched(self):
        self.assert_envelope(self.rpc(11, "initialize", timeout=8))
        start = time.time()
        msg = self.rpc(12, "tools/call", {"name": "mock_slow", "arguments": {}},
                       timeout=8)
        elapsed = time.time() - start
        self.assert_envelope(msg)
        self.assertLess(elapsed, 6.0, "pending response did not arrive promptly")
        result = msg["result"]
        state = result["structuredContent"]["state"]
        ticket = result["structuredContent"]["ticket"]
        self.assertEqual(state, "pending")
        self.assertGreater(ticket, 0)
        self.assertIn("aio_task_status", result["content"][0]["text"])

        # 慢任务在硬超时后转 timeout_pending，不按失败杀进程；迟到结果可凭票取回。
        deadline = time.time() + 10
        fetched = None
        rid = 13
        while time.time() < deadline:
            time.sleep(1.0)
            fetched = self.rpc(rid, "tools/call",
                               {"name": "aio_task_result",
                                "arguments": {"ticket": ticket}}, timeout=8)
            rid += 1
            self.assert_envelope(fetched)
            self.assertIn("result", fetched, fetched)
            structured = fetched["result"].get("structuredContent") or {}
            if structured.get("state") == "done":
                break
        self.assertIsNotNone(fetched)
        self.assertEqual(structured.get("state"), "done", fetched)
        self.assertIn("slow-ok", fetched["result"]["content"][0]["text"])

        # tools/call 超时保留迟到结果，不应发送取消通知；取消只用于无补取通道的 RPC。
        cancel_lines = []
        if os.path.exists(self.cancel_log):
            with open(self.cancel_log, encoding="utf-8") as f:
                cancel_lines = [line for line in f if line.strip()]
        self.assertEqual(cancel_lines, [], cancel_lines)

    def test_tool_call_log_line_carries_queue_ticket(self):
        # 2026-12-04 审查 Q2：终答 tool_call 行必须带上排队 ticket。真实日志实测：
        # 最新日文件尾部 2000 行里 tool_call 无一条带 ticket，call_id 每连接自增会重号、
        # ticket 随进程重启复用，两者单独都不够当 join 键，GUI 因此把一次调用拆成多行。
        # 本测试跑一次真实 tools/call，再从临时日志目录断言 tool_call 与 queue_enqueue
        # 共享同一 ticket。
        self.assert_envelope(self.rpc(21, "initialize", timeout=8))
        self.shim.stdin.write(json.dumps({
            "jsonrpc": "2.0", "method": "notifications/initialized",
            "params": {}}) + "\n")
        self.shim.stdin.flush()
        msg = self.rpc(22, "tools/call", {"name": "mock_echo", "arguments": {}},
                       timeout=8)
        self.assert_envelope(msg)

        lines = []
        deadline = time.time() + 5
        while time.time() < deadline:
            lines = []
            for name in sorted(os.listdir(self.log_dir)):
                if not name.endswith(".log"):
                    continue
                with open(os.path.join(self.log_dir, name), encoding="utf-8") as f:
                    lines.extend(json.loads(x) for x in f if x.strip().startswith("{"))
            if any(r.get("event") == "tool_call" and r.get("ticket") for r in lines):
                break
            time.sleep(0.2)

        tc = [r for r in lines
              if r.get("event") == "tool_call" and r.get("tool") == "mock_echo"]
        self.assertTrue(tc, "日志里没有 mock_echo 的 tool_call 行")
        tks = {r.get("ticket") for r in tc if r.get("ticket")}
        self.assertTrue(tks, "tool_call 行未带 ticket，无法与排队事件对齐")
        enq = {r.get("ticket") for r in lines if r.get("event") == "queue_enqueue"}
        self.assertTrue(tks & enq, (sorted(tks), sorted(enq)))

    def test_cancel_rpc_uses_mcp_cancelled_notification(self):
        from server import Upstream

        class FakeProc:
            def poll(self):
                return None

        up = object.__new__(Upstream)
        up.proc = FakeProc()
        up.rpc_lock = threading.Lock()
        sent = []
        up._write = sent.append
        Upstream._cancel_rpc(up, 42, "timeout")
        self.assertEqual(sent[0]["method"], "notifications/cancelled")
        self.assertEqual(sent[0]["params"], {"requestId": 42, "reason": "timeout"})

    def test_active_client_status_tracks_initialize_and_disconnect(self):
        import socket as socket_mod

        direct = socket_mod.socket(socket_mod.AF_UNIX, socket_mod.SOCK_STREAM)
        direct.settimeout(5)
        direct.connect(self.sock)
        stream = direct.makefile("rw", encoding="utf-8", buffering=1)
        try:
            init = {"jsonrpc": "2.0", "id": 90, "method": "initialize",
                    "params": {"protocolVersion": "2025-06-18",
                                "clientInfo": {"name": "active-wire-client",
                                               "version": "7.8.9"}}}
            stream.write(json.dumps(init) + "\n")
            stream.flush()
            deadline = time.time() + 5
            init_response = None
            while time.time() < deadline:
                line = stream.readline()
                if not line:
                    break
                msg = json.loads(line)
                if msg.get("id") == 90:
                    init_response = msg
                    break
            self.assertIsNotNone(init_response)

            status = self.rpc(91, "admin/status", timeout=5)
            self.assert_envelope(status)
            rows = status["result"]["active_clients"]
            row = next(r for r in rows if r["client_name"] == "active-wire-client")
            self.assertEqual(row["client_version"], "7.8.9")
            self.assertEqual(row["transport"], "unix")
            self.assertIsInstance(row["peer_pid"], int)
            self.assertIn(row["identity_source"], ("clientInfo", "process"))
        finally:
            stream.close()
            direct.close()

        deadline = time.time() + 5
        gone = False
        while time.time() < deadline:
            status = self.rpc(92, "admin/status", timeout=5)
            if not any(r["client_name"] == "active-wire-client"
                       for r in status["result"]["active_clients"]):
                gone = True
                break
            time.sleep(0.2)
        self.assertTrue(gone, "disconnected client remained in active_clients")

    def test_idle_connection_registers_active_client(self):
        # 空闲 shim 不发任何请求也要出现在 active_clients，否则下游面板看不到
        # “已连接但未调用”的 IDE。
        import socket as socket_mod

        idle = socket_mod.socket(socket_mod.AF_UNIX, socket_mod.SOCK_STREAM)
        idle.settimeout(5)
        idle.connect(self.sock)
        try:
            deadline = time.time() + 5
            row = None
            while time.time() < deadline:
                status = self.rpc(93, "admin/status", timeout=5)
                row = next((r for r in status["result"]["active_clients"]
                            if r.get("peer_pid") == os.getpid()), None)
                if row:
                    break
                time.sleep(0.2)
            self.assertIsNotNone(row, "idle connection was not registered")
        finally:
            idle.close()

        deadline = time.time() + 5
        gone = False
        while time.time() < deadline:
            status = self.rpc(94, "admin/status", timeout=5)
            if not any(r.get("peer_pid") == os.getpid()
                       for r in status["result"]["active_clients"]):
                gone = True
                break
            time.sleep(0.2)
        self.assertTrue(gone, "closed idle connection stayed registered")

    def test_initialize_negotiates_supported_protocol_versions(self):
        # 2026-12-04 审查 A2：此前 initialize 原样回客户端声称的 protocolVersion，
        # 中枢对未知未来版本默认"全支持"导致行为漂移。协商规则改为：白名单内回显，
        # 白名单外（含 2099 这类未知版本）回最高支持版 2025-06-18，且不拒连。
        msg = self.rpc(21, "initialize", {
            "protocolVersion": "2099-01-01",
            "clientInfo": {"name": "future-client", "version": "0"}}, timeout=8)
        self.assert_envelope(msg)
        self.assertEqual(msg["result"]["protocolVersion"], "2025-06-18")
        msg2 = self.rpc(22, "initialize", {
            "protocolVersion": "2025-03-26",
            "clientInfo": {"name": "modern-client", "version": "0"}}, timeout=8)
        self.assert_envelope(msg2)
        self.assertEqual(msg2["result"]["protocolVersion"], "2025-03-26")
        # 缺失 protocolVersion 的旧客户端走兜底：回白名单最高版而非 2024-11-05。
        msg3 = self.rpc(23, "initialize", {
            "clientInfo": {"name": "legacy-client", "version": "0"}}, timeout=8)
        self.assert_envelope(msg3)
        self.assertEqual(msg3["result"]["protocolVersion"], "2025-06-18")

    def test_usage_instructions_and_resources(self):
        # 使用说明与契约必须能被 Agent 直接读到：initialize 带 instructions 与
        # resources 能力，resources/list 列出两项，resources/read 分别返回
        # Markdown 与 JSON；未知 uri 必须回 -32602 而不是静默成功。
        init = self.rpc(60, "initialize", {
            "protocolVersion": "2025-06-18",
            "clientInfo": {"name": "usage-client", "version": "1"}}, timeout=8)
        self.assert_envelope(init)
        self.assertIn("resources", init["result"]["capabilities"])
        self.assertTrue(init["result"].get("instructions"))

        lst = self.rpc(61, "resources/list", timeout=8)
        self.assert_envelope(lst)
        uris = [r["uri"] for r in lst["result"]["resources"]]
        self.assertIn("aio://usage", uris)
        self.assertIn("aio://schema", uris)

        guide = self.rpc(62, "resources/read", {"uri": "aio://usage"}, timeout=8)
        self.assert_envelope(guide)
        item = guide["result"]["contents"][0]
        self.assertEqual(item["mimeType"], "text/markdown")
        self.assertIn("AIO MCP", item["text"])

        schema = self.rpc(63, "resources/read", {"uri": "aio://schema"}, timeout=8)
        self.assert_envelope(schema)
        doc = json.loads(schema["result"]["contents"][0]["text"])
        self.assertEqual(doc["server"]["name"], "aio-mcp-server")
        self.assertEqual(doc["limits"]["global_max_concurrency"], 8)
        self.assertEqual({t["name"] for t in doc["native_tools"]},
                         {"aio_task_status", "aio_cancel",
                          "aio_queue_stats", "aio_task_result"})

        bad = self.rpc(64, "resources/read", {"uri": "aio://nope"}, timeout=8)
        self.assert_envelope(bad)
        self.assertEqual(bad["error"]["code"], -32602)

    def test_queue_enqueue_log_snapshot_has_no_contradiction(self):
        # 2026-12-04 审查 A1：queue_enqueue 行旧口径在 scheduler.submit 返回后才读
        # len(waiting)/job.position，调度线程此刻可能已把 job 取走 → 落盘出现
        # queue_len=0 却 position=1 的自相矛盾行。修复后字段取入队瞬间的持锁快照，
        # 空闲池的首个 job 必然 queue_len>=1（含自己）。
        import datetime as _dt
        self.assert_envelope(self.rpc(31, "initialize", timeout=8))
        msg = self.rpc(32, "tools/call", {"name": "mock_echo", "arguments": {}},
                       timeout=8)
        self.assert_envelope(msg)
        log_path = os.path.join(
            self.log_dir,
            "aio-mcp-%s.log" % _dt.date.today().strftime("%Y%m%d"))
        rows = []
        deadline = time.time() + 5
        while time.time() < deadline:
            if os.path.exists(log_path):
                with open(log_path, encoding="utf-8", errors="replace") as f:
                    rows = [json.loads(ln) for ln in f
                            if ln.strip().startswith("{")]
            if [r for r in rows if r.get("event") == "queue_enqueue"]:
                break
            time.sleep(0.1)
        enq = [r for r in rows if r.get("event") == "queue_enqueue"
               and r.get("tool") == "mock_echo"]
        self.assertTrue(enq, f"no queue_enqueue row in {log_path}")
        for r in enq:
            self.assertGreaterEqual(r.get("queue_len", 0), 1,
                                    "queue_len must be the enqueue-time snapshot")
            self.assertGreaterEqual(r.get("position", 0), 1)
            self.assertGreater(r.get("eta_sec", 0), 0)


class ConcurrencyRegressionTest(unittest.TestCase):
    class FakePool:
        """调度器单测用的伪池：够 _recompute_locked 与快照统计用，不起真服务。"""

        def __init__(self, name):
            self.name = name
            self.queue_mode = "fifo"
            self.max_concurrency = 1
            self.active_jobs = {}
            self.active = None
            self.waiting = []

        def quantile_for(self, native, q):
            return 1.0, False

    class FakeLimits:
        global_max = 4

        def upstream_limit(self, pool):
            return 1

        def tool_limit(self, tool, up_limit):
            return 1

    class FakeLogger:
        def emit(self, event, **fields):
            pass

        def log(self, msg):
            pass

    def _make_scheduler(self):
        import server
        pool_a = self.FakePool("a")
        pool_b = self.FakePool("b")
        sch = server.Scheduler(None, self.FakeLimits(), [pool_a, pool_b],
                               self.FakeLogger())
        return sch, pool_a, pool_b

    def _make_job(self, server, ticket, pool, name):
        job = server.Job(ticket, "upstream", f"{pool.name}_{name}", name, {}, None)
        job.pool = pool
        job.upstream = pool
        return job

    def test_queue_snapshot_fields_captured_at_submit(self):
        # 2026-12-04 审查 A1：入队快照必须在 Scheduler.submit 持 cv 期间生成——
        # 调度线程取走 job 后，事后再读 len(waiting)/position/eta 会漂移出矛盾日志。
        # 这里不起调度线程，用"先提交、再手动摘走"复现旧竞态的读取时序。
        import server
        sch, pool_a, pool_b = self._make_scheduler()
        j1 = self._make_job(server, 1, pool_a, "t1")
        j2 = self._make_job(server, 2, pool_a, "t2")
        j3 = self._make_job(server, 3, pool_b, "t3")
        sch.submit(j1, 1, 1)
        sch.submit(j2, 1, 1)
        sch.submit(j3, 1, 1)
        self.assertEqual(j1.queue_len_at_submit, 1)
        self.assertEqual(j2.queue_len_at_submit, 2)
        self.assertEqual(j2.position_at_submit, 2)
        # queue_len 只数同池的 waiting（含自己），不是全局 waiting：j3 在 b 池，
        # 全局 waiting 已有 3 个，b 池快照仍是 1。
        self.assertEqual(j3.queue_len_at_submit, 1)
        # 模拟调度线程把 j1、j2 取走（waiting 清空）后快照字段不随实时状态漂移。
        with sch.cv:
            for j in (j1, j2):
                sch.waiting.remove(j)
                sch.running[j.ticket] = j
                j.state = "running"
            sch._recompute_locked()
        self.assertEqual(j1.queue_len_at_submit, 1)
        self.assertEqual(j2.queue_len_at_submit, 2)
        self.assertEqual(j2.position_at_submit, 2)
        self.assertGreater(j2.eta_at_submit, 0)
        self.assertIsInstance(j2.estimated_at_submit, bool)

    def test_downstream_cancel_by_request_id_only_touches_queued(self):
        # 2026-12-04 审查 A3：下游 notifications/cancelled 方向此前被静默丢弃，
        # 排队 job 照占并发。cancel_by_request_id 只摘 waiting 中的命中项；
        # running 的不动（上游已在执行，强杀会让上游连接脏）返回 False。
        import server
        sch, pool, _ = self._make_scheduler()
        j1 = self._make_job(server, 1, pool, "slow")
        j2 = self._make_job(server, 2, pool, "queued")
        sch.submit(j1, 1, 1)
        sch.submit(j2, 1, 1)
        j1.request_id = "m1"
        j2.request_id = "m2"
        # 等价 _loop 的准入：j1 进入 running。
        with sch.cv:
            sch.waiting.remove(j1)
            sch.running[j1.ticket] = j1
            j1.state = "running"
            sch._recompute_locked()
        self.assertIs(sch.cancel_by_request_id("m2"), j2)
        self.assertTrue(j2.cancelled)
        self.assertEqual(j2.state, "cancelled")
        self.assertNotIn(j2, sch.waiting)
        self.assertTrue(j2.event.is_set(), "waiter must be released")
        # running 的 j1：不允许取消，状态与 running 表原样不动。
        self.assertIs(sch.cancel_by_request_id("m1"), False)
        self.assertEqual(j1.state, "running")
        self.assertIn(j1.ticket, sch.running)
        self.assertFalse(j1.cancelled)
        # 未知 id 与非法类型一律 False。
        self.assertIs(sch.cancel_by_request_id(999), False)
        self.assertIs(sch.cancel_by_request_id(None), False)

    def test_http_upstream_rpc_is_alive_states(self):
        # 2026-12-04 审查 A4：http 上游没有 proc，watchdog 此前对其形同虚设；
        # is_alive 给 watchdog 一个不依赖网络的存活判据：
        # stopping 为假 且（mode != sse 或 stream_thread 存活）且 ready 为真。
        import http_transport
        rpc = object.__new__(http_transport.HttpUpstreamRpc)
        rpc.stopping = False
        rpc.ready = True
        rpc.mode = "streamable-http"
        rpc.stream_thread = None
        self.assertTrue(rpc.is_alive(), "非 sse 模式不需要读流线程")
        rpc.mode = "sse"
        dead = threading.Thread(target=lambda: None)
        dead.start()
        dead.join()
        rpc.stream_thread = dead
        self.assertFalse(rpc.is_alive(), "sse 读流线程已退出必须判死")
        rpc.stream_thread = None
        self.assertFalse(rpc.is_alive(), "sse 读流线程缺失判死")
        rpc.stream_thread = dead
        rpc.ready = False
        self.assertFalse(rpc.is_alive(), "ready 已置假不得回升")
        rpc.ready = True
        stop = threading.Event()
        live = threading.Thread(target=stop.wait, daemon=True)
        live.start()
        try:
            rpc.stream_thread = live
            self.assertTrue(rpc.is_alive())
            rpc.stopping = True
            self.assertFalse(rpc.is_alive(), "停机流程中不报活，避免误重启")
        finally:
            rpc.stopping = False
            stop.set()
            live.join(timeout=2)

    def test_tool_upstream_ready_helper(self):
        # 2026-12-04 审查 A5：admin/tools 补 upstream_ready/owner，映射规则抽成
        # 模块级纯函数：native 恒就绪、process 看伪池、upstream 查表、未知按就绪。
        from server import tool_upstream_ready

        class FakeUp:
            def __init__(self, ready):
                self.ready = ready

        class FakeProc:
            def __init__(self, ready):
                self.ready = ready

        ups = {"web": FakeUp(True), "media": FakeUp(False)}
        proc_on = FakeProc(True)
        self.assertTrue(tool_upstream_ready("native", ups, proc_on))
        self.assertTrue(tool_upstream_ready("process", ups, proc_on))
        self.assertFalse(tool_upstream_ready("process", ups, FakeProc(False)))
        self.assertTrue(tool_upstream_ready("web", ups, proc_on))
        self.assertFalse(tool_upstream_ready("media", ups, proc_on))
        # 归属查不到（刚被摘掉的上游）时按就绪处理，不把管理面拖崩。
        self.assertTrue(tool_upstream_ready("ghost", ups, proc_on))

    def test_admin_tools_items_carry_owner_and_upstream_ready(self):
        # 2026-12-04 审查 A5：直接驱动 _admin("admin/tools") 的新增字段，
        # 用桩 self 避开起整套 AioServer；断言"只增不改"——原有键全部保留。
        import server

        class FakeUp:
            def __init__(self, name, ready):
                self.name = name
                self.ready = ready
                self.exposed_tools = [(f"{name}_x", {"description": "d"})]

        class Stub:
            def __init__(self):
                self.upstreams = [FakeUp("web", True), FakeUp("media", False)]
                self.disabled_tools = set()
                self.process_pool = type("P", (), {"ready": True})()

            def tools_list(self, ignore_switches=False):
                return [{"name": "native_tool", "description": "n"}]

            def resolve_tool_alias(self, raw):
                return raw, raw

            def tool_owner(self, name):
                if name == "native_tool":
                    return "native"
                for u in self.upstreams:
                    if name == f"{u.name}_x":
                        return u.name
                return None

            def _tool_limit_info(self, name):
                return {"effective": 1, "configured": None}

            # _admin 会先取审计主体；桩复用真实静态方法，避免口径漂移。
            @staticmethod
            def _admin_actor(conn_ctx):
                return server.AioServer._admin_actor(conn_ctx)

        res = server.AioServer._admin(Stub(), "admin/tools", {})
        groups = res["groups"]
        self.assertEqual(sorted(groups), ["media", "native", "web"])
        for owner, expected_ready in (("native", True), ("web", True),
                                      ("media", False)):
            item = groups[owner][0]
            for key in ("name", "description", "enabled", "effective_limit",
                        "configured_limit", "owner", "upstream_ready"):
                self.assertIn(key, item, f"admin/tools item missing {key}")
            self.assertEqual(item["owner"], owner)
            self.assertEqual(item["upstream_ready"], expected_ready)

    def test_rpc_response_arriving_at_timeout_is_not_lost(self):
        from unittest import mock
        import server

        class FakeProc:
            def poll(self):
                return None

        late_msg = {"jsonrpc": "2.0", "id": 101, "result": {"ok": True}}

        class RaceQueue:
            def get(self, timeout=None):
                raise queue.Empty

            def get_nowait(self):
                return late_msg

        up = object.__new__(server.Upstream)
        up.remote_rpc = None
        up.timeout = 0.01
        up.next_id = 100
        up.rpc_lock = threading.RLock()
        up.resp_lock = threading.Lock()
        up.responses = {}
        up.late_results = {}
        up.late_gen = {}
        up.proc = FakeProc()
        up._write = lambda obj: None

        with mock.patch.object(server.queue, "Queue", return_value=RaceQueue()):
            msg = up._rpc("initialize", {})
        self.assertEqual(msg, late_msg)

    def test_shim_failure_only_clears_old_connection_pending(self):
        import shim

        bridge = object.__new__(shim.Bridge)
        bridge.lock = threading.RLock()
        old_sock, new_sock = object(), object()
        bridge.pending = {1: old_sock, 2: new_sock}
        bridge.stdout_lock = threading.Lock()
        written = []
        bridge.write_stdout = lambda data: written.append(json.loads(data))

        bridge.fail_pending("server connection closed", old_sock)

        self.assertEqual(bridge.pending, {2: new_sock})
        self.assertEqual(len(written), 1)
        self.assertEqual(written[0]["id"], 1)
        self.assertEqual(written[0]["error"]["code"], -32000)


if __name__ == "__main__":
    unittest.main()
