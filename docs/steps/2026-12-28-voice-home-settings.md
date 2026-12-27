# Device settings before connecting

The gear beside the list and tile switch in ConnectScreen opens HostSettingsPanel in home scope. It shares the stream's saved preferences and shows the build and profile expiry. The first page holds picture, sound and sharing, the second input and app preferences. On a flat screen they scroll together. Session actions, Mac configuration, update offers and Disconnect stay in stream scope. A pairing card or incoming pairing link takes priority.

Mac General and the waveform menu check the two supported installation folders for Spaceman Voice. General links to first-time setup when there is no recognised copy and explains duplicate copies separately. The updater still rechecks the target before signing. Standard Spaceman still owns window sizes.

## Checks

Run Tests/checks/settings-pane/run.sh and Tests/checks/connection-list/run.sh. For Spaceman run Tests/voice-capture/run.sh and Tests/voice-spaceman/run.sh.

In the debug layout harness, use `-SillConnectCase looking -SillSettings 1` to inspect Home settings without a Mac. Try a narrow phone, both folded layouts and a large text size. Verify that Done and Escape return to the list, a saved preference survives relaunch and the same control shows it in a compatible session. Check that Add a Mac and outside link confirmation still work, and that a reconnect replaces Home settings with the stream.

On a Mac, check General and the waveform menu with zero, one and two copies. A first install should replace the setup link with Update after returning to Sill Voice.
