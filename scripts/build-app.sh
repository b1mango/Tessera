#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="$ROOT/build/Tessera.app"
RESOURCES="$ROOT/mac/Sources/Tessera/Resources"
INSTALL_APP="$HOME/Applications/方寸-测试.app"
DESKTOP_LINK="$HOME/Desktop/方寸-测试.app"

(cd "$ROOT/core" && cargo build --release -p tessera-core)
(cd "$ROOT/mac" && TESSERA_CORE_LIB_DIR="$ROOT/core/target/release" swift build -c release -Xlinker -dead_strip)
BIN_DIR="$(cd "$ROOT/mac" && TESSERA_CORE_LIB_DIR="$ROOT/core/target/release" swift build -c release --show-bin-path)"

rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
cp "$BIN_DIR/Tessera" "$APP_PATH/Contents/MacOS/Tessera"
strip -x "$APP_PATH/Contents/MacOS/Tessera"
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
# Verify the signed bundle strictly BEFORE applying the custom Finder icon
# (FinderInfo + Icon\r keeps the borderless transparent 3D silhouette on macOS 27).
codesign --verify --deep --strict "$APP_PATH"
if [[ -f "$RESOURCES/AppIcon.png" ]]; then
    xcrun swift "$ROOT/scripts/set-macos-icon.swift" "$RESOURCES/AppIcon.png" "$APP_PATH"
fi
# Stop any running instance of the test app BEFORE overwriting the bundle or
# resetting TCC, so a live scan/watcher never loses FDA mid-run and triggers
# per-folder / Photos consent popups.
if pkill -f "方寸-测试.app/Contents/MacOS/Tessera" >/dev/null 2>&1; then
    sleep 0.3
fi

# Install the real test bundle under ~/Applications (a non-TCC location so
# dragging `public.file-url` into System Settings never triggers a Desktop-folder
# TCC prompt) and expose a Desktop shortcut at ~/Desktop/方寸-测试.app.
mkdir -p "$HOME/Applications"
rm -rf "$INSTALL_APP" "$DESKTOP_LINK"
ditto --rsrc --extattr "$APP_PATH" "$INSTALL_APP"
touch "$INSTALL_APP"
ln -s "$INSTALL_APP" "$DESKTOP_LINK"
codesign --verify --deep "$INSTALL_APP"

# Point LaunchServices cleanly at the ~/Applications test app instead of build/Tessera.app.
LSREGISTER='/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister'
if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -u "$APP_PATH" >/dev/null 2>&1 || true
    "$LSREGISTER" -u "$DESKTOP_LINK" >/dev/null 2>&1 || true
    "$LSREGISTER" -f "$INSTALL_APP" >/dev/null 2>&1 || true
fi

# Make every test build a fresh start: clear stale ad-hoc TCC entries (which
# otherwise stay toggled ON in System Settings with an obsolete CDHash and block
# re-authorization), remembered UserDefaults, and scan caches.
# Set TESSERA_KEEP_STATE=1 to keep permissions/settings across rebuilds.
if [[ "${TESSERA_KEEP_STATE:-0}" != "1" ]]; then
    /usr/bin/tccutil reset All com.b1mango.tessera >/dev/null 2>&1 || true
    defaults delete com.b1mango.tessera >/dev/null 2>&1 || true
    rm -rf "$HOME/Library/Caches/com.b1mango.tessera"
    STATE_NOTE='已重置 TCC 授权、偏好与扫描缓存（每次测试从全新状态开始；设 TESSERA_KEEP_STATE=1 可保留）'
else
    STATE_NOTE='已保留现有 TCC 授权与偏好（TESSERA_KEEP_STATE=1）'
fi

echo "已生成 ${INSTALL_APP}，并已在桌面创建快捷入口 ${DESKTOP_LINK}（${SIGNATURE}）。"
echo "${STATE_NOTE}"
