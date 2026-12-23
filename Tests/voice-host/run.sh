#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Build the actual state machine with a fake output. No AX, audio device or network access.
sed '/^import StreamProtocol$/d' Sources/SillHost/SkydiveHost.swift > "$tmp/SkydiveHost.swift"
swiftc -package-name Sill -parse-as-library Sources/StreamProtocol/StreamMessage.swift Sources/SillHost/OriginPolicy.swift \
  "$tmp/SkydiveHost.swift" Tests/voice-host/Checks.swift -o "$tmp/check"
"$tmp/check"
