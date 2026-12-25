#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc Sources/SillHost/SpacemanCapture.swift Sources/StreamProtocol/HostSettings.swift Tests/voice-capture/main.swift -o "$tmp/check"
"$tmp/check"
