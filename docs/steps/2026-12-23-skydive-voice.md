# Personal fork with an optional Skydive microphone

Based on Saffsanity/sill at 0c776bc5ebfeff93aef9ab7c629a204ae211cda4. The new controls use the existing session, with no second listening service. The Mac UI, signing identity, distribution and update feed are fork-specific. See VOICE.md and VOICE-PRIVACY.md. No Pocketdive source, audio driver or third-party SDK is bundled.

Kind 192 starts with 53 56 01 in hex, followed by a control byte. Only the device sends probe (1), start (4), stop (6) and PCM (10). Only the Mac sends ready (2), disabled (3), listening (5), idle (7), failed (8) and busy (9). Only PCM carries more bytes, exactly 960 bytes of mono 24 kHz 16-bit little-endian audio. Readers skip unknown kinds. Upstream audio kind 43 and the reservation for kind 48 are unchanged.

The Mac requires authenticated TLS, a current pairing, a locally enabled host, an unlocked session and a single owner. The iOS app additionally checks the server pin, an active scene, a local tap and microphone authorization. A watchdog ends stalled turns. The optional Tailscale filter checks the provider, tunnel and addresses at admission and again during sessions.

Run Tests/voice/run.sh and Tests/voice-host/run.sh for framing and simulated access checks. The Audio Unit, converter, build and upstream tests in .github/workflows/skydive.yml require macOS. Verify on real devices before relying on this fork. Test normal and interrupted calls, manual mute, a second phone, lock, revoke, missing driver, application quit, sleep, routed audio restoration, IPv4 and IPv6, LAN denial and Tailscale disconnection. Check that keyboard shortcuts, window changes, pinch zoom, the Duo fold, the keyboard and Picture in Picture still work during a voice turn.
