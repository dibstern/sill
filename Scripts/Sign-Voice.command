#!/bin/bash
# Sign the CI archives on the owner's Mac. Use only the Apple toolchain.
set -euo pipefail
cd "$(dirname "$0")"
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
if [[ "$(uname)" != Darwin ]] || ! xcrun --find devicectl >/dev/null 2>&1; then
    echo "Install full Xcode 27.1 or later. Open it, then select it in Settings > Locations > Command Line Tools." >&2
    exit 1
fi
exec /usr/bin/python3 -I -B "$PWD/voice-signing.py"
