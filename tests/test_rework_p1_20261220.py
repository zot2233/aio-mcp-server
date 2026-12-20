# -*- coding: utf-8 -*-
"""第 2 轮 P1 返工回归护栏（2026-12-20）。

按 `loop-20261220/gate/第1轮验收结论.md` §6 的四条 P1：
- RW-01／C-08：ticket 不可枚举、TASKS 记 owner、跨归属拒绝并落 ticket_miss 审计；
- RW-02／C-09：POST+SSE 终答发完后必须关闭 Outbox，写线程不得泄漏；
- RW-03／C-13／K-04：admin 写方法仅 unix socket，HTTP 只有只读白名单；
- RW-04／C-17：clients.json 降级为人工参考清单（不实现读取器）。
每个用例只断言本条语义，不扩大契约，也不触碰 gui/ 动画实现。
"""
import json
import sys
import threading
import time
import unittest
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import http_transport  # noqa: E402
import server  # noqa: E402


class _Logger:
    def __init__(self):
        self.lines = []
        self.events = []

    def log(self, msg):
        self.lines.append(str(msg))

    def emit(self, event, **_kw):
        self.events.append(event)
        return len(self.events)


class _Limits:
    global_max = 4

    def upstream_limit(self, _up):
        return 1

    def tool_limit(self, _tool, _up_limit):
        return 1

    def group_for(self, _tool):
        return None


class _Sched:
    def reserve(self, _job):
        return None

    def submit(self, _job, _up, _tool, _group=None):
        return True


def _drop_ticket(tk):
    with server.TASKS_LOCK:
        server.TASKS.pop(tk, None)


def _bare_server():
    srv = object.__new__(server.AioServer)
    srv.logger = _Logger()
    return srv


# ---------------- RW-01／C-08：ticket 不可枚举 ----------------

class TicketRandomnessTest(unittest.TestCase):
    def test_1000_tickets_are_random_not_sequential(self):
        """原缺陷读数：first5=1..5、adjacent_diff1=999（可直接枚举）。"""
        tks = [server.new_ticket() for _ in range(1000)]
        self.assertEqual(len(set(tks)), 1000, "ticket 出现重复")
        self.assertTrue(all(0 < t < server.TICKET_MAX for t in tks),
                        "ticket 必须是 52 位正数")
        self.assertNotEqual(tks[:5], [1, 2, 3, 4, 5], "ticket 仍在从 1 递增")
        adjacent = [b - a for a, b in zip(tks, tks[1:])]
        self.assertEqual(adjacent.count(1), 0, "仍存在相邻差 1 的可枚举序列")

    def test_no_sequential_counter_left(self):
        src = (ROOT / "server.py").read_text(encoding="utf-8")
        self.assertNotIn("TICKET += 1", src)
        self.assertIn("secrets.randbelow(TICKET_MAX)", src)


class TicketOwnerRecordedTest(unittest.TestCase):
    def test_submit_records_owner_in_tasks(self):
        up = server.Upstream({"name": "u1", "prefix": "u1_"}, {}, _Logger())
        up.ready = True
        up.ever_ready = True
        up.queue_mode = "off"
        up.queue_priority = 3
        up.limits = _Limits()
        up.scheduler = _Sched()
        owner = {"uid": 501, "transport": "unix",
                 "connection_id": "c1", "session_id": None}
        job = up.submit("t", "t", {}, None, owner=owner)
        self.addCleanup(_drop_ticket, job.ticket)
        self.assertEqual(job.owner, owner)
        with server.TASKS_LOCK:
            self.assertIs(server.TASKS[job.ticket], job)


