#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -O Sources/StreamProtocol/StreamMessage.swift Tests/voice/main.swift -o "$tmp/voice"
"$tmp/voice"
