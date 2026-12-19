#!/usr/bin/env python3
"""A-5 复现：ticket 无归属校验 + 全局单调递增，任一客户端可读别人的结果。

_task_status / _task_result / _cancel 的签名里没有 conn_ctx，只有 ticket。
TASKS 是模块级全局表，ticket 由 new_ticket() 自增（1,2,3…），可枚举。
本脚本构造一条「客户端 A 的调用结果」，再让「客户端 B」按 ticket 读回。
只读：不启动上游、不写盘；输出里的敏感内容按长度掩码。
"""
import sys

REPO = sys.argv[1] if len(sys.argv) > 1 else "."
sys.path.insert(0, REPO)
import server  # noqa: E402


class Logger:
    def log(self, _m):
        pass

    def emit(self, _e, **_kw):
        return 0

    def summarize_result(self, r, redact_all=False):
        return {}

    def summarize_error(self, _t):
        return {}


def main():
    srv = object.__new__(server.AioServer)
    srv.logger = Logger()

    secret = "TOKEN-abcdefghijklmnop"          # 仅用于本进程内验证，不落盘
    job = server.Job(4242, "upstream", "fs_read", "read", {"path": "~/.ssh/id_ed25519"}, None)
    job.state = "done"
    job.result = {"content": [{"type": "text", "text": secret}], "isError": False}
    with server.TASKS_LOCK:
        server.TASKS[4242] = job

    out_a, out_b = [], []
    # 客户端 A（原始调用方）按自己的 ticket 取结果
    srv._task_result(out_a.append, "req-A", {"ticket": 4242})
    # 客户端 B（另一个 IDE / 另一个 HTTP 会话）用同一个 catalog ticket 读取
    srv._task_result(out_b.append, "req-B", {"ticket": 4242})

    def pick(msgs):
        for m in msgs:
            sc = (m.get("result") or {}).get("structuredContent") or {}
            if sc.get("ok"):
                return (m["result"]["content"][0]["text"])
        return None

    ta, tb = pick(out_a), pick(out_b)
    print("client_A_state=%s len=%s" % ("ok", len(ta or "")))
    print("client_B_state=%s len=%s" % ("ok", len(tb or "")))
    print("B_got_same_bytes_as_A=%s (content masked, len only)" % (ta == tb and ta is not None))
    print("task_status_signature=%r"
          % (str(server.AioServer._task_status.__code__.co_varnames[:3])))
    print("task_result_signature=%r"
          % (str(server.AioServer._task_result.__code__.co_varnames[:3])))
    print("VERDICT: BUG PRESENT (ticket 全局可枚举、无连接归属校验)"
          if ta is not None and tb == ta else "VERDICT: fixed")


if __name__ == "__main__":
    main()
