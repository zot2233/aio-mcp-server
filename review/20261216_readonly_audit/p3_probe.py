"""只读探针3：上游崩溃后的恢复（watchdog 5s + restart）与崩溃窗口内的调用表现。"""
import json, os, signal, socket, subprocess, sys, tempfile, time

ROOT = "/workspace/aio-mcp-server-vm59alxo"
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
    time.sleep(0.5)

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(30)
    s.connect(sock)
    f = s.makefile("rw", buffering=1, encoding="utf-8")
    buf = {"b": b""}
    rid = [0]

    def call(name="mock_echo", timeout=20):
        rid[0] += 1
        my = rid[0]
        f.write(json.dumps({"jsonrpc": "2.0", "id": my, "method": "tools/call",
                            "params": {"name": name, "arguments": {}}}) + "\n")
        f.flush()
        t0 = time.time()
        s.settimeout(timeout)
        while time.time() - t0 < timeout:
            try:
                data = s.recv(65536)
            except socket.timeout:
                return None, time.time() - t0
            if not data:
                return None, time.time() - t0
            buf["b"] += data
            while b"\n" in buf["b"]:
                line, buf["b"] = buf["b"].split(b"\n", 1)
                if not line.strip():
                    continue
                try:
                    m = json.loads(line)
                except Exception:
                    continue
                if m.get("id") == my:
                    return m, time.time() - t0
        return None, time.time() - t0

    m, dt = call()
    print("call1_ok=", bool(m and "result" in m), "dt=%.3f" % dt)

    kids = subprocess.run(["bash", "-c", f"pgrep -P {p.pid}"],
                          capture_output=True, text=True).stdout.split()
    print("server_children=", kids)

    m, dt = call("nope_tool")
    print("unknown_tool_error=", (m or {}).get("result", {}).get("structuredContent", {}).get("error", {}).get("code"))

    if kids:
        os.kill(int(kids[0]), signal.SIGKILL)
        print("killed upstream pid=", kids[0])
    t_kill = time.time()
    m, dt = call(timeout=25)
    res = (m or {}).get("result") or {}
    sc = res.get("structuredContent") or {}
    code = (sc.get("error") or {}).get("code")
    print("call_after_kill dt=%.3f ok=%s code=%s state=%s" %
          (dt, "result" in (m or {}) and not res.get("isError"), code, sc.get("state")))
    print("recovery_wall_s=%.2f" % (time.time() - t_kill))
    time.sleep(1)
    m2, dt2 = call(timeout=25)
    res2 = (m2 or {}).get("result") or {}
    print("call_retry_after_recovery ok=%s dt=%.3f" %
          (bool(m2 and not res2.get("isError")), dt2))
    kids2 = subprocess.run(["bash", "-c", f"pgrep -P {p.pid}"],
                           capture_output=True, text=True).stdout.split()
    print("children_after_recovery=", kids2)
    logf = os.path.join(d, "logs")
    lines = []
    for fn in os.listdir(logf):
        with open(os.path.join(logf, fn), errors="replace") as fh:
            lines += fh.read().splitlines()
    keys = [l for l in lines if ("restart" in l or "ready" in l or "reader exit" in l
                                 or "queue_done" in l)]
    print("log_tail=")
    for l in keys[-12:]:
        print("   ", l[:200])
    p.terminate()
    try:
        p.wait(timeout=10)
    except Exception:
        p.kill()


main()
