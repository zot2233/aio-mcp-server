"""只读探针2：慢读客户端下的调度器活性 + 下游线程数增长。

不修改仓库；在临时目录启动一份真实 server 子进程（mock 上游）。
"""
import json, os, socket, subprocess, sys, tempfile, threading, time

ROOT = "/workspace/aio-mcp-server-vm59alxo"
sys.path.insert(0, ROOT)
SERVER = os.path.join(ROOT, "server.py")

MOCK = r'''#!/usr/bin/env python3
import json, sys
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    m=json.loads(line)
    if "id" not in m: continue
    rid=m["id"]; meth=m.get("method")
    if meth=="initialize":
        send({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":"2024-11-05",
              "capabilities":{"tools":{}},"serverInfo":{"name":"mock","version":"0"}}})
    elif meth=="tools/list":
        send({"jsonrpc":"2.0","id":rid,"result":{"tools":[
            {"name":"echo","description":"echo","inputSchema":{"type":"object","properties":{}}}]}})
    elif meth=="tools/call":
        send({"jsonrpc":"2.0","id":rid,"result":{"content":[{"type":"text","text":"ok"}],"isError":False}})
    else:
        send({"jsonrpc":"2.0","id":rid,"error":{"code":-32601,"message":"unknown"}})
'''


def threads_of(pid):
    try:
        with open(f"/proc/{pid}/status") as f:
            for line in f:
                if line.startswith("Threads:"):
                    return int(line.split()[1])
    except Exception:
        pass
    return -1


def main():
    d = tempfile.mkdtemp()
    mock = os.path.join(d, "mock.py")
    open(mock, "w").write(MOCK)
    cfg = {"http": {"enabled": False},
           "settings": {"wait_limit_sec": 5, "process_tools_enabled": False,
                        "start_timeout_sec": 3, "restart_backoff_sec": 0.2,
                        "log_dir": os.path.join(d, "logs")},
           "upstreams": [{"name": "mock", "prefix": "mock_",
                          "command": sys.executable, "args": [mock],
                          "timeout_sec": 5, "enabled": True,
                          "queue": {"mode": "fifo", "max_concurrency": 1,
                                    "timeout_sec": 5, "priority": 5}}]}
    cfgp = os.path.join(d, "up.json")
    json.dump(cfg, open(cfgp, "w"))
    sock = os.path.join(d, "s.sock")
    p = subprocess.Popen([sys.executable, SERVER, "--config", cfgp, "--socket", sock,
                          "--log-dir", os.path.join(d, "logs")],
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    end = time.time() + 20
    while time.time() < end and not os.path.exists(sock):
        time.sleep(0.05)
    print("server pid=", p.pid, "threads_baseline=", threads_of(p.pid))

    def conn():
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(30)
        s.connect(sock)
        return s, s.makefile("rw", buffering=1, encoding="utf-8")

    # A：只发不读（慢客户端）
    sa, fa = conn()
    N = 200
    for i in range(N):
        fa.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call",
                             "params": {"name": "mock_echo", "arguments": {},
                                        "_meta": {"progressToken": f"tok{i}"}}}) + "\n")
    fa.flush()
    time.sleep(1.0)
    peak = threads_of(p.pid)
    print("threads_after_%d_calls=%d" % (N, peak))

    # B：正常客户端，观察是否被 A 拖住
    sb, fb = conn()
    t0 = time.time()
    fb.write(json.dumps({"jsonrpc": "2.0", "id": 999, "method": "tools/call",
                         "params": {"name": "mock_echo", "arguments": {},
                                    "_meta": {"progressToken": "tokB"}}}) + "\n")
    fb.flush()
    got = None
    sb.settimeout(15)
    buf = b""
    while time.time() - t0 < 15:
        try:
            data = sb.recv(65536)
        except socket.timeout:
            break
        if not data:
            break
        buf += data
        for line in buf.split(b"\n"):
            if not line.strip():
                continue
            try:
                m = json.loads(line)
            except Exception:
                continue
            if m.get("id") == 999 and ("result" in m or "error" in m):
                got = m
                break
        if got:
            break
    print("clientB_latency_s=%.3f got=%s" % (time.time() - t0, bool(got)))
    if got and "result" in got:
        sc = (got["result"] or {}).get("structuredContent") or {}
        print("clientB_state=", sc.get("state"), "ticket=", sc.get("ticket"))

    # 统计 A 连接上是否有响应（说明 outbox 没被永久堵死）
    sa.settimeout(2)
    total = 0
    try:
        while True:
            d2 = sa.recv(1 << 20)
            if not d2:
                break
            total += len(d2)
    except socket.timeout:
        pass
    print("clientA_bytes_received=", total)
    print("threads_final=", threads_of(p.pid))
    p.terminate()
    try:
        p.wait(timeout=10)
    except Exception:
        p.kill()
    err = p.stderr.read() if p.stderr else ""
    print("stderr_tail=", err[-600:].replace("\n", " | "))


main()
