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
import errno
import fcntl
import glob
import hashlib
import json
import os
import queue
import re
import secrets as _secrets
import select
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import uuid

import auth
import http_transport

HOME = os.path.expanduser("~")
BASE = os.path.dirname(os.path.abspath(__file__))
VERSION = "0.1.3"
# 2026-12-04 审查 A2：initialize 曾原样回显客户端上报的 protocolVersion——中枢实际只
# 实现了到 2025-06-18 的 result._meta 语义，且不支持 roots/elicitation
# （tools.listChanged 自 2026-12-16 起为 true，见 initialize 分支）。
# 客户端声称任意未来版本时中枢默认"全支持"，行为会漂。协商规则：白名单内 → 回该值；
# 不在白名单（含空/非法类型）→ 回白名单最高版。刻意不返回 JSON-RPC error 拒连：
# 本机多客户端共用一个中枢，拒断的代价大于回一个保守版本。
SUPPORTED_PROTOCOL_VERSIONS = ("2024-11-05", "2025-03-26", "2025-06-18")
# 2026-12-13 审查 L14：Unix 单行请求上限，与 HTTP body 上限（http_transport.py
# MAX_BODY_BYTES 16MB）对齐。原实现 `for line in f` 无上限，超长行可打爆内存。
MAX_REQUEST_LINE_CHARS = 16 * 1024 * 1024
DEFAULT_CONFIG = os.path.join(BASE, "upstreams.json")
DEFAULT_SOCK = os.path.join(HOME, ".config/aisandbox/aio-mcp/server.sock")
FALLBACK_LOG_DIR = os.path.join(HOME, ".config/aisandbox/aio-mcp/logs")
FALLBACK_PROC = os.path.join(BASE, "process_tools.json")
# 2026-12-11：工具清单快照文件名。落盘在配置文件同目录（生产即
# ~/.config/aisandbox/aio-mcp/tool_manifest.json），供重启窗口期补齐 tools/list。
TOOL_MANIFEST_NAME = "tool_manifest.json"
TOOL_MANIFEST_VERSION = 1

TASKS = {}
TASKS_LOCK = threading.Lock()
TICKET = 0
TICKET_LOCK = threading.Lock()


def expand(p):
    return os.path.expanduser(os.path.expandvars(str(p)))


# 2026-12-22：子进程环境脱敏（secretcli 登录注入键不得被 process/上游子进程继承）。
# launchd 的 env-inject 会把密钥库键名按原名写进登录环境；中枢由 launchd 拉起时
# os.environ 会带上它们（含 GITHUB）。旧 _env_for_process 只摘 AIO 令牌与含 _SECRET
# 的键，GITHUB 等其余注入键会随 os.environ.copy() 传给所有 process 工具子进程。
# 现在统一按「注入清单（仅键名）+ 敏感键名兜底」剔除；确实需要令牌的 process 工具
# 在调用点用 secretcli_get() 现取，不在继承环境里留值、不写日志、不落盘。
_SECRET_ENV_EXACT = frozenset((
    "AIO_MCP_TOKEN", "AIO_MCP_HTTP_TOKEN_REF", "MACREMOTE_TOKEN",
    "GITHUB", "GITHUB_TOKEN", "GH_TOKEN", "GITHUB_PERSONAL_ACCESS_TOKEN",
    "GITHUB_ENTERPRISE_TOKEN", "GH_ENTERPRISE_TOKEN",
))
_SECRET_ENV_NAME_RE = re.compile(
    r"(?:^|_)(?:SECRET|TOKEN|PASSWORD|PASSWD|CREDENTIAL|CREDENTIALS|API_KEY|APIKEY|"
    r"ACCESS_KEY|PRIVATE_KEY|MASTER)(?:$|_)",
    re.IGNORECASE,
)
INJECTED_KEYS_PATH = "~/.config/aisandbox/.injected_keys"
SECRETCLI_BIN = "~/.local/bin/secretcli"
_STARTUP_ENV_KEEP = ("AIO_MCP_TOKEN", "AIO_MCP_HTTP_TOKEN_REF")
_ENV_SCRUB_MARK = "AIO_MCP_ENV_SCRUBBED"


def _read_injected_secret_keys(path=None):
    """读取 secretcli 登录注入清单的键名（该文件只存键名，不含值）。"""
    keys = set()
    try:
        with open(expand(path or INJECTED_KEYS_PATH), encoding="utf-8") as f:
            for line in f:
                k = line.strip()
                if re.fullmatch(r"[A-Za-z0-9_]{1,64}", k):
                    keys.add(k.upper())
    except Exception:
        pass
    return keys


def _strip_secret_env(env, injected_path=None, keep=()):
    """摘掉 env 里的密钥类变量（原地修改并返回；只处理键名，不读值不写日志）。"""
    keep_u = {str(k).upper() for k in keep}
    hidden = {k.upper() for k in _SECRET_ENV_EXACT}
    hidden |= _read_injected_secret_keys(injected_path)
    for key in list(env):
        ku = str(key).upper()
        if ku in keep_u:
            continue
        if ku in hidden or "_SECRET" in ku or _SECRET_ENV_NAME_RE.search(ku):
            env.pop(key, None)
    return env


def _scrub_inherited_env():
    """启动时脱敏自身继承环境：必要时用 os.execve 原地重拉进程（PID 不变）。

    launchd env-inject 会把 secretcli 登录键注入用户域环境，LaunchAgent 直接拉起
    时会全部继承（含 GITHUB）。进程内 unsetenv 不改变内核保留的初始环境块（ps eww
    仍可见），所以用脱敏后的 env 重新 exec 同一脚本；只保留 HTTP 令牌所需的
    AIO_MCP_TOKEN / AIO_MCP_HTTP_TOKEN_REF（若在环境里）。重复进入由标记短路。
    """
    if os.environ.get(_ENV_SCRUB_MARK) == "1":
        return
    cleaned = _strip_secret_env(os.environ.copy(), keep=_STARTUP_ENV_KEEP)
    if len(cleaned) == len(os.environ):
        return
    cleaned[_ENV_SCRUB_MARK] = "1"
    try:
        os.execve(sys.executable, [sys.executable] + list(sys.argv), cleaned)
    except OSError:
        # 退化：re-exec 失败时至少清掉本进程内的密钥环境，服务继续启动。
        os.environ.clear()
        os.environ.update(cleaned)


# 2026-12-25：GitHub 访问统一走本机代理（用户 2026-12-18「GitHub全部代理」）。
# 只对 GitHub 目标生效：gh_run 等显式声明 github_proxy 的 process 工具、git_run 访问
# GitHub 远端时、以及 env 显式指向该代理的上游（如 github）。其余上游/进程工具不受影响；
# 不修改系统代理开关，也不把代理变量写进中枢自身的 os.environ。
GITHUB_PROXY_URL = "http://127.0.0.1:7897"
_PROXY_ENV_KEYS = ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY",
                   "https_proxy", "http_proxy", "all_proxy")
_GITHUB_PROXY_SUFFIXES = ("github.com", "githubusercontent.com", "githubassets.com")
_GITHUB_HOST_RE = re.compile(
    r"(?:^|[/@:.])(?:[a-z0-9-]+\.)*github(?:usercontent)?\.com(?::\d+)?(?:[/:]|$)",
    re.IGNORECASE,
)


def _is_github_host(value):
    return bool(_GITHUB_HOST_RE.search(str(value or "").strip()))


def _is_github_no_proxy_entry(entry):
    e = str(entry or "").strip().lower()
    if not e:
        return False
    if e == "*":
        return True
    if "://" in e:
        e = e.split("://", 1)[1]
    e = e.split("/", 1)[0]
    if e.startswith("["):
        host = e.split("]", 1)[0].lstrip("[")
    else:
        host = e.split(":", 1)[0]
    host = host.lstrip("*.").lstrip(".")
    return any(host == suf or host.endswith("." + suf)
               for suf in _GITHUB_PROXY_SUFFIXES)


def _normalize_github_no_proxy(env):
    """从 NO_PROXY/no_proxy 里摘掉 GitHub 域名与通配 '*'，避免代理被绕过。"""
    for key in ("NO_PROXY", "no_proxy"):
        raw = env.get(key)
        if not raw:
            continue
        parts = [p for p in re.split(r"[\s,]+", str(raw).strip()) if p]
        kept = [p for p in parts if not _is_github_no_proxy_entry(p)]
        if len(kept) == len(parts):
            continue
        if kept:
            env[key] = ",".join(kept)
        else:
            env.pop(key, None)
    return env


def _apply_github_proxy(env, proxy_url=None):
    """给单个子进程 env 注入 GitHub 代理变量（只改传入的副本）。"""
    proxy = proxy_url or GITHUB_PROXY_URL
    for key in _PROXY_ENV_KEYS:
        env[key] = proxy
    return _normalize_github_no_proxy(env)


_GIT_NETWORK_SUBCOMMANDS = ("clone", "fetch", "pull", "push", "ls-remote",
                            "submodule", "remote")
_GIT_GLOBAL_OPTS_WITH_VALUE = ("-C", "-c", "--git-dir", "--work-tree",
                               "--namespace", "--config-env", "--super-prefix")
_GIT_VALUE_OPTS = ("--depth", "--filter", "--shallow-since", "--shallow-exclude",
                   "--jobs", "-j", "--upload-pack", "--receive-pack", "--exec",
                   "--repo", "--server-option", "-o", "--push-option")


def _git_env_clean():
    return _strip_secret_env(os.environ.copy())


def _git_remote_urls(repo, remote=None):
    """本地读 git 远端 URL（不联网）；失败返回 []。"""
    exe = shutil.which("git") or "/usr/bin/git"
    if remote:
        cmd = [exe, "-C", repo, "remote", "get-url", remote]
    else:
        cmd = [exe, "-C", repo, "remote", "-v"]
    try:
        cp = subprocess.run(cmd, capture_output=True, text=True, timeout=2,
                            env=_git_env_clean())
    except Exception:
        return []
    if cp.returncode != 0:
        return []
    if remote:
        url = cp.stdout.strip()
        return [url] if url else []
    urls = []
    for line in cp.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            urls.append(parts[1])
    return urls


def _git_default_remote(repo):
    exe = shutil.which("git") or "/usr/bin/git"
    try:
        cp = subprocess.run([exe, "-C", repo, "symbolic-ref", "--short", "HEAD"],
                            capture_output=True, text=True, timeout=2,
                            env=_git_env_clean())
        branch = cp.stdout.strip() if cp.returncode == 0 else ""
        if branch:
            cp2 = subprocess.run([exe, "-C", repo, "config", "--get",
                                  f"branch.{branch}.remote"],
                                 capture_output=True, text=True, timeout=2,
                                 env=_git_env_clean())
            name = cp2.stdout.strip() if cp2.returncode == 0 else ""
            if name and name != ".":
                return name
    except Exception:
        pass
    return "origin"


def _git_args_target_github(args, cwd=None):
    """判断 git_run 的 argv 是否会访问 GitHub 远端（只看网络类子命令）。"""
    tokens = [str(x) for x in (args or [])]
    if not tokens:
        return False
    repo = cwd or HOME
    i = 0
    while i < len(tokens):
        t = tokens[i]
        if t in _GIT_GLOBAL_OPTS_WITH_VALUE:
            if t in ("-C", "--git-dir", "--work-tree") and i + 1 < len(tokens):
                val = expand(tokens[i + 1])
                if t == "-C":
                    repo = val if os.path.isabs(val) else os.path.join(repo, val)
            i += 2
            continue
        if t.startswith("--git-dir=") or t.startswith("--work-tree="):
            i += 1
            continue
        if t.startswith("-"):
            i += 1
            continue
        break
    if i >= len(tokens):
        return False
    sub = tokens[i]
    rest = tokens[i + 1:]
    if sub not in _GIT_NETWORK_SUBCOMMANDS:
        return False
    if sub == "clone":
        return any(_is_github_host(t) for t in rest)
    if sub == "remote":
        if not rest or rest[0] not in ("update", "prune"):
            return False
        return any(_is_github_host(u) for u in _git_remote_urls(repo))
    if sub == "submodule":
        if not rest or rest[0] != "update":
            return False
        urls = []
        try:
            with open(os.path.join(repo, ".gitmodules"), encoding="utf-8") as f:
                urls = re.findall(r"^\s*url\s*=\s*(.+?)\s*$", f.read(), re.MULTILINE)
        except OSError:
            pass
        return (any(_is_github_host(u) for u in urls)
                or any(_is_github_host(t) for t in rest))
    if any(_is_github_host(t) for t in rest):
        return True
    if any(t in ("--all", "--multiple") for t in rest):
        return any(_is_github_host(u) for u in _git_remote_urls(repo))
    candidates = []
    skip_next = False
    for t in rest:
        if skip_next:
            skip_next = False
            continue
        if t in _GIT_VALUE_OPTS:
            skip_next = True
            continue
        if t.startswith("-"):
            continue
        candidates.append(t)
    if sub in ("fetch", "pull", "push", "ls-remote"):
        for cand in candidates:
            if _is_github_host(cand):
                return True
            urls = _git_remote_urls(repo, cand)
            if urls:
                return any(_is_github_host(u) for u in urls)
        default_remote = _git_default_remote(repo) if sub in ("fetch", "pull", "push") else None
        urls = _git_remote_urls(repo, default_remote) if default_remote else _git_remote_urls(repo)
        return any(_is_github_host(u) for u in urls)
    return False


def _process_args_list(args):
    if isinstance(args, dict):
        args = args.get("args")
    if args is None:
        return []
    if isinstance(args, str):
        try:
            return shlex.split(args)
        except ValueError:
            return [args]
    if isinstance(args, (list, tuple)):
        return [str(x) for x in args]
    return []


def _spec_uses_github_proxy(spec, args=None):
    if not isinstance(spec, dict):
        return False
    flag = spec.get("github_proxy")
    if flag is False:
        return False
    if flag is True:
        return True
    sid = str(spec.get("id") or "")
    exe = os.path.basename(expand(str(spec.get("executablePath") or "")))
    if sid == "gh_run" or exe == "gh":
        return True
    if sid == "git_run" or exe == "git":
        return _git_args_target_github(_process_args_list(args))
    return False


def secretcli_get(name, timeout=10):
    """调用点运行时从 secretcli 取单个密钥；失败返回 None。

    值只从 stdout 进内存，不写日志、不落盘；取值的子进程自身也用脱敏环境。
    """
    if not re.fullmatch(r"[A-Za-z0-9_]{1,64}", str(name or "")):
        return None
    exe = expand(SECRETCLI_BIN)
    if not os.path.isfile(exe):
        return None
    env = _strip_secret_env(os.environ.copy())
    path = env.get("PATH", "")
    for p in ("~/.local/bin", "~/.local/node/bin", "/opt/homebrew/bin",
              "/usr/local/bin", "/usr/bin", "/bin"):
        q = expand(p)
        if q not in path.split(":"):
            path = q + ":" + path
    env["PATH"] = path
    try:
        # 2026-12-23 F-05：按字节读，默认 get 只追加 1 个协议 LF；不做 universal newlines，
        # 只剥恰好一个尾部 LF，保留值自身的 CR/CRLF。
        cp = subprocess.run([exe, "get", name], capture_output=True,
                            env=env, timeout=timeout)
    except Exception:
        return None
    if cp.returncode != 0:
        return None
    value = cp.stdout
    if value.endswith(b"\n"):
        value = value[:-1]
    try:
        return value.decode("utf-8") or None
    except UnicodeDecodeError:
        return None


def public_name(name):
    """对外暴露名：连字符统一转为下划线，其余字符保持不变。"""
    return str(name or "").replace("-", "_")


def allocate_name(desired, raw, owner, seen):
    """分配不撞车的对外名；撞车时加可读后缀，避免无意义数字尾随。

    - desired: 期望名（可能含连字符）
    - raw: 原始名，用于判断是否来自连字符形式
    - owner: 归属方（上游名/process），作为可读后缀来源
    """
    base = public_name(desired)
    if base not in seen:
        return base
    owner = public_name(owner)
    dash = "__dash" if "-" in str(raw or "") else ""
    candidates = []
    if dash:
        candidates.append(base + dash)
    candidates.append(f"{base}__{owner}")
    if dash:
        candidates.append(f"{base}__{owner}{dash}")
    candidates.append(f"{base}__{owner}_alt")
    for cand in candidates:
        cand = public_name(cand)
        if cand not in seen:
            return cand
    # 极端重复：仍给出可读的 dup 后缀，不用裸数字
    for letter in "abcdefghijklmnopqrstuvwxyz":
        cand = f"{base}__{owner}_dup{letter}"
        if cand not in seen:
            return cand
    raise ValueError(f"cannot allocate public name for {desired}")


# 日志脱敏：按 key 名与常见密钥形态清洗，密钥永远不落盘
_SECRET_KEY_RE = re.compile(
    r"(pass(word|wd)?|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|"
    r"client[_-]?secret|cookie|authorization|credential|refresh[_-]?token)",
    re.I,
)
_SECRET_KV_RE = re.compile(
    r"(?i)\b(token|secret|password|passwd|pwd|cookie|authorization|api[_-]?key|"
    r"access[_-]?key|refresh[_-]?token|client[_-]?secret)(\s*[=:]\s*)([\"']?)"
    r"(?:bearer\s+)?([^\s,;\"'}\]]+)([\"']?)"
)
_SECRET_VALUE_RES = [
    (re.compile(r"(?i)\b(bearer)\s+[A-Za-z0-9._~+/=-]{8,}"), r"\1 ***"),
    (re.compile(r"(?i)\b(sk|rk|pk)-[A-Za-z0-9._-]{8,}"), r"\1-***"),
    (re.compile(r"\b(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{10,}"), r"\1_***"),
    (re.compile(r"\bxox[baprs]-[A-Za-z0-9-]{8,}"), "xox*-***"),
    (re.compile(r"\bAKIA[0-9A-Z]{12,}"), "AKIA***"),
    (re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"),
     "***JWT***"),
]


def _redact_text(text):
    if not isinstance(text, str):
        text = str(text)
    text = _SECRET_KV_RE.sub(lambda m: m.group(1) + m.group(2) + m.group(3)
                             + "***" + m.group(5), text)
    for pat, repl in _SECRET_VALUE_RES:
        text = pat.sub(repl, text)
    return text


def _redact_value(value, key=None, depth=0):
    if depth > 10:
        return "<max-depth>"
    if key is not None and _SECRET_KEY_RE.search(str(key)):
        return "***"
    if isinstance(value, dict):
        return {k: _redact_value(v, k, depth + 1) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_redact_value(v, None, depth + 1) for v in value]
    if isinstance(value, bytes):
        return f"<bytes:{len(value)}>"
    if isinstance(value, str):
        return _redact_text(value)
    return value


def _clip(text, limit):
    text = str(text)
    if limit and len(text) > int(limit):
        cut = int(limit)
        return text[:cut] + f"...[+{len(text) - cut} chars]"
    return text


def _result_text(result):
    if not isinstance(result, dict):
        return ""
    parts = []
    for item in result.get("content") or []:
        if isinstance(item, dict) and item.get("type") == "text":
            parts.append(str(item.get("text") or ""))
    return "\n".join(parts)


def _is_plaintext_secret_read(tool, params):
    """工具＋参数规则（2026-12-13 P1-1/P2-2）：secret_get 的任何模式都不得把结果写进日志。

    mode=value 返回明文；mode=meta 返回 sha256 前 8 位（低熵值可被离线反猜），
    两者都按「工具＋参数」判定，不依赖字段名与值形态清单。
    aio_task_status / aio_task_result 是「按 ticket 补取」通道，会带回原任务完整结果，
    按 ticket 反查原任务后走同一判定，否则补取路径会绕过脱敏。
    """
    t = str(tool or "").strip().lower()
    if t in ("aio_task_status", "aio_task_result"):
        p = params if isinstance(params, dict) else {}
        a = p.get("arguments") if isinstance(p.get("arguments"), dict) else p
        try:
            tk = int(a.get("ticket", 0) or 0)
        except Exception:
            tk = 0
        j = None
        try:
            with TASKS_LOCK:
                j = TASKS.get(tk)
        except Exception:
            j = None
        if j is None:
            return False
        return _is_plaintext_secret_read(getattr(j, "tool", None),
                                         getattr(j, "params", None))
    return t == "secret_get" or t.endswith("_secret_get")


def _is_confirmed_auth_failure(text):
    """只有明确的鉴权失效才用于改变 OAuth usable 状态。

    旧的宽泛子串分类仍可用于错误码文案，但不能把 author、max_tokens 等普通
    参数错误提升为“OAuth 失效”，否则会阻止后续调用并形成状态自锁。
    """
    low = str(text or "").lower()
    patterns = (
        r"\bunauthorized\b", r"\bbad credentials\b",
        r"\b(?:http(?: status)?|status[_ ](?:code)?|response code)\s*[:=]?\s*401\b",
        r"\b401\s+(?:unauthorized|bad credentials)\b",
        r"authentication (?:failed|invalid|required)",
        r"\bauth (?:failed|invalid|required)\b",
        r"invalid[_ -](?:access|refresh|oauth|bearer)[_ -]?token\b",
        r"invalid_token(?![_a-z])", r"token[_ -](?:expired|revoked)(?![_a-z])",
        r"token (?:is |has been |was )?(?:expired|invalid|revoked)\b",
        r"invalid[_ -]?api[_ -]?key\b", r"incorrect api key",
        r"authentication_error", r"invalid_grant\b",
    )
    return any(re.search(pattern, low) for pattern in patterns)


def _classify_error(text):
    raw = str(text or "")
    low = raw.lower()
    if "unknown tool" in low:
        return "UNKNOWN_TOOL"
    if "timeout" in low or "超时" in raw:
        return "TIMEOUT"
    if "暂不可用" in raw or "not ready" in low or "disabled" in low or "restarting" in low:
        return "UPSTREAM_UNAVAILABLE"
    if "互斥组" in raw:
        return "MUTEX_BUSY"
    if "拒绝并发" in raw or "占用" in raw:
        return "UPSTREAM_BUSY"
    if "已取消" in raw:
        return "CANCELLED"
    return "TOOL_ERROR"


class Logger:
    """JSONL 事件日志：一行一条事件，保留按天切分与总量上限。"""

    def __init__(self, cfg):
        self.dir = expand(cfg.get("log_dir") or FALLBACK_LOG_DIR)
        self.keep_days = int(cfg.get("log_keep_days", 14))
        self.max_bytes = int(float(cfg.get("log_max_total_mb", 20)) * 1024 * 1024)
        self.result_chars = int(cfg.get("log_result_summary_chars", 600))
        self.args_chars = int(cfg.get("log_args_chars", 2000))
        self.error_chars = int(cfg.get("log_error_chars", 800))
        self.lock = threading.Lock()
        self.day = self._today()
        self.seq = 0
        try:
            os.makedirs(self.dir, exist_ok=True)
            # 2026-12-13 审查 L2：日志目录可能含工具参数与错误详情，
            # 显式收紧到 700（原实现依赖 umask，实机常是 755）。
            try:
                os.chmod(self.dir, 0o700)
            except Exception:
                pass
            probe = os.path.join(self.dir, ".write-test")
            with open(probe, "a"):
                pass
            os.unlink(probe)
        except Exception:
            self.dir = FALLBACK_LOG_DIR
            os.makedirs(self.dir, exist_ok=True)
        # 2026-12-13 审查 L2：当天日志文件若已存在（旧版本创建）收紧到 600。
        try:
            os.chmod(self._path(), 0o600)
        except OSError:
            pass
        self._migrate_legacy()
        self._seed_seq()
        self.prune()

    @staticmethod
    def _today():
        return _dt.date.today().strftime("%Y%m%d")

    def _path(self):
        return os.path.join(self.dir, f"aio-mcp-{self._today()}.log")

    def _migrate_legacy(self):
        """首启升级：把当日旧的纯文本日志改名隔离，保证新文件是纯 JSONL。"""
        path = self._path()
        try:
            if not os.path.exists(path) or os.path.getsize(path) == 0:
                return
            with open(path, "rb") as f:
                f.seek(0, os.SEEK_END)
                size = f.tell()
                f.seek(max(0, size - 4096))
                tail = f.read().decode("utf-8", "replace")
            lines = [ln for ln in tail.splitlines() if ln.strip()]
            if not lines or lines[-1].lstrip().startswith("{"):
                return
            dst = path[:-4] + ".legacy.log"
            if os.path.exists(dst):
                dst = path[:-4] + f".legacy-{int(time.time())}.log"
            os.replace(path, dst)
        except Exception:
            pass

    def _seed_seq(self):
        try:
            with open(self._path(), encoding="utf-8", errors="replace") as f:
                self.seq = sum(1 for _ in f)
        except Exception:
            self.seq = 0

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

    def emit(self, event, level="info", **fields):
        """写一条结构化事件；字段先脱敏，整行 JSON，物理上永远一行。"""
        now = time.time()
        iso = _dt.datetime.fromtimestamp(now).astimezone().isoformat(timespec="milliseconds")
        with self.lock:
            if self._today() != self.day:
                self.day = self._today()
                self.prune()
            self.seq += 1
            seq = self.seq
            path = self._path()
            rec = {"ts": iso, "epoch": round(now, 3), "seq": seq,
                   "ref": f"{os.path.basename(path)}#{seq}",
                   "level": level, "event": event}
            for key, value in fields.items():
                if key in ("ts", "epoch", "seq", "ref", "level", "event"):
                    continue
                rec[key] = _redact_value(value, key)
            line = json.dumps(rec, ensure_ascii=False, separators=(",", ":"),
                              default=str) + "\n"
            try:
                # 2026-12-13 审查 L2：用 os.open 显式 0600 创建；
                # 旧文件权限由启动时的 chmod 收紧。
                fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
                try:
                    os.write(fd, line.encode("utf-8"))
                finally:
                    os.close(fd)
            except Exception:
                pass
            return seq

    def log(self, msg):
        self.emit("log", msg=str(msg))

    def summarize_args(self, args):
        clean = _redact_value(args if args is not None else {})
        try:
            blob = json.dumps(clean, ensure_ascii=False, separators=(",", ":"),
                              default=str)
        except Exception:
            blob = str(clean)
        out = {"args": clean}
        if len(blob) > self.args_chars:
            out["args"] = _clip(blob, self.args_chars)
            out["args_truncated"] = True
            out["args_chars"] = len(blob)
            out["args_sha256"] = hashlib.sha256(blob.encode("utf-8")).hexdigest()[:16]
        return out

    def summarize_result(self, result, redact_all=False):
        try:
            raw = json.dumps(result, ensure_ascii=False, sort_keys=True, default=str)
        except Exception:
            raw = str(result)
        digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:16]
        base = {
            "result_chars": len(raw),
            "result_bytes": len(raw.encode("utf-8")),
            "result_sha256": digest,
        }
        if redact_all:
            # 密钥读取（secret_get 任意模式及其补取）：只留长度；哈希指纹也不写（低熵值可反猜）
            base["result_truncated"] = False
            base["result_summary"] = "***"
            base["result_redacted"] = True
            base.pop("result_sha256", None)
            return base
        text = _result_text(result) or raw
        text = _redact_text(text)
        truncated = len(text) > self.result_chars
        summary = text[:self.result_chars]
        if truncated:
            summary += f"...[+{len(text) - self.result_chars} chars]"
        base["result_truncated"] = truncated
        base["result_summary"] = summary
        return base

    def summarize_error(self, text):
        return _clip(_redact_text(str(text)), self.error_chars)


