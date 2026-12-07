#!/usr/bin/env python3
"""回归：授权后重载上游 + usable 基于真实调用结果（状态不撒谎）。"""
import sys
import threading
import types
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import server as srv  # noqa: E402


class _FakeOAuth:
    def status(self, provider):
        return {"provider": provider, "state": "authorized", "expires_at": None,
                "seconds_left": None, "has_refresh_token": True, "scopes": []}


class _Up:
    def __init__(self):
        self.raw_name = "github"
        self.name = "github"
        self.enabled = True
        self.spec = {"oauth": {"token_env": "GITHUB_PERSONAL_ACCESS_TOKEN"}}
        self.resume_calls = 0
        self.start_calls = 0
        self.stopped = 0
        self.retry_calls = 0
        self.start_ok = True
        self.queue_timeout = 1

    def resume(self):
        self.resume_calls += 1

    def start_once(self):
        self.start_calls += 1
        return self.start_ok

    def stop(self):
        self.stopped += 1

    def retry_async(self):
        self.retry_calls += 1
        return True


class _Log:
    def log(self, *a, **k):
        pass


class _Hub:
    AUTH_INTENT_TIMEOUT = 600

    def __init__(self, up=None):
        self.upstreams = [up] if up else []
        self.auth_intent = {}
        self.auth_failures = {}
        self.auth_recovery_generations = {}
        self.auth_state_lock = threading.RLock()
        self.oauth = _FakeOAuth()
        self.logger = _Log()
        self.saved = 0
        self.kill_switch = False
        self.config_lock = threading.RLock()

    def _get_config_lock(self):
        return self.config_lock

    def save_config(self):
        self.saved += 1

    def _enable_after_auth(self, provider):
        return srv.AioServer._enable_after_auth(self, provider)

    def _clear_auth_failure_after_recovery(self, provider):
        return srv.AioServer._clear_auth_failure_after_recovery(self, provider)


class AuthTruthTest(unittest.TestCase):
    def test_usable_true_when_authorized_no_failure(self):
        hub = _Hub()
        snap = srv.AioServer._auth_snapshot(hub, _Up())
        self.assertTrue(snap["usable"])

    def test_usable_false_after_real_auth_failure(self):
        hub = _Hub()
        hub.auth_failures["github"] = {"reason": "真实调用鉴权失败：401", "at": 0}
        snap = srv.AioServer._auth_snapshot(hub, _Up())
        self.assertFalse(snap["usable"])
        self.assertTrue(snap["last_error"])

    def test_plain_author_or_token_parameter_error_does_not_poison_auth_state(self):
        hub = _Hub()
        up = _Up()
        for error in ("UpstreamError: invalid author filter",
                      "UpstreamError: max_tokens must be positive",
                      "UpstreamError: invalid token count: max_tokens=401"):
            self.assertFalse(srv.AioServer._note_confirmed_auth_failure(hub, up, error))
        self.assertEqual(hub.auth_failures, {})
        snap = srv.AioServer._auth_snapshot(hub, up)
        self.assertTrue(snap["usable"])

    def test_explicit_401_still_records_auth_failure(self):
        hub = _Hub()
        up = _Up()
        self.assertTrue(srv.AioServer._note_confirmed_auth_failure(
            hub, up, "UpstreamError: HTTP 401 Unauthorized"))
        self.assertIn("github", hub.auth_failures)
        self.assertFalse(srv.AioServer._auth_snapshot(hub, up)["usable"])

    def test_reauth_without_enable_intent_keeps_upstream_disabled(self):
        up = _Up()
        up.enabled = False
        hub = _Hub(up)
        result = srv.AioServer._finish_oauth_reload(hub, "github")
        self.assertFalse(result["enable_requested"])
        self.assertTrue(result["ok"])
        self.assertFalse(up.enabled)
        self.assertNotIn("enabled", up.spec)
        self.assertEqual(up.resume_calls, 0)
        self.assertEqual(up.start_calls, 0)
        self.assertEqual(hub.saved, 0)

    def test_is_error_bad_credentials_marks_oauth_failure(self):
        up = _Up()
        job = types.SimpleNamespace(
            error=None, result={"result": {"isError": True, "content": [
                {"type": "text", "text": "GET /user: 401 Bad credentials"}]}},
            cancelled=False, request_id=1, event=threading.Event(),
            state="done", ticket=1)
        job.event.set()
        up.submit = lambda *a, **k: job

        class _CallHub(_Hub):
            def __init__(self):
                super().__init__(up)
                self.errors = []

            def _error(self, send, mid, message, **fields):
                self.errors.append(fields)

            def _note_confirmed_auth_failure(self, upstream, error, generation=None):
                return srv.AioServer._note_confirmed_auth_failure(
                    self, upstream, error, generation)

        hub = _CallHub()
        srv.AioServer._upstream_call(
            hub, {"jsonrpc": "2.0", "id": 1}, 1, "github_get_me", (up, "get_me"),
            {}, False, lambda *_: None)
        self.assertIn("github", hub.auth_failures)
        self.assertEqual(hub.errors[0]["code"], "AUTH_INVALID")
        self.assertFalse(hub.errors[0]["retryable"])

    def test_stale_request_generation_cannot_poison_recovered_auth(self):
        hub = _Hub()
        up = _Up()
        self.assertTrue(srv.AioServer._note_confirmed_auth_failure(
            hub, up, "HTTP 401 Unauthorized", recovery_generation=0))
        srv.AioServer._clear_auth_failure_after_recovery(hub, "github")
        self.assertNotIn("github", hub.auth_failures)
        self.assertFalse(srv.AioServer._note_confirmed_auth_failure(
            hub, up, "HTTP 401 Unauthorized", recovery_generation=0))
        self.assertNotIn("github", hub.auth_failures)
        self.assertTrue(srv.AioServer._note_confirmed_auth_failure(
            hub, up, "HTTP 401 Unauthorized", recovery_generation=1))
        self.assertIn("github", hub.auth_failures)

    def test_reload_failure_schedules_retry_without_oauth_failure(self):
        up = _Up()
        up.start_ok = False
        hub = _Hub(up)
        result = srv.AioServer._finish_oauth_reload(hub, "github")
        self.assertFalse(result["ok"])
        self.assertTrue(result["retry_scheduled"])
        self.assertEqual(up.retry_calls, 1)
        self.assertNotIn("github", hub.auth_failures)

    def test_enable_intent_start_failure_does_not_claim_retry(self):
        up = _Up()
        up.start_ok = False
        hub = _Hub(up)
        hub.auth_intent["github"] = {"since": 0}
        result = srv.AioServer._finish_oauth_reload(hub, "github")
        self.assertTrue(result["enable_requested"])
        self.assertFalse(result["ok"])
        self.assertFalse(result["retry_scheduled"])
        self.assertEqual(up.retry_calls, 0)
        self.assertFalse(up.enabled)
        self.assertNotIn("github", hub.auth_failures)

    def test_enable_after_auth_reloads_upstream(self):
        # 授权回调后必须重启用上游（resume + start_once），让 stdio 进程重建 env 取新 token。
        up = _Up()
        hub = _Hub(up)
        hub.auth_intent["github"] = {"since": 0}
        ok = srv.AioServer._enable_after_auth(hub, "github")
        self.assertTrue(ok)
        self.assertEqual(up.resume_calls, 1)
        self.assertEqual(up.start_calls, 1)
        self.assertNotIn("github", hub.auth_intent)
        self.assertEqual(hub.saved, 1)


if __name__ == "__main__":
    unittest.main()
