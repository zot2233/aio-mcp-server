#!/usr/bin/env python3
"""A-4 复现：同一 id 的合法重试被 shim.failed 表吞掉。

假 hub 行为：
  第 1 条连接：读到请求后直接断开、不回包（模拟 hub 重启/断流）；
  第 2 条连接：读到请求后正常回 result。
客户端行为：连接断开后，用「同一个 id」重发该请求（MCP 客户端常见重试策略）。
预期（缺陷）：客户端只收到 1 条 -32000 connection lost，重试的 result 永远不到。
"""
import json
import os
import socket
import sys
import tempfile
import threading
import time

SOCK = sys.argv[1]
REPO = sys.argv[2]
SHIM = os.path.join(REPO, "shim.py")

ready = threading.Event()


def serve():
    if os.path.exists(SOCK):
        os.unlink(SOCK)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(SOCK)
    srv.listen(4)
    ready.set()
    n = 0
    while n < 2:
        conn, _ = srv.accept()
        n += 1
        f = conn.makefile("rwb", buffering=0)
        line = f.readline()
        if not line:
            conn.close()
            continue
        if n == 1:
            f.close()
            conn.close()          # 第 1 条：静默断开
            continue
        req = json.loads(line)
        f.write((json.dumps({"jsonrpc": "2.0", "id": req.get("id"),
                             "result": {"content": [{"type": "text",
                                                     "text": "RETRY_OK"}],
                                        "isError": False}}) + "\n").encode())
        time.sleep(0.5)
        conn.close()
    srv.close()


def main():
    threading.Thread(target=serve, daemon=True).start()
    ready.wait(5)
    import subprocess
    env = dict(os.environ, AIO_MCP_SOCK=SOCK)
    p = subprocess.Popen([sys.executable, SHIM], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    req = b'{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}\n'
    p.stdin.write(req)
    p.stdin.flush()
    time.sleep(3.0)          # 等第 1 条连接断开 + shim 回到 -32000
    p.stdin.write(req)       # 同一个 id 重试
    p.stdin.flush()
    time.sleep(3.0)
    try:
        out, err = p.communicate(timeout=10)
    except subprocess.TimeoutExpired:
        p.kill()
        out, err = p.communicate()
    lines = [x for x in out.decode("utf-8", "replace").splitlines() if x.strip()]
    print("stdout_frames=%d" % len(lines))
    for x in lines:
        print("  frame:", x[:160])
    print("stderr_tail:", err.decode("utf-8", "replace").strip().splitlines()[-2:])
    ok = any('"RETRY_OK"' in x for x in lines)
    print("retry_result_delivered=%s" % ok)
    print("VERDICT: BUG PRESENT (同 id 重试的终答被 failed 表丢弃)"
          if not ok else "VERDICT: fixed")


if __name__ == "__main__":
    main()
