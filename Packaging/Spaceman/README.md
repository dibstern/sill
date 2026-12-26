# Spaceman for Sill Voice

Optional, independent personal build for Apple silicon. Based on [Anomaly’s Spaceman 0.3.11](https://github.com/anomalyco/spaceman/tree/ae54efb78153b3f5395e11de373b56b4b71718f5). The accompanying MIT license covers the upstream code and compatibility patch. This build does not receive Anomaly’s automatic updates. Use a newer compatible build for future fixes.

The patch reserves the virtual screens identified by vendor 0x5116 and product/serial 1/1 or 2/2. It releases windows placed there and leaves the rest of the app’s windows under management. It does not add app-wide ignore rules. The build advertises this capability in its Info.plist. Sill Voice checks every running copy before staging.

1. Update Sill Voice on the Mac and iPhone. Have the saved Mac signing identity from a successful USB installation. Download **Spaceman-Voice-Mac.zip** from the same GitHub preview. Verify its SHA-256 against the release before running the included script. Keep your original app for rollback.
2. Unzip, open Terminal in the extracted folder and run `bash Sign-Spaceman.command`. The script signs a separate copy with your existing Mac identity and prints the path. It leaves your installed applications alone. This is a local development build without Apple notarization.
3. Quit the regular Spaceman. Copy **Spaceman Voice.app** from the new **Personal-Spaceman-…** folder into Applications and open it. Allow Accessibility for this signed copy if macOS requests it. The two builds share the same app identifier, configuration, and state. Do not run both. Check the login items if the original starts automatically.
4. In the Sill Voice waveform menu, turn **Virtual Display** on and confirm “Spaceman ignores Sill Voice displays”. Pick a resizable window, change **Aa**, rotate the phone, switch back to Desktop, and confirm normal tiling resumes. If the menu says “windows stream in place”, check which Spaceman copy is running.

To roll back, end the stream, quit Spaceman Voice and reopen your original Spaceman. No Spaceman configuration changes are required. The Sill Voice updater never replaces either tiler.

For a source build, check out the exact revision linked above, run `git apply /path/to/sill-voice.patch`, then `cargo test --locked -p spaceman --lib`. Use the macOS build steps in the Sill Voice workflow. No Apple signing credentials are provided to the build runner.
