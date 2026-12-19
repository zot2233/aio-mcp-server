#!/bin/sh
# S-5 复现：本地镜像被删（或从未生成）时，stamp 与主库一致 ⇒ 早退「主库未变」，镜像永不恢复。
# 只读：临时 HOME + 临时文件；把 macOS 绝对路径换成 Linux 等价物（控制流未改，diff 见输出）。
# 用法：sh s_vault.sh <repo>
REPO=${1:?repo}
BASE=$(mktemp -d /tmp/vault-spec.XXXXXX) || exit 1
trap 'rm -rf "$BASE"' EXIT INT TERM HUP
H="$BASE/home"
mkdir -p "$H/.config/aisandbox"
# 仅替换外部命令路径：shasum→sha256sum、stat -f%z→stat -c%s、brctl→true
/usr/bin/sed -e 's#/usr/bin/shasum -a 256#sha256sum#g' \
             -e 's#stat -f%z#stat -c%s#g' \
             -e 's#/usr/bin/brctl#true#g' \
             -e 's#/usr/bin/awk#awk#g' \
             "$REPO/tools/vault-sync/sync_vault.sh" > "$BASE/sync_vault.sh"
echo "===== 与基线脚本的差异（应只有绝对路径替换）"
diff "$REPO/tools/vault-sync/sync_vault.sh" "$BASE/sync_vault.sh"
echo "---"
SRC="$H/.config/aisandbox/vault-src.kdbx"
DST="$H/.config/aisandbox/vault.kdbx"
printf 'KDBX-BYTES-1' > "$SRC"
run() { HOME="$H" AISANDBOX_VAULT_SRC="$SRC" /bin/sh "$BASE/sync_vault.sh" "$@"; }

echo "===== 第 1 轮（镜像不存在）"
run; echo "rc1=$?  dst_exists=$([ -f "$DST" ] && echo yes || echo no)"
echo "===== 第 2 轮（镜像已存在、主库未变）"
run; echo "rc2=$?  dst_exists=$([ -f "$DST" ] && echo yes || echo no)"
echo "===== 第 3 轮（人工删除镜像，模拟误删/清理工具/恢复出厂）"
rm -f "$DST"
echo "dst_exists_before=$([ -f "$DST" ] && echo yes || echo no)"
run; echo "rc3=$?"
echo "dst_exists_after=$([ -f "$DST" ] && echo yes || echo no)   <-- 期望 yes"
echo "===== 日志尾部"
tail -n 4 "$H/.config/aisandbox/vault-sync.log"
if [ -f "$DST" ]; then echo "VERDICT: fixed"; else
  echo "VERDICT: BUG PRESENT (镜像缺失但 stamp 命中 ⇒ 永不重新同步)"; fi
