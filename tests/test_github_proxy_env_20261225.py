# -*- coding: utf-8 -*-
"""2026-12-25：GitHub 统一代理（用户 2026-12-18「GitHub全部代理」）回归。

覆盖：
- _apply_github_proxy 只给传入 env 副本注入 HTTPS_PROXY/HTTP_PROXY/ALL_PROXY 及小写形式，
  并从 NO_PROXY/no_proxy 摘掉 GitHub 域名与通配 '*'，保留 localhost 等其它条目；
- _spec_uses_github_proxy：gh_run/gh 可执行文件与 manifest github_proxy 标记生效；
  git_run 只在网络类子命令且远端解析到 GitHub 时生效，本地/非 GitHub 远端不注入；
- _env_for_process_spec 与 _run_process 子进程环境：GitHub 目标带代理，其它进程工具不带，
  且不泄漏密钥环境；
- Upstream._env：github 上游按 env_spec 获得代理并清理 NO_PROXY，其它上游不受影响，
  os.environ 本身不被改写。
"""
import json
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import server  # noqa: E402

PROBE = "PROBE-" + "GITHUB-PROXY-DO-NOT-LOG"
PROXY = "http://127.0.0.1:7897"


class GithubProxyHelpersTest(unittest.TestCase):
    def test_apply_sets_all_proxy_vars_and_keeps_others(self):
        env = {"PATH": "/usr/bin", "FOO": "bar"}
        out = server._apply_github_proxy(env)
        for key in server._PROXY_ENV_KEYS:
            self.assertEqual(out[key], PROXY, key)
        self.assertEqual(out["FOO"], "bar")
        self.assertEqual(out["PATH"], "/usr/bin")

    def test_no_proxy_strips_github_and_wildcard_keeps_local(self):
        env = {
            "NO_PROXY": "localhost,127.0.0.1,*.github.com,api.github.com,.githubusercontent.com,corp.local,*",
            "no_proxy": "github.com,10.0.0.0/8",
        }
        out = server._apply_github_proxy(env)
        self.assertEqual(out["NO_PROXY"], "localhost,127.0.0.1,corp.local")
        self.assertEqual(out["no_proxy"], "10.0.0.0/8")

    def test_no_proxy_removed_when_only_github_or_star(self):
        env = {"NO_PROXY": "*.github.com", "no_proxy": "*"}
        out = server._apply_github_proxy(env)
        self.assertNotIn("NO_PROXY", out)
        self.assertNotIn("no_proxy", out)

    def test_is_github_host(self):
        for value in ("https://github.com/a/b", "git@github.com:a/b.git",
                      "https://api.github.com/x", "https://raw.githubusercontent.com/a/b",
                      "ssh://git@github.com/x", "github.com"):
            self.assertTrue(server._is_github_host(value), value)
        for value in ("https://gitlab.com/a/b", "https://notgithub.com/a",
                      "/tmp/github.com-foo", "https://github.com.evil.example/a", "origin"):
            self.assertFalse(server._is_github_host(value), value)


