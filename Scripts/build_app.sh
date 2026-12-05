#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-$(tr -d "[:space:]" < "$ROOT_DIR/VERSION")}"
VERSION="${VERSION#v}"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/Akron Desktop.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
ENTITLEMENTS="$ROOT_DIR/Entitlements/AkronDesktop.entitlements"

echo "==> Building AkronDesktop and akronctl (release)..."
cd "$ROOT_DIR"
mkdir -p /tmp/akron-swift-tmp/clang /tmp/akron-swift-home
if [[ -z "${SDKROOT:-}" && -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
fi
HOME=/tmp/akron-swift-home TMPDIR=/tmp/akron-swift-tmp CLANG_MODULE_CACHE_PATH=/tmp/akron-swift-tmp/clang swift build -c release --disable-sandbox

BIN_DIR="$(HOME=/tmp/akron-swift-home TMPDIR=/tmp/akron-swift-tmp CLANG_MODULE_CACHE_PATH=/tmp/akron-swift-tmp/clang swift build -c release --disable-sandbox --show-bin-path)"
GUI_BIN="$BIN_DIR/AkronDesktop"
CLI_BIN="$BIN_DIR/akronctl"

if [[ ! -f "$GUI_BIN" || ! -f "$CLI_BIN" ]]; then
    echo "Error: Release binaries not found in $BIN_DIR" >&2
    exit 1
fi

echo "==> Generating AppIcon.icns from Akron Logic 3D brand mark..."
ICON_TMP="$(mktemp -d /tmp/akron-icon.XXXXXX)"
trap 'rm -rf "$ICON_TMP"' EXIT

SOURCE_MARK_PNG="$ROOT_DIR/Resources/Brand/akron-mark-3d.png"
MASTER_ICON_PNG="$ROOT_DIR/Resources/Brand/akron-desktop-icon-1024.png"

cat > "$ICON_TMP/gen_icon.swift" <<'SWIFT'
import AppKit
import Foundation

let sourceMarkPath = CommandLine.arguments[1]
let outMasterPNG = CommandLine.arguments[2]
let outICNS = CommandLine.arguments[3]

guard let markImage = NSImage(contentsOfFile: sourceMarkPath) else {
    fputs("Failed to load 3D brand mark at \(sourceMarkPath)\n", stderr)
    exit(1)
}

func renderIconData(px: Int) -> Data {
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
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    ctx.imageInterpolation = .high
    NSGraphicsContext.current = ctx

    let s = CGFloat(px)
    let inset = s * 0.0975
    let cardRect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let radius = s * 0.185
    let squircle = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)

    // Subtle elevation drop shadow under macOS squircle tile
    if px >= 64 {
        NSGraphicsContext.saveGraphicsState()
        let tileShadow = NSShadow()
        tileShadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
        tileShadow.shadowOffset = NSSize(width: 0, height: -s * 0.018)
        tileShadow.shadowBlurRadius = s * 0.035
        tileShadow.set()
        NSColor.black.setFill()
        squircle.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    // Clip to squircle and paint deep midnight-slate metallic backdrop
    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()

    let bgGradient = NSGradient(colorsAndLocations:
        (NSColor(calibratedRed: 0.08, green: 0.16, blue: 0.13, alpha: 1.0), 0.0),
        (NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.05, alpha: 1.0), 0.55),
        (NSColor(calibratedRed: 0.02, green: 0.04, blue: 0.03, alpha: 1.0), 1.0)
    )!
    bgGradient.draw(in: cardRect, angle: -52)

    // Subtle carbon-fiber diagonal weave lines inside app icon tile
    if px >= 128 {
        NSGraphicsContext.saveGraphicsState()
        NSColor(calibratedWhite: 1.0, alpha: 0.04).setStroke()
        let weavePath = NSBezierPath()
        weavePath.lineWidth = max(1.0, s * 0.004)
        let step = max(8.0, s * 0.028)
        var offset: CGFloat = -s
        while offset < s * 2 {
            weavePath.move(to: NSPoint(x: offset, y: 0))
            weavePath.line(to: NSPoint(x: offset + s, y: s))
            offset += step
        }
        weavePath.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    // Ambient emerald-green radial glow behind the 3D Akron mark
    let glowCenter = NSPoint(x: s * 0.54, y: s * 0.50)
    let glowGradient = NSGradient(
        starting: NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 0.42),
        ending: NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 0.0)
    )!
    glowGradient.draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: s * 0.40, options: [.drawsAfterEndingLocation])

    // Draw official 3D brushed-aluminium Akron mark preserving 518:508 aspect ratio
    let markWidth = s * 0.625
    let markHeight = markWidth * (508.0 / 518.0)
    let markRect = NSRect(
        x: (s - markWidth) * 0.5 + s * 0.005,
        y: (s - markHeight) * 0.5,
        width: markWidth,
        height: markHeight
    )

    NSGraphicsContext.saveGraphicsState()
    if px >= 64 {
        let markShadow = NSShadow()
        markShadow.shadowColor = NSColor.black.withAlphaComponent(0.58)
        markShadow.shadowOffset = NSSize(width: 0, height: -s * 0.015)
        markShadow.shadowBlurRadius = s * 0.028
        markShadow.set()
    }
    markImage.draw(
        in: markRect,
        from: NSRect(origin: .zero, size: markImage.size),
        operation: .sourceOver,
        fraction: 1.0
    )
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()

    // Subtle luminous emerald rim on squircle edge
    squircle.lineWidth = max(1.0, s * 0.012)
    NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.42).setStroke()
    squircle.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var renderedBySize: [Int: Data] = [:]
