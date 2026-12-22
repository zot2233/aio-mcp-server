# -*- coding: utf-8 -*-
"""2026-12-22：AIOMCP 子进程环境脱敏与调用点密钥现取回归。

覆盖：
- _strip_secret_env 摘掉 GITHUB/GITHUB_TOKEN/GH_TOKEN 等与注入清单里的键名，
  保留 PATH/HTTPS_PROXY 等非密钥变量，不读值不写日志；
- AioServer._env_for_process 不再把 os.environ 里的 GITHUB 传给 process 工具子进程；
- Upstream._env 同样脱敏，但显式 oauth.token_env 仍由 token_provider 现填；
- process manifest 显式声明 secret_env 时，_env_for_process_spec 才在调用点
  用 secretcli_get 取密钥并注入，默认不注入；
- secretcli_get 只从 stdout 读值、子进程环境已脱敏、失败返回 None。
"""
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import server  # noqa: E402
import auth  # noqa: E402

PROBE = "PROBE-" + "ENV-SENTINEL-DO-NOT-LOG"


class StripSecretEnvTest(unittest.TestCase):
    def test_github_and_common_token_names_stripped(self):
        env = {
            "GITHUB": PROBE,
            "GITHUB_TOKEN": PROBE,
            "GH_TOKEN": PROBE,
            "GITHUB_PERSONAL_ACCESS_TOKEN": PROBE,
            "GH_ENTERPRISE_TOKEN": PROBE,
            "MY_API_TOKEN": PROBE,
            "SOME_SECRET_VALUE": PROBE,
            "SERVICE_PASSWORD": PROBE,
            "KDBX_MASTER": PROBE,
            "AIO_MCP_TOKEN": PROBE,
            "PATH": "/usr/bin:/bin",
            "HTTPS_PROXY": "http://127.0.0.1:7897",
            "LANG": "en_US.UTF-8",
        }
        out = server._strip_secret_env(env, injected_path="/nonexistent/.injected_keys")
        for key in ("GITHUB", "GITHUB_TOKEN", "GH_TOKEN", "GITHUB_PERSONAL_ACCESS_TOKEN",
                    "GH_ENTERPRISE_TOKEN", "MY_API_TOKEN", "SOME_SECRET_VALUE",
                    "SERVICE_PASSWORD", "KDBX_MASTER", "AIO_MCP_TOKEN"):
            self.assertNotIn(key, out, key)
        for key in ("PATH", "HTTPS_PROXY", "LANG"):
            self.assertEqual(out[key], env[key], key)

    def test_injected_registry_names_stripped_case_insensitively(self):
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as f:
            f.write("CUSTOMKEY\nlower_key\nbad name\n\n")
            reg = f.name
        try:
            env = {"CUSTOMKEY": PROBE, "lower_key": PROBE, "KEEP_ME": "ok"}
            out = server._strip_secret_env(env, injected_path=reg)
            self.assertNotIn("CUSTOMKEY", out)
            self.assertNotIn("lower_key", out)
            self.assertEqual(out["KEEP_ME"], "ok")
        finally:
            os.unlink(reg)

    def test_env_for_process_does_not_inherit_github(self):
        srv = server.AioServer.__new__(server.AioServer)
        with mock.patch.dict(os.environ, {"GITHUB": PROBE, "GH_TOKEN": PROBE,
                                          "GITHUB_PERSONAL_ACCESS_TOKEN": PROBE,
                                          "ENV_ISOLATION_KEEP": "ok"}, clear=False):
            env = srv._env_for_process()
        self.assertNotIn("GITHUB", env)
        self.assertNotIn("GH_TOKEN", env)
        self.assertNotIn("GITHUB_PERSONAL_ACCESS_TOKEN", env)
        self.assertEqual(env.get("ENV_ISOLATION_KEEP"), "ok")
        self.assertTrue(env.get("PATH"))

    def test_upstream_env_strips_github_but_injects_oauth_token(self):
        up = server.Upstream.__new__(server.Upstream)
        up.env_spec = {"HTTPS_PROXY": "http://127.0.0.1:7897"}
        up.spec = {"oauth": {"token_env": "GITHUB_PERSONAL_ACCESS_TOKEN"}}
        up.token_provider = lambda: "RUNTIME-" + PROBE
        with mock.patch.dict(os.environ, {"GITHUB": PROBE, "GH_TOKEN": PROBE},
                             clear=False):
            env = up._env()
        self.assertNotIn("GITHUB", env)
        self.assertNotIn("GH_TOKEN", env)
        self.assertEqual(env["HTTPS_PROXY"], "http://127.0.0.1:7897")
        self.assertEqual(env["GITHUB_PERSONAL_ACCESS_TOKEN"], "RUNTIME-" + PROBE)


