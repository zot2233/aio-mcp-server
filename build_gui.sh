#!/bin/sh
# 使用官方 macOS 27 SDK 构建 GUI；无任何材质模拟分支。
set -eu
cd "$(dirname "$0")"
SDK=$(xcrun --sdk macosx --show-sdk-path)
OUT=build/AIOMCPManager.app
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"

# C-16a／K-07：GUI 版本由 server.py 的 VERSION 生成，Info.plist 只是模板。
# - CFBundleShortVersionString = VERSION 原文（如 0.1.3）；
# - CFBundleVersion = 数值构建号 major*10000+minor*100+patch（0.1.3 → 103），可比大小；
# 升版只改 server.py，不要手改 plist。
VERSION=$(sed -n 's/^VERSION = "\([0-9][0-9.]*\)"$/\1/p' server.py | head -n 1)
[ -n "$VERSION" ] || { echo "build_gui.sh: cannot read VERSION from server.py" >&2; exit 1; }
BUILD=$(printf '%s\n' "$VERSION" | awk -F. '{ printf "%d", ($1 * 10000) + ($2 * 100) + $3 }')
[ -n "$BUILD" ] || { echo "build_gui.sh: cannot derive CFBundleVersion from $VERSION" >&2; exit 1; }
# 优先 PlistBuddy（macOS 自带），找不到时走 sed 路径（Linux 干跑验证同一逻辑）。
PLIST_BUDDY=""
if command -v PlistBuddy >/dev/null 2>&1; then
    PLIST_BUDDY=$(command -v PlistBuddy)
elif [ -x /usr/libexec/PlistBuddy ]; then
    PLIST_BUDDY=/usr/libexec/PlistBuddy
fi
if [ -n "$PLIST_BUDDY" ]; then
    cp gui/Info.plist "$OUT/Contents/Info.plist"
    "$PLIST_BUDDY" -c "Set :CFBundleShortVersionString $VERSION" \
        "$OUT/Contents/Info.plist" >/dev/null
    "$PLIST_BUDDY" -c "Set :CFBundleVersion $BUILD" \
        "$OUT/Contents/Info.plist" >/dev/null
else
    sed -e "s/__AIO_SERVER_VERSION__/$VERSION/" -e "s/__AIO_SERVER_BUILD__/$BUILD/" \
        gui/Info.plist > "$OUT/Contents/Info.plist"
fi

# 静态断言：注入必须落到产物上，且与 server.py 同值；残留占位符即失败。
plist_value() {
    awk -v k="$1" '
        $0 ~ "<key>" k "</key>" { getline; sub(/.*<string>/, ""); sub(/<\/string>.*/, ""); print; exit }
    ' "$OUT/Contents/Info.plist"
}
[ "$(plist_value CFBundleShortVersionString)" = "$VERSION" ] || {
    echo "build_gui.sh: CFBundleShortVersionString != server.py VERSION ($VERSION)" >&2; exit 1; }
[ "$(plist_value CFBundleVersion)" = "$BUILD" ] || {
    echo "build_gui.sh: CFBundleVersion != $BUILD" >&2; exit 1; }
if grep -q "__AIO_SERVER_" "$OUT/Contents/Info.plist"; then
    echo "build_gui.sh: Info.plist 仍有未替换的版本占位符" >&2; exit 1
fi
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
    gui/AIOMCPManagerApp.swift gui/AIOMCPManager.swift gui/L10n.swift \
    gui/ClientCatalog.swift gui/WindowLayout.swift gui/IDEIconStyle.swift \
    -o "$OUT/Contents/MacOS/AIOMCPManager"
codesign --force --deep --sign - "$OUT" >/dev/null 2>&1 || true
echo "built $OUT"
