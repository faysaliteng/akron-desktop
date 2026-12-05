#!/usr/bin/env bash
# Runs the AkronCore test suite with Command Line Tools only (no full Xcode).
# The CLT ship Swift Testing outside the default search paths, and the default SwiftPM build
# backend does not load its macro plugin, so build natively and point at both explicitly. Uses the
# same pinned macOS SDK as Scripts/build_app.sh.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DEV_DIR="$(xcode-select -p)"
if [[ -z "${SDKROOT:-}" && -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
fi

EXTRA=()
if [[ -d "$DEV_DIR/Library/Developer/Frameworks/Testing.framework" ]]; then
    FW="$DEV_DIR/Library/Developer/Frameworks"
    EXTRA+=(
        --build-system native
        -Xswiftc -F -Xswiftc "$FW"
        -Xswiftc -plugin-path -Xswiftc "$DEV_DIR/usr/lib/swift/host/plugins/testing"
        -Xlinker -F -Xlinker "$FW"
        -Xlinker -rpath -Xlinker "$FW"
        -Xlinker -rpath -Xlinker "$DEV_DIR/Library/Developer/usr/lib"
    )
fi

mkdir -p /tmp/akron-swift-tmp/clang /tmp/akron-swift-home
HOME=/tmp/akron-swift-home TMPDIR=/tmp/akron-swift-tmp CLANG_MODULE_CACHE_PATH=/tmp/akron-swift-tmp/clang \
    swift test --disable-sandbox ${EXTRA[@]+"${EXTRA[@]}"} "$@"