class TicketOwnershipTest(unittest.TestCase):
    """ticket 只对创建它的传输主体开放；跨归属命中记 ticket_miss。"""

    def _register(self, owner, state="done", result=None):
        job = server.Job(server.new_ticket(), "upstream", "t", "t", {}, None)
        job.owner = owner
        job.state = state
        job.result = result if result is not None else {
            "content": [{"type": "text", "text": "ok"}]}
        with server.TASKS_LOCK:
            server.TASKS[job.ticket] = job
        self.addCleanup(_drop_ticket, job.ticket)
        return job

    def _assert_denied(self, sent, srv):
        self.assertEqual(len(sent), 1)
        result = sent[0]["result"]
        self.assertTrue(result["isError"])
        self.assertEqual(result["structuredContent"]["state"], "forbidden")
        self.assertIn("已拒绝", result["content"][0]["text"])
        self.assertTrue(any("ticket_miss" in line and "owner_mismatch" in line
                            for line in srv.logger.lines),
                        "跨归属命中未落 ticket_miss 审计")

    def test_task_status_rejects_other_uid(self):
        srv = _bare_server()
        job = self._register({"uid": 501, "transport": "unix"})
        sent = []
        srv._task_status(sent.append, 1, {"ticket": job.ticket},
                         {"transport": "unix", "peer_uid": 502})
        self._assert_denied(sent, srv)

    def test_task_result_rejects_other_uid(self):
        srv = _bare_server()
        job = self._register({"uid": 501, "transport": "unix"})
        sent = []
        srv._task_result(sent.append, 1, {"ticket": job.ticket},
                         {"transport": "unix", "peer_uid": 502})
        self._assert_denied(sent, srv)

    def test_cancel_rejects_other_uid(self):
        srv = _bare_server()
        job = self._register({"uid": 501, "transport": "unix"}, state="queued")
        sent = []
        srv._cancel(sent.append, 1, {"ticket": job.ticket},
                    {"transport": "unix", "peer_uid": 502})
        self._assert_denied(sent, srv)

    def test_http_caller_cannot_read_unix_ticket(self):
        """HTTP 上下文没有 peer uid，不得读取 unix 连接创建的任务。"""
        srv = _bare_server()
        job = self._register({"uid": 501, "transport": "unix"})
        sent = []
        srv._task_status(sent.append, 1, {"ticket": job.ticket},
                         {"transport": "http", "connection_id": "http-h1"})
        self._assert_denied(sent, srv)

    def test_same_uid_still_reads(self):
        srv = _bare_server()
        job = self._register({"uid": 501, "transport": "unix"})
        sent = []
        srv._task_status(sent.append, 1, {"ticket": job.ticket},
                         {"transport": "unix", "peer_uid": 501})
        self.assertEqual(len(sent), 1)
        self.assertNotIn("isError", sent[0]["result"])
        self.assertFalse(any("ticket_miss" in line for line in srv.logger.lines))

    def test_missing_ticket_is_audited(self):
        srv = _bare_server()
        sent = []
        srv._task_result(sent.append, 1, {"ticket": 2 ** 51 + 7},
                         {"transport": "unix", "peer_uid": 501})
        self.assertTrue(sent[0]["result"]["isError"])
        self.assertEqual(sent[0]["result"]["structuredContent"]["state"], "missing")
        self.assertTrue(any("ticket_miss" in line and "not_found" in line
                            for line in srv.logger.lines),
                        "不存在的 ticket 未落 ticket_miss 审计")


# ---------------- RW-02／C-09：POST+SSE 写线程回落 ----------------

class _HttpHub:
    http_token_provider = None

    def __init__(self):
        self.logger = _Logger()
        self.sse_sessions = {}
        self.contexts = []

    def dispatch_sync(self, req, on_notification=None, conn_ctx=None):
        self.contexts.append(dict(conn_ctx or {}))
        return {"jsonrpc": "2.0", "id": req.get("id"),
                "result": {"content": [{"type": "text", "text": "ok"}]}}


def _post_sse(host, port, rid=1):
    body = json.dumps({
        "jsonrpc": "2.0", "id": rid, "method": "tools/call",
        "params": {"name": "mock", "arguments": {},
                   "_meta": {"progressToken": "p"}},
    }).encode()
    req = urllib.request.Request(
        f"http://{host}:{port}/mcp", data=body, method="POST",
        headers={"Content-Type": "application/json",
                 "Accept": "text/event-stream"})
    with urllib.request.urlopen(req, timeout=8) as resp:
        return resp.read()


def _post_sse_threads():
    return [t for t in threading.enumerate() if t.name == "outbox-post-sse"]


