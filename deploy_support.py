#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""deploy.sh 配套工具：配置合并（merge-config）+ 就绪健康检查（health-check）。

设计依据（2026-12-04 实测 + 独立复核）：
  * 仓库版 upstreams.json 是「结构基线」；在役版是「运行时实况」。
    管理面（aio_tools.py / GUI）直接改在役文件并 save_config 落盘，故**运行时可写路径**
    以在役为准；其余路径以仓库基线为准，在役独有项保留，且**每一处被仓库基线覆盖的字段
    都必须出现在 diff 账目里**（不覆盖 ≠ 不报）。
  * 运行时可写路径清单以 server.py 的 admin/* 写盘路径为准：
    admin/set_queue → upstream.queue.*；admin/set_enabled → upstream.enabled；
    admin/set_display_name → upstream.display_name；
    admin/set_error_policy → error_policy.consecutive_failure_threshold；
    admin/set_tool_limit → limits.tools.<tool>.max_concurrency；
    admin/set_tool_enabled(s) / set_upstream_tools_enabled → tool_switches.disabled；
    kill_switch.enabled → kill_switch。
  * 部署就绪必须「真连接 + initialize 往返」，不能只看 socket 文件是否存在
    （SIGKILL 崩溃后 socket 文件残留，-S 判据为真但连接被拒）。
"""
import argparse
import copy
import fcntl
import json
import os
import socket
import sys

UPSTREAM_RUNTIME_FIELDS = ("enabled", "display_name")
UPSTREAM_RUNTIME_QUEUE = ("mode", "max_concurrency", "timeout_sec", "priority")
RUNTIME_TOP_BLOCKS = ("kill_switch", "tool_switches", "error_policy")


def _j(v):
    return json.dumps(v, ensure_ascii=False, sort_keys=True)


def _flatten(cfg):
    """把配置摊平成「点路径 → 值」；upstreams 按 name 对齐（而非数组下标）。"""
    flat = {}
    for k, v in (cfg or {}).items():
        if k == "upstreams":
            for u in (v or []):
                name = (u or {}).get("name") or "?"
                for uk, uv in (u or {}).items():
                    if uk == "name":
                        continue
                    flat["upstreams." + str(name) + "." + str(uk)] = uv
        elif k == "limits":
            lim = v or {}
            g = lim.get("global")
            if isinstance(g, dict):
                for gk, gv in g.items():
                    flat["limits.global." + str(gk)] = gv
            tools = lim.get("tools")
            if isinstance(tools, dict):
                for t, tv in tools.items():
                    flat["limits.tools." + str(t)] = tv
            # 2026-12-04 交叉审查 R3：mutex_groups 原先不摊平——被仓库
            # 基线覆盖时 diff 账目看不见，违反「每处覆盖必报」。
            groups = lim.get("mutex_groups")
            if isinstance(groups, dict):
                for gname, gv in groups.items():
                    flat["limits.mutex_groups." + str(gname)] = gv
        else:
            flat[k] = v
    return flat


def merge_configs(repo, live):
    """返回 (merged, diffs)。diffs 为 [path, live_repr, repo_repr, chosen, note] 列表。"""
    merged = copy.deepcopy(repo)
    diffs = []

    # 1) limits.tools：工具级并发上限由管理面运行时写，逐工具以在役为准；仓库补充新键
    repo_tools = ((repo.get("limits") or {}).get("tools") or {})
    live_tools = ((live.get("limits") or {}).get("tools") or {})
    out_tools = copy.deepcopy(repo_tools)
    for k in sorted(set(repo_tools) | set(live_tools)):
        if k in live_tools:
            out_tools[k] = copy.deepcopy(live_tools[k])
        else:
            out_tools[k] = copy.deepcopy(repo_tools[k])
    if out_tools:
        merged.setdefault("limits", {})["tools"] = out_tools

    # 2) limits.global.*：运行时可调，在役优先
    lg = (live.get("limits") or {}).get("global")
    if isinstance(lg, dict):
        mg = merged.setdefault("limits", {}).setdefault("global", {})
        for k, v in lg.items():
            mg[k] = copy.deepcopy(v)

    # 2b) limits.mutex_groups：2026-12-04 交叉审查 R3——互斥组是运行时
    #     可写路径（管理面可改组成员/基准），原实现整段取仓库基线，
    #     在役改动被静默覆盖且不进 diff。现逐组在役优先，仓库补充新组。
    repo_groups = ((repo.get("limits") or {}).get("mutex_groups") or {})
    live_groups = ((live.get("limits") or {}).get("mutex_groups") or {})
    if repo_groups or live_groups:
        out_groups = copy.deepcopy(repo_groups)
        for k in sorted(set(repo_groups) | set(live_groups)):
            if k in live_groups:
                out_groups[k] = copy.deepcopy(live_groups[k])
        merged.setdefault("limits", {})["mutex_groups"] = out_groups

    # 3) upstreams：按 name 对齐；运行时字段在役优先；其余取仓库基线；
    #    仓库没有但在役有的上游整体保留。
    repo_ups = {u.get("name"): u for u in (repo.get("upstreams") or [])}
    live_ups = {u.get("name"): u for u in (live.get("upstreams") or [])}
    names = [u.get("name") for u in (repo.get("upstreams") or [])]
    for n in live_ups:
        if n not in repo_ups:
            names.append(n)
    out_ups = []
    for n in names:
        r = repo_ups.get(n)
        l = live_ups.get(n)
        if r is None and l is not None:
            out_ups.append(copy.deepcopy(l))
            continue
        if l is None:
            out_ups.append(copy.deepcopy(r))
            continue
        base = copy.deepcopy(r)
        for f in UPSTREAM_RUNTIME_FIELDS:
            if f in l:
                base[f] = copy.deepcopy(l[f])
        rq = r.get("queue") or {}
        lq = l.get("queue") or {}
        for f in UPSTREAM_RUNTIME_QUEUE:
            if f in lq:
                base.setdefault("queue", {})[f] = copy.deepcopy(lq[f])
        out_ups.append(base)
    if out_ups:
        merged["upstreams"] = out_ups

    # 4) kill_switch / tool_switches / error_policy：运行时可调，逐键以在役为准
    for key in RUNTIME_TOP_BLOCKS:
        lv = live.get(key)
        if isinstance(lv, dict):
            tgt = merged.setdefault(key, {})
            for k, v in lv.items():
                tgt[k] = copy.deepcopy(v)

    # 5) 其余顶层段：仓库基线优先，在役独有的顶层键保留
    for k in live:
        if k not in merged:
            merged[k] = copy.deepcopy(live[k])

    # 6) 完整 diff 账目：逐点路径比较「在役」与「合并结果」，
    #    凡是合并结果与在役不同的地方都必须列出，并注明取值来源。
    live_flat = _flatten(live)
    merged_flat = _flatten(merged)
    repo_flat = _flatten(repo)
    runtime_paths = set()
    for n in live_ups:
        for f in UPSTREAM_RUNTIME_FIELDS:
            runtime_paths.add("upstreams." + str(n) + "." + f)
        for f in UPSTREAM_RUNTIME_QUEUE:
            runtime_paths.add("upstreams." + str(n) + ".queue." + f)
    for t in live_tools:
        runtime_paths.add("limits.tools." + str(t))
    live_global = (live.get("limits") or {}).get("global")
    if isinstance(live_global, dict):
        for k in live_global:
            runtime_paths.add("limits.global." + str(k))
    live_groups = (live.get("limits") or {}).get("mutex_groups")
    if isinstance(live_groups, dict):
        for k in live_groups:
            runtime_paths.add("limits.mutex_groups." + str(k))
    for key in RUNTIME_TOP_BLOCKS:
        if isinstance(live.get(key), dict):
            for k in live[key]:
                runtime_paths.add(key + "." + str(k))

    for path in sorted(set(live_flat) | set(merged_flat)):
        lv = live_flat.get(path, "<缺失>")
        mv = merged_flat.get(path, "<缺失>")
        if lv == mv:
            continue
        rv = repo_flat.get(path, "<缺失>")
        if path in runtime_paths:
            note = "runtime-live-wins"
        elif mv == rv:
            note = "repo-baseline-wins"
        else:
            note = "merged"
        diffs.append([path, _j(lv), _j(rv), note, _j(mv)])
    return merged, diffs


def _write_merged(out_path, text):
    """落盘合并结果：优先原子替换；不可用时回退直写（失败则原样恢复旧文件）。"""
    orig = None
    try:
        with open(out_path, "rb") as f:
            orig = f.read()
    except OSError:
        orig = None
    mode = 0o600
    try:
        mode = os.stat(out_path).st_mode & 0o777
    except OSError:
        pass
    tmp = out_path + ".new"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, out_path)
        return 0, "atomic"
    except OSError as e:
        sys.stderr.write("cfg_merge: 原子替换失败(%s)，回退直写（无原子性）\n" % e)
        try:
            with open(out_path, "w", encoding="utf-8") as f:
                f.write(text)
                f.flush()
                os.fsync(f.fileno())
            os.chmod(out_path, mode)
            try:
                os.unlink(tmp)
            except OSError:
                pass
            return 0, "fallback-direct"
        except OSError as e2:
            # 直写失败：把旧文件按字节恢复，绝不留空/半份配置。
            if orig is not None:
                try:
                    with open(out_path, "wb") as f:
                        f.write(orig)
                        f.flush()
                        os.fsync(f.fileno())
                    os.chmod(out_path, mode)
                    sys.stderr.write("cfg_merge: 写入失败，已按字节恢复原文件\n")
                except OSError:
                    sys.stderr.write("cfg_merge: 写入失败且原文件恢复失败，需人工检查\n")
            else:
                sys.stderr.write("cfg_merge: 写入失败（原文件不存在，无可恢复）\n")
            sys.stderr.write("cfg_merge: 写入失败(%s)\n" % e2)
            return 2, "failed"


def _clear_stale_lock(lock_path):
    """合并前清理上次遗留的锁文件（C-19：旧实现只加锁不删，留下 0B 残留）。

    判据是「能否立刻拿到排他锁」：拿到即当前无持有者 → 判为陈旧并删除；
    拿不到说明另有 merge 正在跑 → 只记录，随后由 _acquire_lock 阻塞排队。
    两种情况都写 stderr，不静默。
    """
    if not os.path.exists(lock_path):
        return
    try:
        fd = os.open(lock_path, os.O_RDWR)
    except FileNotFoundError:
        # 探测与打开之间被另一个 merge 删掉了：本次无需清理
        return
    except OSError as e:
        sys.stderr.write("cfg_merge: 陈旧锁探测失败 path=%s err=%s\n" % (lock_path, e))
        return
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            sys.stderr.write("cfg_merge: 锁被其他进程持有，排队等待 path=%s\n" % lock_path)
            return
        try:
            size = os.fstat(fd).st_size
            os.unlink(lock_path)
            sys.stderr.write(
                "cfg_merge: 已清理陈旧锁 path=%s size=%d（无持有者，上次运行残留）\n"
                % (lock_path, size))
        except FileNotFoundError:
            pass
        except OSError as e:
            sys.stderr.write("cfg_merge: 陈旧锁清理失败 path=%s err=%s\n" % (lock_path, e))
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
    finally:
        try:
            os.close(fd)
        except OSError:
            pass


def _acquire_lock(lock_path):
    """阻塞加锁并返回持有排他锁的 fd。

    采用「open → flock → 校验路径 inode 仍是刚才那个」的写法：锁文件可能在
    等待期间被前一持有者删除（本模块现在总在释放前删除锁），若不校验就会
    拿到已脱链的旧 inode，与后来者各持一把「同名不同物」的锁。
    """
    while True:
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
        except OSError:
            os.close(fd)
            raise
        try:
            st_fd = os.fstat(fd)
            try:
                st_path = os.stat(lock_path)
            except OSError:
                st_path = None
            if (st_path is not None
                    and (st_path.st_dev, st_path.st_ino) == (st_fd.st_dev, st_fd.st_ino)):
                return fd
            sys.stderr.write("cfg_merge: 锁文件在等待期间被替换，重开重试 path=%s\n" % lock_path)
        except BaseException:
            os.close(fd)
            raise
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError:
            pass
        os.close(fd)


def _release_lock(lock_path, fd):
    """释放并在释放前删除锁文件；删除失败必须明说，不静默留残留。"""
    if fd is None:
        return
    try:
        os.unlink(lock_path)
    except FileNotFoundError:
        pass
    except OSError as e:
        sys.stderr.write("cfg_merge: 锁文件删除失败 path=%s err=%s（目标目录可能残留 0B 锁）\n"
                         % (lock_path, e))
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    except OSError:
        pass
    try:
        os.close(fd)
    except OSError:
        pass


def cmd_merge_config(args):
    try:
        with open(args.repo, encoding="utf-8") as f:
            repo = json.load(f)
    except Exception as e:
        sys.stderr.write("repo 配置读取失败: %s: %s\n" % (type(e).__name__, e))
        return 2
    lock = None
    lock_path = None
    if args.out:
        lock_path = args.out + ".merge.lock"
        try:
            _clear_stale_lock(lock_path)
            lock = _acquire_lock(lock_path)
        except OSError as e:
            # 加锁不可用（如目录只读）：不阻断合并，但必须明说本次无锁
            sys.stderr.write("cfg_merge: 加锁失败，本次无锁合并 path=%s err=%s\n" % (lock_path, e))
            lock = None
    try:
        live = {}
        if args.live and os.path.exists(args.live):
            try:
                with open(args.live, encoding="utf-8") as f:
                    live = json.load(f)
            except Exception as e:
                sys.stderr.write("在役配置读取失败（拒绝盲覆盖，终止）: %s: %s\n" % (type(e).__name__, e))
                return 2
        merged, diffs = merge_configs(repo, live)
        text = json.dumps(merged, ensure_ascii=False, indent=2) + "\n"
        json.loads(text)  # 自校验：输出必须是合法 JSON
        if args.out:
            rc, how = _write_merged(args.out, text)
            if rc != 0:
                return rc
        else:
            sys.stdout.write(text)
            how = "stdout"
    finally:
        # C-19：锁必须在离开前删除（含异常/提前 return 路径），否则 0B 的
        # `<out>.merge.lock` 会留在部署目录，把部署产物清单撑出多余一项。
        # 等待者侧的竞态由 _acquire_lock 的 inode 校验兜住。
        _release_lock(lock_path, lock)
    for path, lv, rv, note, mv in diffs:
        print("cfg_diff path=%s live=%s repo=%s chosen=%s merged=%s" % (path, lv, rv, note, mv))
    print("cfg_merge diffs=%d write=%s" % (len(diffs), how))
    return 0


def cmd_health_check(args):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(args.timeout)
    try:
        s.connect(args.socket)
        f = s.makefile("rwb")
        req = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
               "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                          "clientInfo": {"name": "deploy-health", "version": "1"}}}
        f.write((json.dumps(req) + "\n").encode())
        f.flush()
        line = f.readline()
        if not line:
            sys.stderr.write("health_fail: 服务连接后立即关闭\n")
            return 1
        msg = json.loads(line.decode("utf-8"))
        if "error" in msg:
            sys.stderr.write("health_fail: initialize 返回错误 %s\n" % _j(msg["error"]))
            return 1
        if "result" not in msg:
            sys.stderr.write("health_fail: initialize 响应缺少 result\n")
            return 1
    except Exception as e:
        sys.stderr.write("health_fail: %s: %s\n" % (type(e).__name__, e))
        return 1
    finally:
        try:
            s.close()
        except Exception:
            pass
    print("health_ok socket=%s" % args.socket)
    return 0


def main():
    ap = argparse.ArgumentParser(description="deploy.sh 配套工具")
    sub = ap.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("merge-config", help="合并仓库基线与在役运行时配置")
    m.add_argument("--repo", required=True)
    m.add_argument("--live", default="")
    m.add_argument("--out", default="")
    m.set_defaults(func=cmd_merge_config)
    h = sub.add_parser("health-check", help="真连接 + initialize 往返")
    h.add_argument("--socket", required=True)
    h.add_argument("--timeout", type=float, default=5.0)
    h.set_defaults(func=cmd_health_check)
    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())