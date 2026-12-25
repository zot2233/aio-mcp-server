# -*- coding: utf-8 -*-
"""2026-12-25 删除 MCP 修复回归：admin/remove_upstream（A+B）。

覆盖：
- 中枢 admin/remove_upstream：按 raw_name / 对外名（连字符→下划线）定位；停上游并结清排队
  （UPSTREAM_DISABLED）；从 self.cfg["upstreams"] 与 self.upstreams 移除；save_config 落盘；
  重建 exposed tools/tool_manifest；notify_tools_changed 广播；
- 删除前备份（配置同目录、0600、等于删前字节）；备份失败中止删除；
- 后续任意 save_config 整包回写不会复活已删条目；
- 真实 socket 集成：临时 config 副本上删一条，admin/status 与 tools/list 不再返回它，
  第二次删除返回错误且服务仍可用；
- GUI 静态契约：performDelete 调 admin/remove_upstream 传 raw_name ?? name、失败 alert、
  confirm alert 用 presenting 传值、deleteEntry 兼容 raw/exposed 双口径。
"""
import json
import os
import pathlib
import select
import socket
import subprocess
import sys
import tempfile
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


class RemoveUpstreamUnitTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-remove-up-")
        cfg = {
            "http": {"enabled": False},
            "settings": {"wait_limit_sec": 2, "process_tools_enabled": False,
                         "log_dir": os.path.join(self.tmp.name, "logs"),
                         "restart_backoff_sec": 60},
            "upstreams": [
                {"name": "tencent-docs", "prefix": "tencent-docs_",
                 "command": sys.executable, "args": ["-c", "pass"], "enabled": True},
                {"name": "keep-me", "prefix": "keep-me_",
                 "command": sys.executable, "args": ["-c", "pass"], "enabled": False},
            ],
        }
        self.cfg_path = os.path.join(self.tmp.name, "upstreams.json")
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)
        with open(self.cfg_path, "rb") as f:
            self.original_bytes = f.read()
        self.srv = server.AioServer(
            self.cfg_path, os.path.join(self.tmp.name, "process_tools.json"),
            os.path.join(self.tmp.name, "server.sock"))
        # 不真的拉起进程；模拟目标上游已就绪并暴露工具。
        for up in self.srv.upstreams:
            up.start_once = lambda: False
            up.retry_async = lambda _why=None: None
        self.target = next(u for u in self.srv.upstreams
                           if u.raw_name == "tencent-docs")
        self.target.ready = True
        self.target.ever_ready = True
        self.target.tools = [{"name": "echo", "description": "echo",
                              "inputSchema": {"type": "object", "properties": {}}}]
        self.srv._rebuild_exposed_tools()

    def tearDown(self):
        self.srv.scheduler.stop()
        self.tmp.cleanup()

    def test_remove_by_exposed_name_stops_backs_up_and_persists(self):
        sent = []
        self.srv.register_client_sender("conn-1", sent.append)
        stop_calls = []
        real_stop = self.target.stop

        def spy_stop(reason="UPSTREAM_DOWN"):
            stop_calls.append(reason)
            return real_stop(reason)

        self.target.stop = spy_stop
        resp = self.srv._admin("admin/remove_upstream",
                               {"upstream": "tencent_docs"}, None)

        self.assertTrue(resp["removed"])
        self.assertEqual(resp["upstream"], "tencent_docs")
        self.assertEqual(resp["raw_name"], "tencent-docs")
        self.assertEqual(resp["remaining"], 1)
        self.assertTrue(resp["config_removed"])
        self.assertNotEqual(resp.get("persisted"), False)
        # 停用并结清（UPSTREAM_DISABLED）语义。
        self.assertEqual(stop_calls, ["UPSTREAM_DISABLED"])
        self.assertFalse(self.target.enabled)
        self.assertFalse(self.target.ready)
        # 内存与落盘都不再有该条目，另一条保留。
        self.assertNotIn(self.target, self.srv.upstreams)
        self.assertEqual([u.raw_name for u in self.srv.upstreams], ["keep-me"])
        with open(self.cfg_path, encoding="utf-8") as f:
            disk = json.load(f)
        self.assertEqual([s["name"] for s in disk["upstreams"]], ["keep-me"])
        self.assertEqual([s["name"] for s in self.srv.cfg["upstreams"]], ["keep-me"])
        # 删前备份：同目录、0600、内容等于删前文件字节。
        self.assertTrue(os.path.isfile(resp["backup"]))
        self.assertTrue(resp["backup"].startswith(self.cfg_path + ".bak-"))
        self.assertEqual(os.stat(resp["backup"]).st_mode & 0o777, 0o600)
        with open(resp["backup"], "rb") as f:
            self.assertEqual(f.read(), self.original_bytes)
        # 调度池与管理面状态同步。
        self.assertNotIn(self.target, self.srv.scheduler.pools)
        status = self.srv._admin("admin/status", {}, None)
        self.assertEqual([u["raw_name"] for u in status["upstreams"]], ["keep-me"])
        self.assertNotIn("tencent_docs_echo", [t["name"] for t in self.srv.tools_list()])
        # 通知下游工具清单已变，且公开方法后来再调不再重复广播。
        self.assertIn({"jsonrpc": "2.0",
                       "method": "notifications/tools/list_changed"}, sent)
        # 重复删除报错。
        with self.assertRaises(ValueError):
            self.srv._admin("admin/remove_upstream", {"upstream": "tencent_docs"}, None)

    def test_remove_accepts_raw_name_and_save_config_does_not_resurrect(self):
        resp = self.srv._admin("admin/remove_upstream",
                               {"upstream": "tencent-docs"}, None)
        self.assertTrue(resp["removed"])
        self.assertEqual(resp["raw_name"], "tencent-docs")
        # 其他写操作触发 save_config 整包回写：已删条目不得复活。
        self.srv._admin("admin/set_error_policy",
                        {"consecutive_failure_threshold": 5}, None)
        self.srv._admin("admin/set_display_name",
                        {"upstream": "keep_me", "display_name": "保留项"}, None)
        with open(self.cfg_path, encoding="utf-8") as f:
            disk = json.load(f)
        self.assertEqual([s["name"] for s in disk["upstreams"]], ["keep-me"])
        self.assertEqual(disk["upstreams"][0]["display_name"], "保留项")

    def test_backup_failure_aborts_without_touching_config(self):
        with mock.patch.object(self.srv, "_backup_config_file",
                               side_effect=ValueError("config backup failed: boom")):
            with self.assertRaises(ValueError):
                self.srv._admin("admin/remove_upstream",
                                {"upstream": "tencent-docs"}, None)
        self.assertIn(self.target, self.srv.upstreams)
        self.assertTrue(self.target.enabled)
        with open(self.cfg_path, "rb") as f:
            self.assertEqual(f.read(), self.original_bytes)

    def test_param_validation_and_unknown_upstream(self):
        for params in ({}, {"upstream": ""}, {"upstream": "   "}):
            with self.assertRaises(ValueError):
                self.srv._admin("admin/remove_upstream", params, None)
        with self.assertRaises(ValueError):
            self.srv._admin("admin/remove_upstream", {"upstream": "nope"}, None)
        self.assertEqual([u.raw_name for u in self.srv.upstreams],
                         ["tencent-docs", "keep-me"])