for px in [16, 32, 64, 128, 256, 512, 1024] {
    renderedBySize[px] = renderIconData(px: px)
}

if let masterData = renderedBySize[1024] {
    try masterData.write(to: URL(fileURLWithPath: outMasterPNG))
}

let chunksSpec: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),
    ("icp6", 64),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024)
]

var body = Data()
for (code, px) in chunksSpec {
    let png = renderedBySize[px]!
    body.append(contentsOf: code.utf8)
    var chunkLen = UInt32(8 + png.count).bigEndian
    body.append(Data(bytes: &chunkLen, count: 4))
    body.append(png)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
icns.append(Data(bytes: &totalLen, count: 4))
icns.append(body)

try icns.write(to: URL(fileURLWithPath: outICNS))
SWIFT

HOME=/tmp/akron-swift-home TMPDIR=/tmp/akron-swift-tmp CLANG_MODULE_CACHE_PATH=/tmp/akron-swift-tmp/clang swift "$ICON_TMP/gen_icon.swift" "$SOURCE_MARK_PNG" "$MASTER_ICON_PNG" "$ICON_TMP/AppIcon.icns"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
touch "$DIST_DIR/.metadata_never_index"

cp "$GUI_BIN" "$MACOS_DIR/AkronDesktop"
cp "$CLI_BIN" "$MACOS_DIR/akronctl"
chmod +x "$MACOS_DIR/AkronDesktop" "$MACOS_DIR/akronctl"
cp "$ICON_TMP/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
cp "$SOURCE_MARK_PNG" "$RESOURCES_DIR/akron-mark-3d.png"
cp "$MASTER_ICON_PNG" "$RESOURCES_DIR/akron-desktop-icon-1024.png"

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Akron Desktop</string>
    <key>CFBundleExecutable</key>
    <string>AkronDesktop</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.akron.desktop</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Akron Desktop</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>Akron Desktop shares your Mac camera with Windows and Linux virtual machines when Camera Passthrough is enabled.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Akron Desktop shares your Mac microphone with virtual machines when Audio Input is enabled.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>Akron Desktop shares your Mac Desktop folder with virtual machines via Mac Files.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>Akron Desktop shares your Mac Downloads folder with virtual machines via Mac Files.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>Akron Desktop shares your Mac Documents folder with virtual machines via Mac Files.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>akronvm</string>
                <string>pvm</string>
                <string>utm</string>
                <string>vmwarevm</string>
                <string>ova</string>
                <string>ovf</string>
                <string>vbox</string>
                <string>qcow2</string>
                <string>vmdk</string>
                <string>vhdx</string>
                <string>vhd</string>
                <string>vdi</string>
                <string>img</string>
                <string>iso</string>
            </array>
            <key>CFBundleTypeName</key>
            <string>Virtual Machine or Disk Image</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSTypeIsPackage</key>
            <true/>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "==> Signing binaries with Virtualization entitlement..."
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$MACOS_DIR/akronctl"
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP_DIR"

echo "==> Verifying signature..."
codesign --verify --deep --strict "$APP_DIR"
touch "$APP_DIR"
echo "Done: $APP_DIR"
