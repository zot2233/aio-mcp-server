#!/usr/bin/env python3
"""假 secretctl/secretcli 后端（仅用于 secretcli 只读审查复现）。

按 --service 分区存键值；不接触真实钥匙串。
状态目录：$FAKE_STORE_DIR（默认 $HOME/.fake-store）
退出码与真后端一致：0 成功 / 1 未找到 / 2 用法 / 7 删除时不存在。
"""
import os
import sys

D = os.environ.get("FAKE_STORE_DIR") or os.path.join(
    os.path.expanduser("~"), ".fake-store")
os.makedirs(D, exist_ok=True)
argv = sys.argv[1:]
svc = "aisandbox-secrets.v2"
while argv and argv[0] in ("--service", "--keychain", "--quiet", "-q", "--require-acl"):
    if argv[0] in ("--service", "--keychain"):
        if len(argv) < 2:
            print("缺少参数", file=sys.stderr)
            sys.exit(2)
        if argv[0] == "--service":
            svc = argv[1]
        argv = argv[2:]
    else:
        argv = argv[1:]
path = os.path.join(D, "svc-" + svc.replace("/", "_"))


def load():
    d = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for ln in f:
                if "\t" in ln:
                    k, v = ln.rstrip("\n").split("\t", 1)
                    d[k] = v
    return d


def save(d):
    with open(path, "w", encoding="utf-8") as f:
        for k in sorted(d):
            f.write(f"{k}\t{d[k]}\n")


cmd = argv[0] if argv else "list"
rest = argv[1:]
d = load()
if cmd == "list":
    for k in sorted(d):
        print(k)
elif cmd == "pairs":
    n = 0
    for k in sorted(d):
        print(f"{k}\t{d[k]}")
        n += 1
    sys.exit(0)
elif cmd == "get":
    k = rest[0]
    if k not in d:
        print("钥匙串条目不存在", file=sys.stderr)
        sys.exit(1)
    sys.stdout.write(d[k] + "\n")
elif cmd == "exists":
    sys.exit(0 if rest[0] in d else 1)
elif cmd == "set":
    k = rest[0]
    val = ""
    if "--stdin-file" in rest:
        i = rest.index("--stdin-file")
        if i + 1 >= len(rest):
            sys.exit(2)
        with open(rest[i + 1], encoding="utf-8") as f:
            val = f.read()
    else:
        val = sys.stdin.read()
    d[k] = val
    save(d)
elif cmd == "delete":
    k = rest[0]
    if k not in d:
        print("钥匙串条目不存在", file=sys.stderr)
        sys.exit(7)
    d.pop(k)
    save(d)
else:
    print("未知子命令", file=sys.stderr)
    sys.exit(2)