class RemoveUpstreamSocketTest(unittest.TestCase):
    """真实 socket 集成：临时 config 副本，不触碰真实配置/中枢。"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="aio-remove-e2e-")
        d = self.tmp.name
        mock = os.path.join(d, "mock.py")
        with open(mock, "w", encoding="utf-8") as f:
            f.write(MOCK_UPSTREAM)
        self.sock_path = os.path.join(d, "server.sock")
        self.cfg_path = os.path.join(d, "upstreams.json")
        self.log_dir = os.path.join(d, "logs")
        cfg = {
            "http": {"enabled": False},
            "settings": {"wait_limit_sec": 4, "process_tools_enabled": False,
                         "start_timeout_sec": 3, "restart_backoff_sec": 0.2,
                         "log_dir": self.log_dir},
            "upstreams": [
                {"name": "mock-docs", "prefix": "mock-docs_",
                 "command": sys.executable, "args": [mock], "enabled": True,
                 "queue": {"mode": "fifo", "max_concurrency": 1,
                           "timeout_sec": 4, "priority": 10}},
                {"name": "keep-me", "prefix": "keep-me_",
                 "command": sys.executable, "args": [mock], "enabled": False},
            ],
        }
        with open(self.cfg_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f)
        self.proc = subprocess.Popen(
            [sys.executable, SERVER, "--config", self.cfg_path,
             "--socket", self.sock_path, "--log-dir", self.log_dir],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        deadline = time.time() + 15
        while time.time() < deadline and not os.path.exists(self.sock_path):
            if self.proc.poll() is not None:
                err = self.proc.stderr.read() if self.proc.stderr else ""
                self.fail(f"server exited early: {err}")
            time.sleep(0.1)
        self.assertTrue(os.path.exists(self.sock_path), "server socket not created")
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(5)
        self.sock.connect(self.sock_path)
        self.stream = self.sock.makefile("rw", encoding="utf-8", buffering=1)

    def tearDown(self):
        try:
            self.stream.close()
        except Exception:
            pass
        try:
            self.sock.close()
        except Exception:
            pass
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        if self.proc.stderr:
            self.proc.stderr.close()
        self.tmp.cleanup()

    def rpc(self, rid, method, params=None, timeout=8):
        msg = {"jsonrpc": "2.0", "id": rid, "method": method}
        if params is not None:
            msg["params"] = params
        self.stream.write(json.dumps(msg) + "\n")
        self.stream.flush()
        got = _read_until(self.sock, self.stream,
                          lambda m, r=rid: m.get("id") == r, timeout)
        self.assertIsNotNone(got, f"rpc timeout id={rid} method={method}")
        return got

    def test_remove_upstream_end_to_end_with_temp_config(self):
        init = self.rpc(1, "initialize", {
            "protocolVersion": "2025-06-18",
            "clientInfo": {"name": "remove-e2e", "version": "1"}}, timeout=8)
        self.assertIn("result", init)

        deadline = time.time() + 15
        names = set()
        rid = 10
        while time.time() < deadline:
            tl = self.rpc(rid, "tools/list", {}, timeout=8)
            rid += 1
            names = {t["name"] for t in tl["result"]["tools"]}
            if "mock_docs_echo" in names:
                break
            time.sleep(0.2)
        self.assertIn("mock_docs_echo", names,
                      f"mock upstream not ready: {sorted(names)}")

        status = self.rpc(rid, "admin/status", {}, timeout=8)
        rid += 1
        rows = {u["name"]: u for u in status["result"]["upstreams"]}
        self.assertEqual(rows["mock_docs"]["raw_name"], "mock-docs")

        with open(self.cfg_path, "rb") as f:
            before = f.read()
        removed = self.rpc(rid, "admin/remove_upstream",
                           {"upstream": "mock_docs"}, timeout=10)
        rid += 1
        self.assertNotIn("error", removed, f"remove failed: {removed}")
        res = removed["result"]
        self.assertTrue(res["removed"])
        self.assertEqual(res["raw_name"], "mock-docs")
        self.assertEqual(res["remaining"], 1)
        self.assertNotEqual(res.get("persisted"), False)
        self.assertTrue(os.path.isfile(res["backup"]))
        with open(res["backup"], "rb") as f:
            self.assertEqual(f.read(), before)

        status2 = self.rpc(rid, "admin/status", {}, timeout=8)
        rid += 1
        rows2 = {u["name"]: u for u in status2["result"]["upstreams"]}
        self.assertNotIn("mock_docs", rows2)
        self.assertIn("keep_me", rows2)

        tl2 = self.rpc(rid, "tools/list", {}, timeout=8)
        rid += 1
        names2 = {t["name"] for t in tl2["result"]["tools"]}
        self.assertNotIn("mock_docs_echo", names2)
        self.assertNotIn("mock_docs_slow", names2)

        # 其它管理写操作落盘后不会复活已删条目。
        r = self.rpc(rid, "admin/set_error_policy",
                     {"consecutive_failure_threshold": 4}, timeout=8)
        rid += 1
        self.assertIn("result", r)
        with open(self.cfg_path, encoding="utf-8") as f:
            disk = json.load(f)
        self.assertEqual([s["name"] for s in disk["upstreams"]], ["keep-me"])

        # 重复删除走 JSON-RPC error，服务仍可响应。
        again = self.rpc(rid, "admin/remove_upstream",
                         {"upstream": "mock_docs"}, timeout=8)
        rid += 1
        self.assertIn("error", again)
        self.assertIn("unknown upstream", again["error"]["message"])
        ping = self.rpc(rid, "ping", None, timeout=5)
        self.assertIn("result", ping)

        logs = ""
        for fn in os.listdir(self.log_dir):
            p = os.path.join(self.log_dir, fn)
            if os.path.isfile(p):
                with open(p, encoding="utf-8", errors="replace") as f:
                    logs += f.read()
        self.assertIn("admin remove_upstream", logs)
        self.assertIn("tools/list_changed", logs)


class GuiDeleteContractTest(unittest.TestCase):
    """对 GUI 源码做静态契约断言（Swift 行为由构建与人工/KimiCU 验收覆盖）。"""

    SRC = (ROOT / "gui" / "AIOMCPManager.swift").read_text(encoding="utf-8")
    L10N = (ROOT / "gui" / "L10n.swift").read_text(encoding="utf-8")

    def test_perform_delete_uses_rpc_raw_name_and_refresh(self):
        i = self.SRC.find("private func performDelete(_ up: UpstreamInfo)")
        self.assertGreater(i, 0, "performDelete 未改为接收条目值")
        j = self.SRC.find("private func sidebarUpstreamRow", i)
        self.assertGreater(j, i)
        block = self.SRC[i:j]
        self.assertIn('client.call("admin/remove_upstream"', block)
        self.assertIn("let target = up.raw_name ?? up.name", block)
        self.assertIn("refresh()", block)
        self.assertNotIn("UpstreamConfigStore.deleteEntry", block)
        self.assertNotIn("removedNames", self.SRC)
        self.assertNotIn("guard let up = pendingDelete", self.SRC)

    def test_alerts_present_value_and_show_failure(self):
        self.assertIn("presenting: pendingDelete", self.SRC)
        self.assertIn('T("delete.failed_title")', self.SRC)
        self.assertIn("deleteError", self.SRC)
        self.assertIn("admin/remove_upstream", self.SRC)

    def test_delete_entry_matches_raw_and_exposed_names(self):
        self.assertIn("static func exposedName(_ raw: String) -> String", self.SRC)
        self.assertIn('raw.replacingOccurrences(of: "-", with: "_")', self.SRC)
        i = self.SRC.find("static func deleteEntry(name: String)")
        self.assertGreater(i, 0)
        j = self.SRC.find("enum Motion", i)
        self.assertGreater(j, i)
        block = self.SRC[i:j]
        self.assertIn("let wanted = exposedName(name)", block)
        self.assertIn("exposedName(raw) != wanted", block)

    def test_l10n_failure_title_in_both_languages(self):
        self.assertEqual(self.L10N.count('"delete.failed_title"'), 2)
        self.assertIn("立即停用", self.L10N)
        self.assertIn("immediately disables", self.L10N)


if __name__ == "__main__":
    unittest.main()
