# -*- coding: utf-8 -*-
"""C-19 幂等回归护栏（2026-12-21）：合并锁不得成为部署产物。

真机复核事实：两次 `deploy.sh` 均 rc=0，但第二次的部署目录多出 0B 的
`upstreams.json.merge.lock`（`deploy_support.py merge-config` 的固定锁文件，
旧实现只加锁不删），外部 sha 清单因此 `diff_rc=1`；9 个载荷文件 sha 全同。

本文件断言（全部可在 Linux 判定）：
- merge-config 成功路径与失败路径都不留 `*.merge.lock`；
- 启动时清理陈旧锁，且在 stderr 明示，不静默；
- 同一目标连跑两次 deploy：文件集与逐文件 sha 完全一致，且无锁残留。
"""
import hashlib
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SUPPORT = ROOT / "deploy_support.py"
DEPLOY = ROOT / "deploy.sh"

# deploy.sh 的载荷清单（9 个文件），与 sha 清单口径一致
PAYLOAD = (
    "aio_tools.py",
    "auth.py",
    "http_transport.py",
    "kimi_cu_mcp_wrapper.py",
    "probe.py",
    "process_tools.json",
    "server.py",
    "shim.py",
    "upstreams.json",
)
LOCK_SUFFIX = ".merge.lock"


def _sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def _snapshot(directory):
    """文件集 → {名字: sha256}；只取一级普通文件。"""
    out = {}
    for p in sorted(Path(directory).iterdir()):
        if p.is_file():
            out[p.name] = _sha(p)
    return out


def _locks(directory):
    return sorted(p.name for p in Path(directory).iterdir()
                  if p.is_file() and p.name.endswith(LOCK_SUFFIX))


def _merge(out_dir, live=None):
    cmd = [sys.executable, str(SUPPORT), "merge-config",
           "--repo", str(ROOT / "upstreams.json"),
           "--out", str(Path(out_dir) / "upstreams.json")]
    if live is not None:
        cmd += ["--live", str(live)]
    return subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True,
                          timeout=120)


def _deploy(env):
    return subprocess.run(["sh", str(DEPLOY)], cwd=str(ROOT), env=env,
                          capture_output=True, text=True, timeout=300)


def _deploy_env(home, dst):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("AIO_DEPLOY_")}
    env["HOME"] = str(home)
    env["AIO_DEPLOY_DST"] = str(dst)
    return env


class MergeLockLifecycleTest(unittest.TestCase):
    """merge-config 的锁必须在离开前删除，且陈旧锁要被清理并记录。"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.out = self.dir / "upstreams.json"

    def tearDown(self):
        self.tmp.cleanup()

    def test_success_path_leaves_no_lock(self):
        proc = _merge(self.dir)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(_locks(self.dir), [])
        first = _sha(self.out)
        # 第二次：以第一次结果为在役配置，等价于二次部署
        proc = _merge(self.dir, live=self.out)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(_locks(self.dir), [])
        self.assertEqual(_sha(self.out), first, "两次合并结果必须逐字节一致")
        self.assertIn("cfg_merge diffs=0", proc.stdout)

    def test_failure_path_leaves_no_lock(self):
        self.out.write_text("{}", encoding="utf-8")
        bad = self.dir / "bad_live.json"
        bad.write_text("{not json", encoding="utf-8")
        proc = _merge(self.dir, live=bad)
        self.assertEqual(proc.returncode, 2)
        self.assertEqual(_locks(self.dir), [], "异常路径也必须删锁")

    def test_stale_lock_is_cleared_and_reported(self):
        stale = Path(str(self.out) + LOCK_SUFFIX)
        stale.write_bytes(b"")
        proc = _merge(self.dir)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(_locks(self.dir), [])
        self.assertIn("已清理陈旧锁", proc.stderr)
        self.assertIn(stale.name, proc.stderr)


class DeployIdempotencyTest(unittest.TestCase):
    """同一目标连跑两次 deploy：文件集与 sha 清单必须完全一致。"""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.home = base / "home"
        self.dst = base / "dst"
        self.home.mkdir()
        self.env = _deploy_env(self.home, self.dst)

    def tearDown(self):
        self.tmp.cleanup()

    def test_two_deploys_same_file_set_and_sha_without_lock(self):
        first = _deploy(self.env)
        self.assertEqual(first.returncode, 0, first.stderr + first.stdout)
        self.assertIn("files_deployed=1", first.stdout)
        snap1 = _snapshot(self.dst)
        self.assertEqual(_locks(self.dst), [])

        second = _deploy(self.env)
        self.assertEqual(second.returncode, 0, second.stderr + second.stdout)
        snap2 = _snapshot(self.dst)

        self.assertEqual(_locks(self.dst), [], "第二次部署后不得残留 *.merge.lock")
        self.assertEqual(set(snap1), set(snap2), "两次部署的文件集必须一致")
        self.assertEqual(snap1, snap2, "两次部署的逐文件 sha 必须一致")
        for name in PAYLOAD:
            self.assertIn(name, snap1, "部署载荷缺文件: %s" % name)
        self.assertEqual(sorted(PAYLOAD), sorted(snap2))

    def test_deploy_clears_stale_lock_left_by_old_version(self):
        self.assertEqual(_deploy(self.env).returncode, 0)
        stale = self.dst / ("upstreams.json" + LOCK_SUFFIX)
        stale.write_bytes(b"")
        proc = _deploy(self.env)
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        self.assertFalse(stale.exists(), "部署后目标目录不得保留陈旧锁")
        self.assertEqual(_locks(self.dst), [])
        self.assertIn("merge.lock", proc.stderr, "清理陈旧锁必须留痕，不静默")


if __name__ == "__main__":
    unittest.main()
