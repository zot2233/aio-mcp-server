# -*- coding: utf-8 -*-
"""2026-12-13 复审返工（第 1 轮）回归护栏。

覆盖复审驳回/存疑项的最小回归：Outbox 在途等待、GET-SSE 关连接、
取消与过期兜底、连接 id 口径、OAuth 事务与损坏库标记、令牌刷新重载基线、
窗口尺寸同源契约。每个测试只断言本轮修的那一条语义，不扩大契约。
"""
import os
import socket
import struct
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
import shim  # noqa: E402


class _Logger:
    def __init__(self):
        self.lines = []
        self.events = []

    def log(self, msg):
        self.lines.append(str(msg))

    def emit(self, event, **_kw):
        self.events.append(event)
        return len(self.events)


class _Upstream:
    def __init__(self, name="u1", ready=True, ever_ready=True):
        self.name = name
        self.ready = ready
        self.ever_ready = ever_ready


class _Limits:
    global_max = 4

    def upstream_limit(self, _up):
        return 1

    def tool_limit(self, _tool, _up_limit):
        return 1


def _job(ticket, pool, notify=None):
    job = server.Job(ticket, "upstream", "t", "t", {}, notify or (lambda *_: None))
    job.pool = pool
    job.upstream = pool
    return job


# ---------------- R1：Outbox 在途等待（POST+SSE 截断回归） ----------------

class OutboxInFlightTest(unittest.TestCase):
    def test_wait_empty_covers_inflight_write(self):
        """写线程已出队、正在写时，wait_empty 不得返回 True（R1a）。"""
        started = threading.Event()
        release = threading.Event()

        def slow_writer(_obj):
            started.set()
            release.wait(3.0)

        box = http_transport.Outbox(slow_writer, name="t")
        box.put({"x": 1}, block=True)
        self.assertTrue(started.wait(1.0), "writer never started")
        # 队列已空、但这一帧还在写：必须报「未完成」。
        self.assertFalse(box.wait_empty(timeout=0.2))
        release.set()
        self.assertTrue(box.wait_empty(timeout=3.0))

    def test_close_keeps_inflight_visible(self):
        """close() 不能把在途帧算成已发完（R1a）。"""
        started = threading.Event()
        release = threading.Event()

        def slow_writer(_obj):
            started.set()
            release.wait(3.0)

        box = http_transport.Outbox(slow_writer, name="t")
        box.put({"x": 1}, block=True)
        self.assertTrue(started.wait(1.0))
        box.close()
        # 关闭后既不允许丢在途：wait_empty 必须仍报未完成/已关闭。
        self.assertFalse(box.wait_empty(timeout=0.2))
        release.set()

    def test_drop_callback_receives_counts(self):
        calls = []

        def writer(_obj):
            time.sleep(0.05)

        box = http_transport.Outbox(writer, name="t", maxsize=8,
                                    on_drop=calls.append)
        for i in range(50):
            box.put({"method": "progress", "i": i}, block=False)
        box.wait_empty(timeout=2.0)
        self.assertTrue(calls, "drop callback never fired")
        self.assertGreaterEqual(calls[-1], 1)

    def test_send_timeout_is_effective(self):
        """SO_SNDTIMEO 生效（R1c）：接收端不读时发送应在 1 秒级超时。"""
        a, b = socket.socketpair()
        try:
            http_transport.set_send_timeout(a, 1)
            a.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            timed_out = False
            t0 = time.time()
            try:
                while time.time() - t0 < 6:
                    a.send(b"x" * 65536)
            except (socket.timeout, BlockingIOError):
                # macOS 的 AF_UNIX 在 SO_SNDTIMEO 到点时抛 EAGAIN（BlockingIOError）。
                timed_out = True
            self.assertTrue(timed_out, "send never timed out")
            elapsed = time.time() - t0
            self.assertLess(elapsed, 5.5, "send timeout longer than expected")
        finally:
            a.close()
            b.close()

    def test_recv_timeout_does_not_touch_send_side(self):
        """set_recv_timeout 只设读超时（R1c），不改变发送侧 1 秒超时。"""
        a, b = socket.socketpair()
        try:
            http_transport.set_send_timeout(a, 1)
            http_transport.set_recv_timeout(a, 120)  # 模拟 do_POST 读请求体
            a.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            timed_out = False
            t0 = time.time()
            try:
                while time.time() - t0 < 6:
                    a.send(b"x" * 65536)
            except (socket.timeout, BlockingIOError):
                timed_out = True
            self.assertTrue(timed_out,
                            "recv timeout must not shadow the 10s send timeout")
            self.assertLess(time.time() - t0, 5.5)
        finally:
            a.close()
            b.close()

    def test_get_sse_outbox_has_close_hook(self):
        """GET-SSE 的 Outbox 必须带 on_close（R1b）：写线程死后要能关连接。"""
        src = (ROOT / "http_transport.py").read_text(encoding="utf-8")
        self.assertIn('name="sse-get", maxsize=256', src)
        self.assertIn("on_close=_abort_sock", src)
        self.assertIn("not sse_box.closed", src)


