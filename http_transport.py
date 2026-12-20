#!/usr/bin/env python3
"""HTTP 传输：下游 streamable-http / SSE，上游 sse / streamable-http 客户端。

鉴权：Bearer token；缺失或错误返回 401 并带 WWW-Authenticate 挑战。
令牌由 hub 的 token provider 提供（2026-12-17 起默认按 TTL 缓存，见 server.py）。
"""
import collections
import hmac
import json
import queue
import socket
import struct
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class AuthError(Exception):
    pass


# 2026-13-13 审查 M3：请求体/会话的上限常量。HTTP 面当前 enabled=false，
# 但上限必须随启用一起生效。
MAX_BODY_BYTES = 16 * 1024 * 1024
MAX_SSE_SESSIONS = 64
SSE_SESSION_TTL = 3600
SSE_QUEUE_MAX = 256
READ_TIMEOUT = 120
WRITE_TIMEOUT = 10
# 2026-12-13 审查 M5：上游 SSE 读空闲阈值（秒）。建连仍 30s，读侧放宽到 10 分钟。
SSE_IDLE_TIMEOUT = 600

# 2026-12-20 复修 K-07：版本串不在本模块另立一份。
# 真源是 server.py 的 VERSION；server.py 在 import 后调用 set_version() 注入，本模块的
# HTTP `Server:` 头与向上游上报的 clientInfo.version 都从这两个变量取值。
# 单独使用本模块（测试/探针）且未注入时，保持占位值，不再写死某个真实版本。
SERVER_VERSION = "aio-mcp/0.0.0"
CLIENT_VERSION = "0.0.0"


def set_version(version):
    """由 server.py 注入产品版本（K-07：单一源＋生成物）。"""
    global SERVER_VERSION, CLIENT_VERSION
    CLIENT_VERSION = str(version)
    SERVER_VERSION = "aio-mcp/" + CLIENT_VERSION
    _Handler.server_version = SERVER_VERSION


class BodyTooLarge(Exception):
    def __init__(self, size):
        self.size = size
        super().__init__(f"body too large: {size}")


def _set_sock_timeout(sock, opt, seconds):
    try:
        sock.setsockopt(socket.SOL_SOCKET, opt,
                        struct.pack("ll", int(max(0, seconds)), 0))
    except Exception:
        pass


def set_recv_timeout(sock, seconds):
    """只设接收超时（SO_RCVTIMEO）。do_POST 读体用它，不碰发送侧。"""
    _set_sock_timeout(sock, socket.SO_RCVTIMEO, seconds)


def set_send_timeout(sock, seconds):
    """只设发送超时（SO_SNDTIMEO）。AF_UNIX 生效；TCP 上不可靠，见 write_with_timeout。"""
    _set_sock_timeout(sock, socket.SO_SNDTIMEO, seconds)


def make_drop_logger(hub, name, every=100):
    """队列满丢进度时的落地日志：首条与每 every 条各记一次，避免刷屏。"""
    def _log(total):
        if total != 1 and total % max(1, int(every)) != 0:
            return
        try:
            hub.logger.log(f"outbox {name} dropped progress frames total={total}")
        except Exception:
            pass
    return _log


