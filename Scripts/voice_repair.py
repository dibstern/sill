"""Rebuild a trusted personal copy from a verified preview without a USB registration.

This utility ships only in the manual installer. It never signs an installed app
or imports code from it. A repaired copy must be installed explicitly in Finder.
"""
import fcntl
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("voice_update", HERE / "voice_update.py")
update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update)
sign = update.sign


def report(event, message="", **fields):
    if message:
        print(message, flush=True)


def diagnose(app, identity, scratch):
    if not app.exists():
        return
    print(f"Checking {app}", flush=True)
    try:
        sign.verify(app, identity.team, identity, scratch, stage="Installed Mac app")
    except SystemExit as error:
        print(str(error).split(". ", 1)[0] + ". This copy will not be modified.")
    else:
        print("This copy matches the saved team and certificate.")


def restore(directory):
    # The original USB installation is the authority for device and signing choices.
    item = update.receipt()
    mac, dist = update.identity(item)
    packaged = update.mac_info(directory / sign.APP)
    release = update.feed.latest()
    sign.require(release["commit"] == packaged[2] and release["number"] == packaged[0],
                 "Use Repair-Voice.command from the latest published Sill Voice preview.")

    def check(root, record):
        sign.require(update.validate_archive(root, record) == packaged,
                     "The verified archive differs from this preview. Download a fresh release.")
        return str(packaged[1])

    with tempfile.TemporaryDirectory(dir=update.BASE) as temp:
        scratch = Path(temp)
        print(f"Using saved Apple team {mac.team} for preview {packaged[0]}.")
        for parent in [Path("/Applications"), Path.home() / "Applications"]:
            diagnose(parent / sign.APP, mac, scratch)
        update.stage_release(item, release, mac, dist, scratch, check)
        # The prepared phone export stays in the private update area. The only
        # visible product is the new personally signed copy, never the raw app.
        output = Path(tempfile.mkdtemp(prefix="Personal-Repair-", dir=directory))
        target = output / sign.APP
        sign.run("ditto", update.PENDING / sign.APP, target)
        sign.verify(target, item["team"], mac, scratch, stage="New Mac app")
        sign.require(update.mac_info(target) == packaged, "Unexpected signed Mac preview.")
        return target


def main():
    os.umask(0o077)
    update.emit = report
    sign.private_folder()
    with os.fdopen(os.open(update.BASE / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Stop the current update or iPhone share first.")
        target = restore(HERE)
    print(f"Verified {target}\nQuit Sill Voice and copy the selected app into Applications. "
          "Open that copy, then choose Settings > General > Share iPhone Update.")
    subprocess.run(["open", "-R", target], check=False)


if __name__ == "__main__":
    try:
        main()
    except subprocess.SubprocessError:
        raise SystemExit("Apple tools failed. See the output above and check Xcode and Keychain.")
    except (ValueError, KeyError, IndexError, TypeError, OSError, plistlib.InvalidFileException):
        raise SystemExit("Repair could not finish. Extract the entire release into a writable folder and check the saved signing choices.")
