#!/usr/bin/env python3
"""aio-mcp-shim v2：把 aio-mcp 的 Unix socket 暴露成 stdio MCP server。

- server 未启动时尝试 launchctl kickstart 一次，并重试连接。
- server 重启导致连接断开时，下一条请求会自动重连；在途请求可能丢失（客户端超时后重试）。
"""
import os
import socket
import subprocess
import sys
import threading
import time

HOME = os.path.expanduser("~")
DEFAULT_SOCK = os.path.join(HOME, ".config/aisandbox/aio-mcp/server.sock")
SOCK = os.environ.get("AIO_MCP_SOCK", DEFAULT_SOCK)
LABEL = "com.aisandbox.aio-mcp"


def kickstart():
    if SOCK != DEFAULT_SOCK:
        return
    try:
        subprocess.run(
            ["launchctl", "kickstart", "-k", f"gui/{os.getuid()}/{LABEL}"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
        )
    except Exception:
        pass


class Bridge:
    def __init__(self):
        self.sock = None
        self.lock = threading.Lock()
        self.stop = False
        self.connect(15)
        self.reader = threading.Thread(target=self.read_loop, daemon=True)
        self.reader.start()

    def connect(self, timeout):
        end = time.time() + timeout
        first = True
        while time.time() < end:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.connect(SOCK)
                self.sock = s
                return True
            except OSError:
                try:
                    s.close()
                except Exception:
                    pass
                if first:
                    kickstart()
                    first = False
                time.sleep(0.5)
        return False

    def close(self):
        s = self.sock
        self.sock = None
        if s is not None:
            try:
                s.close()
            except Exception:
                pass

    def send_line(self, line):
        with self.lock:
            for _ in range(2):
                if self.sock is None:
                    if not self.connect(10):
                        return False
                try:
                    self.sock.sendall(line)
                    return True
                except OSError:
                    self.close()
            return False

    def read_loop(self):
        buf = b""
        while not self.stop:
            s = self.sock
            if s is None:
                time.sleep(0.2)
                continue
            try:
                data = s.recv(65536)
            except OSError:
                data = b""
            if not data:
                self.close()
                time.sleep(0.3)
                continue
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                try:
                    sys.stdout.buffer.write(line + b"\n")
                    sys.stdout.buffer.flush()
                except Exception:
                    return


def main():
    b = Bridge()
    if b.sock is None:
        sys.stderr.write(f"aio-mcp 连接失败：{SOCK}\n")
        sys.exit(1)
    try:
        for line in sys.stdin.buffer:
            if not line.strip():
                continue
            if not line.endswith(b"\n"):
                line += b"\n"
            if not b.send_line(line):
                sys.exit(1)
    finally:
        b.stop = True
        b.close()


if __name__ == "__main__":
    main()
