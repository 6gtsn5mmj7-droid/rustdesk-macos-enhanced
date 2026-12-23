#!/bin/bash
# Build a standalone status-bar executable with a stable macOS application identity.
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd -P)"
target="${2:-$(uname -m)}-apple-macos12.3"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
xcrun clang -fobjc-arc -Wall -Werror -O2 -target "$target" -c "$src/NativeDisplay.m" -o "$tmp/native.o"
xcrun swiftc -warnings-as-errors -O -target "$target" -import-objc-header "$src/NativeDisplay.h" "$tmp/native.o" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$src/Info.plist" \
    "$src/AgentControl.swift" "$src/PairingWindow.swift" "$src/AgentMenu.swift" "$src/Displays.swift" "$src/NativeOutputs.swift" "$src/DynamicDisplays.swift" "$src/main.swift" -o "$1"
codesign --force --sign - "$1"
