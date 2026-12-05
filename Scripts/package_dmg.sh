#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-$(tr -d "[:space:]" < "$ROOT_DIR/VERSION")}"
VERSION="${VERSION#v}"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/Akron Desktop.app"
DMG_PATH="$DIST_DIR/Akron-Desktop-v${VERSION}-macOS-arm64.dmg"
ZIP_PATH="$DIST_DIR/Akron-Desktop-v${VERSION}-macOS-arm64.zip"
SHA_PATH="$DIST_DIR/SHA256SUMS.txt"
APPCAST_PATH="$DIST_DIR/appcast.xml"

"$ROOT_DIR/Scripts/build_app.sh" "$VERSION"

# Install cleanly into /Applications when writable so Spotlight/Launchpad always run the newest build
if [[ -w /Applications ]]; then
    echo "==> Updating /Applications/Akron Desktop.app..."
    # Copy beside the old app, verify, then swap: never leaves /Applications without the app,
    # and never leaves a second copy behind.
    NEW_APP="/Applications/.Akron Desktop.app.new"
    OLD_APP="/Applications/.Akron Desktop.app.old"
    rm -rf "$NEW_APP" "$OLD_APP"
    ditto "$APP_DIR" "$NEW_APP"
    codesign --verify --deep --strict "$NEW_APP"
    if [[ -d "/Applications/Akron Desktop.app" ]]; then mv "/Applications/Akron Desktop.app" "$OLD_APP"; fi
    mv "$NEW_APP" "/Applications/Akron Desktop.app"
    rm -rf "$OLD_APP"
fi

echo "==> Packaging ZIP archive ($ZIP_PATH)..."
rm -f "$ZIP_PATH" "$DMG_PATH" "$SHA_PATH" "$APPCAST_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"

echo "==> Packaging macOS DMG installer ($DMG_PATH)..."
DMG_STAGING="$(mktemp -d /tmp/akron-dmg.XXXXXX)"
trap 'rm -rf "$DMG_STAGING"' EXIT
ditto "$APP_DIR" "$DMG_STAGING/Akron Desktop.app"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create \
    -volname "Akron Desktop v${VERSION}" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_PATH"

if [[ -d "/Applications/Akron Desktop.app" ]]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP_DIR" >/dev/null 2>&1 || true
    rm -rf "$APP_DIR"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/Akron Desktop.app" >/dev/null 2>&1 || true
fi

echo "==> Computing SHA-256 checksums and appcast.xml..."
(
    cd "$DIST_DIR"
    shasum -a 256 "Akron-Desktop-v${VERSION}-macOS-arm64.dmg" "Akron-Desktop-v${VERSION}-macOS-arm64.zip" > "$SHA_PATH"
)

ZIP_SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
ZIP_LEN="$(stat -f%z "$ZIP_PATH")"
PUB_DATE="$(date -R)"

cat > "$APPCAST_PATH" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:akron="https://akronlogic.com/ns/appcast">
  <channel>
    <title>Akron Desktop Releases</title>
    <description>Native Apple Silicon Virtual Machine Suite</description>
    <language>en</language>
    <item>
      <title>Akron Desktop v${VERSION}</title>
      <pubDate>${PUB_DATE}</pubDate>
      <version>${VERSION}</version>
      <description><![CDATA[
        <h3>Akron Desktop v${VERSION}</h3>
        <ul>
          <li>Apple Metal 120 Hz Display Engine &amp; 3D GPU support</li>
          <li>Native M-Series Mac FaceTime &amp; Continuity Camera sharing (USB/IP UVC 1.1) + Duplex Mic</li>
          <li>Hardware TPM 2.0 (swtpm) &amp; Live Physical USB 3.0 Passthrough</li>
          <li>Built-in MCP Server (akronctl mcp-serve) with 13 VM &amp; GUI automation tools</li>
          <li>Akron Coherence Mode (Ctrl+Cmd+C) &amp; Guest Tools v2.3.0</li>
          <li>Mac-style copy &amp; paste in every guest: Cmd+C/V/X/A/Z map to Ctrl, two-way clipboard on Windows 11 ARM64, Caps Lock follows the Mac</li>
          <li>Older Windows guest agents update themselves in place, no reboot</li>
          <li>Built-in Mac Files WebDAV host server &amp; zero-hang VM power watchdog</li>
          <li>1-Click Kali Linux, Ubuntu, &amp; Windows 11 QEMU HVF support with live session reattach</li>
        </ul>
      ]]></description>
      <enclosure url="https://github.com/faysaliteng/akron-desktop/releases/download/v${VERSION}/Akron-Desktop-v${VERSION}-macOS-arm64.zip"
                 sparkle:version="${VERSION}"
                 sparkle:shortVersionString="${VERSION}"
                 akron:sha256="${ZIP_SHA}"
                 length="${ZIP_LEN}"
                 type="application/octet-stream" />
    </item>
  </channel>
</rss>
XML

echo "==> Packaged Artifacts:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$SHA_PATH" "$APPCAST_PATH"
cat "$SHA_PATH"
