#!/usr/bin/env python3
"""Isolated Unix-socket smoke for lifecycle and audit identity.

Creates its own temp config/socket/log dir and a tiny mock upstream. Never
touches the production socket or configuration.
"""
import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]

MOCK = r'''
import json, sys
for line in sys.stdin:
    try: m = json.loads(line)
    except Exception: continue
    if "id" not in m: continue
    rid = m["id"]; method = m.get("method")
    if method == "initialize":
        result = {"protocolVersion": "2024-11-05", "capabilities": {},
                  "serverInfo": {"name": "mock", "version": "1"}}
    elif method == "tools/list":
        result = {"tools": [{"name": "ping", "description": "p",
                             "inputSchema": {"type": "object"}}]}
    else:
        result = {"content": [{"type": "text", "text": "pong"}],
                  "isError": False}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": rid,
                                 "result": result}) + "\n")
    sys.stdout.flush()
'''


def wait_sock(path, proc, timeout=12):
    end = time.time() + timeout
    while time.time() < end:
        if proc.poll() is not None:
            raise RuntimeError("server exited: " + proc.stderr.read()[-2000:])
        if os.path.exists(path):
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(path)
                s.close()
                return
            except OSError:
                pass
        time.sleep(0.1)
    raise RuntimeError("socket timeout")


def call(sock_path, mid, method, params=None):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(15)
    s.connect(sock_path)
    f = s.makefile("rw", encoding="utf-8", buffering=1)
    f.write(json.dumps({"jsonrpc": "2.0", "id": mid, "method": method,
                        "params": params or {}}) + "\n")
    while True:
        line = f.readline()
        if not line:
            raise RuntimeError("connection closed")
        msg = json.loads(line)
        if msg.get("id") == mid and ("result" in msg or "error" in msg):
            f.close()
            s.close()
            return msg


def main():
    with tempfile.TemporaryDirectory(prefix="aio-lifecycle-e2e-") as d:
        mock = os.path.join(d, "mock.py")
        pathlib.Path(mock).write_text(MOCK, encoding="utf-8")
        logs = os.path.join(d, "logs")
        cfg = {
            "http": {"enabled": False},
            "settings": {"wait_limit_sec": 5, "process_tools_enabled": False,
                         "start_timeout_sec": 3, "restart_backoff_sec": 0.2,
                         "log_dir": logs},
            "upstreams": [{"name": "mock", "prefix": "mock_",
                           "command": sys.executable, "args": [mock],
                           "timeout_sec": 2, "enabled": True,
                           "queue": {"mode": "fifo", "max_concurrency": 1}}],
        }
        cfg_path = os.path.join(d, "upstreams.json")
        pathlib.Path(cfg_path).write_text(json.dumps(cfg), encoding="utf-8")
        sock = os.path.join(d, "server.sock")
        proc = subprocess.Popen(
            [sys.executable, str(ROOT / "server.py"), "--config", cfg_path,
             "--socket", sock, "--log-dir", logs],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        try:
            wait_sock(sock, proc)
            time.sleep(1.0)
            r1 = call(sock, 1, "admin/set_error_policy",
                      {"consecutive_failure_threshold": 2,
                       "actor": "forged-root"})
            assert "result" in r1, r1
            r2 = call(sock, 2, "admin/set_enabled",
                      {"upstream": "mock", "enabled": False})
            assert r2["result"]["enabled"] is False, r2
            r3 = call(sock, 3, "admin/set_enabled",
                      {"upstream": "mock", "enabled": True})
            assert r3["result"]["enabled"] is True, r3
            time.sleep(0.5)
            r4 = call(sock, 4, "tools/call",
                      {"name": "mock_ping", "arguments": {}})
            assert "result" in r4 and not r4["result"].get("isError"), r4
            log_path = os.path.join(
                logs, "aio-mcp-%s.log" % time.strftime("%Y%m%d"))
            lines = pathlib.Path(log_path).read_text(encoding="utf-8")
            assert "actor=uid:%d" % os.getuid() in lines, "uid actor missing"
            assert "forged-root" not in lines, "forged actor was trusted"
            print("PASS: uid audit, stop/start, tool call after resume")
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)


if __name__ == "__main__":
    main()