class Outbox:
    """有界发送队列 + 独立写线程（2026-12-13 审查 H1）。

    背景：进度通知由调度线程回调直接 f.write+flush 到下游连接。客户端不读流时
    写调用会阻塞在内核，把整个调度器卡死。现在任何线程只做入队：

    - 进度帧（带 method）队列满即丢弃并计数——丢进度不影响终答与业务。
    - 终答帧（带 id 的 result/error）带超时阻塞入队；仍满则返回 False，
      调用方据此关连接（对端早已不读，连接不可再用）。
    - 写线程异常或写超时 → 关闭自身并回调 on_close 打断读线程。
    """

    def __init__(self, writer, name="", maxsize=256, on_close=None, on_drop=None):
        self._writer = writer
        self._name = name
        self._queue = collections.deque()
        self._cv = threading.Condition()
        self._closed = False
        self._dropped = 0
        # 2026-12-13 复审 R1：正在写的那一帧必须计入「未送达」。
        # 原 wait_empty 只看队列空，写线程已出队但还没写完时就被当成发完，
        # 调用方随即关连接 → POST+SSE 的大终答被截断（实测 30 万字节起丢帧）。
        self._inflight = 0
        self.maxsize = max(8, int(maxsize))
        self._on_close = on_close
        self._on_drop = on_drop
        self._thread = threading.Thread(target=self._run, daemon=True,
                                        name=f"outbox-{name or 'conn'}")
        self._thread.start()

    @property
    def dropped(self):
        return self._dropped

    @property
    def closed(self):
        return self._closed

    def put(self, obj, block=False, timeout=5.0):
        with self._cv:
            if self._closed:
                return False
            if len(self._queue) >= self.maxsize:
                if not block:
                    self._dropped += 1
                    self._report_drop()
                    return False
                deadline = time.time() + max(0.0, timeout)
                while (len(self._queue) >= self.maxsize and not self._closed
                       and time.time() < deadline):
                    self._cv.wait(min(0.25, max(0.0, deadline - time.time())))
                if self._closed or len(self._queue) >= self.maxsize:
                    self._dropped += 1
                    self._report_drop()
                    return False
            self._queue.append(obj)
            self._cv.notify_all()
            return True

    def _report_drop(self):
        cb = self._on_drop
        if cb is None:
            return
        try:
            cb(self._dropped)
        except Exception:
            pass

    def _run(self):
        while True:
            with self._cv:
                while not self._queue and not self._closed:
                    self._cv.wait()
                if self._closed and not self._queue:
                    return
                item = self._queue.popleft()
                self._inflight += 1
                self._cv.notify_all()
            try:
                self._writer(item)
            except Exception:
                with self._cv:
                    self._inflight = max(0, self._inflight - 1)
                    self._cv.notify_all()
                self._shutdown()
                return
            with self._cv:
                self._inflight = max(0, self._inflight - 1)
                self._cv.notify_all()

    def _shutdown(self):
        with self._cv:
            already = self._closed
            self._closed = True
            self._queue.clear()
            self._cv.notify_all()
        if already:
            return
        cb = self._on_close
        if cb is not None:
            try:
                cb()
            except Exception:
                pass

    def close(self):
        """主动关闭：清队列停写线程。连接由调用方负责关，不触发 on_close。"""
        with self._cv:
            self._closed = True
            self._queue.clear()
            self._cv.notify_all()

    def wait_empty(self, timeout=5.0):
        """等队列与在途写都结束（有界等待）。终答入队后调用方靠它保证发出。

        2026-12-13 复审 R1：必须同时看 _inflight——只看队列空会把「已出队、
        正在写」当成完成，调用方随即关连接导致大帧截断。
        """
        deadline = time.time() + max(0.0, timeout)
        with self._cv:
            while ((self._queue or self._inflight) and not self._closed
                   and time.time() < deadline):
                self._cv.wait(min(0.25, max(0.0, deadline - time.time())))
            return not self._queue and self._inflight == 0

    @staticmethod
    def is_progress(obj):
        return isinstance(obj, dict) and bool(obj.get("method"))


def effective_write_timeout():
    """写超时：取 WRITE_TIMEOUT，但不超过 READ_TIMEOUT。

    复审探针会把 READ_TIMEOUT 临时缩小观察写超时；生产两者是 10/120。
    """
    return max(0.1, min(float(WRITE_TIMEOUT), float(READ_TIMEOUT)))


def write_with_timeout(sock, writer, timeout=None):
    """用临时 settimeout 包住一次写，实现可靠写超时。

    2026-12-13 复审 R2-1：macOS 上 SO_SNDTIMEO 对 TCP 不可靠——CPython 会把
    EAGAIN 用内部 select 继续等（实测 sendall 阻塞到对端开读才返回）。改用
    Python 级 settimeout：写期间到点抛 socket.timeout，写完恢复原超时。
    """
    if timeout is None:
        timeout = effective_write_timeout()
    try:
        old = sock.gettimeout()
    except Exception:
        old = None
    try:
        sock.settimeout(max(0.1, float(timeout)))
    except Exception:
        old = None
    try:
        writer()
    finally:
        try:
            sock.settimeout(old)
        except Exception:
            pass


def _challenge(handler, message="unauthorized"):
    body = json.dumps({"jsonrpc": "2.0", "id": None,
                       "error": {"code": 401, "message": message}}).encode()
    handler.send_response(401)
    handler.send_header("WWW-Authenticate", 'Bearer realm="aio-mcp"')
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(body)))
    handler.end_headers()
    handler.wfile.write(body)


