"""Personal preview updater. Run only the helper sealed into the installed Mac app."""
import base64
import ctypes
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
HOST = HERE.parents[2]  # App/Contents/Resources/PersonalUpdate
channel = None


def module(name):
    spec = importlib.util.spec_from_file_location(name, HERE / (name + ".py"))
    value = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(value)
    return value


renew = module("voice-renewal")
sign = renew.sign
feed = module("voice_release")
share = module("voice-share")
require = sign.require
BASE = sign.PERSONAL
PENDING = BASE / "Prepared"


def emit(event, message="", **fields):
    if channel:
        print(json.dumps(dict(event=event, message=message, **fields)), file=channel, flush=True)


def receipt():
    path = BASE / "signing.json"
    require(path.is_file() and not path.is_symlink() and path.stat().st_uid == os.getuid()
            and not path.stat().st_mode & 0o077,
            "Run Sign-Voice.command once with your USB iPhone to save the signing choices.")
    item = json.loads(path.read_bytes())
    require(renew.device.TEAM.fullmatch(item["team"]) and renew.device.UDID.fullmatch(item["udid"])
            and isinstance(item["mac"], str) and re.fullmatch("[0-9A-F]{40}", item["mac"])
            and (item["distribution"] is None or (isinstance(item["distribution"], str)
                 and re.fullmatch("[0-9A-F]{40}", item["distribution"]))),
            "Run Sign-Voice.command again to reset signing choices.")
    return item


def choice(item, ids):
    def find(key, types):
        matches = [i for i in ids if i.team == item["team"] and i.fingerprint == item[key]
                   and any(i.name.startswith(t + ": ") for t in types)]
        require(len(matches) == 1, "The saved signing certificate is unavailable. Check Keychain or rerun Sign-Voice.command.")
        return matches[0]
    return (find("mac", [sign.DEVELOPMENT, sign.DEVELOPER_ID]),
            find("distribution", [sign.DISTRIBUTION]) if item["distribution"] else None)


def identity(item):
    valid = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    pem = subprocess.check_output(["security", "find-certificate", "-a", "-p"])
    return choice(item, sign.identities(valid, pem))


def mac_info(app):
    info = sign.info(app / "Contents/Info.plist")
    require(info["CFBundleIdentifier"] == sign.MAC and info["CFBundleExecutable"] == "SillVoice"
            and re.fullmatch("[a-f0-9]{40}", info["SillCommit"]) and not app.is_symlink(),
            "Unexpected Mac application identity.")
    version = (app / "Contents/Resources/PersonalUpdate/PREVIEW").read_text().strip()
    require(re.fullmatch("[1-9][0-9]{0,9}", version) and re.fullmatch("[1-9][0-9]{0,9}", info["CFBundleVersion"]),
            "Invalid preview version.")
    return int(version), int(info["CFBundleVersion"]), info["SillCommit"]


def validate_archive(root, release):
    candidate, build, commit = mac_info(root / sign.APP)
    require(candidate == release["number"]
            and commit == release["commit"] == (root / "COMMIT").read_text().strip(),
            "The release does not contain the expected newer Mac preview.")
    phone = sign.info(root / "Sill.xcarchive/Products/Applications/Sill.app/Info.plist")
    require(phone["CFBundleIdentifier"] == sign.IOS and phone["CFBundleVersion"] == str(build),
            "The iPhone archive and Mac preview do not match.")
    return candidate, build, commit


def validate(root, release, running):
    candidate, build, commit = validate_archive(root, release)
    require(candidate > running[0] and build > running[1] and commit != running[2],
            "The release does not contain the expected newer Mac preview.")
    return str(build)


def save(stage, info):
    (stage / "update.json").write_text(json.dumps(info))
    prior = stage.parent / "previous"
    if PENDING.exists():
        PENDING.rename(prior)
    try:
        stage.rename(PENDING)
    except BaseException:
        if prior.exists():
            prior.rename(PENDING)
        raise


def prepared(item, running):
    record = json.loads((PENDING / "update.json").read_bytes())
    require(record["signing"] == item and mac_info(PENDING / sign.APP) == (
        record["number"], int(record["build"]), record["commit"]),
        "Signing choices or update changed. Check for updates again.")
    require((record["number"] > running[0] and int(record["build"]) > running[1] and record["commit"] != running[2])
            or (record["number"], int(record["build"]), record["commit"]) == running,
            "Stale update. Check for updates again.")
    return record


def prepare(item, running):
    emit("progress", "Checking GitHub for a newer personal preview…")
    release = feed.latest()
    if release["number"] <= running[0]:
        emit("current", f"Preview {running[0]} is up to date.")
        return
    with tempfile.TemporaryDirectory(dir=BASE) as temp:
        scratch = Path(temp)
        mac, dist = identity(item)
        sign.verify(HOST, item["team"], mac, scratch, stage="Running Mac app")
        build = stage_release(item, release, mac, dist, scratch,
                              lambda root, record: validate(root, record, running))
    emit("prepared", f"Preview {release['number']} signed for both devices.", build=build)