# ---------------- R1/H3：取消与过期兜底 ----------------

class SchedulerCancelTest(unittest.TestCase):
    def _sched(self):
        return server.Scheduler(None, _Limits(), [], _Logger())

    def test_cancel_pool_clears_waiting_and_group(self):
        sched = self._sched()
        up = _Upstream("u1")
        other_up = _Upstream("u2")
        victims = [_job(100 + i, up) for i in range(3)]
        survivor = _job(200, other_up)
        sched.waiting = list(victims) + [survivor]
        victims[0].group = "g"
        sched.group_owner["g"] = victims[0]

        n = sched.cancel_pool("u1", "UPSTREAM_DISABLED")

        self.assertEqual(n, 3)
        for j in victims:
            self.assertEqual(j.state, "UPSTREAM_DISABLED")
            self.assertTrue(j.cancelled)
            self.assertIsNotNone(j.finished_at)
            self.assertTrue(j.event.is_set())
            self.assertTrue(j.result["isError"])
        self.assertNotIn("g", sched.group_owner)
        self.assertEqual(sched.waiting, [survivor])
        self.assertFalse(survivor.cancelled)

    def test_cancel_pool_covers_reserved(self):
        sched = self._sched()
        up = _Upstream("u1")
        j = _job(300, up)
        sched.reserved = [j]
        n = sched.cancel_pool("u1", "UPSTREAM_DOWN")
        self.assertEqual(n, 1)
        self.assertTrue(j.event.is_set())
        self.assertEqual(sched.reserved, [])

    def test_cancel_connection_scopes_by_id(self):
        sched = self._sched()
        j1 = _job(400, _Upstream("u1"))
        j2 = _job(401, _Upstream("u1"))
        j1.connection_id = "c1"
        j2.connection_id = "c2"
        sched.waiting = [j1, j2]

        self.assertEqual(sched.cancel_connection(None), 0)
        self.assertEqual(sched.cancel_connection("c1", "client disconnected"), 1)
        self.assertTrue(j1.cancelled)
        self.assertFalse(j2.cancelled)

    def test_expire_stale_queue(self):
        sched = self._sched()
        sched.max_queue_age_sec = 1
        stale = _job(500, _Upstream("u1"))
        stale.enqueued = time.time() - 5
        fresh = _job(501, _Upstream("u1"))
        sched.waiting = [stale, fresh]

        with sched.cv:
            n = sched._expire_stale_locked()

        self.assertEqual(n, 1)
        self.assertEqual(stale.state, "error")
        self.assertIn("queue timeout", stale.error)
        self.assertTrue(stale.event.is_set())
        self.assertFalse(fresh.cancelled)


# ---------------- R8：connection_id 口径 ----------------

class JobConnectionIdTest(unittest.TestCase):
    def test_unix_and_session_http_share_id(self):
        unix = {"transport": "unix", "connection_id": "u1"}
        http_session = {"transport": "http", "connection_id": "h1",
                        "session_id": "s1"}
        bare_post = {"transport": "http", "connection_id": "h2",
                     "session_id": None}
        self.assertEqual(server.AioServer._job_connection_id(unix), "u1")
        self.assertEqual(server.AioServer._job_connection_id(http_session), "h1")
        self.assertIsNone(server.AioServer._job_connection_id(bare_post))
        self.assertIsNone(server.AioServer._job_connection_id(None))

    def test_job_submit_uses_same_helper(self):
        src = (ROOT / "server.py").read_text(encoding="utf-8")
        self.assertEqual(src.count("connection_id=self._job_connection_id(conn_ctx)"), 2)


# ---------------- R2/R5：OAuth 记录库与令牌事务 ----------------

class _FakeKeychain:
    service = "svc"

    def __init__(self):
        self.data = {}
        self.fail_on = None
        self.read_fails = False

    def keychain_get(self, _service, account):
        if self.read_fails:
            raise RuntimeError("read fail")
        return self.data.get(account)

    def keychain_set(self, _service, account, value):
        if self.fail_on == account:
            raise RuntimeError("set fail")
        self.data[account] = value

    def keychain_delete(self, _service, account):
        self.data.pop(account, None)

    @staticmethod
    def ref_for(account, service=None):
        return "keychain://" + str(service or "svc") + "/" + account


class AuthStoreReworkTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="aio_rework_auth_")
        self.records = auth.OAuthRecordStore(os.path.join(self.tmp, "oauth_records.json"))
        self.store = _FakeKeychain()
        self.mgr = auth.OAuthManager(store=self.store, records=self.records)

    def test_corrupt_info_cleared_after_successful_write(self):
        """R2a：重新写成功后必须清损坏标记（否则 usable 永远 false）。"""
        with open(self.records.path, "w", encoding="utf-8") as f:
            f.write("{not json")
        self.assertEqual(self.records.all(), {})
        self.assertTrue(getattr(self.records, "corrupt_info", None))
        self.records.upsert("p", {"provider": "p", "updated_at": 1.0})
        self.assertFalse(getattr(self.records, "corrupt_info", None))

    def test_quarantine_does_not_overwrite_existing_info(self):
        """R2d：并发撞损坏文件时，后到者不得把 backup 改成 None。"""
        with open(self.records.path, "w", encoding="utf-8") as f:
            f.write("{not json")
        self.records.all()
        first = dict(self.records.corrupt_info)
        again = self.records._quarantine(RuntimeError("second"))
        self.assertEqual(first, again)
        self.assertIsNotNone(again.get("backup"))

    def test_rollback_restores_old_value(self):
        """R5：正常读到旧值时，第二次写失败要回滚到旧值。"""
        self.store.data["p-access"] = "old-access"
        self.store.fail_on = "p-refresh"
        with self.assertRaises(auth.CredentialError):
            self.mgr._save_tokens_locked(
                "p", {}, {"access_token": "new-access", "refresh_token": "new-refresh"})
        self.assertEqual(self.store.data["p-access"], "old-access")

    def test_unread_old_value_is_not_deleted_on_rollback(self):
        """R5b：旧值读不到时不得回滚删除（否则把在用的旧令牌删掉）。"""
        self.store.data["p-access"] = "old-access"
        self.store.read_fails = True
        self.store.fail_on = "p-refresh"
        with self.assertRaises(auth.CredentialError):
            self.mgr._save_tokens_locked(
                "p", {}, {"access_token": "new-access", "refresh_token": "new-refresh"})
        self.assertEqual(self.store.data["p-access"], "new-access")

    def test_save_failure_marks_record_and_status(self):
        """R5c：保存失败要留标记，并出现在 status 里。"""
        self.store.data["p-access"] = "old"
        self.store.fail_on = "p-refresh"
        with self.assertRaises(auth.CredentialError):
            self.mgr._save_tokens_locked(
                "p", {}, {"access_token": "a", "refresh_token": "r"})
        status = self.mgr.status("p")
        self.assertTrue(status.get("last_save_error"))
        self.assertIsNotNone(status.get("last_save_error_at"))

    def test_finish_drops_stale_token_after_newer_record(self):
        """R5a：换令牌期间记录被并发刷新更新过，本次结果不得覆盖。"""
        future = time.time() + 60
        self.records.upsert("p", {"provider": "p", "updated_at": future,
                                  "access_ref": "keychain://svc/p-access"})
        self.mgr.pending["st"] = {
            "verifier": "v",
            "cfg": {"client_id": "c", "redirect_uri": "r", "token_url": "t"},
            "provider": "p",
        }
        self.mgr._token_request = lambda *a, **k: {"access_token": "stale"}
        with mock.patch.object(self.mgr, "_save_tokens") as save:
            self.mgr.finish("p", "code", "st")
        save.assert_not_called()


# ---------------- R3：令牌刷新后重载基线 ----------------

class _Recs:
    def __init__(self, rec):
        self.rec = rec

    def get(self, _name):
        return dict(self.rec)


class _OAuth:
    def __init__(self, rec, state="authorized"):
        self.records = _Recs(rec)
        self.state = state
        self.refreshed = 0

    def status(self, _name):
        return {"state": self.state, "has_refresh_token": True}

    def refresh(self, _name):
        self.refreshed += 1
        self.records.rec = dict(self.records.rec)
        self.records.rec["updated_at"] = time.time()


class _ReloadUpstream:
    def __init__(self):
        self.name = "u"
        self.raw_name = "u"
        self.enabled = True
        self.ready = True
        self.remote_rpc = None
        self.spec = {"oauth": {"client_id": "c"}}
        self.busy = False
        self.proc_started_at = 100.0
        self.oauth_reload_at = 0.0
        self.oauth_refreshing = False
        self.reloads = 0
        self.retries = 0
        self.start_ok = True

    def resume(self):
        pass

    def start_once(self):
        self.reloads += 1
        return self.start_ok

    def retry_async(self, _why):
        self.retries += 1


