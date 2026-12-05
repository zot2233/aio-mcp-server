#!/bin/sh
# 使用官方 macOS 27 SDK 构建 GUI；无任何材质模拟分支。
set -eu
cd "$(dirname "$0")"
SDK=$(xcrun --sdk macosx --show-sdk-path)
OUT=build/AIOMCPManager.app
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp gui/Info.plist "$OUT/Contents/Info.plist"
cp artwork/app-icon/AIOMCP.icns "$OUT/Contents/Resources/AIOMCP.icns"
cp artwork/app-icon/Assets.car "$OUT/Contents/Resources/Assets.car"
# GUI 通过 Bundle.main.url(..., subdirectory: "Resources") 加载这些 PNG，
# Assets.car 里并没有它们的入口，必须显式拷进 bundle，否则部署包只剩开发绝对路径。
cp gui/Resources/kimicu-triangle.png "$OUT/Contents/Resources/kimicu-triangle.png"
cp gui/Resources/github-mark.png "$OUT/Contents/Resources/github-mark.png"
cp gui/Resources/motrix-icon.png "$OUT/Contents/Resources/motrix-icon.png"
cp gui/Resources/desktop-commander-icon.png "$OUT/Contents/Resources/desktop-commander-icon.png"
cp gui/Resources/desktop-commander-color.png "$OUT/Contents/Resources/desktop-commander-color.png"
cp gui/Resources/github-color.png "$OUT/Contents/Resources/github-color.png"
cp gui/Resources/appintent.png "$OUT/Contents/Resources/appintent.png"
cp gui/Resources/ide-qoder-intl.png "$OUT/Contents/Resources/ide-qoder-intl.png"
# 下游 IDE 真实 logo（本机 .app 图标提取）；在线彩色 / 离线灰度。
for ide in kimi qoder trae workbuddy minimax zcode t3code doubao; do
    cp "gui/Resources/ide-$ide.png" "$OUT/Contents/Resources/ide-$ide.png"
done
swiftc -sdk "$SDK" -target arm64-apple-macos27.0 -O -disable-sandbox \
    gui/AIOMCPManagerApp.swift gui/AIOMCPManager.swift gui/L10n.swift \
    gui/ClientCatalog.swift gui/WindowLayout.swift \
    -o "$OUT/Contents/MacOS/AIOMCPManager"
codesign --force --deep --sign - "$OUT" >/dev/null 2>&1 || true
echo "built $OUT"
