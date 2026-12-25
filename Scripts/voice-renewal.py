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


def archive_path(record):
    # Keep the initial enrollment path compatible. Upgrades use immutable names
    # so a crash before the atomic state switch always leaves a working archive.
    if not record.get("versioned"):
        return ACTIVE / "Archive.zip"
    sign.require(re.fullmatch(r"[0-9a-f]{64}", record["archive"]), "Invalid archive digest.")
    return ACTIVE / ("Archive-" + record["archive"] + ".zip")


def queue_upgrade(team, udid, archive, ipa):
    """Remember a signed upgrade only for an existing, matching opt-in schedule."""
    if not PLIST.exists() or not ACTIVE.exists():
        return False
    for folder in (BASE, ACTIVE):
        sign.require(not folder.is_symlink() and folder.stat().st_uid == os.getuid()
                     and not folder.stat().st_mode & 0o077, "The renewal folder must be private.")
    with os.fdopen(os.open(BASE / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Renewal is busy. Try the update again when the renewal or share finishes.")
        if not PLIST.exists() or PLIST.is_symlink() or sign.info(PLIST) != agent():
            return False
        state = json.loads((ACTIVE / "state.json").read_bytes())
        validate(state)
        if (team, udid) != (state["team"], state["udid"]):
            return False
        phone = sign.info(archive / "Products/Applications/Sill.app/Info.plist")
        build = phone["CFBundleVersion"]
        sign.require(archive.name == "Sill.xcarchive" and phone["CFBundleIdentifier"] == sign.IOS
                     and re.fullmatch(r"[0-9]{1,10}", build), "Unexpected upgrade archive.")
        previous = state.get("upgrade")
        if int(build) <= int(state["build"]) or (previous and int(build) < int(previous["build"])):
            return False
        with tempfile.TemporaryDirectory(dir=BASE) as temp:
            scratch = Path(temp)
            copy = scratch / "update.ipa"
            shutil.copyfile(ipa, copy)
            app = sign.verify_ipa(copy, scratch, team, None, udid)
            item = describe(app, scratch, copy, build)
            packed = scratch / "Archive.zip"
            sign.run("ditto", "-c", "-k", "--keepParent", archive, packed)
            candidate = dict(build=build, installed=item, archive=digest(packed), versioned=True)
            packed.replace(archive_path(candidate))
            copy.replace(ipa_path(ACTIVE, item))
            state["upgrade"] = candidate
            save(state)
        if previous:
            discard_replaced(previous, state)
        return True


def discard_replaced(previous, state):
    current = [state] + ([state["upgrade"]] if state.get("upgrade") else [])
    keep = {archive_path(s) for s in current}
    keep.update(ipa_path(ACTIVE, s[key]) for s in current for key in ("installed", "ready") if s.get(key))
    for path in [archive_path(previous)] + [ipa_path(ACTIVE, previous[key]) for key in ("installed", "ready")
                                           if previous.get(key)]:
        if path not in keep:
            with contextlib.suppress(OSError):
                path.unlink(missing_ok=True)


def installed_build(udid):
    """Ask only the enrolled physical device. A stale listing cannot confirm delivery."""
    try:
        phone = device.phones(allow_wifi=True).get(udid)
        if phone:
            apps = device.device_info("device", "info", "apps", "--device", phone[1],
                                      "--bundle-id", sign.IOS)["apps"]
            if (isinstance(apps, list) and len(apps) == 1 and apps[0].get("bundleIdentifier") == sign.IOS
                    and device.phones(allow_wifi=True).get(udid) == phone):
                return str(apps[0]["bundleVersion"])
    except (OSError, KeyError, ValueError, TypeError, AttributeError, subprocess.SubprocessError):
        pass
    return None


def adopt_upgrade(state):
    candidate = state["upgrade"]
    sign.require(int(candidate["build"]) > int(state["build"]) and candidate.get("versioned")
                 and digest(archive_path(candidate)) == candidate["archive"], "Invalid queued upgrade.")
    next_state = dict(team=state["team"], udid=state["udid"], build=candidate["build"],
                      installed=candidate["installed"], archive=candidate["archive"], versioned=True)
    validate(next_state)
    with tempfile.TemporaryDirectory() as temp:
        verified(next_state, next_state["installed"], Path(temp))
    notify(next_state, "Automatic renewal now follows Sill Voice build " + next_state["build"] + ".")
    discard_replaced(state, next_state)
    state.clear()
    state.update(next_state)


def status(state):
    print(f"Build {state['build']} · iPhone ending {state['udid'][-6:]} · team {state['team']}")
    print("Last installed profile expires", state["installed"]["expires"], "UTC")
    if state.get("ready"):
        print("Awaiting installation. New profile expires", state["ready"]["expires"], "UTC")
    if state.get("upgrade"):
        print("Awaiting confirmation of build", state["upgrade"]["build"],
              "on the iPhone. Reconnect it to Xcode or run Renew-Voice.command confirm.")
    if state.get("notice"):
        print(state["day"], state["notice"])
    print(COMMANDS)


def expires(item):
    return dt.datetime.fromisoformat(item["expires"])


def refresh(state, scratch):
    archive = archive_path(state)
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
    if state.get("upgrade"):
        observed = installed_build(state["udid"])
        if observed == state["upgrade"]["build"]:
            adopt_upgrade(state)
        elif observed and observed != state["build"]:
            notify(state, "The iPhone has a different build. No automatic install. Re-enroll to change builds.")
            return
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
    if state.get("upgrade"):
        observed = installed_build(state["udid"])
        if observed == state["upgrade"]["build"]:
            adopt_upgrade(state)
        elif observed:
            sign.require(observed == state["build"], "Sill Voice changed. Refusing an older package.")
        else:
            sign.require(input(f"Verify the phone still runs build {state['build']}. Enter its build number > "
                               ).strip() == state["build"], "Check the installed build and run confirm if updated.")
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
    if state.get("upgrade"):
        upgrade = state["upgrade"]
        observed = installed_build(state["udid"])
        if observed == upgrade["build"]:
            return adopt_upgrade(state)
        print(f"Pending Sill Voice build {upgrade['build']}, profile expires {upgrade['installed']['expires']} UTC.")
        if not observed and input("Verify the iPhone build and expiry in Settings. Enter its build number "
                                  "to confirm the update, or Return to skip > ").strip() == upgrade["build"]:
            return adopt_upgrade(state)
        if not state.get("shared"):
            print("Upgrade remains pending.")
            return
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
