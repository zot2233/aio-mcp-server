#!/usr/bin/env python3
"""A-6 复现：HTTP POST + progressToken 的 SSE 分支每请求泄漏一个 Outbox 写线程。

do_POST 的 use_sse 分支创建 Outbox 后只 wait_empty()，从不 close()；
Outbox._run 永久阻塞在 Condition.wait()。do_GET 的 SSE 分支则在 finally 里
close()，两边不对称。
"""
import json
import sys
import threading
import time
import urllib.request

REPO = sys.argv[1]
sys.path.insert(0, REPO)
import http_transport  # noqa: E402

TOKEN = "spec-token"


class Hub:
    http_token_provider = staticmethod(lambda: TOKEN)
    http_stopping = False
    sse_sessions = {}
    settings = {}
    max_inflight_calls = 4

    def dispatch_sync(self, req, on_notification=None, conn_ctx=None):
        if on_notification is not None:
            on_notification({"jsonrpc": "2.0", "method": "notifications/progress",
                             "params": {"progressToken": 1, "progress": 1}})
        return {"jsonrpc": "2.0", "id": req.get("id"), "result": {"ok": True}}

    def register_client_sender(self, *_a, **_k):
        pass

    def unregister_client_sender(self, *_a, **_k):
        pass

    def _unregister_active_client(self, *_a, **_k):
        pass

    def get_call_slots(self, _k):
        return None


def count_outbox_threads():
    return len([t for t in threading.enumerate()
                if t.name in ("outbox-post-sse", "outbox-unix")])


def main():
    hub = Hub()
    tr = http_transport.HttpTransport(hub, "127.0.0.1", 0, hub.http_token_provider)
    host, port = tr.start()
    url = f"http://{host}:{port}/mcp"
    base = count_outbox_threads()
    print("outbox_threads_before=%d" % base)
    n = 20
    for i in range(n):
        body = json.dumps({"jsonrpc": "2.0", "id": i + 1, "method": "tools/call",
                           "params": {"name": "t", "arguments": {},
                                      "_meta": {"progressToken": i + 1}}}).encode()
        r = urllib.request.Request(url, data=body, method="POST", headers={
            "Content-Type": "application/json",
            "Accept": "text/event-stream",
            "Authorization": "Bearer " + TOKEN,
        })
        with urllib.request.urlopen(r, timeout=10) as resp:
            resp.read()
        time.sleep(0.05)
    time.sleep(1.0)
    after = count_outbox_threads()
    print("requests=%d outbox_threads_after=%d leaked=%d" % (n, after, after - base))
    tr.stop()
    time.sleep(0.5)
    print("outbox_threads_after_transport_stop=%d" % count_outbox_threads())
    print("VERDICT: BUG PRESENT (每请求泄漏 1 个 Outbox 写线程，且不受 transport.stop 回收)"
          if after - base >= n else "VERDICT: fixed")


if __name__ == "__main__":
    main()