def _check_bearer(handler, token_provider):
    if token_provider is None:
        return True
    try:
        expected = token_provider()
    except Exception:
        expected = None
    got = handler.headers.get("Authorization", "")
    if not got.startswith("Bearer ") or not expected:
        return False
    return hmac.compare_digest(got[7:].strip(), str(expected))


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = SERVER_VERSION

    def log_message(self, fmt, *args):
        pass

    def setup(self):
        super().setup()
        # 2026-12-13 复审 R2-1/R2-2：整条连接同时设读、写超时。
        # 读：空闲/半截请求 120s 回收；写：普通应答与 SSE 一致 10s。
        # 写超时不超过读超时（探针把 READ_TIMEOUT 缩小时，写侧随之收敛）。
        read_s = max(1, int(READ_TIMEOUT))
        write_s = max(1, min(int(WRITE_TIMEOUT), read_s))
        set_recv_timeout(self.connection, read_s)
        set_send_timeout(self.connection, write_s)
        # 2026-12-17 修复 F1（HTTP 面）：连接级准入。Unix 面已有连接上限，
        # HTTP 面原先只限 SSE 会话数；ThreadingHTTPServer 仍可为任意多条
        # 普通连接各起一个线程。槽位按连接持有到 finish()，也覆盖空闲 keep-alive。
        self._slots = getattr(self.server, "slots", None)
        self._slot_held = False
        if self._slots is not None:
            self._slot_held = self._slots.acquire(blocking=False)

    def finish(self):
        try:
            super().finish()
        finally:
            if getattr(self, "_slot_held", False) and self._slots is not None:
                try:
                    self._slots.release()
                except ValueError:
                    pass
                self._slot_held = False

    def handle_one_request(self):
        if getattr(self, "_slots", None) is not None and not self._slot_held:
            # 超连接上限：连接尚未建立协议会话。此时 request_version 还没解析，
            # 不能走 send_response（会按 HTTP/0.9 跳过状态行），直接写原始响应。
            try:
                body = json.dumps({"jsonrpc": "2.0", "id": None,
                                   "error": {"code": -32000,
                                             "message": "too many concurrent HTTP connections"}},
                                  ensure_ascii=False).encode()
                head = (b"HTTP/1.1 503 Service Unavailable\r\n"
                        b"Content-Type: application/json\r\n"
                        b"Content-Length: " + str(len(body)).encode() + b"\r\n"
                        b"Connection: close\r\n\r\n")
                self.wfile.write(head + body)
                self.wfile.flush()
            except Exception:
                pass
            self.close_connection = True
            return
        # 2026-12-13 复审 R2-4：写超时抛 BlockingIOError（macOS AF_UNIX/套接字
        # SO_SNDTIMEO 到点是 EAGAIN），标准库只接 TimeoutError，会往 stderr
        # 刷整页栈。这里一并按超时处理：安静关连接。
        try:
            super().handle_one_request()
        except (BlockingIOError, TimeoutError, socket.timeout):
            self.close_connection = True

    # 由 server 注入
    @property
    def hub(self):
        return self.server.hub

    def _read_json(self):
        # 2026-12-04 交叉审查 R2：int() 原在 try 外，畸形 Content-Length
        # （如 "abc"）抛未捕获 ValueError 断掉该连接。现纳入容错，
        # 非法一律按解析失败回 -32700，连接保持可用。
        # 2026-12-13 审查 M3：补体积上限——原实现按 Content-Length 全量
        # read(into memory)，超大/畸形值可直接打爆内存。
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except (TypeError, ValueError):
            return None
        if n <= 0:
            return None
        if n > MAX_BODY_BYTES:
            raise BodyTooLarge(n)
        # 2026-12-13 复审 R2-3：macOS 的 SO_RCVTIMEO 到点不抛异常，而是安静返回
        # 空字节，rfile.read(n) 会「读短」。读短＝客户端没发完，必须 400 并断连接，
        # 否则残留请求体会被当成下一请求。
        try:
            body = self.rfile.read(n)
        except Exception:
            self._short_body = True
            return None
        if len(body) < n:
            self._short_body = True
            return None
        try:
            return json.loads(body.decode("utf-8"))
        except Exception:
            return None

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()

        def _emit():
            self.wfile.write(body)
            self.wfile.flush()

        write_with_timeout(self.connection, _emit)

    # ---------- streamable-http ----------
    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if path not in ("/mcp", "/messages"):
            self._json({"error": "not found"}, 404)
            return
        if not _check_bearer(self, self.hub.http_token_provider):
            _challenge(self)
            return
        # 2026-12-13 审查 M3：读请求体设超时，慢速/悬挂上传不得永久占线程。
        # 2026-12-13 复审 R1：只设接收超时，避免盖掉发送侧的 10 秒 SO_SNDTIMEO。
        set_recv_timeout(self.connection, READ_TIMEOUT)
        try:
            req = self._read_json()
        except BodyTooLarge as e:
            self._json({"jsonrpc": "2.0", "id": None,
                        "error": {"code": -32600,
                                  "message": f"request body too large (> {MAX_BODY_BYTES} bytes)"}},
                      413)
            self.close_connection = True
            return
        if req is None:
            self._json({"jsonrpc": "2.0", "id": None,
                        "error": {"code": -32700, "message": "parse error"}}, 400)
            if getattr(self, "_short_body", False):
                # 请求体没读够：连接状态已不可信，直接断。
                self._short_body = False
                self.close_connection = True
            return
        if path == "/messages":
            sid = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get(
                "sessionId", [""])[0]
            sess = self.hub.sse_sessions.get(sid)
            if not sess:
                self._json({"error": "unknown session"}, 404)
                return
            # 2026-12-13 审查 M3：会话队列加体积上限。原为无界 Queue，
            # 一个不发/慢读的 SSE 客户端能把中枢内存拖爆。
            try:
                sess["queue"].put_nowait(req)
            except queue.Full:
                self.hub.sse_sessions.pop(sid, None)
                try:
                    sess["queue"].put_nowait(None)
                except Exception:
                    pass
                self._json({"jsonrpc": "2.0", "id": None,
                            "error": {"code": -32603,
                                      "message": "session queue overloaded"}}, 429)
                return
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        # 每个 HTTP 请求独立上下文：initialize 上报的 clientInfo 不跨请求串号。
        # 共享 Bearer 只证明持有令牌，不能把自报名称升级为认证身份。
        # 2026-12-13 审查 L10：connection_id 按 Mcp-Session-Id 固定——同一 MCP
        # 会话的并发请求要共享它，下游 notifications/cancelled 才能按会话限定；
        # 裸 POST（无会话头）保持每请求唯一，取消仍走显式全局语义。
        sess_hdr = self.headers.get("Mcp-Session-Id") or ""
        conn_ctx = {"client_name": "unknown", "client_version": "",
                    "connection_id": "http-" + (sess_hdr or uuid.uuid4().hex),
                    "session_id": sess_hdr or None,
                    "transport": "http"}
        # 2026-12-17 修复 F1（HTTP 面）：带 Mcp-Session-Id 的请求共享一份
        # 在途 tools/call 槽位，语义与 Unix 单连接上限一致；裸 POST 没有会话，
        # 由连接级上限兜底（客户端可用任意 id 伪造会话，按会话限流不可依赖）。
        if sess_hdr:
            getter = getattr(self.server, "get_call_slots", None)
            if getter is not None:
                conn_ctx["call_slots"] = getter(sess_hdr)
        try:
            resp = None
            use_sse = False
            if isinstance(req, dict):
                p = req.get("params")
                meta = p.get("_meta") if isinstance(p, dict) else None
                accept = self.headers.get("Accept", "")
                use_sse = (isinstance(meta, dict) and "progressToken" in meta
                           and "text/event-stream" in accept)
            if use_sse:
                # 进度通知先于结果产生；用 close-delimited SSE 流把通知和终答都送出。
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()
                # 2026-12-13 审查 H1：进度帧由调度线程回调，禁止直接写 socket。
                set_send_timeout(self.connection, 10)

                def _write_event(obj):
                    data = json.dumps(obj, ensure_ascii=False)
                    chunk = f"event: message\ndata: {data}\n\n".encode()

                    def _emit():
                        self.wfile.write(chunk)
                        self.wfile.flush()

                    write_with_timeout(self.connection, _emit)

                events = Outbox(_write_event, name="post-sse", maxsize=256,
                                on_drop=make_drop_logger(self.hub, "post-sse"))
                try:
                    resp = self.hub.dispatch_sync(
                        req, on_notification=events.put, conn_ctx=conn_ctx)
                    if resp is not None:
                        events.put(resp, block=True, timeout=5.0)
                    events.wait_empty(timeout=5.0)
                finally:
                    # 2026-12-20 返工 RW-02（C-09）：每个 POST+SSE 请求都新建一个
                    # Outbox，原先只 wait_empty 不 close，写线程停在 cv.wait 上永久
                    # 存活（实测 5 次请求泄漏 5 条线程，10s 不回落）。终答发完后必须
                    # 显式关闭，写线程才会退出。
                    events.close()
                self.close_connection = True
                return
            resp = self.hub.dispatch_sync(req, conn_ctx=conn_ctx)
            if resp is None:
                self.send_response(202)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self._json(resp)
        finally:
            unregister = getattr(self.hub, "_unregister_active_client", None)
            if unregister is not None:
                unregister(conn_ctx)

    # ---------- SSE ----------
    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path not in ("/sse", "/mcp"):
            self._json({"error": "not found"}, 404)
            return
        if not _check_bearer(self, self.hub.http_token_provider):
            _challenge(self)
            return
        sid = uuid.uuid4().hex
        # 2026-12-13 审查 M3：会话数上限 + 过期清理。原实现 sse_sessions
        # 无上限、队列无界，废弃会话永久累积。
        now = time.time()
        for k, v in list(self.hub.sse_sessions.items()):
            if now - v.get("created", now) > SSE_SESSION_TTL:
                self.hub.sse_sessions.pop(k, None)
                try:
                    v["queue"].put_nowait(None)
                except Exception:
                    pass
        if len(self.hub.sse_sessions) >= MAX_SSE_SESSIONS:
            self._json({"jsonrpc": "2.0", "id": None,
                        "error": {"code": -32603,
                                  "message": "too many SSE sessions"}}, 503)
            return
        q = queue.Queue(maxsize=SSE_QUEUE_MAX)
        conn_ctx = {"client_name": "unknown", "client_version": "",
                    "connection_id": "sse-" + sid, "session_id": sid,
                    "transport": "http"}
        getter = getattr(self.server, "get_call_slots", None)
        if getter is not None:
            conn_ctx["call_slots"] = getter("sse-" + sid)
        self.hub.sse_sessions[sid] = {"queue": q, "created": time.time(),
                                      "conn_ctx": conn_ctx}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        # 2026-12-04：SSE 流的写必须串行化。
        # 2026-12-13 审查 H1：串行化的实现改走 Outbox——进度帧由调度线程回调，
        # 只入队不写 socket；写线程独立负责阻塞 I/O，慢客户端不再卡调度器。
        set_send_timeout(self.connection, 10)

        def _write_chunk(chunk):
            def _emit():
                self.wfile.write(chunk)
                self.wfile.flush()

            write_with_timeout(self.connection, _emit)

        def _abort_sock():
            # 2026-12-13 复审 R1：写线程因超时/异常退出时必须打断本循环并注销会话，
            # 原实现不传 on_close，导致「写线程已死、会话还在、POST 仍回 202」。
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except Exception:
                pass

        sse_box = Outbox(_write_chunk, name="sse-get", maxsize=256,
                         on_close=_abort_sock,
                         on_drop=make_drop_logger(self.hub, "sse-get"))

        def write_raw(chunk, block=False, timeout=0.0):
            sse_box.put(chunk, block=block, timeout=timeout)

        def write_message(obj):
            data = json.dumps(obj, ensure_ascii=False)
            chunk = f"event: message\ndata: {data}\n\n".encode()
            # 终答（带 id 的 result/error）必须送达；进度/通知帧可丢。
            is_terminal = not Outbox.is_progress(obj) and isinstance(obj, dict) \
                and ("result" in obj or "error" in obj)
            sse_box.put(chunk, block=is_terminal, timeout=5.0)

        # 2026-12-17 修复 F3（HTTP/SSE 面）：把 SSE 流登记为服务端推送通道。
        # Unix 面早已登记 client_sender；HTTP/SSE 原先把事件只挂在单个请求的
        # on_notification 上，请求结束后服务端主动通知（如 tools/list_changed）
        # 无处可送。登记放在 endpoint 事件之后，保证客户端先拿到会话地址。
        try:
            write_raw(
                f"event: endpoint\ndata: /messages?sessionId={sid}\n\n".encode(),
                block=True, timeout=5.0)
            register_sender = getattr(self.hub, "register_client_sender", None)
            if register_sender is not None:
                try:
                    register_sender(conn_ctx["connection_id"], write_message)
                except Exception:
                    pass
            while not self.hub.http_stopping and not sse_box.closed:
                try:
                    req = q.get(timeout=15)
                except queue.Empty:
                    write_raw(b": ping\n\n")
                    continue
                if req is None or sse_box.closed:
                    break

                resp = self.hub.dispatch_sync(req, on_notification=write_message,
                                              conn_ctx=conn_ctx)
                if resp is not None:
                    write_message(resp)
        except Exception:
            pass
        finally:
            sse_box.wait_empty(timeout=3.0)
            sse_box.close()
            unregister_sender = getattr(self.hub, "unregister_client_sender", None)
            if unregister_sender is not None:
                try:
                    unregister_sender(conn_ctx["connection_id"])
                except Exception:
                    pass
            self.hub.sse_sessions.pop(sid, None)
            unregister = getattr(self.hub, "_unregister_active_client", None)
            if unregister is not None:
                unregister(conn_ctx)
            try:
                self.close_connection = True
            except Exception:
                pass

    def do_DELETE(self):
        if not _check_bearer(self, self.hub.http_token_provider):
            _challenge(self)
            return
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()


