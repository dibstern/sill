# Sill Voice • personal preview

This independent fork of [Sill](https://github.com/Saffsanity/sill) keeps its native Mac and iOS clients. The working name is Sill Voice. It uses the same window capture, virtual displays, remote keyboard, shortcuts, gestures, clipboard, file transfers, device audio, recording, Pencil and Duo layouts. The new microphone path and Tailscale admission settings live in the native apps. Streaming uses the native client. Only the optional installation page uses a browser. The separate Pocketdive browser build cannot pair with it.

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
5. Choose the paid team by number, then the same **Apple Development** identity each time for the Mac. For iPhone choose **Automatic with Xcode** (the default). If you explicitly require a certificate, the helper verifies it on the signed app. In either case, Xcode manages the profile. A mismatched certificate stops installation.
6. Pick the iPhone number, then **r** to register if needed and install. A new registration uses a yearly device slot. Xcode builds a tiny disposable target for that phone to request registration and automatic signing for the app identifier. It never installs this target. It exports the prebuilt app, checks the team, app, profile, expiry and phone, and installs it via USB. Keep the phone awake. **i** skips registration for an already registered phone. **e** exports only.
7. Choose **y** for optional automatic renewal, or press Return to keep it off. Open the new **Personal-…** folder. Quit any previous Sill Voice preview and copy the signed **Sill Voice.app** from this folder to **Applications**. Leave the original **Sill.app** in place. A previous preview may have been installed at **/Applications/Sill Voice/Sill.app**. Avoid launching that extra copy. Grant the new host Screen Recording, Accessibility and Local Network as needed. This personal build has no Apple notarization.
8. Open **Sill Voice** on iPhone. While connected by USB, open the app on both devices and check the Mac's **Settings → Devices** for **paired over the USB cable**. Alternatively, scan the Mac's QR code from inside **Sill Voice** on a trusted network. If you chose an alternate iOS icon previously, select the new default in Settings. Without automatic renewal, rerun the installer before the printed profile expiry. Nothing is uploaded to TestFlight or the App Store.

### Repair an existing installation

**Different team on the signed app** in older previews could come from the running Mac copy, the newly signed Mac app, or the Xcode export. The app at the top of the GitHub ZIP is ad hoc signed and has no Apple team. The app in **Personal-…** is the copy signed with your certificate. The text in parentheses in an Apple Development certificate name can be your individual ID. The installer reads the team from the certificate itself.

1. If you still have the same preview’s signed **Personal-…/Sill Voice.app**, quit the running copy and use that signed app in Applications. Try **Check for Updates** again.
2. To rebuild from the latest preview with your saved team and phone, quit Sill Voice. Download **Sill-Voice-Apple.zip** from the latest [Sill Voice release](https://github.com/dibstern/sill/releases?q=voice-preview). Compare its SHA-256 with GitHub’s release digest. Extract it and run `bash Repair-Voice.command` from the extracted folder. Keep Xcode signed in. No USB connection is needed if the existing device registration and saved certificates are valid.
3. The utility checks Applications and your home Applications folder, fetches a fresh copy from the verified GitHub workflow, signs both apps locally and checks the exported profile against the saved phone. It leaves your installed apps alone. Copy the selected **Personal-Repair-…/Sill Voice.app** into Applications, replacing the old one. Open that copy. In **Settings → General**, choose **Share iPhone Update**, then accept the update on your paired iPhone over Tailscale.
4. If the saved identity is missing or expired, or you meant to switch teams, use **Sign-Voice.command** with your registered iPhone to save new choices. A different team or certificate can affect macOS permissions. The updater never accepts an unexpected signature.

### Troubleshooting

- Preview 4 exported with manual settings when a matching profile was cached, even for Xcode-managed profiles. In Preview 4 choose **Automatic with Xcode** for iPhone and **i** if registration already finished. The updated installer always exports automatically, even with an explicit distribution identity. Do not revoke a certificate or remove profiles to fix this message.

- Missing team or identity — select the paid membership at [Apple Developer](https://developer.apple.com/account/), check that Xcode uses the same account, and expand the certificate in Keychain Access → My Certificates to verify the private key is present. Downloading the public certificate alone cannot restore the private key. In Xcode Settings → Locations choose the full Xcode for Command Line Tools.
- Registration denied — your team may restrict automatic registration. The Account Holder or an authorized admin can [register the phone](https://developer.apple.com/account/resources/devices/list) using its UDID. If necessary register an explicit iOS App ID **com.dibstern.sillvoice**, description **Sill Voice**, leaving optional capabilities and services at their defaults. Then run again and choose **i**. The Mac identifier is **com.dibstern.sillvoice.mac**.
- Export or installation failed — open **Sill.xcarchive** in Xcode Organizer and choose **Distribute App → Release Testing** with your paid team. Install an exported IPA via Apple Configurator or Xcode’s device manager. A successful script export also leaves **Personal-…/iPhone/Sill-Voice.ipa**. If a profile is stale, refresh signing assets for that phone. Keep signed IPAs and profiles private.
- [Apple’s device pairing instructions](https://developer.apple.com/documentation/xcode/managing-your-simulated-and-physical-devices-in-device-hub/) and [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/) cover the one-time prompts.

### Side by side with Sill

Use this preview on **both** devices. Sill Voice uses its own Bonjour service, pairing links, file destination, virtual display identities, application state and default remote TCP port **7465**. Sill can stay open on **7455**. If a previous Voice preview saved 7455 explicitly, change the port in Voice and update any Tailscale access rule. Refresh the saved Mac locally before relying on a remote connection. Both hosts still control the same Mac. Avoid simultaneous remote input, display blanking or audio changes. Turning on Tailscale Only in Voice does not limit the original host.

For a source build, run `Scripts/make-app.sh --install --open` on your Mac. Select your team for the Sill target in **iOSClient/Sill.xcodeproj** and run it on your iPhone. The app identifiers in this branch belong to the fork. If another team already registered them, select your own globally unique identifiers and update the corresponding release checks before distribution.

## Settings before connecting

On the iPhone or iPad **Connect to a Mac** screen, tap the gear beside the list and tile switch. You can change device preferences even with no Macs listed. The same choices apply when you connect. Scroll to the bottom to check the build and the signing profile’s expiry, when available. Tap **Done** to return to the Mac list.

For streaming quality, **Virtual Display** and other Mac settings, connect first and use the gear in the stream toolbar. Tap **Update Sill Voice** on the Connect screen to see the installed build and choose a paired Mac. This opens a normal remote session. Keep the panel open while connecting to receive an active private update offer. Done leaves the session connected. The short-lived link is discarded on disconnect.

## Renew on your Mac

After a successful USB install, answer **y** to enable automatic renewal. Declining leaves a normal installation. This is a personal testing profile with an expiry date. No phone, account or background task is set up on the GitHub runner. Each Mac login can enroll one phone and one build at a time. The personal updater can carry enrollment to a later build. For a manual replacement, enroll again.

The per-user Mac LaunchAgent checks at login and every six hours while you are logged in. Leave Xcode signed in and the Mac available. Starting 30 days before expiry, it asks Xcode for another Release Testing export of your saved archive. Apple may reuse a cached profile. The helper temporarily moves only matching managed distribution profiles for this app, team and phone to private storage, then restores them without overwriting replacements. It verifies the new signature, team, identifier, build, phone and later expiry. It retries export at most once per day automatically. If Apple returns the same expiry, needs authentication or requires a new certificate, the current installation stays in place. Check the status below and resolve any Apple prompts on the Mac.

An unlocked phone reachable through Xcode over USB or paired local Wi-Fi can receive the newly signed copy automatically. An unavailable or locked phone leaves the package pending. The next check retries it. The helper skips an uninstalled app or a different build. Installing can interrupt an active session. Use the bottom of the iPhone app's Settings to check the actual profile date when available. The iPhone date uses your local time, and Terminal reports UTC.

From the extracted folder on the Mac, run any of these commands.

| Command | What it does |
| --- | --- |
| `bash Renew-Voice.command status` | Show the enrolled build, last installed expiry and any waiting renewal. |
| `bash Renew-Voice.command check` | Check now and retry a pending installation. |
| `bash Renew-Voice.command renew` | Request a later expiry early, such as before travel. Xcode may return the same date. |
| `bash Renew-Voice.command share` | Open a temporary private installation page for the pending IPA, or the currently signed copy if there is no renewal. |
| `bash Renew-Voice.command confirm` | Record a completed remote renewal after you verify the new date on the phone. |
| `bash Renew-Voice.command disable` | Stop the agent and remove its schedule. It leaves your private files in place. |

If you removed the download, the enrolled copy of the command is in **~/Library/Application Support/Sill Voice/Renewal/Active**. To remove the private archive and signed apps, disable the schedule first, close any active sharing session and remove that Active folder. Retain any profile backup until restored. Do not send anyone this folder or its contents.

### Install while travelling

Tailscale alone does not make your iPhone discoverable by Xcode from another network. For a remote install you need to reach the Mac's Terminal, for example through the existing Sill connection **before** it expires. Keep another way to reach the Mac. Try the steps on cellular before travelling. A remote install is an interactive fallback and requires approval on the iPhone.

1. Connect the Mac and iPhone to the **same personal Tailscale account**. The Mac needs the Tailscale CLI, MagicDNS, HTTPS certificates and Serve available. A certificate publishes the Mac's DNS name in public certificate logs. Restrict tailnet TCP **8746** to your phone. This dedicated port is separate from the Voice stream. No Funnel or router forwarding is needed.
2. Run `bash Renew-Voice.command status`. If no later profile is waiting, `bash Renew-Voice.command renew` can request one. If the expiry does not advance, sharing an old copy cannot extend it.
3. Run `bash Renew-Voice.command share` and answer **y**. The Mac uses a temporary Tailscale Serve proxy to a loopback listener. The random URL is private to your Tailscale login. Keep the Mac awake and the Terminal session open. Only share the link with your own phone. Do not use it to replace a newer build.
4. On iPhone open the link in Safari, tap **Install Sill Voice** and confirm. Keep Tailscale connected. The install replaces the app and may disconnect the current stream. The link closes after 15 minutes or when you press Control-C in Terminal.
5. Reopen the app and verify the new expiry at the bottom of Settings. Once sharing is closed, run `bash Renew-Voice.command confirm` on the Mac to record a successful renewal. Never confirm a failed download. USB installation is still available if iOS or your VPN configuration prevents remote installation.

## Connect via Tailscale

1. Connect Tailscale on both devices. Use the standalone or Mac App Store Tailscale app on the Mac. Keep **Require pairing** enabled. Turn on **Remote Access**, leave **Allow connections from the internet** off and avoid router forwarding. The native protocol uses pinned TLS. No Tailscale Serve, public certificate or MagicDNS is required when using the Mac's tailnet IP.
2. Pair once while the Mac is unlocked. USB pairing can happen automatically without typing a code. On trusted Wi-Fi, use Sill Voice’s pairing code. Check the pairing method in **Settings → Devices**. Require pairing accepts a remembered device key on reconnect. Tailscale itself cannot authorize a new device. Let the phone connect with Remote Access enabled so it saves the Mac's current addresses. Use the saved Mac over the tailnet and verify the route before you travel.
3. Disconnect all Sill clients. In the Mac menu enable **Tailscale Only**. Standard Sill connectivity is the initial setting so you can pair. In strict mode the host suppresses Bonjour, blocks local and USB sessions, and accepts only previously paired remote sessions on a recognized Tailscale tunnel. Turn this option off locally to pair another device or return to normal Sill networking. A userspace relay or an unrecognized VPN provider is denied. This controls session admission. It does not configure your firewall or Tailscale access rules.
4. Allow only your intended device in the tailnet access policy for the Mac’s remote TCP port (default 7465). A paired device has substantial control of the Mac. Disconnect to end a session. In Mac Settings → Devices remove a phone to revoke future sessions.

## Using Spaceman

For automatic window sizing with Spaceman running, enable **Virtual Display** and use the optional [Spaceman Voice build](Packaging/Spaceman/README.md) on Apple silicon. Anomaly’s standard rules match applications and window titles. The optional build also ignores the two Sill Voice displays. It releases a window when Sill Voice stages it, so Aa, rotation and normal stage resizing work while Spaceman continues tiling other windows. When the window comes home, Spaceman can manage it again.

In Sill Voice on the Mac, **Settings → General** links to this guide when it finds no companion in either Applications folder. **Update Spaceman Voice** appears only when Sill Voice finds one copy of the companion. The first installation is separate.

1. If you already installed **Spaceman Voice.app** from Preview 10, skip to step 5. Otherwise download **Spaceman-Voice-Mac.zip** from the newest [Spaceman Voice release](https://github.com/dibstern/sill/releases?q=spaceman-voice). Compare its SHA-256 with GitHub’s release digest, then unzip it.
2. Open Terminal in the extracted folder and run `bash Sign-Spaceman.command`. This uses the saved Mac certificate from **Sign-Voice.command** and creates a separate app. No compilation or iPhone connection is needed.
3. Quit the original Spaceman, copy **Spaceman Voice.app** from the new Personal-Spaceman folder into Applications, then open it. Approve Accessibility for this copy if asked. It shares Spaceman’s settings and app identifier. Run only one at a time.
4. Check the waveform menu says **Spaceman ignores Sill Voice displays**. Enable **Virtual Display**, pick a resizable window and try **Aa** and rotation. The other windows should keep tiling.
5. For future updates, stop any active Skydive turn and choose **Update Spaceman Voice** in the Sill Voice waveform menu. The Mac checks the independent GitHub channel, verifies and signs a newer build with your saved identity and restarts the tiler if it was open. Keep one signed copy named **Spaceman Voice.app** in Applications or your home Applications folder.

Keep the original Spaceman for rollback. With the original running or Virtual Display off, Sill Voice streams individual windows in place, with pinch zoom and without automatic resizing. Pick a visible workspace if a window is parked. Sill Voice leaves the Spaceman rules file alone.

## Spotlight on Virtual Desktop

Press **⌘Space** or use the Spotlight key. With Accessibility permission, Sill Voice checks for a system search panel clipped at the top of the current virtual display and tries to move it below the menu bar. It leaves visible panels and physical desktops alone. If macOS refuses the move, [drag the search field down once](https://support.apple.com/guide/mac-help/mchlp1008/mac). macOS remembers the position.

## Speak to Skydive

1. Install [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) separately. Complete initial Skydive setup in ChatGPT and leave its microphone idle. You can then close the launcher. On Start, the host checks OpenAI’s signature and can open the installed Skydive helper. If its launcher is hidden, Sill Voice tries the default Control-Space shortcut once. If you changed that shortcut, restore the default or open the launcher manually. Use the system default input for Skydive. Stop calls and close other apps that might listen to the default input.
2. While disconnected, choose **Allow Skydive Voice** in the Mac menu. The choice persists until revoked. The phone cannot toggle that setting via the Sill settings protocol. If the Mac reports a permission problem on macOS 27.3 or later, use **Allow Control of Skydive** while disconnected. In **System Settings → Privacy & Security → System & App Protection Override**, add **Sill Voice.app** and allow Skydive under Choose Apps. Earlier macOS versions use Accessibility.
3. Reconnect with the updated preview on both devices. Find **Start Skydive** and **Unmute** in the stream toolbar alongside Desktop and Settings. The toolbar distinguishes waiting for status, voice off, Mac locked and a pending microphone check. Tap for details. Tap green **Start Skydive** and grant iPhone microphone access. **Unmute** while idle also starts a session. Speak when the phone shows **Mute** and the Mac shows its live mic. Use a headset to avoid feedback. **Retry Voice** means the app opened but the iPhone microphone did not connect. Tap it to retry on the running app. If Skydive is already listening locally, mute it there first.
4. **Mute** immediately closes the phone microphone and tells the Mac to discard queued speech. Skydive stays connected to BlackHole. Tap **Unmute** to resume. This control is independent of the Mac playback volume. In Full Screen an active session keeps both controls over the picture. Swipe in from the left to reveal the toolbar when idle.
5. With both apps updated, an active turn can survive a brief network interruption. When the connection drops the phone closes the mic and offers **Cancel**. If the same paired phone returns to the same unlocked Mac within five seconds of the last audio or mute heartbeat, a live mic resumes automatically and a muted mic stays muted. No speech from the gap is replayed. Voluntary network switches wait for the turn to end. **Stop Skydive**, **Stop Listening**, leaving the stream, opening settings, app inactivity, microphone interruption, revocation, sleep, Mac lock or expiry ends the turn. Tap Start again after a turn ends. Disconnect or quit the Mac host to end remote control as well.
6. **Ending** means the Mac is confirming Skydive has stopped. The phone mic is off. Sill Voice keeps the original input recorded in memory and retries the check, leaving BlackHole selected until mute or exit is confirmed. **Check** means it is taking longer than usual. Show the Skydive launcher and mute it if active, or quit Skydive if the status is unclear. Voice becomes ready automatically after a successful check while the Mac is unlocked and access is allowed. Tap Start to speak again. If you quit the Mac host before it finishes, verify Skydive is muted before checking System Settings → Sound → Input.
7. Earlier previews could clear the saved permission after an interrupted stop. If it was lost, mute or quit Skydive, verify Sound → Input, then enable **Allow Skydive Voice** once on the updated Mac while disconnected. The new version cannot infer prior consent from an absent setting.

## Check for Updates in a personal preview

**One-time setup from Preview 8 or earlier.** Install a new preview on both devices by USB with the steps above. After the iPhone installation, the script remembers your team, Mac signing identity, iPhone certificate selection or Automatic, and device ID. If your certificate or phone changes, run the installer again. Use **/Applications/Sill Voice.app** or **~/Applications/Sill Voice.app** in a folder your account can write to.

1. Choose **Check for Updates** from the waveform menu or Mac Settings → General. This checks only the highest published Sill Voice personal preview in the fork. An update is downloaded and signed locally. Approve Keychain or Xcode prompts as needed. This takes a few minutes. No compilation is needed.
2. The Mac automatically offers a new phone package for 15 minutes through Tailscale. Use the prerequisites under [Install while travelling](#install-while-travelling), including MagicDNS, HTTPS certificates and Serve. On the phone choose **Update Sill Voice** on the Connect screen, connect to the sharing Mac and tap **Install build**. If already connected, tap **Update Sill Voice** on the stream or in Settings. In the browser tap **Install Sill Voice**, confirm and go to the Home Screen. Settings also offers **Try direct installer**. On previews through 13 use **Open private install page** in connected Settings. There’s no need to paste a URL. To retry, choose **Share iPhone Update** on the Mac.
3. Reopen the app and compare the build in parentheses with the offered build. Mac and iPhone share a build number derived from the commit count. The release version can stay the same across previews. With both apps updated, reconnecting a paired phone on the offered build or newer closes the private link automatically. If sharing is still active, click **Stop Sharing**. Choose **Update Mac…** to confirm the restart. This disconnects active clients. You can reshare the signed phone update after restarting. If the Mac cannot replace itself, sign the download manually and copy the signed app as in the installation steps.
4. When renewal is enabled, the Mac keeps the previous enrollment until Xcode sees the new phone build. While away you can run `bash Renew-Voice.command confirm` after checking the installed build and expiry. If renewal staging failed, re-enroll by USB.

The installed updater checks the repository, tag, successful branch push, workflow, job digest, download hash, bundle IDs, build numbers, Mac signer and phone provisioning profile. It runs the helper from the installed app and never loads Python from a downloaded candidate to sign it. You still trust GitHub, the fork’s maintainers and the workflow. This preview does not use a separate publisher signing key. Keep your GitHub account and branch protected.

## Releases and updates

The workflow **Sill Voice for Mac and iPhone** runs on pushes to `skydive-voice`. It runs synthetic voice checks, builds the Mac app and an unsigned iOS device archive, then runs selected upstream checks including Duo, keyboard, zoom and updater tests. Only commits with **[voice-preview]** in the head commit message publish a GitHub prerelease after all checks pass. The release job has no Apple credentials. Previews do not enter the stable update feed.

The fork uses separate keychain names and a separate update feed. The manual personal preview flow above is separate from the public stable updater. This preview has no stable update signing keys. The normal Sill update mechanism stays inactive until you configure your own Apple Team ID and public release key. For a stable build, review the signer sources, run `Scripts/sign-update.sh --install-signer` and then `Scripts/sign-update.sh --new-key` once on your Mac. Keep that private key secure. Run `python3 Scripts/configure-voice.py YOURTEAMID` once. Review the changes, verify the public key, reinstall the signer and commit the public configuration. Follow the upstream release checklist with **your** bundle IDs and team, a Developer ID Application certificate, matching Mac provisioning profile, notarization, stapling and signed manifest. Keep the release signing key separate from CI. A change of signing identity may require new privacy grants or pairing. No build can guarantee that macOS will retain permissions.

For a public or unlisted release, confirm rights to the name and alternate icons, replace the App Store link and support information, validate privacy disclosures, supply a reviewable demo and test real devices first. The original project's App Store listing and approvals do not carry over.

Read [the privacy notes](VOICE-PRIVACY.md) and [Apache 2.0 license](LICENSE). This fork has no affiliation with the upstream developer, OpenAI, Tailscale or BlackHole.

### Update the Mac from a paired phone

Install a preview with this feature on both devices first. Open **Update Sill Voice** on the phone and connect, or open the connected Mac’s settings. Stop Skydive, then choose **Update Sill Voice on Mac**. The unlocked Mac checks for a preview and signs it locally with its saved credentials. Xcode or Keychain may need attention on the Mac. If an update is staged, choose **Install and Restart** and confirm. All sessions disconnect when Sill Voice restarts. Reconnect and use **Share iPhone Update** on the Mac for the signed phone build.

Voice permission is independent. If the phone shows **Retry Skydive**, a tap checks again and continues that start only if the same Mac responds ready within two seconds. If the Mac confirms voice is off, disconnect all devices and choose **Allow Skydive Voice** on the Mac. **Turn Off Skydive Voice** means permission is already enabled.
