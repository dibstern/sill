#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Keep the renderer private in the app. Compile its production source in the same file
# as these in-memory tests. No AUHAL instance, device selection, AX request or network.
sed '/^import StreamProtocol$/d' Sources/SillHost/SkydiveBridge.swift > "$tmp/Bridge.swift"
cat Tests/voice-output/Checks.swift >> "$tmp/Bridge.swift"
swiftc -package-name Sill -parse-as-library Sources/StreamProtocol/StreamMessage.swift "$tmp/Bridge.swift" -o "$tmp/check"
"$tmp/check"
