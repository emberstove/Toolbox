#!/bin/zsh
# 停止并移除应用与 LaunchAgent（保留 ~/.config/toolbox 中的脚本与配置）
set -euo pipefail

launchctl bootout "gui/$UID/local.toolbox" >/dev/null 2>&1 || true
pkill -f "Toolbox.app/Contents/MacOS/ToolboxAgent" 2>/dev/null || true
pkill -f "Toolbox.app/Contents/MacOS/Toolbox" 2>/dev/null || true
pkill -f "Toolbox Panel.app/Contents/MacOS/ToolboxPanel" 2>/dev/null || true
sleep 0.5

rm -f "$HOME/Library/LaunchAgents/local.toolbox.plist"
rm -rf "$HOME/Applications/Toolbox.app" "$HOME/Applications/Toolbox Panel.app"
rm -rf "$HOME/Library/Application Support/Toolbox"
rm -f "$HOME/.config/toolbox/status.json" "$HOME/.config/toolbox/registry.json"

echo "uninstalled. 配置与脚本保留在 ~/.config/toolbox"
