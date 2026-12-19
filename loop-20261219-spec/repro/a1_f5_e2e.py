#!/usr/bin/env python3
"""A-1 复现：Upstream.stop() 固定以 UPSTREAM_DOWN 结清排队任务，
具体停机原因（UPSTREAM_DISABLED / KILL_SWITCH / OAUTH_REVOKED）永远到不了调用方。

只读：不启动任何真实上游进程，不写盘。用法：python3 a1_f5_e2e.py <repo>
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


def one_case(reason_from_caller):
    spec = {"name": "gh", "command": "/bin/echo"}
    up = server.Upstream(spec, {}, Logger())
    up.ready = True
    up.ever_ready = True
    sched = server.Scheduler(None, Limits(), [up], Logger())
    up.scheduler = sched
    up.limits = Limits()
    up._kill_proc = lambda *a, **k: None

    job = server.Job(server.new_ticket(), "upstream", "gh_pr", "pr", {}, None)
    job.upstream = up
    job.pool = up
    job.mode = up.queue_mode
    sched.reserve(job)
    sched.submit(job, 1, 1, None)
    assert job.state == "queued", job.state

    # 与 server.py:4924-4926（admin/set_enabled 关停）、5019-5022（kill switch）、
    # 5096-5097（OAuth revoked）三处调用点同序：先 stop()，再补具体原因。
    up.stop()
    hit_after_stop = sched.cancel_pool(up.name, reason_from_caller)

    outcome = server.AioServer._cancel_outcome(None, job)
    print(f"caller_reason={reason_from_caller}")
    print(f"  job.state={job.state!r}  cancel_pool(specific)_hits={hit_after_stop}")
    print(f"  _cancel_outcome=None? {outcome is None}  -> code="
          f"{(outcome or {}).get('code')!r}")
    print(f"  caller_sees_text={(outcome or {}).get('text')!r}")
    return job.state, (outcome or {}).get("code")


if __name__ == "__main__":
    results = [one_case(r) for r in
               ("UPSTREAM_DISABLED", "KILL_SWITCH", "OAUTH_REVOKED")]
    states = {r[0] for r in results}
    codes = {r[1] for r in results}
    print("\nSUMMARY states=%s codes=%s" % (sorted(states), sorted(codes)))
    print("VERDICT: BUG PRESENT (具体原因被固定文案覆盖)"
          if states == {"UPSTREAM_DOWN"} else "VERDICT: fixed")
