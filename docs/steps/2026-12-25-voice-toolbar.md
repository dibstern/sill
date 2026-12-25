# Voice controls and Spotlight on the Virtual Desktop

The iPhone and iPad stream bars now always include Start/Stop Skydive and Mute/Unmute. When the Mac has not offered voice, a tap explains how to enable it. The cover bar tightens the gaps before reducing button widths. In book pose the two controls stay on the left of the hinge. An active Full Screen turn keeps a reachable Stop button. Mac audio playback controls stay separate.

The existing paired connection carries three new voice packets. Mute (11) closes local capture before dispatch and clears the Mac queue. The host responds Muted (12). The phone renews the muted turn every second and the host expires it after three seconds of silence. Resume (13) requires another local tap and a Listening response before reopening the mic. Lock, disconnect, loss of permission and timeouts still tear down the turn. Both ends must be updated. USB pairing and the Tailscale restrictions are unchanged.

After posting Command-Space to an active Virtual Desktop, the Mac briefly checks the system search panel against that display's visible area. Only a matching, clipped panel can be moved. It leaves the pointer and focus alone.

## Verification

- Run Tests/voice-client, voice-host, voice, voice-status, voice-output and voice-spotlight through the Apple workflow. The client harness exercises the controller with simulated time, permissions, audio input and transport.
- Run the phone-portrait, Duo and door-policy suites. Compare control spacing on the Duo cover, in book pose and in portrait. Check the toolbar with menus both present and absent.
- On hardware, test both microphone actions, Stop from either end, local refusal, lock and reconnect. Check the input selected before and after each turn. Verify that a muted phone cannot deliver speech.
- Try the native Spotlight key and Command-Space on the virtual display above and beside the main screen. Check an already visible panel and the normal physical Desktop as controls. macOS can refuse Accessibility positioning.
