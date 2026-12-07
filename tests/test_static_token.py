#!/usr/bin/env python3
"""2026-12-07：手工录入长期令牌（GitHub PAT）的静态模式。

背景：GitHub OAuth 的 access token 只有 8 小时，且只在上游进程启动时注入；
过期后运行中的进程拿旧令牌 401，GUI 只能引导重新走浏览器授权。
用户改为提供永久 PAT 后，记录标 mode=static：status 恒为 authorized，
access_token 直接读钥匙串，绝不触发 refresh。
"""
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import auth  # noqa: E402


def _manager(record=None):
    m = object.__new__(auth.OAuthManager)
    m.store = mock.Mock()
    m.store.service = "aio-mcp"
    m.store.ref_for.side_effect = lambda account, service=None: f"keychain://aio-mcp/{account}"
    m.store.parse_ref = auth.CredentialStore.parse_ref
    m.records = mock.Mock()
    m.records.get.return_value = record
    return m


class StaticTokenStatusTest(unittest.TestCase):
    def test_static_record_is_authorized_without_expiry(self):
        m = _manager({"mode": "static", "access_ref": "keychain://aio-mcp/github-access",
                      "expires_at": None, "scopes": ["repo"]})
        st = m.status("github")
        self.assertEqual(st["state"], "authorized")
        self.assertIsNone(st["expires_at"])
        self.assertIsNone(st["seconds_left"])
        self.assertFalse(st["has_refresh_token"])
        self.assertEqual(st["mode"], "static")

    def test_static_wins_over_stale_needs_reauth_flag(self):
        m = _manager({"mode": "static", "state": "needs_reauth",
                      "access_ref": "keychain://aio-mcp/github-access",
                      "expires_at": time.time() - 1})
        self.assertEqual(m.status("github")["state"], "authorized")


class StaticTokenAccessTest(unittest.TestCase):
    def test_access_token_reads_keychain_and_never_refreshes(self):
        m = _manager({"mode": "static", "access_ref": "keychain://aio-mcp/github-access",
                      "refresh_ref": None, "expires_at": None})
        m.store.resolve.return_value = "ghp_x"
        m.refresh = mock.Mock(side_effect=AssertionError("static mode must not refresh"))
        self.assertEqual(m.access_token("github"), "ghp_x")
        m.store.resolve.assert_called_once_with("keychain://aio-mcp/github-access")
        m.records.upsert.assert_not_called()

    def test_static_without_access_ref_is_an_error(self):
        m = _manager({"mode": "static"})
        with self.assertRaises(auth.CredentialError):
            m.access_token("github")


class SetStaticTokenTest(unittest.TestCase):
    def test_set_static_token_replaces_oauth_record(self):
        with tempfile.TemporaryDirectory() as td:
            records = auth.OAuthRecordStore(path=os.path.join(td, "records.json"))
            records.upsert("github", {
                "provider": "github",
                "access_ref": "keychain://aio-mcp/github-access",
                "refresh_ref": "keychain://aio-mcp/github-refresh",
                "expires_at": time.time() + 60,
                "scopes": ["repo", "workflow"],
                "cfg": {"client_id": "x"},
            })
            store = mock.Mock()
            store.service = "aio-mcp"
            store.ref_for.side_effect = lambda account, service=None: f"keychain://aio-mcp/{account}"
            store.parse_ref = auth.CredentialStore.parse_ref
            m = auth.OAuthManager(store=store, records=records)

            st = m.set_static_token("github", "  ghp_permanent  \n")

            store.keychain_set.assert_called_once_with("aio-mcp", "github-access", "ghp_permanent")
            store.keychain_delete.assert_called_once_with("aio-mcp", "github-refresh")
            rec = records.get("github")
            self.assertEqual(rec["mode"], "static")
            self.assertEqual(rec["access_ref"], "keychain://aio-mcp/github-access")
            self.assertIsNone(rec["refresh_ref"])
            self.assertIsNone(rec["expires_at"])
            self.assertEqual(rec["scopes"], ["repo", "workflow"])
            self.assertEqual(rec["cfg"], {"client_id": "x"})
            self.assertEqual(st["state"], "authorized")

    def test_empty_token_is_rejected_without_touching_state(self):
        with tempfile.TemporaryDirectory() as td:
            records = auth.OAuthRecordStore(path=os.path.join(td, "records.json"))
            store = mock.Mock()
            m = auth.OAuthManager(store=store, records=records)
            with self.assertRaises(auth.CredentialError):
                m.set_static_token("github", "   ")
            store.keychain_set.assert_not_called()
            self.assertEqual(records.all(), {})


class StaticTokenStickyTest(unittest.TestCase):
    def test_oauth_finish_does_not_overwrite_static_record(self):
        """GUI 里再点一次「授权」不能把 PAT 记录换回 8 小时令牌。"""
        with tempfile.TemporaryDirectory() as td:
            records = auth.OAuthRecordStore(path=os.path.join(td, "records.json"))
            store = mock.Mock()
            store.service = "aio-mcp"
            store.ref_for.side_effect = lambda account, service=None: f"keychain://aio-mcp/{account}"
            store.parse_ref = auth.CredentialStore.parse_ref
            m = auth.OAuthManager(store=store, records=records)
            m.set_static_token("github", "ghp_permanent")
            store.reset_mock()
            # 模拟 oauth.finish() 拿到 GitHub 的 8 小时令牌后调用 _save_tokens。
            st = m._save_tokens("github", {"client_id": "x"},
                                {"access_token": "gho_short", "expires_in": 28800})
            rec = records.get("github")
            self.assertEqual(rec["mode"], "static")
            self.assertEqual(st["state"], "authorized")
            self.assertIsNone(rec["expires_at"])
            store.keychain_set.assert_not_called()


if __name__ == "__main__":
    unittest.main()
