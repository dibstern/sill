#!/bin/bash
# Work with the private copy enrolled by Sign-Voice.command.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
agent="$HOME/Library/Application Support/Sill Voice/Renewal/Active/voice-renewal.py"
if [[ ! -f "$agent" ]]; then
    echo "Run Sign-Voice.command, install on a USB iPhone and choose automatic renewal first." >&2
    exit 1
fi
exec /usr/bin/python3 -I -B "$agent" "${1:-status}"
