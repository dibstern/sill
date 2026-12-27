#!/bin/bash
# Run from a freshly extracted and verified personal release on the signing Mac.
set -euo pipefail
cd "$(dirname "$0")"
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
if [[ "$(uname)" != Darwin ]] || ! xcrun --find xcodebuild >/dev/null 2>&1; then
    echo "Install full Xcode and select it in Settings > Locations > Command Line Tools."
    exit 1
fi
exec /usr/bin/python3 -I -B "$PWD/voice_repair.py"
