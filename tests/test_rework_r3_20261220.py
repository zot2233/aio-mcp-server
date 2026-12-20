# -*- coding: utf-8 -*-
"""第 3 轮返工回归护栏（2026-12-20），只覆盖本仓四项静态可判面。

- C-02：开窗两处＋最小约束一处都走 `WindowLayout.windowSizing`（计数 2／1）；
- C-16a：GUI 版本由 `server.py` 的 `VERSION` 在构建期注入，`Info.plist` 只是模板；
- K-03：`server.py` 读 `AIO_MCP_SOCK` 作为默认 socket 路径，`AIO_SOCK` 为旧别名；
- K-07：版本读数收敛为「`server.py` 为源，其余为生成物／镜像」。

构建产物本身仍需 macOS（`swiftc`／`PlistBuddy`），本文件只断言 Linux 可判部分。
"""
import os
import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import http_transport  # noqa: E402
import server  # noqa: E402

DEFAULT_SOCK_PATH = os.path.join(
    os.path.expanduser("~"), ".config/aisandbox/aio-mcp/server.sock")


def _read(rel):
    return (ROOT / rel).read_text(encoding="utf-8")


def _clean_env(**overrides):
    env = {k: v for k, v in os.environ.items()
           if k not in ("AIO_MCP_SOCK", "AIO_SOCK")}
    env.update(overrides)
    return env


def _server_sock_path(env):
    """在干净子进程里 import server，读它对 AIO_MCP_SOCK 的解析结果。"""
    proc = subprocess.run(
        [sys.executable, "-c", "import server; print(server.DEFAULT_SOCK)"],
        cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        raise AssertionError(f"import server failed: {proc.stderr}")
    return proc.stdout.strip(), proc.stderr


class WindowSizingSingleSourceTest(unittest.TestCase):
    """C-02：测试用例 `test_window_sizing_single_source` 的实现侧。"""

    def setUp(self):
        self.app = _read("gui/AIOMCPManagerApp.swift")
        self.swift = _read("gui/AIOMCPManager.swift")
        self.layout = _read("gui/WindowLayout.swift")

    def test_two_open_sites_and_one_minimum_share_window_sizing(self):
        self.assertEqual(self.app.count("WindowLayout.windowSizing("), 2)
        self.assertEqual(self.swift.count("WindowLayout.windowSizing("), 1)
        self.assertIn("static func windowSizing(", self.layout)

    def test_presented_frame_takes_sizing_instead_of_recomputing(self):
        """尺寸只从 windowSizing 来；presentedFrame 不再内部二次计算。"""
        self.assertIn("content: CGSize", self.layout)
        self.assertNotIn(
            "windowSizing(visibleFrame: primaryVisible, chrome: chrome)", self.layout)


class GuiVersionInjectionTest(unittest.TestCase):
    """C-16a：`Info.plist` 退为模板，`build_gui.sh` 从 server.py 注入版本。"""

    def setUp(self):
        self.plist = _read("gui/Info.plist")
        self.build = _read("build_gui.sh")

    def test_template_has_placeholders_and_no_hard_version(self):
        self.assertIn("__AIO_SERVER_VERSION__", self.plist)
        self.assertIn("__AIO_SERVER_BUILD__", self.plist)
        self.assertNotIn("<string>0.1.2</string>", self.plist)
        short = re.search(
            r"<key>CFBundleShortVersionString</key>\s*<string>([^<]*)</string>",
            self.plist)
        self.assertEqual(short.group(1), "__AIO_SERVER_VERSION__")

    def test_build_script_injects_and_asserts(self):
        self.assertIn("from server.py", self.build)
        self.assertRegex(self.build,
                         r"sed -n 's/\^VERSION = .*server\.py")
        self.assertIn('"$PLIST_BUDDY" -c "Set :CFBundleShortVersionString $VERSION"',
                      self.build)
        self.assertIn('"$PLIST_BUDDY" -c "Set :CFBundleVersion $BUILD"', self.build)
        self.assertIn("__AIO_SERVER_", self.build)          # sed 回退路径
        self.assertIn("plist_value CFBundleShortVersionString", self.build)

    def test_sed_injection_produces_server_version(self):
        """无 PlistBuddy 时的 sed 路径：临时副本注入后的产物文本必须等于 VERSION。"""
        build_number = "{:d}".format(
            int(server.VERSION.split(".")[0]) * 10000
            + int(server.VERSION.split(".")[1]) * 100
            + int(server.VERSION.split(".")[2]))
        injected = (self.plist
                    .replace("__AIO_SERVER_VERSION__", server.VERSION)
                    .replace("__AIO_SERVER_BUILD__", build_number))
        self.assertNotIn("__AIO_SERVER_", injected)
        self.assertIn(f"<string>{server.VERSION}</string>", injected)
        self.assertIn(f"<string>{build_number}</string>", injected)


class SocketEnvSingleReadTest(unittest.TestCase):
    """K-03：`server.py` 读与消费侧相同的 `AIO_MCP_SOCK`；`AIO_SOCK` 仅旧别名。"""

    def test_server_source_reads_aio_mcp_sock(self):
        src = _read("server.py")
        self.assertIn('os.environ.get("AIO_MCP_SOCK")', src)
        self.assertIn('os.environ.get("AIO_SOCK")', src)
        self.assertLess(src.index('os.environ.get("AIO_MCP_SOCK")'),
                        src.index('os.environ.get("AIO_SOCK")'),
                        "AIO_MCP_SOCK 必须先于旧别名 AIO_SOCK 生效")

    def test_aio_mcp_sock_overrides_default(self):
        got, _err = _server_sock_path(_clean_env(AIO_MCP_SOCK="/tmp/aio-r3.sock"))
        self.assertEqual(got, "/tmp/aio-r3.sock")

    def test_default_path_unchanged_without_env(self):
        got, _err = _server_sock_path(_clean_env())
        self.assertEqual(got, DEFAULT_SOCK_PATH)

    def test_legacy_alias_still_works_and_warns(self):
        got, err = _server_sock_path(_clean_env(AIO_SOCK="/tmp/aio-legacy.sock"))
        self.assertEqual(got, "/tmp/aio-legacy.sock")
        self.assertIn("AIO_SOCK", err)


class VersionSingleSourceTest(unittest.TestCase):
    """K-07：`server.py` 的 `VERSION` 是唯一源，其余读数由它生成或镜像。"""

    def test_http_transport_has_no_hardcoded_version(self):
        src = _read("http_transport.py")
        self.assertNotIn('"aio-mcp/0.1"', src)
        self.assertNotIn('"version": "0.1.0"', src)
        self.assertIn("def set_version(version)", src)

    def test_http_transport_follows_server_version(self):
        self.assertEqual(http_transport.CLIENT_VERSION, server.VERSION)
        self.assertEqual(http_transport.SERVER_VERSION, "aio-mcp/" + server.VERSION)
        self.assertEqual(http_transport._Handler.server_version,
                         "aio-mcp/" + server.VERSION)

    def test_pyproject_version_mirrors_server(self):
        pyproject = _read("pyproject.toml")
        self.assertIn(f'version = "{server.VERSION}"', pyproject)

    def test_gui_and_plist_have_no_independent_version(self):
        plist = _read("gui/Info.plist")
        self.assertNotIn("0.1.2", plist)
        self.assertNotIn("0.1.0", plist)


if __name__ == "__main__":
    unittest.main()
