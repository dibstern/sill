"""Local signing for the prebuilt Sill Voice host and iOS archive (Python 3.9+)."""
import base64
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
from typing import NamedTuple

ROOT = Path(__file__).resolve().parent
MAC = "com.dibstern.sillvoice.mac"
IOS = "com.dibstern.sillvoice"
APP = "Sill Voice.app"
ARCHIVE = ROOT / "Sill.xcarchive"
HELPER = ROOT / "voice-device.py"
DEVELOPMENT = "Apple Development"
DISTRIBUTION = "Apple Distribution"
DEVELOPER_ID = "Developer ID Application"


class Identity(NamedTuple):
    fingerprint: str
    name: str
    team: str

    @property
    def label(self):
        return f"{self.name}   ·   {self.fingerprint[-8:]}"


def run(*args):
    subprocess.run(args, check=True)


def certificate_team(der):
    # The ID in the Apple Development common name may be a person ID.
    # Apple's team identifier is the certificate subject's organizational unit.
    subject = subprocess.check_output(
        ["/usr/bin/openssl", "x509", "-inform", "DER", "-noout", "-subject",
         "-nameopt", "sep_multiline,sname"], input=der)
    teams = re.findall(rb"^[ \t]*OU[ \t]*=[ \t]*([A-Z0-9]{10})[ \t]*$", subject, re.M)
    return teams[0].decode() if len(teams) == 1 else None


def identities(valid, pem):
    # Match only valid identities with a private key to their PUBLIC certificates.
    names = {fp.upper(): name for fp, name in re.findall(
        r'^\s*\d+\)\s+([0-9a-fA-F]{40})\s+"([^"\r\n]+)"\s*$', valid, re.M)
        if name.startswith((DEVELOPMENT + ": ", DEVELOPER_ID + ": ", DISTRIBUTION + ": "))
        and name.isprintable()}
    result = []
    for data in re.findall(rb"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", pem, re.S):
        der = base64.b64decode(data)
        fp = hashlib.sha1(der).hexdigest().upper()  # Keychain's codesign selector
        if fp in names:
            team = certificate_team(der)
            if team:
                result.append(Identity(fp, names.pop(fp), team))
    return sorted(result, key=lambda x: (x.team, x.name, x.fingerprint))


def choose(prompt, labels):
    for i, label in enumerate(labels, 1):
        print(f"  {i}. {label}")
    while True:
        answer = input(prompt + " [1] or q to quit > ").strip().lower() or "1"
        if answer == "q":
            raise SystemExit("Cancelled.")
        if answer in {str(i) for i in range(1, len(labels) + 1)}:
            return int(answer) - 1


def select(ids):
    teams = sorted({i.team for i in ids if not i.name.startswith(DISTRIBUTION + ":")})
    if not teams:
        raise SystemExit("No usable Mac signing identity. In Xcode > Settings > Accounts, choose "
                         "your paid team > Manage Certificates > + > Apple Development. "
                         "Check that its private key is on this Mac and the login keychain is unlocked.")
    labels = [t + "  —  " + ", ".join(sorted({i.name for i in ids if i.team == t})) for t in teams]
    team = teams[choose("Select your paid Apple team", labels)]
    macs = [i for i in ids if i.team == team and not i.name.startswith(DISTRIBUTION + ":")]
    dist = [i for i in ids if i.team == team and i.name.startswith(DISTRIBUTION + ":")]
    print("Use the same identity each time for Mac permissions. Apple Development is enough.")
    mac = macs[choose("Mac signing identity", [i.label for i in macs])]
    print("For iPhone, Xcode can manage distribution signing and provisioning on this team.")
    index = choose("iPhone signing identity", [i.label for i in dist] + ["Automatic with Xcode"])
    return mac, dist[index] if index < len(dist) else None


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def info(path):
    return plistlib.loads(path.read_bytes())


def check_inputs():
    host = ROOT / APP
    phone = ARCHIVE / "Products/Applications/Sill.app"
    require(HELPER.is_file() and (ROOT / "COMMIT").is_file() and host.is_dir() and phone.is_dir(),
            "Extract the entire Sill-Voice folder and run its Sign-Voice.command.")
    commit = (ROOT / "COMMIT").read_text().strip()
    bundle = info(host / "Contents/Info.plist")
    require(re.fullmatch("[a-f0-9]{40}", commit) and bundle.get("SillCommit") == commit
            and bundle.get("CFBundleIdentifier") == MAC and bundle.get("CFBundleExecutable") == "SillVoice",
            "Unexpected Mac build or identity.")
    require(info(phone / "Info.plist").get("CFBundleIdentifier") == IOS, "Unexpected iPhone archive.")
    run("codesign", "--verify", "--strict", host)
    print(f"Sill Voice build {commit}\nPrivate keys stay on this Mac. Use your paid team from Xcode.")


def verify(app, team, expected, scratch):
    run("codesign", "--verify", "--strict", app)
    details = subprocess.check_output(["codesign", "-dv", "--verbose=4", app],
                                      stderr=subprocess.STDOUT, text=True)
    require("TeamIdentifier=" + team in details.splitlines(), "Different team on the signed app.")
    if expected:
        prefix = scratch / ("leaf-" + expected.fingerprint + "-")
        run("codesign", "-d", "--extract-certificates=" + str(prefix), app)
        actual = hashlib.sha1(Path(str(prefix) + "0").read_bytes()).hexdigest().upper()
        require(expected.fingerprint == actual, "The signing certificate differs from your selection. "
                "No installation. Check your profiles in Xcode or choose Automatic with Xcode.")


