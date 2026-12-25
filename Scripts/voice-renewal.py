"""Opt-in, single-device renewal of a locally enrolled Sill Voice build."""
import contextlib
import datetime as dt
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
LIBRARY = Path.home() / "Library"
BASE = LIBRARY / "Application Support/Sill Voice/Renewal"
ACTIVE = BASE / "Active"
BACKUP = BASE / "Profile backup"
LABEL = "com.dibstern.sillvoice.renewal"
PLIST = LIBRARY / "LaunchAgents" / (LABEL + ".plist")
DOMAIN = "gui/" + str(os.getuid())
WINDOW = dt.timedelta(days=30)
FILES = ("voice-signing.py", "voice-renewal.py", "voice_cache.py", "voice-device.py",
         "voice-share.py", "Voice57.png", "Voice512.png", "Renew-Voice.command")
COMMANDS = "bash Renew-Voice.command [status | check | renew | share | confirm | disable]"


def load(name):
    spec = importlib.util.spec_from_file_location(name, HERE / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sign = load("voice-signing")
device = load("voice-device")
cache = load("voice_cache")


def now():
    return dt.datetime.now(dt.timezone.utc).replace(tzinfo=None, microsecond=0)


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def atomic(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        file.write(data)
        file.flush()
        os.fsync(file.fileno())
    os.replace(file.name, path)


def save(state, folder=None):
    folder = folder or ACTIVE
    atomic(folder / "state.json", json.dumps(state, sort_keys=True).encode())


def validate(state):
    sign.require(device.TEAM.fullmatch(state["team"]) and device.UDID.fullmatch(state["udid"])
                 and re.fullmatch(r"[0-9]{1,10}", state["build"]),
                 "Invalid enrollment. Run Sign-Voice.command again.")


def notify(state, message):
    print(message, flush=True)
    today = now().date().isoformat()
    send = (state.get("notice"), state.get("day")) != (message, today)
    state.update(notice=message, day=today)
    save(state)
    if send and not sys.stdout.isatty():
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            subprocess.run(["/usr/bin/osascript", "-e", "on run args",
                            "-e", 'display notification (item 1 of args) with title "Sill Voice"',
                            "-e", "end run", message], timeout=15, check=True)


def agent():
    return {"Label": LABEL, "StartInterval": 6 * 3600, "RunAtLoad": True,
            "ProgramArguments": ["/usr/bin/python3", "-I", "-B", str(ACTIVE / "voice-renewal.py"), "scheduled"],
            "EnvironmentVariables": {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}}


def stop():
    if PLIST.exists():
        sign.require(not PLIST.is_symlink() and sign.info(PLIST).get("ProgramArguments") ==
                     agent()["ProgramArguments"], "Another launch agent owns this path.")
        if subprocess.run(["launchctl", "print", DOMAIN + "/" + LABEL],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            sign.run("launchctl", "bootout", DOMAIN + "/" + LABEL)
        PLIST.unlink()


def start():
    atomic(PLIST, plistlib.dumps(agent()))
    sign.run("launchctl", "bootstrap", DOMAIN, PLIST)


def ipa_path(folder, record):
    sha = record["ipa"]
    sign.require(re.fullmatch(r"[0-9a-f]{64}", sha), "Invalid saved package hash.")
    return folder / (sha + ".ipa")


def describe(app, scratch, ipa, build):
    sign.require(sign.info(app / "Info.plist")["CFBundleVersion"] == build, "Unexpected iPhone build.")
    profile = sign.info(scratch / "profile.plist")
    return {"expires": profile["ExpirationDate"].isoformat(), "ipa": digest(ipa),
            "profile": digest(app / "embedded.mobileprovision")}


def enroll(selection, ipa):
    choice = json.loads(selection.read_bytes())
    phone = sign.ARCHIVE / "Products/Applications/Sill.app/Info.plist"
    state = {"team": choice["team"], "udid": choice["udid"], "build": sign.info(phone)["CFBundleVersion"]}
    validate(state)
    if ACTIVE.exists():
        old = json.loads((ACTIVE / "state.json").read_bytes())
        print(f"Current enrollment is build {old['build']} on phone ending {old['udid'][-6:]}.")
        if input("Replace this enrollment? [y/N] > ").strip().lower() not in ("y", "yes"):
            return
    PLIST.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=BASE) as temp:
        scratch = Path(temp)
        app = sign.verify_ipa(ipa, scratch, state["team"], None, state["udid"])
        state["installed"] = describe(app, scratch, ipa, state["build"])
        stage = scratch / "stage"
        stage.mkdir(mode=0o700)
        for name in FILES:
            shutil.copy(HERE / name, stage / name)
        shutil.copyfile(ipa, ipa_path(stage, state["installed"]))
        sign.run("ditto", "-c", "-k", "--keepParent", sign.ARCHIVE, stage / "Archive.zip")
        state["archive"] = digest(stage / "Archive.zip")
        save(state, stage)
        previous = scratch / "previous"
        enabled = PLIST.exists()
        stop()
        if ACTIVE.exists():
            ACTIVE.rename(previous)
        try:
            stage.rename(ACTIVE)
            start()
        except BaseException:
            if PLIST.exists() and not PLIST.is_symlink() and sign.info(PLIST) == agent():
                PLIST.unlink()
            if ACTIVE.exists():
                ACTIVE.rename(stage)
            if previous.exists():
                previous.rename(ACTIVE)
            if enabled:
                start()
            raise
    print("Automatic renewal enabled. Keep this Mac signed in to Xcode.")
    status(state)


def status(state):
    print(f"Build {state['build']} · iPhone ending {state['udid'][-6:]} · team {state['team']}")
    print("Last installed profile expires", state["installed"]["expires"], "UTC")
    if state.get("ready"):
        print("Awaiting installation. New profile expires", state["ready"]["expires"], "UTC")
    if state.get("notice"):
        print(state["day"], state["notice"])
    print(COMMANDS)


def expires(item):
    return dt.datetime.fromisoformat(item["expires"])


def refresh(state, scratch):
    archive = ACTIVE / "Archive.zip"
    sign.require(digest(archive) == state["archive"], "Saved archive changed. Reinstall from a trusted release.")
    sign.run("ditto", "-x", "-k", archive, scratch)
    source = scratch / "Sill.xcarchive"
    info = sign.info(source / "Products/Applications/Sill.app/Info.plist")
    sign.require(info.get("CFBundleIdentifier") == sign.IOS and info.get("CFBundleVersion") == state["build"],
                 "Saved archive does not match the enrolled build.")
    state["attempt"] = now().isoformat()
    save(state)
    with cache.refresh_cache(state["team"], state["udid"], sign.IOS, sign.decode, BACKUP,
                             state["installed"]["profile"]):
        app = sign.export(scratch, scratch, state["team"], None, state["udid"], archive=source)
    ipa = scratch / "iPhone/Sill-Voice.ipa"
    candidate = describe(app, scratch, ipa, state["build"])
    if expires(candidate) <= max(now(), expires(state["installed"])):
        notify(state, "Xcode returned no later expiry. Kept the installed build. Check signing in Xcode if this persists.")
        return False
    shutil.copyfile(ipa, ipa_path(ACTIVE, candidate))
    state["ready"] = candidate
    save(state)
    return True


def verified(state, item, scratch):
    ipa = ipa_path(ACTIVE, item)
    sign.require(digest(ipa) == item["ipa"], "The saved IPA has changed.")
    app = sign.verify_ipa(ipa, scratch, state["team"], None, state["udid"])
    sign.require(describe(app, scratch, ipa, state["build"]) == item, "Saved signing details changed.")
    return app


def complete(state):
    old = state["installed"]
    state["installed"] = state.pop("ready")
    state.pop("attempt", None)
    state.pop("shared", None)
    notify(state, "Renewal installed. Profile expires " + state["installed"]["expires"] + " UTC.")
    if old["ipa"] != state["installed"]["ipa"]:
        ipa_path(ACTIVE, old).unlink(missing_ok=True)


def check(state, mode):
    if state.get("ready") and expires(state["ready"]) <= now():
        state.pop("ready")
        state.pop("shared", None)
        save(state)
    if not state.get("ready"):
        if mode != "renew" and expires(state["installed"]) - now() > WINDOW:
            print("No renewal needed yet.")
            return
        if mode == "scheduled" and state.get("attempt") and (
                now() - dt.datetime.fromisoformat(state["attempt"]) < dt.timedelta(days=1)):
            return
        with tempfile.TemporaryDirectory() as temp:
            if not refresh(state, Path(temp)):
                return
    with tempfile.TemporaryDirectory() as temp:
        app = verified(state, state["ready"], Path(temp))
        result = device.reinstall(state["udid"], app, state["build"])
    if result == "installed":
        complete(state)
    elif result == "different-build":
        notify(state, "The app was removed or replaced. No automatic install. Re-enroll the current build or disable renewal.")
    else:
        notify(state, "Signed renewal ready. Connect your unlocked iPhone to Xcode or run Renew-Voice.command share.")


def share(state):
    # A download is not an installation receipt. Only record a pending share.
    item = state.get("ready") or state["installed"]
    with tempfile.TemporaryDirectory() as temp:
        verified(state, item, Path(temp))
    if not state.get("ready"):
        print("This link reinstalls the current profile. No later expiry is available.")
    print("A Tailscale HTTPS certificate can put this Mac’s DNS name in public certificate logs.")
    print("Only continue if this iPhone still runs the enrolled build. This can replace a newer app.")
    if input("Share this build privately for up to 15 minutes? [y/N] > ").lower().strip() not in ("y", "yes"):
        return
    if state.get("ready"):
        state["shared"] = item["ipa"]
        save(state)
        print("After verifying the installation, run bash Renew-Voice.command confirm.")
    sign.run(sys.executable, "-I", "-B", ACTIVE / "voice-share.py", ipa_path(ACTIVE, item), state["build"])


def confirm(state):
    sign.require(state.get("ready") and state["ready"]["ipa"] == state.get("shared")
                 and expires(state["ready"]) > now(), "No pending shared renewal.")
    if input("Did Sill Voice reopen and show the later profile expiry on your iPhone? [y/N] > "
             ).lower().strip() in ("y", "yes"):
        complete(state)


def main(args):
    mode = args[0] if args else "status"
    sign.require(mode in ("enable", "status", "disable", "check", "renew", "scheduled", "share", "confirm"),
                 COMMANDS)
    sign.require(mode == "scheduled" or sys.stdin.isatty(), "Run this command in Terminal.")
    BASE.mkdir(mode=0o700, parents=True, exist_ok=True)
    sign.require(not BASE.is_symlink() and BASE.stat().st_uid == os.getuid() and not BASE.stat().st_mode & 0o077,
                 "The renewal directory must be private.")
    with os.fdopen(os.open(BASE / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if mode == "scheduled":
                return  # Enrollment or a foreground command already owns this check.
            raise SystemExit("A renewal or sharing session is already running.")
        cache.recover(BACKUP)
        if mode == "enable" and len(args) == 3:
            return enroll(Path(args[1]), Path(args[2]))
        sign.require(HERE == ACTIVE.resolve() and not ACTIVE.is_symlink(), "Use the enrolled Renew-Voice.command.")
        state = json.loads((ACTIVE / "state.json").read_bytes())
        validate(state)
        if mode == "disable":
            stop()
            print("Automatic renewal disabled. Private files remain at", ACTIVE)
        elif mode == "status":
            print("Schedule configured." if PLIST.exists() else "Schedule disabled.")
            status(state)
        elif mode == "share":
            share(state)
        elif mode == "confirm":
            confirm(state)
        elif mode in ("check", "renew", "scheduled"):
            try:
                check(state, mode)
            except (Exception, SystemExit):
                notify(state, "Renewal needs attention. Check Xcode sign-in, certificates and membership, then run Renew-Voice.command check.")
                raise
        else:
            raise SystemExit(COMMANDS)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main(sys.argv[1:])
    except (KeyboardInterrupt, EOFError):
        raise SystemExit("Stopped.")
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError,
            plistlib.InvalidFileException) as error:
        raise SystemExit(f"Renewal could not finish. {error}")
