"""Personal Spaceman updater. Only the helper sealed inside Sill Voice runs."""
import fcntl
import hashlib
import importlib.util
import os
from pathlib import Path
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import zipfile

spec = importlib.util.spec_from_file_location("voice_update", Path(__file__).with_name("voice_update.py"))
host = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)
feed, sign, emit, require = host.feed, host.sign, host.emit, host.require

APP = "Spaceman Voice.app"
WORKFLOW = ".github/workflows/spaceman-voice.yml"
ASSET = "Spaceman-Voice-Mac.zip"
PROOF = "Could not match this release to a successful Spaceman Voice build on GitHub."
INVALID = "Unexpected Spaceman Voice archive. Nothing installed."
WRONG_APP = "Use your signed Spaceman Voice.app in Applications or your home Applications folder."
EXECUTABLES = {"MacOS/spaceman", "MacOS/spaceman-agent"}
FILES = EXECUTABLES | {"Info.plist", "Resources/AppIcon.icns", "Resources/Assets.car",
                       "_CodeSignature/CodeResources"}


def latest():
    choices = {}
    for release in feed._api("releases?per_page=100"):
        tag = re.fullmatch(r"spaceman-voice-([1-9][0-9]{0,9})", release["tag_name"])
        if tag and release["draft"] is False and release["prerelease"] is True:
            n = int(tag[1])
            require(n not in choices and release["published_at"], PROOF)
            choices[n] = release
    require(choices, "No Spaceman Voice build is available yet.")
    number = max(choices)
    release = choices[number]
    url = feed.RELEASES + release["tag_name"] + "/" + ASSET
    assets = [a for a in release["assets"] if a["name"] == ASSET]
    require(len(assets) == 1 and assets[0]["browser_download_url"] == url
            and assets[0]["state"] == "uploaded" and assets[0]["digest"].startswith("sha256:"), PROOF)
    asset = assets[0]
    record = feed._record(number, release["target_commitish"], asset["digest"][7:], asset["size"])
    # This line is only a lookup hint. Several scheduled builds can share the same
    # branch commit. Verify the actual run, attempt and publish job independently.
    hints = re.findall(r"^Build run: ([1-9][0-9]{0,18})\r?$", release["body"], re.M)
    require(len(hints) == 1, PROOF)
    return dict(record, run_id=int(hints[0]), url=url)


def verify_release(record):
    commit, number = record["commit"], record["number"]
    tag = f"tags/spaceman-voice-{number}"
    ref = feed._api("git/ref/" + tag)
    require(ref["ref"] == "refs/" + tag and ref["object"]["type"] == "commit"
            and ref["object"]["sha"] == commit, PROOF)
    path = f"actions/runs/{record['run_id']}"
    run = feed._api(path)
    require(run["id"] == record["run_id"] and run["path"] == WORKFLOW and run["run_number"] == number
            and run["repository"]["id"] == run["head_repository"]["id"] == feed.REPO_ID
            and run["event"] in ("schedule", "workflow_dispatch", "push") and run["head_branch"] == "main"
            and run["head_sha"] == commit and run["status"] == "completed" and run["conclusion"] == "success", PROOF)
    jobs = feed._api(path + "/jobs")["jobs"]
    proofs = [job for job in jobs if job["run_id"] == run["id"] and job["head_sha"] == commit
              and job["run_attempt"] == run["run_attempt"] and job["status"] == "completed"
              and job["conclusion"] == "success" and job["name"] == "Publish Spaceman Voice " + record["digest"]]
    require(len(proofs) == 1, PROOF)


def metadata(app):
    contents = app / "Contents"
    require(app.is_dir() and not app.is_symlink() and not contents.is_symlink(), WRONG_APP)
    for file in FILES:
        target = contents / file
        require(not target.parent.is_symlink() and not target.is_symlink() and target.is_file(), WRONG_APP)
    info = sign.info(contents / "Info.plist")
    require(info["CFBundleIdentifier"] == "anomaly.spaceman" and info["CFBundleExecutable"] == "spaceman-agent"
            and info.get("SillVoiceDisplayExclusion") == "1", WRONG_APP)
    if "SillVoiceBuild" not in info and "SillVoiceUpstream" not in info:
        return 0, None  # The personally signed companion supplied with Preview 10.
    number = info["SillVoiceBuild"]
    upstream = info["SillVoiceUpstream"]
    require(re.fullmatch("[1-9][0-9]{0,9}", number) and re.fullmatch("[a-f0-9]{40}", upstream), WRONG_APP)
    return int(number), upstream


