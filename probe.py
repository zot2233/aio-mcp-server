#!/usr/bin/env python3
"""快速探针：连接 aio-mcp socket，列工具数量与名字。"""
import argparse
import json
import os
import socket
import sys

HOME = os.path.expanduser("~")
SOCK = os.environ.get("AIO_MCP_SOCK", os.path.join(HOME, ".config/aisandbox/aio-mcp/server.sock"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--socket", default=SOCK)
    ap.add_argument("--names", action="store_true")
    ap.add_argument("--filter", default="")
    ap.add_argument("--schema", action="store_true")
    ap.add_argument("--call", default="")
    ap.add_argument("--args", default="{}")
    ap.add_argument("--raw", action="store_true")
    args = ap.parse_args()

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(args.socket)
    f = s.makefile("rwb")

    def send(obj):
        f.write((json.dumps(obj) + "\n").encode())
        f.flush()

    def recv(mid):
        while True:
            line = f.readline()
            if not line:
                raise SystemExit("server closed")
            try:
                msg = json.loads(line)
            except Exception:
                continue
            if msg.get("id") == mid:
                return msg

    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                     "clientInfo": {"name": "probe", "version": "0"}}})
    recv(1)
    send({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
    send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
    msg = recv(2)
    tools = ((msg.get("result") or {}).get("tools") or [])
    names = [t.get("name") for t in tools]
    print(f"tools={len(names)}")
    if args.filter:
        names = [n for n in names if args.filter in (n or "")]
    if args.names:
        for n in names:
            print(n)
    if args.schema:
        for t in tools:
            if args.filter and args.filter not in (t.get("name") or ""):
                continue
            print(json.dumps({"name": t.get("name"), "inputSchema": t.get("inputSchema")},
                             ensure_ascii=False))
    if args.call:
        try:
            call_args = json.loads(args.args)
        except Exception as e:
            print(f"args_json_error={e}")
            return 2
        send({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
              "params": {"name": args.call, "arguments": call_args}})
        msg = recv(3)
        if args.raw:
            print(json.dumps(msg, ensure_ascii=False)[:2000])
        result = msg.get("result") or {}
        print(f"call={args.call} isError={bool(result.get('isError'))}")
        for c in result.get("content") or []:
            print(c.get("text", ""))
        if msg.get("error"):
            print("error=", json.dumps(msg["error"], ensure_ascii=False))
            return 1
        return 1 if result.get("isError") else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
