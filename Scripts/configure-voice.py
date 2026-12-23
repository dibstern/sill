#!/usr/bin/env python3
"""Set the public release identity once. The signing key stays in the Mac login keychain."""
from pathlib import Path
import argparse
import base64
import re
import subprocess

ROOT = Path(__file__).resolve().parent.parent
PINS = (
    "Packaging/ExportOptions-appstore.plist", "Packaging/SillRelease.entitlements",
    "Scripts/make-app.sh", "Scripts/release.sh", "Scripts/release-ios.sh", "Scripts/sign-update.sh",
    "Sources/SillHost/KeychainIdentityStore.swift", "Sources/SillMenuBar/UpdateInstallPolicy.swift",
    "Tests/checks/update-install/main.swift", "Tests/checks/update-install/mutants.py",
)


def plan(team, public):
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise ValueError("Expected a 10-character Apple Team ID.")
    if not re.fullmatch(r"[a-zA-Z0-9+/]{43}=", public) or len(base64.b64decode(public, validate=True)) != 32:
        raise ValueError("The local signer did not return a valid public key.")
    changes = {}

    def replace(path, old, new, count=None):
        p = ROOT / path
        data = p.read_text()
        if not data.count(old) or count is not None and data.count(old) != count:
            raise ValueError(f"Unexpected or previously configured file {path}. No changes made.")
        changes[p] = data.replace(old, new)

    for path in PINS:
        replace(path, "VOICE_TEAM", team)
    replace("iOSClient/Sill.xcodeproj/project.pbxproj", 'DEVELOPMENT_TEAM = "";', f"DEVELOPMENT_TEAM = {team};", 2)
    replace("Sources/SillMenuBar/UpdateManifest.swift", "static let releaseKeys: [String] = []",
            f'static let releaseKeys: [String] = ["{public}"]', 1)
    return changes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("team", help="Your public Apple Developer Team ID")
    opts = parser.parse_args()
    signer = subprocess.check_output(["Scripts/sign-update.sh", "--public-key"], cwd=ROOT, text=True)
    match = re.search(r"public key ([a-zA-Z0-9+/]{43}=) ", signer)
    if not match:
        raise SystemExit("Run Scripts/sign-update.sh --install-signer and --new-key first.")
    try:
        changes = plan(opts.team, match.group(1))
    except ValueError as error:
        raise SystemExit(str(error)) from error
    for path, updated in changes.items():
        path.write_text(updated)
    print("Review git diff. Reinstall the signer after confirming the public key and Team ID.")


if __name__ == "__main__":
    main()
