#!/bin/zsh
# 构建并安装：功能脚本 + 默认配置 + LaunchAgent（后台宿主登录自启）
set -euo pipefail

SRC_DIR="${0:A:h}"

# 旧版把面板单独装成第二个 App，这里把遗留的 Toolbox Panel.app 移入废纸篓
OLD_PANEL="$HOME/Applications/Toolbox Panel.app"
if [ -d "$OLD_PANEL" ]; then
  pkill -f "Toolbox Panel.app/Contents/MacOS/ToolboxPanel" 2>/dev/null || true
  mkdir -p "$HOME/.Trash"
  mv "$OLD_PANEL" "$HOME/.Trash/Toolbox Panel.app.$(date +%H%M%S)" 2>/dev/null || rm -rf "$OLD_PANEL"
fi

"$SRC_DIR/build.sh"

CONFIG_DIR="$HOME/.config/toolbox"
SCRIPTS_DIR="$CONFIG_DIR/scripts"
mkdir -p "$SCRIPTS_DIR" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cp "$SRC_DIR"/scripts/*.js "$SCRIPTS_DIR"/

# 默认启用项：dock-click-hide 开，dock-click-minimize 关
if [ ! -f "$CONFIG_DIR/features.json" ]; then
  cat > "$CONFIG_DIR/features.json" <<'JSON'
{
  "dock-click-hide": true,
  "dock-click-minimize": false
}
JSON
fi

EXEC_PATH="$HOME/Applications/Toolbox.app/Contents/MacOS/ToolboxAgent"
LOG_PATH="$HOME/Library/Logs/Toolbox.log"
PLIST="$HOME/Library/LaunchAgents/local.toolbox.plist"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>local.toolbox</string>
    <key>ProgramArguments</key>
    <array><string>$EXEC_PATH</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$LOG_PATH</string>
    <key>StandardErrorPath</key><string>$LOG_PATH</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$UID/local.toolbox" >/dev/null 2>&1 || true
pkill -f "Toolbox.app/Contents/MacOS/ToolboxAgent" 2>/dev/null || true
if ! launchctl bootstrap "gui/$UID" "$PLIST" >/dev/null 2>&1; then
  echo "launchctl bootstrap 失败，改为直接启动当前实例（下次登录仍由 LaunchAgent 自启）"
  "$EXEC_PATH" >/dev/null 2>&1 &
  disown 2>/dev/null || true
fi
echo "installed."
echo "  app    : ~/Applications/Toolbox.app"
echo "  config : $CONFIG_DIR"
echo "  log    : $LOG_PATH"
