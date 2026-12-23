# Sill Voice • personal preview

This independent fork of [Sill](https://github.com/Saffsanity/sill) keeps its native Mac and iOS clients. The working name is Sill Voice. It uses the same window capture, virtual displays, remote keyboard, shortcuts, gestures, clipboard, file transfers, device audio, recording, Pencil and Duo layouts. The new microphone path and Tailscale admission settings live in the native apps. There is no browser or signalling server in this build. The separate Pocketdive browser build cannot pair with it.

## Install on your own devices

1. In Xcode 27.1 or newer, sign into the paid Apple team. Register the iPhone under that team and make sure Keychain has a local Apple Development or Developer ID Application signing identity. Use the same identity on subsequent Mac installs. Your Team ID appears in the Membership details of your developer account.
2. Get **Sill-Voice-Apple.zip** and its checksum from a successful run or prerelease in **dibstern/sill**. In Terminal, run `shasum -a 256 -c Sill-Voice-Apple.zip.sha256` in the download folder. Check the release commit against your own fork before trusting any build or script. A checksum alone cannot establish who built it.
3. Extract the ZIP and run `bash Sign-Voice.command` inside the extracted folder. The helper uses local signing identities and Xcode automatic provisioning. It creates a new Personal folder. No Apple keys go to the repository. Xcode may need permission to register the new app identifier, obtain a distribution certificate or update profiles. If automatic export fails, open Sill.xcarchive in Xcode Organizer and choose **Distribute App → Release Testing** with your paid team.
4. Quit the previous host. Copy the signed **Sill.app** into **/Applications/Sill Voice/**. Give this distinct app Screen Recording, Accessibility and Local Network access as required. Run one Sill host at a time because both use the same ports. A local signature alone does not provide notarization. If macOS blocks the preview, use the signed and notarized release process below.
5. Install the exported **Sill.ipa** using Apple Configurator or Xcode Devices and Simulators. Follow Apple's Developer Mode instructions if prompted. The helper prints the exact profile expiry. Renew the profile and export again before then. A paid testing profile still expires. Nothing here uploads to TestFlight or the App Store.

For a source build, run `Scripts/make-app.sh --install --open` on your Mac. Select your team for the Sill target in **iOSClient/Sill.xcodeproj** and run it on your iPhone. The app identifiers in this branch belong to the fork. If another team already registered them, select your own globally unique identifiers and update the corresponding release checks before distribution.

## Connect via Tailscale

1. Connect Tailscale on both devices. Use the standalone or Mac App Store Tailscale app on the Mac. Keep Sill's **Require pairing** enabled. Turn on **Remote Access**, leave **Allow connections from the internet** off and avoid router forwarding. The native protocol uses pinned TLS. No Tailscale Serve, public certificate or MagicDNS is required when using the Mac's tailnet IP.
2. Pair once on a trusted local network or by USB. Scan Sill’s code from inside the app. Let the phone connect with Remote Access enabled so it saves the Mac's current addresses. Use the saved Mac over the tailnet and verify the route before you travel.
3. Disconnect all Sill clients. In the Mac menu enable **Tailscale Only**. Standard Sill connectivity is the initial setting so you can pair. In strict mode the host suppresses Bonjour, blocks local and USB sessions, and accepts only previously paired remote sessions on a recognized Tailscale tunnel. Turn this option off locally to pair another device or return to normal Sill networking. A userspace relay or an unrecognized VPN provider is denied. This controls session admission. It does not configure your firewall or Tailscale access rules.
4. Allow only your intended device in the tailnet access policy for the Mac’s remote TCP port (default 7455). A paired device has substantial control of the Mac. Disconnect to end a session. In Mac Settings → Devices remove a phone to revoke future sessions.

## Speak to Skydive

1. Install [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) separately. Open Skydive on the Mac with its English launcher visible and microphone idle. Use the system default input for Skydive. Stop calls and close other apps that might listen to the default input.
2. While disconnected, choose **Allow Skydive Voice** in the Mac menu. The choice persists until revoked. The phone cannot toggle that setting via the Sill settings protocol.
3. Reconnect. Tap the green **Start listening** control over the picture and grant microphone access. Drag the control to switch sides. Speak after the Mac confirms listening and you see red **Stop listening**. A red microphone appears in the Mac menu bar. Use a headset to avoid acoustic feedback.
4. Stop on either device. Leaving the stream, backgrounding the iOS app, revoking access, losing the connection, stale audio, sleep and Mac lock end the turn. A reconnect requires another tap. The screen session is independent of voice. Picture in Picture can keep video running. To end all remote control, disconnect or quit the Mac host.
5. On a warning, verify that Skydive is muted, then check Sound → Input on the Mac. When mute cannot be confirmed, the bridge deliberately avoids restoring a room microphone. Turn the Mac permission off and on again while disconnected. If a changed Skydive launcher prevents reliable control, leave the feature off.

## Releases and updates

The workflow **Sill Voice for Mac and iPhone** runs on pushes to `skydive-voice`. It runs synthetic voice checks, builds the Mac app and an unsigned iOS device archive, then runs selected upstream checks including Duo, keyboard, zoom and updater tests. Only commits with **[voice-preview]** in the head commit message publish a GitHub prerelease after all checks pass. The release job has no Apple credentials. Previews do not enter the stable update feed.

The fork uses separate keychain names and a separate update feed. This first preview has no trusted update signing keys. The normal Sill update mechanism stays inactive until you configure your own Apple Team ID and public release key. For a stable build, review the signer sources, run `Scripts/sign-update.sh --install-signer` and then `Scripts/sign-update.sh --new-key` once on your Mac. Keep that private key secure. Run `python3 Scripts/configure-voice.py YOURTEAMID` once. Review the changes, verify the public key, reinstall the signer and commit the public configuration. Follow the upstream release checklist with **your** bundle IDs and team, a Developer ID Application certificate, matching Mac provisioning profile, notarization, stapling and signed manifest. Keep the release signing key separate from CI. A change of signing identity may require new privacy grants or pairing. No build can guarantee that macOS will retain permissions.

For a public or unlisted release, finish original branding, confirm rights to assets, replace the App Store link and support information, validate privacy disclosures, supply a reviewable demo and test real devices first. The original project's App Store listing and approvals do not carry over.

Read [the privacy notes](VOICE-PRIVACY.md) and [Apache 2.0 license](LICENSE). This fork has no affiliation with the upstream developer, OpenAI, Tailscale or BlackHole.
