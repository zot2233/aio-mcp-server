#!/bin/sh
# 使用官方 macOS 27 SDK 构建 GUI；无任何材质模拟分支。
set -eu
cd "$(dirname "$0")"
SDK=$(xcrun --sdk macosx --show-sdk-path)
OUT=build/AIOMCPManager.app
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp gui/Info.plist "$OUT/Contents/Info.plist"
# F-02（2026-12-22）：CFBundleShortVersionString 从 server.py VERSION 单源注入构建产物，
# 防 gui/Info.plist 手改漂移；CFBundleVersion（build 号）保持手维，不在本脚本注入。
VER=$(sed -n 's/^VERSION = "\(.*\)"$/\1/p' server.py | head -1)
[ -n "$VER" ] || { echo "无法从 server.py 读到 VERSION" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VER" "$OUT/Contents/Info.plist"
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
# 夜间版图标（*-dark.png）：与日间版同源生成，统一通配符复制。
for f in gui/Resources/*-dark.png; do
    [ -e "$f" ] && cp "$f" "$OUT/Contents/Resources/"
done
# 下游 IDE 真实 logo（本机 .app 图标提取）；在线彩色 / 离线灰度。
# 用通配符复制，新增客户端的 ide-*.png 不再需要手工改清单。
for f in gui/Resources/ide-*.png; do
    cp "$f" "$OUT/Contents/Resources/"
done
swiftc -sdk "$SDK" -target arm64-apple-macos27.0 -O -disable-sandbox \
    gui/AIOMCPManagerApp.swift gui/AIOMCPManager.swift gui/L10n.swift gui/MainWindowVisibility.swift gui/RuntimeDiag.swift gui/HelpHover.swift \
    gui/ClientCatalog.swift gui/WindowLayout.swift gui/IDEIconStyle.swift \
    -o "$OUT/Contents/MacOS/AIOMCPManager"
# F-03（2026-12-22）：签名失败不再吞错（坏签名禁止出货）；去掉已弃用的 --deep
#（包内无嵌套代码）；构建尾 verify --strict fail-fast，对齐 build_secretmgr.sh 做法。
codesign --force --sign - "$OUT"
codesign --verify --strict "$OUT" || { echo "签名校验失败：$OUT" >&2; exit 1; }
echo "built $OUT"