def valid_profile(profile, team, udid, identity):
    ent = profile.get("Entitlements", {})
    devices = profile.get("ProvisionedDevices", [])
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    return (profile.get("TeamIdentifier") == [team]
            and profile.get("ExpirationDate", datetime.datetime.min) > now
            and any(ent.get("application-identifier") == prefix + "." + IOS
                    for prefix in profile.get("ApplicationIdentifierPrefix", []))
            and not ent.get("get-task-allow") and bool(devices)
            and (not udid or udid in {device.upper() for device in devices})
            and (not identity or any(hashlib.sha1(cert).hexdigest().upper() == identity.fingerprint
                                     for cert in profile.get("DeveloperCertificates", []))))


def decode(path):
    return plistlib.loads(subprocess.check_output(["security", "cms", "-D", "-i", path],
                                                  stderr=subprocess.DEVNULL))


def existing_profile(identity, udid):
    if not identity:
        return None
    candidates = []
    for base in ("Developer/Xcode/UserData", "MobileDevice"):
        folder = Path.home() / "Library" / base / "Provisioning Profiles"
        for path in folder.glob("*.mobileprovision"):
            try:
                profile = decode(path)
                if valid_profile(profile, identity.team, udid, identity) and profile.get("UUID"):
                    candidates.append((profile["ExpirationDate"], profile["UUID"]))
            except (OSError, subprocess.CalledProcessError, plistlib.InvalidFileException, ValueError):
                continue
    return max(candidates)[1] if candidates else None


def options(team, identity, profile_id):
    opts = dict(method="release-testing", teamID=team, destination="export",
                manageAppVersionAndBuildNumber=False, signingStyle="automatic")
    # Xcode can pin a specific distribution identity only with a matching profile.
    # For new devices automatic export generates a profile. Verify the signer
    # before installing, including on this first export.
    if identity and profile_id:
        opts.update(signingStyle="manual", signingCertificate=identity.fingerprint,
                    provisioningProfiles={IOS: profile_id})
    return opts


def export(out, scratch, team, identity, udid):
    opts = options(team, identity, existing_profile(identity, udid))
    config = scratch / "ExportOptions.plist"
    config.write_bytes(plistlib.dumps(opts))
    destination = out / "iPhone"
    print("Exporting for registered devices with Xcode. Keep the iPhone connected.", flush=True)
    run("xcrun", "xcodebuild", "-exportArchive", "-archivePath", ARCHIVE, "-exportPath", destination,
        "-exportOptionsPlist", config, "-allowProvisioningUpdates")
    ipas = list(destination.glob("*.ipa"))
    require(len(ipas) == 1, "Expected one iPhone IPA. Check Xcode's export log.")
    ipa = destination / "Sill-Voice.ipa"
    ipas[0].rename(ipa)
    run("ditto", "-x", "-k", ipa, scratch / "export")
    app = scratch / "export/Payload/Sill.app"
    require(info(app / "Info.plist").get("CFBundleIdentifier") == IOS, "Unexpected export identity.")
    verify(app, team, identity, scratch)
    profile = decode(app / "embedded.mobileprovision")
    require(valid_profile(profile, team, udid, identity), "The release-testing profile does not cover "
            "this team, app, device or certificate, or it expired. Refresh the profile in Xcode.")
    (scratch / "profile.plist").write_bytes(plistlib.dumps(profile))
    print(f"Verified {ipa}\nProfile expires {profile['ExpirationDate']} UTC.", flush=True)
    return app


def main():
    check_inputs()
    valid = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    public = subprocess.check_output(["security", "find-certificate", "-a", "-p"])
    mac, dist = select(identities(valid, public))
    out = Path(tempfile.mkdtemp(prefix="Personal-", dir=ROOT))
    host = out / APP
    with tempfile.TemporaryDirectory() as temp:
        scratch = Path(temp)
        run("ditto", ROOT / APP, host)
        run("codesign", "--force", "--options", "runtime", "--timestamp=none",
            "--sign", mac.fingerprint, host)
        verify(host, mac.team, mac, scratch)
        print(f"Signed {host}\nCopy this app into Applications. Quit any old Voice preview first.",
              flush=True)
        state = scratch / "device.json"
        run(sys.executable, "-I", "-B", HELPER, "prepare", mac.team, state)
        udid = json.loads(state.read_bytes())["udid"]
        app = export(out, scratch, mac.team, dist, udid)
        run(sys.executable, "-I", "-B", HELPER, "install", state, scratch / "profile.plist", app)
    run("open", out)


if __name__ == "__main__":
    try:
        os.umask(0o077)
        main()
    except (EOFError, KeyboardInterrupt):
        raise SystemExit("Cancelled.")
    except subprocess.CalledProcessError as error:
        if HELPER in error.cmd:
            raise SystemExit(error.returncode)
        raise SystemExit(f"{error.cmd[0]} failed. Check the output above and your paid team in "
                         "Xcode. See VOICE.md for the manual export steps.")
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise SystemExit(f"Could not read the signing files. {error}")