class PostSseThreadReclaimTest(unittest.TestCase):
    def test_outbox_close_stops_writer_thread(self):
        box = http_transport.Outbox(lambda _obj: None, name="unit-reclaim")
        self.addCleanup(box.close)
        self.assertTrue(box.put({"x": 1}, block=True))
        self.assertTrue(box.wait_empty(5.0))
        box.close()
        deadline = time.time() + 5
        while box._thread.is_alive() and time.time() < deadline:
            time.sleep(0.02)
        self.assertFalse(box._thread.is_alive(), "close() 后写线程仍在运行")

    def test_five_post_sse_requests_leave_no_writer_thread(self):
        """原缺陷读数：5 次请求后 outbox-post-sse 恒为 5 条，10s 不降。"""
        hub = _HttpHub()
        transport = http_transport.HttpTransport(hub, "127.0.0.1", 0, None)
        host, port = transport.start()
        try:
            for rid in range(1, 6):
                self.assertIn(b"result", _post_sse(host, port, rid))
            deadline = time.time() + 10
            while _post_sse_threads() and time.time() < deadline:
                time.sleep(0.05)
            self.assertEqual(_post_sse_threads(), [],
                             "POST+SSE 写线程未回落")
        finally:
            transport.stop()


# ---------------- RW-03／C-13、K-04：admin 写方法仅 unix ----------------

class AdminTransportGateTest(unittest.TestCase):
    HTTP_CTX = {"transport": "http", "connection_id": "http-h1"}

    def test_http_write_methods_are_denied(self):
        srv = _bare_server()
        for method in ("admin/set_queue", "admin/set_display_name",
                       "admin/set_enabled", "admin/set_tool_enabled",
                       "admin/set_tools_enabled", "admin/set_upstream_tools_enabled",
                       "admin/set_tool_limit", "admin/set_error_policy",
                       "admin/kill_switch", "admin/http_token_copy",
                       "admin/oauth_begin", "admin/oauth_revoke",
                       "admin/oauth_cancel"):
            with self.assertRaises(PermissionError, msg=method):
                srv._admin(method, {}, self.HTTP_CTX)
        self.assertTrue(any("admin_denied" in line for line in srv.logger.lines),
                        "HTTP 写方法被拒时未落审计")

    def test_http_readonly_whitelist_reachable(self):
        for method in ("admin/status", "admin/tools", "admin/logs",
                       "admin/info", "admin/oauth_status"):
            self.assertTrue(server.admin_transport_allowed(method, self.HTTP_CTX),
                            method)

    def test_whitelist_contains_no_write_method(self):
        for method in server.ADMIN_HTTP_READONLY:
            self.assertTrue(method.startswith("admin/"))
            self.assertNotIn("set_", method, f"写方法混入 HTTP 只读白名单：{method}")
            self.assertNotIn(method, ("admin/kill_switch", "admin/http_token_copy",
                                      "admin/oauth_begin", "admin/oauth_revoke",
                                      "admin/oauth_cancel"))

    def test_unix_and_internal_contexts_pass(self):
        self.assertTrue(server.admin_transport_allowed(
            "admin/set_enabled", {"transport": "unix", "peer_uid": 501}))
        self.assertTrue(server.admin_transport_allowed("admin/set_enabled", None))

    def test_dispatch_over_http_returns_jsonrpc_error(self):
        srv = _bare_server()
        out = []
        srv.process_message(
            {"jsonrpc": "2.0", "id": 9, "method": "admin/set_enabled",
             "params": {"upstream": "u1", "enabled": True}},
            out.append, {"transport": "http", "connection_id": "http-h1"})
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["id"], 9)
        self.assertEqual(out[0]["error"]["code"], -32000)
        self.assertIn("unix socket", out[0]["error"]["message"])


# ---------------- RW-04／C-17：clients.json 仅作人工参考 ----------------

class ClientsJsonReferenceOnlyTest(unittest.TestCase):
    def test_readme_drops_it_from_shipped_configuration(self):
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        self.assertNotIn("`clients.json` → each client's `path`", readme)
        self.assertIn("not read by any code", readme)

    def test_file_kept_but_has_no_consumer(self):
        self.assertTrue((ROOT / "clients.json").is_file(), "clients.json 不得删除")
        candidates = list(ROOT.glob("*.py"))
        for pattern in ("*.py", "*.swift", "*.sh"):
            candidates += list((ROOT / "gui").rglob(pattern))
            candidates += list((ROOT / "scripts").rglob(pattern))
        self.assertFalse([str(p) for p in candidates if p.is_file()
                          and "clients.json" in p.read_text(
                              encoding="utf-8", errors="ignore")],
                         "仍有代码引用 clients.json")


if __name__ == "__main__":
    unittest.main()
