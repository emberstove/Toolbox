#!/bin/zsh
# 构建单一应用 Toolbox.app：
#   Contents/MacOS/Toolbox      功能面板（bundle 主可执行，用户点击图标打开的就是它）
#   Contents/MacOS/ToolboxAgent 后台宿主（辅助可执行，由 LaunchAgent 启动，持有辅助功能权限）
set -euo pipefail

SRC_DIR="${0:A:h}"
APP="$HOME/Applications/Toolbox.app"
HELPER_APP="$HOME/Library/Application Support/Toolbox/ToolboxBT.app"
ARCH="$(uname -m)"

# 代码签名：优先用本地自签名证书「Toolbox Local Signer」（Toolbox/signing 钥匙串）。
# 证书签名的指定要求是「固定 identifier + 证书指纹」，重编译不会改变；
# 因此辅助功能、蓝牙等系统授权在重编译后仍然有效，不需要重新授权。
# 找不到证书时退回 ad-hoc 签名（重编译会触发重新授权）。
SIGN_KC="$HOME/Library/Application Support/Toolbox/signing/toolbox.keychain-db"
SIGN_ID="Toolbox Local Signer"
if [ -f "$SIGN_KC" ]; then
  security unlock-keychain -p toolbox-sign "$SIGN_KC" >/dev/null 2>&1 || true
  SIGN_ID_ARGS=(--sign "$SIGN_ID")
else
  SIGN_ID_ARGS=(--sign -)
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# 1) 后台宿主（唯一需要辅助功能授权、且很少改动的进程）
xcrun clang -fobjc-arc -x objective-c -O2 -Wall -Wextra \
  -o "$APP/Contents/MacOS/ToolboxAgent" "$SRC_DIR/agent/main.m" \
  -framework AppKit -framework ApplicationServices -framework CoreFoundation -framework JavaScriptCore

# 2) 功能面板（普通 GUI，不需要任何系统权限）
xcrun swiftc -O -parse-as-library -target "$ARCH-apple-macos13.0" \
  -o "$APP/Contents/MacOS/Toolbox" "$SRC_DIR/panel/Panel.swift" \
  -framework SwiftUI -framework AppKit

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.toolbox.agent</string>
    <key>CFBundleName</key><string>Toolbox</string>
    <key>CFBundleDisplayName</key><string>Toolbox</string>
    <key>CFBundleExecutable</key><string>Toolbox</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>NSBluetoothAlwaysUsageDescription</key><string>睡眠时关闭蓝牙、唤醒后恢复开启需要控制蓝牙电源。</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# 封面图标（脚本生成，见 README）
ICON="$SRC_DIR/cover/AppIcon.icns"
if [ -f "$ICON" ]; then
  cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
fi

# 先签辅助可执行（固定 identifier），再签整个 bundle。
# 这样以后只改面板重编译主可执行时，ToolboxAgent 的签名与哈希保持不变，辅助功能授权不会失效。
codesign --force "${SIGN_ID_ARGS[@]}" -i local.toolbox.agent "$APP/Contents/MacOS/ToolboxAgent" >/dev/null
codesign --force "${SIGN_ID_ARGS[@]}" "$APP" >/dev/null

# 3) 蓝牙控制辅助应用（隐藏于 Application Support；由 LaunchServices 启动，才能调用 IOBluetooth 私有接口）
rm -rf "$HELPER_APP"
mkdir -p "$HELPER_APP/Contents/MacOS"
xcrun clang -fobjc-arc -x objective-c -O2 -Wall -Wextra \
  -o "$HELPER_APP/Contents/MacOS/ToolboxBT" "$SRC_DIR/bt_helper/main.m" -framework Foundation

cat > "$HELPER_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.toolbox.bt</string>
    <key>CFBundleName</key><string>ToolboxBT</string>
    <key>CFBundleExecutable</key><string>ToolboxBT</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSUIElement</key><true/>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSBluetoothAlwaysUsageDescription</key><string>睡眠时关闭蓝牙、唤醒后恢复开启需要控制蓝牙电源。</string>
</dict>
</plist>
PLIST

codesign --force "${SIGN_ID_ARGS[@]}" "$HELPER_APP" >/dev/null
echo "built: $APP"
echo "built: $HELPER_APP"
