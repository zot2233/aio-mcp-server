#!/usr/bin/env python3
"""AIO 工具清单探针：读在役中枢的 admin/status、admin/tools、tools/list 并落快照。

用途（2026-12-11）：在部署「工具清单快照」新代码前，先用**当前在役**中枢的真实
工具表生成 tool_manifest.json，这样第一次重启就已被快照保护，不会再出现
「重启窗口内 tools/list 缺项 → 下游 unknown tool」的断链。

只读：除写快照文件外不调用任何写接口。
"""
import json
import os
import socket
import sys
import time

SOCK = os.path.expanduser(os.environ.get(
    "AIO_SOCK", "~/.config/aisandbox/aio-mcp/server.sock"))
OUT = os.path.expanduser(os.environ.get(
    "AIO_MANIFEST_OUT", "~/.config/aisandbox/aio-mcp/tool_manifest.json"))


def rpc(s, mid, method, params=None):
    req = {"jsonrpc": "2.0", "id": mid, "method": method, "params": params or {}}
    s.sendall((json.dumps(req, ensure_ascii=False) + "\n").encode())
    buf = b""
    deadline = time.time() + 20
    while b"\n" not in buf:
        if time.time() > deadline:
            raise TimeoutError(method)
        chunk = s.recv(1 << 20)
        if not chunk:
            raise ConnectionError("socket closed")
        buf += chunk
    for line in buf.split(b"\n"):
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        if msg.get("id") == mid:
            return msg
    raise RuntimeError(f"no response for id={mid}")


def main():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(20)
    s.connect(SOCK)
    rpc(s, 1, "initialize", {"protocolVersion": "2025-06-18",
                             "capabilities": {},
                             "clientInfo": {"name": "manifest-seeder",
                                            "version": "1.0"}})
    status = (rpc(s, 2, "admin/status") or {}).get("result") or {}
    admin_tools = (rpc(s, 3, "admin/tools") or {}).get("result") or {}
    listing = (rpc(s, 4, "tools/list") or {}).get("result") or {}
    s.close()

    schemas = {}
    for t in listing.get("tools") or []:
        if isinstance(t, dict) and t.get("name"):
            schemas[t["name"]] = t.get("inputSchema") or \
                {"type": "object", "properties": {}}

    groups = admin_tools.get("groups") or {}
    manifest = {"version": 1,
                "updated_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                "upstreams": {}}
    detail = []
    for up in status.get("upstreams") or []:
        name = up.get("name")
        if not name:
            continue
        rows = groups.get(name) or []
        tools = []
        for row in rows:
            tool_name = row.get("name")
            if not tool_name:
                continue
            tools.append({
                "name": tool_name,
                "description": row.get("description") or "",
                "inputSchema": schemas.get(tool_name) or
                               {"type": "object", "properties": {}},
            })
        if tools:
            manifest["upstreams"][name] = {"tools": tools}
            detail.append((name, len(tools)))

    total = sum(n for _, n in detail)
    tmp = f"{OUT}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=1)
    os.chmod(tmp, 0o600)
    os.replace(tmp, OUT)

    print(f"manifest={OUT}")
    print(f"upstreams={len(detail)} tools={total}")
    for name, n in detail:
        print(f"  {name}: {n}")
    missing = [u.get("name") for u in status.get("upstreams") or []
               if u.get("name") not in manifest["upstreams"]]
    if missing:
        print(f"WARN upstreams without tools: {missing}")


if __name__ == "__main__":
    main()