class GithubProxyProcessTest(unittest.TestCase):
    def setUp(self):
        self.srv = server.AioServer.__new__(server.AioServer)

    def _env(self, spec, args=None):
        with mock.patch.dict(os.environ, {"PATH": "/usr/bin:/bin"}, clear=True):
            return self.srv._env_for_process_spec(spec, args)

    def test_gh_run_and_gh_binary_get_proxy(self):
        for spec in (
            {"id": "gh_run", "executablePath": "/opt/homebrew/bin/gh"},
            {"id": "gh_repo_view", "executablePath": "/opt/homebrew/bin/gh"},
            {"id": "custom", "executablePath": "/opt/homebrew/bin/gh"},
        ):
            env = self._env(spec)
            for key in server._PROXY_ENV_KEYS:
                self.assertEqual(env[key], PROXY, (spec, key))

    def test_manifest_flag_and_opt_out(self):
        env = self._env({"id": "custom", "executablePath": "/usr/bin/env",
                         "github_proxy": True})
        self.assertEqual(env["HTTPS_PROXY"], PROXY)
        env = self._env({"id": "gh_run", "executablePath": "/opt/homebrew/bin/gh",
                         "github_proxy": False})
        self.assertNotIn("HTTPS_PROXY", env)

    def test_non_github_process_gets_no_proxy_injection(self):
        env = self._env({"id": "python3_run", "executablePath": "/usr/bin/python3"})
        for key in server._PROXY_ENV_KEYS:
            self.assertNotIn(key, env)

    def test_git_run_detection_and_injection(self):
        tmp = tempfile.mkdtemp(prefix="aiomcp-git-proxy-")
        try:
            subprocess.run(["/usr/bin/git", "init", "-q", tmp], check=True)
            subprocess.run(["/usr/bin/git", "-C", tmp, "remote", "add",
                            "origin", "/tmp/local-remote.git"], check=True)
            subprocess.run(["/usr/bin/git", "-C", tmp, "remote", "add",
                            "gh", "https://github.com/example/repo.git"], check=True)
            spec = {"id": "git_run", "executablePath": "/usr/bin/git"}
            cases = [
                (["-C", tmp, "push", "origin", "main"], False),
                (["-C", tmp, "push", "gh", "main"], True),
                (["-C", tmp, "fetch", "origin"], False),
                (["-C", tmp, "fetch", "gh"], True),
                (["-C", tmp, "fetch", "--all"], True),
                (["-C", tmp, "status"], False),
                (["-C", tmp, "remote", "-v"], False),
                (["-C", tmp, "remote", "update"], True),
                (["-C", tmp, "ls-remote", "origin"], False),
                (["-C", tmp, "ls-remote", "gh"], True),
                (["-C", tmp, "clone", "https://github.com/x/y.git", tmp], True),
                (["-C", tmp, "clone", "/tmp/foo"], False),
            ]
            for args, want in cases:
                self.assertEqual(server._git_args_target_github(args), want, args)
                env = self._env(spec, {"args": args})
                self.assertEqual(env.get("HTTPS_PROXY") == PROXY, want, args)
            env = self._env(spec, {"args": shlex.join(["-C", tmp, "fetch", "gh"])})
            self.assertEqual(env["HTTPS_PROXY"], PROXY)
        finally:
            import shutil
            shutil.rmtree(tmp, ignore_errors=True)


class GithubProxyUpstreamTest(unittest.TestCase):
    def _up(self, env_spec, name="github"):
        up = server.Upstream.__new__(server.Upstream)
        up.env_spec = env_spec
        up.spec = {"name": name}
        up.token_provider = None
        return up

    def test_github_upstream_gets_proxy_and_normalizes_no_proxy(self):
        up = self._up({"HTTPS_PROXY": PROXY, "HTTP_PROXY": PROXY, "ALL_PROXY": PROXY})
        parent = {"PATH": "/usr/bin:/bin", "NO_PROXY": "localhost,*.github.com,*",
                  "MY_SECRET_VALUE": PROBE}
        with mock.patch.dict(os.environ, parent, clear=True):
            env = up._env()
            after = dict(os.environ)
        for key in ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY"):
            self.assertEqual(env[key], PROXY, key)
        self.assertEqual(env["NO_PROXY"], "localhost")
        self.assertNotIn("MY_SECRET_VALUE", env)
        self.assertNotIn(PROBE, repr(env))
        self.assertEqual(after.get("NO_PROXY"), parent["NO_PROXY"])
        self.assertNotIn("HTTPS_PROXY", after)

    def test_other_upstream_not_affected(self):
        gh = self._up({"HTTPS_PROXY": PROXY, "HTTP_PROXY": PROXY, "ALL_PROXY": PROXY})
        other = self._up({}, name="desktop-commander")
        with mock.patch.dict(os.environ, {"PATH": "/usr/bin:/bin"}, clear=True):
            gh_env = gh._env()
            other_env = other._env()
        self.assertEqual(gh_env["HTTPS_PROXY"], PROXY)
        for key in server._PROXY_ENV_KEYS:
            self.assertNotIn(key, other_env)


