#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="$ROOT/build/Tessera.app"
RESOURCES="$ROOT/mac/Sources/Tessera/Resources"
DESTINATION="$HOME/Desktop/方寸-测试.app"

(cd "$ROOT/core" && cargo build --release -p tessera-core)
(cd "$ROOT/mac" && TESSERA_CORE_LIB_DIR="$ROOT/core/target/release" swift build -c release)
BIN_DIR="$(cd "$ROOT/mac" && TESSERA_CORE_LIB_DIR="$ROOT/core/target/release" swift build -c release --show-bin-path)"

rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
cp "$BIN_DIR/Tessera" "$APP_PATH/Contents/MacOS/Tessera"
cp "$RESOURCES/Info.plist" "$APP_PATH/Contents/Info.plist"
if [[ -f "$RESOURCES/AppIcon.icns" ]]; then
    cp "$RESOURCES/AppIcon.icns" "$APP_PATH/Contents/Resources/AppIcon.icns"
fi
if [[ -f "$RESOURCES/AppIcon.png" ]]; then
    cp "$RESOURCES/AppIcon.png" "$APP_PATH/Contents/Resources/AppIcon.png"
fi
shopt -s nullglob
for resource in "$RESOURCES"/*.lproj "$BIN_DIR"/*.bundle; do
    ditto "$resource" "$APP_PATH/Contents/Resources/$(basename "$resource")"
done
shopt -u nullglob
if [[ -f "$RESOURCES/Shaders.metal" ]]; then
    cp "$RESOURCES/Shaders.metal" "$APP_PATH/Contents/Resources/Shaders.metal"
elif [[ -f "$ROOT/mac/Sources/Tessera/Treemap/Shaders.metal" ]]; then
    cp "$ROOT/mac/Sources/Tessera/Treemap/Shaders.metal" "$APP_PATH/Contents/Resources/Shaders.metal"
else
    echo "未找到 Shaders.metal，无法组装应用。" >&2
    exit 1
fi

if security find-identity -v -p codesigning | grep -F '"Tessera Dev"' >/dev/null; then
    codesign --force --deep --sign 'Tessera Dev' --identifier 'com.b1mango.tessera' "$APP_PATH"
    SIGNATURE='Tessera Dev 开发证书'
else
    codesign --force --deep --sign - --identifier 'com.b1mango.tessera' "$APP_PATH"
    SIGNATURE='ad-hoc 签名'
    echo '可运行 just cert 创建固定开发证书，以保持完全磁盘访问权限。'
fi
if [[ -f "$RESOURCES/AppIcon.png" ]]; then
    xcrun swift "$ROOT/scripts/set-macos-icon.swift" "$RESOURCES/AppIcon.png" "$APP_PATH"
fi
rm -rf "$DESTINATION"
ditto --rsrc --extattr "$APP_PATH" "$DESTINATION"
touch "$DESTINATION"
echo "已生成 ${DESTINATION}（${SIGNATURE}）。"
