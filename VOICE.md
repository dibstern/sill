# Sill Voice • personal preview

This independent fork of [Sill](https://github.com/Saffsanity/sill) keeps its native Mac and iOS clients. The working name is Sill Voice. It uses the same window capture, virtual displays, remote keyboard, shortcuts, gestures, clipboard, file transfers, device audio, recording, Pencil and Duo layouts. The new microphone path and Tailscale admission settings live in the native apps. There is no browser or signalling server in this build. The separate Pocketdive browser build cannot pair with it.

## Install on your own devices

Use an Apple silicon Mac with full Xcode 27.1 or newer and an iPhone running iOS 17 or newer. The GitHub build already contains both apps. You need Xcode to sign the archive and communicate with Apple and the phone. Keep your private keys and the signed output on your Mac.

1. In **Xcode → Settings → Accounts** sign in and select your paid team. Check **Manage Certificates** for **Apple Development** and **Apple Distribution**, with private keys on this Mac. **Apple Development** signs this local Mac copy. **Apple Distribution** signs the registered-device iPhone build. Creating a local **Developer ID Application** certificate requires the Account Holder and is only needed here for distributing the Mac app outside the Mac App Store with notarization.
2. Connect the unlocked iPhone with a USB data cable. Approve the connection on the Mac and tap **Trust** on the phone. In **Xcode → Open Developer Tool → Device Hub**, finish pairing. On the phone go to **Settings → Privacy & Security → Developer Mode**, switch it on, restart, then confirm and unlock again. If the setting is missing, initiate pairing in Device Hub first.
3. Get **Sill-Voice-Apple.zip** and **Sill-Voice-Apple.zip.sha256** from the same [personal release](https://github.com/dibstern/sill/releases). Check the repository and commit before trusting the helper. A checksum verifies file integrity, but by itself cannot establish authorship. For a fresh download in Downloads, use Terminal.

```bash
cd ~/Downloads
shasum -a 256 -c Sill-Voice-Apple.zip.sha256
```

4. After seeing **OK**, double-click the ZIP in Finder, keeping all extracted files together. In Terminal type `bash ` with a trailing space, drag **Sign-Voice.command** into Terminal and press Return. No Team ID, certificate hash, password or API key needs to be pasted. Use only Apple’s own prompts for Keychain access.
5. Choose the paid team by number, then the same **Apple Development** identity each time for the Mac. For iPhone choose **Apple Distribution** or **Automatic with Xcode**. Team IDs come from signed certificate subjects. A matching existing device profile lets Xcode pin a specific distribution identity. When creating a profile, Xcode selects a signer and the helper checks it against any explicit selection before installing. A mismatch stops installation.
6. Pick the iPhone number, then **r** to register if needed and install. A new registration uses a yearly device slot. Xcode builds a tiny disposable target for that phone to request registration and automatic signing for the app identifier. It never installs this target. It exports the prebuilt app, checks the team, app, profile, expiry and phone, and installs it via USB. Keep the phone awake. **i** skips registration for an already registered phone. **e** exports only.
7. Open the new **Personal-…** folder. Quit any previous Sill Voice preview and copy the signed **Sill Voice.app** from this folder to **Applications**. Leave the original **Sill.app** in place. A previous preview may have been installed at **/Applications/Sill Voice/Sill.app**. Avoid launching that extra copy. Grant the new host Screen Recording, Accessibility and Local Network as needed. This personal build has no Apple notarization.
8. Open **Sill Voice** on iPhone. Use the monitor and waveform in the Mac menu bar to start pairing. Scan its QR code from inside **Sill Voice** on a trusted network. If you chose an alternate iOS icon previously, select the new default in Settings. Renew and rerun the installer before the printed profile expiry. Nothing is uploaded to TestFlight or the App Store.

### Troubleshooting

- Missing team or identity — select the paid membership at [Apple Developer](https://developer.apple.com/account/), check that Xcode uses the same account, and expand the certificate in Keychain Access → My Certificates to verify the private key is present. Downloading the public certificate alone cannot restore the private key. In Xcode Settings → Locations choose the full Xcode for Command Line Tools.
- Registration denied — your team may restrict automatic registration. The Account Holder or an authorized admin can [register the phone](https://developer.apple.com/account/resources/devices/list) using its UDID. If necessary register an explicit iOS App ID **com.dibstern.sillvoice**, description **Sill Voice**, leaving optional capabilities and services at their defaults. Then run again and choose **i**. The Mac identifier is **com.dibstern.sillvoice.mac**.
- Export or installation failed — open **Sill.xcarchive** in Xcode Organizer and choose **Distribute App → Release Testing** with your paid team. Install an exported IPA via Apple Configurator or Xcode’s device manager. A successful script export also leaves **Personal-…/iPhone/Sill-Voice.ipa**. If a profile is stale, refresh signing assets for that phone. Keep signed IPAs and profiles private.
- [Apple’s device pairing instructions](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/) and [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/) cover the one-time prompts.

### Side by side with Sill

Use this preview on **both** devices. Sill Voice uses its own Bonjour service, pairing links, file destination, virtual display identities, application state and default remote TCP port **7465**. Sill can stay open on **7455**. If a previous Voice preview saved 7455 explicitly, change the port in Voice and update any Tailscale access rule. Refresh the saved Mac locally before relying on a remote connection. Both hosts still control the same Mac. Avoid simultaneous remote input, display blanking or audio changes. Turning on Tailscale Only in Voice does not limit the original host.

For a source build, run `Scripts/make-app.sh --install --open` on your Mac. Select your team for the Sill target in **iOSClient/Sill.xcodeproj** and run it on your iPhone. The app identifiers in this branch belong to the fork. If another team already registered them, select your own globally unique identifiers and update the corresponding release checks before distribution.

## Connect via Tailscale

1. Connect Tailscale on both devices. Use the standalone or Mac App Store Tailscale app on the Mac. Keep **Require pairing** enabled. Turn on **Remote Access**, leave **Allow connections from the internet** off and avoid router forwarding. The native protocol uses pinned TLS. No Tailscale Serve, public certificate or MagicDNS is required when using the Mac's tailnet IP.
2. Pair once on a trusted local network or by USB. Scan Sill Voice’s code from inside the app. Let the phone connect with Remote Access enabled so it saves the Mac's current addresses. Use the saved Mac over the tailnet and verify the route before you travel.
3. Disconnect all Sill clients. In the Mac menu enable **Tailscale Only**. Standard Sill connectivity is the initial setting so you can pair. In strict mode the host suppresses Bonjour, blocks local and USB sessions, and accepts only previously paired remote sessions on a recognized Tailscale tunnel. Turn this option off locally to pair another device or return to normal Sill networking. A userspace relay or an unrecognized VPN provider is denied. This controls session admission. It does not configure your firewall or Tailscale access rules.
4. Allow only your intended device in the tailnet access policy for the Mac’s remote TCP port (default 7465). A paired device has substantial control of the Mac. Disconnect to end a session. In Mac Settings → Devices remove a phone to revoke future sessions.

## Speak to Skydive

1. Install [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) separately. Open Skydive on the Mac with its English launcher visible and microphone idle. Use the system default input for Skydive. Stop calls and close other apps that might listen to the default input.
2. While disconnected, choose **Allow Skydive Voice** in the Mac menu. The choice persists until revoked. The phone cannot toggle that setting via the Sill settings protocol.
3. Reconnect. Tap the green **Start listening** control over the picture and grant microphone access. Drag the control to switch sides. Speak after the Mac confirms listening and you see red **Stop listening**. A red microphone appears in the Mac menu bar. Use a headset to avoid acoustic feedback.
4. Stop on either device. Leaving the stream, backgrounding the iOS app, revoking access, losing the connection, stale audio, sleep and Mac lock end the turn. A reconnect requires another tap. The screen session is independent of voice. Picture in Picture can keep video running. To end all remote control, disconnect or quit the Mac host.
5. On a warning, verify that Skydive is muted, then check Sound → Input on the Mac. When mute cannot be confirmed, the bridge deliberately avoids restoring a room microphone. Turn the Mac permission off and on again while disconnected. If a changed Skydive launcher prevents reliable control, leave the feature off.

## Releases and updates

The workflow **Sill Voice for Mac and iPhone** runs on pushes to `skydive-voice`. It runs synthetic voice checks, builds the Mac app and an unsigned iOS device archive, then runs selected upstream checks including Duo, keyboard, zoom and updater tests. Only commits with **[voice-preview]** in the head commit message publish a GitHub prerelease after all checks pass. The release job has no Apple credentials. Previews do not enter the stable update feed.

The fork uses separate keychain names and a separate update feed. This preview has no trusted update signing keys. The normal Sill update mechanism stays inactive until you configure your own Apple Team ID and public release key. For a stable build, review the signer sources, run `Scripts/sign-update.sh --install-signer` and then `Scripts/sign-update.sh --new-key` once on your Mac. Keep that private key secure. Run `python3 Scripts/configure-voice.py YOURTEAMID` once. Review the changes, verify the public key, reinstall the signer and commit the public configuration. Follow the upstream release checklist with **your** bundle IDs and team, a Developer ID Application certificate, matching Mac provisioning profile, notarization, stapling and signed manifest. Keep the release signing key separate from CI. A change of signing identity may require new privacy grants or pairing. No build can guarantee that macOS will retain permissions.

For a public or unlisted release, confirm rights to the name and alternate icons, replace the App Store link and support information, validate privacy disclosures, supply a reviewable demo and test real devices first. The original project's App Store listing and approvals do not carry over.

Read [the privacy notes](VOICE-PRIVACY.md) and [Apache 2.0 license](LICENSE). This fork has no affiliation with the upstream developer, OpenAI, Tailscale or BlackHole.