class GithubProxyRunProcessTest(unittest.TestCase):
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

    def test_run_process_child_env_proxy_only_when_declared(self):
        srv = self._srv()
        code = ("import json,os;"
                "print(json.dumps({k: os.environ.get(k) for k in "
                "['HTTPS_PROXY','HTTP_PROXY','ALL_PROXY','https_proxy','http_proxy','all_proxy','NO_PROXY']}))")
        base_spec = {"id": "probe", "executablePath": sys.executable,
                     "argumentPattern": ["-c", "{code}"], "timeoutSeconds": 5}
        parent = {"PATH": "/usr/bin:/bin", "GITHUB": PROBE,
                  "NO_PROXY": "localhost,github.com,*"}
        job = server.Job(3, "process", "probe", "probe", {"code": code}, lambda *_: None)
        job.spec = dict(base_spec, github_proxy=True)
        job.pool = srv.process_pool
        with mock.patch.dict(os.environ, parent, clear=True):
            srv._run_process(job)
        self.assertEqual(job.state, "done")
        text = job.result["content"][0]["text"]
        self.assertNotIn(PROBE, text)
        seen = json.loads(text.splitlines()[0])
        for key in ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY",
                    "https_proxy", "http_proxy", "all_proxy"):
            self.assertEqual(seen[key], PROXY, key)
        self.assertEqual(seen["NO_PROXY"], "localhost")

        job2 = server.Job(4, "process", "probe", "probe", {"code": code}, lambda *_: None)
        job2.spec = dict(base_spec)
        job2.pool = srv.process_pool
        with mock.patch.dict(os.environ, parent, clear=True):
            srv._run_process(job2)
        seen2 = json.loads(job2.result["content"][0]["text"].splitlines()[0])
        for key in server._PROXY_ENV_KEYS:
            self.assertIsNone(seen2[key], key)

    def test_real_git_uses_injected_proxy_for_github_url(self):
        # 真实 git 子进程 + 本机临时假代理：只验证 GitHub URL 的流量发往注入的代理端口，
        # 不依赖外网连通性。
        srv = self._srv()
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        listener.settimeout(8)
        port = listener.getsockname()[1]
        seen = {}

        def serve():
            try:
                conn, _ = listener.accept()
                conn.settimeout(3)
                data = b""
                while b"\r\n\r\n" not in data and len(data) < 4096:
                    chunk = conn.recv(1024)
                    if not chunk:
                        break
                    data += chunk
                seen["head"] = data.decode("utf-8", "replace")
                conn.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
                conn.close()
            except Exception as e:
                seen["error"] = repr(e)
            finally:
                try:
                    listener.close()
                except OSError:
                    pass

        t = threading.Thread(target=serve, daemon=True)
        t.start()
        spec = {"id": "git_run", "executablePath": "/usr/bin/git"}
        args = ["ls-remote", "https://github.com/octocat/Hello-World.git"]
        with mock.patch.object(server, "GITHUB_PROXY_URL", f"http://127.0.0.1:{port}"):
            env = srv._env_for_process_spec(spec, {"args": args})
        env["GIT_TERMINAL_PROMPT"] = "0"
        # 隔离本机 git 全局代理配置，验证 env 注入本身能把 GitHub 流量导向代理端口
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_SYSTEM"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        try:
            subprocess.run(["/usr/bin/git"] + args, env=env, capture_output=True,
                           timeout=8)
        except subprocess.TimeoutExpired:
            pass
        t.join(timeout=5)
        self.assertIn("CONNECT github.com:443", seen.get("head", ""), seen)


if __name__ == "__main__":
    unittest.main()
