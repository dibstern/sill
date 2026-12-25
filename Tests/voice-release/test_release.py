"""Exercise GitHub policy, transfer and the production extractor with no network."""
import hashlib
import importlib.util
from io import BytesIO
import json
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile


source = Path(__file__).resolve().parents[2] / "Scripts/voice_release.py"
spec = importlib.util.spec_from_file_location("voice_release", source)
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
COMMIT = "a" * 40
MAC = "Sill-Voice/Sill Voice.app/Contents/MacOS/SillVoice"
PHONE = "Sill-Voice/Sill.xcarchive/Products/Applications/Sill.app/Sill"
PAGE = "https://github.com/dibstern/sill/releases/download/voice-preview-10/Sill-Voice-Apple.zip"


def sample(extra=None, mode=stat.S_IFREG | 0o644, commit=COMMIT):
    stream = BytesIO()
    with zipfile.ZipFile(stream, "w") as archive:
        def add(name, data, bits):
            info = zipfile.ZipInfo(name)
            info.external_attr = bits << 16
            archive.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED)
        add("Sill-Voice/", b"", stat.S_IFDIR | 0o755)
        add("Sill-Voice/COMMIT", (commit + "\n").encode(), stat.S_IFREG | 0o644)
        add(MAC, b"mac", stat.S_IFREG | 0o755)
        add(PHONE, b"ios", stat.S_IFREG | 0o755)
        add("Sill-Voice/AppIcon76x76@2x~ipad.png", b"png", stat.S_IFREG | 0o644)
        add("__MACOSX/._Products", b"ignored", stat.S_IFREG | 0o644)
        if extra is not None:
            add(extra, b"payload", mode)
    return stream.getvalue()


