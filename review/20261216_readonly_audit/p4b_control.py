"""R2 补充：对照组。同一负载下比较「A 持续读」与「A 不读导致缓冲填满」两种情况下
B 的时延与 queue_done 吞吐，用来把「排队等待」和「调度线程被写阻塞」分开。

用法：python3 p4b_control.py control|saturate
"""
import json, os, shutil, socket, subprocess, sys, threading, time

ROOT = "/workspace/aio-mcp-server-vm59alxo"
SERVER = os.path.join(ROOT, "server.py")
MODE = sys.argv[1] if len(sys.argv) > 1 else "control"
OUT = "/tmp/aiomcp_probe/r2b-" + MODE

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


def cnt(paths, needle):
    n = 0
    for p in paths:
        with open(p, errors="replace") as f:
            n += sum(1 for line in f if needle in line)
    return n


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
paths = [os.path.join(logdir, f) for f in os.listdir(logdir)]

sa = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sa.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2048)
sa.settimeout(30)
sa.connect(sock)
print("mode=%s clientA_SO_RCVBUF=%d" % (MODE, sa.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)))

stop_drain = threading.Event()
drained = {"bytes": 0}


def drain():
    while not stop_drain.is_set():
        try:
            c = sa.recv(1 << 20)
        except socket.timeout:
            continue
        except OSError:
            return
        if not c:
            return
        drained["bytes"] += len(c)


if MODE == "control":
    threading.Thread(target=drain, daemon=True).start()

fa = sa.makefile("rw", buffering=1, encoding="utf-8")
N = 300
t_burst = time.time()
for i in range(N):
    fa.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": "tools/call",
                         "params": {"name": "mock_echo", "arguments": {},
                                    "_meta": {"progressToken": "t%d" % i}}}) + "\n")
fa.flush()
print("burst_sent_n=%d elapsed_ms=%.0f" % (N, (time.time() - t_burst) * 1000))
time.sleep(1.5)
d1 = cnt(paths, "queue_done")
dr1 = cnt(paths, "dropped progress frames")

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
time.sleep(1.0)
d2 = cnt(paths, "queue_done")
dr2 = cnt(paths, "dropped progress frames")
stop_drain.set()
print("clientB_latency_s=%.3f ok=%s" % (lat, bool(got)))
print("queue_done: t1.5=%d t2.5=%d delta=%d (jobs/s=%.0f)" % (d1, d2, d2 - d1, d2 - d1))
print("dropped_progress_log_lines: t1.5=%d final=%d" % (dr1, dr2))
print("drained_bytes=%d" % drained["bytes"])
p.terminate()
try:
    p.wait(timeout=10)
except Exception:
    p.kill()
print("log=%s" % paths[0])
