# Sill Voice side-by-side installation

On skydive-voice the default is a monitor with a waveform. Mac host name Sill Voice.app, executable SillVoice, iOS display name Sill Voice. Preserve both fork bundle IDs. Voice uses _sillvoice._tcp, sillvoice://pair, remote TCP 7465 and its own display vendor and state directories. Existing explicit ports remain user settings. Update both endpoints together.

Sign-Voice.command runs voice-signing.py and voice-device.py from the GitHub preview. Select valid Mac and iOS identities from the same certificate team. Xcode registration uses a disposable target, followed by a release-testing export and verified USB install of the prebuilt archive. Keys remain on the Mac. See VOICE.md for the install sequence, expiration and recovery.

The workflow runs Tests/voice-signing, Tests/voice-device and Tests/voice-status in addition to the existing checks. Real-device acceptance needs a paid account, a trusted phone, correct prompts and permissions, and two coexisting Mac apps. Test reconnects, both menu icons, capture, virtual desktop, microphone and Tailscale-only mode. Check that quitting or installing Voice leaves the other host running.
