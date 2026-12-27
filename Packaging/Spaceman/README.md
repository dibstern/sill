# Spaceman for Sill Voice

Optional personal build for Apple silicon based on [Anomaly’s Spaceman](https://github.com/anomalyco/spaceman). The accompanying MIT license covers the upstream code and compatibility patch. The release links the exact upstream commit and fork patch. The archive also records the source commit in UPSTREAM.

The patch reserves the virtual screens identified by vendor 0x5116 and product/serial 1/1 or 2/2. It releases windows placed there and leaves the rest of the app’s windows under management. It does not add app-wide ignore rules. The build advertises this capability in its Info.plist. Sill Voice checks every running copy before staging.

1. Update Sill Voice on the Mac and iPhone. Have the saved Mac signing identity from a successful USB installation. Download **Spaceman-Voice-Mac.zip** from the latest [Spaceman Voice release](https://github.com/dibstern/sill/releases?q=spaceman-voice). Verify its SHA-256 against the release before running the included script. Keep your original app for rollback.
2. Unzip, open Terminal in the extracted folder and run `bash Sign-Spaceman.command`. The script signs a separate copy with your existing Mac identity and prints the path. It leaves your installed applications alone. This is a local development build without Apple notarization.
3. Quit the regular Spaceman. Copy **Spaceman Voice.app** from the new **Personal-Spaceman-…** folder into Applications and open it. Allow Accessibility for this signed copy if macOS requests it. The two builds share the same app identifier, configuration, and state. Do not run both. Check the login items if the original starts automatically.
4. In the Sill Voice waveform menu, turn **Virtual Display** on and confirm “Spaceman ignores Sill Voice displays”. Pick a resizable window, change **Aa**, rotate the phone, switch back to Desktop, and confirm normal tiling resumes. If the menu says “windows stream in place”, check which Spaceman copy is running.

## Updates

If you installed Spaceman Voice from Preview 10 you can update it directly. Keep exactly one signed **Spaceman Voice.app** in Applications or your home Applications folder. Update Sill Voice first, stop any active Skydive turn and click **Update Spaceman Voice** in its waveform menu. The updater verifies the release and signs a newer build locally before asking the running tiler to quit. It reopens the app if it was running. Keep the original Spaceman closed.

[GitHub Actions](https://github.com/dibstern/sill/actions/workflows/spaceman-voice.yml) checks upstream’s default development branch daily, reapplies the display patch when inputs change and runs the build and tests. A conflict or failure leaves the last published build available. Check the workflow for errors. The stock updater is disabled in this build to keep the display exclusions intact.

To roll back, end the stream, quit Spaceman Voice and reopen your original Spaceman. No Spaceman configuration changes are required. The updater leaves the original Spaceman alone.

For a source build, check out the exact revision in UPSTREAM, run `git apply /path/to/sill-voice.patch`, then `cargo test --locked -p spaceman --lib`. Use the macOS build steps in the Spaceman Voice workflow. No Apple signing credentials are provided to the build runner.
