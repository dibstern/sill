#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Compile the actual receiver against fake session state and an inert app URL handler.
{
    cat Tests/voice-offer/Checks.swift
    echo 'extension FakeClient {'
    sed -n '/^    \/\/ MARK: - Personal iPhone update offer/,/^    \/\/ MARK: - Measurement/p' iOSClient/StreamClient.swift
    echo '}'
} > "$tmp/Offer.swift"
swiftc -parse-as-library Sources/StreamProtocol/StreamMessage.swift iOSClient/VoiceUpdateOffer.swift "$tmp/Offer.swift" -o "$tmp/check"
"$tmp/check"
