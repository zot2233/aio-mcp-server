#!/usr/bin/env python3
"""aio-mcp 验收：双客户端 FIFO、progress、跨上游并行、故障隔离、工具集对齐。"""
import argparse
import glob
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time

BASE = os.path.dirname(os.path.abspath(__file__))
SHIM = os.path.join(BASE, "shim.py")
HUB = os.path.join(BASE, "server.py")
DEFAULT_SOCK = os.path.join(HOME, ".config/aisandbox/aio-mcp/server.sock")
DEFAULT_LOG_DIR = os.path.expanduser(
    "~/Library/Mobile Documents/com~apple~CloudDocs/AISandbox/AI_sync/logs/aio-mcp")
MACREMOTE_TOOLS = os.path.expanduser("~/Library/Application Support/MacRemote/tools.json")


class Client:
    def __init__(self, tag, sock, timeout=20):
        env = os.environ.copy()
        env["AIO_MCP_SOCK"] = sock
        self.tag = tag
        self.p = subprocess.Popen(
            [sys.executable, SHIM], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, text=True, bufsize=1, env=env,
        )
        self.lock = threading.Lock()
        self.send_lock = threading.Lock()
        self.responses = {}
        self.notes = []
        self.tools = []
        self.reader = threading.Thread(target=self._reader, daemon=True)
        self.reader.start()
        self.send({"jsonrpc": "2.0", "id": 0, "method": "initialize",
                   "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                              "clientInfo": {"name": tag, "version": "0"}}})
        if not self.wait(0, timeout):
            raise RuntimeError(f"{tag} initialize timeout")
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
        self.send({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}})
        msg = self.wait(1, timeout)
        if not msg:
            raise RuntimeError(f"{tag} tools/list timeout")
        self.tools = (msg.get("result") or {}).get("tools") or []

    def _reader(self):
        for line in self.p.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except Exception:
                continue
            if msg.get("method") == "notifications/progress":
                with self.lock:
                    self.notes.append((time.time(), msg))
            elif "id" in msg:
                with self.lock:
                    self.responses[msg["id"]] = msg

    def send(self, obj):
        try:
            with self.send_lock:
                self.p.stdin.write(json.dumps(obj) + "\n")
                self.p.stdin.flush()
        except Exception:
            pass

    def wait(self, mid, timeout):
        end = time.time() + timeout
        while time.time() < end:
            with self.lock:
                msg = self.responses.pop(mid, None)
            if msg is not None:
                return msg
            if self.p.poll() is not None:
                return None
            time.sleep(0.02)
        return None

    def call(self, mid, name, args=None, token=None, timeout=120):
        params = {"name": name, "arguments": args or {}}
        if token:
            params["_meta"] = {"progressToken": token}
        t0 = time.time()
        self.send({"jsonrpc": "2.0", "id": mid, "method": "tools/call", "params": params})
        msg = self.wait(mid, timeout)
        return msg, t0, time.time()

    def close(self):
        try:
            self.p.terminate()
        except Exception:
            pass


def ok(msg):
    return bool(msg) and not ((msg.get("result") or {}).get("isError"))


def text(msg, n=160):
    try:
        return " ".join(x.get("text", "") for x in msg["result"]["content"])[:n]
    except Exception:
        return json.dumps(msg, ensure_ascii=False)[:n]


def read_log_lines(log_dir, since):
    out = []
    for p in sorted(glob.glob(os.path.join(log_dir, "aio-mcp-*.log"))):
        try:
            with open(p, encoding="utf-8", errors="replace") as f:
                for line in f:
                    m = re.match(r"\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\]", line)
                    if not m:
                        continue
                    ts = time.mktime(time.strptime(m.group(1), "%Y-%m-%d %H:%M:%S.%f"))
                    if ts >= since:
                        out.append((ts, line))
        except OSError:
            pass
    return out


def started_notes(client, token):
    with client.lock:
        notes = list(client.notes)
    return [(ts, n) for ts, n in notes
            if (n.get("params") or {}).get("progressToken") == token]


def test_smoke(sock, expected=None):
    c = Client("smoke", sock)
    names = [t.get("name") for t in c.tools]
    detail = {"tools": len(names), "expected": expected}
    passed = True
    if expected is not None and len(names) != expected:
        passed = False
        detail["error"] = f"tool count {len(names)} != {expected}"
    r1, _, _ = c.call(10, "motrix_list_downloads", {})
    r2, _, _ = c.call(11, "desktop_commander_list_directory", {"path": "/tmp"})
    detail["motrix"] = text(r1, 120)
    detail["dc"] = text(r2, 120)
    if not ok(r1) or not ok(r2):
        passed = False
    c.close()
    return passed, detail


def test_dual_fifo(sock, log_dir):
    c1, c2 = Client("A", sock), Client("B", sock)
    rows = []
    lock = threading.Lock()
    t_start = time.time()

    def worker(c, base):
        for i in range(3):
            token = f"{c.tag}-{i}"
            msg, t0, t1 = c.call(base + i, "desktop_commander_start_process",
                                 {"command": "sleep 2", "timeout_ms": 15000}, token=token)
            with lock:
                rows.append({"client": c.tag, "i": i, "ok": ok(msg),
                             "t0": t0, "t1": t1, "detail": text(msg, 100)})

    ths = [threading.Thread(target=worker, args=(c1, 100)),
           threading.Thread(target=worker, args=(c2, 200))]
    for t in ths:
        t.start()
    for t in ths:
        t.join()
    c1.close(); c2.close()

    events = read_log_lines(log_dir, t_start - 1)
    starts, dones = {}, []
    for ts, line in events:
        m = re.search(r"start up=desktop-commander tool=start_process ticket=(\d+)", line)
        if m:
            starts[int(m.group(1))] = ts
        m = re.search(r"done up=desktop-commander tool=start_process ticket=(\d+)", line)
        if m:
            dones.append((ts, int(m.group(1))))
    dones.sort()
    intervals = [(ticket, starts.get(ticket), ts) for ts, ticket in dones if ticket in starts]
    overlap = []
    for i in range(1, len(intervals)):
        _, _, prev_end = intervals[i - 1]
        ticket, start, _ = intervals[i]
        if prev_end is not None and start is not None and start + 0.05 < prev_end:
            overlap.append((intervals[i - 1][0], ticket))
    ticket_order = [x[1] for x in dones]
    fifo_ok = ticket_order == sorted(ticket_order)
    passed = (all(r["ok"] for r in rows) and len(rows) == 6
              and not overlap and fifo_ok and len(intervals) >= 6)
    detail = {"calls": len(rows), "ok": sum(1 for r in rows if r["ok"]),
              "intervals": len(intervals), "overlap": overlap,
              "ticket_order": ticket_order, "fifo_ok": fifo_ok,
              "dur": [round(r["t1"] - r["t0"], 2) for r in rows]}
    return passed, detail


def test_progress(sock):
    c = Client("P", sock)
    rows = {}
    t_start = time.time()

    def go(i):
        token = f"p{i}"
        msg, t0, t1 = c.call(300 + i, "desktop_commander_start_process",
                             {"command": "sleep 3", "timeout_ms": 20000}, token=token)
        rows[token] = (ok(msg), t0, t1)

    ths = [threading.Thread(target=go, args=(i,)) for i in range(3)]
    for t in ths:
        t.start()
    for t in ths:
        t.join()
    frames = {}
    for token in rows:
        fs = started_notes(c, token)
        frames[token] = [
            {"position": (n["params"].get("_meta") or {}).get("position"),
             "eta": (n["params"].get("_meta") or {}).get("eta_sec"),
             "msg": n["params"].get("message")}
            for _, n in fs
        ]
    c.close()
    pos = [f["position"] for fs in frames.values() for f in fs
           if isinstance(f.get("position"), int) and f["position"] > 0]
    eta = [f["eta"] for fs in frames.values() for f in fs
           if isinstance(f.get("eta"), (int, float))]
    queued = [p for p in pos if p > 1]
    monotonic = True
    for fs in frames.values():
        seq = [f["position"] for f in fs if isinstance(f.get("position"), int) and f["position"] > 0]
        if seq != sorted(seq, reverse=True):
            monotonic = False
    passed = (all(v[0] for v in rows.values()) and bool(queued)
              and bool(eta) and monotonic)
    detail = {"calls": len(rows), "frames": frames, "queued_positions": queued,
              "eta_nonzero": bool([x for x in eta if x and x > 0]),
              "monotonic": monotonic, "elapsed": round(time.time() - t_start, 2)}
    return passed, detail


def test_cross(sock):
    c = Client("X", sock)
    res = {}

    def dc():
        msg, t0, t1 = c.call(400, "desktop_commander_start_process",
                             {"command": "sleep 3", "timeout_ms": 20000}, token="x-dc")
        res["dc"] = (ok(msg), t0, t1, text(msg, 80))

    def mo():
        time.sleep(0.5)
        msg, t0, t1 = c.call(401, "motrix_list_downloads", {}, token="x-mo")
        res["mo"] = (ok(msg), t0, t1, text(msg, 80))

    t1 = threading.Thread(target=dc)
    t2 = threading.Thread(target=mo)
    t1.start(); t2.start(); t1.join(); t2.join()
    c.close()
    started_while_dc = res["mo"][1] < res["dc"][2] - 0.5
    passed = all(v[0] for v in res.values()) and started_while_dc
    detail = {k: {"ok": v[0], "start": round(v[1], 3), "end": round(v[2], 3),
                  "text": v[3]} for k, v in res.items()}
    detail["started_while_dc_running"] = started_while_dc
    return passed, detail


def _find_child(server_pid, needle):
    try:
        out = subprocess.run(["ps", "-axo", "pid=,ppid=,command="],
                             capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return None
    for line in out.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3:
            continue
        pid, ppid, cmd = parts
        if str(server_pid) == ppid and needle in cmd:
            try:
                return int(pid)
            except ValueError:
                pass
    return None


def test_fault():
    tmp = tempfile.mkdtemp(prefix="aio-mcp-fault-")
    log_dir = os.path.join(tmp, "logs")
    sock = os.path.join(tmp, "server.sock")
    with open(os.path.join(BASE, "upstreams.json"), encoding="utf-8") as f:
        base_cfg = json.load(f)
    specs = {s["name"]: s for s in base_cfg["upstreams"]}
    cfg = {
        "settings": {"wait_limit_sec": 30, "default_eta_sec": 8,
                     "start_timeout_sec": 5, "restart_backoff_sec": 2,
                     "process_concurrency": 4, "process_tools_enabled": False,
                     "log_dir": log_dir},
        "upstreams": [
            dict(specs["desktop-commander"]),
            dict(specs["sop-minimal-fix"]),
            {"name": "bad", "prefix": "bad_", "command": "/nonexistent/mcp-bad",
             "args": [], "timeout_sec": 5, "enabled": True},
        ],
    }
    cfg_path = os.path.join(tmp, "upstreams.json")
    with open(cfg_path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    proc = subprocess.Popen([sys.executable, HUB, "--config", cfg_path, "--socket", sock,
                             "--log-dir", log_dir],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    c = None
    try:
        end = time.time() + 30
        while time.time() < end and not os.path.exists(sock):
            time.sleep(0.2)
        c = Client("fault", sock, timeout=30)
        names = [t.get("name") for t in c.tools]
        has_dc = "desktop_commander_list_directory" in names
        has_sop = "sop_minimal_fix_get_sop_minimal_fixes" in names
        has_bad = any(n.startswith("bad_") for n in names)
        r1, _, _ = c.call(500, "desktop_commander_list_directory", {"path": "/tmp"})
        dc_pid = _find_child(proc.pid, "desktop-commander")
        killed = False
        if dc_pid:
            try:
                os.kill(dc_pid, 9)
                killed = True
            except OSError:
                pass
        time.sleep(0.5)
        r2, _, _ = c.call(501, "sop_minimal_fix_get_sop_minimal_fixes", {})
        healthy_after_kill = ok(r2)
        recovered = False
        deadline = time.time() + 30
        while time.time() < deadline:
            r3, _, _ = c.call(502, "desktop_commander_list_directory", {"path": "/tmp"}, timeout=10)
            if ok(r3):
                recovered = True
                break
            time.sleep(1)
        passed = (has_dc and has_sop and not has_bad and ok(r1)
                  and killed and healthy_after_kill and recovered)
        return passed, {"tools": len(names), "has_dc": has_dc, "has_sop": has_sop,
                        "has_bad": has_bad, "dc_first": ok(r1), "dc_pid": dc_pid,
                        "killed": killed, "healthy_after_kill": healthy_after_kill,
                        "recovered": recovered}
    finally:
        if c:
            c.close()
        try:
            proc.terminate(); proc.wait(timeout=5)
        except Exception:
            try: proc.kill()
            except Exception: pass


def test_parity(sock):
    with open(MACREMOTE_TOOLS, encoding="utf-8") as f:
        expected = {t["id"] for t in json.load(f)}
    c = Client("parity", sock)
    names = {t.get("name") for t in c.tools}
    c.close()
    extra = names - expected
    missing = expected - names
    passed = not missing and extra == {"aio_task_status", "aio_queue_stats"}
    return passed, {"admin_tools": len(names), "expected": len(expected),
                    "missing": sorted(missing)[:10], "extra": sorted(extra)[:10]}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", choices=["stage1", "stage2", "full"], default="stage1")
    ap.add_argument("--socket", default=DEFAULT_SOCK)
    ap.add_argument("--log-dir", default=DEFAULT_LOG_DIR)
    ap.add_argument("--json-out", default="")
    args = ap.parse_args()

    results = {}
    if args.suite == "stage1":
        results["smoke"] = test_smoke(args.socket, expected=37)
        results["dual_fifo"] = test_dual_fifo(args.socket, args.log_dir)
        results["progress"] = test_progress(args.socket)
        results["cross"] = test_cross(args.socket)
        results["fault"] = test_fault()
    elif args.suite == "stage2":
        results["smoke"] = test_smoke(args.socket, expected=None)
        results["fault"] = test_fault()
    else:
        results["smoke"] = test_smoke(args.socket, expected=126)
        results["dual_fifo"] = test_dual_fifo(args.socket, args.log_dir)
        results["progress"] = test_progress(args.socket)
        results["cross"] = test_cross(args.socket)
        results["fault"] = test_fault()
        results["parity"] = test_parity(args.socket)

    all_pass = True
    for name, (passed, detail) in results.items():
        all_pass = all_pass and passed
        print(f"[{'PASS' if passed else 'FAIL'}] {name}: {json.dumps(detail, ensure_ascii=False)}")
    if args.json_out:
        out = {"at": time.strftime("%Y-%m-%d %H:%M:%S"),
               "socket": args.socket, "suite": args.suite,
               "results": {k: {"pass": v[0], "detail": v[1]} for k, v in results.items()}}
        os.makedirs(os.path.dirname(os.path.abspath(args.json_out)), exist_ok=True)
        with open(args.json_out, "w", encoding="utf-8") as f:
            json.dump(out, f, ensure_ascii=False, indent=2)
    return 0 if all_pass else 1


if __name__ == "__main__":
    sys.exit(main())
