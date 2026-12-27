"""No Apple credentials, applications, network calls or live window manager needed."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

spec = importlib.util.spec_from_file_location("spaceman", Path(__file__).resolve().parents[2] / "Scripts/spaceman_update.py")
sp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sp)
host = sp.host
sign = sp.sign
feed = sp.feed
MAC = sign.Identity("A" * 40, "Apple Development: Test", "A123456789")
SHA = "d" * 40
UPSTREAM = "e" * 40
PREFIX = "Spaceman-Voice/Spaceman.app/Contents/"


def bundle(build=None, **changes):
    info = dict(CFBundleIdentifier="anomaly.spaceman", CFBundleExecutable="spaceman-agent",
                SillVoiceDisplayExclusion="1")
    if build:
        info.update(SillVoiceBuild=str(build), SillVoiceUpstream=UPSTREAM)
    info.update(changes)
    values = {file: b"test" for file in sp.FILES}
    values["Info.plist"] = plistlib.dumps(info)
    return values


def exchange(left, right):
    temp = right.with_name("swap")
    left.rename(temp)
    right.rename(left)
    temp.rename(right)


class Handshake(unittest.TestCase):
    def test_quit_confirmation_or_cancel(self):
        for message in [b"install\n", b"cancel\n", b"", b"install", b"unexpected\n"]:
            read, write = os.pipe()
            out = io.StringIO()
            with os.fdopen(write, "wb") as sender:
                sender.write(message)
            with os.fdopen(read) as pipe, patch.object(sys, "stdin", pipe), patch.object(host, "channel", out):
                self.assertEqual(sp.proceed(), message == b"install\n")
                self.assertEqual(json.loads(out.getvalue())["event"], "ready")


class Tests(unittest.TestCase):
    def setUp(self):
        ctx = contextlib.ExitStack()
        self.addCleanup(ctx.close)
        self.home = Path(ctx.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.app = self.home / "Applications" / sp.APP
        self.install()
        ctx.enter_context(patch.object(Path, "home", return_value=self.home))
        self.output = io.StringIO()
        self.receipt = ctx.enter_context(patch.object(host, "receipt", return_value={"distribution": "d"}))
        self.identity = ctx.enter_context(patch.object(host, "identity", return_value=(MAC, None)))
        self.proceed = ctx.enter_context(patch.object(sp, "proceed", return_value=True))
        self.run = ctx.enter_context(patch.object(sign, "run"))
        self.verify = ctx.enter_context(patch.object(sign, "verify"))
        self.swap = ctx.enter_context(patch.object(host, "swap", side_effect=exchange))
        ctx.enter_context(patch.object(host, "channel", self.output))
        self.get = ctx.enter_context(patch.object(feed, "_get", side_effect=self.download))
        self.api = ctx.enter_context(patch.object(feed, "_api", side_effect=lambda path: self.answers[path]))
        self.asset = dict(name=sp.ASSET, state="uploaded",
                          browser_download_url=feed.RELEASES + "spaceman-voice-5/" + sp.ASSET)
        self.release = dict(tag_name="spaceman-voice-5", draft=False, prerelease=True,
                            published_at="today", target_commitish=SHA, body="Test\nBuild run: 123\r\n",
                            assets=[self.asset])
        self.ref = dict(ref="refs/tags/spaceman-voice-5", object=dict(type="commit", sha=SHA))
        self.workflow = dict(id=123, path=sp.WORKFLOW, event="schedule", head_branch="main", head_sha=SHA,
                             run_number=5, run_attempt=2, status="completed", conclusion="success",
                             repository=dict(id=feed.REPO_ID), head_repository=dict(id=feed.REPO_ID))
        self.job = dict(run_id=123, head_sha=SHA, run_attempt=2, status="completed", conclusion="success")
        self.answers = {
            "releases?per_page=100": [self.release, {"tag_name": "voice-preview-10"}],
            "git/ref/tags/spaceman-voice-5": self.ref,
            "actions/runs/123": self.workflow,
            "actions/runs/123/jobs": dict(jobs=[self.job]),
        }
        self.package()

    def install(self, build=None, **changes):
        for file, data in bundle(build, **changes).items():
            p = self.app / "Contents" / file
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)

    def package(self, files=None, extra=None, upstream=UPSTREAM):
        stream = io.BytesIO()
        with zipfile.ZipFile(stream, "w") as z:
            def add(name, data, mode):
                entry = zipfile.ZipInfo(name)
                entry.external_attr = mode << 16
                z.writestr(entry, data)
            add("Spaceman-Voice/UPSTREAM", (upstream + "\n").encode(), 0o100644)
            add("Spaceman-Voice/Sign-Spaceman.command", b"exit 1", 0o100755)
            for file, data in (files or bundle(5)).items():
                add(PREFIX + file, data, 0o100755 if file in sp.EXECUTABLES else 0o100644)
            if extra:
                add(extra[0], b"test", extra[1])
        self.data = stream.getvalue()
        sha = hashlib.sha256(self.data).hexdigest()
        self.asset.update(size=len(self.data), digest="sha256:" + sha)
        self.job["name"] = "Publish Spaceman Voice " + sha

    def download(self, url, path, size, asset):
        self.assertEqual(url, self.asset["browser_download_url"])
        self.assertTrue(asset)
        self.assertEqual(size, self.asset["size"])
        path.write_bytes(self.data)

    def event(self):
        return json.loads(self.output.getvalue().splitlines()[-1])["event"]

    def test_full_update_scheduled_push_and_manual(self):
        for event in ["schedule", "push", "workflow_dispatch"]:
            self.workflow["event"] = event
            self.install()
            self.run.reset_mock()
            sp.update(self.app)
            self.assertEqual(self.event(), "installed")
            self.assertEqual(sp.metadata(self.app), (5, UPSTREAM))
            self.assertFalse((self.app / "Sign-Spaceman.command").exists())
            self.identity.assert_called_with({"distribution": None})
            calls = [c.args for c in self.run.call_args_list if c.args[:2] == ("codesign", "--force")]
            self.assertEqual([c[-1].name for c in calls], ["spaceman", "spaceman-agent", sp.APP])
            self.assertTrue(all(c[-2] == MAC.fingerprint and "runtime" in c for c in calls))
            self.verify.assert_called_with(self.app, MAC.team, MAC, unittest.mock.ANY)

    def test_older_and_equal_build_never_quit_or_sign(self):
        for n in [5, 7]:
            self.install(n)
            sp.update(self.app)
            self.assertEqual(self.event(), "current")
        self.identity.assert_not_called()
        self.proceed.assert_not_called()
        self.get.assert_not_called()

    def test_reject_foreign_or_unmarked_target(self):
        for key, value in [("CFBundleIdentifier", "foo"), ("CFBundleExecutable", "fake"),
                           ("SillVoiceDisplayExclusion", 1), ("SillVoiceDisplayExclusion", "0")]:
            self.install(**{key: value})
            with self.assertRaises(SystemExit):
                sp.update(self.app)
        self.install()
        for wrong in [self.home / sp.APP, self.app.with_name("Spaceman.app"), Path(sp.APP)]:
            with self.assertRaises(SystemExit):
                sp.update(wrong)
        other = self.home / "copy"
        self.app.rename(other)
        self.app.symlink_to(other)
        with self.assertRaises(SystemExit):
            sp.update(self.app)
        self.app.unlink()
        other.rename(self.app)
        plist = self.app / "Contents/Info.plist"
        plist.rename(other)
        plist.symlink_to(other)
        with self.assertRaises(SystemExit):
            sp.update(self.app)
        self.get.assert_not_called()
        self.run.assert_not_called()

    def test_reject_bad_provenance_before_download(self):
        for obj, key, bad in [
                (self.ref["object"], "type", "tag"), (self.ref["object"], "sha", UPSTREAM),
                (self.workflow, "head_branch", "dev"), (self.workflow, "event", "pull_request"),
                (self.workflow, "path", "another.yml"), (self.workflow, "id", 456),
                (self.workflow, "run_number", 6), (self.workflow, "conclusion", "failure"),
                (self.workflow, "head_repository", dict(id=12)), (self.workflow, "repository", dict(id=13)),
                (self.job, "name", "Publish Spaceman Voice " + "1" * 64),
                (self.job, "head_sha", UPSTREAM), (self.job, "run_id", 999),
                (self.job, "run_attempt", 1), (self.job, "conclusion", "failure"),
                (self.release, "body", "Build run: 123\nBuild run: 456"),
                (self.release, "prerelease", False), (self.release, "draft", True),
                (self.asset, "size", feed.MAX_DOWNLOAD + 1), (self.asset, "browser_download_url", "file:///bad"),
                (self.asset, "digest", "sha256:" + "0" * 64)]:
            with self.subTest(key=key, value=bad), patch.dict(obj, {key: bad}), self.assertRaises(SystemExit):
                sp.update(self.app)
        self.get.assert_not_called()
        self.proceed.assert_not_called()

    def test_highest_published_independent_run_wins(self):
        self.answers["releases?per_page=100"].extend([
            dict(self.release, tag_name="spaceman-voice-4"),
            dict(self.release, tag_name="spaceman-voice-999", draft=True),
            dict(self.release, tag_name="voice-preview-11"),
        ])
        self.assertEqual(sp.latest()["number"], 5)

    def test_tamper_after_publication(self):
        self.data = self.data[:-1] + b"x"
        with self.assertRaises(SystemExit):
            sp.update(self.app)
        self.proceed.assert_not_called()
        self.swap.assert_not_called()

    def test_zip_rejects_nonfiles_traversal_duplicates_and_unrecognized_code(self):
        for extra in [(PREFIX + "MacOS/new", 0o100755), (PREFIX + "Resources/side", 0o100644),
                      (PREFIX + "info.plist", 0o100644), ("Spaceman-Voice/link", stat.S_IFLNK | 0o777),
                      ("Spaceman-Voice/../test", 0o100644), ("/tmp/S", 0o100644)]:
            self.package(extra=extra)
            with self.subTest(extra=extra), self.assertRaises(SystemExit):
                sp.update(self.app)
        self.proceed.assert_not_called()
        self.swap.assert_not_called()

    def test_zip_rejects_missing_binary_unmarked_and_wrong_build(self):
        incomplete = bundle(5)
        del incomplete["MacOS/spaceman"]
        for files in [incomplete, bundle(4), bundle(6), bundle(5, SillVoiceDisplayExclusion="0"),
                      bundle(5, SillVoiceUpstream=SHA), bundle(5, CFBundleIdentifier="another")]:
            self.package(files=files)
            with self.assertRaises(SystemExit):
                sp.update(self.app)
        self.proceed.assert_not_called()
        self.swap.assert_not_called()

    def test_signer_mismatch_never_quits_or_replaces(self):
        self.verify.side_effect = SystemExit("Signer mismatch.")
        with self.assertRaises(SystemExit):
            sp.update(self.app)
        self.proceed.assert_not_called()
        self.get.assert_not_called()
        self.swap.assert_not_called()

    def test_cancel_and_moved_target(self):
        self.proceed.return_value = False
        sp.update(self.app)
        self.assertEqual(self.event(), "rolledBack")
        def changed():
            self.install(6)
            return True
        self.proceed.side_effect = changed
        with self.assertRaises(SystemExit):
            sp.update(self.app)
        self.swap.assert_not_called()

    def test_rejected_install_rolls_back_and_reverifies(self):
        def fault(left, right):
            exchange(left, right)
            if self.swap.call_count == 1:
                self.install(99)
        self.swap.side_effect = fault
        sp.update(self.app)
        self.assertEqual(self.swap.call_count, 2)
        self.assertEqual(self.event(), "rolledBack")
        self.assertEqual(sp.metadata(self.app), (0, None))
        self.assertEqual(list(self.app.parent.iterdir()), [self.app])

    def test_rollback_failure_retains_original(self):
        def fault(left, right):
            if self.swap.call_count > 1:
                raise OSError("busy")
            exchange(left, right)
            self.install(99)
        self.swap.side_effect = fault
        with self.assertRaisesRegex(SystemExit, "Rollback failed"):
            sp.update(self.app)
        recovery = next(self.app.parent.glob(".SpacemanVoice-*/Spaceman Voice.app"))
        self.assertEqual(sp.metadata(recovery), (0, None))


def live():
    # Exercise the real API and archive in read-only mode, without signing,
    # touching a user's install or running anything from the archive.
    if sys.platform == "linux":
        run = subprocess.run
        def proxied(command, **kwargs):
            if command[0] == "/usr/bin/curl":
                kwargs["env"].update({k: v for k, v in os.environ.items() if k.lower() in (
                    "https_proxy", "http_proxy", "all_proxy", "no_proxy", "ssl_cert_file", "curl_ca_bundle")})
            return run(command, **kwargs)
        subprocess.run = proxied
    record = sp.latest()
    with tempfile.TemporaryDirectory() as directory:
        app = sp.download(record, Path(directory))
        if sys.platform == "darwin":
            sign.run("codesign", "--verify", "--deep", "--strict", app)
        print("Verified Spaceman Voice build, upstream and digest", *sp.metadata(app), record["digest"])


if __name__ == "__main__":
    if sys.argv[1:] == ["--live"]:
        live()
    else:
        unittest.main()
