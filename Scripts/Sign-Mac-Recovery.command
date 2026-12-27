#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
app="Sill Voice.app"
plist="$app/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" = com.dibstern.sillvoice.mac
test "$(/usr/libexec/PlistBuddy -c 'Print :SillCommit' "$plist")" = "$(cat COMMIT)"
codesign --verify --strict "$app"
if [[ "${1:-}" == --test-adhoc ]]; then
    identity=-
else
    record="$HOME/Library/Application Support/Sill Voice/Personal Updates/signing.json"
    if [[ ! -f "$record" || -L "$record" || ! -O "$record" ]]; then
        echo "No saved Sill Voice signing choices. Use Install-With-iPhone.command with your phone connected."
        exit 1
    fi
    identity=$(plutil -extract mac raw -o - "$record")
    if [[ ! "$identity" =~ ^[0-9A-F]{40}$ ]] || ! security find-identity -v -p codesigning |
        grep -E "[[:space:]]$identity \"(Apple Development|Developer ID Application):" >/dev/null; then
        echo "Your saved Mac certificate is unavailable. Check Signing in Xcode."
        exit 1
    fi
fi
folder=$(mktemp -d "$PWD/Personal-Mac-XXXXXXXX")
ditto "$app" "$folder/$app"
codesign --force --options runtime --timestamp=none --sign "$identity" "$folder/$app"
codesign --verify --strict --verbose "$folder/$app"
echo "Quit Sill Voice. Copy the following signed app to Applications and open it."
echo "$folder/$app"
