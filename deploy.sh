#!/bin/sh
# 部署 server/shim/配置到 launchd 实际运行目录，并重启 com.aisandbox.aio-mcp。
#
# 2026-12-04 修订（实测驱动 + 独立复核）：
#   D5 就绪检测假阳性：原判据 `-S <sock>` 只看 socket 文件存在。SIGKILL 崩溃后 socket 文件残留、
#      判据为真但连接被拒；且等待循环耗尽后仍 exit 0（假成功）。
#      现改为「真连接 + initialize 往返」健康检查，失败即非零退出。
#   D6 配置盲覆盖：原 `cp upstreams.json` 用仓库基线覆盖在役配置，冲掉管理面运行时调整
#      （工具级并发上限、上游队列参数、kill switch / tool_switches / error_policy / display_name）。
#      现改为合并部署（运行时可写路径在役优先，其余仓库基线，全部差异进 diff 账目）。
#   D7 备份清单不全：原备份漏 probe.py 与 kimi_cu_mcp_wrapper.py，但部署确实覆盖这两个文件。
#   D8 重启未生效仍报成功：launchctl 失败后脚本继续等待健康检查；若旧进程仍在服务，
#      健康检查会通过 → 报「部署成功」而新代码根本没生效。
#      现增加「socket inode 变化」校验：重启后 inode 未变即判失败。
#   D9 隔离开口不安全：AIO_DEPLOY_DST 原只改文件落点，仍会 kickstart 生产 launchd job
#      → 用临时目录跑脚本照样重启在役生产服务。现改为：DST≠默认时默认**不重启**，
#      需显式 AIO_DEPLOY_RESTART=1 且同时给出 AIO_DEPLOY_LABEL 才重启。
set -eu

SRC="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_DST="$HOME/.config/aisandbox/aio-mcp"
DST="${AIO_DEPLOY_DST:-$DEFAULT_DST}"
LOG_DIR="$HOME/Library/Mobile Documents/com~apple~CloudDocs/AISandbox/AI_sync/logs/aio-mcp"
TS="$(date +%Y%m%d_%H%M%S)"
BK="$HOME/.Trash/${TS}_pre-deploy-aio-mcp"
SOCK="$DST/server.sock"
PY="$(command -v python3 || true)"
WAIT_BUDGET_SEC=30
HC_TIMEOUT=2

if [ -z "$PY" ]; then
  echo "deploy_failed: 找不到 python3" >&2
  exit 2
fi

# D9：决定是否重启。DST 指向生产目录 → 默认重启该 label；
#     DST 指向其他目录 → 默认只落文件、不碰任何 launchd 服务。
DO_RESTART=0
if [ "$DST" = "$DEFAULT_DST" ]; then
  DO_RESTART=1
  LABEL="${AIO_DEPLOY_LABEL:-com.aisandbox.aio-mcp}"
else
  if [ "${AIO_DEPLOY_RESTART:-0}" = "1" ]; then
    if [ -z "${AIO_DEPLOY_LABEL:-}" ]; then
      echo "deploy_failed: AIO_DEPLOY_RESTART=1 时必须同时给出 AIO_DEPLOY_LABEL（拒绝默认重启生产服务）" >&2
      exit 2
    fi
    DO_RESTART=1
    LABEL="$AIO_DEPLOY_LABEL"
  else
    echo "note: 目标目录非默认（${DST}），本次只落文件、不重启任何 launchd 服务。" >&2
    echo "note: 如确需重启，请显式设置 AIO_DEPLOY_RESTART=1 且 AIO_DEPLOY_LABEL=<目标 label>。" >&2
  fi
fi

mkdir -p "$DST" "$LOG_DIR" "$BK"

# D7：备份清单覆盖全部会被本脚本改写的文件（含 probe.py / kimi_cu_mcp_wrapper.py）。
#     oauth_records.json 不备份：属运行期凭据，本脚本不写它。
if [ -f "$DST/server.py" ]; then
  for f in server.py shim.py auth.py http_transport.py probe.py aio_tools.py \
           upstreams.json process_tools.json kimi_cu_mcp_wrapper.py; do
    if [ -f "$DST/$f" ]; then
      cp -p "$DST/$f" "$BK/"
    fi
  done
fi

# D6：配置合并部署——仓库基线 + 在役运行时实况。
#     合并器读取/校验失败即非零退出，绝不退回盲覆盖；合并先于代码覆盖，失败时不污染部署目录。
if [ -f "$DST/upstreams.json" ]; then
  "$PY" "$SRC/deploy_support.py" merge-config \
    --repo "$SRC/upstreams.json" --live "$DST/upstreams.json" --out "$DST/upstreams.json"
else
  cp -p "$SRC/upstreams.json" "$DST/upstreams.json"
fi

