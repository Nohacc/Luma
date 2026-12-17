#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Luma"
VERSION="${LUMA_VERSION:-1.0.0}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
DMG_PATH="$BUILD_DIR/$APP_NAME.dmg"
VOL_NAME="$APP_NAME"

# Build fresh release app if missing or --rebuild passed
if [[ ! -d "$APP_BUNDLE" || "${1:-}" == "--rebuild" ]]; then
  "$ROOT_DIR/scripts/build_app.sh"
fi

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "❌ App bundle not found at $APP_BUNDLE"
  exit 1
fi

STAGE_DIR="$(mktemp -d /tmp/LumaDMG.XXXXXX)"
RW_DMG="$STAGE_DIR/${APP_NAME}-rw.dmg"
DMG_ROOT="$STAGE_DIR/root"
MOUNT_DIR=""

cleanup() {
  if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

echo "📦 Staging $APP_NAME.app for distribution..."
mkdir -p "$DMG_ROOT/.background"
ditto --norsrc "$APP_BUNDLE" "$DMG_ROOT/$APP_NAME.app"
xattr -cr "$DMG_ROOT/$APP_NAME.app" 2>/dev/null || true

# Use Developer ID if provided, otherwise clean ad-hoc signing for public distribution
# (avoids referencing a private self-signed Keychain cert on other users' Macs).
DIST_SIGN_IDENTITY="${LUMA_DMG_SIGN_IDENTITY:--}"
echo "🔏 Signing distributable $APP_NAME.app with identity: $DIST_SIGN_IDENTITY"
codesign --force --deep --sign "$DIST_SIGN_IDENTITY" "$DMG_ROOT/$APP_NAME.app"

ln -s /Applications "$DMG_ROOT/Applications"

# Copy volume icon if present
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  cp -X "$ROOT_DIR/Resources/AppIcon.icns" "$DMG_ROOT/.VolumeIcon.icns"
fi

# Generate sleek Retina 2x dark-glass DMG background image via CoreGraphics
echo "🎨 Rendering DMG installer background..."
BG_PNG="$DMG_ROOT/.background/background.png"
swift - "$BG_PNG" "$VERSION" << 'SWIFT'
import AppKit
import CoreGraphics
import Foundation

let outPath = CommandLine.arguments[1]
let version = CommandLine.arguments[2]

let logicalW: CGFloat = 600
let logicalH: CGFloat = 380
let scale: CGFloat = 2
let pxW = Int(logicalW * scale)
let pxH = Int(logicalH * scale)

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: pxW,
    pixelsHigh: pxH,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else { exit(1) }

rep.size = NSSize(width: logicalW, height: logicalH)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
guard let ctx = NSGraphicsContext.current?.cgContext else { exit(1) }

// Deep obsidian gradient backdrop
let cs = CGColorSpaceCreateDeviceRGB()
let bgColors = [
    CGColor(red: 0.05, green: 0.06, blue: 0.09, alpha: 1.0),
    CGColor(red: 0.09, green: 0.11, blue: 0.16, alpha: 1.0),
    CGColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 1.0)
] as CFArray
if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.5, 1.0]) {
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: logicalH), end: CGPoint(x: logicalW, y: 0), options: [])
}

// Soft ambient aurora glow behind center arrow
let glowColors = [
    CGColor(red: 0.25, green: 0.78, blue: 0.96, alpha: 0.18),
    CGColor(red: 0.45, green: 0.42, blue: 0.95, alpha: 0.08),
    CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
] as CFArray
if let rad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 0.55, 1.0]) {
    ctx.drawRadialGradient(
        rad,
        startCenter: CGPoint(x: logicalW * 0.5, y: logicalH * 0.52),
        startRadius: 10,
        endCenter: CGPoint(x: logicalW * 0.5, y: logicalH * 0.52),
        endRadius: 230,
        options: []
    )
}

// Subtle glass card around the drop zone
let cardRect = CGRect(x: 42, y: 82, width: logicalW - 84, height: 210)
let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 24, cornerHeight: 24, transform: nil)
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.045))
ctx.addPath(cardPath)
ctx.fillPath()
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.12))
ctx.setLineWidth(1.0)
ctx.addPath(cardPath)
ctx.strokePath()

