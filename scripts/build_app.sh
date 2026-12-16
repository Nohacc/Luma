#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Luma"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "🔨 Building $APP_NAME (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "❌ Binary not found at $BIN_PATH"
  exit 1
fi

echo "📦 Packaging $APP_BUNDLE..."
STAGE_DIR="$(mktemp -d /tmp/LumaBuild.XXXXXX)"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_BUNDLE="$STAGE_DIR/$APP_NAME.app"
STAGE_CONTENTS="$STAGE_BUNDLE/Contents"
STAGE_MACOS="$STAGE_CONTENTS/MacOS"
STAGE_RESOURCES="$STAGE_CONTENTS/Resources"

mkdir -p "$STAGE_MACOS" "$STAGE_RESOURCES"
cp -X "$BIN_PATH" "$STAGE_MACOS/$APP_NAME"
chmod +x "$STAGE_MACOS/$APP_NAME"

if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  cp -X "$ROOT_DIR/Resources/AppIcon.icns" "$STAGE_RESOURCES/AppIcon.icns"
fi

cat > "$STAGE_CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>vi</string>
    <key>CFBundleExecutable</key>
    <string>Luma</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.nohacc.Luma</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Luma</string>
    <key>CFBundleDisplayName</key>
    <string>Luma</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCalendarsUsageDescription</key>
    <string>Luma cần quyền đọc Apple Calendar để hiển thị đếm ngược Lịch Thi trên Dynamic Island.</string>
    <key>NSCalendarsFullAccessUsageDescription</key>
    <string>Luma cần quyền đọc Apple Calendar để hiển thị đếm ngược Lịch Thi trên Dynamic Island.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>Luma cần quyền điều khiển Spotify, Apple Music, Safari và Chrome để hiển thị và điều khiển nhạc/YouTube trên Dynamic Island.</string>
    <key>NSCameraUsageDescription</key>
    <string>Luma cần quyền Camera để mở tính năng soi gương nhanh ngay dưới tai thỏ (tự tắt ngay khi đóng).</string>
</dict>
</plist>
EOF

xattr -cr "$STAGE_BUNDLE" 2>/dev/null || true

SIGN_IDENTITY="${LUMA_SIGN_IDENTITY:-Luma Local Dev}"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$SIGN_IDENTITY\""; then
  echo "🔏 Signing $APP_NAME.app with persistent certificate ($SIGN_IDENTITY)..."
  codesign --force --deep --sign "$SIGN_IDENTITY" "$STAGE_BUNDLE"
else
  echo "🔏 Ad-hoc signing $APP_NAME.app (local cert '$SIGN_IDENTITY' not found)..."
  codesign --force --deep --sign - "$STAGE_BUNDLE"
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$BUILD_DIR"
ditto --norsrc "$STAGE_BUNDLE" "$APP_BUNDLE"

echo "✅ Done! Built: $APP_BUNDLE"
