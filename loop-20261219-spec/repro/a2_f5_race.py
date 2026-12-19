#!/usr/bin/env python3
"""A-2 复现：取消落在 reserve→submit 窗口时，Scheduler.submit 把具体原因
改写成 "cancelled"，_cancel_outcome 因此返回 None，调用方只回通用 CANCELLED。

只读：不启动上游、不写盘。用法：python3 a2_f5_race.py <repo>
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


class Limits:
    global_max = 4

    def upstream_limit(self, _up):
        return 1

    def tool_limit(self, _tool, _up):
        return 1

    def group_for(self, _tool):
        return None


class Pool:
    name = "gh"


def case(reason):
    sched = server.Scheduler(None, Limits(), [], Logger())
    job = server.Job(server.new_ticket(), "upstream", "gh_pr", "pr", {}, None)
    job.pool = Pool()
    job.mode = "fifo"
    # 1) 调用方刚 reserve，尚未 submit（server.py:1853-1855 的真实窗口）
    sched.reserve(job)
    # 2) 取消先到：kill switch / 工具关闭 / 上游停用 / 排队超龄
    sched.cancel_pool("gh", reason)
    state_at_cancel = job.state
    result_at_cancel = job.result
    # 3) 随后 submit 才拿到 cv
    enq = sched.submit(job, 1, 1, None)
    outcome = server.AioServer._cancel_outcome(None, job)
    print(f"reason={reason}")
    print(f"  state_after_cancel={state_at_cancel!r} "
          f"result_kept={result_at_cancel is not None}")
    print(f"  submit_enqueued={enq} state_after_submit={job.state!r}")
    print(f"  _cancel_outcome={None if outcome is None else outcome['code']!r} "
          f"(None ⇒ 调用方回落通用「已取消」)")
    return job.state, (outcome or {}).get("code")


if __name__ == "__main__":
    rs = [case(r) for r in ("UPSTREAM_DISABLED", "TOOL_DISABLED", "KILL_SWITCH")]
    bad = [r for r in rs if r[0] != r[0] and True]
    print("\nSUMMARY", rs)
    print("VERDICT: BUG PRESENT (submit 把具体原因抹成 cancelled，终答退化为 CANCELLED)"
          if all(s == "cancelled" and c is None for s, c in rs)
          else "VERDICT: fixed")
