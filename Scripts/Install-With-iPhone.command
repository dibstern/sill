#!/bin/bash
# Optional local full-Duo archive while hosted Xcode 27 runners are unavailable.
set -euo pipefail
cd "$(dirname "$0")"
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077
sdk="$(xcrun --sdk iphoneos --show-sdk-version)"
if ! awk -v v="$sdk" 'BEGIN {exit !(v + 0 >= 27.1)}'; then
    echo "In Xcode Settings → Locations select Xcode 27.1 or later for Command Line Tools."
    exit 1
fi
echo "Archiving the updated phone client on this Mac with the iOS $sdk SDK."
temp=$(mktemp -d "$PWD/Phone-Build-XXXXXXXX")
trap 'rm -rf "$temp"' EXIT
xcodebuild -quiet -project Source/iOSClient/Sill.xcodeproj -scheme Sill -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$temp/Sill.xcarchive" \
    -derivedDataPath "$temp/build" CODE_SIGNING_ALLOWED=NO \
    CURRENT_PROJECT_VERSION=2373 archive
info="$temp/Sill.xcarchive/Products/Applications/Sill.app/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info")" = com.dibstern.sillvoice
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info")" = 2373
if [[ -e Sill.xcarchive || -L Sill.xcarchive ]]; then
    echo "An archive already exists. Run Sign-Voice.command for that archive or unzip into a fresh folder."
    exit 1
fi
mv "$temp/Sill.xcarchive" Sill.xcarchive
bash Sign-Voice.command
