#!/bin/bash
# P5 打包：release 构建 → FlowLight.app（Info.plist + 图标 + ad-hoc 签名）
# 用法：Scripts/make-app.sh [输出目录]（默认 ./dist）
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)
DIST="${1:-$ROOT/dist}"
APP="$DIST/FlowLight.app"
VERSION="${FL_VERSION:-0.5.0}"
BUILD="${FL_BUILD:-1}"

export CLANG_MODULE_CACHE_PATH=/tmp/mc SWIFT_MODULECACHE_PATH=/tmp/sc
echo "== 1/5 release 构建 =="
swift build -c release --disable-sandbox --scratch-path /tmp/fl-build-rel >/dev/null
BIN="$(swift build -c release --show-bin-path --disable-sandbox --scratch-path /tmp/fl-build-rel)/FlowLight"
[ -x "$BIN" ] || { echo "找不到可执行文件 $BIN"; exit 1; }

echo "== 2/5 组装 bundle =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FlowLight"
strip -S "$APP/Contents/MacOS/FlowLight" 2>/dev/null || true

echo "== 3/5 Info.plist =="
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>FlowLight</string>
  <key>CFBundleDisplayName</key><string>流光 FlowLight</string>
  <key>CFBundleIdentifier</key><string>com.flowlight.app</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>FlowLight</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSScreenCaptureUsageDescription</key><string>FlowLight 需要录制屏幕或单个软件窗口的画面，才能对它插帧和超分显示。</string>
  <key>NSCameraUsageDescription</key><string>FlowLight 需要访问采集卡（UVC 视频设备）才能采集画面。</string>
  <key>NSMicrophoneUsageDescription</key><string>FlowLight 需要访问音频输入设备才能录制采集卡的音频。</string>
  <key>NSHumanReadableCopyright</key><string>© 2027 FlowLight</string>
</dict>
</plist>
PLIST

echo "== 4/5 图标 =="
ICNS=/tmp/AppIcon.icns
if [ ! -f "$ICNS" ]; then
  PY=${FL_PYTHON:-python3}
  "$PY" Scripts/make-icon.py /tmp/FlowLight.iconset
  iconutil -c icns /tmp/FlowLight.iconset -o "$ICNS"
fi
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

echo "== 5/5 ad-hoc 签名 =="
codesign --force --deep --sign - --timestamp=none "$APP"
codesign --verify --deep --strict "$APP" && echo "签名校验 OK"
plutil -lint "$APP/Contents/Info.plist"
echo
echo "产物：$APP"
du -sh "$APP"
ls -la "$APP/Contents/MacOS"
