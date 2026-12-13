#!/usr/bin/env python3
"""aio-mcp 管理入口：上游开关、工具开关、工具并发上限。

用法：
  aio_tools.py status [--upstream NAME]
  aio_tools.py tools
  aio_tools.py enable TOOL [TOOL ...]
  aio_tools.py disable TOOL [TOOL ...]
  aio_tools.py upstream-on NAME
  aio_tools.py upstream-off NAME
  aio_tools.py upstream-tools-off NAME
  aio_tools.py upstream-tools-on NAME
  aio_tools.py limit-get TOOL
  aio_tools.py limit-set TOOL N [--actor WHO]
  aio_tools.py stats
  aio_tools.py auth-cancel NAME
"""
import argparse
import json
import os
import socket
import sys

HOME = os.path.expanduser("~")
SOCK = os.environ.get("AIO_MCP_SOCK",
                      os.path.join(HOME, ".config/aisandbox/aio-mcp/server.sock"))


def rpc(method, params=None, timeout=180):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(SOCK)
    f = s.makefile("rwb")
    req = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
    f.write((json.dumps(req, ensure_ascii=False) + "\n").encode())
    f.flush()
    try:
        while True:
            line = f.readline()
            if not line:
                raise SystemExit("server closed")
            msg = json.loads(line)
            if msg.get("id") == 1:
                if msg.get("error"):
                    raise SystemExit(f"error: {json.dumps(msg['error'], ensure_ascii=False)}")
                return msg.get("result")
    finally:
        s.close()


def show(obj):
    print(json.dumps(obj, ensure_ascii=False, indent=2))


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("status")
    p.add_argument("--upstream")
    sub.add_parser("tools")
    sub.add_parser("all-off")
    sub.add_parser("all-on")
    sub.add_parser("kill-switch-status")
    p = sub.add_parser("client-stats")
    p.add_argument("--client")
    p.add_argument("--all", action="store_true")
    sub.add_parser("health")
    sub.add_parser("error-policy")
    p = sub.add_parser("set-error-threshold")
    p.add_argument("n", type=int)
    p.add_argument("--actor", default="cli")
    for name in ("enable", "disable"):
        p = sub.add_parser(name)
        p.add_argument("tools", nargs="+")
    for name in ("upstream-on", "upstream-off", "upstream-tools-on",
                 "upstream-tools-off", "auth-cancel"):
        p = sub.add_parser(name)
        p.add_argument("upstream")
    p = sub.add_parser("limit-get")
    p.add_argument("tool")
    p = sub.add_parser("limit-set")
    p.add_argument("tool")
    p.add_argument("n", type=int)
    p.add_argument("--actor", default="cli")
    sub.add_parser("stats")
    args = ap.parse_args()

    if args.cmd == "status":
        params = {"upstream": args.upstream} if args.upstream else {}
        show(rpc("admin/upstream_status", params))
    elif args.cmd == "tools":
        show(rpc("admin/tool_switches"))
    elif args.cmd == "all-off":
        show(rpc("admin/kill_switch", {"enabled": True, "actor": "cli"},
                 timeout=300))
    elif args.cmd == "all-on":
        show(rpc("admin/kill_switch", {"enabled": False, "actor": "cli"},
                 timeout=300))
    elif args.cmd == "kill-switch-status":
        show(rpc("admin/kill_switch"))
    elif args.cmd == "client-stats":
        params = {"all": args.all}
        if args.client:
            params["client"] = args.client
        show(rpc("admin/client_stats", params))
    elif args.cmd == "health":
        show(rpc("admin/status").get("health"))
    elif args.cmd == "error-policy":
        show(rpc("admin/error_policy"))
    elif args.cmd == "set-error-threshold":
        show(rpc("admin/set_error_policy",
                 {"consecutive_failure_threshold": args.n, "actor": args.actor}))
    elif args.cmd == "enable":
        show(rpc("admin/set_tools_enabled", {"tools": args.tools, "enabled": True}))
    elif args.cmd == "disable":
        show(rpc("admin/set_tools_enabled", {"tools": args.tools, "enabled": False}))
    elif args.cmd == "upstream-on":
        show(rpc("admin/set_enabled", {"upstream": args.upstream, "enabled": True}))
    elif args.cmd == "upstream-off":
        show(rpc("admin/set_enabled", {"upstream": args.upstream, "enabled": False}))
    elif args.cmd == "upstream-tools-on":
        show(rpc("admin/set_upstream_tools_enabled",
                 {"upstream": args.upstream, "enabled": True}))
    elif args.cmd == "upstream-tools-off":
        show(rpc("admin/set_upstream_tools_enabled",
                 {"upstream": args.upstream, "enabled": False}))
    elif args.cmd == "auth-cancel":
        show(rpc("admin/oauth_cancel", {"provider": args.upstream}))
    elif args.cmd == "limit-get":
        show(rpc("admin/tool_limit", {"tool": args.tool}))
    elif args.cmd == "limit-set":
        show(rpc("admin/set_tool_limit",
                 {"tool": args.tool, "max_concurrency": args.n, "actor": args.actor}))
    elif args.cmd == "stats":
        show(rpc("admin/schema_stats"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
