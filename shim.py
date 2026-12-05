#!/usr/bin/env python3
"""aio-mcp-shim v2：把 aio-mcp 的 Unix socket 暴露成 stdio MCP server。

- server 未启动时尝试 launchctl kickstart 一次，并重试连接。
- server 重启导致连接断开时，下一条请求会自动重连。
- 2026-12-04 交叉审查 R6：断连时给在途请求（已发送、未收到终答）回
  JSON-RPC 错误信封（-32000 connection lost），不再静默丢失等客户端超时。
"""
import json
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


_last_kick = 0.0
_kick_lock = threading.Lock()


def kickstart():
    global _last_kick
    if SOCK != DEFAULT_SOCK:
        return
    # 自动重连会把失败放大成风暴：同一 shim 每分钟最多 kickstart 一次，
    # 且不带 -k，避免多个客户端互相触发“启动→被杀”的循环。
    now = time.time()
    with _kick_lock:
        if now - _last_kick < 60:
            return
        _last_kick = now
    try:
        subprocess.run(
            # 2026-12-04：禁止 -k。hub 可能正处于上游串行初始化阶段，
            # 强杀会让多个客户端互相触发“启动→被杀”的循环；未运行时
            # 不带 -k 同样能把 launchd job 拉起来。
            ["launchctl", "kickstart", f"gui/{os.getuid()}/{LABEL}"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
        )
    except Exception:
        pass


class Bridge:
    def __init__(self):
        self.sock = None
        self.lock = threading.RLock()
        self.generation = 0
        self.stop = False
        # 2026-12-04 交叉审查 R6：在途请求表（id → 发送时的 socket）。
        # 按连接隔离：旧连接断连只能清理旧请求，不能误杀重连后的新请求。
        self.pending = {}
        # 错误信封与正常响应可能来自不同线程，stdout 必须串行写。
        self.stdout_lock = threading.Lock()
        self.connect(15)
        self.reader = threading.Thread(target=self.read_loop, daemon=True)
        self.reader.start()

    def write_stdout(self, data):
        with self.stdout_lock:
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()

    def fail_pending(self, reason, sock, exclude=None):
        """只给指定连接上的在途请求回错误信封；不触碰新连接的请求。"""
        with self.lock:
            ids = [rid for rid, conn in self.pending.items()
                   if conn is sock and rid != exclude]
            for rid in ids:
                self.pending.pop(rid, None)
        for rid in ids:
            try:
                err = {"jsonrpc": "2.0", "id": rid,
                       "error": {"code": -32000,
                                 "message": f"connection lost: {reason}"}}
                self.write_stdout(
                    (json.dumps(err, ensure_ascii=False) + "\n").encode("utf-8"))
            except Exception:
                return

    def connect(self, timeout):
        end = time.time() + timeout
        first = True
        while time.time() < end:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.connect(SOCK)
                with self.lock:
                    self.sock = s
                    # 2026-12-04：代次让读线程丢弃旧连接的半行缓冲，
                    # 避免断连残片与新连接的第一条响应拼成非法 JSON。
                    self.generation += 1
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

    def close(self, expected=None):
        """只关闭调用方持有的那条连接；旧读线程不得关掉重连后的新 socket。"""
        with self.lock:
            if expected is not None and self.sock is not expected:
                return False
            s = self.sock
            self.sock = None
            self.generation += 1
        if s is not None:
            try:
                s.close()
            except Exception:
                pass
        return True

    def send_line(self, line):
        # 2026-12-04 交叉审查 R6：解析 id 登记在途表（notification 无 id 不登记）。
        rid = None
        try:
            obj = json.loads(line)
            if isinstance(obj, dict) and "id" in obj:
                rid = obj["id"]
        except Exception:
            pass
        with self.lock:
            s = None
            for _ in range(2):
                if self.sock is None:
                    if not self.connect(10):
                        break
                s = self.sock
                try:
                    if rid is not None:
                        # 必须在 sendall 前登记：极快响应可能让读线程先收到。
                        self.pending[rid] = s
                    s.sendall(line)
                    return True
                except OSError:
                    # 当前 id 还要在新连接上重试：先撤销旧连接登记，
                    # 防止旧读线程在重试前补发 connection lost。
                    if rid is not None and self.pending.get(rid) is s:
                        self.pending.pop(rid, None)
                    self.fail_pending("send failed", s)
                    self.close(s)
        # 所有重试失败：把当前 id 重新挂到最后一条连接，统一回错误信封。
        if rid is not None and s is not None:
            with self.lock:
                self.pending[rid] = s
        if s is not None:
            self.fail_pending("send failed", s)
        return False

    def read_loop(self):
        buf = b""
        seen_generation = -1
        while not self.stop:
            with self.lock:
                s = self.sock
                generation = self.generation
            if s is None:
                buf = b""
                seen_generation = generation
                # 中枢重启后自动重连：空闲 IDE 也能重新出现在下游在线列表。
                if not self.stop:
                    self.connect(3)
                time.sleep(0.5)
                continue
            if generation != seen_generation:
                buf = b""
                seen_generation = generation
            try:
                data = s.recv(65536)
            except OSError:
                data = b""
            if not data:
                # 即使其他线程已重连、close(expected) 返回 False，也要按旧 socket
                # 对象清理它的在途请求；否则旧请求可能永远等不到错误或终答。
                self.close(s)
                buf = b""
                self.fail_pending("server connection closed", s)
                # 服务端重启导致的断连：立即静默重连，不向 IDE 写任何数据。
                if not self.stop:
                    self.connect(5)
                time.sleep(0.3)
                continue
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                # 2026-12-04 交叉审查 R6：终答（含 result/error 的带 id 帧）
                # 注销在途表；notification 与半行不影响。
                try:
                    obj = json.loads(line)
                    if isinstance(obj, dict) and "id" in obj and (
                            "result" in obj or "error" in obj):
                        with self.lock:
                            # 同一 id 可能在新连接上重试；旧连接的迟到响应
                            # 不得注销新连接的在途请求。
                            if self.pending.get(obj["id"]) is s:
                                self.pending.pop(obj["id"], None)
                except Exception:
                    pass
                try:
                    self.write_stdout(line + b"\n")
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