# C-19：合并锁只覆盖 merge-config 的临界区，正常退出（含异常）都会删除。
#   这里再兜一道：目标目录若仍有 *.merge.lock（旧版脚本残留或删除失败），
#   就地清理并明说；清不掉就判失败——不用「产物清单排除」掩盖残留。
for lk in "$DST"/*.merge.lock; do
  [ -e "$lk" ] || continue
  if rm -f "$lk" 2>/dev/null && [ ! -e "$lk" ]; then
    echo "warn: 部署目录存在残留合并锁，已清理 file=$(basename "$lk")" >&2
  else
    echo "deploy_failed: 部署目录存在无法清理的合并锁 file=$lk" >&2
    exit 1
  fi
done

cp -p "$SRC/server.py" "$SRC/shim.py" "$SRC/auth.py" "$SRC/http_transport.py" \
  "$SRC/probe.py" "$SRC/aio_tools.py" "$SRC/process_tools.json" "$DST/"
cp -p "$SRC/vendor/kimi_cu_mcp_wrapper.py" "$DST/kimi_cu_mcp_wrapper.py"
chmod 755 "$DST/server.py" "$DST/shim.py" "$DST/aio_tools.py"

echo "deployed=$DST"
echo "pre_deploy_backup=$BK"

if [ "$DO_RESTART" -ne 1 ]; then
  echo "files_deployed=1"
  echo "restart_skipped=1"
  exit 0
fi

# 记录重启前的 socket inode：server.py 启动时会 unlink 旧 socket 再 bind，
# inode 变化即证明新进程真的 bind 过（新代码已生效）。
OLD_INODE=""
if [ -S "$SOCK" ]; then
  OLD_INODE="$(ls -i "$SOCK" 2>/dev/null | awk '{print $1}' || true)"
fi

# 2026-12-11：重启前先保证工具清单快照存在。
#   理由：server 0.1.3 起 tools/list 在重启窗口期靠 <配置目录>/tool_manifest.json 补位；
#   该文件缺失时窗口内工具表会退化（下游可把缺项记成 unknown tool，实测 KimiCU 断链）。
#   已有快照则不动；缺失就在旧进程还活着时从在役中枢播种，播种失败只告警不阻断部署。
if [ -S "$SOCK" ] && [ ! -f "$DST/tool_manifest.json" ]; then
  if "$PY" "$SRC/scripts/seed_tool_manifest.py" >/tmp/aio_seed_manifest.out 2>&1; then
    echo "tool_manifest_seeded=$(sed -n '2p' /tmp/aio_seed_manifest.out)"
  else
    echo "warn: tool_manifest.json 缺失且播种失败（重启窗口期 tools/list 可能缺项）：" >&2
    tail -3 /tmp/aio_seed_manifest.out >&2 || true
  fi
fi

# P3：kickstart 与 load 都失败 → 立即非零退出，不再空跑整个健康检查等待。
if ! launchctl kickstart -k "gui/$(id -u)/$LABEL" 2>/dev/null; then
  if ! launchctl load -w "$HOME/Library/LaunchAgents/$LABEL.plist"; then
    echo "deploy_failed: launchctl kickstart 与 load 均失败（label=${LABEL}）" >&2
    echo "pre_deploy_backup=$BK" >&2
    exit 1
  fi
fi

# D5 + D8：就绪 = 真连接 + initialize 往返（socket 文件存在不算就绪）；
#         且必须观察到 socket inode 变化，否则说明服务未真正重启（可能是旧进程在扛）。
#         总预算 WAIT_BUDGET_SEC，单次探测超时 HC_TIMEOUT。
START_TS=$(date +%s)
READY=0
while : ; do
  NOW=$(date +%s)
  ELAPSED=$((NOW - START_TS))
  if [ "$ELAPSED" -ge "$WAIT_BUDGET_SEC" ]; then
    break
  fi
  NEW_INODE=""
  if [ -S "$SOCK" ]; then
    NEW_INODE="$(ls -i "$SOCK" 2>/dev/null | awk '{print $1}' || true)"
  fi
  if [ -n "$NEW_INODE" ] && [ "$NEW_INODE" != "$OLD_INODE" ]; then
    if "$PY" "$SRC/deploy_support.py" health-check --socket "$SOCK" \
         --timeout "$HC_TIMEOUT" >/dev/null 2>&1; then
      READY=1
      break
    fi
  fi
  sleep 0.5
done

if [ "$READY" -ne 1 ]; then
  echo "deploy_failed: 等待 ${WAIT_BUDGET_SEC}s 后服务仍未通过 initialize 健康检查（socket inode 未变化或服务不可用）" >&2
  echo "pre_deploy_backup=$BK" >&2
  echo "排查：tail -50 '$LOG_DIR'/aio-mcp-*.log" >&2
  exit 1
fi

echo "socket=$(ls -l "$SOCK" 2>/dev/null || echo missing)"
echo "server_pid=$(pgrep -f "$DST/server.py" | head -1)"
echo "health_ok=1"
echo "socket_inode_changed=1"