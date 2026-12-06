"""把仓库里的 Swift 用例挂进 unittest 入口。

发布门禁跑的命令是 `python3 -m unittest discover -s tests -p 'test_*.py'`，
而 tests/test_*.swift 是 @main 形态的独立程序，原本不在这条命令里，只能手动
swiftc 编译后运行——门禁绿灯并不代表 Swift 几何用例被跑过。

这里调用 scripts/run_swift_tests.sh，让两者走同一条门禁。
"""

import os
import shutil
import subprocess
import sys
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNNER = os.path.join(REPO_ROOT, "scripts", "run_swift_tests.sh")


@unittest.skipUnless(
    shutil.which("swiftc") and shutil.which("xcrun"),
    "本机没有 swiftc/xcrun，跳过 Swift 用例",
)
class SwiftTestSuite(unittest.TestCase):
    """跑 scripts/run_swift_tests.sh 收编的全部 Swift 用例。"""

    def test_swift_cases_pass(self):
        proc = subprocess.run(
            ["/bin/sh", RUNNER],
            cwd=REPO_ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            universal_newlines=True,
            timeout=600,
        )
        if proc.stdout:
            sys.stdout.write(proc.stdout)
        self.assertEqual(
            proc.returncode,
            0,
            "Swift 用例未通过:\n" + (proc.stdout or ""),
        )
        self.assertIn(
            "passed",
            proc.stdout or "",
            "Swift 用例没有输出汇总行，入口脚本可能失效",
        )
