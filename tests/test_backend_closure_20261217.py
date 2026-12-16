# -*- coding: utf-8 -*-
"""2026-12-17 后端收口回归：F2/F7 + HTTP/SSE 面 F1/F3。

本文件只覆盖本轮新增语义：
- F2  Scheduler.finish 记账异常/ pool 缺失时仍必须结清 event；
- F7  HTTP Bearer token provider 按 TTL 缓存，不再每请求 fork keychain CLI；
- F1  HTTP 面连接级准入（Unix 面已有连接上限）；
- F1  HTTP 面带 Mcp-Session-Id 的在途调用共享槽位；
- F3  HTTP/SSE 会话登记为服务端推送通道，能收到 tools/list_changed。
"""
import json
import pathlib
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

import http_transport  # noqa: E402
import server  # noqa: E402


class _Logger:
    def log(self, _msg):
        pass

    def emit(self, _event, **_kw):
        return 0


class _Limits:
    global_max = 4

    def upstream_limit(self, _up):
        return 1

    def tool_limit(self, _tool, _up_limit):
        return 1


class _Pool:
    name = "pool-a"


# ---------------- F2：finish 防御性收口 ----------------

class SchedulerFinishTest(unittest.TestCase):
    def _sched(self):
        return server.Scheduler(None, _Limits(), [], _Logger())

    def test_finish_with_pool_none_sets_event(self):
        sched = self._sched()
        job = server.Job(1, "upstream", "t", "t", {}, None)
        job.pool = None
        job.event.clear()

        sched.finish(job)  # 修复前这里抛 AttributeError，event 永不 set

        self.assertTrue(job.event.is_set())
        self.assertIsNotNone(job.finished_at)

    def test_finish_swallows_bookkeeping_error(self):
        sched = self._sched()
        sched._recompute_locked = mock.Mock(side_effect=RuntimeError("boom"))
        job = server.Job(2, "upstream", "t", "t", {}, None)
        job.pool = _Pool()
        job.event.clear()

        sched.finish(job)

        self.assertTrue(job.event.is_set())
        self.assertIsNotNone(job.finished_at)


# ---------------- F7：HTTP token provider 缓存 ----------------

class HttpTokenCacheTest(unittest.TestCase):
    def _srv(self, ttl):
        srv = object.__new__(server.AioServer)
        srv.cfg = {"http": {"token_ref": "env:FAKE_HTTP_TOKEN"}}
        srv.settings = {"http_token_cache_sec": ttl}
        srv.cred_store = mock.Mock()
        srv.cred_store.resolve.return_value = "redacted-test-token"
        return srv

    def test_repeated_calls_hit_keychain_once(self):
        srv = self._srv(60)
        provider = srv._make_http_token_provider()

        self.assertEqual(provider(), "redacted-test-token")
        self.assertEqual(provider(), "redacted-test-token")
        self.assertEqual(provider(), "redacted-test-token")
        self.assertEqual(srv.cred_store.resolve.call_count, 1)

    def test_zero_ttl_disables_cache(self):
        srv = self._srv(0)
        provider = srv._make_http_token_provider()

        provider()
        provider()
        self.assertEqual(srv.cred_store.resolve.call_count, 2)


# ---------------- HTTP 面共享假 hub ----------------

class _Hub:
    def __init__(self, max_http_concurrency=128, max_inflight_calls=2):
        self.settings = {"max_http_concurrency": max_http_concurrency}
        self.max_inflight_calls = max_inflight_calls
        self.http_token_provider = None
        self.http_stopping = False
        self.sse_sessions = {}
        self.logger = _Logger()
        self.wait_limit = 1
        self.active_clients = {}
        self.active_clients_lock = threading.RLock()
        self.senders = {}
        self.senders_lock = threading.Lock()
        self.contexts = []
        self.block_dispatch = False
        self.dispatch_started = threading.Event()
        self.dispatch_release = threading.Event()

    def register_client_sender(self, cid, send):
        with self.senders_lock:
            self.senders[cid] = send

    def unregister_client_sender(self, cid):
        with self.senders_lock:
            self.senders.pop(cid, None)

    def _unregister_active_client(self, _ctx):
        pass

    def _client_app_name(self, _pid):
        return None

    def dispatch_sync(self, req, on_notification=None, conn_ctx=None):
        self.contexts.append(dict(conn_ctx or {}))
        if self.block_dispatch:
            self.dispatch_started.set()
            self.dispatch_release.wait(5)
        return {"jsonrpc": "2.0", "id": req.get("id"), "result": {}}


