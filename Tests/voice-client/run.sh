#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Compile the real phone controller without the AVAudioEngine or SwiftUI views.
{
  echo 'import Foundation'
  sed -n '/^final class SkydiveVoice:/,/^}$/p' iOSClient/SkydiveVoice.swift
} > "$tmp/SkydiveVoice.swift"
swiftc -parse-as-library Sources/StreamProtocol/StreamMessage.swift "$tmp/SkydiveVoice.swift" \
  Tests/voice-client/Checks.swift -o "$tmp/check"
"$tmp/check"
