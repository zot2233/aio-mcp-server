#!/bin/sh
# 部署 server/shim/配置到 launchd 实际运行目录，并重启 com.aisandbox.aio-mcp。
set -eu

SRC="$(cd "$(dirname "$0")" && pwd)"
DST="$HOME/.config/aisandbox/aio-mcp"
LOG_DIR="$HOME/Library/Mobile Documents/com~apple~CloudDocs/AISandbox/AI_sync/logs/aio-mcp"
TS="$(date +%Y%m%d_%H%M%S)"
BK="$HOME/.Trash/${TS}_pre-deploy-aio-mcp"

mkdir -p "$DST" "$LOG_DIR" "$BK"
if [ -f "$DST/server.py" ]; then
  cp -p "$DST/server.py" "$DST/shim.py" "$DST/auth.py" "$DST/http_transport.py" \
    "$DST/upstreams.json" "$DST/process_tools.json" "$BK/" 2>/dev/null || true
fi

cp -p "$SRC/server.py" "$SRC/shim.py" "$SRC/auth.py" "$SRC/http_transport.py" \
  "$SRC/probe.py" "$SRC/upstreams.json" "$SRC/process_tools.json" "$DST/"
cp -p "$SRC/vendor/kimi_cu_mcp_wrapper.py" "$DST/kimi_cu_mcp_wrapper.py"
chmod 755 "$DST/server.py" "$DST/shim.py"

launchctl kickstart -k "gui/$(id -u)/com.aisandbox.aio-mcp" 2>/dev/null || \
  launchctl load -w "$HOME/Library/LaunchAgents/com.aisandbox.aio-mcp.plist"

i=0
while [ "$i" -lt 60 ]; do
  if [ -S "$HOME/.config/aisandbox/aio-mcp/server.sock" ]; then
    break
  fi
  sleep 0.5
  i=$((i + 1))
done

echo "deployed=$DST"
echo "pre_deploy_backup=$BK"
echo "socket=$(ls -l "$HOME/.config/aisandbox/aio-mcp/server.sock" 2>/dev/null || echo missing)"
echo "server_pid=$(pgrep -f '/.config/aisandbox/aio-mcp/server.py' | head -1)"
