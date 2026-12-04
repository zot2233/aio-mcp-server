#!/bin/sh
# Rebuild the AIO MCP app icon with Apple's own toolchain.
# >=128 px uses AIOMCP-AIO.icon; <=64 px uses the simplified AIOMCP-AIO-small.icon.
# Liquid Glass is rendered by Icon Composer's ictool; no image textures.
set -eu
cd "$(dirname "$0")"

ICT="/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
[ -x "$ICT" ] || ICT="$(xcrun --find ictool)"
DETAIL="AIOMCP-AIO.icon"
SMALL="AIOMCP-AIO-small.icon"

# 只清图标自己的产物；build/AIOMCPManager.app 与 build/verify 等 GUI 验收件必须保留。
rm -rf build/AIOMCP.iconset build/ir build/AIOMCP.icns build/Assets.car png
mkdir -p build/AIOMCP.iconset build/ir png/detailed png/small

# 1. Detailed renders (128-1024)
for s in 128 256 512 1024; do
    "$ICT" "$DETAIL" --export-image --output-file "png/detailed/AIOMCP-${s}.png" \
        --platform macOS --rendition Default --width "$s" --height "$s" --scale 1
done

# 2. Simplified renders (16-64)
for s in 16 32 48 64; do
    "$ICT" "$SMALL" --export-image --output-file "png/small/AIOMCP-${s}.png" \
        --platform macOS --rendition Default --width "$s" --height "$s" --scale 1
done

# 3. Full-bleed for the legacy .icns path: ictool bakes the system squircle
#    mask into macOS renditions; composite over the document solid so the OS
#    masks exactly once. Assets.car (step 4) keeps the runtime glass stack.
for f in png/detailed/AIOMCP-*.png png/small/AIOMCP-*.png; do
    python3 flatten_alpha.py "$f" "$f.full" && mv "$f.full" "$f"
done

# 4. Icon Composer document -> asset catalog named AIOMCP (keeps glass/iconstack)
cp -R "$DETAIL" build/ir/AIOMCP.icon
"$ICT" build/ir/AIOMCP.icon --export-intermediate-representation --platform macOS \
    --output-directory build/ir
xcrun actool build/ir/AIOMCP.icon.xcassets --compile build --platform macosx \
    --minimum-deployment-target 27.0 --app-icon AIOMCP \
    --output-partial-info-plist build/partial.plist --output-format human-readable-text

# 5. .icns: simplified art at 16-64 px, detailed art at 128-1024 px
cp png/small/AIOMCP-16.png     build/AIOMCP.iconset/icon_16x16.png
cp png/small/AIOMCP-32.png     build/AIOMCP.iconset/icon_16x16@2x.png
cp png/small/AIOMCP-32.png     build/AIOMCP.iconset/icon_32x32.png
cp png/small/AIOMCP-64.png     build/AIOMCP.iconset/icon_32x32@2x.png
cp png/detailed/AIOMCP-128.png  build/AIOMCP.iconset/icon_128x128.png
cp png/detailed/AIOMCP-256.png  build/AIOMCP.iconset/icon_128x128@2x.png
cp png/detailed/AIOMCP-256.png  build/AIOMCP.iconset/icon_256x256.png
cp png/detailed/AIOMCP-512.png  build/AIOMCP.iconset/icon_256x256@2x.png
cp png/detailed/AIOMCP-512.png  build/AIOMCP.iconset/icon_512x512.png
cp png/detailed/AIOMCP-1024.png build/AIOMCP.iconset/icon_512x512@2x.png
iconutil -c icns build/AIOMCP.iconset -o build/AIOMCP.icns

# 6. Publish the artifacts next to the source documents
cp build/AIOMCP.icns AIOMCP.icns
cp build/Assets.car Assets.car

echo "icon:    $(pwd)/AIOMCP.icns"
echo "stack:   $(pwd)/Assets.car"
echo "renders: $(pwd)/png"
