#!/usr/bin/env python3
"""2026-12-28：面板「添加授权」后端接口 admin/set_static_token。

覆盖：
- 命中原有上游：令牌写入同一钥匙串账号 <raw_name>-access + oauth_records static 记录，
  清鉴权失效标记并立即重查（start_once）。
- 未命中（自定义名称）：照常落到同一套钥匙串/记录，不动任何上游。
- 空令牌 / 非法自定义名 / 非法 scopes 被拒绝且不写钥匙串。
- 响应与日志不包含令牌明文。
"""
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import auth  # noqa: E402
import server  # noqa: E402


class _Logger:
    def __init__(self):
        self.lines = []

    def log(self, msg):
        self.lines.append(str(msg))


class _FakeUpstream:
    def __init__(self, name="tencent_docs", raw_name="tencent-docs"):
        self.name = name
        self.raw_name = raw_name
        self.prefix = "tencent_docs_"
        self.spec = {"oauth": {"mode": "static"}}
        self.enabled = True
        self.ready = False
        self.busy = False
        self.started = 0
        self.resumed = 0
        self.retried = 0

    def resume(self):
        self.resumed += 1

    def start_once(self):
        self.started += 1
        self.ready = True
        return True

    def retry_async(self):
        self.retried += 1
        return True


class _FakeStore:
    def __init__(self):
        self.service = "aio-mcp"
        self.sets = []
        self.deletes = []

    def keychain_set(self, service, account, value):
        self.sets.append((service, account, value))

    def keychain_delete(self, service, account):
        self.deletes.append((service, account))

    def ref_for(self, account, service=None):
        return f"keychain://{service or self.service}/{account}"

    parse_ref = staticmethod(auth.CredentialStore.parse_ref)


class SetStaticTokenAdminTest(unittest.TestCase):
    def _server(self, upstreams=None):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        records = auth.OAuthRecordStore(path=os.path.join(td.name, "records.json"))
        store = _FakeStore()
        srv = object.__new__(server.AioServer)
        srv.upstreams = upstreams if upstreams is not None else [_FakeUpstream()]
        srv.oauth = auth.OAuthManager(store=store, records=records)
        srv.auth_intent = {}
        srv.auth_failures = {}
        srv.auth_recovery_generations = {}
        srv.auth_state_lock = threading.RLock()
        srv.kill_switch = False
        srv.config_lock = threading.RLock()
        srv.upstream_aliases = {}
        srv.logger = _Logger()
        srv.save_config = lambda: (True, None)
        return srv, store, records

    def test_matched_upstream_saves_keychain_and_rechecks(self):
        up = _FakeUpstream()
        srv, store, records = self._server([up])
        res = srv._admin("admin/set_static_token",
                         {"upstream": "tencent_docs", "token": "  dummy-secret-value  "}, None)
        self.assertTrue(res["matched"])
        self.assertEqual(res["provider"], "tencent-docs")
        self.assertEqual(store.sets, [("aio-mcp", "tencent-docs-access", "dummy-secret-value")])
        rec = records.get("tencent-docs")
        self.assertEqual(rec["mode"], "static")
        self.assertEqual(rec["access_ref"], "keychain://aio-mcp/tencent-docs-access")
        self.assertIsNone(rec["refresh_ref"])
        self.assertEqual(up.started, 1)
        self.assertTrue(up.ready)
        self.assertTrue(res["recheck"]["ok"])
        self.assertTrue(res["status"]["ready"])
        self.assertEqual(res["auth"]["state"], "authorized")
        self.assertNotIn("dummy-secret-value", repr(res))
        self.assertNotIn("dummy-secret-value", "\n".join(srv.logger.lines))

    def test_custom_name_saves_without_touching_upstreams(self):
        up = _FakeUpstream()
        srv, store, records = self._server([up])
        res = srv._admin("admin/set_static_token",
                         {"upstream": "panel-auth-selftest", "token": "x-secret"}, None)
        self.assertFalse(res["matched"])
        self.assertEqual(res["provider"], "panel-auth-selftest")
        self.assertEqual(up.started, 0)
        self.assertEqual(store.sets,
                         [("aio-mcp", "panel-auth-selftest-access", "x-secret")])
        rec = records.get("panel-auth-selftest")
        self.assertEqual(rec["mode"], "static")
        self.assertEqual(rec["access_ref"],
                         "keychain://aio-mcp/panel-auth-selftest-access")
        self.assertNotIn("x-secret", repr(res))

    def test_rejects_empty_token_and_bad_names_without_writing(self):
        srv, store, records = self._server()
        for params in (
            {"upstream": "tencent_docs", "token": "   "},
            {"upstream": "", "token": "x"},
            {"upstream": "bad name/../x", "token": "x"},
            {"upstream": "tencent_docs", "token": "x", "scopes": "repo"},
        ):
            with self.assertRaises(ValueError):
                srv._admin("admin/set_static_token", params, None)
        self.assertEqual(store.sets, [])
        self.assertEqual(records.all(), {})

    def test_matched_upstream_clears_auth_failure_and_uses_raw_account(self):
        up = _FakeUpstream(name="github", raw_name="github")
        srv, store, records = self._server([up])
        srv.auth_failures["github"] = {"reason": "old failure", "at": 1.0}
        res = srv._admin("admin/set_static_token",
                         {"upstream": "github", "token": "ghp_dummy"}, None)
        self.assertTrue(res["matched"])
        self.assertNotIn("github", srv.auth_failures)
        self.assertEqual(store.sets[0][1], "github-access")


if __name__ == "__main__":
    unittest.main()
