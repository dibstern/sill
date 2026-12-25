#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Exercise the actual phone shortcut and Mac translation without posting keys or moving windows.
for source in Sources/SillHost/KeyStrokes.swift iOSClient/KeyChords.swift iOSClient/TextComposition.swift; do
    sed '/^import StreamProtocol$/d' "$source" > "$tmp/$(basename "$source")"
done
swiftc -package-name Sill Sources/StreamProtocol/{Input,ISOKeys,ClipboardPolicy,Clipboard,StreamMessage,Switcher}.swift "$tmp"/*.swift \
    Sources/SillHost/VirtualDesktopSpotlight.swift Tests/voice-spotlight/main.swift -o "$tmp/check"
"$tmp/check"
