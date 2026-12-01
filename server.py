#!/usr/bin/env python3
"""aio-mcp v2：本机 MCP 聚合与调度守护进程。

要点：
- 每个上游一条 FIFO 队列 + 单工作线程；跨上游并行，同一上游单飞。
- progress 帧带 ticket / position / eta_sec / estimated；队列缩短时主动推送新位次。
- 上游启动失败或运行中崩溃时隔离，watchdog 后台重试；其余上游不受影响。
- process_tools.json 中的 CLI 工具由内置执行器按 manifest 运行，全局并发上限可配。
- 运行日志落 iCloud AI_sync/logs/aio-mcp/，按日轮转并按保留上限清理。
"""
import argparse
import collections
import datetime as _dt
import glob
import json
import os
import queue
import re
import shlex
import signal
import socket
import subprocess
import sys
import threading
import time
import traceback

import auth
import http_transport

HOME = os.path.expanduser("~")
BASE = os.path.dirname(os.path.abspath(__file__))
VERSION = "0.1.0"
DEFAULT_CONFIG = os.path.join(BASE, "upstreams.json")
DEFAULT_SOCK = os.path.join(HOME, ".config/aisandbox/aio-mcp/server.sock")
FALLBACK_LOG_DIR = os.path.join(HOME, ".config/aisandbox/aio-mcp/logs")
FALLBACK_PROC = os.path.join(BASE, "process_tools.json")
# 独占上游：会摸前台/GUI，忙时直接拒斥，不排队
EXCLUSIVE_UPSTREAMS = {"kimi-cu-browser", "title-refresh"}

TASKS = {}
TASKS_LOCK = threading.Lock()
TICKET = 0
TICKET_LOCK = threading.Lock()


def expand(p):
    return os.path.expanduser(os.path.expandvars(str(p)))


class Logger:
    def __init__(self, cfg):
        self.dir = expand(cfg.get("log_dir") or FALLBACK_LOG_DIR)
        self.keep_days = int(cfg.get("log_keep_days", 14))
        self.max_bytes = int(float(cfg.get("log_max_total_mb", 20)) * 1024 * 1024)
        self.lock = threading.Lock()
        self.day = self._today()
        try:
            os.makedirs(self.dir, exist_ok=True)
            probe = os.path.join(self.dir, ".write-test")
            with open(probe, "a"):
                pass
            os.unlink(probe)
        except Exception:
            self.dir = FALLBACK_LOG_DIR
            os.makedirs(self.dir, exist_ok=True)
        self.prune()

    @staticmethod
    def _today():
        return _dt.date.today().strftime("%Y%m%d")

    def _path(self):
        return os.path.join(self.dir, f"aio-mcp-{self._today()}.log")

    def prune(self):
        files = sorted(glob.glob(os.path.join(self.dir, "aio-mcp-*.log")))
        now = time.time()
        keep = []
        for p in files:
            try:
                age_days = (now - os.path.getmtime(p)) / 86400.0
            except OSError:
                continue
            if age_days > self.keep_days:
                try:
                    os.remove(p)
                except OSError:
                    pass
            else:
                keep.append(p)
        total = 0
        sizes = {}
        for p in keep:
            try:
                sizes[p] = os.path.getsize(p)
                total += sizes[p]
            except OSError:
                pass
        for p in keep:
            if total <= self.max_bytes:
                break
            if p == self._path():
                continue
            try:
                os.remove(p)
                total -= sizes.get(p, 0)
            except OSError:
                pass

    def tail(self, n=120):
        try:
            with open(self._path(), encoding="utf-8", errors="replace") as f:
                lines = f.readlines()
            return [ln.rstrip("\n") for ln in lines[-max(1, int(n)):]]
        except Exception:
            return []

    def log(self, msg):
        now = time.time()
        stamp = time.strftime("[%Y-%m-%d %H:%M:%S", time.localtime(now))
        line = stamp + f".{int((now % 1) * 1000):03d}] " + str(msg) + "\n"
        with self.lock:
            if self._today() != self.day:
                self.day = self._today()
                self.prune()
            try:
                with open(self._path(), "a", encoding="utf-8") as f:
                    f.write(line)
            except Exception:
                pass


class UpstreamError(Exception):
    pass


class UpstreamTimeout(UpstreamError):
    pass


class UpstreamDown(UpstreamError):
    pass


class Job:
    def __init__(self, ticket, kind, tool, native, params, notify):
        self.ticket = ticket
        self.kind = kind
        self.tool = tool
        self.native = native
        self.params = params
        self.notify = notify
        self.enqueued = time.time()
        self.started_at = None
        self.finished_at = None
        self.state = "queued"
        self.result = None
        self.error = None
        self.position = 1
        self.eta = 8.0
        self.eta_p95 = self.eta
        self.estimated = True
        self.mode = "fifo"
        self.priority = 100
        self.cancellable = True
        self.cancelled = False
        self.event = threading.Event()
        self.spec = None
        self.upstream = None

    def notify_update(self):
        if not self.notify:
            return
        try:
            self.notify({
                "ticket": self.ticket, "position": self.position,
                "eta_sec": round(self.eta, 1),
                "eta_p95_sec": round(self.eta_p95, 1),
                "estimated": self.estimated,
                "mode": self.mode,
                "cancellable": self.cancellable,
                "started": False,
            })
        except Exception:
            pass

    def notify_started(self):
        if not self.notify:
            return
        try:
            self.notify({"ticket": self.ticket, "position": 0, "eta_sec": 0,
                         "eta_p95_sec": 0, "estimated": False,
                         "mode": self.mode, "cancellable": self.cancellable,
                         "started": True})
        except Exception:
            pass


def new_ticket():
    global TICKET
    with TICKET_LOCK:
        TICKET += 1
        return TICKET


