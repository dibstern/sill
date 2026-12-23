#!/bin/bash
# Sign the CI archives on the owner's Mac. Never upload a certificate, key or app.
set -euo pipefail
cd "$(dirname "$0")"
fail() { echo "$*" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2"; }
[[ "$(uname)" == Darwin ]] || fail "Run this with Xcode on a Mac."
xcrun --find xcodebuild >/dev/null
[[ -d Sill.app && -d Sill.xcarchive && -f COMMIT ]] || fail "Run the copy inside the extracted Sill-Voice build."
[[ "$(plist CFBundleIdentifier Sill.app/Contents/Info.plist)" == com.dibstern.sillvoice.mac ]] || fail "Unexpected Mac identity"
[[ "$(plist SillCommit Sill.app/Contents/Info.plist)" == "$(cat COMMIT)" ]] || fail "Unexpected Mac version"
[[ "$(plist CFBundleIdentifier Sill.xcarchive/Products/Applications/Sill.app/Info.plist)" == com.dibstern.sillvoice ]] || fail "Unexpected iOS identity"
codesign --verify --strict Sill.app

echo "Sill Voice build $(cat COMMIT)"
echo "Use your paid team from Xcode Settings > Accounts. No private key leaves this Mac."
ids="$(security find-identity -v -p codesigning)"
printf '%s\n' "$ids" | grep -E '"(Apple Development|Developer ID Application):' || true
team="${SILL_TEAM_ID:-}"
if [[ -z "$team" ]]; then read -rp "Apple Developer Team ID (10 characters) > " team; fi
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || fail "Use the Team ID from developer.apple.com/account."
identity="${SILL_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="$(printf '%s\n' "$ids" | awk -v term="($team)" '/"Developer ID Application: / && index($0,term) {print $2;exit}')"
fi
if [[ -z "$identity" ]]; then
    read -rp "Paste the 40-character hash for your Apple Development identity listed above > " identity
fi
[[ "$identity" =~ ^[a-fA-F0-9]{40}$ ]] || fail "Use the certificate hash shown by security find-identity."
out="$(mktemp -d "$PWD/Personal-XXXXXXXX")"
ditto Sill.app "$out/Sill.app"
codesign --force --options runtime --timestamp=none --sign "$identity" "$out/Sill.app"
codesign --verify --strict "$out/Sill.app"
codesign -dv --verbose=4 "$out/Sill.app" 2>&1 | grep -Fx "TeamIdentifier=$team" >/dev/null || fail "Wrong Apple team on the Mac app. Check the selected certificate."
echo "Locally signed Mac app in $out. Copy Sill.app to /Applications/Sill Voice/ after quitting the old copy."
echo "For iPhone, register the device in the same paid developer account, then sign into Xcode."
exports="$out/ExportOptions.plist"
cat > "$exports" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>release-testing</string>
<key>teamID</key><string>$team</string>
<key>destination</key><string>export</string>
<key>signingStyle</key><string>automatic</string>
<key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$PWD/Sill.xcarchive" -exportPath "$out/iPhone" \
    -exportOptionsPlist "$exports" -allowProvisioningUpdates
ipa="$out/iPhone/Sill.ipa"
[[ -f "$ipa" ]] || fail "Check Xcode's export log for an IPA."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
ditto -x -k "$ipa" "$scratch"
app="$scratch/Payload/Sill.app"
codesign --verify --strict "$app"
[[ "$(plist CFBundleIdentifier "$app/Info.plist")" == com.dibstern.sillvoice ]] || fail "Unexpected export identity"
security cms -D -i "$app/embedded.mobileprovision" > "$scratch/profile.plist"
[[ "$(plist TeamIdentifier:0 "$scratch/profile.plist")" == "$team" ]] || fail "Unexpected provisioning team"
plist ProvisionedDevices:0 "$scratch/profile.plist" >/dev/null || fail "Missing registered devices"
printf 'Install %s via Apple Configurator or Xcode Devices and Simulators.\nProfile expires %s.\n' "$ipa" "$(plist ExpirationDate "$scratch/profile.plist")"
open "$out"
