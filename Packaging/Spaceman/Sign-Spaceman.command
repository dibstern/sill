#!/bin/bash
# Make a separate, personally signed copy. Never change the installed tiler or its config.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
cd "$(dirname "$0")"
if [[ "$(uname)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "Use an Apple silicon Mac and a native Terminal window."
    exit 1
fi
app="Spaceman.app"
plist="$app/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" = anomaly.spaceman
test "$(/usr/libexec/PlistBuddy -c 'Print :SillVoiceDisplayExclusion' "$plist")" = 1
codesign --verify --deep --strict "$app"
if [[ "${1:-}" == --test-adhoc ]]; then
    identity=-
else
    record="$HOME/Library/Application Support/Sill Voice/Personal Updates/signing.json"
    if [[ ! -f "$record" || -L "$record" || ! -O "$record" ]]; then
        echo "Run Sill Voice’s Sign-Voice.command with your iPhone once to save your Mac signing selection."
        exit 1
    fi
    identity=$(plutil -extract mac raw -o - "$record")
    if [[ ! "$identity" =~ ^[0-9A-F]{40}$ ]] || ! security find-identity -v -p codesigning |
        grep -E "[[:space:]]$identity \"(Apple Development|Developer ID Application):" >/dev/null; then
        echo "Your saved Mac signing identity is unavailable. Check Xcode or run Sign-Voice.command again."
        exit 1
    fi
    echo "Signing a separate copy of Spaceman with your Sill Voice Mac identity (…${identity: -8})."
fi
folder=$(mktemp -d "$PWD/Personal-Spaceman-XXXXXXXX")
copy="$folder/Spaceman Voice.app"
ditto "$app" "$copy"
for target in "$copy/Contents/MacOS/spaceman" "$copy/Contents/MacOS/spaceman-agent" "$copy"; do
    codesign --force --options runtime --timestamp=none --sign "$identity" "$target"
done
codesign --verify --deep --strict --verbose "$copy"
echo "Signed $copy"
echo "Quit stock Spaceman. Move Spaceman Voice.app to Applications and open it. Run only one copy at a time."
