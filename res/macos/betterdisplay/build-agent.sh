#!/bin/bash
# Build a standalone status-bar executable with a stable macOS application identity.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd -P)"
xcrun swiftc -warnings-as-errors -O -target "${2:-$(uname -m)}-apple-macos12.3" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$src/Info.plist" \
    "$src/PairingWindow.swift" "$src/AgentMenu.swift" "$src/Displays.swift" "$src/main.swift" -o "$1"
codesign --force --sign - "$1"