def _pgid_alive(pgid):
    """进程组里是否还有活着的进程（强制清理后的残留检查用）。

    os.killpg(pgid, 0) 是存在性探测：成功表示组内还有进程（僵尸也算），
    ProcessLookupError 表示组已空，PermissionError 表示存在但无权发信号。
    """
    if not pgid:
        return False
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except Exception:
        return False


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
        self.priority = PRIORITY_MAX
        self.cancellable = True
        self.cancelled = False
        self.event = threading.Event()
        # 2026-12-04 审查 A3：记录下游 JSON-RPC 请求 id，供 notifications/cancelled
        # 按 request id 反查仍在排队的 job（_upstream_call/_process_call 提交后写入）。
        self.request_id = None
        self.connection_id = None
        # 2026-12-04 审查 A1：入队瞬间的队列快照（Scheduler.submit 在 cv 持锁期间捕获）。
        # 旧日志在 submit 返回后才读 len(waiting)/job.position/job.eta，而调度线程可能
        # 已把 job 取走，落盘出 queue_len=0 却 position=1 的自相矛盾行。只改日志口径。
        self.queue_len_at_submit = 1
        self.position_at_submit = 1
        self.eta_at_submit = 8.0
        self.eta_p95_at_submit = 8.0
        self.estimated_at_submit = True
        self.spec = None
        self.upstream = None
        self.pool = None
        self.group = None
        self.up_limit = 1
        self.tool_limit = 1
        # 调用方标签（initialize 的 clientInfo.name）。只有 client_verified=True
        # 才允许作为可信身份透传：Unix socket 同 UID 连接为 True，HTTP 为 False。
        self.client_name = None
        self.client_verified = False
        # 2026-12-04 交叉审查 R1：硬超时后任务转"挂起待取"而非直接判死；
        # 迟到结果由读线程暂存，aio_task_result 补取成功后回填 result/state。
        self.timed_out_rid = None
        self.timed_out_upstream = None

    def notify_update(self):
        if not self.notify:
            return
        try:
            self.notify({
                "ticket": self.ticket, "tool": self.tool, "kind": self.kind,
                "position": self.position,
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
            self.notify({"ticket": self.ticket, "tool": self.tool, "kind": self.kind,
                         "position": 0, "eta_sec": 0,
                         "eta_p95_sec": 0, "estimated": False,
                         "mode": self.mode, "cancellable": self.cancellable,
                         "started": True})
        except Exception:
            pass


def new_ticket():
    """随机不可枚举 ticket（2026-12-19 A-5 修复）。

    旧实现自增（1,2,3…），同机任意客户端可按序枚举并读到别人的完整工具结果。
    单用户本机可信边界下不做连接归属绑定（conn_ctx 方案评审否决），改为
    53 位密码学随机正整数（落在 JS Number 安全整数内，前端不丢精度），
    并保证不与现存票据碰撞：枚举成本不可行。
    """
    with TICKET_LOCK:
        while True:
            tk = _secrets.randbits(53)
            if tk and tk not in TASKS:
                return tk


def _pending_ticket_for(since, client_name=None):
    """超时且没收到进度通知时，从任务表里找这次调用对应的票据。

    客户端没给 progressToken 时中枢不会发进度通知，票据无处可取；
    退回到任务表里找。只有唯一候选才返回：多候选说明这次调用归属不明，
    宁可不带票据，也不能给一个错的票据（会取到别人的结果）。
    """
    with TASKS_LOCK:
        cands = [tk for tk, job in TASKS.items()
                 if getattr(job, "enqueued", 0) >= since
                 and getattr(job, "finished_at", None) is None
                 and (not client_name
                      or getattr(job, "client_name", None) == client_name)]
    return cands[0] if len(cands) == 1 else None

class MutexBusy(Exception):
    """互斥组冲突：同组已有工具在场，直接拒绝并回报占用方，不排队。"""

    def __init__(self, group, owner):
        self.group = group
        self.owner = owner
        state = "执行中" if owner.state == "running" else "排队中"
        super().__init__(
            f"互斥组 {group} 被 {owner.tool}（ticket={owner.ticket}，{state}）占用")


class Limits:
    """三层并发上限：全局 → 上游 → 工具。

    默认继承上层；工具层只在需要特殊对待时单写。
    下层高于上层时自动钳到上层（只能更严，不能更松）。
    """

    def __init__(self, cfg, settings, logger=None):
        self.logger = logger
        lim = cfg.get("limits") or {}
        g = lim.get("global") or {}
        try:
            self.global_max = int(g.get("max_concurrency",
                                       settings.get("global_max_concurrency", 8)))
        except (TypeError, ValueError):
            self.global_max = 8
        if self.global_max <= 0:
            self.global_max = 8
        self.global_basis = str(g.get("basis") or "")
        self.tools = {}
        for name, spec in (lim.get("tools") or {}).items():
            if not isinstance(spec, dict):
                spec = {"max_concurrency": spec}
            try:
                n = int(spec.get("max_concurrency", 0))
            except (TypeError, ValueError):
                n = 0
            self.tools[name] = {"max_concurrency": n,
                                "basis": str(spec.get("basis") or "")}
        self.mutex_groups = {}
        self.tool_group = {}
        for gname, spec in (lim.get("mutex_groups") or {}).items():
            if isinstance(spec, list):
                spec = {"tools": spec}
            tools = [str(t) for t in (spec.get("tools") or [])]
            self.mutex_groups[gname] = {"tools": tools,
                                        "basis": str(spec.get("basis") or "")}
            for t in tools:
                self.tool_group[t] = gname

    def group_for(self, tool):
        return self.tool_group.get(tool)

    def upstream_limit(self, pool):
        limit = pool.max_concurrency if pool.queue_mode != "off" else self.global_max
        if limit <= 0:
            limit = self.global_max
        if limit > self.global_max:
            if self.logger:
                self.logger.log(
                    f"limits clamp upstream={pool.name} want={limit} "
                    f"global={self.global_max} (下层不得高于全局)")
            limit = self.global_max
        return limit

    def tool_limit(self, tool, up_limit):
        spec = self.tools.get(tool)
        if not spec:
            return up_limit
        want = spec["max_concurrency"]
        if want <= 0:
            return up_limit
        if want > up_limit:
            if self.logger:
                self.logger.log(
                    f"limits clamp tool={tool} want={want} upstream={up_limit} "
                    f"(工具层不得高于上游层)")
            return up_limit
        return want


PRIORITY_MIN, PRIORITY_MAX = 1, 5


def normalize_priority(value, default=PRIORITY_MAX):
    """队列优先级统一为 1..5 连续整数（数值越小越先执行）。
    1..5 原样保留；旧的 10/20/.../100 刻度按区间比例映射到 1..5，
    保持原有排序含义不变；非法输入回落到 default。"""
    try:
        v = int(value)
    except (TypeError, ValueError):
        return default
    if PRIORITY_MIN <= v <= PRIORITY_MAX:
        return v
    if v < PRIORITY_MIN:
        return PRIORITY_MIN
    return max(PRIORITY_MIN, min(PRIORITY_MAX, 1 + ((v - 10) * 4 + 45) // 90))


class ProcessPool:
    """进程工具的伪上游：让 process 工具与上游共用同一套三层调度。"""

    def __init__(self, max_concurrency, timeout, priority):
        self.name = "process"
        self.queue_mode = "limit"
        self.max_concurrency = max(1, int(max_concurrency))
        self.queue_timeout = float(timeout)
        self.queue_priority = normalize_priority(priority, default=PRIORITY_MAX)
        self.enabled = True
        self.ready = True
        self.ever_ready = True
        self.waiting = []
        self.active_jobs = {}
        self.active = None
        self.routes = {}
        self.tools = []
        self.durations = collections.defaultdict(lambda: collections.deque(maxlen=20))

    def quantile_for(self, native, q):
        d = self.durations.get(native)
        if not d:
            return 8.0, True
        vals = sorted(d)
        if len(vals) == 1:
            return vals[0], False
        idx = min(len(vals) - 1, max(0, int(round(q * (len(vals) - 1)))))
        return vals[idx], False


def tool_upstream_ready(owner, upstreams_by_name, process_pool):
    """2026-12-04 审查 A5：admin/tools 展示用——把工具归属映射到所属池的就绪态。

    tools_list 只在 not ready 时给 item 挂 _meta.upstream_ready（对外协议面，不能动），
    管理面把它丢掉了，GUI 无法区分"工具存在但上游掉线"。抽成模块级纯函数便于单测：
    native 恒就绪；process 看进程伪池；upstream 按名字查表；未知归属按就绪处理，
    管理面缺数据不该把整页拖崩。
    """
    if owner == "native":
        return True
    if owner == "process":
        return bool(getattr(process_pool, "ready", True))
    u = upstreams_by_name.get(owner)
    return bool(u.ready) if u is not None else True


class Scheduler:
    """集中准入调度：全局、上游、工具三层计数同时满足才开跑。

    - 并发超限只排队，不拒绝。
    - 互斥组在提交时原子占位，冲突立即抛 MutexBusy，不静默排队。
    """

    def __init__(self, server, limits, pools, logger):
        self.server = server
        self.limits = limits
        self.pools = pools
        self.logger = logger
        self.cv = threading.Condition()
        self.waiting = []
        # 已绑定 request_id、尚未入队的 job。取消通知到达这个窗口时，
        # 必须能在同一把 cv 下被看到，否则撤单会返回 False 而任务仍然开跑。
        self.reserved = []
        self.running = {}
        self.up_running = collections.Counter()
        self.tool_running = collections.Counter()
        self.group_owner = {}
        self.stopping = False
        self.thread = None
        # 2026-12-13 审查 H3 兜底：排队超龄上限。上游永不就绪（如停用/崩溃后
        # 不再拉起）时，排队的 job 既等不到执行也不会被 prune（无 finished_at），
        # 会永久占住队列与互斥组。超龄一律判 error 并结清。<=0 关闭该兜底。
        self.max_queue_age_sec = 1800

    def reserve(self, job):
        with self.cv:
            self.reserved.append(job)

    def unreserve(self, job):
        with self.cv:
            try:
                self.reserved.remove(job)
            except ValueError:
                pass

    def start(self):
        self.thread = threading.Thread(target=self._loop, daemon=True)
        self.thread.start()

    def stop(self):
        with self.cv:
            self.stopping = True
            self.cv.notify_all()

    def refresh(self):
        with self.cv:
            for job in self.waiting:
                job.up_limit = self.limits.upstream_limit(job.pool)
                job.tool_limit = self.limits.tool_limit(job.tool, job.up_limit)
            self._recompute_locked()
            self.cv.notify_all()

    def submit(self, job, up_limit, tool_limit, group=None):
        with self.cv:
            try:
                self.reserved.remove(job)
            except (AttributeError, ValueError):
                pass
            # 取消发生在 reserve 之后、入队之前：不得再进 waiting。
            # event 已由取消方 set，调用方的 wait 会立刻拿回 cancelled 状态。
            # 2026-12-17 修复 F5-RACE：取消方可能已写入具体原因
            # （UPSTREAM_DISABLED/KILL_SWITCH/...），这里不得用通用
            # "cancelled" 覆盖，否则 _cancel_outcome 又退回通用文案。
            if job.cancelled:
                if job.state in ("", "reserved", "queued", "cancelled"):
                    job.state = "cancelled"
                job.finished_at = job.finished_at or time.time()
                self._recompute_locked()
                self.cv.notify_all()
                return False
            if group:
                owner = self.group_owner.get(group)
                if owner is not None and owner is not job:
                    raise MutexBusy(group, owner)
                self.group_owner[group] = job
            job.up_limit = up_limit
            job.tool_limit = tool_limit
            job.group = group
            job.state = "queued"
            self.waiting.append(job)
            self.waiting.sort(key=lambda x: (x.priority, x.enqueued))
            self._recompute_locked()
            # 2026-12-04 审查 A1：快照必须在同一次 cv 持锁期间取——_recompute_locked
            # 刚重排过 position/eta，且调度线程此刻进不来；cv 释放后 job 可能已被取走，
            # 事后再读 len(self.waiting) 会拿到 0。只动日志口径，不动调度顺序与并发判定。
            job.queue_len_at_submit = sum(1 for x in self.waiting if x.pool is job.pool)
            job.position_at_submit = job.position
            job.eta_at_submit = job.eta
            job.eta_p95_at_submit = job.eta_p95
            job.estimated_at_submit = job.estimated
            self.cv.notify_all()
        job.notify_update()
        return job

    def _take_next(self):
        """cv 持锁取下一个可跑 job 并登记 running；返回 (job, 需通知的排队者)。

        2026-12-13 审查 M2：把「记账」也包进防御。job.pool 为 None 等异常
        若发生在 waiting.remove 之后，job 会既不在 waiting 也不在 running，
        event 永不 set，调用方永久等待。异常时就地结清并返回 None。
        """
        with self.cv:
            while not self.stopping:
                self._expire_stale_locked()
                job = self._pick_locked()
                if job is not None:
                    break
                self.cv.wait(0.2)
            if self.stopping:
                return None, []
            waiters = []
            try:
                self.waiting.remove(job)
                self.running[job.ticket] = job
                pool = job.pool
                self.up_running[pool.name] += 1
                self.tool_running[(pool.name, job.tool)] += 1
                job.state = "running"
                job.started_at = time.time()
                self._recompute_locked()
                waiters = list(self.waiting)
            except Exception as e:
                job.state = "error"
                job.error = f"scheduler bookkeeping failed: {type(e).__name__}: {e}"
                job.result = {"content": [{"type": "text",
                                           "text": f"{job.tool} 调度记账失败：{e}"}],
                              "isError": True}
                job.finished_at = job.finished_at or time.time()
                try:
                    self.waiting.remove(job)
                except ValueError:
                    pass
                self._recompute_locked()
                self.cv.notify_all()
                job.event.set()
                self.logger.log(f"scheduler bookkeeping failed: "
                                f"{type(e).__name__}: {e}")
                return None, []
            return job, waiters

    def _loop(self):
        while True:
            job = None
            try:
                job, waiters = self._take_next()
                if job is None:
                    # stopping：调度线程按既有语义退出。
                    if self.stopping:
                        return
                    continue
                job.notify_started()
                for w in waiters:
                    w.notify_update()
                self.logger.emit("queue_start", upstream=job.pool.name, tool=job.tool,
                                 native=job.native, ticket=job.ticket, mode=job.mode,
                                 waited_ms=round((job.started_at - job.enqueued) * 1000, 1),
                                 limits={"global": self.limits.global_max,
                                         "upstream": job.up_limit,
                                         "tool": job.tool_limit})
                threading.Thread(target=self._execute, args=(job,), daemon=True).start()
            except Exception as e:
                # 2026-12-13 审查 M2：调度线程不得因单轮异常整体退出。
                # 当前 job 已登记 running，必须结清；写日志后继续下一轮。
                self.logger.log(f"scheduler loop error: {type(e).__name__}: {e}")
                try:
                    self.logger.emit("queue_error", upstream="scheduler",
                                     error=f"{type(e).__name__}: {e}")
                except Exception:
                    pass
                if job is not None:
                    try:
                        job.error = f"{type(e).__name__}: {e}"
                        job.state = "error"
                        job.result = {"content": [{"type": "text",
                                                   "text": f"{job.tool} 调度失败：{e}"}],
                                      "isError": True}
                        self.finish(job)
                    except Exception:
                        pass
                time.sleep(0.05)

    def _cancel_jobs_locked(self, match, state="cancelled", result=None):
        """cv 持锁：按谓词取消 waiting/reserved 中仍未取消的 job。

        cancel_pool（H3：上游停用/停机/kill switch）与 cancel_connection
        （M10：下游断连）共用这一内核：置 state、写 finished_at、释放
        group_owner、event.set；有变化时重算位置并 notify。
        result(job) 可选，用于给被取消的任务填错误信封。
        返回 (被取消的 job 列表, 剩余排队快照)；排队者通知由调用方在锁外做。
        running 中的 job 不动（上游已在执行，强行中断会让连接变脏）。
        """
        hit = []
        for bucket in (self.waiting, getattr(self, "reserved", [])):
            for j in list(bucket):
                if j.cancelled or not match(j):
                    continue
                j.cancelled = True
                j.state = state
                j.finished_at = j.finished_at or time.time()
                if result is not None:
                    j.result = result(j)
                bucket.remove(j)
                if j.group and self.group_owner.get(j.group) is j:
                    self.group_owner.pop(j.group, None)
                j.event.set()
                hit.append(j)
        if hit:
            self._recompute_locked()
            self.cv.notify_all()
        return hit, list(self.waiting)

    def cancel_pool(self, pool_name, reason="UPSTREAM_DOWN"):
        """取消某上游池里全部仍在排队的 job（2026-12-13 审查 H3）。

        上游被停用/停机/kill switch 之后这些 job 永远等不到执行（_pick_locked
        对 not ready 的池只跳过、stop 不清队列、prune 只清有 finished_at 的），
        队列与互斥组会被永久占住。返回被取消的条数。
        """
        if not pool_name:
            return 0

        def _result(j):
            return {"content": [{"type": "text",
                                 "text": f"{j.tool} 未执行：上游 {pool_name} 不可用（{reason}）"}],
                    "isError": True}

        with self.cv:
            hit, waiters = self._cancel_jobs_locked(
                lambda j: j.pool is not None and j.pool.name == pool_name,
                state=reason, result=_result)
        for w in waiters:
            w.notify_update()
        if hit:
            self.logger.log(f"cancel_pool up={pool_name} n={len(hit)} reason={reason}")
        return len(hit)

    def cancel_connection(self, connection_id, reason="client disconnected"):
        """取消某下游连接名下仍在排队的 job（2026-12-13 审查 M10）。

        客户端断开后结果已无人接收；继续排队只会占住队列位与互斥组。
        返回被取消的条数。
        """
        if not connection_id:
            return 0
        with self.cv:
            hit, waiters = self._cancel_jobs_locked(
                lambda j: getattr(j, "connection_id", None) == connection_id)
        for w in waiters:
            w.notify_update()
        if hit:
            self.logger.log(f"cancel_connection conn={connection_id} n={len(hit)} {reason}")
        return len(hit)

    def cancel_tools(self, names, reason="TOOL_DISABLED"):
        """取消指定工具仍在 waiting/reserved 的 job（2026-12-16 修复 F4）。

        工具开关关闭只影响入队前的准入检查；已在排队的 job 仍会照常执行，
        调用方以为「关了就不会跑」。这里按工具名结清，语义与 cancel_pool 一致。
        """
        wanted = {n for n in (names or []) if n}
        if not wanted:
            return 0

        def _result(j):
            return {"content": [{"type": "text",
                                 "text": f"{j.tool} 未执行：工具已关闭（{reason}）"}],
                    "isError": True}

        with self.cv:
            hit, waiters = self._cancel_jobs_locked(
                lambda j: j.tool in wanted, state=reason, result=_result)
        for w in waiters:
            w.notify_update()
        if hit:
            self.logger.log(f"cancel_tools n={len(hit)} reason={reason} "
                            f"tools={','.join(sorted(wanted))[:200]}")
        return len(hit)

    def _expire_stale_locked(self):
        """排队超龄兜底（cv 持锁调用）：超时未开跑的任务判 error 并结清。"""
        age = getattr(self, "max_queue_age_sec", 0)
        if not age or age <= 0 or not self.waiting:
            return 0
        now = time.time()
        n = 0
        for j in list(self.waiting):
            if j.cancelled or now - j.enqueued <= age:
                continue
            j.cancelled = True
            j.state = "error"
            j.error = f"queue timeout after {int(age)}s"
            j.result = {"content": [{"type": "text",
                                     "text": f"{j.tool} 排队超时（>{int(age)}s）未执行"}],
                        "isError": True}
            j.finished_at = now
            self.waiting.remove(j)
            if j.group and self.group_owner.get(j.group) is j:
                self.group_owner.pop(j.group, None)
            j.event.set()
            n += 1
        if n:
            self._recompute_locked()
            self.cv.notify_all()
            self.logger.log(f"queue expired n={n} age>{int(age)}s")
        return n

    def _pick_locked(self):
        if len(self.running) >= self.limits.global_max:
            return None
        for job in self.waiting:
            pool = job.pool
            up = job.upstream
            if up is not None and up.ever_ready and not up.ready:
                continue
            if self.up_running[pool.name] >= job.up_limit:
                continue
            if self.tool_running[(pool.name, job.tool)] >= job.tool_limit:
                continue
            return job
        return None

    def _execute(self, job):
        try:
            if job.kind == "process":
                self.server._run_process(job)
            else:
                job.upstream.execute(job)
        except Exception as e:
            job.error = f"{type(e).__name__}: {e}"
            job.state = "error"
            job.result = {"content": [{"type": "text",
                                       "text": f"{job.tool} 失败：{job.error}"}],
                          "isError": True}
            self.logger.emit("queue_error", upstream=job.pool.name, tool=job.tool,
                             native=job.native, ticket=job.ticket, error=job.error[:300])
        finally:
            self.finish(job)

    def finish(self, job):
        """结清 job 的调度记账（2026-12-17 修复 F2）。

        原实现没有 try/finally：job.pool 为 None（R1 已用探针直接构造）或
        _recompute_locked 抛异常时，event 永不 set、finished_at 不写，
        调用方会永久等待。现在无论记账是否成功都必须 set event；
        pool 缺失时跳过计数器，避免在异常路径上再抛一次。
        """
        waiters = []
        try:
            with self.cv:
                self.running.pop(getattr(job, "ticket", None), None)
                pool = getattr(job, "pool", None)
                if pool is not None:
                    self.up_running[pool.name] = max(
                        0, self.up_running[pool.name] - 1)
                    key = (pool.name, job.tool)
                    self.tool_running[key] = max(0, self.tool_running[key] - 1)
                if job.group and self.group_owner.get(job.group) is job:
                    self.group_owner.pop(job.group, None)
                job.finished_at = job.finished_at or time.time()
                self._recompute_locked()
                waiters = list(self.waiting)
                self.cv.notify_all()
        except Exception as e:
            self.logger.log(f"scheduler finish error: {type(e).__name__}: {e}")
        finally:
            # 终态投递是硬要求：记账失败也不能让调用方永久等待。
            try:
                job.finished_at = job.finished_at or time.time()
            except Exception:
                pass
            try:
                job.event.set()
            except Exception:
                pass
        for w in waiters:
            try:
                w.notify_update()
            except Exception:
                pass

    def cancel(self, ticket):
        # 2026-12-04 终审：进度通知会写 SSE socket（可能是阻塞写），
        # 必须在 cv 锁**之外**发；否则一个不读流的客户端能把整个调度器卡死。
        waiters = []
        result = None
        with self.cv:
            for j in list(self.waiting):
                if j.ticket == ticket and not j.cancelled:
                    j.cancelled = True
                    j.state = "cancelled"
                    j.finished_at = time.time()
                    self.waiting.remove(j)
                    if j.group and self.group_owner.get(j.group) is j:
                        self.group_owner.pop(j.group, None)
                    self._recompute_locked()
                    self.cv.notify_all()
                    j.event.set()
                    waiters = list(self.waiting)
                    result = True
                    break
            else:
                for j in list(getattr(self, "reserved", [])):
                    if j.ticket == ticket and not j.cancelled:
                        j.cancelled = True
                        j.state = "cancelled"
                        j.finished_at = time.time()
                        self.reserved.remove(j)
                        j.event.set()
                        result = True
                        break
                if result is None:
                    result = False if ticket in self.running else None
        for w in waiters:
            w.notify_update()
        return result

    def cancel_by_request_id(self, rid, connection_id=None):
        # 2026-12-04 审查 A3：下游 notifications/cancelled 按 JSON-RPC request id 撤单。
        # 只取消仍在排队的 job；running 的不动（上游已在执行，强杀会让上游连接脏），
        # 返回 False。命中则复用 cancel(ticket) 的既有取消路径：waiting 摘除、
        # group_owner 清理、event.set、cv 锁外通知排队者。成功返回被取消的 Job。
        # Unix 连接用 connection_id 限定作用域；HTTP 共享 Bearer、无 MCP session，
        # connection_id=None 时保留原有按 request id 全局匹配的行为。
        waiters = []
        hit = None
        with self.cv:
            for j in list(self.waiting):
                same_connection = (connection_id is None
                                   or getattr(j, "connection_id", None) == connection_id)
                if j.request_id == rid and same_connection and not j.cancelled:
                    j.cancelled = True
                    j.state = "cancelled"
                    j.finished_at = time.time()
                    self.waiting.remove(j)
                    if j.group and self.group_owner.get(j.group) is j:
                        self.group_owner.pop(j.group, None)
                    self._recompute_locked()
                    self.cv.notify_all()
                    j.event.set()
                    waiters = list(self.waiting)
                    hit = j
                    break
            if hit is None:
                for j in list(getattr(self, "reserved", [])):
                    same_connection = (connection_id is None
                                       or getattr(j, "connection_id", None) == connection_id)
                    if j.request_id == rid and same_connection and not j.cancelled:
                        j.cancelled = True
                        j.state = "cancelled"
                        j.finished_at = time.time()
                        self.reserved.remove(j)
                        j.event.set()
                        hit = j
                        break
        for w in waiters:
            w.notify_update()
        return hit if hit is not None else False

    def snapshot(self):
        with self.cv:
            return {
                "waiting": len(self.waiting),
                "running": len(self.running),
                "up_running": dict(self.up_running),
                "tool_running": {f"{k[0]}/{k[1]}": v
                                 for k, v in self.tool_running.items() if v},
                "group_owner": {g: (j.tool, j.ticket, j.state)
                                for g, j in self.group_owner.items()},
            }

    def _recompute_locked(self):
        now = time.time()
        for pool in self.pools:
            active = [j for j in self.running.values() if j.pool is pool]
            wait = [j for j in self.waiting if j.pool is pool]
            pool.active_jobs = {j.ticket: j for j in active}
            pool.active = active[-1] if active else None
            pool.waiting = wait
            conc = pool.max_concurrency if pool.queue_mode != "off" else self.limits.global_max
            conc = max(1, min(int(conc or 1), self.limits.global_max))
            remain = 0.0
            est0 = False
            for x in active:
                p50, is_est = pool.quantile_for(x.native, 0.50)
                est0 = est0 or is_est
                if x.started_at:
                    remain += max(0.2, p50 - (now - x.started_at))
                else:
                    remain += p50
            ahead_work = remain
            ahead_p95 = remain
            pos = len(active)
            for j in wait:
                pos += 1
                j.position = pos
                p50, e1 = pool.quantile_for(j.native, 0.50)
                p95, _ = pool.quantile_for(j.native, 0.95)
                j.eta = (ahead_work + p50) / conc
                j.eta_p95 = (ahead_p95 + p95) / conc
                j.estimated = est0 or e1
                ahead_work += p50
                ahead_p95 += p95


class Upstream:
    def __init__(self, spec, settings, logger, exposed_name=None):
        self.spec = spec
        self.raw_name = spec["name"]
        self.display_name = spec.get("display_name") or self.raw_name
        self.name = exposed_name or public_name(self.raw_name)
        self.raw_prefix = spec.get("prefix", self.raw_name + "_")
        self.prefix = public_name(self.raw_prefix)
        if spec.get("command"):
            self.cmd = [expand(spec["command"])] + [expand(a) for a in spec.get("args", [])]
        else:
            self.cmd = []
        self.timeout = float(spec.get("timeout_sec", 180))
        # 2026-12-04：上游执行硬超时留一段余量，避免与上游自身等待上限同值竞态——
        # 上游刚好在自身上限返回时，中枢不再先判死（结果可用 ticket 取回）。
        self.timeout_margin = float(settings.get("upstream_timeout_margin_sec", 5))
        self.start_timeout = float(settings.get("start_timeout_sec", 30))
        self.backoff = float(settings.get("restart_backoff_sec", 3))
        self.env_spec = spec.get("env") or {}
        # 2026-12-04：上游可选开启"真实调用方身份透传"——中枢把当前 MCP 客户端的
        # clientInfo.name 放进上游 tools/call 的 params._meta.aio.client，
        # 上游据此区分调用方（否则所有调用方共用上游静态 env 里的同一个身份）。
        self.forward_client_identity = bool(spec.get("forward_client_identity"))
        self.token_provider = None
        self.enabled = bool(spec.get("enabled", True))
        self.transport = str(spec.get("transport") or "stdio").lower()
        self.remote_rpc = (http_transport.HttpUpstreamRpc(spec, logger)
                           if self.transport in ("sse", "streamable-http", "http") else None)
        self.logger = logger
        self.next_id = 100
        self.proc = None
        # 进程组 id：start_new_session 让子进程自成组长，pgid == 子进程 pid。
        # 记住它才能在直接子进程已退出时仍能整组回收（孙进程不会随父进程死）。
        self.proc_pgid = None
        # 上游是否支持 ping：部分 stdio 上游没有 ping 方法，
        # 收到 -32601（方法未找到）后永久停止探测，不再把它当成故障重启。
        self.ping_supported = True
        self.reader = None
        self.responses = {}
        self.resp_lock = threading.Lock()
        # 2026-12-04 交叉审查 R1：硬超时后不再丢弃迟到结果——读线程把
        # 已无等待队列的迟到响应暂存到这里（按 rid），execute 超时分支凭 rid
        # 补取并挂到 job，aio_task_result 可完整取回。代次隔离防跨进程串号。
        self.late_results = {}
        self.late_gen = {}
        # LRU + TTL：按最后写入时间淘汰，避免大响应长期占内存；过期项补取时丢弃。
        self.late_ts = {}
        self.proc_gen = 0
        self.rpc_lock = threading.Lock()
        self.write_lock = threading.Lock()
        # 2026-12-16 修复 F8：_kill_proc 原无专用锁。stop()、restart_loop 与
        # watchdog 可能并发进来，两者都先读 self.proc 再置 None，导致同一进程
        # 被两组 SIGTERM/SIGKILL 重复投递，或后到者误杀刚拉起的新进程。
        self.kill_lock = threading.Lock()
        self.ready = False
        self.ever_ready = False
        self.stopping = False
        self.restarting = False
        # 2026-12-04 N-2：start_once 串行执行；lifecycle_gen 在 stop/resume 时
        # +1。启动中途发生停机或重新启用，旧尝试即使最后才返回也不得发布 ready，
        # 必须杀掉自己刚拉起的进程，避免孤儿进程与双实例。
        self.start_lock = threading.Lock()
        self.life_lock = threading.RLock()
        self.lifecycle_gen = 0
        # 2026-12-04 终审：重启代次。resume() 会作废在跑的重启循环，
        # 否则旧循环醒来会杀掉刚拉起的进程或并发拉起第二个子进程。
        self.restart_gen = 0
        # 2026-12-04 终审 N-1：记录当前重试线程属于哪一代。
        # resume() 会代次 +1 作废在跑的循环，若只看线程是否存活，
        # 新循环会被那条「已作废但还活着」的线程挡下 → 重试链断裂。
        self.retry_thread_gen = None
        self.restart_lock = threading.Lock()
        self.tools = []
        self.routes = {}
        self.exposed_tools = []
        # 2026-12-11：上次落盘的工具清单（重启窗口期的补全来源）。
        # 只在 ever_ready=False 时参与 tools/list，真身就绪后由 exposed_tools 接管。
        self.manifest_tools = []
        self.on_ready = None
        self.waiting = []
        self.active = None
        self.active_jobs = {}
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
        self.queue_priority = normalize_priority(q.get("priority"), default=PRIORITY_MAX)
        self.scheduler = None
        self.limits = None
        self.watchdog_thread = threading.Thread(target=self.watchdog_loop, daemon=True)
        self.watchdog_thread.start()
        self.retry_thread = None

    # ---------- 进程 ----------
    def _env(self):
        # 2026-12-22：上游子进程同样不继承 secretcli 登录注入键（显式 env_spec
        # 与 oauth token_env 在下面按需补回）。
        env = _strip_secret_env(os.environ.copy())
        path = env.get("PATH", "")
        for p in ("~/.local/bin", "~/.local/node/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"):
            q = expand(p)
            if q not in path.split(":"):
                path = q + ":" + path
        env["PATH"] = path
        env.setdefault("PYTHONUNBUFFERED", "1")
        applied_github_proxy = False
        for k, v in self.env_spec.items():
            if isinstance(v, str) and v.startswith("${") and v.endswith("}"):
                v = os.environ.get(v[2:-1], "")
            if v:
                env[k] = v
                if k in _PROXY_ENV_KEYS and v == GITHUB_PROXY_URL:
                    applied_github_proxy = True
        if self.spec.get("github_proxy") is True:
            _apply_github_proxy(env)
        elif applied_github_proxy:
            _normalize_github_no_proxy(env)
        token_env = (self.spec.get("oauth") or {}).get("token_env")
        if token_env and self.token_provider:
            env[token_env] = self.token_provider()
        return env

    def start_once(self):
        # 同一上游的启动尝试必须串行。否则 resume 的新尝试可能与旧尝试并发
        # Popen，后到的 _kill_proc 只杀 self.proc 指向的一个，另一个变孤儿。
        with self.start_lock:
            with self.life_lock:
                if self.stopping:
                    return False
                gen = self.lifecycle_gen
            try:
                # stopping 只能由 resume() 清除；start_once() 永不自行复位。
                if self.remote_rpc is not None:
                    tools = self.remote_rpc.start()
                else:
                    tools = None
                    self._start_proc()
                with self.life_lock:
                    current = self.lifecycle_gen == gen
                    stopped = self.stopping
                    if not current or stopped:
                        self.ready = False
                        self._kill_proc()
                        self.logger.log(
                            f"upstream {self.name} stale start discarded "
                            f"gen={gen} current={self.lifecycle_gen} stopping={stopped}")
                        return False
                    if tools is not None:
                        self.tools = tools
                    self.ready = True
                    self.ever_ready = True
                    # 2026-12-13 复审 R3：记录本次进程启动时间，
                    # 作为「令牌比进程新才重载」的基线。
                    self.proc_started_at = time.time()
                if callable(self.on_ready):
                    self.on_ready()
                raw = "" if self.name == self.raw_name else f" raw_name={self.raw_name}"
                self.logger.log(f"upstream {self.name} ready tools={len(self.tools)} "
                                f"exposed={len(self.routes)}{raw}")
                return True
            except Exception as e:
                self.ready = False
                self._kill_proc()
                # 2026-12-13 审查 L12：远端 HTTP 上游启动失败也要回收
                # 已经建立的 SSE 流与会话，否则读线程与连接泄漏。
                if self.remote_rpc is not None:
                    try:
                        self.remote_rpc.stop()
                    except Exception:
                        pass
                self.logger.log(f"upstream {self.name} start fail: {type(e).__name__}: {e}")
                return False

    def _start_proc(self):
        self._kill_proc()
        self.proc_gen += 1
        proc_gen = self.proc_gen
        stderr_log = self.spec.get("stderr_log")
        env = self._env()
        cmd = list(self.cmd)
        # Popen 在 execvp 时按当前进程 PATH 解析裸命令，不用子进程 env。
        # 先按注入后的 PATH 解析成绝对路径，launchd 下的 ~/.local/bin 才可靠。
        if cmd and not os.path.isabs(cmd[0]):
            resolved = shutil.which(cmd[0], path=env.get("PATH"))
            if resolved:
                cmd[0] = resolved
        self.proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE if stderr_log else subprocess.DEVNULL,
            text=True, bufsize=1, env=env, start_new_session=True,
        )
        # 记下进程组：直接子进程退出后仍要能整组收尾（孙进程不随父进程死）。
        try:
            self.proc_pgid = os.getpgid(self.proc.pid)
        except Exception:
            self.proc_pgid = None
        # stdin 改为非阻塞：_write 用 select 控制 5 秒预算，避免下游不读时卡死工作线程。
        try:
            os.set_blocking(self.proc.stdin.fileno(), False)
        except Exception:
            pass
        if stderr_log:
            threading.Thread(target=self._stderr_loop,
                             args=(self.proc, expand(stderr_log)), daemon=True).start()
        with self.resp_lock:
            self.responses = {}
            # 2026-12-04 交叉审查 R1：新进程代次开始，旧代次迟到结果作废。
            self.late_results = {}
            self.late_gen = {}
            self.late_ts = {}
        self.reader = threading.Thread(target=self._reader_loop,
                                        args=(self.proc, proc_gen), daemon=True)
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

    def _reader_loop(self, proc, proc_gen=None):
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
                    elif proc_gen is None or proc_gen == self.proc_gen:
                        # 2026-12-04 交叉审查 R1：等待方已超时离开的迟到响应
                        # 不再静默丢弃，暂存供 execute 补取（仅当前代次）。
                        # 2026-12-05：改为 LRU+TTL，重复响应刷新最近使用时间。
                        self._remember_late(msg["id"], msg, proc_gen)
        except Exception:
            pass
        finally:
            # 2026-12-04：旧进程的读线程可能在新进程启动后才退出。
            # 只有仍是当前代次时才能清理 responses/ready，否则会误杀新进程
            # 正在等待的 initialize/tools-list 响应，造成“一次超时→永久拉起失败”。
            is_current = proc_gen is None or proc_gen == self.proc_gen
            if is_current:
                with self.resp_lock:
                    pending = list(self.responses.values())
                    self.responses.clear()
                for q in pending:
                    try:
                        q.put_nowait(None)
                    except Exception:
                        pass
                self.ready = False
            if not self.stopping and is_current:
                self.logger.log(f"upstream {self.name} reader exit rc={proc.poll()}")

    @property
    def busy(self):
        """上游当前是否有在途调用（调度器维护 active_jobs）。

        健康检查据此跳过：上游事件循环被长任务占满时 ping 会超时，
        那不等于上游死了，此时重启会打断正在执行的调用。
        """
        return bool(self.active_jobs)

    def _write(self, obj):
        p = self.proc
        if not p or p.poll() is not None:
            raise UpstreamDown("process not running")
        data = (json.dumps(obj) + "\n").encode("utf-8")
        fd = p.stdin.fileno()
        deadline = time.time() + 5
        view = memoryview(data)
        written = 0
        with self.write_lock:
            try:
                while view:
                    remain = deadline - time.time()
                    if remain <= 0:
                        raise UpstreamDown("stdin write timeout")
                    _, writable, _ = select.select([], [fd], [], remain)
                    if not writable:
                        raise UpstreamDown("stdin write timeout")
                    try:
                        n = os.write(fd, view)
                    except BlockingIOError:
                        continue
                    view = view[n:]
                    written += n
            except UpstreamDown:
                self._discard_partial_stdin(written)
                raise
            except (BrokenPipeError, OSError) as e:
                self._discard_partial_stdin(written)
                raise UpstreamDown(f"write failed: {e}")

    def _discard_partial_stdin(self, written):
        """stdin 只写进去半条 JSON 就失败 → 这条连接已经不可救。

        上游按行解析 JSON，半行留在 stdin 里，下一条请求会接在它后面，
        变成 `{"jsonrpc"...{"jsonrpc"...` 这种坏行，之后所有请求都解析失败并超时。
        已写入的部分无法撤回，只能丢掉整条连接：杀掉进程，
        再排一次重启拉起一条干净的。
        """
        if not written:
            return
        self.logger.log(f"upstream {self.name} stdin partial write {written}B, "
                        "discarding connection")
        self.ready = False
        try:
            self._kill_proc()
        except Exception:
            pass
        # _kill_proc 把 self.proc 置空，而 watchdog 只在「进程已退出」时才重启，
        # 看到 proc 为 None 不会拉起 → 必须显式排一次重启，
        # 否则这个上游会被永久打成不可用。
        try:
            self.restart_async("stdin corrupted")
        except Exception:
            pass

    # 2026-12-13 审查 L3：迟到结果的保留窗口必须短于 _prune_loop 的
    # 600 秒清理窗口，否则「TASKS 已删、late_results 还在」的口径冲突。
    LATE_TTL = 540

    def _remember_late(self, rid, msg, proc_gen):
        """LRU+TTL 暂存迟到响应；重复写入同一 rid 视为最近使用。"""
        now = time.time()
        self.late_results.pop(rid, None)
        self.late_gen.pop(rid, None)
        self.late_ts.pop(rid, None)
        for k in [k for k, ts in self.late_ts.items() if now - ts > self.LATE_TTL]:
            self.late_results.pop(k, None)
            self.late_gen.pop(k, None)
            self.late_ts.pop(k, None)
        self.late_results[rid] = msg
        self.late_gen[rid] = proc_gen
        self.late_ts[rid] = now
        while len(self.late_results) > 64:
            oldest = next(iter(self.late_results))
            self.late_results.pop(oldest, None)
            self.late_gen.pop(oldest, None)
            self.late_ts.pop(oldest, None)

    def _take_late(self, rid):
        """取迟到响应；过期或代次不符返回 None。调用方必须持 resp_lock。"""
        if rid is None:
            return None
        ts_map = getattr(self, "late_ts", None)
        if ts_map is None:
            # 兼容只构造了 late_results/late_gen 的旧实例（测试与旧快照）。
            if self.late_gen.get(rid) in (None, self.proc_gen):
                msg = self.late_results.pop(rid, None)
                self.late_gen.pop(rid, None)
                return msg
            return None
        ts = ts_map.get(rid)
        if ts is None:
            return None
        if (time.time() - ts > self.LATE_TTL
                or self.late_gen.get(rid) not in (None, self.proc_gen)):
            self.late_results.pop(rid, None)
            self.late_gen.pop(rid, None)
            ts_map.pop(rid, None)
            return None
        msg = self.late_results.pop(rid, None)
        self.late_gen.pop(rid, None)
        ts_map.pop(rid, None)
        return msg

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
                # 超时与读线程投递可能同时发生：q.get 已超时，但响应在
                # pop 前刚放进 q。必须在同一把锁内再取一次；否则读线程
                # 看到 responses 已删便不会写 late_results，这条响应会永久丢失。
                try:
                    msg = q.get_nowait()
                except queue.Empty:
                    msg = None
            if msg is None:
                # 2026-12-04 交叉审查 R1：异常带上 rid，execute 超时分支据此
                # 补取迟到结果；进程可能只是慢，不能据此判死。
                e = UpstreamTimeout(f"{method} timeout after {timeout}s")
                e.rid = rid
                # tools/call 超时后仍保留进程与迟到结果，供 aio_task_result 补取；
                # 此时发 cancelled 会让上游中止任务，与“超时待取”语义冲突。
                # initialize/tools-list 等请求没有补取通道，按 MCP 标准发取消通知。
                if method != "tools/call":
                    self._cancel_rpc(rid, "timeout")
                raise e
        except Exception:
            with self.resp_lock:
                self.responses.pop(rid, None)
            raise
        if msg is None:
            raise UpstreamDown("process died during request")
        if "error" in msg:
            err = msg["error"] if isinstance(msg["error"], dict) else {}
            e = UpstreamError(f"{method} error: {json.dumps(msg['error'], ensure_ascii=False)}")
            # 带上 JSON-RPC 错误码：调用方要靠它区分「方法不存在」(-32601) 与真故障。
            e.code = err.get("code")
            e.data = err.get("data")
            raise e
        return msg

    def _cancel_rpc(self, rid, reason):
        """向 stdio 上游发送 MCP 取消通知；进程已退出时静默跳过。"""
        p = self.proc
        if not p or p.poll() is not None:
            return
        try:
            with self.rpc_lock:
                self._write({"jsonrpc": "2.0", "method": "notifications/cancelled",
                             "params": {"requestId": rid, "reason": reason}})
        except Exception:
            pass

    def _kill_proc(self):
        # 2026-12-16 修复 F8：串行化。锁只覆盖「取 proc → 杀 → 清引用」这一小段，
        # 不覆盖调用方的其他生命周期逻辑，避免与 start_lock 形成锁序反转。
        lock = getattr(self, "kill_lock", None)
        if lock is None:
            # 仅测试会用 object.__new__ 绕过 __init__；生产路径由构造器建锁。
            lock = threading.Lock()
            self.kill_lock = lock
        with lock:
            self._kill_proc_locked()

    def _kill_proc_locked(self):
        p = self.proc
        pgid = self.proc_pgid
        self.proc = None
        self.proc_pgid = None
        if not p:
            return
        if pgid is None and p.poll() is None:
            try:
                pgid = os.getpgid(p.pid)
            except Exception:
                pgid = None
        try:
            if pgid is not None:
                # 先礼后兵：SIGTERM 让整个进程组自行收尾。
                # 直接子进程可能已经退出，但同组的孙进程还活着——
                # 只看 p.poll() 会整组漏杀，留下孤儿进程和没关的管道。
                try:
                    os.killpg(pgid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                # 2026-12-13 审查 L8：停机是串行逐上游收尾，单个 1.0s 宽限
                # 叠加上去会让整机退出拖到十几秒。宽限降到 0.3s，随后统一 SIGKILL。
                deadline = time.time() + 0.3
                while time.time() < deadline and _pgid_alive(pgid):
                    try:
                        p.wait(timeout=0.1)
                    except Exception:
                        pass
                # 残留检查：组里还有人（可能忽略了 SIGTERM）就整组 SIGKILL。
                if _pgid_alive(pgid):
                    try:
                        os.killpg(pgid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    deadline = time.time() + 0.5
                    while time.time() < deadline and _pgid_alive(pgid):
                        try:
                            p.wait(timeout=0.1)
                        except Exception:
                            pass
            elif p.poll() is None:
                p.kill()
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
            self.restart_gen += 1
            gen = self.restart_gen
        self.logger.log(f"upstream {self.name} restart scheduled: {reason}")
        threading.Thread(target=self._restart_loop, args=(gen,), daemon=True).start()

    def _restart_loop(self, gen=None):
        # 2026-12-04 终审：代次守卫——代次过期说明本轮已被 resume()/新重启作废，
        # 必须直接退出，不得再 _kill_proc()（会杀掉刚拉起的进程）。
        try:
            while not self.stopping and not self.ready:
                if gen is not None and gen != self.restart_gen:
                    return
                self._kill_proc()
                if self.start_once():
                    return
                time.sleep(self.backoff)
        finally:
            with self.restart_lock:
                if gen is None or gen == self.restart_gen:
                    self.restarting = False

    def retry_async(self):
        """请求异步重试；返回 False 表示 stopping/restarting 守卫未接受任务。"""
        # 2026-12-04：与 restart_async 共用 restart_lock / restarting 标志，
        # 否则两个 _restart_loop 并行跑，子进程会被拉起两份而泄漏。
        # 2026-12-04 终审 N-1：存活守卫必须按代次判定。
        # resume() 代次 +1 会作废在跑的重试循环，但那条线程此刻还活着（backoff
        # 睡眠中）；若只看 is_alive()，新的重试循环会被这条「已作废」的线程挡下，
        # 等它醒来退出后就再没有任何循环 → 上游自动重试链断裂（无人值守=永久不可用）。
        with self.restart_lock:
            if (self.retry_thread is not None and self.retry_thread.is_alive()
                    and self.retry_thread_gen == self.restart_gen):
                return True
            if self.restarting or self.stopping:
                return False
            self.restarting = True
            self.restart_gen += 1
            gen = self.restart_gen
            self.retry_thread_gen = gen
            self.retry_thread = threading.Thread(target=self._restart_loop, args=(gen,),
                                                 daemon=True)
        self.retry_thread.start()
        return True

    def watchdog_loop(self):
        # 2026-12-04：stopping 只表示"正在停机"，watchdog 不能就此退出线程；
        # 否则上游重新启用后再崩溃，永远不会被自动拉起。
        while True:
            time.sleep(5)
            if self.stopping:
                continue
            p = self.proc
            if p is not None and p.poll() is not None:
                self.ready = False
                self.restart_async(f"watchdog rc={p.returncode}")
                continue
            # 2026-12-04 审查 A4：sse/streamable-http 上游没有子进程（proc 为 None），
            # 旧 watchdog 对这类上游形同虚设——SSE 读流线程异常收尾后中枢仍报 ready，
            # 每次调用都超时。现由 remote_rpc.is_alive() 复核，断流即转 not ready 并走
            # 既有 restart_async 拉起。stdio 分支行为原样保留（上面的 continue）。
            r = self.remote_rpc
            if r is not None and self.ready and not r.is_alive():
                err = getattr(r, "last_error", None) or "stream dead"
                self.ready = False
                self.restart_async(f"watchdog remote {err}")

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

    def submit(self, exposed, native, params, notify, client_name=None,
               client_verified=False, request_id=None, connection_id=None):
        if not self.enabled:
            raise UpstreamDown(f"upstream {self.name} disabled")
        if not self.ready and not self.ever_ready:
            raise UpstreamDown(f"upstream {self.name} not ready")
        tk = new_ticket()
        job = Job(tk, "upstream", exposed, native, params, notify)
        job.client_name = client_name
        job.client_verified = bool(client_verified)
        job.request_id = request_id
        job.connection_id = connection_id
        job.mode = self.queue_mode
        job.priority = self.queue_priority
        job.upstream = self
        job.pool = self
        with TASKS_LOCK:
            TASKS[tk] = job
        up_limit = self.limits.upstream_limit(self)
        tool_limit = self.limits.tool_limit(exposed, up_limit)
        group = self.limits.group_for(exposed)
        # 先把 job 暴露给取消扫描，再入队：消除「已绑定 request_id、尚未进入 waiting」
        # 的窗口里撤单找不到任务的竞态。
        self.scheduler.reserve(job)
        try:
            enqueued = self.scheduler.submit(job, up_limit, tool_limit, group)
        except MutexBusy:
            with TASKS_LOCK:
                TASKS.pop(tk, None)
            self.scheduler.unreserve(job)
            raise
        if not enqueued:
            # 入队前已被取消：不写 queue_enqueue，调用方按 cancelled 终态返回。
            return job
        if self.queue_mode == "off":
            job.cancellable = False
            # 2026-12-04 审查 A1：direct 行本就不带队列字段（无竞态可修），
            # 保持原样；off 模式同样要防"读实时值"复发，故如补字段只许用快照。
            self.logger.emit("queue_direct", upstream=self.name, tool=exposed,
                             native=native, ticket=tk, mode="off",
                             limits={"global": self.limits.global_max,
                                     "upstream": up_limit, "tool": tool_limit})
        else:
            # 2026-12-04 审查 A1：改用 Scheduler.submit 持锁期间捕获的入队快照。
            # 旧实现在 submit 返回后才读 len(self.waiting)/job.position/job.eta，
            # cv 释放后调度线程可能已把 job 取走 → queue_len=0 但 position=1 的矛盾行。
            # 调度顺序、并发判定、通知节流一律未动。
            self.logger.emit("queue_enqueue", upstream=self.name, tool=exposed,
                             native=native, ticket=tk, mode=self.queue_mode,
                             position=job.position_at_submit,
                             eta_sec=round(job.eta_at_submit, 1),
                             eta_p95_sec=round(job.eta_p95_at_submit, 1),
                             estimated=job.estimated_at_submit,
                             queue_len=job.queue_len_at_submit,
                             limits={"global": self.limits.global_max,
                                     "upstream": up_limit, "tool": tool_limit})
        return job

    def execute(self, job):
        """由 Scheduler 准入后调用：只做 RPC 与耗时记录，收尾交给 Scheduler.finish。"""
        job.cancellable = False
        t0 = time.time()
        resp = None
        err = None
        exc = None
        try:
            if not self.ready:
                raise UpstreamDown(f"upstream {self.name} restarting")
            call_params = {"name": job.native, "arguments": job.params}
            if (self.forward_client_identity and job.client_verified
                    and job.client_name and job.client_name != "unknown"):
                # 只透传 Unix socket 同 UID 连接经 initialize 上报的标签。
                # HTTP 共享 Bearer 下的 clientInfo 可任意自报，不注入、不伪造；
                # 身份未知时同样不注入，让上游回落自身静态配置。
                call_params["_meta"] = {"aio": {"client": job.client_name}}
            resp = self._rpc("tools/call", call_params,
                             timeout=self.timeout + self.timeout_margin)
        except Exception as e:
            exc = e
            err = f"{type(e).__name__}: {e}"
        ran = time.time() - t0
        # 2026-12-04 交叉审查 R1：硬超时≠上游已死。旧实现按 err 字符串含
        # "timeout" 即 restart_async 杀进程——慢上游（如长任务）被误杀，
        # 在途结果与后续请求全部丢失。现只在进程真的退出/写失败时重启；
        # 纯超时保留进程，把任务转"挂起待取"，迟到结果由读线程暂存补取。
        timed_out = isinstance(exc, UpstreamTimeout)
        if timed_out:
            rid = getattr(exc, "rid", None)
            late = None
            if rid is not None:
                with self.resp_lock:
                    late = self._take_late(rid)
            if late is not None:
                # 迟到响应在收尾前已到：result 按成功收尾，error 必须按失败收尾。
                # 旧代码只接受无 error 的响应，导致明确的上游错误仍被挂成
                # timeout_pending，后续补取虽能纠正，但状态行已误导调用方。
                if "error" in late:
                    err = (f"UpstreamError: "
                           f"{json.dumps(late['error'], ensure_ascii=False)}")
                    exc = None
                else:
                    resp = late
                    err = None
                    exc = None
            else:
                job.timed_out_rid = rid
                job.timed_out_upstream = self
        if err is None:
            self.durations[job.native].append(ran)
        job.result = resp
        job.error = err
        if timed_out and err is not None and job.timed_out_rid is not None:
            job.state = "timeout_pending"
        else:
            job.state = "done" if err is None else "error"
        self.logger.emit("queue_done", upstream=self.name, tool=job.tool,
                         native=job.native, ticket=job.ticket,
                         status=("ok" if err is None else
                                 ("timeout_pending"
                                  if job.state == "timeout_pending" else "error")),
                         duration_ms=round(ran * 1000, 1),
                         queue_len=len(self.waiting),
                         **({"error_code": _classify_error(err),
                             "error": self.logger.summarize_error(err)}
                            if err else self.logger.summarize_result(
                                job.result,
                                redact_all=_is_plaintext_secret_read(job.tool, job.params))))
        if err and not timed_out and ("died" in err.lower() or "not running" in err.lower()
                                      or "write failed" in err.lower()):
            self.restart_async(err[:120])
        elif timed_out and self.proc is not None and self.proc.poll() is not None:
            # 超时且进程确实已退出：这才需要重启。
            self.restart_async(err[:120])
        return ran

    def stop(self, reason="UPSTREAM_DOWN"):
        # 2026-12-04：停机时必须同时清 ready；否则 kill switch 关闭后
        # 仍被当作"已就绪"而跳过重启。lifecycle_gen 作废正在进行的启动尝试。
        with self.life_lock:
            self.stopping = True
            self.ready = False
            self.lifecycle_gen += 1
        if self.remote_rpc is not None:
            self.remote_rpc.stop()
        else:
            self._kill_proc()
        # 2026-12-13 审查 H3：停机后该池排队的 job 永远等不到执行（_pick_locked
        # 对 not ready 的池只跳过不推进），必须结清，否则永久占队列与互斥组。
        # 2026-12-17 修复 F5-E2E：取消原因必须由调用方传入。原先这里固定
        # UPSTREAM_DOWN，而 admin/set_enabled、kill switch、oauth_revoke 都是
        # 先 stop() 再 cancel_pool(具体原因)，排队任务已被这里按 UPSTREAM_DOWN
        # 结清，后面的具体原因永远落不到终答上。
        sched = getattr(self, "scheduler", None)
        if sched is not None:
            try:
                sched.cancel_pool(self.name, reason)
            except Exception:
                pass

    def resume(self):
        """重新启用前的唯一复位口：清 stopping/ready，并作废旧启动与重试代次。"""
        # start_once() 不清 stopping。只有 resume() 能解除停机，避免 stop 刚置位
        # 就被并发的启动/重试抹掉。
        with self.restart_lock:
            with self.life_lock:
                self.stopping = False
                if self.remote_rpc is not None:
                    self.remote_rpc.stopping = False
                self.ready = False
                self.lifecycle_gen += 1
            self.restarting = False
            # 代次 +1：作废在跑的重启循环，避免它醒来后 _kill_proc() 掉刚拉起的进程。
            self.restart_gen += 1


class AioServer:
    _client_app_cache_init_lock = threading.Lock()

    def __init__(self, cfg_path, proc_path, sock_path, log_dir_override=None):
        self.cfg_path = expand(cfg_path)
        with open(self.cfg_path, encoding="utf-8") as f:
            cfg = json.load(f)
        self.cfg = cfg
        _sw = cfg.get("tool_switches") or {}
        self.disabled_tools = {str(x) for x in (_sw.get("disabled") or []) if str(x)}
        self.kill_switch = bool((cfg.get("kill_switch") or {}).get("enabled"))
        # 2026-12-04：kill switch 打开时记录各上游原 enabled 状态，关闭时按快照恢复。
        # 快照同时存在 cfg 里（kill_switch.snapshot），重启后接管仍能还原用户原意。
        self.kill_switch_snapshot = dict(
            (cfg.get("kill_switch") or {}).get("snapshot") or {})
        self.started_at_iso = _dt.datetime.now().astimezone().isoformat(
            timespec="milliseconds")
        self.tool_health = {}
        self.health_lock = threading.Lock()
        settings = cfg.get("settings") or {}
        if log_dir_override:
            settings["log_dir"] = log_dir_override
        self.settings = settings
        self.logger = Logger(settings)
        self.manifest_path = os.path.join(
            os.path.dirname(os.path.abspath(self.cfg_path)), TOOL_MANIFEST_NAME)
        self.manifest_lock = threading.Lock()
        self.sock_path = sock_path
        self._instance_lock_fd = None
        self.wait_limit = float(settings.get("wait_limit_sec", 60))
        self.process_concurrency = int(settings.get("process_concurrency", 4))
        # 2026-12-16 修复 F1：下游准入限流。原实现每条 accept 直接起线程、
        # 每个 tools/call 再起一条，且无任何上限；本机同 uid 进程（或失控客户端）
        # 可以无限建连接/发起调用，把线程与内存耗尽。
        try:
            self.max_connections = max(1, int(settings.get("max_connections", 128)))
        except (TypeError, ValueError):
            self.max_connections = 128
        try:
            self.max_inflight_calls = max(
                1, int(settings.get("max_inflight_calls", 32)))
        except (TypeError, ValueError):
            self.max_inflight_calls = 32
        self._conn_slots = threading.BoundedSemaphore(self.max_connections)
        self.limits = Limits(cfg, settings, self.logger)
        self.name_lock = threading.Lock()
        self.tool_aliases = {}
        self.upstream_aliases = {}
        self.proc_aliases = {}
        self.name_renames = []
        self.name_collisions = []
        self._base_names = {t["name"] for t in self.admin_tools()}
        seen_names = set()
        self.upstreams = []
        for s in cfg.get("upstreams", []):
            raw = s.get("name") or ""
            exposed = allocate_name(raw, raw, "upstream", seen_names)
            seen_names.add(exposed)
            if exposed != raw:
                self.upstream_aliases[raw] = exposed
            _up = Upstream(s, settings, self.logger, exposed)
            if self.kill_switch:
                # 2026-12-04：接管已开启 kill switch 的配置时，先存下原始 enabled 状态。
                # 优先用落盘的快照；没有才退回配置里的 enabled。
                if _up.name not in self.kill_switch_snapshot:
                    self.kill_switch_snapshot[_up.name] = bool(s.get("enabled", True))
                _up.enabled = False
            self.upstreams.append(_up)
        self.process_pool = ProcessPool(self.process_concurrency, self.wait_limit, PRIORITY_MAX)
        self.scheduler = Scheduler(self, self.limits,
                                   self.upstreams + [self.process_pool], self.logger)
        for _u in self.upstreams:
            _u.scheduler = self.scheduler
            _u.limits = self.limits
        self.scheduler.start()
        self.cred_store = auth.CredentialStore()
        self.oauth = auth.OAuthManager(self.cred_store)
        self.auth_intent = {}      # provider -> {"since": epoch}
        self.auth_failures = {}    # provider -> {"reason": str, "at": epoch}
        self.auth_recovery_generations = {}  # provider -> 最新授权/恢复代次
        self.auth_state_lock = threading.RLock()
        self.active_clients = {}     # connection id -> 已 initialize 的下游
        self.active_clients_lock = threading.RLock()
        # 2026-12-23 F-04：pid → (ts, app_name) 缓存；多请求线程并发读/写/逐出共用一把锁。
        self._client_app_cache = {}
        self._client_app_cache_lock = threading.Lock()
        # 2026-12-16 修复 F3：工具清单变更广播用的发送端登记表。
        # 只登记 Unix 连接（send 已由 Outbox 异步化，入队不阻塞）；
        # HTTP/SSE 无服务端主动推送通道，不在本轮边界内。
        self.client_senders = {}
        self.client_senders_lock = threading.RLock()
        self.tools_fp_lock = threading.Lock()
        self._tools_fingerprint = None
        self.config_lock = threading.RLock()
        for _u in self.upstreams:
            if _u.spec.get("oauth"):
                _u.token_provider = (lambda n=_u.raw_name:
                                     self.oauth.access_token(n))
                if _u.remote_rpc is not None:
                    _u.remote_rpc.set_token_provider(_u.token_provider)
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
        for _u in self.upstreams:
            _u.on_ready = self._rebuild_exposed_tools
        # 先载入上次的工具清单，再开始监听/拉起上游：重启窗口内 tools/list 也完整。
        self._load_tool_manifest()
        self.prune_thread = threading.Thread(target=self._prune_loop, daemon=True)
        self.prune_thread.start()

    # ---------- 工具清单快照 ----------
    def _load_tool_manifest(self):
        """载入上次落盘的工具清单，供未就绪上游在 tools/list 中补位。

        背景（2026-12-11 实测）：中枢重启后串行拉起 11 个上游约需 70 秒，
        这段时间 tools/list 只能看到已就绪的上游（tools_list 以 ever_ready 过滤）。
        下游 IDE 若恰在窗口内重新拉取工具表，就会永久缺项——实测
        `mcp__aio-mcp__kimi_cu_js` 报 unknown tool，KimiCU 整条链断掉。
        快照让这些工具始终可见并标 upstream_ready=false，调用走既有的
        UPSTREAM_NOT_READY（retryable=true）分支，不再退化成未知工具。
        """
        path = getattr(self, "manifest_path", "")
        if not path or not os.path.exists(path):
            return
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f) or {}
        except Exception as e:
            self.logger.log(f"tool manifest load fail: {type(e).__name__}: {e}")
            return
        if not isinstance(data, dict):
            return
        by_name = {u.name: u for u in self.upstreams}
        loaded_ups = 0
        loaded_tools = 0
        for name, blob in (data.get("upstreams") or {}).items():
            u = by_name.get(name)
            if u is None or not isinstance(blob, dict):
                continue
            tools = []
            for t in blob.get("tools") or []:
                if not isinstance(t, dict):
                    continue
                tool_name = t.get("name")
                if not isinstance(tool_name, str) or not tool_name:
                    continue
                tools.append({
                    "name": tool_name,
                    "description": t.get("description") or "",
                    "inputSchema": t.get("inputSchema") or
                                   {"type": "object", "properties": {}},
                })
            if tools:
                u.manifest_tools = tools
                loaded_ups += 1
                loaded_tools += len(tools)
        if loaded_tools:
            self.logger.log(f"tool manifest loaded upstreams={loaded_ups} "
                            f"tools={loaded_tools} path={path}")

    def _save_tool_manifest(self):
        """把当前工具清单原子写盘；已就绪上游取真实清单，未就绪沿用旧快照。"""
        path = getattr(self, "manifest_path", "")
        if not path:
            return
        lock = getattr(self, "manifest_lock", None)
        if lock is None:
            lock = threading.Lock()
            self.manifest_lock = lock
        with lock:
            ups = {}
            for u in self.upstreams:
                if not u.enabled:
                    continue
                if u.ever_ready:
                    # 2026-12-16 修复 F6：就绪上游以真实清单为准。工具被清空时
                    # 必须把空清单写回（不再沿用旧快照），否则已下线的工具会在
                    # 每次重启窗口被重新放出来，调用永远 UPSTREAM_NOT_READY。
                    tools = [{
                        "name": exposed,
                        "description": t.get("description") or "",
                        "inputSchema": t.get("inputSchema") or
                                       {"type": "object", "properties": {}},
                    } for exposed, t in u.exposed_tools
                        if exposed not in self.disabled_tools]
                    if not tools:
                        # 同步清掉内存里的旧快照，避免 all_tool_names / tools_list
                        # 在 ever_ready 翻转的边界继续引用陈旧项。
                        u.manifest_tools = []
                else:
                    tools = [t for t in getattr(u, "manifest_tools", [])
                             if t.get("name") not in self.disabled_tools]
                if tools:
                    ups[u.name] = {"tools": tools}
            payload = {
                "version": TOOL_MANIFEST_VERSION,
                "updated_at": _dt.datetime.now().astimezone().isoformat(
                    timespec="seconds"),
                "upstreams": ups,
            }
            tmp = f"{path}.{os.getpid()}.{threading.get_ident()}.{uuid.uuid4().hex}.tmp"
            try:
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(payload, f, ensure_ascii=False, indent=1)
                os.chmod(tmp, 0o600)
                os.replace(tmp, path)
            except Exception as e:
                self.logger.log(f"tool manifest save fail: {type(e).__name__}: {e}")
                try:
                    os.unlink(tmp)
                except OSError:
                    pass

    # ---------- 配置与鉴权 ----------
    def _make_http_token_provider(self):
        """HTTP Bearer token provider（2026-12-17 修复 F7）。

        原实现每个 HTTP 请求都 resolve(ref)：keychain ref 会为每个请求 fork
        `security find-generic-password`，高频请求把 CPU 打满、延迟抬到几十毫秒。
        现在按 ref 缓存解析结果（默认 60s，可用 settings.http_token_cache_sec
        调整；<=0 关闭缓存），同一把锁做 single-flight，避免并发首请求同时起
        多个子进程。token 轮换最多延迟一个 TTL 生效；缓存只在内存，不写日志、
        不落盘。
        """
        ref = (self.cfg.get("http") or {}).get("token_ref")
        if not ref:
            ref = os.environ.get("AIO_MCP_HTTP_TOKEN_REF")
        if not ref and os.environ.get("AIO_MCP_TOKEN"):
            ref = "env:AIO_MCP_TOKEN"
        if not ref:
            return lambda: None
        try:
            ttl = float(self.settings.get("http_token_cache_sec", 60))
        except (TypeError, ValueError):
            ttl = 60.0
        cache = {"value": None, "expires": 0.0}
        lock = threading.Lock()

        def provider():
            now = time.time()
            with lock:
                if cache["value"] is not None and now < cache["expires"]:
                    return cache["value"]
                value = self.cred_store.resolve(ref)
                if ttl > 0:
                    cache["value"] = value
                    cache["expires"] = now + ttl
                else:
                    cache["value"] = None
                    cache["expires"] = 0.0
                return value
        return provider

    def _get_config_lock(self):
        lock = getattr(self, "config_lock", None)
        if lock is None:
            lock = threading.RLock()
            self.config_lock = lock
        return lock

    def _backup_config_file(self, reason="remove_upstream"):
        """管理写操作前备份当前在役配置文件（同目录、0600、不覆盖已有备份）。

        2026-12-25：删除上游改由中枢执行（admin/remove_upstream）；原先 GUI 直删前
        写 ~/.Trash 的「删除前备份」语义保留在这里，避免删条目时丢配置。备份放
        配置同目录（不随废纸篓自动清空而丢失），失败抛 ValueError 由调用方中止删除。
        """
        try:
            with open(self.cfg_path, "rb") as f:
                data = f.read()
        except OSError as e:
            raise ValueError(f"config backup failed: {type(e).__name__}: {e}")
        stamp = time.strftime("%Y%m%d-%H%M%S")
        base = f"{self.cfg_path}.bak-{stamp}-{reason}"
        path = base
        n = 1
        while os.path.exists(path):
            n += 1
            path = f"{base}-{n}"
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(data)
        except OSError as e:
            raise ValueError(f"config backup failed: {type(e).__name__}: {e}")
        return path

    def save_config(self):
        """落盘配置；返回 (ok, error)。

        2026-12-13 审查 M12：原实现吞掉一切异常只写一行日志，所有 admin 写操作
        仍然回成功——用户以为改了，重启后改动消失。现在把失败回传给调用方。
        """
        try:
            with self._get_config_lock():
                tmp = f"{self.cfg_path}.{os.getpid()}.{threading.get_ident()}.{uuid.uuid4().hex}.tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(self.cfg, f, ensure_ascii=False, indent=2)
                os.chmod(tmp, 0o600)
                os.replace(tmp, self.cfg_path)
            return True, ""
        except Exception as e:
            msg = f"{type(e).__name__}: {e}"
            self.logger.log(f"config save fail: {msg}")
            return False, msg

    # ---------- process 工具 ----------
    def _load_process_tools(self, path):
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
            tools = data.get("tools") or []
        except Exception as e:
            self.logger.log(f"process manifest load fail: {e}")
            return
        seen = set(self._base_names)
        for spec in tools:
            tid = spec.get("id")
            if not tid:
                continue
            if tid in self.proc_routes:
                self.logger.log(f"process tool duplicate id={tid}")
                continue
            name = allocate_name(tid, tid, "process", seen)
            seen.add(name)
            if name != tid:
                self.proc_aliases[tid] = name
                self.tool_aliases[tid] = name
            self.proc_routes[name] = spec
            self.proc_defs.append(self._process_def(spec, name))
        self.logger.log(f"process tools loaded={len(self.proc_defs)} path={path}")

    @staticmethod
    def _process_def(spec, exposed_name=None):
        exposed = exposed_name or public_name(spec["id"])
        props = {}
        required = []
        for p in spec.get("parameters") or []:
            pname = p.get("name")
            if not pname:
                continue
            if p.get("kind") == "stringArray":
                schema = {"type": "array", "items": {"type": "string"}}
            else:
                schema = {"type": "string"}
            if p.get("maximumLength"):
                schema["maxLength"] = p["maximumLength"]
            props[pname] = schema
            if p.get("required"):
                required.append(pname)
        cap = spec.get("capability")
        return {
            "name": exposed,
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

    @staticmethod
    def _reap_process_group(cp, pgid, close_pipes=True):
        """超时/异常后回收进程组，禁止无参 communicate()。

        孙进程可能 setsid 逃出 cp.pid 进程组并继承 stdout/stderr；只要父进程还持有
        管道读端，无超时的 communicate() 就会一直等它退出。

        2026-12-13 审查 M9：输出改由 _pump 读线程持有后，主线程关闭管道会卡在
        BufferedReader 的 buffer 锁上（读线程正阻塞在 read，close 要等它释放），
        白白等孙进程退出。调用方传 close_pipes=False，由读线程自己关闭。
        """
        try:
            os.killpg(pgid, signal.SIGKILL)
        except Exception:
            try:
                cp.kill()
            except Exception:
                pass
        if close_pipes:
            for stream in (cp.stdin, cp.stdout, cp.stderr):
                try:
                    if stream is not None:
                        stream.close()
                except Exception:
                    pass
        try:
            cp.wait(timeout=5)
        except Exception:
            pass

    def _run_process(self, job):
        spec = job.spec
        args = job.params
        started = time.time()
        try:
            argv = self._build_argv(spec, args)
            timeout = float(spec.get("timeoutSeconds", 60))
            limit = int(spec.get("outputByteLimit", 2 * 1024 * 1024))
            stdin_data = args.get("stdin") if isinstance(args, dict) else None
            if stdin_data is not None and not isinstance(stdin_data, str):
                raise ValueError("stdin must be a string")
            # 2026-12-13 审查 M9：PIPE + 有界读线程。原 communicate() 全量回收
            # 两根管道，子进程输出无上限，一次灾难性输出就能把中枢内存打爆
            # （limit 只在事后截断）。现在边读边限：超上限的字节继续读掉
            # （不阻塞子进程）但不再驻留内存。
            def _pump(pipe, sink, cap):
                kept = bytearray()
                total = 0
                try:
                    while True:
                        b = pipe.read(65536)
                        if not b:
                            break
                        total += len(b)
                        room = cap - len(kept)
                        if room > 0:
                            kept.extend(b[:room])
                except Exception:
                    pass
                finally:
                    try:
                        pipe.close()
                    except Exception:
                        pass
                sink["data"] = bytes(kept)
                sink["total"] = total

            stdin_file = None
            if stdin_data is not None:
                stdin_file = tempfile.TemporaryFile()
                stdin_file.write(stdin_data.encode("utf-8"))
                stdin_file.seek(0)
            try:
                cp = subprocess.Popen(
                    argv,
                    stdin=(stdin_file if stdin_file is not None
                           else subprocess.DEVNULL),
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    cwd=HOME, env=self._env_for_process_spec(spec, args), start_new_session=True)
            finally:
                if stdin_file is not None:
                    try:
                        stdin_file.close()
                    except Exception:
                        pass
            # start_new_session=True 使 pgid 在 Popen 后立即固定为 cp.pid；
            # 直接子进程可能先退出，不能等超时后再 getpgid。
            pgid = cp.pid
            out_sink, err_sink = {}, {}
            t_out = threading.Thread(target=_pump,
                                     args=(cp.stdout, out_sink, limit + 262144),
                                     daemon=True)
            t_err = threading.Thread(target=_pump,
                                     args=(cp.stderr, err_sink, 1024 * 1024),
                                     daemon=True)
            t_out.start()
            t_err.start()
            try:
                cp.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                # 超时只杀直接子进程会留下孙进程；按进程组整组回收。
                self._reap_process_group(cp, pgid, close_pipes=False)
                raise
            except Exception:
                self._reap_process_group(cp, pgid, close_pipes=False)
                raise
            # 管道 EOF 也要等：孙进程持有输出 fd 时，communicate 时代会无限等。
            # 现在最多等到原超时预算用完；仍未 EOF 就按超时语义整组回收，
            # 行为与旧口径一致（不允许后台进程把调用永久挂住）。
            left = max(0.1, started + timeout - time.time())
            t_out.join(left)
            if t_out.is_alive():
                self._reap_process_group(cp, pgid, close_pipes=False)
                raise subprocess.TimeoutExpired(cp.args, timeout)
            t_err.join(0.5)
            out_bytes = out_sink.get("data") or b""
            out_s = out_bytes.decode("utf-8", "replace")
            if int(out_sink.get("total") or 0) > len(out_bytes):
                out_s += f"\n[stdout 超过 {limit} 字节上限，已截断读取]"
            err_bytes = err_sink.get("data") or b""
            err_s = err_bytes.decode("utf-8", "replace")
            if int(err_sink.get("total") or 0) > len(err_bytes):
                err_s += "\n[stderr 超过 1MB，已截断读取]"
            out = out_s or ""
            if err_s:
                out += "\n[stderr]\n" + err_s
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
            ran = time.time() - started
            if job.error is None:
                # 2026-12-13：测试桩给出普通 dict，真实 ProcessPool 是
                # defaultdict；setdefault 两者都兼容。
                self.process_pool.durations.setdefault(job.native, []).append(ran)
            if job.error:
                job.result = {"content": [{"type": "text", "text": f"{job.tool} 失败：{job.error}"}],
                              "isError": True}
            info = {"tool": job.tool, "original": job.native, "ticket": job.ticket,
                    "status": "error" if job.error else "ok",
                    "duration_ms": round(ran * 1000, 1)}
            if job.error:
                info["error_code"] = _classify_error(job.error)
                info["error"] = self.logger.summarize_error(job.error)
            elif job.result is not None:
                info.update(self.logger.summarize_result(
                    job.result,
                    redact_all=_is_plaintext_secret_read(job.tool, job.params)))
            self.logger.emit("process_done", **info)

    def _env_for_process_spec(self, spec, args=None):
        """process 工具子进程最终环境：脱敏基础环境＋manifest 显式声明的调用点密钥。"""
        env = self._env_for_process()
        if _spec_uses_github_proxy(spec, args):
            _apply_github_proxy(env)
        secret_env = spec.get("secret_env") if isinstance(spec, dict) else None
        if isinstance(secret_env, dict):
            for env_key, secret_name in secret_env.items():
                if not re.fullmatch(r"[A-Za-z0-9_]{1,64}", str(env_key or "")):
                    continue
                val = secretcli_get(secret_name)
                if val:
                    env[env_key] = val
        return env

    def _env_for_process(self):
        # 2026-12-22：原 L7 只摘 AIO 令牌与 *_SECRET；现统一摘掉 secretcli
        # 登录注入键与常见令牌键（含 GITHUB），需要时由调用点 secretcli_get() 现取。
        env = _strip_secret_env(os.environ.copy())
        path = env.get("PATH", "")
        for p in ("~/.local/bin", "~/.local/node/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"):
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
        }, {
            "name": "aio_task_result",
            "description": ("按 ticket 取任务完整结果（不截断）。超时挂起的任务会先补取"
                            "迟到响应；offset 为结果 JSON 的字符偏移，用于分段取超大结果"),
            "inputSchema": {"type": "object",
                            "properties": {"ticket": {"type": "integer"},
                                           "offset": {"type": "integer"},
                                           "limit": {"type": "integer"}},
                            "required": ["ticket"]},
        }]

    def _rebuild_exposed_tools(self):
        """统一分配对外工具名：连字符转下划线，撞车加可读后缀，并保留旧名别名。"""
        with self.name_lock:
            seen = set(self._base_names) | set(self.proc_routes)
            aliases = dict(self.proc_aliases)
            renamed = []
            collisions = []
            for u in self.upstreams:
                u.routes = {}
                u.exposed_tools = []
                for t in u.tools:
                    native = t.get("name")
                    if not native:
                        continue
                    raw_exposed = (native if str(native).startswith(u.raw_prefix)
                                   else u.raw_prefix + native)
                    desired = public_name(raw_exposed)
                    exposed = allocate_name(desired, native, u.name, seen)
                    if exposed != desired:
                        collisions.append({"upstream": u.name, "tool": native,
                                           "wanted": desired, "exposed": exposed})
                    seen.add(exposed)
                    u.routes[exposed] = native
                    u.exposed_tools.append((exposed, t))
                    if raw_exposed != exposed:
                        aliases[raw_exposed] = exposed
                        renamed.append({"old": raw_exposed, "new": exposed,
                                        "upstream": u.name})
                    legacy = u.raw_name + "_" + str(native)
                    if legacy != raw_exposed:
                        aliases.setdefault(legacy, exposed)
            # 与真实工具名同名的旧名不作为别名，否则会遮蔽新路由
            aliases = {k: v for k, v in aliases.items() if k not in seen and k != v}
            self.tool_aliases = aliases
            # 历史配置可能仍写旧名；别名表就绪后同步到现行名，旧名保留用于审计。
            for old, new in aliases.items():
                if old in self.disabled_tools:
                    self.disabled_tools.add(new)
            self.name_renames = renamed
            self.name_collisions = collisions
            if renamed:
                for r in renamed:
                    self.logger.log(f"tool name normalized old={r['old']} new={r['new']} "
                                    f"up={r['upstream']}")
            if collisions:
                for c in collisions:
                    self.logger.log(f"tool name collision up={c['upstream']} "
                                    f"tool={c['tool']} wanted={c['wanted']} "
                                    f"exposed={c['exposed']}")
        # 清单变化后立即落盘（只在启停/发现阶段触发，不在热路径）。
        self._save_tool_manifest()
        # 2026-12-16 修复 F3：对外名/工具集合可能已变，通知在线客户端重新拉取。
        self.notify_tools_changed("rebuild")
        return renamed, collisions

    def tools_list(self, ignore_switches=False):
        def switched_off(name):
            return (not ignore_switches) and name in self.disabled_tools

        out = [t for t in self.admin_tools() if not switched_off(t["name"])]
        out += [t for t in self.proc_defs if not switched_off(t["name"])]
        seen = {t["name"] for t in out}
        for u in self.upstreams:
            if not u.enabled or not u.ever_ready:
                continue
            for exposed, t in u.exposed_tools:
                if exposed in seen or switched_off(exposed):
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
        # 2026-12-11：重启窗口期补位。本轮还没就绪的上游，用上次落盘清单把工具
        # 列出（标 upstream_ready=false），避免下游在这段时间拉到残缺工具表后
        # 把缺项当成 unknown tool 永久拉黑（实测 KimiCU 的 kimi_cu_js 就这样断链）。
        for u in self.upstreams:
            if not u.enabled or u.ever_ready:
                continue
            for t in getattr(u, "manifest_tools", []):
                name = t.get("name")
                if not name or name in seen or switched_off(name):
                    continue
                seen.add(name)
                out.append({
                    "name": name,
                    "description": t.get("description") or "",
                    "inputSchema": t.get("inputSchema") or
                                   {"type": "object", "properties": {}},
                    "_meta": {"upstream_ready": False},
                })
        return out

    def tool_owner(self, name):
        """工具归属：native / process / 上游名；未知返回 None。"""
        if name in self.NATIVE_TOOLS:
            return "native"
        if name in self.proc_routes:
            return "process"
        for u in self.upstreams:
            if name in u.routes:
                return u.name
        # 清单补位工具：上游还没就绪也先认领，调用回 UPSTREAM_NOT_READY（可重试），
        # 不能落到 UNKNOWN_TOOL 让客户端把工具从注册表里删掉。
        for u in self.upstreams:
            for t in getattr(u, "manifest_tools", []):
                if t.get("name") == name:
                    return u.name
        up = self._upstream_for_tool(name)
        return up.name if up else None

    @staticmethod
    def _job_connection_id(conn_ctx):
        """2026-12-13 复审 R8：任务与取消通知使用同一个 connection_id 口径。

        - unix：连接级 id；
        - 带 Mcp-Session-Id 的 HTTP：会话级 id（取消通知也用这个，会话内才能
          取消自己的排队任务）；
        - 裸 POST（无会话头）：None，保持旧的显式全局取消语义。
        """
        if not conn_ctx:
            return None
        if conn_ctx.get("transport") == "unix":
            return conn_ctx.get("connection_id")
        if conn_ctx.get("session_id"):
            return conn_ctx.get("connection_id")
        return None

    def _owner_upstream(self, name):
        """严格归属：只按真实路由匹配（2026-12-13 审查 L5）。

        前缀反查（_upstream_for_tool）只用于未知工具的提示与诊断，
        不能参与准入判定——否则一个不存在的工具名恰好以某上游前缀开头时，
        会被错误地套上该上游的 auth/enabled/ready 门，返回误导性的
        「上游已停用/未就绪」而不是「未知工具」。
        """
        if not isinstance(name, str) or not name:
            return None
        for u in self.upstreams:
            if name in u.routes:
                return u
        # 未就绪上游的清单快照也是真实归属（重启窗口期补位，2026-12-11 口径）；
        # 前缀猜测不在此列。
        for u in self.upstreams:
            for t in (getattr(u, "manifest_tools", None) or []):
                if isinstance(t, dict) and t.get("name") == name:
                    return u
        return None

    def _upstream_for_tool(self, name):
        """按路由或前缀反查上游；上游未启动时也能识别（仅用于提示/诊断）。"""
        if not isinstance(name, str) or not name:
            return None
        for u in self.upstreams:
            if name in u.routes:
                return u
        for u in self.upstreams:
            pref = public_name(u.raw_prefix)
            if pref and name.startswith(pref):
                return u
        return None

    def disabled_reason(self, name):
        """返回关闭原因；未关闭返回 None。"""
        if name in self.disabled_tools:
            return "该工具已关闭"
        for u in self.upstreams:
            if name in u.routes and not u.enabled:
                return f"该工具已关闭（所属上游 {u.name} 已停用）"
        return None

    def all_tool_names(self):
        """当前已知工具名（含显式关闭项与停用上游已发现的工具）。"""
        names = [t["name"] for t in self.admin_tools()]
        names += [t["name"] for t in self.proc_defs]
        for u in self.upstreams:
            # 停用上游已发现的工具也允许在管理面预设开关；调用仍受上游停用限制。
            names += [exposed for exposed, _ in u.exposed_tools]
            names += [t.get("name") for t in getattr(u, "manifest_tools", [])
                      if t.get("name")]
        return sorted(set(names))

    def persist_tool_switches(self):
        with self._get_config_lock():
            ts = self.cfg.setdefault("tool_switches", {})
            ts["disabled"] = sorted(self.disabled_tools)
            self.save_config()

    def _set_tools_enabled(self, names, enabled):
        known = set(self.all_tool_names()) | set(self.disabled_tools)
        resolved = []
        for raw in names:
            if not raw:
                continue
            name, _ = self.resolve_tool_alias(str(raw))
            if name not in known:
                raise ValueError(f"unknown tool {raw}")
            if name not in resolved:
                resolved.append(name)
        if enabled:
            for n in resolved:
                self.disabled_tools.discard(n)
                # 旧别名与现行名是同一条开关，恢复时一并清除。
                for old, new in self.tool_aliases.items():
                    if new == n:
                        self.disabled_tools.discard(old)
        else:
            self.disabled_tools.update(resolved)
            # 2026-12-16 修复 F4：开关只作用于入队前准入，已在排队的 job 仍会执行。
            # 关闭即结清这些 job，避免「已关闭的工具仍然跑完并产生副作用」。
            try:
                self.scheduler.cancel_tools(resolved, "TOOL_DISABLED")
            except Exception:
                pass
        self.persist_tool_switches()
        # 2026-12-16 修复 F3：开关改变可见工具集合，通知客户端刷新 tools/list。
        self.notify_tools_changed("tool_switches")
        self.logger.log(f"admin tools {'enable' if enabled else 'disable'} "
                        f"n={len(resolved)} set={','.join(resolved)[:200]}")
        return {"enabled": enabled, "tools": resolved,
                "disabled_total": len(self.disabled_tools),
                "tools_total": len(self.tools_list())}

    def _schema_stats(self):
        def size(items):
            return len(json.dumps({"tools": items}, ensure_ascii=False).encode("utf-8"))

        current = self.tools_list()
        full = self.tools_list(ignore_switches=True)
        return {
            "current_tools": len(current),
            "current_schema_bytes": size(current),
            "all_switches_on_tools": len(full),
            "all_switches_on_schema_bytes": size(full),
            "saved_tools": len(full) - len(current),
            "saved_schema_bytes": size(full) - size(current),
        }

    def resolve_tool_alias(self, name):
        """旧名 → 新名；真实工具名优先，避免别名遮蔽现行路由。"""
        if name in self.proc_routes or any(name in u.routes for u in self.upstreams):
            return name, None
        new = self.tool_aliases.get(name)
        if new:
            return new, name
        return name, None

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

    def _error(self, send, mid, text, *, code="INTERNAL_ERROR", tool=None,
               upstream=None, raw=None, cause=None, retryable=False,
               suggestion=None, extra=None, client_name=None,
               client_version=None, severity=None, rule=None):
        """统一错误信封：固定字段，供 IDE 解析；同时保留人话文本。"""
        now = time.time()
        ts = _dt.datetime.fromtimestamp(now).astimezone().isoformat(timespec="milliseconds")
        trace_id = str(mid) if mid is not None else uuid.uuid4().hex[:16]
        raw_text = raw if raw is not None else text
        if cause is None:
            cause = {"type": "Error", "detail": text}
        if severity is None:
            severity, rule = self._note_failure(tool, code, ts)
        seq = self.logger.emit("tool_error", trace_id=trace_id, code=code,
                               severity=severity, rule=rule,
                               tool=tool, upstream=upstream,
                               client_name=client_name or "unknown",
                               client_version=client_version or "",
                               raw=str(raw_text)[:2000], cause=cause,
                               retryable=bool(retryable))
        path = self.logger._path()
        err = {
            "code": code,
            "severity": severity,
            "rule": rule,
            "message": text,
            "tool": tool,
            "upstream": upstream,
            "client_name": client_name or "unknown",
            "client_version": client_version or "",
            # 2026-12-13 审查 L6：回给客户端的错误信封也要脱敏。原先只有
            # logger.emit 路径走 _redact_value，raw/cause 原文直接回给下游，
            # 上游报错里若带 Authorization/URL 查询串就原样泄漏。
            "cause": _redact_value(cause),
            "raw": _redact_text(raw_text),
            "ts": ts,
            "trace_id": trace_id,
            "log": {"path": path, "line": seq,
                    "ref": f"{os.path.basename(path)}#{seq}"},
            "retryable": bool(retryable),
            "suggestion": suggestion or "查看对应日志行定位原因；如需重试请稍后再试。",
        }
        if extra:
            err.update(extra)
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": text}],
                         "structuredContent": {"ok": False, "error": err},
                         "isError": True}})

    def _cancel_outcome(self, job):
        """被取消任务的真实终态（2026-12-16 修复 F5）。

        Scheduler 因上游停用/停机/kill switch/工具关闭/排队超龄取消 job 时，
        已把原因写进 state 与 result；原实现一律回「已取消/CANCELLED」，
        真实原因被丢弃，调用方无法判断该重开上游、重开工具还是该重试。
        只有显式 aio_cancel（state=cancelled）才返回 None，走通用文案。
        """
        state = str(getattr(job, "state", "") or "")
        if state in ("", "cancelled", "queued", "running"):
            return None
        text = _result_text(job.result) if job.result else ""
        if not text:
            text = str(job.error or f"{job.tool} 未执行（{state}）")
        code = "QUEUE_TIMEOUT" if state == "error" else state
        return {"text": text, "code": code, "state": state}

    def _reject_params(self, send, mid, message, *, client_name=None):
        """参数层拒绝：回 JSON-RPC error（-32602），**并**写一条 tool_error 日志。

        2026-12-04 终审：此前这四处直接 send，JSONL 日志里查不到被拒请求
        （既没有 tool_call 也没有 tool_error），排障时像是"凭空消失"。
        这里保持响应体形状不变（仍是 JSON-RPC error 对象），只补日志。
        """
        trace_id = str(mid) if mid is not None else uuid.uuid4().hex[:16]
        # 2026-12-04 终审 N-3：先回包、再记日志。此前是先 logger.emit 后 send，
        # 一旦 emit 抛非 IO 异常（prune/json.dumps 之类），-32602 回包会被吞：
        # socket 面退化成 -32603、HTTP 面直接断连。回包是硬要求、日志是旁路，
        # 所以先把响应发出去，日志单独 try/except，写失败也不影响协议面。
        send({"jsonrpc": "2.0", "id": mid,
              "error": {"code": -32602, "message": message}})
        try:
            self.logger.emit("tool_error", trace_id=trace_id, code="INVALID_PARAMS",
                             severity="warning", rule="参数校验",
                             tool=None, upstream=None,
                             client_name=client_name or "unknown", client_version="",
                             raw=message[:2000],
                             cause={"type": "InvalidParams", "detail": message},
                             retryable=False)
        except Exception:
            # 日志是旁路：写失败也不影响已发出的 -32602 响应
            pass

    NATIVE_TOOLS = {"aio_task_status", "aio_cancel", "aio_queue_stats", "aio_task_result"}

    def handle_call(self, req, send, conn_ctx=None):
        mid = req.get("id")
        client_name = (conn_ctx or {}).get("client_name") or "unknown"
        client_version = (conn_ctx or {}).get("client_version") or ""
        params = req.get("params")
        if params is None:
            params = {}
        if not isinstance(params, dict):
            self._reject_params(send, mid, "params must be an object",
                                client_name=client_name)
            return
        requested = params.get("name")
        if not isinstance(requested, str) or not requested:
            self._reject_params(send, mid, "params.name must be a non-empty string",
                                client_name=client_name)
            return
        args = params.get("arguments")
        if args is None:
            args = {}
        if not isinstance(args, dict):
            self._reject_params(send, mid, "params.arguments must be an object",
                                client_name=client_name)
            return
        meta = params.get("_meta")
        if meta is None:
            meta = {}
        if not isinstance(meta, dict):
            self._reject_params(send, mid, "params._meta must be an object",
                                client_name=client_name)
            return
        name, alias_from = self.resolve_tool_alias(requested)
        token = meta.get("progressToken")
        notify = self.make_notify(send, token)
        started = time.time()
        ctx = {"upstream": "native" if name in self.NATIVE_TOOLS else None,
               "kind": "native" if name in self.NATIVE_TOOLS else None,
               "native": name, "client_name": client_name,
               "client_version": client_version,
               # 2026-12-04 审查 Q2：由 _upstream_call / _process_call 回填，
               # 供 log_call 写进 tool_call 行，作为排队事件的 join 键。
               "ticket": None}
        done = {"logged": False}

        def alias_notice():
            if not alias_from:
                return None
            return (f"注意：工具 {alias_from} 已更名为 {name}，本次已按新名路由；"
                    f"后续请直接使用 {name}。")

        def log_call(obj=None, exc=None):
            if done["logged"]:
                return
            done["logged"] = True
            status = "ok"
            summary = {}
            err_code = None
            err = None
            result_ticket = None
            if exc is not None:
                status = "error"
                err_code = "INTERNAL_ERROR"
                err = self.logger.summarize_error(f"{type(exc).__name__}: {exc}")
            elif obj is not None:
                if obj.get("error"):
                    status = "error"
                    e = obj["error"]
                    err_code = e.get("code")
                    err = self.logger.summarize_error(e.get("message") or e)
                else:
                    # 上游 success 是完整 JSON-RPC 响应；进程 success 是裸 result
                    if "result" in obj:
                        result = obj.get("result") or {}
                    elif any(k in obj for k in ("content", "isError", "structuredContent")):
                        result = obj
                    else:
                        result = {}
                    structured = result.get("structuredContent") or {}
                    result_ticket = structured.get("ticket")
                    if result_ticket is None:
                        result_ticket = (result.get("_meta") or {}).get("ticket")
                    if structured.get("state") == "timeout_pending":
                        # 硬超时待取：保留 ticket，供 GUI 显示“取回”按钮。
                        status = "timeout_pending"
                    elif structured.get("state") == "pending":
                        # 等待窗口结束但任务仍在后台：不是失败，客户端应凭 ticket 继续取结果。
                        status = "queued"
                    elif result.get("isError"):
                        status = "error"
                        text = _result_text(result)
                        err_code = _classify_error(text)
                        err = self.logger.summarize_error(text)
                    elif (result.get("_meta") or {}).get("ticket"):
                        status = "queued"
                    if result:
                        summary = self.logger.summarize_result(
                            result,
                            redact_all=_is_plaintext_secret_read(name, {"arguments": args}))
            fields = {
                "call_id": mid,
                "upstream": ctx["upstream"],
                "tool": name,
                "original": alias_from or ctx["native"] or requested,
                "native": ctx["native"],
                "kind": ctx["kind"],
                "client_name": client_name,
                "client_version": client_version,
                "status": status,
                "ok": status == "ok",
                "duration_ms": round((time.time() - started) * 1000, 1),
            }
            if alias_from:
                fields["alias"] = True
            fields.update(self.logger.summarize_args(args))
            fields.update(summary)
            if result_ticket is not None:
                fields["ticket"] = result_ticket
            elif ctx.get("ticket") is not None:
                # 2026-12-04 审查 Q2：终答（成功/失败）的响应体不带 ticket，
                # 排队事件的 ticket 由 _upstream_call/_process_call 回填进 ctx；
                # 两条来源任取其一写入，保证同一调用的所有行共享 join 键。
                fields["ticket"] = ctx["ticket"]
            if err_code is not None:
                fields["error_code"] = err_code
            if err:
                fields["error"] = err
            if status == "ok":
                self._note_success(name)
            done["fields"] = fields
            seq = self.logger.emit("tool_call", **fields)
            fields["ref"] = f"{os.path.basename(self.logger._path())}#{seq}"

        def send_logged(obj):
            notice = alias_notice()
            if notice and isinstance(obj, dict):
                result = obj.get("result")
                if not isinstance(result, dict):
                    result = obj
                content = result.get("content")
                if not isinstance(content, list):
                    content = []
                    result["content"] = content
                content.append({"type": "text", "text": notice})
            log_call(obj=obj)
            # 每次工具调用都向 agent 回传本次调用的强相关元信息，便于其判断与重试。
            # 放在 result._meta.aio，不触碰 content / isError / structuredContent，兼容现有客户端。
            if isinstance(obj, dict):
                # 标准 JSON-RPC 结果在 obj["result"]；process 路径的简化结果直接是 obj 本身。
                result = obj.get("result") if isinstance(obj.get("result"), dict) else obj
                meta = result.get("_meta")
                if not isinstance(meta, dict):
                    meta = {}
                f = done.get("fields") or {}
                aio = {
                    "tool": f.get("tool", name),
                    "upstream": f.get("upstream"),
                    "status": f.get("status"),
                    "duration_ms": f.get("duration_ms"),
                    "call_id": f.get("call_id"),
                    "client": client_name,
                }
                for key in ("ticket", "queue_position", "eta_sec", "error_code", "ref"):
                    if key in f:
                        aio[key] = f[key]
                existing = meta.get("aio")
                if isinstance(existing, dict):
                    aio.update(existing)
                meta["aio"] = aio
                result["_meta"] = meta
            send(obj)

        up_owner = self._owner_upstream(name)
        owner_label = (up_owner.name if up_owner else
                       "process" if name in self.proc_routes else
                       "native" if name in self.NATIVE_TOOLS else None)
        reason = self.disabled_reason(name)
        if reason:
            ctx.update(upstream=owner_label or "native",
                       kind="disabled" if name in self.disabled_tools else "upstream_disabled")
            self._error(send_logged, mid,
                        f"{reason}：{name}。可在管理入口重新开启后再调用。",
                        code=("TOOL_DISABLED" if name in self.disabled_tools
                              else "UPSTREAM_DISABLED"),
                        tool=name, upstream=owner_label, raw=reason,
                        cause={"type": "Disabled", "detail": reason},
                        retryable=False,
                        suggestion="在管理入口重新开启该工具或所属上游后重试。",
                        client_name=client_name, client_version=client_version)
            return

        if up_owner is not None:
            auth = self._auth_snapshot(up_owner)
            if auth["required"] and not auth["usable"]:
                code = ("AUTH_REQUIRED" if auth["state"] == "unauthorized"
                        else "AUTH_INVALID")
                ctx.update(upstream=up_owner.name, kind="auth")
                self._error(send_logged, mid,
                            f"鉴权不可用：{auth['missing']}（{up_owner.name}）",
                            code=code, tool=name, upstream=up_owner.name,
                            raw=auth.get("last_error") or auth["missing"],
                            cause={"type": "Auth", "state": auth["state"]},
                            retryable=False,
                            suggestion="先在管理入口完成该上游的 OAuth 授权再调用。",
                            client_name=client_name, client_version=client_version)
                return

        if up_owner is not None and not up_owner.enabled:
            ctx.update(upstream=up_owner.name, kind="upstream_disabled")
            self._error(send_logged, mid,
                        f"所属上游已停用：{up_owner.name}（工具 {name}）",
                        code="UPSTREAM_DISABLED", tool=name,
                        upstream=up_owner.name,
                        raw=f"upstream {up_owner.name} disabled",
                        cause={"type": "UpstreamDisabled", "detail": up_owner.name},
                        retryable=False,
                        suggestion="在管理入口启用该上游后重试。",
                        client_name=client_name, client_version=client_version)
            return
        if up_owner is not None and not up_owner.ready:
            ctx.update(upstream=up_owner.name, kind="upstream_not_ready")
            self._error(send_logged, mid,
                        f"上游未就绪：{up_owner.name}（工具 {name}）",
                        code="UPSTREAM_NOT_READY", tool=name,
                        upstream=up_owner.name,
                        raw=(getattr(up_owner, "last_error", None) or "upstream not ready"),
                        cause={"type": "UpstreamNotReady",
                               "detail": getattr(up_owner, "last_error", None) or "not ready"},
                        retryable=True,
                        suggestion="上游正在启动或暂时不可用，稍后重试。",
                        client_name=client_name, client_version=client_version)
            return

        try:
            if name == "aio_task_status":
                self._task_status(send_logged, mid, args)
                return
            if name == "aio_cancel":
                self._cancel(send_logged, mid, args)
                return
            if name == "aio_queue_stats":
                self._queue_stats(send_logged, mid)
                return
            if name == "aio_task_result":
                self._task_result(send_logged, mid, args)
                return
            kind, route = self.find_route(name)
            if kind == "process":
                ctx.update(upstream="process", kind="process",
                           native=route.get("id") or name)
                self._process_call(req, mid, name, route, args, notify, send_logged,
                                   client_name=client_name,
                                   client_version=client_version,
                                   job_sink=ctx,
                                   connection_id=self._job_connection_id(conn_ctx))
                return
            if kind == "upstream":
                up, native = route
                ctx.update(upstream=up.name, kind="upstream", native=native)
                self._upstream_call(req, mid, name, route, args, notify, send_logged,
                                    client_name=client_name,
                                    client_version=client_version,
                                    client_verified=bool(
                                        (conn_ctx or {}).get("peer_uid") is not None),
                                    job_sink=ctx,
                                    connection_id=self._job_connection_id(conn_ctx))
                return
            self._error(send_logged, mid, f"未知工具：{name}",
                        code="UNKNOWN_TOOL", tool=name, upstream=owner_label,
                        raw=f"unknown tool {name}",
                        cause={"type": "UnknownTool", "detail": name},
                        retryable=False,
                        suggestion="检查工具名或先调用 tools/list 获取可用工具。",
                        client_name=client_name, client_version=client_version)
        except Exception as e:
            log_call(exc=e)
            self._error(send_logged, mid, f"{name} 失败：{type(e).__name__}: {e}",
                        code="INTERNAL_ERROR", tool=name, upstream=owner_label,
                        raw=f"{type(e).__name__}: {e}",
                        cause={"type": type(e).__name__, "detail": str(e)},
                        retryable=False,
                        suggestion="查看日志该行异常栈定位；修复后再试。",
                        client_name=client_name, client_version=client_version)

    def _upstream_call(self, req, mid, name, route, args, notify, send,
                       client_name=None, client_version=None,
                       client_verified=False, job_sink=None, connection_id=None):
        up, native = route
        auth_generation = self.auth_recovery_generations.get(up.raw_name, 0)
        try:
            job = up.submit(
                name, native, args, notify, client_name=client_name,
                client_verified=client_verified, request_id=mid,
                connection_id=connection_id)
            # 2026-12-04 审查 Q2：把 ticket 回填给 handle_call 的 ctx，让终答那条 tool_call
            # 日志行也带上 ticket（响应体本身不带）。真实日志实测：24337 条 tool_call 有 0 条
            # 带 ticket、全部带 call_id，而 call_id 是「每连接自增」会跨连接重号，ticket 又会随
            # 进程重启复用，两者单独都不足以当 join 键。补上 ticket 后 GUI 才能按同一调用合并
            # 成一行。只加日志字段，不改调度、不改响应内容。
            if job_sink is not None:
                job_sink["ticket"] = job.ticket
        except MutexBusy as e:
            self.logger.emit("call_reject", upstream=up.name, tool=name,
                             ticket=e.owner.ticket, reason="mutex_busy",
                             group=e.group, owner_tool=e.owner.tool)
            self._error(send, mid,
                        f"工具 {name} 被互斥组 {e.group} 的 {e.owner.tool}"
                        f"（ticket={e.owner.ticket}，{e.owner.state}）占用，已拒绝；"
                        f"稍后重试或先查 aio_task_status(ticket={e.owner.ticket})",
                        code="MUTEX_BUSY", tool=name, upstream=up.name,
                        raw=f"MutexBusy group={e.group} owner={e.owner.tool} "
                            f"ticket={e.owner.ticket}",
                        cause={"type": "MutexBusy", "group": e.group,
                               "owner_tool": e.owner.tool,
                               "owner_ticket": e.owner.ticket},
                        retryable=True,
                        suggestion="等待占用方结束，或先查 aio_task_status 后重试。",
                        client_name=client_name, client_version=client_version)
            return
        except UpstreamDown as e:
            self._error(send, mid, f"{name} 暂不可用：{e}",
                        code="UPSTREAM_DOWN", tool=name, upstream=up.name,
                        raw=str(e), cause={"type": "UpstreamDown", "detail": str(e)},
                        retryable=True,
                        suggestion="上游进程未运行或已退出，稍后重试；持续失败请查看日志。",
                        client_name=client_name, client_version=client_version)
            return
        wait = up.queue_timeout
        # 2026-12-04 审查 A3：绑定下游 JSON-RPC 请求 id，notifications/cancelled
        # 据此反查仍在排队的 job。放在 submit 成功之后——MutexBusy/UpstreamDown
        # 抛错时 job 未入队，无单可撤。
        job.request_id = mid
        if job.event.wait(wait):
            if job.cancelled:
                outcome = self._cancel_outcome(job)
                if outcome is not None:
                    # 2026-12-16 修复 F5：停用/超龄/工具关闭等原因已在 job.result，
                    # 必须原样回给调用方，不能再抹成「已取消」。
                    self._error(send, mid, outcome["text"],
                                code=outcome["code"], tool=name, upstream=up.name,
                                raw=outcome["text"],
                                cause={"type": "Cancelled", "state": outcome["state"],
                                       "ticket": job.ticket},
                                retryable=False,
                                suggestion=("上游/工具恢复后重新发起调用；"
                                            "或用 aio_task_status 查看该 ticket。"),
                                client_name=client_name, client_version=client_version)
                    return
                self._error(send, mid, f"{name} 已取消（ticket={job.ticket}）",
                            code="CANCELLED", tool=name, upstream=up.name,
                            raw="cancelled", cause={"type": "Cancelled",
                                                    "ticket": job.ticket},
                            retryable=False,
                            suggestion="如需结果请重新发起调用。",
                            client_name=client_name, client_version=client_version)
                # 2026-12-04：这里必须 return。否则继续走到下面的 resp["id"] = mid，
                # 而 resp 只在 else 分支赋值 → UnboundLocalError → 外层 except 再发一次
                # _error → 同一个 mid 出现两条响应（双响应，破坏 JSON-RPC 一问一答）。
                return
            elif job.state == "timeout_pending":
                # 硬超时只代表本次等待结束，不代表任务已死。必须把 ticket 交给
                # 调用方和 GUI，否则事后无法凭票取回迟到结果。
                text = (f"{name} 上游硬超时，结果可能迟到；"
                        f"稍后用 aio_task_result(ticket={job.ticket}) 补取。")
                send({
                    "jsonrpc": "2.0", "id": mid,
                    "result": {
                        "content": [{"type": "text", "text": text}],
                        "isError": True,
                        "structuredContent": {
                            "ok": False, "state": "timeout_pending",
                            "ticket": job.ticket, "tool": name,
                            "upstream": up.name,
                        },
                        "_meta": {"ticket": job.ticket,
                                  "state": "timeout_pending"},
                    },
                })
                return
            elif job.error:
                is_auth = _is_confirmed_auth_failure(job.error)
                self._note_confirmed_auth_failure(up, job.error, auth_generation)
                self._error(send, mid, f"{name} 执行失败：{job.error}",
                            code="AUTH_INVALID" if is_auth else "UPSTREAM_ERROR",
                            tool=name, upstream=up.name, raw=str(job.error),
                            cause={"type": "UpstreamError",
                                   "detail": str(job.error)[:500]},
                            retryable=not is_auth,
                            suggestion=("重新完成该上游鉴权后重试。" if is_auth else
                                        "查看日志该行原始 stderr；稍后重试。"),
                            client_name=client_name, client_version=client_version)
                # 2026-12-04：同上，必须 return，否则双响应 + UnboundLocalError。
                return
            else:
                resp = dict(job.result or {})
                # 2026-12-04 交叉审查 N1：上游若回裸 result（无 jsonrpc/result
                # 外层），旧实现原样转发，严格客户端整条丢弃。与 process 路径
                # 统一：这里强制包成 {"jsonrpc","id","result":{…}} 信封。
                if "result" not in resp:
                    resp = {"jsonrpc": "2.0", "result": resp}
                resp.setdefault("jsonrpc", "2.0")
                inner = resp.get("result") if isinstance(resp.get("result"), dict) else resp
                if inner.get("isError"):
                    text = _result_text(inner)
                    is_auth = _is_confirmed_auth_failure(text)
                    self._note_confirmed_auth_failure(up, text, auth_generation)
                    self._error(send, mid, text,
                                code="AUTH_INVALID" if is_auth else "UPSTREAM_ERROR",
                                tool=name, upstream=up.name,
                                raw=text,
                                cause={"type": "UpstreamError",
                                       "detail": text[:500]},
                                retryable=not is_auth,
                                suggestion=("重新完成该上游鉴权后重试。" if is_auth else
                                            "查看日志该行上游返回原文；修正参数或稍后重试。"),
                                client_name=client_name,
                                client_version=client_version)
                    return
            # 只有同一恢复代次的真实成功才能在锁内清除失败；旧响应不得覆盖新状态。
            if up.spec.get("oauth"):
                self._clear_auth_failure_if_current(up.raw_name, auth_generation)
            resp["id"] = mid
            # 2026-12-04：上游 env 由中枢静态注入（如 HUB_CLIENT_ID=minimax），
            # 上游回包自报的 served_client 会把所有调用方都写成同一个身份；
            # 这里按真实调用方改写，并把中枢注入的原值留在 served_client_env。
            if client_name and client_name != "unknown":
                _res = resp.get("result")
                _sc = _res.get("structuredContent") if isinstance(_res, dict) else None
                if isinstance(_sc, dict) and "served_client" in _sc:
                    if "HUB_CLIENT_ID" in (up.env_spec or {}):
                        _sc.setdefault("served_client_env", _sc.get("served_client"))
                        _sc["served_client"] = client_name
            # 上游若把 _meta 挂在 JSON-RPC 信封层，下沉到 result._meta 再发。
            # 严格客户端（如 Trae）遇到信封层未知键会整条丢弃，表现为请求 600 秒超时。
            upstream_meta = resp.pop("_meta", None)
            if isinstance(upstream_meta, dict):
                result = resp.get("result")
                if isinstance(result, dict):
                    merged = result.get("_meta")
                    merged = dict(merged) if isinstance(merged, dict) else {}
                    for key, value in upstream_meta.items():
                        merged.setdefault(key, value)
                    result["_meta"] = merged
            # 本次调用元信息由 send_logged 统一写入 result._meta.aio。
            # JSON-RPC 响应信封只允许 jsonrpc/id/result/error。Qoder 等客户端
            # 使用严格 schema，顶层 `_meta` 会被判为 unrecognized key 并丢弃整条响应，
            # 调用方随后等到客户端 idle timeout（实测 1,800,000ms）。
            resp["jsonrpc"] = "2.0"
            resp = {k: resp[k] for k in ("jsonrpc", "id", "result", "error")
                    if k in resp}
            send(resp)
            return
        if job.state == "running":
            text = (f"仍在执行（mode={up.queue_mode}）：ticket={job.ticket}，"
                    f"已运行 {time.time() - (job.started_at or time.time()):.0f} 秒。"
                    f"取结果：aio_task_status(ticket={job.ticket})。")
        else:
            text = (f"排队中（mode={up.queue_mode}）：ticket={job.ticket} "
                    f"前面还有 {max(0, job.position - 1)} 个请求，"
                    f"预计还需 {job.eta:.0f} 秒（p95 {job.eta_p95:.0f} 秒）"
                    f"{'（估算，样本不足）' if job.estimated else ''}。"
                    f"可取消：aio_cancel(ticket={job.ticket})；"
                    f"取结果：aio_task_status(ticket={job.ticket})。")
        send({
            "jsonrpc": "2.0", "id": mid,
            "result": {
                "content": [{"type": "text", "text": text}],
                # 2026-12-04：等待超时＝尚未完成，不能再以 isError=false 冒充成功；
                # 同时用 structuredContent 显式给出 state=pending 与 ticket 供调用方区分。
                "isError": True,
                "structuredContent": {"ok": False, "state": "pending",
                                      "ticket": job.ticket,
                                      "position": job.position,
                                      "mode": up.queue_mode},
                "_meta": {"ticket": job.ticket, "position": job.position,
                          "eta_sec": round(job.eta, 1),
                          "eta_p95_sec": round(job.eta_p95, 1),
                          "mode": up.queue_mode,
                          "cancellable": job.cancellable},
            },
        })

    def _process_call(self, req, mid, name, spec, args, notify, send,
                      client_name=None, client_version=None, job_sink=None,
                      connection_id=None):
        tk = new_ticket()
        # 2026-12-04 审查 Q2：同 _upstream_call——ticket 生成即回填 ctx，
        # 使 process_wait / process_done / 终答 tool_call 三类行共享同一 join 键。
        if job_sink is not None:
            job_sink["ticket"] = tk
        job = Job(tk, "process", name, spec.get("id") or name, args, notify)
        job.request_id = mid
        job.connection_id = connection_id
        job.spec = spec
        job.pool = self.process_pool
        job.mode = self.process_pool.queue_mode
        job.priority = self.process_pool.queue_priority
        with TASKS_LOCK:
            TASKS[tk] = job
        up_limit = self.limits.upstream_limit(self.process_pool)
        tool_limit = self.limits.tool_limit(name, up_limit)
        group = self.limits.group_for(name)
        # 同 _upstream_call：先暴露给取消扫描，再入队。
        self.scheduler.reserve(job)
        try:
            self.scheduler.submit(job, up_limit, tool_limit, group)
        except MutexBusy as e:
            with TASKS_LOCK:
                TASKS.pop(tk, None)
            self.scheduler.unreserve(job)
            self.logger.emit("call_reject", upstream="process", tool=name,
                             ticket=e.owner.ticket, reason="mutex_busy",
                             group=e.group, owner_tool=e.owner.tool)
            self._error(send, mid,
                        f"工具 {name} 被互斥组 {e.group} 的 {e.owner.tool}"
                        f"（ticket={e.owner.ticket}，{e.owner.state}）占用，已拒绝；"
                        f"稍后重试或先查 aio_task_status(ticket={e.owner.ticket})",
                        code="MUTEX_BUSY", tool=name, upstream="process",
                        raw=f"MutexBusy group={e.group} owner={e.owner.tool} "
                            f"ticket={e.owner.ticket}",
                        cause={"type": "MutexBusy", "group": e.group,
                               "owner_tool": e.owner.tool,
                               "owner_ticket": e.owner.ticket},
                        retryable=True,
                        suggestion="等待占用方结束，或先查 aio_task_status 后重试。",
                        client_name=client_name, client_version=client_version)
            return
        # 2026-12-04 审查 A3：同 _upstream_call——submit 成功后绑定下游请求 id，
        # notifications/cancelled 才能按 requestId 撤掉还在排队的 process 任务。
        job.request_id = mid
        ev = job.event.wait(self.wait_limit)
        self.logger.emit("process_wait", tool=name, original=job.native, ticket=tk,
                         finished=bool(ev), state=job.state,
                         isError=bool((job.result or {}).get("isError")))
        if ev:
            if job.cancelled:
                outcome = self._cancel_outcome(job)
                if outcome is not None:
                    # 2026-12-16 修复 F5：process 池同上游池，保留真实取消原因。
                    self._error(send, mid, outcome["text"],
                                code=outcome["code"], tool=name, upstream="process",
                                raw=outcome["text"],
                                cause={"type": "Cancelled", "state": outcome["state"],
                                       "ticket": job.ticket},
                                retryable=False,
                                suggestion=("上游/工具恢复后重新发起调用；"
                                            "或用 aio_task_status 查看该 ticket。"),
                                client_name=client_name, client_version=client_version)
                    return
                self._error(send, mid, f"{name} 已取消（ticket={job.ticket}）",
                            code="CANCELLED", tool=name, upstream="process",
                            raw="cancelled", cause={"type": "Cancelled",
                                                    "ticket": job.ticket},
                            retryable=False,
                            suggestion="如需结果请重新发起调用。",
                            client_name=client_name, client_version=client_version)
                return
            if job.error:
                self._error(send, mid, f"{name} 执行失败：{job.error}",
                            code="PROCESS_ERROR", tool=name, upstream="process",
                            raw=str(job.error),
                            cause={"type": "ProcessError",
                                   "detail": str(job.error)[:500]},
                            retryable=True,
                            suggestion="查看日志该行原始 stderr；修正参数或稍后重试。",
                            client_name=client_name, client_version=client_version)
                return
            resp = dict(job.result or {})
            if resp.get("isError"):
                text = _result_text(resp)
                self._error(send, mid, text,
                            code="PROCESS_ERROR", tool=name, upstream="process",
                            raw=text,
                            cause={"type": "ProcessError", "detail": text[:500]},
                            retryable=True,
                            suggestion="查看日志该行原始 stderr；修正参数或稍后重试。",
                            client_name=client_name, client_version=client_version)
                return
            pmeta = resp.get("_meta")
            if not isinstance(pmeta, dict):
                pmeta = {}
            pmeta.setdefault("aio", {
                "tool": name, "upstream": "process", "status": "ok",
                "ticket": tk, "call_id": mid, "client": client_name,
                "duration_ms": round((time.time() - (job.started_at or time.time())) * 1000, 1),
            })
            resp["_meta"] = pmeta
            send({"jsonrpc": "2.0", "id": mid, "result": resp})
            return
        send({
            "jsonrpc": "2.0", "id": mid,
            "result": {
                "content": [{"type": "text", "text":
                             f"排队中：ticket={tk}，前面还有 {max(0, job.position - 1)} 个请求，"
                             f"预计还需 {job.eta:.0f} 秒（p95 {job.eta_p95:.0f} 秒）"
                             f"{'（估算，样本不足）' if job.estimated else ''}。"
                             f"可用 aio_task_status(ticket={tk}) 取结果。"}],
                # 2026-12-04：等待超时＝尚未完成，置 isError 并显式标注 pending。
                "isError": True,
                "structuredContent": {"ok": False, "state": "pending",
                                      "ticket": tk, "position": job.position,
                                      "mode": job.mode},
                "_meta": {"ticket": tk, "position": job.position,
                          "eta_sec": round(job.eta, 1),
                          "eta_p95_sec": round(job.eta_p95, 1),
                          "mode": job.mode},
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
            # 2026-12-16 修复 L4：与 aio_task_result 对齐，缺失 ticket 是错误语义。
            # 原先只回普通文本，Agent 的 ok() 判据会把「ticket 不存在」当成功。
            send({"jsonrpc": "2.0", "id": mid,
                  "result": {"content": [{"type": "text",
                                          "text": f"ticket {tk} 不存在"}],
                             "isError": True,
                             "structuredContent": {"ok": False, "state": "missing",
                                                   "ticket": tk}}})
            return
        else:
            text = f"ticket={tk} state={j.state} position={j.position} eta={j.eta:.1f}s"
            if j.error:
                text += f" error={j.error}"
            if j.state == "done" and j.result is not None:
                blob = json.dumps(j.result, ensure_ascii=False)
                text += "\n" + blob[:1200]
                if len(blob) > 1200:
                    # 2026-12-04 交叉审查 R1：预览截断必须显式告知，
                    # 完整结果走 aio_task_result（不截断、可分段）。
                    text += (f"\n[预览截断：完整 {len(blob)} 字符，"
                             f"用 aio_task_result(ticket={tk}) 取完整结果]")
            elif j.state == "timeout_pending":
                text += (f"\n上游硬超时但进程未判死，结果可能迟到；"
                         f"用 aio_task_result(ticket={tk}) 补取。")
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": text}]}})

    def _task_result(self, send, mid, args):
        """2026-12-04 交叉审查 R1：凭 ticket 取完整结果（不截断）。

        超时挂起的任务先补取读线程暂存的迟到响应；补到即回填 job 转 done。
        offset/limit 按结果 JSON 字符分段，超大结果可多次取回。
        """
        try:
            tk = int((args or {}).get("ticket", 0))
        except Exception:
            tk = 0
        try:
            offset = max(0, int((args or {}).get("offset", 0)))
        except Exception:
            offset = 0
        try:
            limit = int((args or {}).get("limit", 0))
        except Exception:
            limit = 0
        with TASKS_LOCK:
            j = TASKS.get(tk)
        if not j:
            # 2026-12-13 审查 L4：缺失 ticket 走结构化错误语义，
            # 与 success/pending 的 structuredContent.state 对齐。
            send({"jsonrpc": "2.0", "id": mid,
                  "result": {"content": [{"type": "text",
                                          "text": f"ticket {tk} 不存在"}],
                             "isError": True,
                             "structuredContent": {"ok": False, "state": "missing",
                                                   "ticket": tk}}})
            return
        if j.state == "timeout_pending" and j.timed_out_upstream is not None:
            up = j.timed_out_upstream
            rid = j.timed_out_rid
            late = None
            if rid is not None:
                with up.resp_lock:
                    late = up._take_late(rid)
            if late is not None:
                if "error" in late:
                    j.error = f"UpstreamError: {json.dumps(late['error'], ensure_ascii=False)}"
                    j.state = "error"
                else:
                    j.result = late
                    j.error = None
                    j.state = "done"
                j.timed_out_rid = None
                j.timed_out_upstream = None
                self.logger.emit("late_result", upstream=up.name, tool=j.tool,
                                 native=j.native, ticket=tk,
                                 status="ok" if j.state == "done" else "error")
        if j.state in ("queued", "running"):
            send({"jsonrpc": "2.0", "id": mid,
                  "result": {"content": [{"type": "text",
                                          "text": f"ticket={tk} state={j.state}，尚未完成"}],
                             "isError": True,
                             "structuredContent": {"ok": False, "state": j.state,
                                                   "ticket": tk}}})
            return
        if j.state == "timeout_pending":
            send({"jsonrpc": "2.0", "id": mid,
                  "result": {"content": [{"type": "text",
                                          "text": (f"ticket={tk} 上游硬超时，迟到结果尚未到达；"
                                                   f"进程未判死，可稍后再取")}],
                             "isError": True,
                             "structuredContent": {"ok": False,
                                                   "state": "timeout_pending",
                                                   "ticket": tk}}})
            return
        payload = j.result if j.result is not None else {"error": j.error}
        # 取消不是成功终态：取消时 result/error 都可能为空，不能因此派生成 ok=true。
        tool_error = bool(j.error) or j.state == "cancelled" or bool(j.cancelled)
        if isinstance(payload, dict):
            nested = payload.get("result")
            if payload.get("isError") or (
                    isinstance(nested, dict) and nested.get("isError")):
                tool_error = True
        blob = json.dumps(payload, ensure_ascii=False)
        chunk = blob[offset:offset + limit] if limit > 0 else blob[offset:]
        more = offset + len(chunk) < len(blob)
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": chunk}],
                         "isError": tool_error,
                         "structuredContent": {"ok": not tool_error,
                                               "state": j.state, "ticket": tk,
                                               "total_chars": len(blob),
                                               "offset": offset,
                                               "returned_chars": len(chunk),
                                               "more": more,
                                               "next_offset": offset + len(chunk)
                                               if more else None}}})

    def _cancel(self, send, mid, args):
        try:
            tk = int((args or {}).get("ticket", 0))
        except Exception:
            tk = 0
        with TASKS_LOCK:
            j = TASKS.get(tk)
        if not j:
            text = f"ticket {tk} 不存在"
        elif j.pool is None:
            text = f"ticket {tk} 不是排队任务，无法取消"
        else:
            r = self.scheduler.cancel(tk)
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
        p = self.process_pool
        lines.append(f"process: enabled={bool(self.proc_routes)} tools={len(self.proc_routes)} "
                     f"running={len(p.active_jobs)} waiting={len(p.waiting)} "
                     f"limit={p.max_concurrency}")
        lines.append(f"global: max_concurrency={self.limits.global_max} "
                     f"running={len(self.scheduler.running)} "
                     f"basis={self.limits.global_basis}")
        if self.limits.tools:
            parts = [f"{name}={spec['max_concurrency']}"
                     for name, spec in sorted(self.limits.tools.items())]
            lines.append("tool_limits: " + ", ".join(parts))
        snap = self.scheduler.snapshot()
        for gname, spec in self.limits.mutex_groups.items():
            owner = snap["group_owner"].get(gname)
            owner_text = f"{owner[0]}#{owner[1]}" if owner else "-"
            lines.append(f"mutex {gname}: owner={owner_text} "
                         f"tools={len(spec['tools'])} basis={spec['basis']}")
        send({"jsonrpc": "2.0", "id": mid,
              "result": {"content": [{"type": "text", "text": "\n".join(lines)}]}})

    def _prune_loop(self):
        while True:
            time.sleep(60)
            now = time.time()
            with TASKS_LOCK:
                for tk, j in list(TASKS.items()):
                    # 2026-12-13 审查 L3：timeout_pending 的 job 还在等迟到结果，
                    # 清理窗口比 LATE_TTL 长，保证 aio_task_result 在结果保留期内
                    # 仍能找到 job（LATE_TTL 已同步降到 540s < 600s）。
                    if j.finished_at and now - j.finished_at > 600:
                        if (j.state == "timeout_pending"
                                and now - j.finished_at <= 900):
                            continue
                        TASKS.pop(tk, None)

    # ---------- 使用说明与契约（Agent 可读） ----------
    USAGE_URI = "aio://usage"
    SCHEMA_URI = "aio://schema"

    def usage_instructions(self):
        """initialize.result.instructions：给 Agent 的最短上手说明。"""
        return (
            "AIO MCP 是本机 MCP 聚合网关：一个入口汇聚多个上游（stdio / HTTP-SSE / "
            "本机进程工具），统一调度、排队、日志与 OAuth。\n"
            "1) 工具名以 tools/list 为准（可能带前缀或别名），不要猜名字。\n"
            "2) 原生管理工具四个：aio_queue_stats（各上游就绪/排队模式/并发/分位耗时）、"
            "aio_task_status(ticket)、aio_task_result(ticket, offset, limit)、"
            "aio_cancel(ticket，仅排队中可取消)。\n"
            "3) 调用返回 pending / timeout_pending 时不要重发：记下 ticket，用 "
            "aio_task_result 补取；tools/call 文本预览截断到 1200 字符，完整结果同样走 "
            "aio_task_result。\n"
            "4) 排队语义：off 不按上游排队（仍受全局并发约束）、fifo 严格串行、"
            "limit N 最多 N 并发；数字越小优先级越高，只在已排队任务之间仲裁；"
            f"当前全局并发上限 {self.limits.global_max}。\n"
            "5) 错误信封在 result.structuredContent.error：code / severity / rule / "
            "message / tool / upstream / cause / retryable / suggestion / log.ref；"
            "只有 retryable=true 才重试。\n"
            "完整说明与机器可读契约：resources/list → aio://usage（Markdown）、"
            "aio://schema（JSON，含在役上游与原生工具 inputSchema）。"
        )

    def resources_list(self):
        """resources/list：暴露给 Agent 的使用说明与契约。"""
        return [
            {"uri": self.USAGE_URI,
             "name": "AIO MCP 使用说明",
             "description": "给 Agent 的完整使用说明（Markdown）：连接与身份、工具目录、"
                            "原生管理工具、调用生命周期、队列语义、结果截断、错误信封、"
                            "排障顺序与在役快照。",
             "mimeType": "text/markdown"},
            {"uri": self.SCHEMA_URI,
             "name": "AIO MCP 使用契约（JSON）",
             "description": "机器可读契约：原生工具 inputSchema、队列模型、ticket 状态、"
                            "错误码、在役上游与并发上限。",
             "mimeType": "application/json"},
        ]

    def resources_read(self, params):
        """resources/read：按 uri 返回说明或契约；未知 uri 抛 ValueError（→ -32602）。"""
        uri = (params or {}).get("uri")
        if uri == self.USAGE_URI:
            return {"contents": [{"uri": uri, "mimeType": "text/markdown",
                                  "text": self.usage_guide()}]}
        if uri == self.SCHEMA_URI:
            return {"contents": [{"uri": uri, "mimeType": "application/json",
                                  "text": json.dumps(self.usage_schema(),
                                                     ensure_ascii=False, indent=2)}]}
        raise ValueError(f"unknown resource uri: {uri}")

    def usage_guide(self):
        """aio://usage：完整使用说明（Markdown，末尾带在役快照）。"""
        rows = []
        for u in self.upstreams:
            state = "就绪" if u.ready else ("曾就绪" if u.ever_ready else "未就绪")
            rows.append(
                f"| {u.name} | {'启用' if u.enabled else '停用'} | {state} | "
                f"{u.queue_mode} | {u.max_concurrency} | {u.queue_priority} | "
                f"{float(u.queue_timeout):.0f}s | {len(u.routes)} | "
                f"{len(u.waiting)} | {len(u.active_jobs)} |")
        ups = "\n".join(rows) or "| （无上游） | - | - | - | - | - | - | - | - | - |"
        native = "\n".join(
            "- {}：{}（inputSchema：{}）".format(
                t["name"], t.get("description", ""),
                json.dumps(t.get("inputSchema") or {}, ensure_ascii=False))
            for t in self.admin_tools())
        disabled = ", ".join(sorted(self.disabled_tools)) or "无"
        parts = [
            "# AIO MCP 使用说明（Agent 可读）",
            "",
            "AIO MCP 是本机 MCP 聚合网关：一个入口汇聚多个上游（stdio / HTTP-SSE / 本机进程工具），"
            "统一做调度、排队、日志与 OAuth。",
            "链路：IDE / Agent → shim（stdio）→ Unix socket → 中枢 server.py → 三类上游。",
            "机器可读契约见资源 aio://schema（JSON，含在役上游与原生工具 inputSchema）。",
            "",
            "## 1. 连接与身份",
            "- Unix：默认 ~/.config/aisandbox/aio-mcp/server.sock；目录与 socket 权限加内核 peer UID 校验；"
            "同 UID 进程可调用 admin/*。",
            "- HTTP：可选入口使用共享 Bearer Token，不区分具体调用者；不要暴露到非 loopback 网络。",
            "- clientInfo.name / version 只是调用方自报标签，用于展示与统计；params.actor 不是可信身份。",
            f"- 在役 socket：{self.sock_path}",
            f"- 在役日志：{self.logger._path()}",
            "",
            "## 2. 工具目录",
            "- 工具名以 tools/list 为准：中枢合并各上游工具，重名时生成稳定前缀或别名，不要猜名字。",
            "- 被关闭的工具、已停用或从未就绪的上游不出现在 tools/list；admin/* 仍能看到全部。",
            f"- 当前对外工具数：{len(self.tools_list())}；被关闭的工具：{disabled}",
            "",
            "## 3. 原生管理工具（始终可用）",
            native,
            "",
            "## 4. 一次调用的生命周期",
            "1. tools/call 经路由找到上游或进程工具。",
            "2. 调度器按全局上限、上游模式、工具上限、互斥组与优先级决定立即执行或排队。",
            "3. 排队或硬超时的调用返回 isError=true，structuredContent 带 ok=false、state 与 ticket："
            "不要重发，记下 ticket。",
            "4. 终态（done / error）后用 aio_task_result(ticket) 取完整结果。",
            "5. 超时任务可能进入 timeout_pending：硬超时只代表本次等待结束，不代表上游已取消，"
            "迟到结果由 aio_task_result 补取。",
            "6. aio_cancel(ticket) 只能取消仍在排队的任务；已在执行的不可取消；"
            "notifications/cancelled 按 requestId 只撤排队中的请求。",
            "",
            "## 5. 队列与并发",
            "- off：不按上游排队，仍受全局并发约束。",
            "- fifo：该上游严格串行。",
            "- limit：该上游最多 N 个并发；limit 1 与 fifo 的并发效果相同。",
            "- 数字越小优先级越高；只在已排队任务之间仲裁，不抢先于空闲槽位。",
            f"- 全局并发上限当前为 {self.limits.global_max}；上游与工具上限不得高于全局，超出自动钳到全局值。",
            "- 等待队列没有长度上限：提交很多但不执行仍会占用任务对象与内存。",
            "",
            "## 6. 结果与截断",
            "- tools/call 的 result.content 文本是预览：完成态的结果 JSON 预览截断到 1200 字符，"
            "并显式提示用 aio_task_result 取完整结果。",
            "- aio_task_result(ticket, offset, limit)：不截断，可按字符偏移分段；"
            "structuredContent 含 total_chars、offset、returned_chars、more、next_offset。",
            "- 成功与失败都会带 structuredContent；失败时 structuredContent.error 是统一错误信封。",
            "",
            "## 7. 错误信封",
            "字段：code、severity、rule、message、tool、upstream、client_name、client_version、cause、"
            "raw、ts、trace_id、log（path / line / ref）、retryable、suggestion。",
            "处理：只有 retryable=true 才原样重试；否则按 suggestion 处理，并用 log.ref 定位 JSONL 行。",
            "工具错误码：INTERNAL_ERROR、INVALID_PARAMS、UNKNOWN_TOOL、UPSTREAM_DISABLED、"
            "UPSTREAM_NOT_READY、UPSTREAM_DOWN、UPSTREAM_ERROR、AUTH_INVALID、MUTEX_BUSY、"
            "CANCELLED、PROCESS_ERROR。",
            "JSON-RPC 错误码：-32600 请求非法；-32601 方法不支持；-32602 params 不是对象或资源 uri 未知；"
            "-32603 tools/call 内部异常；-32000 admin/* 异常或 HTTP 等待超时（error.data.ticket 仍可补取）。",
            "",
            "## 8. 排障顺序",
            "先确认是 GUI 连不上、shim 连不上，还是某个上游未就绪；再看 admin/status、admin/tools "
            "和同一 ticket 的 JSONL。socket 文件存在不代表服务可连接，崩溃后可能留下失效 socket。",
            "",
            "## 9. 在役快照",
            f"全局并发上限：{self.limits.global_max}",
            "",
            "| 上游 | 开关 | 状态 | 排队模式 | 最大并发 | 优先级 | 超时 | 工具数 | 排队中 | 执行中 |",
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |",
            ups,
            "",
            f"进程工具：enabled={bool(self.proc_routes)} count={len(self.proc_routes)}",
        ]
        return "\n".join(parts)

    def usage_schema(self):
        """aio://schema：机器可读契约，按在役状态实时生成。"""
        ups = []
        for u in self.upstreams:
            latency = {}
            for tool, d in u.durations.items():
                if d:
                    latency[tool] = {"p50": round(u.quantile_for(tool, 0.50)[0], 2),
                                     "p95": round(u.quantile_for(tool, 0.95)[0], 2),
                                     "n": len(d)}
            ups.append({
                "name": u.name,
                "enabled": bool(u.enabled),
                "ready": bool(u.ready),
                "ever_ready": bool(u.ever_ready),
                "queue": {"mode": u.queue_mode,
                          "max_concurrency": u.max_concurrency,
                          "priority": u.queue_priority,
                          "timeout_sec": round(float(u.queue_timeout), 3)},
                "tools": len(u.routes),
                "queued": len(u.waiting),
                "active": len(u.active_jobs),
                "latency": latency,
            })
        return {
            "schema_version": 1,
            "server": {"name": "aio-mcp-server", "version": VERSION,
                       "protocol_versions": list(SUPPORTED_PROTOCOL_VERSIONS),
                       "socket": self.sock_path,
                       "log": self.logger._path()},
            "capabilities": {"tools": {"listChanged": True},
                             "resources": {"listChanged": False, "subscribe": False}},
            "resources": self.resources_list(),
            "native_tools": self.admin_tools(),
            "tool_catalog": {
                "total": len(self.tools_list()),
                "disabled": sorted(self.disabled_tools),
                "note": "工具名以 tools/list 为准；重名时分配稳定前缀或别名；"
                        "被关闭的工具与停用/未就绪上游不出现在 tools/list，admin/* 可见全部。",
            },
            "queue_model": {
                "modes": {"off": "不按上游排队，仍受全局并发约束",
                          "fifo": "该上游严格串行",
                          "limit": "该上游最多 N 个并发；limit 1 与 fifo 并发效果相同"},
                "priority": "数字越小优先级越高；只在已排队任务之间仲裁，不抢先于空闲槽位",
                "global_max_concurrency": self.limits.global_max,
                "clamp": "上游与工具上限不得高于全局上限，超出自动钳到全局值",
                "waiting_queue": "等待队列没有长度上限，提交很多但不执行仍占任务对象与内存",
            },
            "ticket": {
                "states": ["queued", "running", "done", "error", "timeout_pending"],
                "pending": "排队或硬超时的调用返回 isError=true，structuredContent 带 ok=false、"
                           "state 与 ticket；不要重发，用 aio_task_result(ticket) 取完整结果",
                "cancel": "aio_cancel(ticket) 只能取消仍在排队的任务；已在执行的不可取消",
                "timeout_pending": "硬超时只代表本次等待结束，不代表上游已取消；"
                                   "迟到结果由 aio_task_result 补取",
                "late_result": "aio_task_result 会先补取读线程暂存的迟到响应，补到即回填为 done 或 error",
            },
            "results": {
                "tools_call": "result.content[].text 是预览；完成态的结果 JSON 预览截断到 1200 字符",
                "full_result": "aio_task_result(ticket, offset, limit) 不截断、可分段；"
                               "structuredContent 含 total_chars / offset / returned_chars / more / next_offset",
                "structured_content": "成功与失败都带 structuredContent；"
                                      "失败时 structuredContent.error 是统一错误信封",
            },
            "errors": {
                "envelope_fields": ["code", "severity", "rule", "message", "tool", "upstream",
                                    "client_name", "client_version", "cause", "raw", "ts",
                                    "trace_id", "log", "retryable", "suggestion"],
                "codes": ["INTERNAL_ERROR", "INVALID_PARAMS", "UNKNOWN_TOOL", "UPSTREAM_DISABLED",
                          "UPSTREAM_NOT_READY", "UPSTREAM_DOWN", "UPSTREAM_ERROR", "AUTH_INVALID",
                          "MUTEX_BUSY", "CANCELLED", "PROCESS_ERROR"],
                "jsonrpc_codes": {"-32600": "invalid request / invalid request method",
                                  "-32601": "unsupported method",
                                  "-32602": "params 不是对象，或 resources/read 的 uri 未知",
                                  "-32603": "tools/call 内部异常",
                                  "-32000": "admin/* 异常或 HTTP 等待超时（error.data.ticket 仍可补取）"},
                "retry": "只有 retryable=true 才原样重试；否则按 suggestion 处理，并用 log.ref 定位 JSONL 行",
            },
            "trust_boundary": {
                "unix": "目录与 socket 权限加内核 peer UID 校验；同 UID 进程可调用 admin/*",
                "http": "可选 HTTP 入口使用共享 Bearer Token，不区分具体调用者；不要暴露到非 loopback 网络",
                "identity": "clientInfo.name / version 只是调用方自报标签；params.actor 不是可信身份",
            },
            "limits": {"global_max_concurrency": self.limits.global_max,
                       "global_basis": self.limits.global_basis,
                       "tools": self.limits.tools,
                       "mutex_groups": self.limits.mutex_groups},
            "process_tools": {"enabled": bool(self.proc_routes), "count": len(self.proc_routes)},
            "upstreams": ups,
        }

    # ---------- 请求分发 ----------
    def process_message(self, req, send, conn_ctx=None):
        if not isinstance(req, dict):
            send({"jsonrpc": "2.0", "id": None,
                  "error": {"code": -32600, "message": "invalid request"}})
            return
        method = req.get("method")
        mid = req.get("id")
        has_id = "id" in req

        def emit(obj):
            # JSON-RPC notification（无 id）不得收到响应；进度通知仍可下发。
            if not has_id and isinstance(obj, dict) and "id" in obj:
                return
            send(obj)

        params = req.get("params")
        if params is None:
            params = {}
        if not isinstance(params, dict):
            # 2026-12-04 终审：这一处比 handle_call 更早拦截，必须同样写日志，
            # 否则 params 非对象的请求在 JSONL 里完全查不到（既无 tool_call 也无 tool_error）。
            self._reject_params(emit, mid, "params must be an object",
                                client_name=(conn_ctx or {}).get("client_name"))
            return
        if not isinstance(method, str) or not method:
            emit({"jsonrpc": "2.0", "id": mid,
                  "error": {"code": -32600, "message": "invalid request method"}})
            return
        if method in ("tools/list", "tools/call", "ping",
                      "resources/list", "resources/read") and conn_ctx is not None:
            # shim 重连后可能不再发 initialize；首次真实 MCP 请求也证明连接活跃。
            # 协议名仍未知时才用对端 App 兜底；已自报的脚本/探针身份绝不覆盖。
            if conn_ctx.get("client_name") in (None, "", "unknown"):
                app_name = self._client_app_name(conn_ctx.get("peer_pid"))
                if app_name:
                    conn_ctx["client_name"] = app_name
                    conn_ctx["identity_source"] = "process"
            conn_ctx.setdefault("initialized_at", time.time())
            self._register_active_client(conn_ctx)
        if method == "initialize":
            info = params.get("clientInfo") or {}
            if not isinstance(info, dict):
                info = {}
            if conn_ctx is not None:
                raw_name = str(info.get("name") or "").strip()
                conn_ctx["client_name"] = raw_name or "unknown"
                conn_ctx["client_version"] = str(info.get("version") or "")
                conn_ctx["identity_source"] = "clientInfo" if raw_name else "unknown"
                conn_ctx["initialized_at"] = time.time()
                self._register_active_client(conn_ctx)
            pv = params.get("protocolVersion")
            # 2026-12-04 审查 A2：不再无脑回显——见 SUPPORTED_PROTOCOL_VERSIONS 注释。
            # 用 max() 取兜底版而非下标，元组顺序调整不影响语义。
            if pv not in SUPPORTED_PROTOCOL_VERSIONS:
                pv = max(SUPPORTED_PROTOCOL_VERSIONS)
            emit({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": pv,
                "capabilities": {
                    # 2026-12-16 修复 F3：工具清单会在上游就绪/启停与开关变化时改变，
                    # 声明 listChanged=true 并在变化时发 notifications/tools/list_changed，
                    # 客户端据此刷新，不再把旧工具名当 unknown tool 永久拉黑。
                    "tools": {"listChanged": True},
                    "resources": {"listChanged": False, "subscribe": False},
                },
                "serverInfo": {"name": "aio-mcp-server", "version": VERSION},
                "instructions": self.usage_instructions(),
            }})
        elif method == "notifications/initialized":
            return
        elif method == "notifications/cancelled":
            # 2026-12-04 审查 A3：下游→中枢方向的取消此前与 initialized 混在一支被静默
            # 丢弃，排队中的 job 照跑、照占并发。协议语义：按 requestId 撤掉尚未开跑的
            # 请求。running 的不动——上游已在执行，强杀会让上游连接脏，只回收排队位。
            if not isinstance(params, dict):
                return
            rid = params.get("requestId")
            # 协议里 requestId 是 str/int；bool 是 int 子类，显式排除；非法类型一律忽略。
            if isinstance(rid, bool) or not isinstance(rid, (str, int)):
                return
            reason = params.get("reason")
            # 2026-12-13 审查 L10：unix 连接与带会话头的 HTTP 请求都按
            # 连接/会话限定范围；裸 POST（无会话）保持 None → 全局语义。
            conn_id = None
            if conn_ctx:
                if conn_ctx.get("transport") == "unix":
                    conn_id = conn_ctx.get("connection_id")
                elif conn_ctx.get("session_id"):
                    conn_id = conn_ctx.get("connection_id")
            job = self.scheduler.cancel_by_request_id(rid, connection_id=conn_id)
            if job is not False:
                self.logger.log(f"cancel downstream rid={rid} ticket={job.ticket} "
                                f"tool={job.tool} upstream={job.pool.name} "
                                f"reason={reason or '-'}")
            return
        elif method == "ping":
            emit({"jsonrpc": "2.0", "id": mid, "result": {}})
        elif method == "tools/list":
            emit({"jsonrpc": "2.0", "id": mid,
                  "result": {"tools": self.tools_list()}})
        elif method == "tools/call":
            # 2026-12-16 修复 F1：单连接在途调用准入。超限立即拒绝（不建 job），
            # 由客户端自行退避；否则线程与队列可被单连接无限放大。
            slots = (conn_ctx or {}).get("call_slots")
            if slots is not None and not slots.acquire(blocking=False):
                self.logger.log(f"reject call: inflight limit "
                                f"{self.max_inflight_calls} reached")
                emit({"jsonrpc": "2.0", "id": mid, "error": {
                    "code": -32000,
                    "message": (f"too many concurrent calls on this connection "
                                f"(limit {self.max_inflight_calls}); retry later"),
                    "data": {"retryable": True}}})
                return

            def run_call():
                try:
                    self.handle_call(req, emit, conn_ctx)
                except Exception as e:
                    emit({"jsonrpc": "2.0", "id": mid, "error": {
                        "code": -32603,
                        "message": f"{type(e).__name__}: {e}"}})
                finally:
                    if slots is not None:
                        try:
                            slots.release()
                        except ValueError:
                            pass
            threading.Thread(target=run_call, daemon=True).start()
        elif method == "resources/list":
            emit({"jsonrpc": "2.0", "id": mid,
                  "result": {"resources": self.resources_list()}})
        elif method == "resources/read":
            try:
                result = self.resources_read(params)
            except ValueError as e:
                emit({"jsonrpc": "2.0", "id": mid,
                      "error": {"code": -32602, "message": str(e)}})
            else:
                emit({"jsonrpc": "2.0", "id": mid, "result": result})
        elif method.startswith("admin/"):
            if method not in ("admin/status", "admin/tools"):
                self.logger.log(f"admin {method}")
            try:
                config_write_methods = {
                    "admin/set_queue", "admin/set_display_name", "admin/set_enabled",
                    "admin/tool_switches", "admin/set_tool_enabled",
                    "admin/set_tools_enabled", "admin/set_upstream_tools_enabled",
                    "admin/set_tool_limit", "admin/set_error_policy", "admin/kill_switch",
                    "admin/remove_upstream", "admin/set_static_token",
                }
                if method in config_write_methods:
                    with self._get_config_lock():
                        result = self._admin(method, params, conn_ctx)
                else:
                    result = self._admin(method, params, conn_ctx)
                emit({"jsonrpc": "2.0", "id": mid, "result": result})
            except Exception as e:
                emit({"jsonrpc": "2.0", "id": mid,
                      "error": {"code": -32000,
                                "message": f"{type(e).__name__}: {e}"}})
        else:
            emit({"jsonrpc": "2.0", "id": mid,
                  "error": {"code": -32601,
                            "message": f"unsupported {method}"}})

    def dispatch_sync(self, req, on_notification=None, conn_ctx=None):
        """HTTP 传输用：只等与请求 id 匹配的终答；进度通知交给调用方实时下发。"""
        if not isinstance(req, dict):
            return {"jsonrpc": "2.0", "id": None,
                    "error": {"code": -32600, "message": "invalid request"}}
        mid = req.get("id")
        if "id" not in req:
            self.process_message(req, lambda obj: None, conn_ctx)
            return None
        out = queue.Queue(maxsize=1)
        done = threading.Event()
        last_ticket = {"v": None}

        def send(obj):
            if not isinstance(obj, dict):
                return
            if obj.get("id") == mid and ("result" in obj or "error" in obj):
                if not done.is_set():
                    done.set()
                    out.put(obj)
            elif "method" in obj:
                params = obj.get("params")
                if isinstance(params, dict):
                    # 票据在 params._meta.ticket（与 make_notify 发出的结构一致），
                    # 顶层 params.ticket 只当旧格式兼容。
                    tk = None
                    meta = params.get("_meta")
                    if isinstance(meta, dict):
                        tk = meta.get("ticket")
                    if not isinstance(tk, int):
                        tk = params.get("ticket")
                    if isinstance(tk, int):
                        last_ticket["v"] = tk
                if on_notification is not None:
                    try:
                        on_notification(obj)
                    except Exception as e:
                        # 2026-12-04 交叉审查 N2：进度推送失败不再静默——
                        # 客户端断流等场景要在日志里可查，但不影响终答等待。
                        self.logger.log(f"notification send failed: "
                                        f"{type(e).__name__}: {e}")

        started_at = time.time()
        self.process_message(req, send, conn_ctx)
        try:
            return out.get(timeout=self.wait_limit + 10)
        except queue.Empty:
            err = {"code": -32000, "message": "timeout"}
            # F9：HTTP 超时不能丢 ticket；带上它，调用方仍可用 aio_task_result 补取。
            tk = last_ticket["v"]
            if tk is None:
                # 客户端没给 progressToken 时中枢不发进度通知，票据无处可取；
                # 退回到任务表里找这次调用（唯一候选才认）。
                tk = _pending_ticket_for(started_at,
                                        (conn_ctx or {}).get("client_name"))
            if tk is not None:
                err["data"] = {
                    "ticket": tk,
                    "hint": "调用仍在执行；可用 aio_task_result 按 ticket 取回完整结果",
                }
            return {"jsonrpc": "2.0", "id": mid, "error": err}

    # ---------- 鉴权与工具上限 ----------
    AUTH_INTENT_TIMEOUT = 600

    def _note_confirmed_auth_failure(self, up, error, recovery_generation=None):
        """记录可阻断 OAuth 调用的强证据；普通工具/参数错误不改变授权状态。

        recovery_generation 来自请求入队时的授权代次。授权/重载完成后，
        恢复前发出的旧请求即使迟到 401，也不能污染新一代的可用状态。
        """
        if not up.spec.get("oauth") or not _is_confirmed_auth_failure(error):
            return False
        with self.auth_state_lock:
            current_generation = self.auth_recovery_generations.get(up.raw_name, 0)
            if (recovery_generation is not None
                    and recovery_generation != current_generation):
                return False
            self.auth_failures[up.raw_name] = {
                "reason": f"真实调用鉴权失败：{str(error)[:200]}",
                "at": time.time()}
            return True

    def _clear_auth_failure_after_recovery(self, provider):
        with self.auth_state_lock:
            self.auth_failures.pop(provider, None)
            self.auth_recovery_generations[provider] = (
                self.auth_recovery_generations.get(provider, 0) + 1)

    def _clear_auth_failure_if_current(self, provider, generation):
        with self.auth_state_lock:
            if generation != self.auth_recovery_generations.get(provider, 0):
                return False
            self.auth_failures.pop(provider, None)
            return True

    def _auth_snapshot(self, up):
        cfg = up.spec.get("oauth") or {}
        snap = {"required": bool(cfg), "state": "not_required", "usable": True,
                "missing": None, "expires_at": None, "seconds_left": None,
                "has_refresh_token": False, "scopes": cfg.get("scopes") or [],
                "pending": False, "last_error": None, "last_error_at": None}
        if not cfg:
            return snap
        # 2026-12-13 审查 M8：授权记录库损坏时向 GUI 明示（含隔离备份路径），
        # 不再让授权状态无声消失。
        corrupt = getattr(getattr(self.oauth, "records", None), "corrupt_info", None)
        if corrupt:
            snap["store_corrupt"] = corrupt
            # 2026-12-13 复审 R2：裁决要求写 auth_record_corrupt 结构化日志。
            # 按「本次隔离的备份路径」去重：清掉后再次损坏会重新记一条。
            key = corrupt.get("backup") or corrupt.get("path")
            if getattr(self, "_auth_corrupt_logged", None) != key:
                self._auth_corrupt_logged = key
                try:
                    self.logger.emit("auth_record_corrupt",
                                     code="AUTH_STORE_CORRUPT",
                                     path=corrupt.get("path"),
                                     backup=corrupt.get("backup"),
                                     error=corrupt.get("error"))
                except Exception:
                    pass
        intent = self.auth_intent.get(up.raw_name)
        if intent and time.time() - intent.get("since", 0) > self.AUTH_INTENT_TIMEOUT:
            self.auth_intent.pop(up.raw_name, None)
            self.auth_failures[up.raw_name] = {
                "reason": "授权超时，已回到关闭", "at": time.time()}
            intent = None
        st = self.oauth.status(up.raw_name)
        state = st.get("state")
        missing = None
        if state == "unauthorized":
            missing = "尚未授权，需要完成 OAuth 授权"
        elif state == "needs_reauth":
            missing = "授权已失效，需要重新授权"
        elif state == "expiring":
            missing = "访问令牌即将过期，将自动刷新"
        snap.update(st)
        fail = self.auth_failures.get(up.raw_name)
        # 2026-12-05：usable 必须反映真实结果——授权记录说 authorized，但真实调用
        # 已返回 401（auth_failures 有真实探测失败）时，usable 一律 false，状态不许骗人。
        snap.update({"state": state,
                     "usable": (state in ("authorized", "expiring")
                                and fail is None
                                and not snap.get("store_corrupt")),
                     "missing": missing, "pending": bool(self.auth_intent.get(up.raw_name)),
                     "last_error": fail.get("reason") if fail else None,
                     "last_error_at": fail.get("at") if fail else None})
        return snap

    def _upstream_status(self, up):
        auth = self._auth_snapshot(up)
        return {"upstream": up.name, "raw_name": up.raw_name,
                "enabled": up.enabled, "ready": up.ready,
                "usable": bool(up.enabled and up.ready and auth["usable"]),
                "auth": auth}

    def _enable_after_auth(self, provider):
        up = next((u for u in self.upstreams if u.raw_name == provider), None)
        self.auth_intent.pop(provider, None)
        if up is None:
            return False
        up.enabled = True
        up.spec["enabled"] = True
        # 2026-12-04：授权后重新启用同样要复位 stopping。
        up.resume()
        ok = up.start_once()
        if ok:
            self.auth_failures.pop(provider, None)
            self.logger.log(f"auth enable up={up.name} ok=True")
        else:
            up.enabled = False
            up.spec["enabled"] = False
            up.stop()
            # OAuth 已完成；启动失败属于进程/配置问题，不写成令牌失效。
            self.auth_failures.pop(provider, None)
            self.logger.log(f"auth enable up={up.name} ok=False")
        self.save_config()
        return ok

    def _finish_oauth_reload(self, provider):
        """OAuth 完成后按授权意图决定是否启用，并重建已运行进程的环境。

        返回 dict：enable_requested 区分是否为启用流程，ok 表示目标进程是否
        已就绪，retry_scheduled 表示是否确有后台重试。单纯重新授权不改变
        enabled；进程启动失败不写成 OAuth 失效，避免恢复后仍被鉴权门锁住。
        """
        # 与 admin/kill_switch 共用管理写锁：回调判定、启用/回滚、配置保存和
        # 全局停机闸必须在同一临界区内，否则回调可以在 kill switch 之后把上游拉起。
        with self._get_config_lock():
            intent = provider in self.auth_intent
            if self.kill_switch:
                # 全局停机闸已开：授权令牌可以保存，但禁止据此启用/启动上游。
                self.auth_intent.pop(provider, None)
                up = next((u for u in self.upstreams if u.raw_name == provider), None)
                if up is not None:
                    up.enabled = False
                    up.spec["enabled"] = False
                    up.stop("KILL_SWITCH")
                self.save_config()
                self.logger.log(f"auth reload blocked by kill switch up={provider}")
                return {"enable_requested": intent, "ok": False,
                        "retry_scheduled": False, "blocked_by_kill_switch": True}
            if intent:
                # 新令牌已经由 oauth.finish 保存；推进恢复代次，隔离旧在途响应。
                self._clear_auth_failure_after_recovery(provider)
                ok = self._enable_after_auth(provider)
                # 启动失败时 _enable_after_auth 已按既有语义回滚为停用并 stop，
                # 不能再调用会被 stopping 拒绝的 retry_async，也不能假称会自动重试。
                return {"enable_requested": True, "ok": ok, "retry_scheduled": False}
            up = next((u for u in self.upstreams if u.raw_name == provider), None)
            if up is not None and up.enabled:
                self._clear_auth_failure_after_recovery(provider)
                # start_once() 内部会先杀旧进程，再用最新钥匙串重建 env。
                up.resume()
                ok = up.start_once()
                retry_scheduled = False
                if not ok:
                    # 进程启动失败不是 OAuth 失效；ready=false 已独立反映不可用。
                    retry_scheduled = bool(up.retry_async())
                return {"enable_requested": False, "ok": ok,
                        "retry_scheduled": retry_scheduled}
            self._clear_auth_failure_after_recovery(provider)
            return {"enable_requested": False, "ok": True, "retry_scheduled": False}

    def _error_policy(self):
        p = self.cfg.get("error_policy") or {}
        try:
            thr = int(p.get("consecutive_failure_threshold", 3))
        except (TypeError, ValueError):
            thr = 3
        return {"consecutive_failure_threshold": max(1, thr)}

    def _note_failure(self, tool, code, ts):
        """单次失败记 warning；连续失败达阈值/整链故障记 error。返回 (severity, rule)。"""
        thr = self._error_policy()["consecutive_failure_threshold"]
        if code in ("TOOL_DISABLED", "UPSTREAM_DISABLED", "UNKNOWN_TOOL", "MUTEX_BUSY"):
            return "warning", code
        with self.health_lock:
            h = self.tool_health.setdefault(tool or "unknown", {
                "consecutive_failures": 0, "total_failures": 0,
                "last_error_code": None, "last_failure_at": None,
                "last_success_at": None})
            h["consecutive_failures"] += 1
            h["total_failures"] += 1
            h["last_error_code"] = code
            h["last_failure_at"] = ts
            n = h["consecutive_failures"]
        if code in ("UPSTREAM_DOWN", "AUTH_INVALID", "AUTH_REQUIRED",
                    "SCHEDULER_ERROR", "INTERNAL_ERROR"):
            return "error", code
        if n >= thr:
            return "error", "CONSECUTIVE_FAILURES"
        return "warning", "SINGLE_CALL_FAILURE"

    def _note_success(self, tool):
        with self.health_lock:
            h = self.tool_health.get(tool or "unknown")
            if h:
                h["consecutive_failures"] = 0
                h["last_success_at"] = _dt.datetime.now().astimezone().isoformat(
                    timespec="milliseconds")

    def _health(self):
        thr = self._error_policy()["consecutive_failure_threshold"]
        reasons = []
        for u in self.upstreams:
            if not u.enabled:
                continue
            if not u.ready:
                reasons.append({"code": "UPSTREAM_NOT_READY", "severity": "warning",
                                "upstream": u.name})
            if u.spec.get("oauth"):
                a = self._auth_snapshot(u)
                if not a["usable"]:
                    reasons.append({"code": "AUTH_INVALID", "severity": "error",
                                    "upstream": u.name,
                                    "detail": a.get("missing")})
        with self.health_lock:
            for t, h in self.tool_health.items():
                if h["consecutive_failures"] >= thr:
                    reasons.append({"code": "CONSECUTIVE_FAILURES",
                                    "severity": "error", "tool": t,
                                    "count": h["consecutive_failures"],
                                    "threshold": thr})
        status = ("error" if any(r["severity"] == "error" for r in reasons)
                  else ("warning" if reasons else "ok"))
        return {"status": status, "reasons": reasons,
                "policy": self._error_policy()}

    def _client_stats(self, client_filter=None, include_history=False):
        """按 initialize 上报的 clientInfo 聚合调用次数/失败数/最近活跃时间。"""
        agg = {}
        since = "" if include_history else self.started_at_iso
        log_dir = os.path.dirname(self.logger._path())
        _files = [self.logger._path()]
        _today = _dt.date.today()
        for i in range(1, 15):
            p = os.path.join(log_dir, "aio-mcp-%s.log" % (
                _today - _dt.timedelta(days=i)).strftime("%Y%m%d"))
            if os.path.exists(p):
                _files.append(p)
        for path in _files:
            if "legacy" in os.path.basename(path):
                continue
            try:
                fh = open(path, encoding="utf-8")
            except OSError:
                continue
            with fh:
                for line in fh:
                    is_call = '"event":"tool_call"' in line
                    is_err = '"event":"tool_error"' in line
                    if not (is_call or is_err):
                        continue
                    try:
                        o = json.loads(line)
                    except Exception:
                        continue
                    if since and (o.get("ts") or "") < since:
                        continue
                    cn = o.get("client_name") or "unknown"
                    if client_filter and cn != client_filter:
                        continue
                    st = agg.setdefault(cn, {
                        "client_name": cn, "calls": 0, "failures": 0,
                        "errors": 0, "last_active": None, "versions": []})
                    if is_call:
                        st["calls"] += 1
                        if o.get("status") == "error":
                            st["failures"] += 1
                    elif o.get("severity") == "error":
                        st["errors"] += 1
                    ver = o.get("client_version") or ""
                    if ver and ver not in st["versions"]:
                        st["versions"].append(ver)
                    ts = o.get("ts")
                    if ts and (st["last_active"] is None or ts > st["last_active"]):
                        st["last_active"] = ts
        return {"since": since or None, "filter": client_filter,
                "clients": sorted(agg.values(), key=lambda x: x["client_name"])}

    def _tool_limit_info(self, raw):
        name, _ = self.resolve_tool_alias(str(raw or ""))
        owner = self.tool_owner(name)
        if owner is None:
            raise ValueError(f"unknown tool {raw}")
        pool = None
        if owner == "process":
            pool = self.process_pool
        elif owner != "native":
            pool = next((u for u in self.upstreams if u.name == owner), None)
        up_limit = (self.limits.global_max if pool is None
                    else self.limits.upstream_limit(pool))
        spec = self.limits.tools.get(name) or {}
        configured = int(spec.get("max_concurrency", 0) or 0)
        p95_ms = None
        if pool is not None and hasattr(pool, "routes"):
            native = pool.routes.get(name)
            if native:
                sec, estimated = pool.quantile_for(native, 0.95)
                p95_ms = round(sec * 1000, 1) if not estimated else None
        return {"tool": name, "owner": owner, "configured": configured,
                "inherit": configured <= 0,
                "effective": self.limits.tool_limit(name, up_limit),
                "upstream_limit": up_limit, "global_max": self.limits.global_max,
                "clamped": configured > up_limit if configured > 0 else False,
                "measured_p95_ms": p95_ms, "basis": spec.get("basis") or ""}

    @staticmethod
    def _admin_actor(conn_ctx):
        """审计主体只取传输层已认证事实，不取 params.actor 或 clientInfo。

        Unix socket 在 accept 时由内核 getpeereid 得到 UID；HTTP Bearer 只证明
        持有共享令牌，不证明具体操作者，故统一记为 token。客户端自报名称仅作
        展示标签，不能伪造审计主体。
        """
        ctx = conn_ctx or {}
        uid = ctx.get("peer_uid")
        if isinstance(uid, int) and not isinstance(uid, bool):
            return f"uid:{uid}"
        if ctx.get("transport") == "http":
            return "bearer-token"
        return "local-unknown"

    def _set_tool_limit(self, params, actor=None):
        raw = params.get("tool") or params.get("name")
        name, _ = self.resolve_tool_alias(str(raw or ""))
        owner = self.tool_owner(name)
        if owner is None:
            raise ValueError(f"unknown tool {raw}")
        try:
            requested = int(params.get("max_concurrency"))
        except (TypeError, ValueError):
            raise ValueError("max_concurrency 必须是整数")
        if requested < 0:
            raise ValueError("max_concurrency 必须 >= 0（0 = 继承上游）")
        info = self._tool_limit_info(name)
        old, up_limit = info["configured"], info["upstream_limit"]
        effective = up_limit if requested == 0 else min(requested, up_limit)
        clamped = requested > up_limit
        actor = actor or AioServer._admin_actor(None)
        tools = self.cfg.setdefault("limits", {}).setdefault("tools", {})
        entry = tools.get(name) or {}
        if not isinstance(entry, dict):
            entry = {"max_concurrency": entry}
        entry["max_concurrency"] = requested
        entry["basis"] = str(params.get("basis") or (
            f"admin set {time.strftime('%Y-%m-%d %H:%M:%S')} actor={actor} "
            f"old={old} new={requested} effective={effective}"
            + (f" clamped_to={up_limit}" if clamped else "")))
        tools[name] = entry
        self.limits.tools[name] = {"max_concurrency": requested,
                                   "basis": entry["basis"]}
        self.scheduler.refresh()
        saved = self.save_config()
        self.logger.log(f"admin set_tool_limit tool={name} actor={actor} "
                        f"old={old} new={requested} effective={effective} "
                        f"upstream={up_limit} clamped={clamped}")
        out = self._tool_limit_info(name)
        out.update({"requested": requested, "clamped": clamped,
                    "clamped_to": up_limit if clamped else None,
                    # 成功不返回提示文案：GUI 只在被钳制时展示说明，
                    # 否则每次改并发都会在工具行下留一行「已生效：N」。
                    "message": (f"请求 {requested}，已被钳到 {up_limit}（上游上限）"
                                if clamped else "")})
        if not saved[0]:
            out["persisted"] = False
            out["persist_error"] = saved[1]
        return out

    def register_client_sender(self, connection_id, send):
        """登记 Unix 连接的发送端，供工具清单变更广播（2026-12-16 修复 F3）。"""
        if not connection_id or send is None:
            return
        with self.client_senders_lock:
            self.client_senders[connection_id] = send

    def unregister_client_sender(self, connection_id):
        if not connection_id:
            return
        with self.client_senders_lock:
            self.client_senders.pop(connection_id, None)

    def notify_tools_changed(self, reason=""):
        """工具清单实际变化时广播 notifications/tools/list_changed。

        2026-12-16 修复 F3：对外工具名由 _rebuild_exposed_tools 按 upstream 顺序
        重算，运行期（上游就绪/停用、工具开关）都可能换名或增删；原先 initialize
        还声明 listChanged=false，客户端只能靠重连刷新，期间旧名一律 unknown tool。
        这里按「当前可见工具名集合」做指纹，无变化不广播，避免每次重建都刷屏。
        返回是否真的广播了。
        """
        try:
            fp = tuple(sorted(t.get("name", "") for t in self.tools_list()))
        except Exception:
            return False
        with self.tools_fp_lock:
            if fp == self._tools_fingerprint:
                return False
            self._tools_fingerprint = fp
            with self.client_senders_lock:
                senders = list(self.client_senders.items())
        note = {"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}
        sent = 0
        for _cid, send in senders:
            try:
                send(note)
                sent += 1
            except Exception:
                pass
        if sent:
            self.logger.log(f"tools/list_changed reason={reason} "
                            f"clients={sent} tools={len(fp)}")
        return bool(sent)

    def _register_active_client(self, conn_ctx):
        conn_ctx.setdefault("initialized_at", time.time())
        conn_ctx.setdefault("connection_id", uuid.uuid4().hex)
        with self.active_clients_lock:
            self.active_clients[conn_ctx["connection_id"]] = dict(conn_ctx)

    def _unregister_active_client(self, conn_ctx):
        connection_id = (conn_ctx or {}).get("connection_id")
        if not connection_id:
            return
        with self.active_clients_lock:
            self.active_clients.pop(connection_id, None)

    def _client_app_name(self, pid):
        """从 peer 进程及其父链提取 .app 名；不返回完整命令行。"""
        if not pid:
            return None
        # 2026-12-23 F-04：读/写/逐出共用一把锁；逐出用新字典一次性替换，
        # 避免并发修改字典触发 RuntimeError，也防止扫描期间写入落到旧字典。
        lock = getattr(self, "_client_app_cache_lock", None)
        if lock is None or not hasattr(self, "_client_app_cache"):
            with AioServer._client_app_cache_init_lock:
                if not hasattr(self, "_client_app_cache"):
                    self._client_app_cache = {}
                if getattr(self, "_client_app_cache_lock", None) is None:
                    self._client_app_cache_lock = threading.Lock()
            lock = self._client_app_cache_lock
        now = time.time()
        with lock:
            cache = self._client_app_cache
            # P3-e（2026-12-22）：缓存只写不清会随 pid 换代缓慢膨胀；超 512 条时惰性逐出过期项
            if len(cache) > 512:
                cache = {k: v for k, v in cache.items() if now - v[0] < 120}
                self._client_app_cache = cache
            cached = cache.get(pid)
            if cached and now - cached[0] < 120:
                return cached[1]
        current = pid
        result = None
        try:
            for _ in range(5):
                proc = subprocess.run(
                    ["/bin/ps", "-p", str(current), "-o", "ppid=,command="],
                    capture_output=True, text=True, timeout=1,
                    env=_strip_secret_env(os.environ.copy()))
                line = proc.stdout.strip()
                if not line:
                    break
                m = re.search(r"(/.*?\.app)/Contents/", line)
                if m:
                    result = os.path.splitext(os.path.basename(m.group(1)))[0]
                    break
                parts = line.split(None, 1)
                if not parts or not parts[0].isdigit():
                    break
                ppid = int(parts[0])
                if ppid <= 1 or ppid == current:
                    break
                current = ppid
        except Exception:
            result = None
        with lock:
            # 重新取当前字典：扫描期间别的线程可能已替换逐出快照。
            self._client_app_cache[pid] = (now, result)
        return result

    def _active_client_rows(self):
        rows = []
        with self.active_clients_lock:
            items = list(self.active_clients.values())
        for ctx in items:
            raw = ctx.get("client_name") or "unknown"
            app = self._client_app_name(ctx.get("peer_pid"))
            source = ctx.get("identity_source") or (
                "clientInfo" if raw != "unknown" else "unknown")
            rows.append({
                "client_name": raw,
                "client_version": ctx.get("client_version") or "",
                "peer_pid": ctx.get("peer_pid"),
                "app_name": app,
                # clientInfo=协议自报；process=协议名缺失时的 App 进程兜底。
                # app_name 始终可用于交叉核对，但不覆盖更可信的自报身份。
                "identity_source": source,
                "transport": ctx.get("transport") or "unix",
                "initialized_at": ctx.get("initialized_at"),
            })
        return rows

    # ---------- GUI 管理接口 ----------
    def _admin(self, method, params, conn_ctx=None):
        actor = AioServer._admin_actor(conn_ctx)
        if method == "admin/status":
            ups = []
            for u in self.upstreams:
                ups.append({
                    "name": u.name, "raw_name": u.raw_name,
                    "display_name": u.display_name,
                    "enabled": u.enabled, "ready": u.ready,
                    "tools": len(u.routes), "mode": u.queue_mode,
                    "max_concurrency": u.max_concurrency,
                    "timeout_sec": u.queue_timeout, "priority": u.queue_priority,
                    "qlen": len(u.waiting), "active": len(u.active_jobs),
                    "transport": u.transport,
                })
            oauth = {}
            for u in self.upstreams:
                if u.spec.get("oauth"):
                    oauth[u.name] = self.oauth.status(u.raw_name)
            released = self.status_file_data()
            return {
                "pid": os.getpid(), "socket": self.sock_path,
                "http": self.http_address(),
                "upstreams": ups, "oauth": oauth,
                "tools_total": len(self.tools_list()),
                "tools_disabled": len(self.disabled_tools),
                "kill_switch": self.kill_switch,
                "health": self._health(),
                "macos": released.get("macos"),
                "server_version": VERSION,
                "global_max_concurrency": self.limits.global_max,
                "process_qlen": len(self.process_pool.waiting),
                "process_active": len(self.process_pool.active_jobs),
                "active_clients": self._active_client_rows(),
                "mutex_groups": {g: {"tools": s["tools"], "basis": s["basis"]}
                                 for g, s in self.limits.mutex_groups.items()},
            }
        if method == "admin/tools":
            groups = {}
            seen = set()
            # 2026-12-04 审查 A5：管理面补 owner 与上游就绪标记（只增字段不改语义），
            # GUI 据此区分"工具存在但上游掉线"。IDE 可见性过滤仍在 tools_list 原逻辑。
            ups_by_name = {u.name: u for u in self.upstreams}
            # 管理面始终返回全部工具（含已关闭项），IDE 的 tools/list 仍按开关过滤。
            candidates = [(t["name"], t.get("description", ""))
                          for t in self.tools_list(ignore_switches=True)]
            # 停用/未就绪上游不会进入 tools_list；仍列出它们已发现的工具，便于重新启用。
            for u in self.upstreams:
                for exposed, t in getattr(u, "exposed_tools", []):
                    candidates.append((exposed, t.get("description", "")))
            for name in sorted(self.disabled_tools):
                candidates.append((name, ""))
            for raw_name, description in candidates:
                name, _ = self.resolve_tool_alias(raw_name)
                if name in seen:
                    continue
                owner = self.tool_owner(name)
                if owner is None:
                    # 已彻底消失的历史开关只保留在配置里，不能让整个管理页报错。
                    continue
                seen.add(name)
                limit_info = self._tool_limit_info(name)
                groups.setdefault(owner, []).append({
                    "name": name,
                    "description": description,
                    "enabled": name not in self.disabled_tools,
                    "effective_limit": limit_info["effective"],
                    "configured_limit": limit_info["configured"],
                    "owner": owner,
                    "upstream_ready": tool_upstream_ready(
                        owner, ups_by_name, self.process_pool),
                })
            return {"groups": groups, "disabled": sorted(self.disabled_tools)}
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
                up.queue_priority = normalize_priority(q["priority"], default=up.queue_priority)
            self.scheduler.refresh()
            up.spec["queue"] = {
                "mode": up.queue_mode,
                "max_concurrency": up.max_concurrency,
                "timeout_sec": up.queue_timeout,
                "priority": up.queue_priority,
            }
            self.logger.log(f"admin set_queue up={up.name} mode={up.queue_mode} "
                            f"conc={up.max_concurrency}")
            return _persist_result(self, {"upstream": up.name,
                                  "queue": up.spec["queue"]})
        if method == "admin/set_display_name":
            up = self._find_upstream(params.get("upstream"))
            raw = params.get("display_name")
            if not isinstance(raw, str):
                raise ValueError("display_name must be a non-empty string")
            name = raw.strip()
            if not (1 <= len(name) <= 40):
                raise ValueError("display_name length must be 1-40 after strip")
            up.display_name = name
            up.spec["display_name"] = name
            self.logger.log(f"admin set_display_name up={up.name} name={name}")
            return _persist_result(self, {"upstream": up.name,
                                  "display_name": up.display_name})
        if method == "admin/set_enabled":
            up = self._find_upstream(params.get("upstream"))
            enabled = bool(params.get("enabled"))
            if enabled and self.kill_switch:
                # kill switch 是全局闸：开着的时候不允许单独启用上游，
                # 否则 GUI 的单上游开关可以绕过全局闸把上游拉起来。
                self.logger.log(f"admin enable refused: kill switch on up={up.name}")
                return {"upstream": up.name, "enabled": False, "ready": up.ready,
                        "auth_required": False, "auth": self._auth_snapshot(up),
                        "kill_switch": True,
                        "message": "全局 kill switch 已开启，无法单独启用上游"}
            if enabled and up.enabled:
                # 2026-12-13 审查 M11：已启用且令牌临近过期的上游，set_enabled
                # 顺带刷新并重载进程（stdio 令牌经 env 注入，只在启动时读一次；
                # 不重载的话新令牌不会生效，直至下次崩溃重启）。
                auth = self._auth_snapshot(up)
                reloaded = False
                if auth["required"] and auth["state"] == "expiring":
                    if up.busy:
                        # 2026-12-13 复审 R3：在途调用中不重载——start_once 会先杀旧进程，
                        # 打断正在执行的调用。等空闲后由巡检按基线重载。
                        self.logger.log(f"admin enable reload deferred (busy) up={up.name}")
                    else:
                        try:
                            self.oauth.refresh(up.raw_name)
                            up.resume()
                            reloaded = up.start_once()
                            if reloaded:
                                up.oauth_reload_at = float(
                                    (self.oauth.records.get(up.raw_name) or {})
                                    .get("updated_at") or 0)
                            else:
                                up.retry_async("admin enable reload failed")
                        except Exception as e:
                            self.logger.log(f"admin enable reload fail up={up.name}: "
                                            f"{type(e).__name__}")
                            up.retry_async("admin enable reload error")
                resp = self._upstream_status(up)
                resp["reloaded"] = reloaded
                return _persist_result(self, resp)
            if enabled and not up.enabled:
                auth = self._auth_snapshot(up)
                if auth["required"] and not auth["usable"] and auth["state"] == "expiring":
                    try:
                        self.oauth.refresh(up.raw_name)
                    except Exception:
                        pass
                    auth = self._auth_snapshot(up)
                if auth["required"] and not auth["usable"]:
                    cfg = up.spec.get("oauth") or {}
                    info = self.oauth.begin(up.raw_name, cfg)
                    self.auth_failures.pop(up.raw_name, None)
                    self.auth_intent[up.raw_name] = {"since": time.time()}
                    self._ensure_oauth_callback(up.raw_name, cfg)
                    auth = self._auth_snapshot(up)
                    self.logger.log(f"admin enable up={up.name} auth_required "
                                    f"state={auth['state']}")
                    return {"upstream": up.name, "enabled": up.enabled,
                            "ready": up.ready, "auth_required": True,
                            "auth": auth, "authorize_url": info["authorize_url"],
                            "oauth_state": info["state"],
                            "message": "需要授权：请在浏览器完成登录，成功后开关会自动打开。"}
                up.enabled = True
                up.spec["enabled"] = True
                # 2026-12-04：复位 stopping，watchdog 才能在崩溃后重新拉起。
                up.resume()
                ok = up.start_once()
                if not ok and auth["required"]:
                    up.enabled = False
                    up.spec["enabled"] = False
                    up.stop()
                    # 能走到这里说明 OAuth 状态可用；启动失败不能伪造为鉴权失效。
                    self.auth_failures.pop(up.raw_name, None)
                    saved = self.save_config()
                    resp = {"upstream": up.name, "enabled": False, "ready": False,
                            "auth_required": False, "auth": self._auth_snapshot(up),
                            "message": "上游启动失败，开关已回到关闭；请查看运行日志。"}
                    if not saved[0]:
                        resp["persisted"] = False
                        resp["persist_error"] = saved[1]
                    return resp
                if not ok:
                    up.retry_async()
                self.logger.log(f"admin enable up={up.name} ok={ok}")
            elif not enabled and up.enabled:
                up.enabled = False
                up.spec["enabled"] = False
                # 2026-12-17 修复 F5-E2E：具体原因必须在 stop() 内用它结清排队
                # 任务；原先 stop() 先按 UPSTREAM_DOWN 取消，再 cancel_pool 已晚。
                up.stop("UPSTREAM_DISABLED")
                self.auth_intent.pop(up.raw_name, None)
                self.logger.log(f"admin disable up={up.name}")
            # 2026-12-16 修复 F3：启停上游会增删可见工具，通知客户端刷新。
            self.notify_tools_changed("upstream_enabled")
            return _persist_result(self, self._upstream_status(up))
        if method == "admin/tool_switches":
            items = [{"name": n, "owner": self.tool_owner(n),
                      "enabled": n not in self.disabled_tools}
                     for n in self.all_tool_names()]
            for n in sorted(self.disabled_tools):
                if n not in {x["name"] for x in items}:
                    items.append({"name": n, "owner": self.tool_owner(n), "enabled": False})
            return {"disabled": sorted(self.disabled_tools),
                    "enabled_count": sum(1 for x in items if x["enabled"]),
                    "disabled_count": len(self.disabled_tools),
                    "tools": sorted(items, key=lambda x: x["name"])}
        if method == "admin/set_tool_enabled":
            name = params.get("tool") or params.get("name")
            return self._set_tools_enabled([name], bool(params.get("enabled")))
        if method == "admin/set_tools_enabled":
            tools = params.get("tools") or []
            if isinstance(tools, str):
                tools = [tools]
            return self._set_tools_enabled(tools, bool(params.get("enabled")))
        if method == "admin/set_upstream_tools_enabled":
            up = self._find_upstream(params.get("upstream"))
            return self._set_tools_enabled(sorted(up.routes), bool(params.get("enabled")))
        if method == "admin/schema_stats":
            return self._schema_stats()
        if method in ("admin/upstream_status", "admin/auth_status"):
            name = params.get("upstream") or params.get("provider")
            if name:
                return self._upstream_status(self._find_upstream(name))
            return {"upstreams": [self._upstream_status(u) for u in self.upstreams]}
        if method == "admin/tool_limit":
            return self._tool_limit_info(params.get("tool") or params.get("name"))
        if method == "admin/set_tool_limit":
            return self._set_tool_limit(params, actor=actor)
        if method == "admin/client_stats":
            return self._client_stats(
                params.get("client") or params.get("client_name"),
                bool(params.get("all")))
        if method == "admin/error_policy":
            return self._error_policy()
        if method == "admin/set_error_policy":
            try:
                thr = int(params.get("consecutive_failure_threshold"))
            except (TypeError, ValueError):
                raise ValueError("consecutive_failure_threshold 必须是整数")
            if thr < 1:
                raise ValueError("consecutive_failure_threshold 必须 >= 1")
            p = self.cfg.setdefault("error_policy", {})
            old = p.get("consecutive_failure_threshold", 3)
            p["consecutive_failure_threshold"] = thr
            self.logger.log(f"admin set_error_policy actor={actor} "
                            f"old={old} new={thr}")
            return _persist_result(self, {"consecutive_failure_threshold": thr,
                                  "old": old,
                                  "message": f"阈值已从 {old} 改为 {thr}"})
        if method == "admin/kill_switch":
            if "enabled" not in params:
                return {"enabled": self.kill_switch, "scope": "upstreams",
                        "enabled_upstreams": sum(1 for u in self.upstreams if u.enabled),
                        "ready_upstreams": sum(1 for u in self.upstreams if u.ready)}
            target = bool(params.get("enabled"))
            old = self.kill_switch
            ks_cfg = self.cfg.setdefault("kill_switch", {})
            # 2026-12-13 审查 H2：幂等。重复开启不得再采快照——第一次开启已把
            # 全部上游置 False，第二次再采就是全 False 的快照，关闭后谁也还原不了。
            # target 与现状相同时直接回现状，不做任何 stop/start。
            if target == old:
                return {"enabled": self.kill_switch, "scope": "upstreams",
                        "enabled_upstreams": sum(1 for u in self.upstreams if u.enabled),
                        "ready_upstreams": sum(1 for u in self.upstreams if u.ready),
                        "changed": False, "snapshot_restored": False}
            self.kill_switch = target
            ks_cfg["enabled"] = target
            restored = 0
            if target:
                # 2026-12-04：开启 kill switch 时**先一次性**记下每个上游的原 enabled
                # 状态，关闭时按快照恢复，不再把手工关掉的上游一律复活。
                # 注意 1：快照必须在循环外一次算完。若放进循环体，第 2 轮起算的
                # 是被第 1 轮改成 False 的 enabled，快照恒为全 False，
                # 关闭后所有上游都恢复不了（不可逆单向门）。
                # 注意 2：up.spec 与 cfg["upstreams"][i] 是同一个 dict 对象，
                # 改 spec["enabled"] 会随 save_config 落盘，把用户的原始开关永久
                # 覆盖成关闭。所以这里只改运行时 u.enabled，spec 保持用户原意，
                # 快照另存到 cfg["kill_switch"]["snapshot"] 以便重启后仍可还原。
                self.kill_switch_snapshot = {
                    x.name: bool(x.enabled) for x in self.upstreams}
                ks_cfg["snapshot"] = dict(self.kill_switch_snapshot)
                for u in self.upstreams:
                    u.enabled = False
                    # 2026-12-17 修复 F5-E2E：把 KILL_SWITCH 传进 stop()，
                    # 让排队终答保留具体原因，而不是被 stop 内的默认值覆盖。
                    u.stop("KILL_SWITCH")
            else:
                # 无快照就不擅自改 enabled（可能是重启后接管的中枢）。
                snapshot = self.kill_switch_snapshot or (ks_cfg.get("snapshot") or {})
                if snapshot:
                    for u in self.upstreams:
                        was = bool(snapshot.get(u.name, False))
                        u.enabled = was
                        u.spec["enabled"] = was
                        restored += 1 if was else 0
                    for u in self.upstreams:
                        if u.enabled and not u.ready:
                            # 2026-12-04：复位 stopping 后再拉起，watchdog 才能继续工作。
                            u.resume()
                            if not u.start_once():
                                u.retry_async()
                self.kill_switch_snapshot = {}
                ks_cfg.pop("snapshot", None)
            self.auth_intent.clear()
            self.logger.log(f"admin kill_switch actor={actor} "
                            f"old={old} new={target}")
            # 2026-12-16 修复 F3：kill switch 会整体增删可见工具，通知刷新。
            self.notify_tools_changed("kill_switch")
            return _persist_result(self, {
                "enabled": self.kill_switch, "scope": "upstreams",
                "enabled_upstreams": sum(1 for u in self.upstreams if u.enabled),
                "ready_upstreams": sum(1 for u in self.upstreams if u.ready),
                "changed": True, "snapshot_restored": restored})
        if method == "admin/aliases":
            return {"upstreams": dict(self.upstream_aliases),
                    "tools": dict(self.tool_aliases),
                    "renamed": list(self.name_renames),
                    "collisions": list(self.name_collisions)}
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
                    out[u.name] = self.oauth.status(u.raw_name)
            return out
        if method == "admin/oauth_begin":
            up = self._find_upstream(params.get("provider"))
            cfg = up.spec.get("oauth")
            if not cfg:
                raise ValueError("upstream has no oauth config")
            info = self.oauth.begin(up.raw_name, cfg)
            self._ensure_oauth_callback(up.raw_name, cfg)
            return info
        if method == "admin/oauth_revoke":
            up = self._find_upstream(params.get("provider"))
            status = self.oauth.revoke(up.raw_name)
            # 2026-12-13 审查 L1：撤销授权后必须停用上游——已启动进程的 env 里
            # 仍是旧令牌，继续跑等于「撤销无效」；排队任务也一并结清。
            stopped = False
            if up.enabled:
                up.enabled = False
                up.spec["enabled"] = False
                up.stop("OAUTH_REVOKED")
                stopped = True
            self.auth_failures.pop(up.raw_name, None)
            self.logger.log(f"admin oauth_revoke provider={up.raw_name} "
                            f"stopped={stopped}")
            saved = self.save_config()
            resp = dict(status) if isinstance(status, dict) else {"status": status}
            resp["upstream_stopped"] = stopped
            if not saved[0]:
                resp["persisted"] = False
                resp["persist_error"] = saved[1]
            return resp
        if method == "admin/oauth_cancel":
            up = self._find_upstream(params.get("provider"))
            was = bool(self.auth_intent.pop(up.raw_name, None))
            self.auth_failures[up.raw_name] = {
                "reason": "用户取消授权", "at": time.time()}
            self.logger.log(f"admin oauth_cancel provider={up.raw_name} pending={was}")
            return self._upstream_status(up)
        if method == "admin/set_static_token":
            # 2026-12-28：面板「添加授权」入口——手工写入长期凭据，落入与
            # GitHub / 腾讯文档相同的钥匙串条目 aio-mcp/<provider>-access 与
            # oauth_records static 记录（不新造存储）。令牌明文不写日志、不回显。
            raw_arg = params.get("upstream")
            if raw_arg is None:
                raw_arg = params.get("provider")
            if raw_arg is None:
                raw_arg = params.get("name")
            if not isinstance(raw_arg, str) or not raw_arg.strip():
                raise ValueError("upstream is required")
            token = params.get("token")
            if not isinstance(token, str) or not token.strip():
                raise ValueError("token is required")
            name = raw_arg.strip()
            up = None
            try:
                up = self._find_upstream(name)
            except ValueError:
                up = None
            if up is not None:
                provider = up.raw_name
            else:
                # 自定义名称：只允许安全字符，避免污染 oauth_records 键与钥匙串账号。
                if len(name) > 64 or not re.match(r"^[A-Za-z0-9._-]+$", name):
                    raise ValueError("invalid provider name")
                provider = name
            scopes = params.get("scopes")
            if scopes is not None and not isinstance(scopes, list):
                raise ValueError("scopes must be a list")
            auth_status = self.oauth.set_static_token(provider, token, scopes=scopes)
            result = {"provider": provider, "auth": auth_status,
                      "matched": up is not None}
            if up is not None:
                self.auth_intent.pop(up.raw_name, None)
                self.auth_failures.pop(up.raw_name, None)
                if up.enabled and not self.kill_switch:
                    if up.ready and getattr(up, "busy", False):
                        # 在途调用中不打断：交给既有异步重试链稍后重载。
                        recheck = {"ok": False, "enable_requested": False,
                                   "deferred_busy": True,
                                   "retry_scheduled": bool(up.retry_async())}
                    else:
                        # 与 OAuth 回调同一条重载路径：清鉴权失效标记并立即
                        # 重新握手/重启进程，让新令牌当场生效并复检状态。
                        recheck = self._finish_oauth_reload(up.raw_name)
                else:
                    recheck = {"ok": False, "enable_requested": False,
                               "skipped": "upstream_disabled_or_kill_switch"}
                result["upstream"] = up.name
                result["recheck"] = recheck
                result["status"] = self._upstream_status(up)
                self.logger.log(
                    f"admin set_static_token up={up.name} matched=True "
                    f"recheck_ok={bool(recheck.get('ok'))} ready={up.ready}")
            else:
                self.logger.log(
                    f"admin set_static_token provider={provider} matched=False")
            return result
        if method == "admin/remove_upstream":
            raw_arg = params.get("upstream")
            if raw_arg is None:
                raw_arg = params.get("name")
            if not isinstance(raw_arg, str) or not raw_arg.strip():
                raise ValueError("upstream is required")
            up = self._find_upstream(raw_arg.strip())
            raw_name = up.raw_name
            exposed = up.name
            # 先备份在役配置（失败即中止，保留删除前备份语义）。
            backup_path = self._backup_config_file("remove_upstream")
            # 1) 停上游并结清排队任务：与 admin/set_enabled 的停用分支同语义。
            up.enabled = False
            if isinstance(up.spec, dict):
                up.spec["enabled"] = False
            up.stop("UPSTREAM_DISABLED")
            self.auth_intent.pop(raw_name, None)
            self.kill_switch_snapshot.pop(exposed, None)
            # 2) 从 self.cfg["upstreams"] 移除同一条目（up.spec 与配置条目是同一 dict）。
            cfg_list = self.cfg.get("upstreams")
            removed_cfg = False
            if isinstance(cfg_list, list):
                for i, spec in enumerate(list(cfg_list)):
                    if spec is up.spec or (isinstance(spec, dict)
                                           and spec.get("name") == raw_name):
                        cfg_list.pop(i)
                        removed_cfg = True
                        break
            # 3) 从内存上游表与调度池移除：admin/status 与 tools/list 不再返回它。
            self.upstreams = [u for u in self.upstreams if u is not up]
            sched = getattr(self, "scheduler", None)
            if sched is not None:
                sched.pools = [p for p in sched.pools if p is not up]
                try:
                    sched.refresh()
                except Exception:
                    pass
            self.upstream_aliases = {k: v for k, v in self.upstream_aliases.items()
                                     if v != exposed}
            # 4) 落盘（此后任何 save_config 整包回写都不会再复活该条目）。
            resp = {"removed": True, "upstream": exposed, "raw_name": raw_name,
                    "backup": backup_path, "config_removed": removed_cfg,
                    "remaining": len(self.upstreams),
                    "message": f"已移除上游 {exposed}"}
            resp = _persist_result(self, resp)
            # 5) 先以本次原因通知下游工具清单已变，再重算对外名/写 tool_manifest
            #（重算若再改到对外名会由 _rebuild_exposed_tools 内部再广播一次）。
            self.notify_tools_changed("upstream_removed")
            self._rebuild_exposed_tools()
            self.logger.log(f"admin remove_upstream actor={actor} up={exposed} "
                            f"raw={raw_name} cfg_removed={removed_cfg} "
                            f"persisted={resp.get('persisted', True)} "
                            f"backup={backup_path}")
            return resp
        raise ValueError(f"unknown admin method {method}")

    def _find_upstream(self, name):
        public = self.upstream_aliases.get(name, name)
        for u in self.upstreams:
            if u.name == public or u.raw_name == name or u.prefix.rstrip("_") == public:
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
        srvs = getattr(self, "_oauth_srvs", None)
        if srvs is None:
            self._oauth_srvs = {}
            srvs = self._oauth_srvs
        routes = getattr(self, "_oauth_routes", None)
        if routes is None:
            self._oauth_routes = {}
            routes = self._oauth_routes
        lock = getattr(self, "_oauth_srv_lock", None)
        if lock is None:
            self._oauth_srv_lock = threading.Lock()
            lock = self._oauth_srv_lock
        hub = self
        route_key = (host, port, path)
        srv_key = (host, port)
        # 2026-12-13 审查 M6/L9：路径→provider 路由表 + 检查/创建全程持锁。
        # 原实现按 (host,port) 判重、闭包写死 provider/path：两个 provider
        # 共用回调端口时，后注册的永远收不到回调；并发 bind 也会重复起 server。
        with lock:
            routes[route_key] = provider
            if srv_key in srvs:
                return

            class H(BaseHTTPRequestHandler):
                def log_message(self, *a):
                    pass

                def do_GET(self):
                    p = _up.urlsplit(self.path).path
                    prov = hub._oauth_routes.get((host, port, p))
                    q = _up.parse_qs(_up.urlsplit(self.path).query)
                    code = (q.get("code") or [""])[0]
                    state = (q.get("state") or [""])[0]
                    try:
                        if prov is None:
                            raise ValueError("bad path")
                        hub.oauth.finish(prov, code, state)
                        # 只有“启用流程发起的授权”才自动打开上游；单独更新令牌的
                        # 重新授权必须保留用户原来的 enabled 选择。两种情况都要重载
                        # 已运行进程：start_once() → _start_proc() 会先杀旧进程，
                        # 再以最新钥匙串重建 env。
                        reload_result = hub._finish_oauth_reload(prov)
                        if not reload_result["ok"]:
                            if reload_result.get("blocked_by_kill_switch"):
                                msg = "授权成功，但全局停机闸已开启，上游保持关闭。"
                            elif reload_result["retry_scheduled"]:
                                msg = "授权成功，但上游重载失败，后台重试已接续；请稍后查看状态。"
                            elif reload_result["enable_requested"]:
                                msg = "授权成功，但上游启动失败，开关已回落到关闭；请查看状态后重新启用。"
                            elif any(u.raw_name == prov and u.enabled for u in hub.upstreams):
                                msg = "授权已更新，但运行进程重载失败且未能启动新的后台重试；请手动关闭再打开上游开关。"
                            else:
                                msg = "授权已更新，上游保持停用。"
                        elif reload_result["enable_requested"]:
                            msg = "授权成功，开关已自动打开，可以关闭此页面。"
                        elif not next((u for u in hub.upstreams
                                       if u.raw_name == prov and u.enabled), None):
                            msg = "授权已更新，上游保持停用，可以关闭此页面。"
                        else:
                            msg = "授权成功，新令牌已加载，可以关闭此页面。"
                    except Exception as e:
                        # 不在异常分支删除 auth_intent：另一个并发回调可能仍在完成
                        # 同一个启用流程。意图由成功路径、超时或用户取消负责清理。
                        # state 重放/临时网络异常也不能覆盖当前有效授权。
                        if _is_confirmed_auth_failure(str(e)):
                            hub.auth_failures[prov] = {
                                "reason": f"授权失败：{type(e).__name__}", "at": time.time()}
                        hub.logger.log(f"oauth callback fail provider={prov} "
                                       f"error={type(e).__name__}")
                        currently_enabled = any(
                            u.raw_name == prov and u.enabled for u in hub.upstreams)
                        msg = (f"授权回调未完成：{type(e).__name__}；"
                               + ("上游保持原启用状态，请稍后重试或查看日志。"
                                  if currently_enabled else
                                  "上游当前为停用状态，可重新发起授权。"))
                    body = ("<html><meta charset='utf-8'><body>" + msg +
                            "</body></html>").encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            try:
                srv = ThreadingHTTPServer((host, port), H)
            except OSError as e:
                # 2026-12-13 审查 L9：bind 失败必须回滚路由/意图/pending，
                # 否则每轮重试都会带着脏状态，GUI 还显示「等待授权」。
                routes.pop(route_key, None)
                self.auth_intent.pop(provider, None)
                try:
                    with self.oauth.pending_lock:
                        for st, ent in list(self.oauth.pending.items()):
                            if ent.get("provider") == provider:
                                self.oauth.pending.pop(st, None)
                except Exception:
                    pass
                raise RuntimeError(
                    f"OAuth 回调端口 {host}:{port} 无法监听：{e}")
            srvs[srv_key] = srv
            threading.Thread(target=srv.serve_forever, daemon=True).start()

    # ---------- 连接 ----------
    def handle(self, conn):
        # 内核级同用户校验：只允许与中枢进程相同的 uid 连接，无需令牌
        try:
            peer_uid, _ = conn.getpeereid()
        except Exception as e:
            # 2026-12-13 审查 M13：原实现取不到对端身份就当作本用户放行
            # （fail-open）。改为 fail-closed：能核身份而核不出来，直接拒绝。
            # 仅平台不支持该方法时退化到「socket 文件 0600」兜底并告警。
            if not hasattr(conn, "getpeereid"):
                self.logger.log(
                    f"peer uid check unsupported ({type(e).__name__}); "
                    f"relying on socket mode 0600")
                peer_uid = os.getuid()
            else:
                self.logger.log(
                    f"reject peer: getpeereid failed {type(e).__name__}: {e}")
                try:
                    conn.close()
                except Exception:
                    pass
                return
        if peer_uid != os.getuid():
            self.logger.log(f"reject peer uid={peer_uid} expected={os.getuid()}")
            try:
                conn.close()
            except Exception:
                pass
            return
        f = conn.makefile("rw", buffering=1, encoding="utf-8")
        # 2026-12-13 审查 H1：进度通知由调度线程回调 send()。原实现直接
        # f.write+flush，慢客户端可把整个调度器卡在 socket 写调用上。
        # 现在 send 只入队，独立写线程做阻塞 I/O；写超时只影响发送（SO_SNDTIMEO），
        # 不改变本连接的读循环。
        http_transport.set_send_timeout(conn, 10)

        def _write_line(obj):
            f.write(json.dumps(obj, ensure_ascii=False) + "\n")
            f.flush()

        def _abort_conn():
            # 写线程失败/超时：打断读循环，让本连接尽快退出并注销客户端。
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except Exception:
                pass

        def _log_drop(total):
            if total == 1 or total % 100 == 0:
                self.logger.log(f"outbox unix dropped progress frames total={total}")

        outbox = http_transport.Outbox(_write_line, name="unix",
                                       maxsize=256, on_close=_abort_conn,
                                       on_drop=_log_drop)

        def send(obj, block=True):
            if http_transport.Outbox.is_progress(obj):
                block = False
            return outbox.put(obj, block=block, timeout=5.0)

        try:
            # macOS: LOCAL_PEERPID=0x002, SOL_LOCAL=0。仅用于本机显示名校正。
            peer_pid = conn.getsockopt(0, 0x002, 4)
            peer_pid = int.from_bytes(peer_pid, "little")
        except Exception:
            peer_pid = None
        conn_ctx = {"client_name": "unknown", "client_version": "",
                    "peer_uid": peer_uid, "peer_pid": peer_pid,
                    "connection_id": uuid.uuid4().hex, "transport": "unix"}
        # 2026-12-16 修复 F1：单连接在途 tools/call 上限。每条调用都会起线程并
        # 入调度队列，无上限时一个客户端可以瞬间堆出任意多线程。
        conn_ctx["call_slots"] = threading.BoundedSemaphore(self.max_inflight_calls)
        # 2026-12-16 修复 F3：登记发送端，工具清单变化时能主动通知本连接。
        self.register_client_sender(conn_ctx["connection_id"], send)
        # 连接建立即登记：IDE 的 shim 空闲时不会发请求，只靠 initialize/tools
        # 登记会让“已连接但未调用”的 IDE 从下游面板消失。
        self._register_active_client(conn_ctx)

        try:
            while True:
                # 2026-12-13 审查 L14：限行读取。readline(limit) 在超限且无换行时
                # 返回恰好 limit 字符的残行，据此判超限并回 -32600 后断开。
                line = f.readline(MAX_REQUEST_LINE_CHARS)
                if not line:
                    break
                if (len(line) >= MAX_REQUEST_LINE_CHARS
                        and not line.endswith("\n")):
                    send({"jsonrpc": "2.0", "id": None,
                          "error": {"code": -32600,
                                    "message": "request line too large"}})
                    break
                line = line.strip()
                if not line:
                    continue
                try:
                    payload = json.loads(line)
                except Exception:
                    send({"jsonrpc": "2.0", "id": None,
                          "error": {"code": -32700, "message": "parse error"}})
                    continue
                if isinstance(payload, list):
                    # 2026-12-04：顶层批量数组统一回 -32600 且保持连接存活；
                    # 原实现对 list 直接 req.get("method") 抛异常，会杀掉主连接处理线程。
                    send({"jsonrpc": "2.0", "id": None,
                          "error": {"code": -32600,
                                    "message": "invalid request: batch not supported"}})
                    continue
                try:
                    self.process_message(payload, send, conn_ctx)
                except Exception as e:
                    if isinstance(payload, dict) and "id" in payload:
                        send({"jsonrpc": "2.0", "id": payload.get("id"),
                              "error": {"code": -32603,
                                        "message": f"{type(e).__name__}: {e}"}})
        except Exception:
            pass
        finally:
            # 先把已入队的终答写完再断连接（有界等待，慢客户端不无限拖）。
            outbox.wait_empty(timeout=3.0)
            outbox.close()
            # 2026-12-13 审查 M10：客户端断开时回收它名下仍在排队的任务，
            # 不再让无人认领的 job 占住队列与互斥组。
            conn_id = conn_ctx.get("connection_id")
            if conn_id:
                self.unregister_client_sender(conn_id)
                with self.active_clients_lock:
                    self.active_clients.pop(conn_id, None)
                try:
                    self.scheduler.cancel_connection(conn_id, "client disconnected")
                except Exception:
                    pass
            try:
                conn.close()
            except Exception:
                pass

    # ---------- 生命周期 ----------
    def _listen_socket(self):
        """先开放控制 socket，再初始化上游，避免客户端因等待而强杀进程。"""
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
        srv.settimeout(1.0)  # 启动/停机期间都能周期性检查停止信号
        self.srv = srv
        return srv

    def serve_forever(self, srv):
        while True:
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError as e:
                # accept 瞬时失败（EMFILE/ECONNABORTED）不能让监听线程退出，
                # 否则进程活着却不再接客，只能等 launchd 重启。
                if srv.fileno() < 0:
                    break
                self.logger.log(f"accept failed: {type(e).__name__}: {e}")
                time.sleep(0.5)
                continue
            # 2026-12-16 修复 F1：连接数准入。超出上限直接关连接——此时还没建立
            # 协议会话，写 JSON-RPC 错误反而会污染下一条连接的帧流。
            if not self._conn_slots.acquire(blocking=False):
                self.logger.log(f"reject connection: limit "
                                f"{self.max_connections} reached")
                try:
                    conn.close()
                except Exception:
                    pass
                continue
            threading.Thread(target=self._handle_conn, args=(conn,),
                             daemon=True).start()

    def _handle_conn(self, conn):
        """连接线程外壳：无论 handle 如何退出都要归还连接槽（2026-12-16 F1）。"""
        try:
            self.handle(conn)
        finally:
            try:
                self._conn_slots.release()
            except ValueError:
                pass

    def _acquire_instance_lock(self):
        """单实例锁：两个 hub 同时 bind 会互删 socket，必须只允许一个。"""
        path = self.sock_path + ".lock"
        self._lock_failure = ""
        # 锁文件与 socket 同目录：自定义 socket 目录不存在时先建目录。
        # 否则 os.open 抛 ENOENT，会被当成「另一个实例在跑」，
        # 报出一句完全误导的错，实际只是目录没建。
        parent = os.path.dirname(os.path.abspath(path))
        try:
            os.makedirs(parent, exist_ok=True)
        except OSError as e:
            self._lock_failure = f"cannot create socket dir {parent}: {e}"
            return False
        fd = None
        try:
            fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
        except OSError as e:
            self._lock_failure = f"cannot open instance lock {path}: {e}"
            return False
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as e:
            if fd is not None:
                try:
                    os.close(fd)
                except Exception:
                    pass
            if e.errno in (errno.EACCES, errno.EAGAIN):
                self._lock_failure = "another instance holds the lock"
            else:
                self._lock_failure = f"cannot lock {path}: {e}"
            return False
        self._instance_lock_fd = fd
        try:
            os.ftruncate(fd, 0)
            os.write(fd, str(os.getpid()).encode())
        except Exception:
            pass
        return True

    def _health_loop(self):
        """stdio 上游每 30 秒 ping 一次；失败交给 restart_async，不阻塞工具调用。

        2026-12-13 审查 M2：顺带看住调度线程——它死了所有排队任务都停摆，
        而进程本身还活着（launchd 不会重启）。发现死亡就地重建并记日志。
        """
        while True:
            time.sleep(30)
            sched = getattr(self, "scheduler", None)
            if sched is not None and not sched.stopping:
                th = sched.thread
                if th is not None and not th.is_alive():
                    self.logger.log("scheduler thread died; restarting")
                    sched.start()
            for u in list(self.upstreams):
                self._health_check_upstream(u)
                self._maybe_reload_oauth_upstream(u)

    def _maybe_reload_oauth_upstream(self, up):
        """2026-12-13 审查 M11 + 复审 R3：令牌刷新后重载 stdio 上游进程。

        基线＝「本进程本次启动时间」：只有记录 updated_at 晚于进程启动才重载。
        原实现「先记标记再判 120 秒宽限」写反了——健康循环 30 秒一跳，真实刷新
        必落进宽限并被标记（永不重载）；开机首检看到旧记录反而误重载一次。

        另按裁决补：巡检发现 expiring 时先主动后台 refresh（新令牌写回记录，
        下一跳 updated_at 晚于进程启动 → 重载）。
        """
        if not up.enabled or up.ready is False or up.remote_rpc is not None:
            return
        if not (up.spec.get("oauth") or {}):
            return
        if up.busy:
            return
        rec = self.oauth.records.get(up.raw_name) or {}
        # ① 主动刷新：状态 expiring 且有 refresh token，且当前没有刷新正在进行。
        try:
            snap = self.oauth.status(up.raw_name)
        except Exception:
            snap = {}
        if (snap.get("state") == "expiring"
                and snap.get("has_refresh_token")
                and not getattr(up, "oauth_refreshing", False)):
            up.oauth_refreshing = True

            def _bg_refresh():
                try:
                    self.oauth.refresh(up.raw_name)
                    self.logger.log(f"oauth proactive refresh ok up={up.name}")
                except Exception as e:
                    self.logger.log(f"oauth proactive refresh fail up={up.name}: "
                                    f"{type(e).__name__}")
                finally:
                    up.oauth_refreshing = False
            threading.Thread(target=_bg_refresh, daemon=True).start()
            return
        # ② 重载判定：记录晚于本次进程启动才重载。
        # 进程启动时间未知时（旧桩/未能记录）按记录年龄近似：1 小时内视为
        # 运行期间刷新；更早视为开机前旧记录。两种口径都不使用「120 秒宽限」。
        updated = float(rec.get("updated_at") or 0)
        started = float(getattr(up, "proc_started_at", 0) or 0)
        if started:
            fresh = updated > started
        else:
            fresh = (time.time() - updated) < 3600
        if not fresh:
            return
        # 以「本次已重载到的记录时间」去重，防止多跳重复重载。
        if updated <= float(getattr(up, "oauth_reload_at", 0) or 0):
            return
        self.logger.log(f"oauth token refreshed; reloading up={up.name}")
        up.resume()
        ok = up.start_once()
        if ok:
            up.oauth_reload_at = updated
        else:
            # 失败要排重试，否则上游停在「已启用、未就绪、无进程、无人重试」。
            up.retry_async("oauth reload failed")

    def _health_check_upstream(self, u):
        """对单个 stdio 上游做一轮健康探测。

        两条硬约束（2026-12-05 审查）：
        - 上游正在跑长任务时事件循环可能被占满，ping 超时不代表上游死了；
          这种轮次直接跳过，绝不重启（重启会打断在途调用）。
        - 有些上游没有 ping 方法（JSON-RPC -32601 方法未找到）。_rpc 把任何
          error 响应都抛成异常，所以旧实现里「忽略不支持 ping」的分支写在
          异常之后根本不可达，不支持 ping 的上游会被反复重启。
          现在按错误码区分：-32601 标记后永久不再探测。
        """
        if not u.enabled or not u.ready or u.remote_rpc is not None:
            return
        if not getattr(u, "ping_supported", True):
            return
        if u.proc is None or u.proc.poll() is not None:
            u.ready = False
            u.restart_async("process exited")
            return
        if u.busy:
            return
        try:
            u._rpc("ping", {}, timeout=10)
        except UpstreamError as e:
            if getattr(e, "code", None) == -32601:
                u.ping_supported = False
                self.logger.log(f"upstream {u.name} does not support ping; "
                                "health check disabled for it")
                return
            self.logger.log(f"upstream {u.name} ping failed: {type(e).__name__}")
            if u.busy:
                self.logger.log(f"upstream {u.name} ping failed while busy; "
                                "not restarting")
                return
            u.ready = False
            u.restart_async("ping failed")
            return
        except Exception as e:
            self.logger.log(f"upstream {u.name} ping failed: {type(e).__name__}")
            if u.busy:
                self.logger.log(f"upstream {u.name} ping failed while busy; "
                                "not restarting")
                return
            u.ready = False
            u.restart_async("ping failed")

    def start(self):
        if not self._acquire_instance_lock():
            reason = (getattr(self, "_lock_failure", "")
                      or "another instance holds the lock")
            self.logger.log(f"instance lock {self.sock_path}.lock not acquired: "
                            f"{reason}; exiting")
            if reason.startswith("another instance"):
                print(f"another hub instance is running for {self.sock_path}",
                      file=sys.stderr)
            else:
                print(f"cannot start hub for {self.sock_path}: {reason}",
                      file=sys.stderr)
            sys.exit(1)
        self.logger.log(f"server start pid={os.getpid()} socket={self.sock_path} version={VERSION} "
                        f"upstreams={len(self.upstreams)} process_tools="
                        f"{'on' if self.proc_routes else 'off'}")
        # 2026-12-04：监听必须先于可能耗时数分钟的上游串行初始化；
        # 否则 shim 连不上会反复 kickstart，把正在启动的 hub 杀掉。
        srv = self._listen_socket()
        threading.Thread(target=self.serve_forever, args=(srv,), daemon=True).start()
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
        threading.Thread(target=self._health_loop, daemon=True).start()
        try:
            while True:
                time.sleep(3600)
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
        self.scheduler.stop()
        for u in self.upstreams:
            u.stop()
        try:
            self.srv.close()
        except Exception:
            pass


def _parse_when(value, end=False):
    """解析 30m / 2h / 1d / YYYY-MM-DD / ISO8601 / epoch。"""
    raw = str(value).strip()
    now = time.time()
    m = re.fullmatch(r"(\d+(?:\.\d+)?)([smhd])", raw, re.I)
    if m:
        mult = {"s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2).lower()]
        return now - float(m.group(1)) * mult
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", raw):
        dt = _dt.datetime.strptime(raw, "%Y-%m-%d").astimezone()
        ts = dt.timestamp()
        return ts + 86399.999 if end else ts
    if re.fullmatch(r"\d+(\.\d+)?", raw):
        return float(raw)
    try:
        dt = _dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.astimezone()
        return dt.timestamp()
    except ValueError:
        raise SystemExit(
            f"无法解析时间 {raw!r}；支持 30m/2h/1d、YYYY-MM-DD、ISO8601、epoch")


def _format_event(rec):
    ts = str(rec.get("ts", ""))
    event = str(rec.get("event", ""))
    if event == "tool_call":
        status = str(rec.get("status", "?"))
        upstream = rec.get("upstream") or "-"
        tool = rec.get("tool") or "-"
        dur = rec.get("duration_ms", "-")
        parts = [f"{ts} {status:<6} {upstream}/{tool} {dur}ms"]
        if rec.get("args_truncated"):
            parts.append(f"args={rec.get('args')} sha={rec.get('args_sha256')}")
        else:
            parts.append("args=" + json.dumps(rec.get("args"), ensure_ascii=False,
                                              separators=(",", ":")))
        if rec.get("error_code") is not None:
            parts.append(f"error={rec.get('error_code')}:{rec.get('error', '')}")
        elif rec.get("result_summary"):
            parts.append("result=" + str(rec.get("result_summary")).replace("\n", "\\n"))
        if rec.get("result_truncated"):
            parts.append(f"sha={rec.get('result_sha256')} ref={rec.get('ref')}")
        return "  ".join(parts)
    skip = {"ts", "epoch", "seq", "ref", "level", "event", "msg"}
    extras = []
    for key, value in rec.items():
        if key in skip:
            continue
        if isinstance(value, str):
            extras.append(f"{key}={value}")
        else:
            extras.append(f"{key}={json.dumps(value, ensure_ascii=False, separators=(',', ':'))}")
    head = f"{ts} {event}"
    if rec.get("msg"):
        head += " " + str(rec.get("msg"))
    if extras:
        head += "  " + " ".join(extras)
    return head[:4000]


def logs_main(argv):
    ap = argparse.ArgumentParser(
        prog="server.py logs",
        description="查询 aio-mcp 结构化日志（JSONL）；默认输出给人看，--json 给 agent 处理")
    ap.add_argument("--dir", default="", help="日志目录；默认取 config 的 settings.log_dir")
    ap.add_argument("--config", default=DEFAULT_CONFIG)
    ap.add_argument("--upstream", default="", help="上游名，逗号分隔")
    ap.add_argument("--tool", default="", help="工具名，逗号分隔")
    ap.add_argument("--status", default="", help="ok,error,queued，逗号分隔")
    ap.add_argument("--event", default="", help="事件名，逗号分隔；如 tool_call")
    ap.add_argument("--since", default="", help="起始时间：30m / 2h / 1d / YYYY-MM-DD / ISO8601")
    ap.add_argument("--until", default="", help="结束时间，格式同 --since")
    ap.add_argument("--grep", default="", help="整行子串匹配")
    ap.add_argument("--limit", type=int, default=100, help="最多输出最近 N 条；0 表示不限")
    ap.add_argument("--json", action="store_true", help="输出原始 JSONL")
    a = ap.parse_args(argv)

    log_dir = expand(a.dir)
    if not log_dir:
        try:
            with open(expand(a.config), encoding="utf-8") as f:
                log_dir = expand((json.load(f).get("settings") or {}).get("log_dir")
                                 or FALLBACK_LOG_DIR)
        except Exception:
            log_dir = FALLBACK_LOG_DIR

    since = _parse_when(a.since) if a.since else None
    until = _parse_when(a.until, end=True) if a.until else None
    ups = {x.strip() for x in a.upstream.split(",") if x.strip()}
    tools = {x.strip() for x in a.tool.split(",") if x.strip()}
    states = {x.strip() for x in a.status.split(",") if x.strip()}
    events = {x.strip() for x in a.event.split(",") if x.strip()}

    records = []
    for path in sorted(glob.glob(os.path.join(log_dir, "aio-mcp-*.log"))):
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                for line in f:
                    line = line.strip()
                    if not line.startswith("{"):
                        continue          # 兼容升级前的纯文本行与 .legacy.log
                    try:
                        rec = json.loads(line)
                    except ValueError:
                        continue
                    if events and rec.get("event") not in events:
                        continue
                    if ups and rec.get("upstream") not in ups:
                        continue
                    if tools and rec.get("tool") not in tools:
                        continue
                    if states and rec.get("status") not in states:
                        continue
                    epoch = rec.get("epoch") or 0
                    if since is not None and epoch < since:
                        continue
                    if until is not None and epoch > until:
                        continue
                    if a.grep and a.grep not in line:
                        continue
                    records.append(rec)
        except OSError:
            continue

    if a.limit and a.limit > 0:
        records = records[-a.limit:]
    if a.json:
        for rec in records:
            print(json.dumps(rec, ensure_ascii=False))
    else:
        for rec in records:
            print(_format_event(rec))
    if not records:
        print(f"(no matching events in {log_dir})", file=sys.stderr)


def _persist_result(obj, resp):
    """把 save_config 结果并入响应；兼容返回旧式 None 的桩实现。

    2026-12-13 审查 M12：admin 各写操作原先把持久化失败当成功返回，
    用户以为改了，重启后改动消失。
    """
    try:
        saved = obj.save_config()
    except Exception as e:
        resp["persisted"] = False
        resp["persist_error"] = f"{type(e).__name__}: {e}"
        return resp
    if isinstance(saved, tuple) and len(saved) == 2 and not saved[0]:
        resp["persisted"] = False
        resp["persist_error"] = str(saved[1])
    return resp


def main():
    _scrub_inherited_env()
    argv = sys.argv[1:]
    if argv and argv[0] == "logs":
        logs_main(argv[1:])
        return
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default=DEFAULT_CONFIG)
    ap.add_argument("--process-manifest", default="")
    ap.add_argument("--socket", default=DEFAULT_SOCK)
    ap.add_argument("--log-dir", default="")
    args = ap.parse_args(argv)

    try:
        server = AioServer(args.config, args.process_manifest, args.socket,
                           args.log_dir or None)
    except Exception as e:
        # 2026-12-13 审查 M14：配置损坏/路径异常时构造即抛，原实现直接崩，
        # launchd 反复拉起也留不下可诊断线索。写兜底日志 + stderr 后退出。
        detail = f"{type(e).__name__}: {e}"
        try:
            d = expand(FALLBACK_LOG_DIR)
            os.makedirs(d, exist_ok=True)
            rec = {"ts": _dt.datetime.now().astimezone().isoformat(
                       timespec="milliseconds"),
                   "level": "fatal", "event": "startup_fatal",
                   "error": detail, "config": args.config}
            with open(os.path.join(d, f"aio-mcp-{_dt.date.today():%Y%m%d}.log"),
                      "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        except Exception:
            pass
        sys.stderr.write(f"aio-mcp startup fatal: {detail} "
                         f"(config={args.config})\n")
        raise SystemExit(1)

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