class Releases(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.dest = Path(folder.name)
        self.zip = sample()
        self.digest = hashlib.sha256(self.zip).hexdigest()
        self.asset = dict(name="Sill-Voice-Apple.zip", state="uploaded", browser_download_url=PAGE,
                          size=len(self.zip), digest="sha256:" + self.digest)
        self.release = dict(tag_name="voice-preview-10", published_at="2026-12-25T00:00:00Z",
                            draft=False, prerelease=True, target_commitish=COMMIT, assets=[self.asset])
        self.ref = dict(ref="refs/tags/voice-preview-10", object=dict(type="commit", sha=COMMIT))
        self.run = dict(path=".github/workflows/skydive.yml", run_number=10, run_attempt=1, id=123,
                        repository={"id": 1508477489}, head_repository={"id": 1508477489},
                        head_sha=COMMIT, head_branch="skydive-voice", event="push",
                        status="completed", conclusion="success")
        self.job = dict(name="Publish Sill Voice " + self.digest, head_sha=COMMIT, run_id=123,
                        run_attempt=1, status="completed", conclusion="success")
        self.api = {
            "releases?per_page=100": [dict(self.release, tag_name="voice-preview-9"), self.release,
                                      dict(self.release, tag_name="v15", prerelease=False),
                                      dict(self.release, tag_name="voice-preview-11", draft=True)],
            "git/ref/tags/voice-preview-10": self.ref,
            "actions/runs?event=push&branch=skydive-voice&head_sha=" + COMMIT: {"workflow_runs": [self.run]},
            "actions/runs/123/jobs": {"jobs": [self.job]},
        }
        self.patcher = patch.object(r, "_get", side_effect=self.transfer)
        self.get = self.patcher.start()
        self.addCleanup(self.patcher.stop)
        self.candidate = dict(number=10, commit=COMMIT, digest=self.digest, size=len(self.zip))

    def transfer(self, url, output, limit, asset=False):
        if asset:
            self.assertEqual(url, PAGE)
            self.assertEqual(limit, len(self.zip))
            output.write_bytes(self.zip)
        else:
            prefix = "https://api.github.com/repos/dibstern/sill/"
            self.assertTrue(url.startswith(prefix))
            output.write_text(json.dumps(self.api[url[len(prefix):]]))

    def test_verified_candidate_and_extraction(self):
        candidate = r.latest()
        self.assertEqual(candidate, self.candidate)
        self.assertEqual(self.get.call_count, 1)
        path = r.download(candidate, self.dest)
        self.assertEqual(path, self.dest / "Sill-Voice")
        self.assertEqual(list(self.dest.iterdir()), [path])
        for name in (MAC, PHONE):
            self.assertTrue((self.dest / name).stat().st_mode & 0o100)
        self.assertEqual((path / "COMMIT").read_text().strip(), COMMIT)

    def test_invalid_candidate_never_falls_back(self):
        for entry, field, value in [
            (self.release, "assets", [self.asset, self.asset]), (self.release, "target_commitish", "main"),
            (self.asset, "state", "open"), (self.asset, "name", "other.zip"),
            (self.asset, "size", r.MAX_DOWNLOAD + 1), (self.asset, "size", True),
            (self.asset, "digest", self.digest), (self.asset, "digest", "sha256:bad"),
            (self.asset, "browser_download_url", PAGE.replace("dibstern", "other")),
        ]:
            with self.subTest(field=field), patch.dict(entry, {field: value}), self.assertRaises(SystemExit):
                r.latest()

    def test_tag_ownership_source_and_job_required_before_transfer(self):
        for entry, field, value in [
            (self.ref, "ref", "refs/tags/voice-preview-9"), (self.ref["object"], "type", "tag"),
            (self.ref["object"], "sha", "b" * 40),
            (self.run, "path", ".github/workflows/other.yml"), (self.run, "run_number", 11),
            (self.run, "head_branch", "main"), (self.run, "head_sha", "b" * 40),
            (self.run, "event", "pull_request"), (self.run, "head_repository", {"id": 1}),
            (self.run, "repository", {"id": 2}), (self.run, "status", "in_progress"),
            (self.run, "conclusion", "failure"), (self.run, "id", "123/../jobs"),
            (self.job, "name", "Publish Sill Voice " + "b" * 64), (self.job, "run_attempt", 2),
            (self.job, "run_id", 99), (self.job, "head_sha", "b" * 40), (self.job, "conclusion", "skipped"),
        ]:
            with self.subTest(field=field), patch.dict(entry, {field: value}):
                with self.assertRaises(SystemExit):
                    r.download(self.candidate, self.dest)
                self.assertFalse(any(call.kwargs.get("asset") for call in self.get.mock_calls))
                self.assertEqual(list(self.dest.iterdir()), [])

    def test_archive_tamper(self):
        self.zip = b"?" + self.zip[1:]
        with self.assertRaises(SystemExit), patch.object(r, "_extract") as extract:
            r.download(self.candidate, self.dest)
        extract.assert_not_called()
        self.assertEqual(list(self.dest.iterdir()), [])

    def test_bad_archive_no_partial_install(self):
        for archive in [b"Not a ZIP", sample(commit="b"*40), sample("Sill-Voice/../escape"),
                        sample("Sill-Voice/../../escape"), sample("/tmp/file"),
                        sample("Sill-Voice/Link", stat.S_IFLNK | 0o777),
                        sample("Sill-Voice/Pipe", stat.S_IFIFO | 0o600),
                        sample("Sill-Voice/a\\b"), sample("Sill-Voice/commit"),
                        sample("Sill-Voice/x//a"), sample("Unrelated/file")]:
            self.zip = archive
            digest = hashlib.sha256(archive).hexdigest()
            self.job["name"] = "Publish Sill Voice " + digest
            with self.assertRaises(SystemExit):
                r.download(dict(self.candidate, size=len(archive), digest=digest), self.dest)
            self.assertEqual(list(self.dest.iterdir()), [])
        with patch.object(r, "MAX_EXPANDED", 5), self.assertRaises(SystemExit):
            r.download(dict(self.candidate, size=len(self.zip), digest=digest), self.dest)

    def test_destination_private_empty_and_real(self):
        (self.dest / "file").touch()
        (self.dest / "alias").symlink_to(self.dest)
        (self.dest / "shared").mkdir()
        (self.dest / "shared").chmod(0o755)
        for dest in (self.dest, self.dest / "alias", self.dest / "shared"):
            with self.assertRaises(SystemExit):
                r.download(self.candidate, dest)
        self.get.assert_not_called()


class Network(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.output = Path(temp.name) / "out"

    def test_redirect_policy(self):
        valid = "https://release-assets.githubusercontent.com/example?sig=abcdef"
        for redirect in ["http://release-assets.githubusercontent.com/", "https://github.com.test/",
                         "https://release-assets.githubusercontent.com@evil.test/file",
                         "https://evil.test/", valid + "#x", valid + "\\"]:
            response = subprocess.CompletedProcess([], 0, ("302\n" + redirect).encode())
            with patch.object(r.subprocess, "run", return_value=response) as run, self.assertRaises(SystemExit):
                r._get(PAGE, self.output, 123, asset=True)
            self.assertEqual(run.call_count, 1)
        with patch.object(r.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 0, ("302\n" + valid).encode())), self.assertRaises(SystemExit):
            r._get(r.API + "releases", self.output, 123)

    def test_asset_redirect(self):
        valid = "https://release-assets.githubusercontent.com/example?sig=abcdef"

        def request(args, **kwargs):
            self.assertEqual(args[:2], ["/usr/bin/curl", "-q"])
            self.assertNotIn("--location", args)
            self.assertIn("=https", args)
            self.assertEqual(kwargs["env"], {"PATH": "/usr/bin:/bin"})
            if args[-1] == PAGE:
                return subprocess.CompletedProcess([], 0, ("302\n" + valid).encode())
            self.assertEqual(args[-1], valid)
            self.output.write_bytes(b"OK")
            return subprocess.CompletedProcess([], 0, b"200\n")

        with patch.object(r.subprocess, "run", side_effect=request):
            r._get(PAGE, self.output, 2, asset=True)
        self.assertEqual(self.output.read_bytes(), b"OK")


if __name__ == "__main__":
    unittest.main()
