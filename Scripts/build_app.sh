#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="DeskVeil"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"

cd "$ROOT_DIR"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/clang-module-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$CLANG_MODULE_CACHE_PATH}"
export TMPDIR="${TMPDIR:-/tmp/swift-tmp}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$TMPDIR"
swift build -c release --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-config --security-path /tmp/swiftpm-security -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH"

BIN_DIR="$(swift build -c release --show-bin-path --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-config --security-path /tmp/swiftpm-security)"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$BIN_DIR/DeskVeil" "$APP_BUNDLE/Contents/MacOS/DeskVeil"
cp "$BIN_DIR/deskveil-mcp" "$APP_BUNDLE/Contents/MacOS/deskveil-mcp"

# Generate standard AppIcon.icns directly in Swift (ic08/ic09/ic10 PNG chunks, sandbox-safe)
swift - "$APP_BUNDLE/Contents/Resources/AppIcon.icns" << 'SWIFT_EOF'
import AppKit
import Foundation

func renderPNG(px: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = CGFloat(px) / 1024.0
    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let card = rect.insetBy(dx: 82 * scale, dy: 82 * scale)
    let bgPath = NSBezierPath(roundedRect: card, xRadius: 210 * scale, yRadius: 210 * scale)
    let grad = NSGradient(
        starting: NSColor(red: 0.08, green: 0.12, blue: 0.24, alpha: 1.0),
        ending: NSColor(red: 0.16, green: 0.25, blue: 0.50, alpha: 1.0)
    )!
    grad.draw(in: bgPath, angle: 45)
    NSColor(red: 0.56, green: 0.72, blue: 1.0, alpha: 0.38).setStroke()
    bgPath.lineWidth = max(1, 14 * scale)
    bgPath.stroke()

    let p1 = NSBezierPath()
    p1.move(to: NSPoint(x: 310 * scale, y: 550 * scale))
    p1.line(to: NSPoint(x: 680 * scale, y: 740 * scale))
    p1.line(to: NSPoint(x: 740 * scale, y: 610 * scale))
    p1.line(to: NSPoint(x: 370 * scale, y: 420 * scale))
    p1.close()
    NSColor(red: 0.62, green: 0.76, blue: 1.0, alpha: 0.96).setFill()
    p1.fill()

    let p2 = NSBezierPath()
    p2.move(to: NSPoint(x: 285 * scale, y: 385 * scale))
    p2.line(to: NSPoint(x: 655 * scale, y: 575 * scale))
    p2.line(to: NSPoint(x: 715 * scale, y: 445 * scale))
    p2.line(to: NSPoint(x: 345 * scale, y: 255 * scale))
    p2.close()
    NSColor(red: 0.45, green: 0.62, blue: 0.98, alpha: 0.72).setFill()
    p2.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var body = Data()
for (tag, px) in [("ic08", 256), ("ic09", 512), ("ic10", 1024)] {
    let png = renderPNG(px: px)
    var chunkLen = UInt32(png.count + 8).bigEndian
    body.append(Data(tag.utf8))
    body.append(Data(bytes: &chunkLen, count: 4))
    body.append(png)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(body.count + 8).bigEndian
icns.append(Data(bytes: &totalLen, count: 4))
icns.append(body)
try icns.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
SWIFT_EOF

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>DeskVeil</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.deskveil.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DeskVeil</string>
    <key>CFBundleDisplayName</key>
    <string>栖幕 DeskVeil</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.18</string>
    <key>CFBundleVersion</key>
    <string>8</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_BUNDLE"

VERSION="0.2.18"
ARCH="$(uname -m)"
DMG_PATH="$ROOT_DIR/dist/${APP_NAME}-${VERSION}-${ARCH}.dmg"
ZIP_PATH="$ROOT_DIR/dist/${APP_NAME}-${VERSION}-${ARCH}.zip"
STAGING_DIR="/tmp/deskveil-dmg-staging"

rm -rf "$STAGING_DIR" "$DMG_PATH" "$ZIP_PATH"
mkdir -p "$STAGING_DIR"
cp -R "$APP_BUNDLE" "$STAGING_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGING_DIR/Applications"

hdiutil create -volname "${APP_NAME} ${VERSION}" -srcfolder "$STAGING_DIR" -ov -format UDZO "$DMG_PATH" >/dev/null
rm -rf "$STAGING_DIR"

ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "Built $APP_BUNDLE"
echo "Built $DMG_PATH"
echo "Built $ZIP_PATH"