def stage_release(item, release, mac, dist, scratch, check):
    """Always re-fetch through the verified feed. Never sign an installed bundle in place."""
    emit("progress", f"Verifying and downloading preview {release['number']}…")
    dest = scratch / "download"
    dest.mkdir(mode=0o700)
    root = feed.download(release, dest)
    build = check(root, release)
    stage = scratch / "new"
    stage.mkdir()
    host = stage / sign.APP
    (root / sign.APP).rename(host)
    sign.run("codesign", "--verify", "--strict", host)
    emit("progress", "Signing the Mac app with the saved identity…")
    sign.run("codesign", "--force", "--options", "runtime", "--timestamp=none", "--sign", mac.fingerprint, host)
    test = scratch / "verify"
    test.mkdir()
    sign.verify(host, mac.team, mac, test, stage="New Mac app")
    emit("progress", "Signing the iPhone app with Xcode. Approve any Keychain prompt on the Mac.")
    archive = root / "Sill.xcarchive"
    phone = sign.export(stage, scratch, mac.team, dist, item["udid"], archive=archive)
    require(sign.info(phone / "Info.plist")["CFBundleVersion"] == build, "Xcode changed the iPhone build.")
    ipa = stage / "iPhone/Sill-Voice.ipa"
    record = dict(release, build=build, signing=item, ipa=renew.digest(ipa))
    save(stage, record)
    try:
        renew.queue_upgrade(item["team"], item["udid"], archive, PENDING / "iPhone/Sill-Voice.ipa")
    except (Exception, SystemExit):
        emit("renewalWarning", "Could not stage automatic renewal. Re-enroll this build by USB to renew it.")
    return build


def offer(item, record):
    ipa = PENDING / "iPhone/Sill-Voice.ipa"
    require(renew.digest(ipa) == record["ipa"], "The saved phone update changed. Check again.")
    with tempfile.TemporaryDirectory(dir=BASE) as temp:
        dist = sign.Identity(item["distribution"], "", item["team"]) if item["distribution"] else None
        app = sign.verify_ipa(ipa, Path(temp), item["team"], dist, item["udid"])
        require(sign.info(app / "Info.plist")["CFBundleVersion"] == record["build"], "Unexpected phone build.")
    owner = os.getppid()
    def ready(url, expires):
        emit("offer", f"Sharing iPhone build {record['build']}. Reconnect after installing to confirm.",
             receipt=base64.b64encode(os.urandom(16)).decode("ascii"), url=url, build=record["build"], expires=expires)
    share.share(ipa, record["build"], on_ready=ready, cancelled=lambda: os.getppid() != owner)
    emit("closed", "The private link has closed.")


def swap(a, b):
    # APFS exchange, never leave a gap at the installed app's path.
    libc = ctypes.CDLL(None, use_errno=True)
    change = libc.renamex_np
    change.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    change.restype = ctypes.c_int
    if change(os.fsencode(a), os.fsencode(b), 2) != 0:  # RENAME_SWAP
        raise OSError(ctypes.get_errno(), "Could not exchange applications")


def install(item, running, record):
    require(record["number"] > running[0] and HOST.name == sign.APP and
            HOST.parent in (Path("/Applications"), Path.home() / "Applications"),
            "Use the signed Sill Voice.app in Applications or your home Applications folder.")
    signer, _ = identity(item)
    emit("progress", "Verifying both Mac signatures and installing…")
    with tempfile.TemporaryDirectory(dir=HOST.parent, prefix=".SillVoice-") as directory:
        stage = Path(directory)
        new = stage / sign.APP
        sign.run("ditto", PENDING / sign.APP, new)
        expected = record["number"], int(record["build"]), record["commit"]
        require(mac_info(new) == expected and mac_info(HOST) == running, "The Mac build has changed.")
        for index, path in enumerate([HOST, new]):
            scratch = stage / str(index)
            scratch.mkdir()
            sign.verify(path, item["team"], signer, scratch,
                        stage="Running Mac app" if path == HOST else "New Mac app")
        swap(HOST, new)
        try:
            sign.run("codesign", "--verify", "--strict", HOST)
            require(mac_info(HOST) == expected, "The signed preview was not installed.")
        except BaseException:
            try:
                swap(HOST, new)
            except OSError:
                # The old, verified app is still in stage. Keep it if the volume
                # refused rollback instead of letting normal temporary cleanup erase it.
                recovery = HOST.with_name("Sill Voice recovery-" + stage.name[-8:] + ".app")
                new.rename(recovery)
                raise SystemExit("Rollback needs attention. Open the Sill Voice recovery copy in Applications.")
            raise
    emit("installed", "Installed. Reopening Sill Voice…")


def main(command):
    sign.private_folder()
    running = mac_info(HOST)
    with os.fdopen(os.open(BASE / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Another personal update or share is running.")
        item = receipt()
        if command == "prepare":
            return prepare(item, running)
        if command == "status" and not (PENDING / "update.json").is_file():
            return emit("current", f"Running preview {running[0]}.")
        record = prepared(item, running)
        if command == "status":
            return emit("staged" if record["number"] > running[0] else "available",
                        f"iPhone build {record['build']} is ready to share.", build=record["build"])
        if command == "share":
            return offer(item, record)
        if command == "install":
            return install(item, running, record)
        raise SystemExit("Unknown update command.")


if __name__ == "__main__":
    os.umask(0o077)
    # Only the app's private pipe receives structured events. Keep tool output,
    # diagnostics, device identifiers and installation links out of host logs.
    channel = os.fdopen(os.dup(1), "w")
    os.dup2(2, 1)
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    signal.signal(signal.SIGHUP, signal.default_int_handler)
    try:
        main(sys.argv[1])
    except KeyboardInterrupt:
        emit("closed", "Private sharing stopped.")
    except SystemExit as error:
        emit("error", str(error) if isinstance(error.code, str) else "Update stopped.")
    except subprocess.SubprocessError:
        emit("error", "Apple tools failed. Check Xcode sign-in, Keychain and device registration, then retry.")
    except PermissionError:
        emit("error", "Cannot replace Sill Voice here. Use a writable Applications folder or install manually.")
    except (ValueError, KeyError, IndexError, TypeError, OSError, plistlib.InvalidFileException):
        emit("error", "Could not verify this update. Run the installer again from a trusted preview.")
