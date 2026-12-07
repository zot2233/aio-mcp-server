#!/usr/bin/env python3
"""HTTP 传输：下游 streamable-http / SSE，上游 sse / streamable-http 客户端。

鉴权：Bearer token；缺失或错误返回 401 并带 WWW-Authenticate 挑战。
令牌通过回调按请求解析，不缓存。
"""
import hmac
import json
import queue
import socket
import threading
import time
import urllib.parse
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class AuthError(Exception):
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
    server_version = "aio-mcp/0.1"

    def log_message(self, fmt, *args):
        pass

    # 由 server 注入
    @property
    def hub(self):
        return self.server.hub

    def _read_json(self):
        # 2026-12-04 交叉审查 R2：int() 原在 try 外，畸形 Content-Length
        # （如 "abc"）抛未捕获 ValueError 断掉该连接。现纳入容错，
        # 非法一律按解析失败回 -32700，连接保持可用。
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except (TypeError, ValueError):
            return None
        if n <= 0:
            return None
        try:
            return json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:
            return None

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    # ---------- streamable-http ----------
    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if path not in ("/mcp", "/messages"):
            self._json({"error": "not found"}, 404)
            return
        if not _check_bearer(self, self.hub.http_token_provider):
            _challenge(self)
            return
        req = self._read_json()
        if req is None:
            self._json({"jsonrpc": "2.0", "id": None,
                        "error": {"code": -32700, "message": "parse error"}}, 400)
            return
        if path == "/messages":
            sid = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get(
                "sessionId", [""])[0]
            sess = self.hub.sse_sessions.get(sid)
            if not sess:
                self._json({"error": "unknown session"}, 404)
                return
            sess["queue"].put(req)
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        # 每个 HTTP 请求独立上下文：initialize 上报的 clientInfo 不跨请求串号。
        # 共享 Bearer 只证明持有令牌，不能把自报名称升级为认证身份。
        conn_ctx = {"client_name": "unknown", "client_version": "",
                    "connection_id": "http-" + uuid.uuid4().hex,
                    "transport": "http"}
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
                write_lock = threading.Lock()

                def write_event(obj):
                    data = json.dumps(obj, ensure_ascii=False)
                    with write_lock:
                        self.wfile.write(f"event: message\ndata: {data}\n\n".encode())
                        self.wfile.flush()

                resp = self.hub.dispatch_sync(req, on_notification=write_event,
                                              conn_ctx=conn_ctx)
                if resp is not None:
                    write_event(resp)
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
        q = queue.Queue()
        conn_ctx = {"client_name": "unknown", "client_version": "",
                    "connection_id": "sse-" + sid, "transport": "http"}
        self.hub.sse_sessions[sid] = {"queue": q, "created": time.time(),
                                      "conn_ctx": conn_ctx}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        # 2026-12-04：SSE 流的写必须串行化。
        # 进度通知由调度线程回调（Job.notify_update → on_notification），与本 SSE 线程
        # 并发写同一个 wfile；不加锁会交错出坏帧（data 被截断/粘包）。
        # 新版 close-delimited SSE 分支已有 write_lock，旧 SSE 分支此前漏了。
        sse_lock = threading.Lock()

        def write_raw(chunk):
            with sse_lock:
                self.wfile.write(chunk)
                self.wfile.flush()

        def write_message(obj):
            data = json.dumps(obj, ensure_ascii=False)
            write_raw(f"event: message\ndata: {data}\n\n".encode())

        try:
            write_raw(
                f"event: endpoint\ndata: /messages?sessionId={sid}\n\n".encode())
            while not self.hub.http_stopping:
                try:
                    req = q.get(timeout=15)
                except queue.Empty:
                    write_raw(b": ping\n\n")
                    continue
                if req is None:
                    break

                resp = self.hub.dispatch_sync(req, on_notification=write_message,
                                              conn_ctx=conn_ctx)
                if resp is not None:
                    write_message(resp)
        except Exception:
            pass
        finally:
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

    def start(self):
        httpd = ThreadingHTTPServer((self.host, self.port), _Handler)
        httpd.hub = self.hub
        httpd.daemon_threads = True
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
        if self.mode == "sse":
            self._start_sse_stream()
        self._rpc("initialize", {
            "protocolVersion": "2024-11-05", "capabilities": {},
            "clientInfo": {"name": "aio-mcp", "version": "0.1.0"}})
        self._notify("notifications/initialized", {})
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
        if self.session_id:
            headers["Mcp-Session-Id"] = self.session_id
        req = urllib.request.Request(self.url if self.mode != "sse" else self.endpoint,
                                     data=data, headers=headers, method="POST")
        return urllib.request.urlopen(req, timeout=timeout)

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
            resp = self._post(payload, timeout)
            self.session_id = resp.headers.get("Mcp-Session-Id") or self.session_id
            ctype = resp.headers.get("Content-Type", "")
            if "text/event-stream" in ctype:
                msg = self._read_sse_for_id(resp, rid, timeout)
            else:
                msg = json.loads(resp.read().decode())
        if "error" in msg:
            raise HttpUpstreamError(f"{method} error: {msg['error']}")
        return msg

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
        with self.stream_lock:
            self.stream_gen += 1
            gen = self.stream_gen
            old = self.stream_resp
            self.stream_resp = resp
            self.endpoint = None
        # 旧读流可能还阻塞在 read 上；关掉它的 response 让其退出。
        if old is not None:
            try:
                old.close()
            except Exception:
                pass

        def loop():
            event = None
            data_lines = []
            try:
                for raw in resp:
                    if self.stopping:
                        return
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
