#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Run both production controllers against each other with the same fake audio
# devices, TLS connections and deterministic main queue as the isolated checks.
sed '/^import StreamProtocol$/d' Sources/SillHost/SkydiveHost.swift > "$tmp/Host.swift"
{
  sed '/^@main/,$d' Tests/voice-client/Checks.swift
  sed '/^@main/,$d' Tests/voice-host/Checks.swift
  sed -n '/^final class SkydiveVoice:/,/^}$/p' iOSClient/SkydiveVoice.swift
  cat Tests/voice-handover/Checks.swift
} > "$tmp/Handover.swift"
swiftc -package-name Sill -parse-as-library Sources/StreamProtocol/StreamMessage.swift \
  "$tmp/Host.swift" "$tmp/Handover.swift" -o "$tmp/check"
"$tmp/check"
