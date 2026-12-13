#!/usr/bin/env python3
"""从 MacRemote tools.json 提取 39 个 process 工具，生成 process_tools.json。

只保留执行所需字段；不含 permissionEpoch / 凭据 / env 值。
"""
import datetime as _dt
import json
import os
import sys

HOME = os.path.expanduser("~")
SRC = os.path.join(HOME, "Library/Application Support/MacRemote/tools.json")
DST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "process_tools.json")
KEEP = [
    "id", "name", "summary", "executablePath", "argumentPattern", "parameters",
    "timeoutSeconds", "outputByteLimit", "capability", "category",
]


def main():
    with open(SRC, encoding="utf-8") as f:
        raw = json.load(f)
    tools = []
    for t in raw:
        if t.get("backend") != "process":
            continue
        item = {}
        for k in KEEP:
            if k in t:
                item[k] = t[k]
        item["argumentPattern"] = item.get("argumentPattern") or []
        item["parameters"] = item.get("parameters") or []
        tools.append(item)
    out = {
        "source": SRC,
        "extracted_at": _dt.datetime.now().isoformat(timespec="seconds"),
        "count": len(tools),
        "tools": tools,
    }
    with open(DST, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False, indent=2)
    missing = [t["id"] for t in tools
               if not (os.path.isfile(os.path.expanduser(t["executablePath"]))
                       and os.access(os.path.expanduser(t["executablePath"]), os.X_OK))]
    print(f"extracted={len(tools)} missing_executables={len(missing)} dst={DST}")
    for m in missing:
        print("  MISSING", m)
    return 0 if len(tools) == 39 and not missing else 1


if __name__ == "__main__":
    sys.exit(main())