class Upstream:
    def __init__(self, spec, settings, logger):
        self.spec = spec
        self.name = spec["name"]
        self.prefix = spec.get("prefix", self.name + "_")
        if spec.get("command"):
            self.cmd = [expand(spec["command"])] + [expand(a) for a in spec.get("args", [])]
        else:
            self.cmd = []
        self.timeout = float(spec.get("timeout_sec", 180))
        self.start_timeout = float(settings.get("start_timeout_sec", 30))
        self.backoff = float(settings.get("restart_backoff_sec", 3))
        self.env_spec = spec.get("env") or {}
        self.enabled = bool(spec.get("enabled", True))
        self.transport = str(spec.get("transport") or "stdio").lower()
        self.remote_rpc = (http_transport.HttpUpstreamRpc(spec, logger)
                           if self.transport in ("sse", "streamable-http", "http") else None)
        self.logger = logger
        self.next_id = 100
        self.proc = None
        self.reader = None
        self.responses = {}
        self.resp_lock = threading.Lock()
        self.rpc_lock = threading.Lock()
        self.ready = False
        self.ever_ready = False
        self.stopping = False
        self.restarting = False
        self.restart_lock = threading.Lock()
        self.tools = []
        self.routes = {}
        self.waiting = []
        self.active = None
        self.active_jobs = {}
        self.cv = threading.Condition()
        self.durations = collections.defaultdict(lambda: collections.deque(maxlen=20))
        # 排队策略：off=直通并发 / fifo=严格串行 / limit=最多 N 并发
        q = spec.get("queue") or {}
        self.queue_mode = str(q.get("mode") or "fifo").lower()
        if self.queue_mode not in ("off", "fifo", "limit"):
            self.queue_mode = "fifo"
        if self.queue_mode == "off":
            self.max_concurrency = 0           # 不限，直通
        elif self.queue_mode == "fifo":
            self.max_concurrency = 1
        else:
            self.max_concurrency = max(1, int(q.get("max_concurrency", 2)))
        self.queue_timeout = float(q.get("timeout_sec", settings.get("wait_limit_sec", 60)))
        self.queue_priority = int(q.get("priority", 100))
        self.workers = []
        self.ensure_workers(self.max_concurrency if self.queue_mode != "off" else 0)
        self.watchdog_thread = threading.Thread(target=self.watchdog_loop, daemon=True)
        self.watchdog_thread.start()
        self.retry_thread = None

    def ensure_workers(self, n):
        while len(self.workers) < n:
            t = threading.Thread(target=self.worker_loop, daemon=True)
            t.start()
            self.workers.append(t)

    # ---------- 进程 ----------
    def _env(self):
        env = os.environ.copy()
        path = env.get("PATH", "")
        for p in ("~/.local/node/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"):
            q = expand(p)
            if q not in path.split(":"):
                path = q + ":" + path
        env["PATH"] = path
        env.setdefault("PYTHONUNBUFFERED", "1")
        for k, v in self.env_spec.items():
            if isinstance(v, str) and v.startswith("${") and v.endswith("}"):
                v = os.environ.get(v[2:-1], "")
            if v:
                env[k] = v
        return env

    def start_once(self):
        try:
            if self.remote_rpc is not None:
                self.tools = self.remote_rpc.start()
            else:
                self._start_proc()
            self.ready = True
            self.ever_ready = True
            self.routes = {}
            for t in self.tools:
                native = t.get("name")
                if not native:
                    continue
                exposed = native if native.startswith(self.prefix) else self.prefix + native
                self.routes[exposed] = native
            with self.cv:
                self.cv.notify_all()
            self.logger.log(f"upstream {self.name} ready tools={len(self.tools)} exposed={len(self.routes)}")
            return True
        except Exception as e:
            self.ready = False
            self._kill_proc()
            self.logger.log(f"upstream {self.name} start fail: {type(e).__name__}: {e}")
            return False

    def _start_proc(self):
        self._kill_proc()
        stderr_log = self.spec.get("stderr_log")
        self.proc = subprocess.Popen(
            self.cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE if stderr_log else subprocess.DEVNULL,
            text=True, bufsize=1, env=self._env(), start_new_session=True,
        )
        if stderr_log:
            threading.Thread(target=self._stderr_loop,
                             args=(self.proc, expand(stderr_log)), daemon=True).start()
        with self.resp_lock:
            self.responses = {}
        self.reader = threading.Thread(target=self._reader_loop, args=(self.proc,), daemon=True)
        self.reader.start()
        self._rpc("initialize", {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "aio-mcp", "version": VERSION},
        }, timeout=self.start_timeout)
        self._write({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
        msg = self._rpc("tools/list", {}, timeout=self.start_timeout)
        tools = ((msg.get("result") or {}).get("tools") or [])
        if not isinstance(tools, list):
            raise UpstreamError("tools/list invalid")
        self.tools = tools

    def _stderr_loop(self, proc, path):
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "a", encoding="utf-8") as f:
                for line in proc.stderr:
                    f.write(line)
                    f.flush()
        except Exception:
            pass

    def _reader_loop(self, proc):
        try:
            for line in proc.stdout:
                line = line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except Exception:
                    continue
                if "id" not in msg:
                    continue
                with self.resp_lock:
                    q = self.responses.pop(msg["id"], None)
                if q:
                    try:
                        q.put_nowait(msg)
                    except Exception:
                        pass
        except Exception:
            pass
        finally:
            with self.resp_lock:
                pending = list(self.responses.values())
                self.responses.clear()
            for q in pending:
                try:
                    q.put_nowait(None)
                except Exception:
                    pass
            self.ready = False
            if not self.stopping:
                self.logger.log(f"upstream {self.name} reader exit rc={proc.poll()}")

    def _write(self, obj):
        p = self.proc
        if not p or p.poll() is not None:
            raise UpstreamDown("process not running")
        try:
            p.stdin.write(json.dumps(obj) + "\n")
            p.stdin.flush()
        except Exception as e:
            raise UpstreamDown(f"write failed: {e}")

    def _rpc(self, method, params, timeout=None):
        timeout = self.timeout if timeout is None else timeout
        if self.remote_rpc is not None:
            return self.remote_rpc._rpc(method, params, timeout=timeout)
        q = queue.Queue(maxsize=1)
        # 仅在分配 id 与写入时持锁；等待响应期间释放，允许 limit/off 模式并发在途
        with self.rpc_lock:
            p = self.proc
            if not p or p.poll() is not None:
                raise UpstreamDown("process not running")
            self.next_id += 1
            rid = self.next_id
            with self.resp_lock:
                self.responses[rid] = q
            try:
                self._write({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
            except Exception:
                with self.resp_lock:
                    self.responses.pop(rid, None)
                raise
        try:
            msg = q.get(timeout=timeout)
        except queue.Empty:
            with self.resp_lock:
                self.responses.pop(rid, None)
            raise UpstreamTimeout(f"{method} timeout after {timeout}s")
        except Exception:
            with self.resp_lock:
                self.responses.pop(rid, None)
            raise
        if msg is None:
            raise UpstreamDown("process died during request")
        if "error" in msg:
            raise UpstreamError(f"{method} error: {json.dumps(msg['error'], ensure_ascii=False)}")
        return msg

    def _kill_proc(self):
        p = self.proc
        self.proc = None
        if not p:
            return
        try:
            if p.poll() is None:
                os.killpg(os.getpgid(p.pid), signal.SIGKILL)
        except Exception:
            try:
                p.kill()
            except Exception:
                pass
        try:
            p.wait(timeout=2)
        except Exception:
            pass

    def restart_async(self, reason):
        with self.restart_lock:
            if self.restarting or self.stopping:
                return
            self.restarting = True
        self.logger.log(f"upstream {self.name} restart scheduled: {reason}")
        threading.Thread(target=self._restart_loop, daemon=True).start()

    def _restart_loop(self):
        try:
            while not self.stopping and not self.ready:
                self._kill_proc()
                if self.start_once():
                    return
                time.sleep(self.backoff)
        finally:
            with self.restart_lock:
                self.restarting = False

    def retry_async(self):
        if self.retry_thread and self.retry_thread.is_alive():
            return
        self.retry_thread = threading.Thread(target=self._restart_loop, daemon=True)
        self.retry_thread.start()

    def watchdog_loop(self):
        while not self.stopping:
            time.sleep(5)
            p = self.proc
            if p is not None and p.poll() is not None:
                self.ready = False
                self.restart_async(f"watchdog rc={p.returncode}")

    # ---------- 调度 ----------
    def quantile_for(self, native, q):
        """滑动分位数（近 20 次）。无样本时返回默认值并标记为估算。"""
        d = self.durations.get(native)
        if not d:
            return 8.0, True
        vals = sorted(d)
        if len(vals) == 1:
            return vals[0], False
        idx = min(len(vals) - 1, max(0, int(round(q * (len(vals) - 1)))))
        return vals[idx], False

    def _recompute_locked(self):
        now = time.time()
        conc = self.max_concurrency if self.queue_mode != "off" else max(1, len(self.active_jobs))
        # 先算当前在跑任务的剩余时间（p50 估计）
        remain = 0.0
        est0 = False
        for x in self.active_jobs.values():
            p50, is_est = self.quantile_for(x.native, 0.50)
            est0 = est0 or is_est
            if x.started_at:
                remain += max(0.2, p50 - (now - x.started_at))
            else:
                remain += p50
        ahead_work = remain
        ahead_p95 = remain
        # 位次按队列顺序 + 正在执行数
        pos = len(self.active_jobs)
        for j in self.waiting:
            pos += 1
            j.position = pos
            p50, e1 = self.quantile_for(j.native, 0.50)
            p95, _ = self.quantile_for(j.native, 0.95)
            j.eta = (ahead_work + p50) / max(1, conc)
            j.eta_p95 = (ahead_p95 + p95) / max(1, conc)
            j.estimated = est0 or e1
            ahead_work += p50
            ahead_p95 += p95

    def submit(self, exposed, native, params, notify):
        if not self.enabled:
            raise UpstreamDown(f"upstream {self.name} disabled")
        if not self.ready and not self.ever_ready:
            raise UpstreamDown(f"upstream {self.name} not ready")
        tk = new_ticket()
        job = Job(tk, "upstream", exposed, native, params, notify)
        job.mode = self.queue_mode
        job.priority = self.queue_priority
        job.upstream = self
        with TASKS_LOCK:
            TASKS[tk] = job
        if self.queue_mode == "off":
            job.cancellable = False
            threading.Thread(target=self._run_job, args=(job, True), daemon=True).start()
            self.logger.log(f"direct up={self.name} tool={native} ticket={tk} mode=off")
            return job
        with self.cv:
            self.waiting.append(job)
            # priority 小的先跑；同优先级保持入队顺序
            self.waiting.sort(key=lambda x: (x.priority, x.enqueued))
            self._recompute_locked()
            self.cv.notify_all()
        job.notify_update()
        self.logger.log(f"enqueue up={self.name} tool={native} ticket={tk} mode={self.queue_mode} "
                        f"pos={job.position} eta={job.eta:.1f}s p95={job.eta_p95:.1f}s "
                        f"qlen={len(self.waiting)}")
        return job

    def _run_job(self, job, direct=False):
        if not direct:
            job.state = "running"
            job.started_at = time.time()
            job.cancellable = False
        job.notify_started()
        t0 = time.time()
        resp = None
        err = None
        try:
            if not self.ready:
                raise UpstreamDown(f"upstream {self.name} restarting")
            resp = self._rpc("tools/call", {"name": job.native, "arguments": job.params},
                             timeout=self.timeout)
        except Exception as e:
            err = f"{type(e).__name__}: {e}"
        ran = time.time() - t0
        if err is None:
            self.durations[job.native].append(ran)
        with self.cv:
            job.finished_at = time.time()
            job.result = resp
            job.error = err
            job.state = "done" if err is None else "error"
            self.active_jobs.pop(job.ticket, None)
            self.active = next(iter(self.active_jobs.values()), None)
            self._recompute_locked()
            waiters = list(self.waiting)
        job.event.set()
        for w in waiters:
            w.notify_update()
        self.logger.log(f"done up={self.name} tool={job.native} ticket={job.ticket} "
                        f"ran={ran:.2f}s err={1 if err else 0} qlen={len(self.waiting)}")
        if err and ("timeout" in err.lower() or "died" in err.lower()):
            self.restart_async(err[:120])

    def worker_loop(self):
        while not self.stopping:
            with self.cv:
                while not self.stopping and (
                    not self.waiting or (self.ever_ready and not self.ready)
                    or len(self.active_jobs) >= self.max_concurrency
                ):
                    self.cv.wait(0.5)
                if self.stopping:
                    return
                job = self.waiting.pop(0)
                if job.cancelled:
                    job.event.set()
                    continue
                self.active_jobs[job.ticket] = job
                self.active = job
                job.started_at = time.time()
                self._recompute_locked()
                waiters = list(self.waiting)
            job.notify_started()
            for w in waiters:
                w.notify_update()
            self.logger.log(f"start up={self.name} tool={job.native} ticket={job.ticket} "
                            f"mode={self.queue_mode} waited={time.time() - job.enqueued:.2f}s")
            self._run_job(job)

    def cancel(self, ticket):
        with self.cv:
            for j in list(self.waiting):
                if j.ticket == ticket and not j.cancelled:
                    j.cancelled = True
                    j.state = "cancelled"
                    j.finished_at = time.time()
                    self.waiting.remove(j)
                    self._recompute_locked()
                    self.cv.notify_all()
                    j.event.set()
                    for w in list(self.waiting):
                        w.notify_update()
                    return True
            if ticket in self.active_jobs:
                return False   # 已在执行，不可取消
        return None

    def stop(self):
        self.stopping = True
        with self.cv:
            self.cv.notify_all()
        if self.remote_rpc is not None:
            self.remote_rpc.stop()
        else:
            self._kill_proc()


class AioServer:
    def __init__(self, cfg_path, proc_path, sock_path, log_dir_override=None):
        self.cfg_path = expand(cfg_path)
        with open(self.cfg_path, encoding="utf-8") as f:
            cfg = json.load(f)
        self.cfg = cfg
        settings = cfg.get("settings") or {}
        if log_dir_override:
            settings["log_dir"] = log_dir_override
        self.settings = settings
        self.logger = Logger(settings)
        self.sock_path = sock_path
        self.wait_limit = float(settings.get("wait_limit_sec", 60))
        self.process_concurrency = int(settings.get("process_concurrency", 4))
        self.proc_sem = threading.Semaphore(self.process_concurrency)
        self.proc_running = 0
        self.proc_waiting = 0
        self.proc_lock = threading.Lock()
        self.upstreams = [Upstream(s, settings, self.logger)
                          for s in cfg.get("upstreams", [])]
        self.cred_store = auth.CredentialStore()
        self.oauth = auth.OAuthManager(self.cred_store)
        for _u in self.upstreams:
            if _u.spec.get("oauth") and _u.remote_rpc is not None:
                _u.remote_rpc.set_token_provider(
                    lambda n=_u.name: self.oauth.access_token(n))
        self.sse_sessions = {}
        self.http_stopping = False
        self.http_transport = None
        self.http_token_provider = self._make_http_token_provider()
        self.proc_defs = []
        self.proc_routes = {}
        if settings.get("process_tools_enabled"):
            p = expand(proc_path or settings.get("process_manifest") or "process_tools.json")
            if not os.path.isabs(p):
                p = os.path.join(BASE, p)
            self._load_process_tools(p)
        self.prune_thread = threading.Thread(target=self._prune_loop, daemon=True)
        self.prune_thread.start()

    # ---------- 配置与鉴权 ----------
    def _make_http_token_provider(self):
        ref = (self.cfg.get("http") or {}).get("token_ref")
        if not ref:
            ref = os.environ.get("AIO_MCP_HTTP_TOKEN_REF")
        if not ref and os.environ.get("AIO_MCP_TOKEN"):
            ref = "env:AIO_MCP_TOKEN"
        if not ref:
            return lambda: None
        return lambda: self.cred_store.resolve(ref)

    def save_config(self):
        try:
            tmp = self.cfg_path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(self.cfg, f, ensure_ascii=False, indent=2)
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.cfg_path)
        except Exception as e:
            self.logger.log(f"config save fail: {type(e).__name__}")

    # ---------- process 工具 ----------
    def _load_process_tools(self, path):
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
            tools = data.get("tools") or []
        except Exception as e:
            self.logger.log(f"process manifest load fail: {e}")
            return
        for spec in tools:
            tid = spec.get("id")
            if not tid:
                continue
            if tid in self.proc_routes:
                self.logger.log(f"process tool duplicate id={tid}")
                continue
            self.proc_routes[tid] = spec
            self.proc_defs.append(self._process_def(spec))
        self.logger.log(f"process tools loaded={len(self.proc_defs)} path={path}")

    @staticmethod
    def _process_def(spec):
        props = {}
        required = []
        for p in spec.get("parameters") or []:
            name = p.get("name")
            if not name:
                continue
            if p.get("kind") == "stringArray":
                schema = {"type": "array", "items": {"type": "string"}}
            else:
                schema = {"type": "string"}
            if p.get("maximumLength"):
                schema["maxLength"] = p["maximumLength"]
            props[name] = schema
            if p.get("required"):
                required.append(name)
        cap = spec.get("capability")
        return {
            "name": spec["id"],
            "description": spec.get("summary") or spec.get("name") or spec["id"],
            "inputSchema": {"type": "object", "properties": props, "required": required},
            "annotations": {
                "title": spec.get("name") or spec["id"],
                "readOnlyHint": cap == "readOnly",
                "destructiveHint": cap == "destructive",
            },
        }

    def _build_argv(self, spec, args):
        values = dict(args or {})
        pattern = spec.get("argumentPattern") or []
        argv = [expand(spec["executablePath"])]
        for token in pattern:
            if token == "{args}":
                a = values.get("args")
                if a is None:
                    continue
                if isinstance(a, str):
                    a = shlex.split(a)
                if not isinstance(a, list) or not all(isinstance(x, str) for x in a):
                    raise ValueError("args must be a string array")
                argv.extend(a)
                continue
            def repl(m):
                key = m.group(1)
                if key not in values or values[key] is None:
                    raise ValueError(f"missing argument {key}")
                return str(values[key])
            argv.append(re.sub(r"\{([A-Za-z0-9_]+)\}", repl, token))
        if values.get("args") and "{args}" not in pattern:
            raise ValueError("args provided but tool does not accept args")
        for p in spec.get("parameters") or []:
            if p.get("required") and values.get(p.get("name")) in (None, ""):
                raise ValueError(f"missing required {p.get('name')}")
        return argv

    @staticmethod
    def _truncate(text, limit):
        b = text.encode("utf-8", "replace")
        if limit and len(b) > int(limit):
            cut = int(limit)
            return b[:cut].decode("utf-8", "ignore") + f"\n...[truncated {len(b) - cut} bytes]"
        return text

    def _run_process(self, job):
        spec = job.spec
        args = job.params
        started = time.time()
        with self.proc_lock:
            self.proc_waiting += 1
        self.proc_sem.acquire()
        with self.proc_lock:
            self.proc_waiting -= 1
            self.proc_running += 1
        try:
            job.started_at = time.time()
            job.state = "running"
            job.notify_started()
            argv = self._build_argv(spec, args)
            timeout = float(spec.get("timeoutSeconds", 60))
            limit = int(spec.get("outputByteLimit", 2 * 1024 * 1024))
            stdin_data = args.get("stdin") if isinstance(args, dict) else None
            kwargs = dict(capture_output=True, text=True, timeout=timeout,
                          cwd=HOME, env=self._env_for_process())
            if stdin_data is not None:
                cp = subprocess.run(argv, input=stdin_data, **kwargs)
            else:
                cp = subprocess.run(argv, stdin=subprocess.DEVNULL, **kwargs)
            out = (cp.stdout or "")
            if cp.stderr:
                out += "\n[stderr]\n" + cp.stderr
            if not out.strip():
                out = "(no output)"
            out = self._truncate(out, limit) + f"\n[exit_code={cp.returncode}]"
            job.result = {"content": [{"type": "text", "text": out}],
                          "isError": cp.returncode != 0}
            job.state = "done"
        except subprocess.TimeoutExpired:
            job.error = f"timeout after {spec.get('timeoutSeconds')}s"
            job.state = "error"
        except Exception as e:
            job.error = f"{type(e).__name__}: {e}"
            job.state = "error"
        finally:
            with self.proc_lock:
                self.proc_running -= 1
            job.finished_at = time.time()
            if job.error:
                job.result = {"content": [{"type": "text", "text": f"{job.tool} 失败：{job.error}"}],
                              "isError": True}
            job.event.set()
            self.logger.log(f"proc done tool={job.tool} ticket={job.ticket} "
                            f"ran={time.time() - started:.2f}s err={1 if job.error else 0}")

    def _env_for_process(self):
        env = os.environ.copy()
        path = env.get("PATH", "")
        for p in ("~/.local/node/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"):
            q = expand(p)
            if q not in path.split(":"):
                path = q + ":" + path
        env["PATH"] = path
        env.setdefault("PYTHONUNBUFFERED", "1")
        return env

    # ---------- 工具目录 ----------
    def admin_tools(self):
        return [{
            "name": "aio_task_status",
            "description": "查询排队任务状态/结果（参数 ticket）",
            "inputSchema": {"type": "object",
                            "properties": {"ticket": {"type": "integer"}},
                            "required": ["ticket"]},
        }, {
            "name": "aio_cancel",
            "description": "取消仍在排队的任务（参数 ticket）；已在执行的不可取消",
            "inputSchema": {"type": "object",
                            "properties": {"ticket": {"type": "integer"}},
                            "required": ["ticket"]},
        }, {
            "name": "aio_queue_stats",
            "description": "查看各上游就绪状态、排队模式/并发、排队长度与滑动分位耗时",
            "inputSchema": {"type": "object", "properties": {}},
        }]

    def tools_list(self):
        out = self.admin_tools() + list(self.proc_defs)
        seen = {t["name"] for t in out}
        for u in self.upstreams:
            if not u.enabled or not u.ever_ready:
                continue
            for t in u.tools:
                native = t.get("name")
                if not native:
                    continue
                exposed = native if native.startswith(u.prefix) else u.prefix + native
                if exposed in seen:
                    self.logger.log(f"tool name conflict {exposed} up={u.name}")
                    continue
                seen.add(exposed)
                item = {
                    "name": exposed,
                    "description": t.get("description") or "",
                    "inputSchema": t.get("inputSchema") or {"type": "object", "properties": {}},
                }
                if t.get("annotations"):
                    item["annotations"] = t["annotations"]
                if not u.ready:
                    item["_meta"] = {"upstream_ready": False}
                out.append(item)
        return out

    def find_route(self, name):
        spec = self.proc_routes.get(name)
        if spec is not None:
            return "process", spec
        for u in self.upstreams:
            if not u.enabled:
                continue
            native = u.routes.get(name)
            if native is not None:
                return "upstream", (u, native)
        return None, None

    # ---------- 调用 ----------
    def make_notify(self, send, token):
        if token is None:
            return None

        def notify(info):
            pos = info.get("position", 0)
            mode = info.get("mode") or "fifo"
            if info.get("started"):
                msg = f"开始执行（mode={mode}）"
            else:
                msg = (f"排队中（mode={mode}）：第 {pos} 位，"
                       f"预计 {info.get('eta_sec')} 秒（p95 {info.get('eta_p95_sec')} 秒）"
                       + ("（估算，样本不足）" if info.get("estimated") else "")
                       + ("，可取消" if info.get("cancellable") else "，不可取消"))
            send({
                "jsonrpc": "2.0", "method": "notifications/progress",
                "params": {
                    "progressToken": token, "progress": pos, "total": pos,
                    "message": msg,
                    "_meta": {
                        "ticket": info.get("ticket"),
                        "position": pos,
                        "eta_sec": info.get("eta_sec"),
                        "eta_p95_sec": info.get("eta_p95_sec"),
                        "estimated": info.get("estimated"),
                        "mode": mode,
                        "cancellable": info.get("cancellable"),
                    },
                },
            })
        return notify

    def _error(self, send, mid, text):
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": text}], "isError": True}})

    def handle_call(self, req, send):
        mid = req.get("id")
        params = req.get("params") or {}
        name = params.get("name")
        args = params.get("arguments") or {}
        token = (params.get("_meta") or {}).get("progressToken")
        notify = self.make_notify(send, token)
        try:
            if name == "aio_task_status":
                self._task_status(send, mid, args)
                return
            if name == "aio_cancel":
                self._cancel(send, mid, args)
                return
            if name == "aio_queue_stats":
                self._queue_stats(send, mid)
                return
            kind, route = self.find_route(name)
            if kind == "process":
                self._process_call(req, mid, name, route, args, notify, send)
                return
            if kind == "upstream":
                self._upstream_call(req, mid, name, route, args, notify, send)
                return
            self._error(send, mid, f"unknown tool {name}")
        except Exception as e:
            self.logger.log(f"call fail tool={name} err={type(e).__name__}: {e}")
            self._error(send, mid, f"{name} 失败：{type(e).__name__}: {e}")

    def _upstream_call(self, req, mid, name, route, args, notify, send):
        up, native = route
        if up.name in EXCLUSIVE_UPSTREAMS and up.active is not None:
            occ = up.active.ticket
            self.logger.log(f"reject exclusive up={up.name} tool={name} occupied_by={occ}")
            self._error(send, mid,
                        f"上游 {up.name} 被 ticket={occ} 占用，拒绝并发调用；"
                        f"稍后重试或先查 aio_task_status(ticket={occ})")
            return
        try:
            job = up.submit(name, native, args, notify)
        except UpstreamDown as e:
            self._error(send, mid, f"{name} 暂不可用：{e}")
            return
        wait = up.queue_timeout
        if job.event.wait(wait):
            if job.cancelled:
                self._error(send, mid, f"{name} 已取消（ticket={job.ticket}）")
            elif job.error:
                self._error(send, mid, f"{name} 执行失败：{job.error}")
            else:
                resp = dict(job.result or {})
                resp["id"] = mid
                send(resp)
            return
        send({
            "jsonrpc": "2.0", "id": mid,
            "result": {
                "content": [{"type": "text", "text":
                             f"排队中（mode={up.queue_mode}）：ticket={job.ticket} "
                             f"前面还有 {max(0, job.position - 1)} 个请求，"
                             f"预计还需 {job.eta:.0f} 秒（p95 {job.eta_p95:.0f} 秒）"
                             f"{'（估算，样本不足）' if job.estimated else ''}。"
                             f"可取消：aio_cancel(ticket={job.ticket})；"
                             f"取结果：aio_task_status(ticket={job.ticket})。"}],
                "isError": False,
                "_meta": {"ticket": job.ticket, "position": job.position,
                          "eta_sec": round(job.eta, 1),
                          "eta_p95_sec": round(job.eta_p95, 1),
                          "mode": up.queue_mode,
                          "cancellable": job.cancellable},
            },
        })

    def _process_call(self, req, mid, name, spec, args, notify, send):
        tk = new_ticket()
        job = Job(tk, "process", name, name, args, notify)
        job.spec = spec
        with TASKS_LOCK:
            TASKS[tk] = job
        job.notify_update()
        thread = threading.Thread(target=self._run_process, args=(job,), daemon=True)
        thread.start()
        ev = job.event.wait(self.wait_limit)
        self.logger.log(f"proc wait tool={name} ticket={tk} ev={ev} "
                        f"result={'yes' if job.result is not None else 'no'}")
        if ev:
            resp = dict(job.result or {})
            resp["id"] = mid
            send(resp)
            self.logger.log(f"proc sent tool={name} ticket={tk} mid={mid}")
            return
        send({
            "jsonrpc": "2.0", "id": mid,
            "result": {
                "content": [{"type": "text", "text":
                             f"仍在执行：ticket={tk}。可用 aio_task_status(ticket={tk}) 取结果。"}],
                "isError": False, "_meta": {"ticket": tk},
            },
        })

    def _task_status(self, send, mid, args):
        try:
            tk = int((args or {}).get("ticket", 0))
        except Exception:
            tk = 0
        with TASKS_LOCK:
            j = TASKS.get(tk)
        if not j:
            text = f"ticket {tk} 不存在"
        else:
            text = f"ticket={tk} state={j.state} position={j.position} eta={j.eta:.1f}s"
            if j.error:
                text += f" error={j.error}"
            if j.state == "done" and j.result is not None:
                text += "\n" + json.dumps(j.result, ensure_ascii=False)[:1200]
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": text}]}})

    def _cancel(self, send, mid, args):
        try:
            tk = int((args or {}).get("ticket", 0))
        except Exception:
            tk = 0
        with TASKS_LOCK:
            j = TASKS.get(tk)
        if not j:
            text = f"ticket {tk} 不存在"
        elif j.upstream is None:
            text = f"ticket {tk} 不是上游排队任务，无法取消"
        else:
            r = j.upstream.cancel(tk)
            if r is True:
                text = f"ticket={tk} 已取消"
            elif r is False:
                text = f"ticket={tk} 已在执行，不可取消"
            else:
                text = f"ticket={tk} 不在排队中（可能已完成）"
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": text}]}})

    def _queue_stats(self, send, mid):
        lines = []
        for u in self.upstreams:
            avg = {}
            for tool, d in u.durations.items():
                if d:
                    avg[tool] = {"p50": round(u.quantile_for(tool, 0.50)[0], 2),
                                 "p95": round(u.quantile_for(tool, 0.95)[0], 2),
                                 "n": len(d)}
            lines.append(f"{u.name}: ready={u.ready} ever_ready={u.ever_ready} "
                         f"mode={u.queue_mode} max_conc={u.max_concurrency} "
                         f"timeout={u.queue_timeout:.0f}s prio={u.queue_priority} "
                         f"qlen={len(u.waiting)} active={len(u.active_jobs)} "
                         f"tools={len(u.routes)} latency={avg}")
        with self.proc_lock:
            running, waiting = self.proc_running, self.proc_waiting
        lines.append(f"process: enabled={bool(self.proc_routes)} tools={len(self.proc_routes)} "
                     f"running={running} waiting={waiting} limit={self.process_concurrency}")
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": "\n".join(lines)}]}})

    def _prune_loop(self):
        while True:
            time.sleep(60)
            now = time.time()
            with TASKS_LOCK:
                for tk, j in list(TASKS.items()):
                    if j.finished_at and now - j.finished_at > 600:
                        TASKS.pop(tk, None)

    # ---------- 请求分发 ----------
    def process_message(self, req, send):
        method = req.get("method")
        mid = req.get("id")
        params = req.get("params") or {}
        if method == "initialize":
            pv = params.get("protocolVersion")
            if not isinstance(pv, str) or not pv:
                pv = "2024-11-05"
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": pv,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "aio-mcp-server", "version": VERSION},
            }})
        elif method in ("notifications/initialized", "notifications/cancelled"):
            return
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": self.tools_list()}})
        elif method == "tools/call":
            threading.Thread(target=self.handle_call, args=(req, send), daemon=True).start()
        elif method and method.startswith("admin/"):
            if method not in ("admin/status", "admin/tools"):
                self.logger.log(f"admin {method}")
            try:
                result = self._admin(method, params)
                send({"jsonrpc": "2.0", "id": mid, "result": result})
            except Exception as e:
                send({"jsonrpc": "2.0", "id": mid,
                      "error": {"code": -32000, "message": f"{type(e).__name__}: {e}"}})
        else:
            send({"jsonrpc": "2.0", "id": mid,
                  "error": {"code": -32601, "message": f"unsupported {method}"}})

    def dispatch_sync(self, req):
        """HTTP 传输用：同步取一条响应；通知返回 None。"""
        if req.get("id") is None:
            self.process_message(req, lambda obj: None)
            return None
        out = queue.Queue(maxsize=1)
        done = threading.Event()

        def send(obj):
            if not done.is_set():
                out.put(obj)
                done.set()

        self.process_message(req, send)
        try:
            return out.get(timeout=self.wait_limit + 10)
        except queue.Empty:
            return {"jsonrpc": "2.0", "id": req.get("id"),
                    "error": {"code": -32000, "message": "timeout"}}

    # ---------- GUI 管理接口 ----------
    def _admin(self, method, params):
        if method == "admin/status":
            ups = []
            for u in self.upstreams:
                ups.append({
                    "name": u.name, "enabled": u.enabled, "ready": u.ready,
                    "tools": len(u.routes), "mode": u.queue_mode,
                    "max_concurrency": u.max_concurrency,
                    "timeout_sec": u.queue_timeout, "priority": u.queue_priority,
                    "qlen": len(u.waiting), "active": len(u.active_jobs),
                    "transport": u.transport,
                })
            oauth = {}
            for u in self.upstreams:
                if u.spec.get("oauth"):
                    oauth[u.name] = self.oauth.status(u.name)
            released = self.status_file_data()
            return {
                "pid": os.getpid(), "socket": self.sock_path,
                "http": self.http_address(),
                "upstreams": ups, "oauth": oauth,
                "tools_total": len(self.tools_list()),
                "macos": released.get("macos"),
                "server_version": VERSION,
            }
        if method == "admin/tools":
            groups = {}
            for t in self.tools_list():
                name = t["name"]
                owner = "process"
                for u in self.upstreams:
                    if name in u.routes:
                        owner = u.name
                        break
                groups.setdefault(owner, []).append(
                    {"name": name, "description": t.get("description", "")})
            return {"groups": groups}
        if method == "admin/set_queue":
            up = self._find_upstream(params.get("upstream"))
            q = params.get("queue") or {}
            mode = q.get("mode", up.queue_mode)
            if mode not in ("off", "fifo", "limit"):
                raise ValueError("mode must be off|fifo|limit")
            up.queue_mode = mode
            up.max_concurrency = (0 if mode == "off" else
                                  1 if mode == "fifo" else
                                  max(1, int(q.get("max_concurrency", 2))))
            if "timeout_sec" in q:
                up.queue_timeout = float(q["timeout_sec"])
            if "priority" in q:
                up.queue_priority = int(q["priority"])
            if mode != "off":
                up.ensure_workers(up.max_concurrency)
            up.spec["queue"] = {
                "mode": up.queue_mode,
                "max_concurrency": up.max_concurrency,
                "timeout_sec": up.queue_timeout,
                "priority": up.queue_priority,
            }
            self.save_config()
            self.logger.log(f"admin set_queue up={up.name} mode={up.queue_mode} "
                            f"conc={up.max_concurrency}")
            return {"upstream": up.name, "queue": up.spec["queue"]}
        if method == "admin/set_enabled":
            up = self._find_upstream(params.get("upstream"))
            enabled = bool(params.get("enabled"))
            if enabled and not up.enabled:
                up.enabled = True
                up.spec["enabled"] = True
                ok = up.start_once()
                if not ok:
                    up.retry_async()
                self.logger.log(f"admin enable up={up.name} ok={ok}")
            elif not enabled and up.enabled:
                up.enabled = False
                up.spec["enabled"] = False
                up.stop()
                self.logger.log(f"admin disable up={up.name}")
            self.save_config()
            return {"upstream": up.name, "enabled": up.enabled, "ready": up.ready}
        if method == "admin/logs":
            return {"lines": self.logger.tail(int(params.get("lines", 120)))}
        if method == "admin/info":
            return {
                "socket": self.sock_path,
                "http": self.http_address(),
                "token_ref": (self.cfg.get("http") or {}).get("token_ref"),
                "shim_hint": f'command = "{os.path.join(BASE, "shim.py")}"',
            }
        if method == "admin/http_token_copy":
            # 仅通过同 uid 的本机 socket 提供，供 GUI 直接写入剪贴板；不落日志、不回显
            ref = (self.cfg.get("http") or {}).get("token_ref")
            if not ref:
                raise ValueError("http token_ref not configured")
            return {"token": self.cred_store.resolve(ref)}
        if method == "admin/oauth_status":
            provider = params.get("provider")
            if provider:
                return self.oauth.status(provider)
            out = {}
            for u in self.upstreams:
                if u.spec.get("oauth"):
                    out[u.name] = self.oauth.status(u.name)
            return out
        if method == "admin/oauth_begin":
            up = self._find_upstream(params.get("provider"))
            cfg = up.spec.get("oauth")
            if not cfg:
                raise ValueError("upstream has no oauth config")
            info = self.oauth.begin(up.name, cfg)
            self._ensure_oauth_callback(up.name, cfg)
            return info
        if method == "admin/oauth_revoke":
            up = self._find_upstream(params.get("provider"))
            return self.oauth.revoke(up.name)
        raise ValueError(f"unknown admin method {method}")

    def _find_upstream(self, name):
        for u in self.upstreams:
            if u.name == name:
                return u
        raise ValueError(f"unknown upstream {name}")

    def http_address(self):
        if self.http_transport and self.http_transport.httpd:
            h, p = self.http_transport.httpd.server_address[:2]
            return f"http://{h}:{p}/mcp"
        return None

    def status_file_data(self):
        return {"macos": os.uname().release}

    def _ensure_oauth_callback(self, provider, cfg):
        import urllib.parse as _up
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        redirect = _up.urlsplit(cfg["redirect_uri"])
        host, port, path = redirect.hostname or "127.0.0.1", redirect.port or 8765, \
            redirect.path or "/callback"
        if getattr(self, "_oauth_srv", None) is not None:
            return
        hub = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                q = _up.parse_qs(_up.urlsplit(self.path).query)
                code = (q.get("code") or [""])[0]
                state = (q.get("state") or [""])[0]
                try:
                    if _up.urlsplit(self.path).path != path:
                        raise ValueError("bad path")
                    hub.oauth.finish(provider, code, state)
                    msg = "授权成功，可以关闭此页面。"
                except Exception as e:
                    msg = f"授权失败：{type(e).__name__}"
                body = ("<html><meta charset='utf-8'><body>" + msg + "</body></html>").encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv = ThreadingHTTPServer((host, port), H)
        self._oauth_srv = srv
        threading.Thread(target=srv.serve_forever, daemon=True).start()

    # ---------- 连接 ----------
    def handle(self, conn):
        # 内核级同用户校验：只允许与中枢进程相同的 uid 连接，无需令牌
        try:
            peer_uid, _ = conn.getpeereid()
        except Exception:
            peer_uid = os.getuid()
        if peer_uid != os.getuid():
            self.logger.log(f"reject peer uid={peer_uid} expected={os.getuid()}")
            try:
                conn.close()
            except Exception:
                pass
            return
        f = conn.makefile("rw", buffering=1, encoding="utf-8")
        send_lock = threading.Lock()

        def send(obj):
            data = json.dumps(obj, ensure_ascii=False) + "\n"
            with send_lock:
                try:
                    f.write(data)
                    f.flush()
                except Exception:
                    pass

        try:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    req = json.loads(line)
                except Exception:
                    send({"jsonrpc": "2.0", "id": None,
                          "error": {"code": -32700, "message": "parse error"}})
                    continue
                self.process_message(req, send)
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass

    # ---------- 生命周期 ----------
    def start(self):
        self.logger.log(f"server start pid={os.getpid()} socket={self.sock_path} version={VERSION} "
                        f"upstreams={len(self.upstreams)} process_tools="
                        f"{'on' if self.proc_routes else 'off'}")
        for u in self.upstreams:
            if not u.enabled:
                self.logger.log(f"upstream {u.name} disabled")
                continue
            ok = u.start_once()
            self.logger.log(f"upstream {u.name} start={'ok' if ok else 'fail'} tools={len(u.tools)}")
            if not ok:
                u.retry_async()
        http_cfg = self.cfg.get("http") or {}
        if http_cfg.get("enabled"):
            self.http_transport = http_transport.HttpTransport(
                self, http_cfg.get("host", "127.0.0.1"),
                int(http_cfg.get("port", 8787)), self.http_token_provider)
            addr = self.http_transport.start()
            self.logger.log(f"http listening {addr[0]}:{addr[1]}")
        total = len(self.tools_list())
        ready = sum(1 for u in self.upstreams if u.ready)
        self.logger.log(f"server ready upstreams={ready}/{len(self.upstreams)} tools={total}")
        sock_dir = os.path.dirname(self.sock_path)
        if sock_dir:
            os.makedirs(sock_dir, exist_ok=True)
            if os.path.abspath(sock_dir).startswith(HOME + os.sep):
                os.chmod(sock_dir, 0o700)
        if os.path.exists(self.sock_path):
            os.unlink(self.sock_path)
        old_mask = os.umask(0o077)
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            srv.bind(self.sock_path)
        finally:
            os.umask(old_mask)
        os.chmod(self.sock_path, 0o600)
        srv.listen(64)
        self.srv = srv
        try:
            while True:
                conn, _ = srv.accept()
                threading.Thread(target=self.handle, args=(conn,), daemon=True).start()
        finally:
            try:
                srv.close()
            except Exception:
                pass
            try:
                os.unlink(self.sock_path)
            except Exception:
                pass

    def stop(self):
        self.logger.log("server stop")
        self.http_stopping = True
        if self.http_transport:
            self.http_transport.stop()
        for sess in list(self.sse_sessions.values()):
            try:
                sess["queue"].put(None)
            except Exception:
                pass
        for u in self.upstreams:
            u.stop()
        try:
            self.srv.close()
        except Exception:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default=DEFAULT_CONFIG)
    ap.add_argument("--process-manifest", default="")
    ap.add_argument("--socket", default=DEFAULT_SOCK)
    ap.add_argument("--log-dir", default="")
    args = ap.parse_args()

    server = AioServer(args.config, args.process_manifest, args.socket, args.log_dir or None)

    def on_signal(signum, frame):
        server.stop()
        sys.exit(0)

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    try:
        server.start()
    except Exception:
        server.logger.log("fatal\n" + traceback.format_exc())
        server.stop()
        raise


if __name__ == "__main__":
    main()