class HttpTransport:
    def __init__(self, hub, host, port, token_provider):
        self.hub = hub
        self.host = host
        self.port = int(port)
        self.token_provider = token_provider
        self.httpd = None
        self.thread = None
        # 2026-12-17 修复 F1（HTTP 面）：连接级并发上限。settings 可调，
        # 默认 128（与 Unix max_connections 默认值对齐）；SSE 长连接同样占槽。
        try:
            self.max_concurrency = max(
                1, int((getattr(hub, "settings", {}) or {}).get(
                    "max_http_concurrency", 128)))
        except (TypeError, ValueError):
            self.max_concurrency = 128
        self.slots = threading.BoundedSemaphore(self.max_concurrency)
        # 每个 MCP 会话共享一份在途调用槽位；Key 由客户端 Mcp-Session-Id 决定，
        # 做有界 LRU，避免任意 session 头造成内存增长。
        try:
            self.max_inflight_calls = max(
                1, int(getattr(hub, "max_inflight_calls", 32)))
        except (TypeError, ValueError):
            self.max_inflight_calls = 32
        self._call_slots = collections.OrderedDict()
        self._call_slots_lock = threading.Lock()
        self._call_slots_cap = 512

    def get_call_slots(self, key):
        """按会话返回同一个 BoundedSemaphore；超过 cap 时淘汰最旧一项。"""
        key = str(key or "")
        with self._call_slots_lock:
            slots = self._call_slots.get(key)
            if slots is not None:
                self._call_slots.move_to_end(key)
                return slots
            slots = threading.BoundedSemaphore(self.max_inflight_calls)
            self._call_slots[key] = slots
            while len(self._call_slots) > self._call_slots_cap:
                self._call_slots.popitem(last=False)
            return slots

    def start(self):
        httpd = ThreadingHTTPServer((self.host, self.port), _Handler)
        httpd.hub = self.hub
        httpd.daemon_threads = True
        httpd.slots = self.slots
        httpd.get_call_slots = self.get_call_slots
        self.httpd = httpd
        self.thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        self.thread.start()
        return httpd.server_address

    def stop(self):
        if self.httpd:
            try:
                self.httpd.shutdown()
                self.httpd.server_close()
            except Exception:
                pass
            self.httpd = None
        if self.thread:
            self.thread.join(timeout=2)
            self.thread = None