class ProcessSecretEnvTest(unittest.TestCase):
    def setUp(self):
        self.srv = server.AioServer.__new__(server.AioServer)

    def test_default_spec_injects_no_secret(self):
        with mock.patch.dict(os.environ, {"GITHUB": PROBE}, clear=False):
            env = self.srv._env_for_process_spec({"id": "python3_run"})
        self.assertNotIn("GITHUB", env)
        self.assertNotIn("GH_TOKEN", env)

    def test_declared_secret_env_fetched_at_call_site(self):
        with mock.patch.dict(os.environ, {"GITHUB": PROBE}, clear=False), \
                mock.patch.object(server, "secretcli_get", return_value="LIVE-VALUE") as getter:
            env = self.srv._env_for_process_spec(
                {"id": "gh_run", "secret_env": {"GH_TOKEN": "GITHUB"}})
        getter.assert_called_once_with("GITHUB")
        self.assertEqual(env["GH_TOKEN"], "LIVE-VALUE")
        self.assertNotIn("GITHUB", env)

    def test_declared_secret_env_invalid_key_ignored(self):
        with mock.patch.object(server, "secretcli_get", return_value="X") as getter:
            env = self.srv._env_for_process_spec(
                {"id": "gh_run", "secret_env": {"BAD KEY": "GITHUB", "OK_TOKEN": "GITHUB"}})
        getter.assert_called_once_with("GITHUB")
        self.assertNotIn("BAD KEY", env)
        self.assertEqual(env["OK_TOKEN"], "X")


class SecretcliGetTest(unittest.TestCase):
    def _fake(self, body):
        fd, path = tempfile.mkstemp(prefix="fake-secretcli-")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\n" + body)
        os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        self.addCleanup(lambda: os.path.exists(path) and os.unlink(path))
        return path

    def test_reads_stdout_value_with_sanitized_env(self):
        path = self._fake(
            '[ -n "${GITHUB:-}" ] && exit 9\n'
            '[ -n "${GITHUB_TOKEN:-}" ] && exit 9\n'
            '[ "$1" = "get" ] && [ "$2" = "GITHUB" ] || exit 2\n'
            'printf "VALUE-OK\\n"\n')
        with mock.patch.object(server, "SECRETCLI_BIN", path), \
                mock.patch.dict(os.environ, {"GITHUB": PROBE, "GITHUB_TOKEN": PROBE},
                                clear=False):
            self.assertEqual(server.secretcli_get("GITHUB"), "VALUE-OK")

    def test_preserves_crlf_without_universal_newline_conversion(self):
        path = self._fake(
            '[ "$1" = "get" ] && [ "$2" = "GITHUB" ] || exit 2\n'
            "printf 'LINE1\\r\\nLINE2\\r\\n\\n'\n")
        with mock.patch.object(server, "SECRETCLI_BIN", path):
            self.assertEqual(server.secretcli_get("GITHUB"),
                             "LINE1\r\nLINE2\r\n")

    def test_preserves_trailing_cr_and_strips_exactly_one_protocol_lf(self):
        path = self._fake(
            '[ "$1" = "get" ] && [ "$2" = "GITHUB" ] || exit 2\n'
            "printf 'TRAIL\\r\\n'\n")
        with mock.patch.object(server, "SECRETCLI_BIN", path):
            self.assertEqual(server.secretcli_get("GITHUB"), "TRAIL\r")

    def test_failure_and_invalid_name_return_none(self):
        path = self._fake('exit 3\n')
        with mock.patch.object(server, "SECRETCLI_BIN", path):
            self.assertIsNone(server.secretcli_get("GITHUB"))
        self.assertIsNone(server.secretcli_get("bad name"))
        self.assertIsNone(server.secretcli_get(""))


class KeychainGetBytesTest(unittest.TestCase):
    def _read(self, stdout_bytes):
        store = auth.CredentialStore()
        fake = subprocess.CompletedProcess(
            ["security"], 0, stdout=stdout_bytes, stderr=b"")
        with mock.patch.object(auth.subprocess, "run", return_value=fake) as run:
            value = store.keychain_get("svc", "acct")
        self.assertFalse(run.call_args.kwargs.get("text", False),
                         "keychain_get 必须按字节读取，不能开 text=True")
        return value

    def test_preserves_crlf_and_strips_only_one_protocol_lf(self):
        self.assertEqual(self._read(b"LINE1\r\nLINE2\r\n\n"),
                         "LINE1\r\nLINE2\r\n")

    def test_preserves_trailing_cr_and_embedded_newlines(self):
        self.assertEqual(self._read(b"A\rB\r\nC\n\n"), "A\rB\r\nC\n")


