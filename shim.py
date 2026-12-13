#!/usr/bin/env python3
"""aio-mcp-shim v2：把 aio-mcp 的 Unix socket 暴露成 stdio MCP server。

- server 未启动时尝试 launchctl kickstart 一次，并重试连接。
- server 重启导致连接断开时，下一条请求会自动重连。
- 2026-12-04 交叉审查 R6：断连时给在途请求（已发送、未收到终答）回
  JSON-RPC 错误信封（-32000 connection lost），不再静默丢失等客户端超时。
"""
import collections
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

# 2026-12-13 审查 M13：id 哨兵。None 表示「通知（无 id）」，
NO_ID = object()
ILLEGAL_ID = object()

_last_kick = 0.0
_kick_lock = threading.Lock()

def kickstart():
    global _last_kick
    if SOCK != DEFAULT_SOCK:
        return
    now = time.time()
    with _kick_lock:
        if now - _last_kick < 60:
            return
        _last_kick = now
    try:
        subprocess.run(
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
        self.pending = {}
        # 2026-12-13 审查 M1：已替这些 id 回过「connection lost」错误信封。
        self.failed = collections.OrderedDict()
        self.stdout_lock = threading.Lock()
        self.connect(15)
        self.reader = threading.Thread(target=self.read_loop, daemon=True)
        self.reader.start()

    def _mark_failed(self, rid):
        with self.lock:
            if not hasattr(self, "failed"):
                self.failed = collections.OrderedDict()
            self.failed[rid] = time.time()
            while len(self.failed) > 512:
                self.failed.popitem(last=False)

    def _is_failed(self, rid):
        with self.lock:
            return rid in getattr(self, "failed", {})

    def write_stdout(self, data):
        with self.stdout_lock:
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()

    def fail_pending(self, reason, sock, exclude=None):
        """只给指定连接上的在途请求回错误信封；不触碰新连接的请求。"""
        with self.lock:
            if not hasattr(self, "failed"):
                self.failed = collections.OrderedDict()
            ids = [rid for rid, conn in self.pending.items() if conn is sock and rid != exclude]
            for rid in ids:
                self.pending.pop(rid, None)
                # 2026-12-13 审查 M1：登记为「已回错误帧」，该 id 的真实终答
                self.failed[rid] = time.time()
            while len(self.failed) > 512:
                self.failed.popitem(last=False)
        for rid in ids:
            try:
                err = {"jsonrpc": "2.0", "id": rid, "error": {"code": -32000,
                                 "message": f"connection lost: {reason}"}}
                self.write_stdout( (json.dumps(err, ensure_ascii=False) + "\n").encode("utf-8"))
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
        # 2026-12-13 审查 M13：只登记 str/int（bool 是 int 子类，显式排除）；
        rid = NO_ID
        try:
            obj = json.loads(line)
            if isinstance(obj, dict) and "id" in obj:
                v = obj["id"]
                if isinstance(v, (str, int)) and not isinstance(v, bool):
                    rid = v
                else:
                    rid = ILLEGAL_ID
        except Exception:
            pass
        track = rid is not NO_ID and rid is not ILLEGAL_ID
        with self.lock:
            s = None
            for attempt in range(2):
                if self.sock is None:
                    if not self.connect(10):
                        break
                s = self.sock
                try:
                    if track:
                        self.pending[rid] = s
                    s.sendall(line)
                    return True
                except OSError:
                    if track:
                        # 2026-12-13 审查 M15：带 id 的请求投递状态不确定
                        if self.pending.get(rid) is s:
                            self.pending.pop(rid, None)
                        self.fail_pending("delivery uncertain", s)
                        self.close(s)
                        return False
                    self.fail_pending("send failed", s)
                    self.close(s)
                except Exception:
                    # 2026-12-13 审查 L13：TypeError 等异常不得冲穿主循环。
                    if track and self.pending.get(rid) is s:
                        self.pending.pop(rid, None)
                    self.fail_pending("send failed", s)
                    self.close(s)
                    return False
        if track and s is not None:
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
                self.close(s)
                buf = b""
                self.fail_pending("server connection closed", s)
                if not self.stop:
                    self.connect(5)
                time.sleep(0.3)
                continue
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                # 2026-12-04 交叉审查 R6：终答（含 result/error 的带 id 帧）
                # 2026-12-13 审查 M1：只有「该 id 属于当前这条连接且尚未回过错
                drop = False
                try:
                    obj = json.loads(line)
                    if isinstance(obj, dict) and "id" in obj and ( "result" in obj or "error" in obj):
                        rid = obj["id"]
                        with self.lock:
                            failed = getattr(self, "failed", {})
                            if rid in failed:
                                drop = True
                                failed.pop(rid, None)
                            elif self.pending.get(rid) is s:
                                self.pending.pop(rid, None)
                            elif self.pending.get(rid) is not None:
                                drop = True
                except Exception:
                    pass
                if drop:
                    try:
                        sys.stderr.write( f"aio-mcp shim: dropped stale terminal frame " f"for already-failed id\n")
                        sys.stderr.flush()
                    except Exception:
                        pass
                    continue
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
