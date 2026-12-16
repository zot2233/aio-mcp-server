"""只读审查用探针：不修改仓库，仅导入 server.py 做行为取证。"""
import sys, os, threading, time, json
sys.path.insert(0, "/workspace/aio-mcp-server-vm59alxo")
import server


class L:
    def __init__(self):
        self.lines = []
        self.events = []

    def log(self, m):
        self.lines.append(str(m))

    def emit(self, ev, **_k):
        self.events.append(ev)
        return len(self.events)

    def _path(self):
        return "/tmp/x.log"


class Pool:
    def __init__(self, name, ready=True, ever_ready=True):
        self.name = name
        self.ready = ready
        self.ever_ready = ever_ready
        self.queue_mode = "fifo"
        self.max_concurrency = 1
        self.queue_timeout = 5.0
        self.queue_priority = 5
        self.enabled = True
        self.waiting = []
        self.active_jobs = {}
        self.active = None
        self.routes = {}
        self.tools = []
        self.durations = {}

    def quantile_for(self, native, q):
        return 1.0, False


class Limits:
    global_max = 8

    def upstream_limit(self, up):
        return 1

    def tool_limit(self, tool, up_limit):
        return up_limit

    def group_for(self, tool):
        return self.groups.get(tool) if hasattr(self, "groups") else None


def job_of(ticket, pool, group=None):
    j = server.Job(ticket, "upstream", "t", "t", {}, lambda *_: None)
    j.pool = pool
    j.upstream = pool
    j.group = group
    return j


def probe_kill_switch():
    hub = object.__new__(server.AioServer)
    hub.logger = L()
    hub.cfg = {"kill_switch": {}}
    hub.kill_switch = False
    hub.kill_switch_snapshot = {}
    hub.auth_intent = {}
    hub.config_lock = threading.RLock()
    hub.save_config = lambda: (True, "")
    ups = []
    for n, en in (("a", True), ("b", False), ("c", True)):
        u = Pool(n)
        u.enabled = en
        u.spec = {"name": n, "enabled": en}
        u.resume = lambda: None
        u.start_once = lambda: True
        u.stop = lambda u=u: ups_stopped.append(u.name)
        ups.append(u)
    ups_stopped = []
    hub.upstreams = ups

    class S:
        def __init__(self):
            self.calls = []

        def cancel_pool(self, name, reason=""):
            self.calls.append((name, reason))
            return 0
    hub.scheduler = S()
    r1 = hub._admin("admin/kill_switch", {"enabled": True})
    snap1 = dict(hub.kill_switch_snapshot)
    r2 = hub._admin("admin/kill_switch", {"enabled": True})
    snap2 = dict(hub.kill_switch_snapshot)
    r3 = hub._admin("admin/kill_switch", {"enabled": False})
    print("KILL r1=", json.dumps(r1, ensure_ascii=False))
    print("KILL r2=", json.dumps(r2, ensure_ascii=False))
    print("KILL r3=", json.dumps(r3, ensure_ascii=False))
    print("KILL snap1=", snap1, "snap2=", snap2,
          "same=", snap1 == snap2)
    print("KILL enabled_after_off=", [(u.name, u.enabled) for u in ups])
    print("KILL stop_calls=", ups_stopped)


def probe_stop_releases_queue():
    log = L()
    limits = Limits()
    sched = server.Scheduler(None, limits, [], log)
    up = object.__new__(server.Upstream)
    up.name = "u1"
    up.enabled = True
    up.ready = True
    up.ever_ready = True
    up.spec = {"name": "u1"}
    up.stopping = False
    up.life_lock = threading.RLock()
    up.lifecycle_gen = 0
    up.remote_rpc = None
    up.proc = None
    up.proc_pgid = None
    up.logger = log
    up.scheduler = sched
    up.limits = limits

    limits.group_for = lambda tool: "g1" if tool == "t" else None
    j1 = job_of(1, up, group="g1")
    sched.submit(j1, 1, 1, "g1")
    j2 = job_of(2, up, group="g1")
    try:
        sched.submit(j2, 1, 1, "g1")
        print("MUTEX second submit unexpectedly accepted")
    except server.MutexBusy as e:
        print("MUTEX conf lict expected:", type(e).__name__)

    print("BEFORE stop: waiting=", len(sched.waiting),
          "group_owner=", list(sched.group_owner))
    up.stop()
    time.sleep(0.05)
    print("AFTER stop: waiting=", len(sched.waiting),
          "group_owner=", list(sched.group_owner),
          "j1.state=", j1.state, "j1.event=", j1.event.is_set(),
          "j1.result=", (j1.result or {}).get("isError"))
    # 互斥组释放后可再次占用
    j3 = job_of(3, up, group="g1")
    try:
        sched.submit(j3, 1, 1, "g1")
        print("MUTEX re-acquire after stop: OK")
    except server.MutexBusy:
        print("MUTEX re-acquire after stop: STILL BUSY (leak)")


def probe_finish_exception():
    log = L()
    limits = Limits()
    sched = server.Scheduler(None, limits, [], log)
    j = server.Job(9, "upstream", "t", "t", {}, None)
    j.pool = None
    try:
        sched.finish(j)
        print("FINISH no raise")
    except Exception as e:
        print("FINISH raised:", type(e).__name__, e)
    print("FINISH event_set=", j.event.is_set(), "state=", j.state)


def probe_tool_name_stability():
    hub = object.__new__(server.AioServer)
    hub.logger = L()
    hub.name_lock = threading.Lock()
    hub._base_names = set()
    hub.proc_routes = {}
    hub.proc_aliases = {}
    hub.disabled_tools = set()
    hub.tool_aliases = {}
    hub.name_renames = []
    hub.name_collisions = []
    hub._save_tool_manifest = lambda: None
    hub.manifest_path = ""
    hub.proc_defs = []
    hub.admin_tools = lambda: []

    import types
    def mk(name, raw_prefix, tools):
        u = types.SimpleNamespace(
            name=name, raw_name=name, raw_prefix=raw_prefix,
            tools=[{"name": t, "description": "", "inputSchema": {}} for t in tools],
            routes={}, exposed_tools=[], enabled=True, ever_ready=True,
            ready=True, manifest_tools=[])
        return u

    # 两个上游都暴露裸名 search（prefix 为空），配置顺序 alpha 在前
    a = mk("alpha", "", ["search"])
    b = mk("beta", "", ["search"])
    hub.upstreams = [a, b]
    # 阶段1：alpha 未就绪（tools 为空），只有 beta 就绪
    a.tools = []
    hub._rebuild_exposed_tools()
    print("AGG phase1 alpha=", list(a.routes), "beta=", list(b.routes))
    print("AGG phase1 tools_list=", [t["name"] for t in hub.tools_list()])
    # 阶段2：alpha 就绪，触发重建（模拟慢上游 30s 后到达）
    a.tools = [{"name": "search", "description": "", "inputSchema": {}}]
    hub._rebuild_exposed_tools()
    print("AGG phase2 alpha=", list(a.routes), "beta=", list(b.routes))
    print("AGG phase2 tools_list=", [t["name"] for t in hub.tools_list()])
    print("AGG aliases=", dict(hub.tool_aliases),
          "renames=", hub.name_renames)


for fn in (probe_kill_switch, probe_stop_releases_queue,
           probe_finish_exception, probe_tool_name_stability):
    print("=" * 20, fn.__name__)
    try:
        fn()
    except Exception as e:
        import traceback
        traceback.print_exc()
