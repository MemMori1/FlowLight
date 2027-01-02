#!/bin/bash
# P5 打包：release 构建 → FlowLight.app（Info.plist + 图标 + 稳定证书签名）
# 签名优先用 Apple Development 证书：designated requirement 按 bundle id + 团队固定，
# 屏幕录制等 TCC 授权跨构建不失效（ad-hoc 签名按 cdhash 记授权，每次打包都作废）。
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
  <key>NSMicrophoneUsageDescription</key><string>FlowLight 需要访问音频输入设备才能采集源音频，并可把麦克风混入监听与录制。</string>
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
for m in RIFE-640 RIFE-768; do
  if [ -d "$ROOT/Resources/$m.mlpackage" ]; then
    cp -R "$ROOT/Resources/$m.mlpackage" "$APP/Contents/Resources/$m.mlpackage"
    echo "已打包 $m 模型 $(du -sh "$APP/Contents/Resources/$m.mlpackage" | cut -f1)"
  fi
done
cp "$ROOT/Resources/LICENSE-RIFE" "$APP/Contents/Resources/LICENSE-RIFE" 2>/dev/null || true

echo "== 5/5 签名 =="
SIGN_IDENTITY="${FL_SIGN_IDENTITY:-Apple Development: wcg142857@gmail.com (HAVX4C7Q25)}"
if security find-identity -v -p codesigning | grep -Fq "\"$SIGN_IDENTITY\""; then
  echo "使用稳定证书签名：$SIGN_IDENTITY"
  codesign --force --deep --sign "$SIGN_IDENTITY" --identifier com.flowlight.app --timestamp=none "$APP"
else
  echo "警告：找不到证书 $SIGN_IDENTITY，回退 ad-hoc 签名（TCC 授权每次打包都会失效）" >&2
  codesign --force --deep --sign - --timestamp=none "$APP"
fi
codesign --verify --deep --strict "$APP" && echo "签名校验 OK"
codesign -dvv "$APP" 2>&1 | grep -E "^(Identifier|TeamIdentifier|Signature|Authority)=" || true
codesign -d -r- "$APP" 2>&1 | grep designated || true
plutil -lint "$APP/Contents/Info.plist"
echo
echo "产物：$APP"
du -sh "$APP"
ls -la "$APP/Contents/MacOS"
