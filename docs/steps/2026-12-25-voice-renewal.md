# Fix profile selection and support personal renewal

The Preview 4 helper passed an Xcode-managed ad hoc profile UUID into a manual export. Always use Xcode automatic signing and verify a requested signer on the output. Tests/voice-signing reproduces a matching cached managed profile and an explicit certificate choice.

Renew-Voice.command controls a local, opt-in LaunchAgent. Tests/voice-renewal covers the expiry comparison, pinned archive, retention of pending IPAs and install acknowledgements. Tests/voice-device covers USB enrollment and reinstallation only on the same paired phone and same installed build. Tests/voice-cache exercises narrowly scoped backup and recovery. Tests/voice-share uses loopback and simulated Tailscale status to check private, temporary Serve delivery. VoiceProfile displays the local profile date when present.

See VOICE.md for installation, remote approval, limits, rollback and privacy. Real account renewal and real iPhone installs over USB, Wi-Fi and cellular require hardware verification.
