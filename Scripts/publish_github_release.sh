#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-$(tr -d "[:space:]" < "$ROOT_DIR/VERSION")}"
TAG="v${VERSION}"
REPO_NAME="${AKRON_GITHUB_REPO:-akron-desktop}"

cd "$ROOT_DIR"

if ! command -v gh >/dev/null 2>&1; then
    echo "Error: GitHub CLI (gh) is required. Install with: brew install gh" >&2
    exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "GitHub CLI is not authenticated. Run 'gh auth login' first, then re-run this script." >&2
    exit 1
fi

GH_USER="$(gh api user --jq .login)"
FULL_REPO="${GH_USER}/${REPO_NAME}"

if [[ ! -f "dist/Akron-Desktop-${TAG}-macOS-arm64.dmg" ]]; then
    "$ROOT_DIR/Scripts/package_dmg.sh" "$VERSION"
fi

if ! gh repo view "$FULL_REPO" >/dev/null 2>&1; then
    echo "==> Creating GitHub repository $FULL_REPO..."
    gh repo create "$FULL_REPO" --public --source="$ROOT_DIR" --remote=origin --description "Native Apple Silicon Virtual Machine Suite in Swift, Metal, Virtualization.framework & HVF with Coherence Mode, TPM 2.0, USB 3.0 & Built-in MCP Server"
else
    if ! git remote get-url origin >/dev/null 2>&1; then
        git remote add origin "https://github.com/${FULL_REPO}.git"
    fi
fi

echo "==> Pushing main branch & tag $TAG..."
git push -u origin main
git push origin "$TAG"

echo "==> Publishing GitHub Release $TAG..."
gh release create "$TAG" \
    "dist/Akron-Desktop-${TAG}-macOS-arm64.dmg" \
    "dist/Akron-Desktop-${TAG}-macOS-arm64.zip" \
    "dist/SHA256SUMS.txt" \
    "dist/appcast.xml" \
    --repo "$FULL_REPO" \
    --title "Akron Desktop ${TAG}" \
    --notes-file <(cat <<NOTES
# Akron Desktop ${TAG} (Apple Silicon arm64)

Native macOS Virtual Machine Suite powered by **Apple Metal**, **Virtualization.framework**, and **QEMU + Apple HVF**.

### Highlights
- **Unified Emerald-Green Carbon-Fiber UI** across Control Center, Console, 14+ OS Gallery, Hardware Configurator, and Settings (\`⌘,\`)
- **Apple Metal 120 Hz Display Pipeline** (\`MTKView\`) with shared-memory BGRA uploads and Retina sharpness shaders
- **Hardware TPM 2.0 (\`swtpm\`)** & **Live Physical USB 3.0 Passthrough** (\`usb-host\`)
- **Akron Coherence Mode (\`⌃⌘C\`)** with DWM shadowless bounds, exact reversible scaling, AVF Linux/macOS support, and Guest Tools v2.3.0
- **Mac-style copy & paste in every guest**: ⌘C/⌘V/⌘X/⌘A/⌘Z become Ctrl shortcuts, two-way clipboard on Windows 11 ARM64 via the Akron agent, Caps Lock follows the Mac
- **Guest agents update themselves**: running Windows VMs with an older Akron agent get the new one in place, no reboot
- **Zero-Dependency Mac Files WebDAV Server** (\`MacSharedFolderServer\`) + **VirtioFS** auto-sharing across Windows 11 & Linux
- **Native M-Series Mac Camera & Duplex Mic** via on-demand AVFoundation USB/IP UVC 1.1 bridge + \`hda-micro\` + \`virtio-rng\`
- **1-Click Kali Linux & Windows 11 HVF Support** with live QEMU session reattachment and deterministic shutdown watchdogs
- **Built-in MCP Server** (\`akronctl mcp-serve\`) with 13 VM, screenshot, GUI automation, and zero-SSH guest execution tools
- **Native OTA Auto-Updater** with SHA-256 + Apple codesign verification

### Checksums
\`\`\`
$(cat dist/SHA256SUMS.txt)
\`\`\`
NOTES
)

echo "Published: https://github.com/${FULL_REPO}/releases/tag/${TAG}"
