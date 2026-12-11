#!/usr/bin/env python3
"""Regression tests for the persisted tool manifest (2026-12-11 incident).

Incident: the hub restarts, then starts its upstreams serially (~70 s for the
production set). During that window `tools/list` only contained upstreams that
had already become ready (`tools_list` filters on `ever_ready`). A downstream
IDE that re-listed tools inside the window permanently lost the missing tools;
the next call died as `unknown tool "mcp__aio-mcp__kimi_cu_js"` and the KimiCU
chain stayed broken until the session was recreated.

Fix under test: the hub persists every discovered tool to
`<config dir>/tool_manifest.json` and serves those entries (with
`_meta.upstream_ready=false`) for upstreams that have not become ready yet in
this process. Calls to such tools must answer UPSTREAM_NOT_READY with
retryable=true instead of UNKNOWN_TOOL.

These tests use a temporary socket, log dir, temp config dir and mock stdio
upstreams; they never touch the production socket or service.
"""
import json
import os
import pathlib
import select
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
SERVER = os.environ.get("AIO_SERVER_PATH", str(ROOT / "server.py"))
SHIM = os.environ.get("AIO_SHIM_PATH", str(ROOT / "shim.py"))

# {sleep} 秒后才回 initialize，用来制造“上游尚未就绪”的重启窗口。
MOCK_UPSTREAM = r'''#!/usr/bin/env python3
import json
import sys
import time

TOOL = "{tool}"
DESC = "{desc}"
SLEEP = {sleep}

def send(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()

def handle(msg):
    if "id" not in msg:
        return
    rid = msg["id"]
    method = msg.get("method")
    if method == "initialize":
        if SLEEP:
            time.sleep(SLEEP)
        send({{"jsonrpc": "2.0", "id": rid, "result": {{
            "protocolVersion": "2024-11-05",
            "capabilities": {{"tools": {{}}}},
            "serverInfo": {{"name": "mock-upstream", "version": "0"}}}}}})
    elif method == "tools/list":
        send({{"jsonrpc": "2.0", "id": rid, "result": {{"tools": [
            {{"name": TOOL, "description": DESC,
             "inputSchema": {{"type": "object", "properties": {{}}}}}}]}}}})
    elif method == "tools/call":
        send({{"jsonrpc": "2.0", "id": rid, "result": {{
            "content": [{{"type": "text", "text": "ok-" + TOOL}}],
            "isError": False}}}})
    else:
        send({{"jsonrpc": "2.0", "id": rid,
              "error": {{"code": -32601, "message": "unknown method"}}}})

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
        time.sleep(0.02)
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


class ToolManifestTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-manifest-test-")
        d = self.tmp.name
        self.dir = d
        self.sock = os.path.join(d, "server.sock")
        self.log_dir = os.path.join(d, "logs")
        self.manifest_path = os.path.join(d, "tool_manifest.json")

        def write_mock(name, tool, desc, sleep):
            path = os.path.join(d, name)
            with open(path, "w", encoding="utf-8") as f:
                f.write(MOCK_UPSTREAM.format(tool=tool, desc=desc, sleep=sleep))
            return path

        fast_mock = write_mock("fast_upstream.py", "echo", "fast echo", 0)
        slow_mock = write_mock("slow_upstream.py", "echo", "slow echo real", 2.5)

        # 重启前落盘的清单：slow 上游的 slow_echo 必须能在窗口期被列出。
        with open(self.manifest_path, "w", encoding="utf-8") as f:
            json.dump({
                "version": 1,
                "upstreams": {
                    "slow": {"tools": [{
                        "name": "slow_echo",
                        "description": "slow echo from manifest",
                        "inputSchema": {"type": "object", "properties": {
                            "x": {"type": "string"}}},
                    }]},
                },
            }, f)

        cfg = {
            "http": {"enabled": False},
            "settings": {
                "wait_limit_sec": 5,
                "process_tools_enabled": False,
                "start_timeout_sec": 10,
                "restart_backoff_sec": 0.2,
                "log_dir": self.log_dir,
            },
            "upstreams": [
                {"name": "fast", "prefix": "fast_", "command": sys.executable,
                 "args": [fast_mock], "timeout_sec": 5, "enabled": True,
                 "queue": {"mode": "fifo", "max_concurrency": 1,
                           "timeout_sec": 5, "priority": 10}},
                {"name": "slow", "prefix": "slow_", "command": sys.executable,
                 "args": [slow_mock], "timeout_sec": 5, "enabled": True,
                 "queue": {"mode": "fifo", "max_concurrency": 1,
                           "timeout_sec": 5, "priority": 10}},
            ],
        }
        self.cfg_path = os.path.join(d, "upstreams.json")
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)

        self.server = subprocess.Popen(
            [sys.executable, SERVER, "--config", self.cfg_path,
             "--socket", self.sock, "--log-dir", self.log_dir],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        self.assertTrue(wait_for(self.sock), "server socket did not appear")

        shim_env = os.environ.copy()
        shim_env["AIO_MCP_SOCK"] = self.sock
        self.shim = subprocess.Popen(
            [sys.executable, SHIM], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, bufsize=1, env=shim_env)
        self._next_id = 0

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

    def rpc(self, method, params=None, timeout=10):
        self._next_id += 1
        req = {"jsonrpc": "2.0", "id": self._next_id, "method": method,
               "params": params or {}}
        self.shim.stdin.write(json.dumps(req, ensure_ascii=False) + "\n")
        self.shim.stdin.flush()
        return read_until_id(self.shim, self._next_id, timeout)

    def initialize(self):
        msg = self.rpc("initialize", timeout=10)
        self.assertIsNotNone(msg, "no initialize response")
        self.shim.stdin.write(json.dumps({
            "jsonrpc": "2.0", "method": "notifications/initialized",
            "params": {}}) + "\n")
        self.shim.stdin.flush()
        return msg

    @staticmethod
    def tool_by_name(msg, name):
        for t in (msg.get("result") or {}).get("tools") or []:
            if t.get("name") == name:
                return t
        return None

    def test_manifest_tools_visible_during_startup_window(self):
        """重启窗口期：未就绪上游的工具照样出现在 tools/list。"""
        self.initialize()
        msg = self.rpc("tools/list", timeout=10)
        self.assertIsNotNone(msg, "no tools/list response")
        self.assertNotIn("error", msg)

        slow = self.tool_by_name(msg, "slow_echo")
        self.assertIsNotNone(
            slow, "manifest tool slow_echo missing during startup window: %s"
                  % [t.get("name") for t in msg["result"].get("tools", [])])
        self.assertEqual((slow.get("_meta") or {}).get("upstream_ready"), False,
                         "manifest tool must be flagged upstream_ready=false")
        self.assertEqual(slow.get("description"), "slow echo from manifest")

        # 已就绪的上游用真实清单，不带 _meta。
        fast = self.tool_by_name(msg, "fast_echo")
        self.assertIsNotNone(fast, "fast upstream tool missing")
        self.assertNotIn("_meta", fast)

    def test_call_to_manifest_tool_is_retryable_not_unknown(self):
        """窗口期调用清单工具：UPSTREAM_NOT_READY（可重试），不是 UNKNOWN_TOOL。"""
        self.initialize()
        msg = self.rpc("tools/call", {"name": "slow_echo", "arguments": {}},
                       timeout=10)
        self.assertIsNotNone(msg, "no tools/call response")
        result = msg.get("result") or {}
        err = (result.get("structuredContent") or {}).get("error") or {}
        self.assertEqual(err.get("code"), "UPSTREAM_NOT_READY",
                         "expected UPSTREAM_NOT_READY, got %r" % (err or msg))
        self.assertTrue(result.get("isError"))
        self.assertTrue(err.get("retryable"), "UPSTREAM_NOT_READY must be retryable")

    def test_manifest_replaced_by_real_tools_after_ready(self):
        """上游就绪后：清单让位真实发现，且快照文件被刷新。"""
        self.initialize()
        end = time.time() + 20
        slow = None
        while time.time() < end:
            msg = self.rpc("tools/list", timeout=10)
            slow = self.tool_by_name(msg or {}, "slow_echo")
            if slow is not None and "_meta" not in slow:
                break
            time.sleep(0.2)
        self.assertIsNotNone(slow, "slow_echo vanished after upstream ready")
        self.assertNotIn("_meta", slow, "ready upstream tool must not be flagged")
        self.assertEqual(slow.get("description"), "slow echo real",
                         "manifest description must be replaced by real discovery")

        # 快照文件应已刷新为真实清单（两次就绪回调都会落盘）。
        end = time.time() + 10
        payload = None
        while time.time() < end:
            try:
                with open(self.manifest_path, encoding="utf-8") as f:
                    payload = json.load(f)
            except Exception:
                payload = None
            if payload:
                slow_tools = ((payload.get("upstreams") or {}).get("slow") or {}).get("tools") or []
                if slow_tools and slow_tools[0].get("description") == "slow echo real":
                    break
            time.sleep(0.2)
        self.assertIsNotNone(payload, "tool_manifest.json missing after ready")
        names = {t.get("name") for t in
                 ((payload["upstreams"].get("fast") or {}).get("tools") or [])}
        self.assertIn("fast_echo", names, "manifest must contain ready upstream tools")
        slow_tools = ((payload["upstreams"].get("slow") or {}).get("tools") or [])
        self.assertEqual(slow_tools[0].get("description"), "slow echo real")


if __name__ == "__main__":
    unittest.main()
