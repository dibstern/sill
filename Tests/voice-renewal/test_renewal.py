"""Renewal policy and a simulated local export, without editing live Apple state."""
from contextlib import nullcontext, redirect_stdout
import datetime as dt
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

path = Path(__file__).resolve().parents[2] / "Scripts/voice-renewal.py"
spec = importlib.util.spec_from_file_location("renewal", path)
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)
TEAM = "ABCD123456"
PHONE = "00008120-000041B623F0001E"
BUILD = "2370"
CLOCK = dt.datetime(2027, 1, 1, 10, 0, 0)


def deadline(days):
    return CLOCK + dt.timedelta(days=days)


class Renewal(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.private = self.root / "Sill Voice/Renewal"
        self.active = self.private / "Active"
        self.active.mkdir(parents=True)
        self.patch(r, "BASE", self.private)
        self.patch(r, "ACTIVE", self.active)
        self.patch(r, "BACKUP", self.private / "backup")
        self.patch(r, "PLIST", self.root / "agents" / "voice.plist")
        self.patch(r, "now", return_value=CLOCK)
        self.patch(r.sys.stdout, "isatty", return_value=False)
        self.proc = self.patch(r.subprocess, "run")
        self.proc.return_value.returncode = 1
        self.patch(r.cache, "refresh_cache", side_effect=lambda *args: nullcontext())
        self.export = self.patch(r.sign, "export", side_effect=self.fake_export)
        self.verify = self.patch(r.sign, "verify_ipa", side_effect=self.fake_verify)
        self.call = self.patch(r.sign, "run", side_effect=self.command)
        self.install = self.patch(r.device, "reinstall", return_value="offline")
        self.new_expiry = deadline(300)
        self.archive = self.active / "Archive.zip"
        self.archive.write_bytes(b"archive")
        self.current = {"expires": deadline(25).isoformat(), "ipa": "e" * 64, "profile": "c" * 64}
        self.state = {"team": TEAM, "udid": PHONE, "build": BUILD,
                      "archive": r.digest(self.archive), "installed": self.current}
        r.save(self.state)

    def patch(self, obj, name, *args, **kwargs):
        p = patch.object(obj, name, *args, **kwargs)
        self.addCleanup(p.stop)
        return p.start()

    def command(self, *args):
        if args[0:3] == ("ditto", "-x", "-k"):
            self.phone(args[-1] / "Sill.xcarchive/Products/Applications/Sill.app")
        elif args[:3] == ("ditto", "-c", "-k"):
            args[-1].write_bytes(b"archive")

    def phone(self, app):
        app.mkdir(parents=True, exist_ok=True)
        (app / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": r.sign.IOS, "CFBundleVersion": BUILD}))
        (app / "embedded.mobileprovision").write_bytes(b"new profile")
        return app

    def fake_export(self, out, scratch, team, identity, udid, archive):
        self.assertEqual((team, identity, udid), (TEAM, None, PHONE))
        self.assertEqual(archive, scratch / "Sill.xcarchive")
        ipa = out / "iPhone/Sill-Voice.ipa"
        ipa.parent.mkdir()
        ipa.write_bytes(b"signed")
        return self.fake_verify(ipa, scratch, team, identity, udid)

    def fake_verify(self, ipa, scratch, team, identity, udid):
        (scratch / "profile.plist").write_bytes(plistlib.dumps({"ExpirationDate": self.new_expiry}))
        return self.phone(scratch / "Payload/Sill.app")

    def prepare_update(self):
        self.active.chmod(0o700)
        self.private.chmod(0o700)
        self.archive_source = self.root / "Sill.xcarchive"
        self.update_ipa = self.root / "Sill-Voice.ipa"
        self.update_ipa.write_bytes(b"new app")
        self.new_build = "2381"
        self.write_build(self.archive_source / "Products/Applications/Sill.app", self.new_build)
        r.PLIST.parent.mkdir(parents=True)
        r.PLIST.write_bytes(plistlib.dumps(r.agent()))
        self.phones = self.patch(r.device, "phones", return_value={PHONE: ("iPhone", "ABC")})
        self.query = self.patch(r.device, "device_info", return_value={
            "apps": [{"bundleIdentifier": r.sign.IOS, "bundleVersion": self.new_build}]})

        def verify(ipa, scratch, team, identity, udid):
            self.assertEqual((team, identity, udid), (TEAM, None, PHONE))
            app = self.fake_verify(ipa, scratch, team, identity, udid)
            if ipa.read_bytes() == self.update_ipa.read_bytes():
                self.write_build(app, self.new_build)
            return app
        self.verify.side_effect = verify

    def write_build(self, app, build):
        app.mkdir(parents=True, exist_ok=True)
        (app / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": r.sign.IOS, "CFBundleVersion": build}))

    def queue(self):
        self.prepare_update()
        self.assertTrue(r.queue_upgrade(TEAM, PHONE, self.archive_source, self.update_ipa))
        state = json.loads((self.active / "state.json").read_bytes())
        self.assertEqual(state["installed"], self.current)
        self.assertEqual(state["build"], BUILD)
        self.assertTrue(self.archive.exists())
        self.assertEqual(state["upgrade"]["build"], self.new_build)
        return state

    def test_upgrade_matching_device_and_schedule_only(self):
        self.prepare_update()
        self.assertFalse(r.queue_upgrade("1234ABCDEF", PHONE, self.archive_source, self.update_ipa))
        self.assertFalse(r.queue_upgrade(TEAM, PHONE[:-1]+"0", self.archive_source, self.update_ipa))
        self.write_build(self.archive_source / "Products/Applications/Sill.app", BUILD)
        self.assertFalse(r.queue_upgrade(TEAM, PHONE, self.archive_source, self.update_ipa))
        r.PLIST.unlink()
        self.assertFalse(r.queue_upgrade(TEAM, PHONE, self.archive_source, self.update_ipa))
        self.verify.assert_not_called()
        self.assertEqual(json.loads((self.active / "state.json").read_bytes()), self.state)

    def test_upgrade_reachable_only_after_new_build_seen(self):
        state = self.queue()
        self.query.return_value["apps"][0]["bundleVersion"] = BUILD
        r.check(state, "scheduled")
        self.assertEqual(state["build"], BUILD)
        self.assertIn("ready", state)
        self.install.assert_called_once()
        self.query.return_value["apps"][0]["bundleVersion"] = self.new_build
        r.check(state, "scheduled")
        self.assertEqual(state["build"], self.new_build)
        self.assertNotIn("ready", state)
        self.assertNotIn("upgrade", state)
        self.assertTrue(r.archive_path(state).exists())
        self.assertFalse(self.archive.exists())
        self.assertEqual(json.loads((self.active / "state.json").read_bytes()), state)
        self.install.assert_called_once()

    def test_upgrade_never_replace_other_build(self):
        state = self.queue()
        self.query.return_value["apps"][0]["bundleVersion"] = "9999"
        r.check(state, "scheduled")
        self.install.assert_not_called()
        self.export.assert_not_called()
        self.assertEqual(state["build"], BUILD)
        with self.assertRaises(SystemExit):
            r.share(state)

    def test_upgrade_confirm_away(self):
        state = self.queue()
        self.phones.return_value = {}
        with patch("builtins.input", side_effect=["", BUILD, self.new_build]):
            r.confirm(state)
            r.confirm(state)
            self.assertEqual(state["build"], BUILD)
            r.confirm(state)
            self.assertEqual(state["build"], self.new_build)
            self.assertNotIn("upgrade", state)
        self.install.assert_not_called()

    def test_upgrade_file_changed(self):
        state = self.queue()
        r.ipa_path(self.active, state["upgrade"]["installed"]).write_bytes(b"changed")
        with self.assertRaises(SystemExit):
            r.check(state, "scheduled")
        self.assertEqual(json.loads((self.active / "state.json").read_bytes())["build"], BUILD)
        self.assertTrue(self.archive.exists())

    def test_outside_window(self):
        self.current["expires"] = deadline(31).isoformat()
        r.check(self.state, "scheduled")
        self.export.assert_not_called()
        self.install.assert_not_called()

    def test_equal_or_earlier_expiry_is_not_a_renewal(self):
        for days in (25, 10, -1):
            self.new_expiry = deadline(days)
            r.check(self.state, "renew")
            self.assertNotIn("ready", self.state)
            self.assertEqual(self.state["installed"], self.current)
        self.install.assert_not_called()
        r.check(self.state, "scheduled")
        self.assertEqual(self.export.call_count, 3)

    def test_offline_then_retry_identical_package(self):
        r.check(self.state, "scheduled")
        self.assertEqual(self.state["installed"], self.current)
        ready = self.state["ready"]
        state = json.loads((self.active / "state.json").read_bytes())
        self.install.return_value = "installed"
        r.check(state, "scheduled")
        self.export.assert_called_once()
        self.assertEqual(self.install.call_count, 2)
        self.assertEqual(self.install.call_args.args[::2], (PHONE, BUILD))
        self.assertNotIn("ready", state)
        self.assertEqual(state["installed"], ready)
        self.assertEqual(r.expires(ready), self.new_expiry)

    def test_no_receipt_retains_pending(self):
        for result in ("different-build", "unverified", "failed"):
            self.install.return_value = result
            r.check(self.state, "check")
            self.assertIn("ready", self.state)
            self.assertEqual(self.state["installed"], self.current)

    def test_reject_changed_archive(self):
        self.archive.write_bytes(b"modified")
        with self.assertRaises(SystemExit):
            r.check(self.state, "renew")
        self.export.assert_not_called()
        self.install.assert_not_called()

    def test_reject_changed_ipa(self):
        r.check(self.state, "renew")
        r.ipa_path(self.active, self.state["ready"]).write_bytes(b"modified")
        with self.assertRaises(SystemExit):
            r.check(self.state, "check")
        self.install.assert_called_once()

    def test_apple_export_failed(self):
        self.export.side_effect = subprocess.CalledProcessError(1, "xcodebuild")
        with self.assertRaises(subprocess.CalledProcessError):
            r.check(self.state, "scheduled")
        self.assertEqual(self.state["installed"], self.current)
        self.assertNotIn("ready", self.state)
        self.install.assert_not_called()
        r.check(self.state, "scheduled")
        self.export.assert_called_once()

    def test_share_is_not_delivery(self):
        r.check(self.state, "check")
        with self.assertRaises(SystemExit):
            r.confirm(self.state)
        with patch("builtins.input", side_effect=["y", "n", "yes"]):
            r.share(self.state)
            self.assertEqual(self.call.call_args.args[3], self.active / "voice-share.py")
            r.confirm(self.state)
            self.assertEqual(self.state["installed"], self.current)
            r.confirm(self.state)
            self.assertEqual(r.expires(self.state["installed"]), self.new_expiry)

    def test_setup_launch_control_and_disable(self):
        selection = self.root / "selected.json"
        selection.write_text(json.dumps({"team": TEAM, "udid": PHONE}))
        archive = self.root / "Sill.xcarchive"
        self.phone(archive / "Products/Applications/Sill.app")
        self.patch(r.sign, "ARCHIVE", archive)
        package = self.root / "Sill-Voice.ipa"
        package.write_bytes(b"signed")
        source = self.root / "Download"
        source.mkdir()
        self.patch(r, "HERE", source)
        for name in r.FILES:
            (source / name).write_text("offline test")
        with patch("builtins.input", return_value="y"):
            r.enroll(selection, package)
        spec = plistlib.loads(r.PLIST.read_bytes())
        self.assertEqual(spec["ProgramArguments"][3], str(self.active / "voice-renewal.py"))
        self.assertEqual(spec["ProgramArguments"][-1], "scheduled")
        self.assertNotIn(PHONE, str(spec))
        self.assertNotIn("share", str(spec))
        self.assertEqual(json.loads((self.active / "state.json").read_bytes())["udid"], PHONE)
        self.assertTrue((self.active / "Archive.zip").exists())
        self.assertTrue((self.active / "Voice57.png").exists())
        self.assertTrue((self.active / "voice_cache.py").exists())
        self.proc.return_value.returncode = 0
        r.stop()
        self.assertFalse(r.PLIST.exists())
        self.call.assert_called_with("launchctl", "bootout", r.DOMAIN + "/" + r.LABEL)


if __name__ == "__main__":
    with redirect_stdout(io.StringIO()):
        unittest.main()
