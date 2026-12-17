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
# ILLEGAL_ID 表示「有 id 但类型非法」——两者都不登记在途表，照常转发。
NO_ID = object()
ILLEGAL_ID = object()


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
        # 2026-12-13 审查 M1：已替这些 id 回过「connection lost」错误信封。
        # 同一 id 的真实终答若随后从旧连接迟到，禁止再写 stdout——
        # 否则客户端对同一请求收到两个终态（错误帧 + 终答）。
        self.failed = collections.OrderedDict()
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
            if not hasattr(self, "failed"):
                self.failed = collections.OrderedDict()
            ids = [rid for rid, conn in self.pending.items()
                   if conn is sock and rid != exclude]
            for rid in ids:
                self.pending.pop(rid, None)
                # 2026-12-13 审查 M1：登记为「已回错误帧」，该 id 的真实终答
                # 若从旧连接迟到，read_loop 会丢弃，避免双终态。
                self.failed[rid] = time.time()
            while len(self.failed) > 512:
                self.failed.popitem(last=False)
        for rid in ids:
            try:
                err = {"jsonrpc": "2.0", "id": rid,
                       "error": {"code": -32000,
                                 "message": f"connection lost: {reason}"}}
                self.write_stdout(
                    (json.dumps(err, ensure_ascii=False) + "\n").encode("utf-8"))
            except Exception:
                return

    def fail_id(self, rid, reason):
        """给单个带 id 的请求回 -32000 终帧（2026-12-17 修复 SHIM-1）。

        原先只有 fail_pending(sock) 会写错误帧；hub 完全不可达、connect()
        连续失败时没有 socket 可挂，send_line 只返回 False，调用方永远等不到
        result/error。这里直接按 id 回帧，并登记 failed 以丢弃迟到的真实终答。
        """
        with self.lock:
            if not hasattr(self, "failed"):
                self.failed = collections.OrderedDict()
            self.failed[rid] = time.time()
            while len(self.failed) > 512:
                self.failed.popitem(last=False)
        try:
            err = {"jsonrpc": "2.0", "id": rid,
                   "error": {"code": -32000,
                             "message": f"connection lost: {reason}"}}
            self.write_stdout(
                (json.dumps(err, ensure_ascii=False) + "\n").encode("utf-8"))
        except Exception:
            pass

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
        # 2026-12-13 审查 M13：只登记 str/int（bool 是 int 子类，显式排除）；
        # 非法类型不登记、照常转发，由 hub 回 -32600。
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
                        # 2026-12-17 修复 SHIM-2：同一 id 在 connection lost 后
                        # 可能被重试。清 failed 必须与登记 pending 在同一临界区：
                        # 先清后登记会让旧连接迟到的终帧被当成新请求的终答转发。
                        # 锁内先清后登记，read_loop 看不到中间态；旧 socket 的
                        # 迟到帧仍会被 pending 的 socket 代次判定丢弃。
                        failed = getattr(self, "failed", None)
                        if failed is not None:
                            failed.pop(rid, None)
                        # 必须在 sendall 前登记：极快响应可能让读线程先收到。
                        self.pending[rid] = s
                    s.sendall(line)
                    return True
                except OSError:
                    if track:
                        # 2026-12-13 审查 M15：带 id 的请求投递状态不确定
                        # （hub 可能已处理），禁止自动重发——重发会产生重复副作用
                        # （例如同一工具被执行两次）。撤销登记并按断连语义
                        # 给该 id 回错误信封；通知（无 id）仍可安全重发。
                        if self.pending.get(rid) is s:
                            self.pending.pop(rid, None)
                        self.fail_pending("delivery uncertain", s)
                        self.close(s)
                        return False
                    # 通知可重发：撤销旧连接登记后换新连接重试一次。
                    self.fail_pending("send failed", s)
                    self.close(s)
                except Exception:
                    # 2026-12-13 审查 L13：TypeError 等异常不得冲穿主循环。
                    if track and self.pending.get(rid) is s:
                        self.pending.pop(rid, None)
                    self.fail_pending("send failed", s)
                    self.close(s)
                    return False
        # 所有重试失败：把当前 id 重新挂到最后一条连接，统一回错误信封。
        if track and s is not None:
            with self.lock:
                self.pending[rid] = s
        if s is not None:
            self.fail_pending("send failed", s)
        elif track:
            # 2026-12-17 修复 SHIM-1：connect() 连续失败时 s 为 None，
            # 原实现直接返回 False，带 id 的请求没有任何终帧。
            self.fail_id(rid, "hub unavailable")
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
                # 2026-12-13 审查 M1：只有「该 id 属于当前这条连接且尚未回过错
                # 误框」才允许写 stdout。fail_pending 已替该 id 回过错误信封时，
                # 迟到的真实终答必须丢弃——客户端对同一请求只能有一个终态。
                drop = False
                try:
                    obj = json.loads(line)
                    if isinstance(obj, dict) and "id" in obj and (
                            "result" in obj or "error" in obj):
                        rid = obj["id"]
                        with self.lock:
                            failed = getattr(self, "failed", {})
                            if rid in failed:
                                drop = True
                                failed.pop(rid, None)
                            elif self.pending.get(rid) is s:
                                self.pending.pop(rid, None)
                            elif self.pending.get(rid) is not None:
                                # 旧连接的迟到响应：新连接的同 id 请求还在等
                                # 自己的终答，不得用这条注销或提前完成。
                                drop = True
                except Exception:
                    pass
                if drop:
                    try:
                        sys.stderr.write(
                            f"aio-mcp shim: dropped stale terminal frame "
                            f"for already-failed id\n")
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
        # 2026-12-16 修复 F9：原先这里 sys.exit(1)。hub 正在重启（launchd 拉起中）
        # 时，一次连接失败就让 shim 退出，IDE 侧整条 MCP 会话被判 server crash，
        # 必须手动重连。现在保持常驻：读线程会持续重连，请求由 send_line 补投。
        sys.stderr.write(f"aio-mcp 连接失败：{SOCK}（保持常驻等待重连）\n")
        sys.stderr.flush()
    try:
        for line in sys.stdin.buffer:
            if not line.strip():
                continue
            if not line.endswith(b"\n"):
                line += b"\n"
            if not b.send_line(line):
                # 2026-12-16 修复 F9：单次投递失败只记 stderr，不再终止进程。
                # 该 id 已由 send_line 回 -32000 错误帧，后续请求仍可继续。
                try:
                    sys.stderr.write(
                        "aio-mcp shim: delivery failed, keep running\n")
                    sys.stderr.flush()
                except Exception:
                    pass
    finally:
        b.stop = True
        b.close()


if __name__ == "__main__":
    main()