def download(record, stage):
    verify_release(record)
    path = stage / ASSET
    feed._get(record["url"], path, record["size"], asset=True)
    require(path.stat().st_size == record["size"] and hashlib.sha256(path.read_bytes()).hexdigest()
            == record["digest"], PROOF)
    app = stage / APP
    prefix = "Spaceman-Voice/Spaceman.app/Contents/"
    expected = {prefix + file for file in FILES}
    with zipfile.ZipFile(path) as archive:
        items = archive.infolist()
        require(len(items) <= 128 and sum(i.file_size for i in items) <= 384 * 1024 * 1024, INVALID)
        names = set()
        for item in items:
            name = item.orig_filename
            parts = name.removesuffix("/").split("/")
            mode = item.external_attr >> 16
            require(name == item.filename and name.casefold() not in names and len(name) <= 512
                    and parts[0] in ("Spaceman-Voice", "__MACOSX")
                    and all(s not in (".", "..") and re.fullmatch(r"[a-zA-Z0-9_.@~ +()-]{1,255}", s)
                            for s in parts)
                    and not item.flag_bits & 1 and item.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                    and (stat.S_ISDIR(mode) if item.is_dir() else stat.S_ISREG(mode)), INVALID)
            names.add(name.casefold())
            if item.is_dir() or parts[0] == "__MACOSX":
                continue
            # Ignore the manual installer and release documentation. Extract only
            # the exact set of bundle files to paths constructed by this helper.
            require(name in expected or len(parts) == 2, INVALID)
        require(expected.issubset(archive.namelist()), INVALID)
        for file in FILES:
            item = archive.getinfo(prefix + file)
            require(bool((item.external_attr >> 16) & 0o111) == (file in EXECUTABLES), INVALID)
            target = app / "Contents" / file
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(item) as source, target.open("xb") as output:
                shutil.copyfileobj(source, output, length=1024 * 1024)
                require(0 < output.tell() == item.file_size, INVALID)
            target.chmod(0o755 if file in EXECUTABLES else 0o644)
        number, upstream = metadata(app)
        require(number == record["number"] and archive.read("Spaceman-Voice/UPSTREAM") ==
                (upstream + "\n").encode("ascii"), INVALID)
    return app


def check_location(app):
    require(app.is_absolute() and app.name == APP and app.is_dir() and app.resolve(strict=True) == app
            and app.parent in (Path("/Applications"), Path.home() / "Applications")
            and app.stat().st_uid == os.getuid(), WRONG_APP)


def verify_installed(app, identity, stage):
    sign.run("codesign", "--verify", "--deep", "--strict", app)
    with tempfile.TemporaryDirectory(dir=stage) as scratch:
        sign.verify(app, identity.team, identity, Path(scratch))
    return metadata(app)


def proceed():
    # Swift quits only the identified copy after this signal, waits for a clean
    # exit and checks for newly connected clients. A closed pipe cancels.
    emit("ready", "Ready to replace Spaceman Voice…")
    return bool(select.select([sys.stdin], [], [], 60)[0]) and sys.stdin.readline(9) == "install\n"


class RollbackFailure(Exception):
    """The private stage must survive a failed exchange back to the old app."""


def replace(app, new, identity, old, expected, stage):
    exchanged = False
    try:
        require(proceed(), "Spaceman Voice update cancelled.")
        check_location(app)
        require(verify_installed(app, identity, stage) == old
                and verify_installed(new, identity, stage) == expected, WRONG_APP)
        host.swap(app, new)
        exchanged = True
        require(verify_installed(app, identity, stage) == expected, INVALID)
    except BaseException:
        if exchanged:
            try:
                host.swap(app, new)
            except OSError as error:
                raise RollbackFailure from error
        check_location(app)
        require(verify_installed(app, identity, stage) == old, WRONG_APP)
        emit("rolledBack", "Spaceman Voice was not updated. The previous app is intact.")
        return
    emit("installed", f"Installed Spaceman Voice build {expected[0]} ({expected[1][:8]}).")


def update(app):
    check_location(app)
    emit("progress", "Checking GitHub for a tested Spaceman Voice build…")
    old = metadata(app)
    record = latest()
    if record["number"] <= old[0]:
        emit("current", f"Spaceman Voice build {old[0]} is up to date.")
        return
    # A new iPhone distribution certificate is irrelevant to this Mac-only update.
    identity, _ = host.identity(dict(host.receipt(), distribution=None))
    stage = Path(tempfile.mkdtemp(dir=app.parent, prefix=".SpacemanVoice-"))
    try:
        require(verify_installed(app, identity, stage) == old, WRONG_APP)
        emit("progress", "Verifying and downloading Spaceman Voice…")
        new = download(record, stage)
        sign.run("codesign", "--verify", "--deep", "--strict", new)
        emit("progress", "Signing Spaceman Voice with your saved Mac identity…")
        for target in [new / "Contents/MacOS/spaceman", new / "Contents/MacOS/spaceman-agent", new]:
            sign.run("codesign", "--force", "--options", "runtime", "--timestamp=none",
                     "--sign", identity.fingerprint, target)
        expected = verify_installed(new, identity, stage)
        require(expected[0] == record["number"], INVALID)
        replace(app, new, identity, old, expected, stage)
    except RollbackFailure:
        recovery = stage.name
        stage = None
        raise SystemExit(f"Rollback failed. The original app is in {recovery} beside Spaceman Voice.app.")
    finally:
        if stage is not None:
            shutil.rmtree(stage, ignore_errors=True)


def main():
    require(len(sys.argv) == 3 and sys.argv[1] == "update", "Unexpected Spaceman update command.")
    sign.private_folder()
    with os.fdopen(os.open(host.BASE / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit("Another update or private share is running.")
        update(Path(sys.argv[2]))


if __name__ == "__main__":
    os.umask(0o077)
    host.channel = os.fdopen(os.dup(1), "w")
    os.dup2(2, 1)
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    signal.signal(signal.SIGHUP, signal.default_int_handler)
    try:
        main()
    except SystemExit as error:
        emit("error", str(error) if isinstance(error.code, str) else "Spaceman Voice update stopped.")
    except PermissionError:
        emit("error", "Use a writable Applications folder for your signed copy of Spaceman Voice.")
    except subprocess.SubprocessError:
        emit("error", "Check the Mac signing identity, Keychain access and your signed Spaceman Voice app.")
    except (Exception, KeyboardInterrupt):
        emit("error", "Could not verify or install Spaceman Voice. Check your installed copy and retry.")
