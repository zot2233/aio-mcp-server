#!/bin/sh
# 使用官方 macOS 27 SDK 构建 GUI；无任何材质模拟分支。
set -eu
cd "$(dirname "$0")"
SDK=$(xcrun --sdk macosx --show-sdk-path)
OUT=build/AIOMCPManager.app
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp gui/Info.plist "$OUT/Contents/Info.plist"
swiftc -sdk "$SDK" -target arm64-apple-macos27.0 -O \
    gui/AIOMCPManagerApp.swift gui/AIOMCPManager.swift \
    -o "$OUT/Contents/MacOS/AIOMCPManager"
codesign --force --deep --sign - "$OUT" >/dev/null 2>&1 || true
echo "built $OUT"