class OAuthReloadBaselineTest(unittest.TestCase):
    def _srv(self, rec, state="authorized"):
        srv = object.__new__(server.AioServer)
        srv.oauth = _OAuth(rec, state)
        srv.logger = _Logger()
        return srv

    def test_reloads_when_record_newer_than_process(self):
        up = _ReloadUpstream()
        srv = self._srv({"updated_at": 200.0})
        server.AioServer._maybe_reload_oauth_upstream(srv, up)
        self.assertEqual(up.reloads, 1)
        self.assertEqual(up.oauth_reload_at, 200.0)
        # 同一记录不重复重载。
        server.AioServer._maybe_reload_oauth_upstream(srv, up)
        self.assertEqual(up.reloads, 1)

    def test_no_reload_for_record_older_than_process(self):
        """原实现的反向回归：开机首检旧记录不得重载。"""
        up = _ReloadUpstream()
        srv = self._srv({"updated_at": 50.0})
        server.AioServer._maybe_reload_oauth_upstream(srv, up)
        self.assertEqual(up.reloads, 0)

    def test_failed_reload_schedules_retry(self):
        up = _ReloadUpstream()
        up.start_ok = False
        srv = self._srv({"updated_at": 200.0})
        server.AioServer._maybe_reload_oauth_upstream(srv, up)
        self.assertEqual(up.reloads, 1)
        self.assertEqual(up.retries, 1)
        self.assertEqual(up.oauth_reload_at, 0.0)

    def test_expiring_state_triggers_proactive_refresh(self):
        up = _ReloadUpstream()
        srv = self._srv({"updated_at": 50.0}, state="expiring")
        server.AioServer._maybe_reload_oauth_upstream(srv, up)
        deadline = time.time() + 2.0
        while srv.oauth.refreshed == 0 and time.time() < deadline:
            time.sleep(0.02)
        self.assertEqual(srv.oauth.refreshed, 1)
        self.assertEqual(up.reloads, 0)

    def test_busy_upstream_is_skipped(self):
        up = _ReloadUpstream()
        up.busy = True
        srv = self._srv({"updated_at": 200.0})
        server.AioServer._maybe_reload_oauth_upstream(srv, up)
        self.assertEqual(up.reloads, 0)


# ---------------- R6/R7：前端契约（静态断言） ----------------

class FrontendReworkContractTest(unittest.TestCase):
    def setUp(self):
        self.swift = (ROOT / "gui" / "AIOMCPManager.swift").read_text(encoding="utf-8")
        self.app = (ROOT / "gui" / "AIOMCPManagerApp.swift").read_text(encoding="utf-8")
        self.layout = (ROOT / "gui" / "WindowLayout.swift").read_text(encoding="utf-8")

    def test_policy_field_width_matches_measured_labels(self):
        """R6：中文 126 / 英文 146，标签可用宽 ≥ 自然宽 + 1。"""
        self.assertIn("L10n.current == .en ? 146 : 126", self.swift)
        self.assertNotIn("L10n.current == .en ? 140 : 124", self.swift)
        # 固定开销 88 = 内距 16 + 间距 8 + 弹性 2 + 值槽 46 + 箭头 16
        self.assertIn("HStack(spacing: 2)", self.swift)
        # 中文 126-88=38 >= 29.9+1；英文 146-88=58 >= 54.5+1
        self.assertGreaterEqual(126 - 88, 29.9 + 1)
        self.assertGreaterEqual(146 - 88, 54.5 + 1)

    def test_window_sizing_single_source(self):
        """R7：窗口尺寸决策单源走 WindowLayout.windowSizing。

        2026-12-22 契约更新：4a670bd（开窗先定屏再配尺寸，随航副屏首开不压矮窗）之后，
        主开窗尺寸由 `WindowLayout.presentedFrame`（内部调 windowSizing）一次算定，
        `configureWindow` 只做 frame→content 的坐标转换（减实测 chrome），不再直接调
        windowSizing——原「App 内 count==2」断言自该重构起失真。本测试守护：决策函数
        只有 WindowLayout 一处定义，App 侧单点走 presentedFrame、fallback 开窗直调
        windowSizing，swift 侧最小约束直调 windowSizing，且无第二套手算口径残留。
        """
        self.assertIn("static func windowSizing(", self.layout)
        self.assertEqual(self.app.count("WindowLayout.windowSizing("), 1)
        self.assertEqual(self.swift.count("WindowLayout.windowSizing("), 1)
        self.assertIn("WindowLayout.presentedFrame(", self.app)
        self.assertNotIn("availableContentSize", self.swift)

    def test_metadata_font_floor(self):
        """R4：不再有 <11pt 的文字字号（图标类保留并注释）。"""
        for token in ("system(size: 10, weight: .medium, design: .monospaced)",
                      'Text(T("tools.upstream_off"))\n                        .font(.system(size: 9'):
            self.assertNotIn(token, self.swift)
        self.assertIn("auth.store_corrupt", self.swift)


if __name__ == "__main__":
    unittest.main()
