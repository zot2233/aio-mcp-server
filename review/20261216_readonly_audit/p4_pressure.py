"""R2 加压探针：把下游 socket 收缓冲压到很小 + 不读，触发 Outbox 填满/丢帧，
再测另一客户端的时延，检验调度线程是否被写阻塞拖住。

只读探针：不修改仓库；日志与临时目录均在 /tmp。
"""
import json, os, shutil, socket, subprocess, sys, tempfile, time

ROOT = "/workspace/aio-mcp-server-vm59alxo"
SERVER = os.path.join(ROOT, "server.py")
OUT = "/tmp/aiomcp_probe/r2"

MOCK = r'''#!/usr/bin/env python3
import json, sys
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    m = json.loads(line)
    if "id" not in m: continue
    rid = m["id"]; meth = m.get("method")
    if meth == "initialize":
        send({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":"2024-11-05",
              "capabilities":{"tools":{}},"serverInfo":{"name":"mock","version":"0"}}})
    elif meth == "tools/list":
        send({"jsonrpc":"2.0","id":rid,"result":{"tools":[
            {"name":"echo","description":"echo","inputSchema":{"type":"object","properties":{}}}]}})
    elif meth == "tools/call":
        send({"jsonrpc":"2.0","id":rid,"result":{"content":[{"type":"text","text":"ok"}],"isError":False}})
    else:
        send({"jsonrpc":"2.0","id":rid,"error":{"code":-32601,"message":"unknown"}})
'''


def log_paths(d):
    return [os.path.join(d, f) for f in sorted(os.listdir(d))] if os.path.isdir(d) else []


def grep_count(paths, needle):
    n = 0
    for p in paths:
        with open(p, errors="replace") as f:
            n += sum(1 for line in f if needle in line)
    return n


def main():
    shutil.rmtree(OUT, ignore_errors=True)
    os.makedirs(OUT, exist_ok=True)
    logdir = os.path.join(OUT, "logs")
    d = os.path.join(OUT, "run")
    os.makedirs(d, exist_ok=True)
    mock = os.path.join(d, "mock.py")
    open(mock, "w").write(MOCK)
    cfg = {"http": {"enabled": False},
           "settings": {"wait_limit_sec": 5, "process_tools_enabled": False,
                        "start_timeout_sec": 3, "restart_backoff_sec": 0.2,
                        "log_dir": logdir},
           "upstreams": [{"name": "mock", "prefix": "mock_",
                          "command": sys.executable, "args": [mock],
                          "timeout_sec": 5, "enabled": True,
                          "queue": {"mode": "fifo", "max_concurrency": 1,
                                    "timeout_sec": 5, "priority": 5}}]}
    cfgp = os.path.join(d, "up.json")
    json.dump(cfg, open(cfgp, "w"))
    sock = os.path.join(d, "s.sock")
    p = subprocess.Popen([sys.executable, SERVER, "--config", cfgp, "--socket", sock,
                          "--log-dir", logdir],
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    end = time.time() + 25
    while time.time() < end and not os.path.exists(sock):
        time.sleep(0.05)
    time.sleep(0.4)

    # A：极小接收缓冲 + 完全不读
    sa = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sa.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2048)
    sa.settimeout(30)
    sa.connect(sock)
    print("clientA_SO_RCVBUF=%d" % sa.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF))

    fa = sa.makefile("rw", buffering=1, encoding="utf-8")
    N = 300
    t_burst = time.time()
    for i in range(N):
        fa.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call",
                             "params": {"name": "mock_echo", "arguments": {},
                                        "_meta": {"progressToken": "tok%d" % i}}}) + "\n")
    fa.flush()
    print("burst_sent_n=%d elapsed_ms=%.0f" % (N, (time.time() - t_burst) * 1000))

    time.sleep(1.5)
    paths = log_paths(logdir)
    dropped = grep_count(paths, "dropped progress frames")
    done_before = grep_count(paths, "queue_done")
    print("AT_T+1.5s log=%s" % paths)
    print("AT_T+1.5s dropped_log_lines=%d queue_done_lines=%d" % (dropped, done_before))

    # B：另一个正常客户端，测端到端时延
    sb = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sb.settimeout(20)
    sb.connect(sock)
    fb = sb.makefile("rw", buffering=1, encoding="utf-8")
    t0 = time.time()
    fb.write(json.dumps({"jsonrpc": "2.0", "id": 99999, "method": "tools/call",
                         "params": {"name": "mock_echo", "arguments": {},
                                    "_meta": {"progressToken": "tokB"}}}) + "\n")
    fb.flush()
    got = None
    buf = b""
    while time.time() - t0 < 20:
        try:
            data = sb.recv(65536)
        except socket.timeout:
            break
        if not data:
            break
        buf += data
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            if not line.strip():
                continue
            try:
                m = json.loads(line)
            except Exception:
                continue
            if m.get("id") == 99999 and ("result" in m or "error" in m):
                got = m
                break
        if got:
            break
    lat = time.time() - t0
    sc = ((got or {}).get("result") or {}).get("structuredContent") or {}
    print("clientB_latency_s=%.3f ok=%s state=%s" %
          (lat, bool(got and not (got.get("result") or {}).get("isError")), sc.get("state")))

    time.sleep(1.0)
    done_after = grep_count(paths, "queue_done")
    dropped_after = grep_count(paths, "dropped progress frames")
    print("AT_T+2.5s queue_done_lines=%d (+%d) dropped_log_lines=%d (+%d)" %
          (done_after, done_after - done_before, dropped_after, dropped_after - dropped))

    # 放开 A，读掉积压，确认连接未被写超时打断
    sa.settimeout(3)
    total = 0
    aborted = False
    try:
        while True:
            chunk = sa.recv(1 << 20)
            if not chunk:
                aborted = True
                break
            total += len(chunk)
    except socket.timeout:
        pass
    print("clientA_bytes_after_drain=%d saw_eof=%s" % (total, aborted))
    print("final_dropped_log_lines=%d" % grep_count(paths, "dropped progress frames"))
    p.terminate()
    try:
        p.wait(timeout=10)
    except Exception:
        p.kill()
    print("logs=", paths)


main()