// Crisp centered arrow pointing from Luma.app (x=175) -> Applications (x=425)
let arrowY: CGFloat = 192
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.65))
ctx.setLineWidth(2.6)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.beginPath()
ctx.move(to: CGPoint(x: 268, y: arrowY))
ctx.addLine(to: CGPoint(x: 332, y: arrowY))
ctx.move(to: CGPoint(x: 318, y: arrowY + 11))
ctx.addLine(to: CGPoint(x: 332, y: arrowY))
ctx.addLine(to: CGPoint(x: 318, y: arrowY - 11))
ctx.strokePath()

// Header title
let titleStyle = NSMutableParagraphStyle()
titleStyle.alignment = .center
let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 22, weight: .bold),
    .foregroundColor: NSColor.white.withAlphaComponent(0.95),
    .paragraphStyle: titleStyle
]
("Luma  v" + version as NSString).draw(
    in: CGRect(x: 0, y: logicalH - 58, width: logicalW, height: 32),
    withAttributes: titleAttrs
)

// Instruction footer
let subAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
    .foregroundColor: NSColor.white.withAlphaComponent(0.68),
    .paragraphStyle: titleStyle
]
("Drag Luma into Applications to install  •  Kéo Luma vào Applications" as NSString).draw(
    in: CGRect(x: 0, y: 34, width: logicalW, height: 24),
    withAttributes: subAttrs
)

NSGraphicsContext.restoreGraphicsState()

if let pngData = rep.representation(using: .png, properties: [:]) {
    try pngData.write(to: URL(fileURLWithPath: outPath))
} else {
    exit(1)
}
SWIFT

# Calculate tight read-write DMG size (app size + 25MB headroom)
SIZE_KB="$(du -sk "$DMG_ROOT" | awk '{print $1}')"
SIZE_MB="$(( (SIZE_KB / 1024) + 28 ))"

echo "💿 Creating read-write DMG (${SIZE_MB}MB)..."
hdiutil create \
  -srcfolder "$DMG_ROOT" \
  -volname "$VOL_NAME" \
  -fs HFS+ \
  -fsargs "-c c=64,a=16,e=16" \
  -format UDRW \
  -size "${SIZE_MB}m" \
  "$RW_DMG" >/dev/null

echo "🔧 Mounting and styling Finder window..."
ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
MOUNT_DIR="$(echo "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
if [[ -z "$MOUNT_DIR" || ! -d "$MOUNT_DIR" ]]; then
  echo "❌ Failed to determine mount directory"
  exit 1
fi

# Mark custom volume icon bit if SetFile is available
if command -v SetFile >/dev/null 2>&1 && [[ -f "$MOUNT_DIR/.VolumeIcon.icns" ]]; then
  SetFile -a C "$MOUNT_DIR" || true
  SetFile -a V "$MOUNT_DIR/.VolumeIcon.icns" || true
fi

# Configure Finder icon layout (best-effort; never breaks headless builds)
osascript << APPLESCRIPT || echo "⚠️ Finder window styling skipped (Apple Events not granted), DMG content is intact."
tell application "Finder"
    tell disk "$VOL_NAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {240, 160, 840, 540}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 108
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.png"
        set position of item "$APP_NAME.app" of container window to {170, 188}
        set position of item "Applications" of container window to {430, 188}
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT

sync
hdiutil detach "$MOUNT_DIR" >/dev/null
MOUNT_DIR=""

echo "🗜️ Compressing final read-only DMG ($DMG_PATH)..."
rm -f "$DMG_PATH"
hdiutil convert "$RW_DMG" \
  -format UDZO \
  -imagekey zlib-level=9 \
  -o "$DMG_PATH" >/dev/null

echo "🔍 Verifying DMG integrity..."
hdiutil verify "$DMG_PATH" >/dev/null

FINAL_SIZE="$(du -sh "$DMG_PATH" | awk '{print $1}')"
SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
echo "✅ Done! Created: $DMG_PATH ($FINAL_SIZE)"
echo "🔑 SHA-256: $SHA256"
