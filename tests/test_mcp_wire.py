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


class ConcurrencyRegressionTest(unittest.TestCase):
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
