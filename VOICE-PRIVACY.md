# Sill Voice personal preview • data and access

Sill Voice is a modified version of Sill. The Mac and iOS device pair using Sill's existing protocol. They retain device identities and remembered peers for reconnecting. Removing a paired device on the Mac revokes its access. The Mac can see the device name and network address. Sill can display and log diagnostic details. Treat logs as private.

A paired device can view windows and desktops, use keyboard and pointer input and, depending on your Sill settings, exchange sound, clipboard contents and files. Sharing one window changes what is shown. It does not confine keyboard shortcuts or other commands to that window. Use a separate Mac account without sensitive data for testing. Only pair devices you trust with control of your session.

With Mac permission, tapping Start listening uses the iOS microphone. Audio goes over the existing paired TLS session to BlackHole 2ch on the Mac. The bridge buffers audio in memory and does not save or log samples. Skydive can process commands using signed-in accounts and may send voice and other information to its service provider under your account settings. The Mac's default input is temporarily changed. Other programs listening to that input can also receive audio. Separate recording or screen sharing features can retain what they capture.

Stop listening ends the microphone turn. Disconnect ends the stream. Revoke a device to prevent it connecting again. Tailscale Only is a separate, optional Mac setting. It restricts incoming sessions, without restricting internet traffic from Skydive, Apple, Tailscale, GitHub or your other apps. Update checks contact GitHub and expose normal network request metadata. You can disable checks in Settings.

The installer reads public certificates and valid signing identities from your Mac Keychain. Xcode uses your selected Apple team and may register the app identifier and the selected device with Apple, including its name and device ID. Temporary device selection files are removed on exit. The signed iPhone app and export logs may contain device identifiers. Keep the Personal folder private. The installer does not upload your keys or signed build to GitHub.

If you enable renewal, a per-user LaunchAgent keeps the selected phone identifier, team, build, expiry, archive and signed app under ~/Library/Application Support/Sill Voice/Renewal. Before export it can move a matching Xcode-managed cached profile into a private backup, restoring it after the attempt or on the next check if interrupted. The agent uses your existing Xcode session. It does not save Apple account passwords or copy signing keys. Disable it with Renew-Voice.command disable.

Optional remote installation shares only the signed app, manifest, icons and landing page through Tailscale Serve for at most 15 minutes. A device signed in as you with the link and network access can download the IPA, including the device identifiers in its embedded profile. Restrict TCP 8746 to your phone. Public certificate logs may identify the Mac's DNS name. The links can appear in Terminal scrollback, Safari history and synced clipboards. The renewal agent never starts sharing automatically.

This preview requires physical-device testing. It has not undergone a security audit or App Review.