class StartupEnvScrubTest(unittest.TestCase):
    def test_reexec_with_cleaned_env_and_kept_http_tokens(self):
        env = {
            "GITHUB": PROBE,
            "TENCENT_DOCS_TOKEN": PROBE,
            "AIO_MCP_TOKEN": "hub-token-probe",
            "AIO_MCP_HTTP_TOKEN_REF": "env:PROBE_REF",
            "PATH": "/usr/bin:/bin",
        }
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(server.os, "execve") as execve:
            server._scrub_inherited_env()
        self.assertEqual(execve.call_count, 1)
        exe, argv, cleaned = execve.call_args[0]
        self.assertEqual(exe, sys.executable)
        self.assertEqual(argv, [sys.executable] + sys.argv)
        self.assertNotIn("GITHUB", cleaned)
        self.assertNotIn("TENCENT_DOCS_TOKEN", cleaned)
        self.assertEqual(cleaned["AIO_MCP_TOKEN"], "hub-token-probe")
        self.assertEqual(cleaned["AIO_MCP_HTTP_TOKEN_REF"], "env:PROBE_REF")
        self.assertEqual(cleaned["PATH"], "/usr/bin:/bin")
        self.assertEqual(cleaned["AIO_MCP_ENV_SCRUBBED"], "1")

    def test_noop_when_no_secret_or_already_marked(self):
        with mock.patch.dict(os.environ, {"PATH": "/usr/bin:/bin"}, clear=True), \
                mock.patch.object(server.os, "execve") as execve:
            server._scrub_inherited_env()
        execve.assert_not_called()
        with mock.patch.dict(os.environ, {"GITHUB": PROBE, "AIO_MCP_ENV_SCRUBBED": "1"},
                             clear=True), \
                mock.patch.object(server.os, "execve") as execve:
            server._scrub_inherited_env()
        execve.assert_not_called()


class ProcessRunEnvTest(unittest.TestCase):
    class _Logger:
        def log(self, *_a, **_k):
            pass

        def emit(self, *_a, **_k):
            pass

        def summarize_error(self, value):
            return str(value)

        def summarize_result(self, value, redact_all=False):
            return {}

    def _srv(self):
        srv = server.AioServer.__new__(server.AioServer)
        srv.logger = self._Logger()
        srv.process_pool = type("_Pool", (), {"durations": {}})()
        return srv

    def _spec(self, **extra):
        spec = {"id": "probe", "executablePath": sys.executable,
                "argumentPattern": ["-c", "{code}"], "timeoutSeconds": 5}
        spec.update(extra)
        return spec

    def test_run_process_child_env_has_no_github(self):
        srv = self._srv()
        code = ("import os;"
                "print('GITHUB=%d GH_TOKEN=%d GITHUB_TOKEN=%d' % ("
                "'GITHUB' in os.environ, 'GH_TOKEN' in os.environ,"
                " 'GITHUB_TOKEN' in os.environ))")
        job = server.Job(1, "process", "probe", "probe", {"code": code}, lambda *_: None)
        job.spec = self._spec()
        job.pool = srv.process_pool
        with mock.patch.dict(os.environ, {"GITHUB": PROBE, "GH_TOKEN": PROBE,
                                          "GITHUB_TOKEN": PROBE}, clear=False):
            srv._run_process(job)
        self.assertEqual(job.state, "done")
        text = job.result["content"][0]["text"]
        self.assertIn("GITHUB=0 GH_TOKEN=0 GITHUB_TOKEN=0", text)
        self.assertNotIn(PROBE, text)

    def test_run_process_declared_secret_env_is_opt_in(self):
        srv = self._srv()
        marker = "FAKE-RUNTIME-VALUE"
        code = ("import os;"
                "print('GITHUB=%d GH_TOKEN=%d GH_TOKEN_LEN=%d' % ("
                "'GITHUB' in os.environ, 'GH_TOKEN' in os.environ,"
                " len(os.environ.get('GH_TOKEN', ''))))")
        job = server.Job(2, "process", "probe", "probe", {"code": code}, lambda *_: None)
        job.spec = self._spec(secret_env={"GH_TOKEN": "GITHUB"})
        job.pool = srv.process_pool
        with mock.patch.object(server, "secretcli_get", return_value=marker) as getter:
            srv._run_process(job)
        getter.assert_called_once_with("GITHUB")
        self.assertEqual(job.state, "done")
        text = job.result["content"][0]["text"]
        self.assertIn(f"GITHUB=0 GH_TOKEN=1 GH_TOKEN_LEN={len(marker)}", text)
        self.assertNotIn(marker, text)


if __name__ == "__main__":
    unittest.main()
