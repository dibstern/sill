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
    # Bound unattended exports so matching cached profiles are restored even if Xcode stalls.
    timeout = 900 if args[:2] == ('xcrun', 'xcodebuild') else None
    subprocess.run(args, check=True, timeout=timeout)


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
    print("Xcode manages the iPhone profile. Optionally require a specific distribution certificate.")
    index = choose("iPhone signing identity", ["Automatic with Xcode (recommended)"] +
                   ["Require " + i.label for i in dist])
    return mac, dist[index - 1] if index else None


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


def verify(app, team, expected, scratch, *, stage=None):
    stage = stage or {"Sill.app": "iPhone export", "Spaceman Voice.app": "Spaceman Voice"}.get(app.name, "Mac app")
    if stage == "Running Mac app":
        remedy = "Run Repair-Voice.command from the latest verified Sill Voice preview."
    elif stage == "iPhone export":
        remedy = "Check your team and profiles in Xcode or choose Automatic with Xcode."
    elif stage == "Spaceman Voice":
        remedy = "Use Sign-Spaceman.command with your saved Mac identity."
    else:
        remedy = "Check your Mac signing identity in Xcode and Keychain."

    try:
        run("codesign", "--verify", "--strict", app)
        details = subprocess.check_output(["codesign", "-dv", "--verbose=4", app],
                                          stderr=subprocess.STDOUT, text=True)
    except subprocess.CalledProcessError:
        raise SystemExit(f"{stage} is unsigned or its signature could not be verified. {remedy}")

    # A CI copy passes strict verification with an ad hoc signature. A missing
    # team, a different team, and a different certificate need separate diagnoses.
    fields = [line.partition("=") for line in details.splitlines()]
    teams = [value.strip() for key, sep, value in fields if sep and key.strip() == "TeamIdentifier"]
    adhoc = any(key.strip() == "Signature" and value.strip() == "adhoc" for key, _, value in fields)
    require(not adhoc, f"{stage} has an ad hoc signature with no Apple signing identity. {remedy}")
    require(len(teams) <= 1, f"{stage} reported multiple Apple Team IDs. {remedy}")
    require(teams and re.fullmatch("[A-Z0-9]{10}", teams[0]),
            f"{stage} has a missing or invalid Apple Team ID. {remedy}")
    require(teams[0] == team and (expected is None or expected.team == team),
            f"{stage} was signed by a different Apple team. {remedy}")
    if expected:
        # Never let an earlier verification's certificate stand in for this app's.
        with tempfile.TemporaryDirectory(dir=scratch) as folder:
            prefix = Path(folder) / "leaf-"
            try:
                run("codesign", "-d", "--extract-certificates=" + str(prefix), app)
                actual = hashlib.sha1((prefix.parent / "leaf-0").read_bytes()).hexdigest().upper()
            except (OSError, subprocess.CalledProcessError):
                raise SystemExit(f"{stage} has no readable signing certificate. {remedy}")
            require(expected.fingerprint == actual,
                    f"{stage} uses a different certificate on the same Apple team. {remedy}")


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


def options(team):
    # A matching cached profile can be Xcode managed. Enforce signer on the result.
    return dict(method="release-testing", teamID=team, destination="export",
                manageAppVersionAndBuildNumber=False, signingStyle="automatic")


def export(out, scratch, team, identity, udid, archive=ARCHIVE):
    opts = options(team)
    config = scratch / "ExportOptions.plist"
    config.write_bytes(plistlib.dumps(opts))
    destination = out / "iPhone"
    print("Exporting for registered devices with Xcode automatic signing.", flush=True)
    run("xcrun", "xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath", destination,
        "-exportOptionsPlist", config, "-allowProvisioningUpdates")
    ipas = list(destination.glob("*.ipa"))
    require(len(ipas) == 1, "Expected one iPhone IPA. Check Xcode's export log.")
    ipa = destination / "Sill-Voice.ipa"
    ipas[0].rename(ipa)
    return verify_ipa(ipa, scratch, team, identity, udid)


def verify_ipa(ipa, scratch, team, identity, udid):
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


PERSONAL = Path.home() / "Library/Application Support/Sill Voice/Personal Updates"


def private_folder():
    PERSONAL.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(not PERSONAL.is_symlink() and PERSONAL.stat().st_uid == os.getuid()
            and not PERSONAL.stat().st_mode & 0o077, "Your personal update folder must be private.")


def remember(mac, dist, udid):
    # Save selectors, never private keys or passwords. Only after an installation.
    private_folder()
    receipt = dict(team=mac.team, mac=mac.fingerprint, distribution=dist.fingerprint if dist else None,
                   udid=udid)
    with tempfile.NamedTemporaryFile(dir=PERSONAL, delete=False) as temp:
        temp.write(json.dumps(receipt).encode())
    os.replace(temp.name, PERSONAL / "signing.json")
    print("Saved this team, phone and signing choices for Check for Updates. Keys stay in Keychain.")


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
        if udid:
            remember(mac, dist, udid)
        run("open", out)
        if udid and sys.stdin.isatty():
            print("\nOptional renewal for this phone and build. A Mac login agent keeps a private "
                  "copy of the archive, requests a later profile within 30 days of expiry and "
                  "retries installation when this paired phone is reachable. It temporarily "
                  "sets aside matching cached profiles, then restores them. Future renewals "
                  "use automatic signing on this team. No server runs by default.")
            if input("Enable automatic renewal on this Mac? [y/N] > ").strip().lower() in ("y", "yes"):
                run(sys.executable, "-I", "-B", ROOT / "voice-renewal.py", "enable",
                    state, out / "iPhone/Sill-Voice.ipa")


if __name__ == "__main__":
    try:
        os.umask(0o077)
        main()
    except (EOFError, KeyboardInterrupt):
        raise SystemExit("Cancelled.")
    except subprocess.TimeoutExpired:
        raise SystemExit("Xcode did not finish within 15 minutes. Open Xcode and check its account prompts.")
    except subprocess.CalledProcessError as error:
        if HELPER in error.cmd:
            raise SystemExit(error.returncode)
        raise SystemExit(f"{error.cmd[0]} failed. Check the output above and your paid team in "
                         "Xcode. See VOICE.md for the manual export steps.")
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise SystemExit(f"Could not read the signing files. {error}")
