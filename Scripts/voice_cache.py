"""Prompt Xcode to refresh only this phone's managed ad hoc signing profiles."""
import contextlib
import fcntl
import hashlib
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess


_CACHES = {"xcode": "Developer/Xcode/UserData", "legacy": "MobileDevice"}
_FILENAME = re.compile(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}\.mobileprovision")


def _matches(profile, filename, team, udid, bundle, known):
    """An ambiguous profile stays put. A friendly profile name is not evidence."""
    if not isinstance(profile, dict):
        return False
    ent = profile.get("Entitlements")
    prefixes = profile.get("ApplicationIdentifierPrefix")
    platforms = profile.get("Platform")
    devices = profile.get("ProvisionedDevices")
    certs = profile.get("DeveloperCertificates")
    return (
        (profile.get("IsXcodeManaged") is True
         or ("IsXcodeManaged" not in profile and known
             and profile.get("Name") == "iOS Team Ad Hoc Provisioning Profile: " + bundle))
        and profile.get("TeamIdentifier") == [team]
        and str(profile.get("UUID")).lower() == Path(filename).stem.lower()
        and isinstance(platforms, list) and "iOS" in platforms
        and isinstance(ent, dict) and ent.get("get-task-allow") is False
        and ent.get("com.apple.developer.team-identifier", team) == team
        and isinstance(prefixes, list) and len(prefixes) == 1
        and isinstance(prefixes[0], str) and re.fullmatch("[A-Z0-9]{10}", prefixes[0])
        and ent.get("application-identifier") == prefixes[0] + "." + bundle
        and not profile.get("ProvisionsAllDevices") and not ent.get("beta-reports-active")
        and isinstance(devices, list)
        and any(isinstance(d, str) and d.upper() == udid.upper() for d in devices)
        and isinstance(certs, list) and len(certs) == 1 and isinstance(certs[0], bytes)
        and bool(certs[0])
    )


def _cache(base):
    path = Path.home()
    for component in ("Library", *Path(base).parts, "Provisioning Profiles"):
        path = path / component
        try:
            info = path.lstat()
        except FileNotFoundError:
            return None
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
            return None
    return path


def _digest(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW), "rb") as source:
        return hashlib.sha256(source.read()).hexdigest()


def _eligible(path, name, team, udid, bundle, decode, known_digest):
    if not _FILENAME.fullmatch(name):
        return None
    try:
        before = path.lstat()
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.getuid()
                or before.st_nlink != 1):
            return None
        profile = decode(path)
        digest = _digest(path)
        after = path.lstat()
        if (os.path.samestat(before, after) and before.st_ctime_ns == after.st_ctime_ns
                and _matches(profile, name, team, udid, bundle, digest == known_digest)):
            return before, digest
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.SubprocessError):
        pass
    return None


def _transfer(source, destination, original):
    # link + unlink is no-clobber even if Xcode writes between the two calls.
    # If interrupted while both links exist, recovery keeps the cache link.
    try:
        os.link(source, destination, follow_symlinks=False)
    except FileExistsError:
        return False
    if not (os.path.samestat(original, destination.lstat()) and os.path.samestat(original, source.lstat())):
        raise OSError("A signing profile changed during refresh. Check the private profile backup.")
    source.unlink()
    return True


def _restore(backup):
    for label, base in _CACHES.items():
        cache = _cache(base)
        if cache is None:
            continue
        for saved in backup.glob(label + "-*.mobileprovision"):
            expected, _, name = saved.name[len(label) + 1:].partition("-")
            if not _FILENAME.fullmatch(name) or not re.fullmatch("[a-f0-9]{64}", expected):
                continue
            source = cache / name
            info = saved.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                continue
            if _digest(saved) != expected:
                raise OSError("Unexpected content in Sill Voice's profile backup.")
            if info.st_nlink == 2 and source.exists() and os.path.samestat(info, source.lstat()):
                saved.unlink()  # interrupted between link and unlink
            elif info.st_nlink == 1:
                # If Xcode replaced this UUID, save the original as historical
                # data only. Never resurrect it during another refresh cycle.
                if not _transfer(saved, source, info):
                    _transfer(saved, saved.with_suffix(".superseded"), info)


@contextlib.contextmanager
def _exclusive(backup):
    if not backup.is_absolute() or ".." in backup.parts:
        raise OSError("Use a private profile backup directory.")
    for ancestor in backup.parents:
        if ancestor == Path.home():
            break
        if ancestor.is_symlink():
            raise OSError("A profile backup directory cannot be a symlink.")
    backup.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = backup.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077):
        raise OSError("The profile backup directory must be private to this user.")
    with os.fdopen(os.open(backup / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def recover(backup):
    """Recover a previous interrupted refresh before the next scheduled check."""
    backup = Path(backup)
    if backup.exists():
        with _exclusive(backup):
            _restore(backup)


@contextlib.contextmanager
def refresh_cache(team, udid, bundle, decode, backup, known_digest=None):
    """Hold matching profiles outside Xcode's cache during a renewal export.

    Xcode may still return the same expiration. The caller must check before
    installing. A missing management flag requires both the previously installed
    profile's exact SHA-256 hex digest and the expected Xcode-generated name.
    """
    backup = Path(backup)
    if not udid or bundle != "com.dibstern.sillvoice" or not re.fullmatch("[A-Z0-9]{10}", team):
        raise ValueError("Expected a selected Sill Voice iPhone and team.")
    with _exclusive(backup):
        _restore(backup)
        moved = 0
        try:
            for label, base in _CACHES.items():
                cache = _cache(base)
                if cache is None:
                    continue
                for path in list(cache.glob("*.mobileprovision")):
                    match = _eligible(path, path.name, team, udid, bundle, decode, known_digest)
                    if match:
                        before, digest = match
                        saved = backup / f"{label}-{digest}-{path.name}"
                        if _transfer(path, saved, before):
                            moved += 1
            yield moved
        finally:
            _restore(backup)
