#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Real AVAudioConverter on synthetic data. No device, engine, session or network.
sed '/^import StreamProtocol$/d' iOSClient/VoiceFrames.swift > "$tmp/VoiceFrames.swift"
swiftc -O Sources/StreamProtocol/StreamMessage.swift "$tmp/VoiceFrames.swift" Tests/voice-input/main.swift -o "$tmp/input"
"$tmp/input"