def _post(host, port, payload, session=None, timeout=8):
    headers = {"Content-Type": "application/json"}
    if session:
        headers["Mcp-Session-Id"] = session
    req = urllib.request.Request(
        f"http://{host}:{port}/mcp",
        data=json.dumps(payload).encode(),
        headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode() or "{}"
            return resp.status, json.loads(raw)
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        try:
            body = json.loads(raw)
        except Exception:
            body = raw
        return e.code, body


class HttpAdmissionTest(unittest.TestCase):
    def test_connection_limit_rejects_extra(self):
        hub = _Hub(max_http_concurrency=1)
        hub.block_dispatch = True
        transport = http_transport.HttpTransport(hub, "127.0.0.1", 0, lambda: None)
        host, port = transport.start()
        first_result = {}

        def first():
            first_result["v"] = _post(
                host, port, {"jsonrpc": "2.0", "id": 1, "method": "ping"})

        try:
            th = threading.Thread(target=first)
            th.start()
            self.assertTrue(hub.dispatch_started.wait(5), "第一条请求未进入处理")

            code, body = _post(host, port,
                               {"jsonrpc": "2.0", "id": 2, "method": "ping"})
            self.assertEqual(code, 503)
            self.assertIn("too many concurrent HTTP connections",
                          json.dumps(body, ensure_ascii=False))

            hub.dispatch_release.set()
            th.join(8)
            self.assertEqual(first_result["v"][0], 200)
        finally:
            hub.dispatch_release.set()
            transport.stop()

    def test_session_requests_share_call_slots(self):
        hub = _Hub(max_http_concurrency=8, max_inflight_calls=2)
        transport = http_transport.HttpTransport(hub, "127.0.0.1", 0, lambda: None)
        host, port = transport.start()
        try:
            for rid, session in ((1, "s-1"), (2, "s-1"), (3, "s-2")):
                code, _ = _post(host, port,
                                {"jsonrpc": "2.0", "id": rid, "method": "ping"},
                                session=session)
                self.assertEqual(code, 200)

            by_session = {}
            for ctx in hub.contexts:
                by_session.setdefault(ctx.get("session_id"), []).append(
                    ctx.get("call_slots"))
            self.assertIs(by_session["s-1"][0], by_session["s-1"][1],
                          "同一 Mcp-Session-Id 必须共享在途槽位")
            self.assertIsNot(by_session["s-1"][0], by_session["s-2"][0],
                             "不同会话不得共享在途槽位")

            slots = by_session["s-1"][0]
            self.assertTrue(slots.acquire(blocking=False))
            self.assertTrue(slots.acquire(blocking=False))
            self.assertFalse(slots.acquire(blocking=False),
                             "会话在途上限未生效")
        finally:
            transport.stop()


class HttpSsePushTest(unittest.TestCase):
    def test_sse_session_receives_list_changed(self):
        hub = _Hub(max_http_concurrency=8)
        transport = http_transport.HttpTransport(hub, "127.0.0.1", 0, lambda: None)
        host, port = transport.start()
        resp = None
        try:
            resp = urllib.request.urlopen(f"http://{host}:{port}/sse", timeout=5)
            deadline = time.time() + 5
            endpoint = ""
            while time.time() < deadline:
                line = resp.readline().decode("utf-8", "replace")
                if not line:
                    break
                endpoint += line
                if "/messages?sessionId=" in endpoint:
                    break
            self.assertIn("/messages?sessionId=", endpoint,
                          "SSE 未返回 endpoint 事件")

            with hub.senders_lock:
                self.assertEqual(len(hub.senders), 1, "SSE 会话未登记为推送通道")
                send = next(iter(hub.senders.values()))
            send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})

            buf = ""
            deadline = time.time() + 5
            while time.time() < deadline:
                line = resp.readline().decode("utf-8", "replace")
                if not line:
                    break
                buf += line
                if "notifications/tools/list_changed" in buf:
                    break
            self.assertIn("notifications/tools/list_changed", buf)
        finally:
            for sess in list(hub.sse_sessions.values()):
                try:
                    sess["queue"].put_nowait(None)
                except Exception:
                    pass
            if resp is not None:
                try:
                    resp.close()
                except Exception:
                    pass
            transport.stop()


if __name__ == "__main__":
    unittest.main()
