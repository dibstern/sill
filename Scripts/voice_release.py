"""Fetch a public Sill Voice preview using the installed app's code (Python 3.9+).

Trust GitHub's HTTPS API for the pinned repository and the completed push workflow.
An uploaded asset or its accompanying checksum alone is never authority to sign it.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
from urllib.parse import urlsplit
import zipfile
import zlib


REPO = "dibstern/sill"
REPO_ID = 1508477489
API = "https://api.github.com/repos/" + REPO + "/"
RELEASES = "https://github.com/" + REPO + "/releases/download/"
WORKFLOW = ".github/workflows/skydive.yml"
ASSET = "Sill-Voice-Apple.zip"
MAX_DOWNLOAD = 256 * 1024 * 1024
MAX_EXPANDED = 768 * 1024 * 1024
MAX_METADATA = 4 * 1024 * 1024
UNVERIFIED = "The release does not match a successful Sill Voice build on GitHub. Nothing signed."
BAD_ARCHIVE = "Unexpected contents in the Sill Voice archive. Nothing signed."


def require(condition, message=UNVERIFIED):
    if not condition:
        raise SystemExit(message)


def _url(number):
    return RELEASES + f"voice-preview-{number}/" + ASSET


def _get(url, output, limit, asset=False):
    # System curl uses the Mac's root certificates. Never read ~/.curlrc, tokens,
    # cookies or a caller's environment, and check every redirect before following it.
    timeout = 180 if asset else 20
    for hop in range(3):
        try:
            result = subprocess.run([
                "/usr/bin/curl", "-q", "--silent", "--globoff", "--proto", "=https",
                "--user-agent", "Sill-Voice-Updates", "--max-filesize", str(limit),
                "--connect-timeout", "10", "--max-time", str(timeout),
                "--output", str(output), "--write-out", "%{http_code}\\n%{redirect_url}",
                "--url", url,
            ], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                timeout=timeout + 5, env={"PATH": "/usr/bin:/bin"})
            status, _, redirect = result.stdout.decode("ascii").partition("\n")
        except (OSError, UnicodeError, subprocess.SubprocessError):
            raise SystemExit("Could not contact GitHub. Check your connection and try again.")
        if status in ("403", "429"):
            raise SystemExit("GitHub limited this update request. Try again later.")
        require(result.returncode == 0,
                "GitHub download failed or exceeded the size limit.")
        if status == "200":
            require(output.is_file() and output.stat().st_size <= limit)
            return
        require(asset and hop < 2 and status in ("301", "302", "303", "307", "308"),
                "GitHub could not provide the requested Sill Voice release.")
        parsed = urlsplit(redirect)
        require(parsed.scheme == "https" and not parsed.fragment and parsed.netloc in
                ("release-assets.githubusercontent.com", "objects.githubusercontent.com")
                and "\\" not in redirect and redirect.isprintable() and " " not in redirect)
        output.unlink(missing_ok=True)
        url = redirect


def _api(endpoint):
    try:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "response.json"
            _get(API + endpoint, path, MAX_METADATA)
            return json.loads(path.read_bytes())
    except (OSError, ValueError, RecursionError):
        raise SystemExit("Could not read the Sill Voice release information from GitHub.")


def _record(number, commit, digest, size):
    require(type(number) is int and 0 < number < 10**10
            and isinstance(commit, str) and re.fullmatch("[0-9a-f]{40}", commit)
            and isinstance(digest, str) and re.fullmatch("[0-9a-f]{64}", digest)
            and type(size) is int and 0 < size <= MAX_DOWNLOAD)
    return dict(number=number, commit=commit, digest=digest, size=size)


def latest():
    """Untrusted candidate for version comparison. Only download() authorizes its use."""
    try:
        releases = _api("releases?per_page=100")
        require(isinstance(releases, list))
        candidates = {}
        for release in releases:
            match = re.fullmatch(r"voice-preview-([1-9][0-9]{0,9})", release["tag_name"])
            if not match or release["draft"] is not False or release["prerelease"] is not True:
                continue
            number = int(match[1])
            require(number not in candidates and release.get("published_at"))
            candidates[number] = release
        require(candidates, "No published Sill Voice preview found on GitHub.")
        number = max(candidates)
        release = candidates[number]
        assets = [item for item in release["assets"] if item["name"] == ASSET]
        require(len(assets) == 1)
        asset = assets[0]
        require(asset["state"] == "uploaded" and asset["browser_download_url"] == _url(number)
                and asset["digest"].startswith("sha256:"))
        return _record(number, release["target_commitish"], asset["digest"][7:], asset["size"])
    except (TypeError, ValueError, KeyError, AttributeError):
        raise SystemExit(UNVERIFIED)


def _verify(number, commit, digest):
    """Match the lightweight tag to its original push and the digest in the job name.

    The release job's name comes from the Apple builder output, before any publishing.
    Never derive proof from text in release notes, filenames or a second release asset.
    """
    tag = f"tags/voice-preview-{number}"
    ref = _api("git/ref/" + tag)
    require(ref["ref"] == "refs/" + tag and ref["object"]["type"] == "commit"
            and ref["object"]["sha"] == commit)
    actions = _api("actions/runs?event=push&branch=skydive-voice&head_sha=" + commit)
    matches = [run for run in actions["workflow_runs"]
               if run["path"] == WORKFLOW and run["run_number"] == number
               and run["repository"]["id"] == REPO_ID and run["head_repository"]["id"] == REPO_ID
               and run["event"] == "push" and run["head_branch"] == "skydive-voice"
               and run["head_sha"] == commit and run["status"] == "completed"
               and run["conclusion"] == "success"]
    require(len(matches) == 1)
    run = matches[0]
    require(type(run["id"]) is int and run["id"] > 0)
    jobs = _api(f"actions/runs/{run['id']}/jobs")["jobs"]
    names = [job["name"] for job in jobs if job["run_id"] == run["id"]
             and job["head_sha"] == commit and job["run_attempt"] == run["run_attempt"]
             and job["status"] == "completed" and job["conclusion"] == "success"]
    require(names.count("Publish Sill Voice " + digest) == 1)


def _extract(path, stage, commit):
    root = stage / "Sill-Voice"
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        require(0 < len(entries) <= 4096 and sum(e.file_size for e in entries) <= MAX_EXPANDED,
                BAD_ARCHIVE)
        seen = set()
        for item in entries:
            name = item.orig_filename
            parts = name.removesuffix("/").split("/")
            mode = item.external_attr >> 16
            require(name == item.filename and len(name) <= 1024
                    and all(p not in (".", "..") and re.fullmatch(r"[a-zA-Z0-9_.@~ +()-]{1,255}", p)
                            for p in parts)
                    and parts[0] in ("Sill-Voice", "__MACOSX")
                    and not item.flag_bits & 1 and item.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                    and (stat.S_ISDIR(mode) if item.is_dir() else stat.S_ISREG(mode)), BAD_ARCHIVE)
            key = tuple(p.lower() for p in parts)
            require(key not in seen, BAD_ARCHIVE)
            seen.add(key)
            if parts[0] == "__MACOSX":
                continue  # ditto resource forks are metadata, never executable inputs
            output = stage.joinpath(*parts)
            if item.is_dir():
                output.mkdir(parents=True, exist_ok=True)
                continue
            output.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(item) as source, output.open("xb") as target:
                shutil.copyfileobj(source, target, length=1024 * 1024)
                require(target.tell() == item.file_size, BAD_ARCHIVE)
            output.chmod(0o755 if mode & 0o111 else 0o644)
    require((root / "COMMIT").read_bytes() == (commit + "\n").encode("ascii")
            and (root / "Sill Voice.app/Contents/MacOS/SillVoice").is_file()
            and (root / "Sill.xcarchive/Products/Applications/Sill.app/Sill").is_file(), BAD_ARCHIVE)
    return root


def download(release, dest):
    """Verify the exact candidate, download and unpack inside an empty private directory."""
    try:
        record = _record(**release)
        dest = Path(dest)
        dest.mkdir(mode=0o700, exist_ok=True)
        require(not dest.is_symlink() and dest.stat().st_uid == os.getuid()
                and not dest.stat().st_mode & 0o077 and not any(dest.iterdir()),
                "Use an empty private folder for the update.")
        _verify(record["number"], record["commit"], record["digest"])
        with tempfile.TemporaryDirectory(dir=dest) as folder:
            stage = Path(folder)
            path = stage / ASSET
            _get(_url(record["number"]), path, record["size"], asset=True)
            require(path.stat().st_size == record["size"])
            sha = hashlib.sha256()
            with path.open("rb") as source:
                for block in iter(lambda: source.read(1024 * 1024), b""):
                    sha.update(block)
            require(sha.hexdigest() == record["digest"])
            root = _extract(path, stage, record["commit"])
            return root.rename(dest / root.name)
    except (TypeError, ValueError, KeyError, AttributeError, RuntimeError, EOFError,
            OSError, zlib.error, zipfile.BadZipFile):
        raise SystemExit("Could not verify or unpack this Sill Voice preview. Nothing signed.")
