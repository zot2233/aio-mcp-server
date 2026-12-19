#!/usr/bin/env python3
"""A-3 复现：hub 完全不可达时，带 id 的请求既没有终答也没有错误帧（静默丢失）。

shim 连不上 socket（connect 15s 超时）后保持常驻；随后 stdin 收到一条带 id 的
请求，shim 再次 connect(10) 失败 → break → 该 id 从未登记、也从未 fail_pending。
客户端只能靠自己超时。
"""
import os
import subprocess
import sys
import time

REPO = sys.argv[1]
SHIM = os.path.join(REPO, "shim.py")
SOCK = "/tmp/aio-spec-a3-nonexistent.sock"
if os.path.exists(SOCK):
    os.unlink(SOCK)

env = dict(os.environ, AIO_MCP_SOCK=SOCK)
p = subprocess.Popen([sys.executable, SHIM], stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
req = b'{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{}}\n'
time.sleep(16.0)            # 等 Bridge.__init__ 的 connect(15) 走完
p.stdin.write(req)
p.stdin.flush()
time.sleep(12.0)            # 等 send_line 内的 connect(10) 走完
try:
    out, err = p.communicate(timeout=10)
except subprocess.TimeoutExpired:
    p.kill()
    out, err = p.communicate()

lines = [x for x in out.decode("utf-8", "replace").splitlines() if x.strip()]
print("stdout_frames=%d (期望 1 条 id=7 的 -32000 错误帧)" % len(lines))
for x in lines:
    print("  frame:", x[:160])
print("stderr:", " | ".join(err.decode("utf-8", "replace").strip().splitlines()))
has_terminal = any('"id":7' in x or '"id": 7' in x for x in lines)
print("terminal_frame_for_id7=%s" % has_terminal)
print("VERDICT: BUG PRESENT (带 id 请求在 hub 不可达时无终帧)"
      if not has_terminal else "VERDICT: fixed")