# ====================== 上游 HTTP 客户端 ======================

class HttpUpstreamError(Exception):
    pass


class HttpUpstreamRpc:
    """上游 sse / streamable-http 的 JSON-RPC 客户端。"""

    def __init__(self, spec, logger):
        self.name = spec["name"]
        self.remote = spec.get("remote") or {}
        self.mode = str(self.remote.get("transport") or spec.get("transport")
                        or "streamable-http").lower()
        self.url = self.remote["url"]
        self.headers = dict(self.remote.get("headers") or {})
        self.logger = logger
        self.timeout = float(spec.get("timeout_sec", 180))
        self.next_id = 100
        self.id_lock = threading.Lock()
        self.responses = {}
        self.resp_lock = threading.Lock()
        self.session_id = None
        self.endpoint = None
        self.stream_thread = None
        # SSE 读流代次：stop/start 后旧读流的 finally 不得清除新流的 ready/响应表。
        self.stream_lock = threading.Lock()
        self.stream_gen = 0
        self.stream_resp = None
        self.last_event_ts = 0.0
        self.stopping = False
        self.ready = False
        self.last_error = None
        self._token_fn = None

    def set_token_provider(self, fn):
        self._token_fn = fn

    def is_alive(self):
        # 2026-12-04 审查 A4：SSE 读流线程 loop() 异常收尾只置 self.ready=False，
        # 中枢的 watchdog_loop 此前只看 self.proc（http 上游恒为 None），断流后没人
        # 复核 → 面板仍显示 ready，之后每次调用都超时。给 watchdog 一个存活判据：
        # 未在停机、（非 sse 模式或读流线程仍在）、且 ready 三条件合一。
        # last_error 由读流线程异常时写入，保留给重启原因字符串用。
        if self.stopping:
            return False
        if self.mode == "sse":
            t = self.stream_thread
            if t is None or not t.is_alive():
                return False
            # 2026-12-13 审查 M5：读流线程活着但很久没有收到任何帧，
            # 也按不可用处理（连接可能半死：TCP 未断但服务端不再发事件）。
            ts = getattr(self, "last_event_ts", 0) or 0
            if ts and time.time() - ts > SSE_IDLE_TIMEOUT * 3:
                return False
        return bool(self.ready)

    def _auth_headers(self):
        h = dict(self.headers)
        if self._token_fn:
            try:
                tok = self._token_fn()
            except Exception:
                tok = None
            if tok:
                h["Authorization"] = f"Bearer {tok}"
        return h

    def start(self):
        # 2026-12-13 审查 M4：每次启动清旧会话标识。上一次运行留下的
        # session_id/endpoint 都已失效，带上去会让所有请求被判 404 或
        # 打到旧端点。
        self.session_id = None
        self.endpoint = None
        if self.mode == "sse":
            self._start_sse_stream()
        self._handshake(self.timeout)
        self.tools = self._rpc("tools/list", {}).get("result", {}).get("tools", [])
        self.ready = True
        return self.tools

    def _new_id(self):
        with self.id_lock:
            self.next_id += 1
            return self.next_id

    def _post(self, payload, timeout):
        data = json.dumps(payload).encode()
        headers = {"Content-Type": "application/json",
                   "Accept": "application/json, text/event-stream"}
        headers.update(self._auth_headers())
        # 2026-12-13 审查 M4：initialize 必须强制不带会话头——旧 session_id
        # 若已失效（服务端重启/会话过期），带上去连 initialize 都会被判 404。
        is_initialize = (isinstance(payload, dict)
                         and payload.get("method") == "initialize")
        if self.session_id and not is_initialize:
            headers["Mcp-Session-Id"] = self.session_id
        req = urllib.request.Request(self.url if self.mode != "sse" else self.endpoint,
                                     data=data, headers=headers, method="POST")
        return urllib.request.urlopen(req, timeout=timeout)

    def _handshake(self, timeout):
        self._rpc("initialize", {
            "protocolVersion": "2024-11-05", "capabilities": {},
            "clientInfo": {"name": "aio-mcp", "version": CLIENT_VERSION}})
        self._notify("notifications/initialized", {})

    def _rpc(self, method, params, timeout=None):
        timeout = timeout or self.timeout
        rid = self._new_id()
        payload = {"jsonrpc": "2.0", "id": rid, "method": method, "params": params}
        if self.mode == "sse":
            q = self._register(rid)
            try:
                self._post(payload, timeout).read()
                try:
                    msg = q.get(timeout=timeout)
                except queue.Empty:
                    raise HttpUpstreamError(f"{method} timeout")
            finally:
                self._unregister(rid)
        else:
            try:
                msg = self._rpc_streamable(payload, rid, timeout)
            except urllib.error.HTTPError as e:
                # 2026-12-13 审查 M4：会话过期（404/409 unknown session）时
                # 清掉旧 session_id，重放一次 initialize，再重试本请求一次。
                if e.code in (404, 409) and method != "initialize":
                    self.session_id = None
                    self.endpoint = None
                    self._handshake(timeout)
                    rid = self._new_id()
                    payload["id"] = rid
                    msg = self._rpc_streamable(payload, rid, timeout)
                else:
                    raise HttpUpstreamError(f"{method} HTTP {e.code}")
        if "error" in msg:
            raise HttpUpstreamError(f"{method} error: {msg['error']}")
        return msg

    def _rpc_streamable(self, payload, rid, timeout):
        resp = self._post(payload, timeout)
        # 2026-12-13 审查 M4：只有响应真的带会话头才更新；旧头不沿用。
        sid = resp.headers.get("Mcp-Session-Id")
        if sid:
            self.session_id = sid
        ctype = resp.headers.get("Content-Type", "")
        if "text/event-stream" in ctype:
            return self._read_sse_for_id(resp, rid, timeout)
        # 2026-12-13 审查 L11：非 SSE 响应先看状态码与 Content-Type。
        # 原实现直接 json.loads(resp.read())：202/204 空体与 HTML 错误页
        # 都会抛 JSONDecodeError，把服务端语义错误伪装成解析错。
        status = getattr(resp, "status", 200)
        body = resp.read()
        if status in (202, 204) or not body.strip():
            return {"jsonrpc": "2.0", "id": rid, "result": {}}
        if "json" not in ctype.lower():
            raise HttpUpstreamError(
                f"bad response status={status} content-type={ctype}")
        try:
            return json.loads(body.decode("utf-8"))
        except Exception:
            raise HttpUpstreamError(
                f"bad response status={status} content-type={ctype}")

    def _notify(self, method, params):
        payload = {"jsonrpc": "2.0", "method": method, "params": params}
        try:
            self._post(payload, 10).read()
        except Exception:
            pass

    def _register(self, rid):
        q = queue.Queue(maxsize=1)
        with self.resp_lock:
            self.responses[rid] = q
        return q

    def _unregister(self, rid):
        with self.resp_lock:
            self.responses.pop(rid, None)

    def _start_sse_stream(self):
        headers = {"Accept": "text/event-stream"}
        headers.update(self._auth_headers())
        req = urllib.request.Request(self.url, headers=headers, method="GET")
        resp = urllib.request.urlopen(req, timeout=30)
        # 2026-12-13 审查 M5：建连超时 30s 与读空闲超时分开。urllib 的 timeout
        # 会落到 socket 上，30s 内没有新帧（健康 SSE 常常几十秒无事件）就被判死，
        # watchdog 会把完全健康的上游反复重启。读侧改用长空闲阈值。
        try:
            sock = resp.fp.raw._sock
            sock.settimeout(SSE_IDLE_TIMEOUT)
        except Exception:
            pass
        with self.stream_lock:
            self.stream_gen += 1
            gen = self.stream_gen
            old = self.stream_resp
            self.stream_resp = resp
            self.endpoint = None
            self.last_event_ts = time.time()
        # 旧读流可能还阻塞在 read 上；关掉它的 response 让其退出。
        if old is not None:
            try:
                old.close()
            except Exception:
                pass

        def loop():
            event = None
            data_lines = []
            idle_misses = 0
            try:
                while True:
                    try:
                        raw = resp.readline()
                    except socket.timeout:
                        # 空闲超时不等于断流：连续 3 次（约 30 分钟）无数据才放弃。
                        idle_misses += 1
                        if idle_misses >= 3:
                            raise
                        continue
                    if not raw:
                        break
                    idle_misses = 0
                    if self.stopping:
                        return
                    self.last_event_ts = time.time()
                    line = raw.decode("utf-8", "replace").rstrip("\r\n")
                    if line.startswith("event:"):
                        event = line[6:].strip()
                    elif line.startswith("data:"):
                        data_lines.append(line[5:].strip())
                    elif line == "":
                        if not data_lines:
                            event = None
                            continue
                        data = "\n".join(data_lines)
                        data_lines = []
                        if event == "endpoint":
                            with self.stream_lock:
                                if self.stream_gen == gen:
                                    self.endpoint = urllib.parse.urljoin(self.url, data)
                        elif event in (None, "message"):
                            try:
                                msg = json.loads(data)
                            except Exception:
                                continue
                            if not isinstance(msg, dict):
                                continue
                            with self.stream_lock:
                                if self.stream_gen != gen:
                                    continue
                            with self.resp_lock:
                                q = self.responses.get(msg.get("id"))
                            if q:
                                q.put(msg)
                        event = None
            except Exception as e:
                self.last_error = f"stream {type(e).__name__}"
            finally:
                # 只有仍是当前代次时才允许清 ready；否则会误清新流刚建立的可用状态。
                with self.stream_lock:
                    if self.stream_gen == gen:
                        self.ready = False
                        self.stream_resp = None

        self.stream_thread = threading.Thread(target=loop, daemon=True)
        self.stream_thread.start()
        deadline = time.time() + 30
        while time.time() < deadline and not self.endpoint:
            time.sleep(0.05)
        if not self.endpoint:
            # 2026-12-13 审查 L12：建连失败必须把已建立的 SSR 流回收干净，
            # 原实现抛错时 resp 未关闭、读线程还活着、stream_resp 悬空。
            with self.stream_lock:
                if self.stream_gen == gen:
                    self.stream_gen += 1
                    self.stream_resp = None
            try:
                resp.close()
            except Exception:
                pass
            raise HttpUpstreamError("sse endpoint not received")

    def _read_sse_for_id(self, resp, rid, timeout):
        end = time.time() + timeout
        event = None
        data_lines = []
        while time.time() < end:
            raw = resp.readline()
            if not raw:
                break
            line = raw.decode("utf-8", "replace").rstrip("\r\n")
            if line.startswith("event:"):
                event = line[6:].strip()
            elif line.startswith("data:"):
                data_lines.append(line[5:].strip())
            elif line == "":
                if not data_lines:
                    event = None
                    continue
                data = "\n".join(data_lines)
                data_lines = []
                try:
                    msg = json.loads(data)
                except Exception:
                    event = None
                    continue
                if msg.get("id") == rid:
                    return msg
                event = None
        raise HttpUpstreamError("stream response timeout")

    def stop(self):
        self.stopping = True
        # 2026-12-13 审查 M4：停机即清会话标识与就绪位，下次启动从干净状态握手。
        self.session_id = None
        self.endpoint = None
        self.ready = False
        # 作废旧读流代次并关闭 response：只置 stopping 不够，
        # resume() 会在旧线程退出前把它清回 False。
        with self.stream_lock:
            self.stream_gen += 1
            resp = self.stream_resp
            self.stream_resp = None
        if resp is not None:
            try:
                resp.close()
            except Exception:
                pass
