#!/bin/sh
# S-6/S-7 复现：memory_inject.py 的键名归一化碰撞与 purge 越界删除。
# 只读：假 secretctl（$SECRETMGR_SECRETCTL）+ 假记忆总册，不碰真实钥匙串。
# 用法：sh s_memory.sh <repo>
REPO=${1:?repo}
BASE=$(mktemp -d /tmp/mem-spec.XXXXXX) || exit 1
trap 'rm -rf "$BASE"' EXIT INT TERM HUP
cp /tmp/spec/repro/fake_secretctl.py "$BASE/secretctl"
chmod +x "$BASE/secretctl"
export SECRETMGR_SECRETCTL="$BASE/secretctl"
export FAKE_STORE_DIR="$BASE/store"
BOOK="$BASE/memory-book.md"
PY="$REPO/tools/secrets-editor/memory_inject.py"

echo "===== S-6：两个不同 ERRTAG id 归一化到同一键名"
cat > "$BOOK" <<'BK'
<!-- ERRTAG id=A.B -->
- 正文第一条（点号）
<!-- ERRTAG id=A-B -->
- 正文第二条（连字符）
<!-- ERRTAG id=C_3 -->
- 正文第三条（独立键）
BK
SECRETMGR_MEMORY_BOOK="$BOOK" python3 "$PY" status 2>"$BASE/err6"
echo "rc6=$?"
echo "stderr_counts:"; sed -n '1,6p' "$BASE/err6"
echo "（TOTAL 期望 3；若为 2 说明 A.B / A-B 碰撞导致一条被静默丢弃）"
SECRETMGR_MEMORY_BOOK="$BOOK" python3 "$PY" apply 2>/dev/null
echo "已注入键：$(FAKE_STORE_DIR="$BASE/store" "$BASE/secretctl" --service aisandbox-memory list | tr '\n' ',')"

echo
echo "===== S-7：purge 删除范围＝该服务全部键（含非本工具管理的手工条目）"
printf 'HAND-ADDED-BY-HUMAN' > "$BASE/hand"
"$BASE/secretctl" --service aisandbox-memory set MANUAL_NOTE --stdin-file "$BASE/hand"
echo "before_purge=$(FAKE_STORE_DIR="$BASE/store" "$BASE/secretctl" --service aisandbox-memory list | tr '\n' ',')"
SECRETMGR_MEMORY_BOOK="$BOOK" python3 "$PY" purge
echo "rc7=$?"
echo "after_purge=$(FAKE_STORE_DIR="$BASE/store" "$BASE/secretctl" --service aisandbox-memory list | tr '\n' ',')"
echo "（MANUAL_NOTE 若消失 ⇒ purge 越界，且带 --no-backup 不可恢复）"
