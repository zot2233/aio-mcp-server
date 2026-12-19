#!/bin/sh
# S-1/S-2 复核（D-1/D-2 是否闭环）＋ S-3/S-4 新缺陷复现
# 只读：假 secretctl + 假 launchctl + 临时 HOME，不碰真实钥匙串与 launchd。
# 用法：sh s_store.sh <repo>
REPO=${1:?repo}
BASE=$(mktemp -d /tmp/scli-spec.XXXXXX) || exit 1
trap 'rm -rf "$BASE"' EXIT INT TERM HUP
H="$BASE/home"
mkdir -p "$H/.config/aisandbox"
cp "$REPO/tools/secrets-editor/secret_store.sh" "$BASE/secret_store.sh"
cp /tmp/spec/repro/fake_secretctl.py "$BASE/secretctl"
chmod +x "$BASE/secretctl"
cat > "$BASE/launchctl" <<'LC'
#!/bin/sh
printf '%s %s\n' "$1" "$2" >> "$LC_LOG"
exit 0
LC
chmod +x "$BASE/launchctl"
REG="$H/.config/aisandbox/.injected_keys"
: > "$BASE/lc.log"
export HOME="$H" AISANDBOX_LAUNCHCTL="$BASE/launchctl" LC_LOG="$BASE/lc.log" \
       FAKE_STORE_DIR="$BASE/store"
S="$BASE/secret_store.sh"
run() { /bin/sh "$S" "$@"; }
reglines() { if [ -f "$REG" ]; then /usr/bin/wc -l < "$REG" | /usr/bin/tr -d ' '; else echo 0; fi; }
reghas() { /usr/bin/grep -qxF "$1" "$REG" 2>/dev/null && echo yes || echo no; }
regenv() { if [ -f "$REG" ]; then /usr/bin/tr '\n' ',' < "$REG"; else echo "-"; fi; }
lcgrep() { /usr/bin/awk -v p="$1" '$0 ~ p {n++} END{print n+0}' "$BASE/lc.log"; }

echo "===== D-1：memory 镜像写入带 --no-inject 是否仍污染环境/清单"
printf 'v1' > "$BASE/v1"
run set MEM_KEY --stdin-file "$BASE/v1" --no-inject; echo "rc_set_no_inject=$?"
echo "launchctl_calls=$(lcgrep '^setenv')"
echo "registry_lines=$(reglines)"
run set PUB_KEY --stdin-file "$BASE/v1"; echo "rc_set_plain=$?"
echo "launchctl_calls_after_plain=$(lcgrep '^setenv')"
echo "registry_after_plain=$(regenv)"
echo "registry_has_PUB_KEY=$(reghas PUB_KEY)"

echo
echo "===== D-2：删除未登记键是否仍无条件 unsetenv"
: > "$BASE/lc.log"
run delete PUBLIC_OTHER --no-backup >/dev/null 2>&1; echo "rc_delete_unregistered=$?"
echo "unsetenv_calls_unregistered=$(lcgrep '^unsetenv')"
run set K_KEEP --stdin-file "$BASE/v1" >/dev/null 2>&1
: > "$BASE/lc.log"
run delete K_KEEP --no-backup; echo "rc_delete_registered=$?"
echo "unsetenv_calls_registered=$(lcgrep '^unsetenv')"
echo "registry_after=$(regenv)"

echo
echo "===== S-3：注册表未按 service 分区（跨服务误清）"
printf 'v2' > "$BASE/v2"
run set XSVC_KEY --stdin-file "$BASE/v2" >/dev/null 2>&1
echo "registry_has_XSVC_KEY=$(reghas XSVC_KEY)"
printf 'mirror' > "$BASE/v3"
"$BASE/secretctl" --service aisandbox-memory set XSVC_KEY --stdin-file "$BASE/v3"
: > "$BASE/lc.log"
run --service aisandbox-memory delete XSVC_KEY --no-backup; echo "rc_delete_other_service=$?"
echo "unsetenv_calls_cross_service=$(lcgrep '^unsetenv XSVC_KEY')"
echo "registry_has_XSVC_KEY_after=$(reghas XSVC_KEY)"
"$BASE/secretctl" --service aisandbox-secrets.v2 exists XSVC_KEY
echo "default_service_entry_still_present_rc=$?"

echo
echo "===== S-4：D-2 门禁 + 注入器整表重写 ⇒ 丢失登记后永不清环境（漏清）"
printf 'v4' > "$BASE/v4"
run set GHOST_KEY --stdin-file "$BASE/v4" >/dev/null 2>&1
echo "registry_has_GHOST_before=$(reghas GHOST_KEY)"
/usr/bin/grep -vx 'GHOST_KEY' "$REG" > "$REG.new" 2>/dev/null && /bin/mv -f "$REG.new" "$REG"
echo "registry_has_GHOST_after=$(reghas GHOST_KEY)"
: > "$BASE/lc.log"
run delete GHOST_KEY --no-backup; echo "rc_delete_ghost=$?"
echo "unsetenv_calls_for_ghost=$(lcgrep '^unsetenv GHOST_KEY')"
"$BASE/secretctl" --service aisandbox-secrets.v2 exists GHOST_KEY
echo "store_entry_remaining_rc=$?  (1=已从库里删掉)"
