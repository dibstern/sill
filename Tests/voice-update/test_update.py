"""Exercise the updater entirely in a temporary home, without Keychain, Apple, or the network."""
import contextlib
import datetime
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("update", Path(__file__).resolve().parents[2] / "Scripts/voice_update.py")
update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update)
sign = update.sign
repair = update.module("voice_repair")
repair.update, repair.sign = update, sign
TEAM = "A123456789"
PHONE = "00000000-1000000000000000"
OTHER = "00000000-2000000000000000"
MAC = sign.Identity("A" * 40, "Apple Development: Example", TEAM)
DIST = sign.Identity(hashlib.sha1(b"example").hexdigest().upper(), "Apple Distribution: Example", TEAM)
RUNNING = (8, 2371, "a" * 40)
NEXT = (9, 2372, "b" * 40)
RELEASE = dict(number=NEXT[0], commit=NEXT[2], digest="c" * 64, size=100)
LINK = "https://example.testing.ts.net:8746/" + "a" * 43 + "/manifest.plist"


def write(path, info):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(info))


def make_app(path, preview):
    number, build, commit = preview
    write(path / "Contents/Info.plist", dict(CFBundleVersion=str(build), CFBundleIdentifier=sign.MAC,
                                           CFBundleExecutable="SillVoice", SillCommit=commit))
    version = path / "Contents/Resources/PersonalUpdate/PREVIEW"
    version.parent.mkdir(parents=True, exist_ok=True)
    version.write_text(str(number))


def exchange(left, right):
    # Emulate the contents either side of an APFS exchange.
    temp = right.with_name("swapping")
    left.rename(temp)
    right.rename(left)
    temp.rename(right)


class PersonalUpdate(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        home = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        stack.enter_context(patch.object(Path, "home", return_value=home))
        self.output = io.StringIO()
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        base = home / "Personal Updates"
        stack.enter_context(patch.multiple(update, HOST=home / "Applications" / sign.APP, BASE=base,
                                           PENDING=base / "Prepared", channel=self.output))
        stack.enter_context(patch.object(sign, "PERSONAL", base))
        make_app(update.HOST, RUNNING)
        self.download = home / "verified"
        make_app(self.download / sign.APP, NEXT)
        (self.download / "COMMIT").write_text(NEXT[2] + "\n")
        self.phone_info = self.download / "Sill.xcarchive/Products/Applications/Sill.app/Info.plist"
        write(self.phone_info, dict(CFBundleIdentifier=sign.IOS, CFBundleVersion=str(NEXT[1])))
        self.ipa = update.PENDING / "iPhone/Sill-Voice.ipa"
        self.receipt = base / "signing.json"
        self.profile = dict(TeamIdentifier=[TEAM], ProvisionedDevices=[PHONE], DeveloperCertificates=[b"example"],
                            ApplicationIdentifierPrefix=[TEAM], ExpirationDate=datetime.datetime(2099, 1, 1),
                            Entitlements={"application-identifier": TEAM + "." + sign.IOS})
        self.latest = stack.enter_context(patch.object(update.feed, "latest", return_value=RELEASE.copy()))
        self.fetch = stack.enter_context(patch.object(update.feed, "download", return_value=self.download))
        self.sharing = stack.enter_context(patch.object(update.share, "share"))
        self.queue = stack.enter_context(patch.object(update.renew, "queue_upgrade", return_value=True))
        self.swap = stack.enter_context(patch.object(update, "swap", side_effect=exchange))
        stack.enter_context(patch.object(subprocess, "check_output", return_value=b""))
        self.identities = stack.enter_context(patch.object(sign, "identities", return_value=[DIST, MAC]))
        self.verify = stack.enter_context(patch.object(sign, "verify"))
        self.apple = stack.enter_context(patch.object(sign, "run", side_effect=self.apple_tool))
        stack.enter_context(patch.object(sign, "decode", return_value=self.profile))
        sign.remember(MAC, DIST, PHONE)

    def apple_tool(self, *args):
        if args[:2] == ("xcrun", "xcodebuild"):
            # The fake IPA stores only the exported app's Info.plist. Exercise the
            # real checks against the saved build, profile, team and device.
            destination = args[args.index("-exportPath") + 1]
            destination.mkdir()
            shutil.copyfile(self.phone_info, destination / "export.ipa")
        elif args[:3] == ("ditto", "-x", "-k"):
            app = args[4] / "Payload/Sill.app"
            app.mkdir(parents=True)
            shutil.copyfile(args[3], app / "Info.plist")
        elif args[0] == "ditto":
            shutil.copytree(args[1], args[2])
        else:
            self.assertEqual(args[0], "codesign")

    def events(self):
        return [json.loads(line) for line in self.output.getvalue().splitlines()]

    def test_remember_explicit_and_automatic_choices(self):
        self.assertEqual(update.receipt(), dict(team=TEAM, mac=MAC.fingerprint, distribution=DIST.fingerprint, udid=PHONE))
        self.assertEqual(update.identity(update.receipt()), (MAC, DIST))
        sign.remember(MAC, None, OTHER)
        self.assertEqual(update.receipt()["udid"], OTHER)
        self.assertEqual(update.identity(update.receipt()), (MAC, None))
        self.assertEqual(self.receipt.stat().st_mode & 0o077, 0)

    def test_receipt_must_be_private_and_well_formed(self):
        valid = update.receipt()
        for key, value in [("team", "bad"), ("mac", "invalid"), ("udid", "missing"),
                           ("distribution", "x" * 40), ("distribution", ""), ("distribution", False)]:
            self.receipt.write_text(json.dumps(dict(valid, **{key: value})))
            with self.subTest(key=key), self.assertRaises(SystemExit):
                update.receipt()
        self.receipt.write_text(json.dumps(valid))
        self.receipt.chmod(0o644)
        with self.assertRaises(SystemExit):
            update.receipt()
        self.receipt.chmod(0o600)
        other = self.receipt.with_suffix(".old")
        self.receipt.rename(other)
        self.receipt.symlink_to(other)
        with self.assertRaises(SystemExit):
            update.receipt()

    def test_missing_ambiguous_different_team_or_role_does_not_sign(self):
        for ids in ([MAC], [DIST], [MAC, MAC, DIST], [MAC._replace(team="B123456789"), DIST],
                    [MAC._replace(name=DIST.name), DIST], [MAC, DIST._replace(name=MAC.name)],
                    [MAC, DIST._replace(fingerprint="D" * 40)]):
            self.identities.return_value = ids
            with self.subTest(ids=ids), self.assertRaises(SystemExit):
                update.main("prepare")
        self.fetch.assert_not_called()
        self.apple.assert_not_called()

    def test_older_and_same_releases_never_download(self):
        for number in (7, 8):
            self.latest.return_value["number"] = number
            update.main("prepare")
            self.assertEqual(self.events()[-1]["event"], "current")
        self.fetch.assert_not_called()
        self.identities.assert_not_called()

    def test_reject_replay_or_inconsistent_versions(self):
        for preview in [(8, 2372, NEXT[2]), (9, 2370, NEXT[2]), (9, 2371, NEXT[2]), (9, 2372, RUNNING[2])]:
            number, build, commit = preview
            make_app(self.download / sign.APP, preview)
            (self.download / "COMMIT").write_text(commit)
            write(self.phone_info, dict(CFBundleIdentifier=sign.IOS, CFBundleVersion=str(build)))
            with self.subTest(preview=preview), self.assertRaises(SystemExit):
                update.validate(self.download, dict(RELEASE, number=number, commit=commit), RUNNING)
        make_app(self.download / sign.APP, NEXT)
        write(self.phone_info, dict(CFBundleIdentifier=sign.IOS, CFBundleVersion=str(NEXT[1])))
        with self.assertRaises(SystemExit):  # The COMMIT file still names the previous build.
            update.validate(self.download, RELEASE, RUNNING)

    def test_reject_wrong_bundles_or_build_before_signing(self):
        mac = self.download / sign.APP / "Contents/Info.plist"
        for path, key, value in [(mac, "CFBundleIdentifier", "com.example.other"),
                                 (mac, "CFBundleExecutable", "Sill"), (mac, "SillCommit", "f" * 40),
                                 (self.phone_info, "CFBundleIdentifier", "com.example.other"),
                                 (self.phone_info, "CFBundleVersion", "2373")]:
            original = sign.info(path)
            write(path, dict(original, **{key: value}))
            with self.subTest(key=key, path=path), self.assertRaises(SystemExit):
                update.main("prepare")
            write(path, original)
        self.apple.assert_not_called()
        self.assertFalse(update.PENDING.exists())

    def test_wrong_device_or_distribution_profile_stops_staging(self):
        for devices, certs in [([OTHER], [b"example"]), ([PHONE], [b"different"])]:
            self.profile.update(ProvisionedDevices=devices, DeveloperCertificates=certs)
            make_app(self.download / sign.APP, NEXT)
            with self.subTest(devices=devices), self.assertRaises(SystemExit):
                update.main("prepare")
            self.assertFalse(update.PENDING.exists())
        self.queue.assert_not_called()

    def test_untrusted_running_copy_blocks_normal_update_and_does_not_sign(self):
        self.verify.side_effect = SystemExit("Running Mac app has an ad hoc signature.")
        with self.assertRaisesRegex(SystemExit, "ad hoc"):
            update.main("prepare")
        self.assertEqual(self.verify.call_args.kwargs["stage"], "Running Mac app")
        self.fetch.assert_not_called()
        self.apple.assert_not_called()

    def test_repair_stages_both_without_touching_installed_or_raw_app(self):
        directory = update.BASE.parent / "extracted"
        raw = directory / sign.APP
        make_app(raw, NEXT)
        def verify(path, team, identity, scratch, **kwargs):
            if path == update.HOST:
                raise SystemExit("Installed Mac app has an ad hoc signature.")
        self.verify.side_effect = verify
        target = repair.restore(directory)
        self.assertTrue(target.parent.name.startswith("Personal-Repair-"))
        self.assertEqual(update.mac_info(target), NEXT)
        self.assertEqual(update.mac_info(raw), NEXT)
        self.assertEqual(update.mac_info(update.HOST), RUNNING)
        self.fetch.assert_called_once()
        signed = [c.args[-1] for c in self.apple.call_args_list if "--sign" in c.args]
        self.assertEqual(len(signed), 1)
        self.assertTrue(signed[0].is_relative_to(update.BASE))
        self.assertNotIn(signed[0], (raw, target, update.HOST))
        self.assertTrue(self.ipa.is_file())
        self.assertEqual(update.prepared(update.receipt(), NEXT)["number"], NEXT[0])
        with patch.object(update, "HOST", target):
            update.main("status")
            self.assertEqual(self.events()[-1]["event"], "available")
        self.swap.assert_not_called()
        self.sharing.assert_not_called()

    def test_repair_rejects_stale_preview_or_inconsistent_archive(self):
        directory = update.BASE.parent / "extracted"
        make_app(directory / sign.APP, RUNNING)
        with self.assertRaisesRegex(SystemExit, "latest published"):
            repair.restore(directory)
        self.fetch.assert_not_called()
        make_app(directory / sign.APP, (NEXT[0], NEXT[1] + 1, NEXT[2]))
        with self.assertRaisesRegex(SystemExit, "differs"):
            repair.restore(directory)
        self.apple.assert_not_called()
        self.assertFalse(update.PENDING.exists())

    def test_repair_rejects_changed_phone_and_fresh_signature_mismatch(self):
        directory = update.BASE.parent / "extracted"
        make_app(directory / sign.APP, NEXT)
        self.profile["ProvisionedDevices"] = [OTHER]
        with self.assertRaises(SystemExit):
            repair.restore(directory)
        self.assertFalse(update.PENDING.exists())
        make_app(self.download / sign.APP, NEXT)
        def wrong_signer(path, *args, **kwargs):
            if kwargs.get("stage") == "New Mac app":
                raise SystemExit("New Mac app has a different certificate.")
        self.verify.side_effect = wrong_signer
        with self.assertRaisesRegex(SystemExit, "different certificate"):
            repair.restore(directory)
        self.assertFalse(update.PENDING.exists())
        self.assertFalse(list(directory.glob("Personal-Repair-*")))
        self.queue.assert_not_called()

    def test_preparation_signed_outputs_and_interactive_offer(self):
        update.main("prepare")
        self.assertEqual(self.events()[-1]["event"], "prepared")
        self.assertEqual(update.mac_info(update.HOST), RUNNING)
        self.assertEqual(self.verify.call_args_list[0].args[:3], (update.HOST, TEAM, MAC))
        self.assertEqual(self.verify.call_args_list[-1].args[1:3], (TEAM, DIST))
        self.assertTrue(any(c.args[-3:-1] == ("--sign", MAC.fingerprint) for c in self.apple.call_args_list))
        self.queue.assert_called_once_with(TEAM, PHONE, self.download / "Sill.xcarchive", self.ipa)
        update.main("status")
        self.assertEqual(self.events()[-1]["event"], "staged")
        self.sharing.assert_not_called()

        def publish(path, build, *, on_ready, cancelled):
            self.assertEqual((path, build), (self.ipa, "2372"))
            self.assertFalse(cancelled())
            on_ready(LINK, 1800000000)
        self.sharing.side_effect = publish
        update.main("share")
        offer, closed = self.events()[-2:]
        self.assertEqual((offer["event"], offer["url"], offer["build"], offer["expires"]),
                         ("offer", LINK, "2372", 1800000000))
        self.assertEqual(len(update.base64.b64decode(offer["receipt"], validate=True)), 16)
        self.assertNotIn("tap Update", offer["message"])
        self.assertEqual(closed["event"], "closed")
        self.assertNotIn(PHONE, self.output.getvalue())
        self.assertNotIn(MAC.fingerprint, self.output.getvalue())
        self.assertEqual(self.output.getvalue().count(LINK), 1)

    def test_stale_stage_or_changed_selections_refused(self):
        update.main("prepare")
        sign.remember(MAC, DIST, OTHER)
        with self.assertRaises(SystemExit):
            update.main("share")
        sign.remember(MAC, None, PHONE)
        with self.assertRaises(SystemExit):
            update.main("install")
        sign.remember(MAC, DIST, PHONE)
        for preview in [(10, 2373, "c" * 40), (8, 2371, NEXT[2]), (8, 2372, RUNNING[2])]:
            make_app(update.HOST, preview)
            with self.subTest(running=preview), self.assertRaises(SystemExit):
                update.main("share")
        self.swap.assert_not_called()
        self.sharing.assert_not_called()

    def test_signer_removed_between_staging_and_replacement(self):
        update.main("prepare")
        self.identities.return_value = [DIST]
        with self.assertRaises(SystemExit):
            update.main("install")
        self.assertEqual(update.mac_info(update.HOST), RUNNING)
        self.swap.assert_not_called()

    def test_automatic_choice_and_unavailable_renewal_still_prepare(self):
        sign.remember(MAC, None, PHONE)
        self.identities.return_value = [MAC]
        self.queue.side_effect = SystemExit("Renewal busy")
        update.main("prepare")
        self.assertEqual(self.verify.call_args_list[-1].args[1:3], (TEAM, None))
        self.assertEqual([e["event"] for e in self.events()][-2:], ["renewalWarning", "prepared"])
        self.assertTrue(self.ipa.is_file())

    def test_changed_ipa_or_stale_profile_never_offered(self):
        update.main("prepare")
        self.profile["ProvisionedDevices"] = [OTHER]
        with self.assertRaises(SystemExit):
            update.main("share")
        self.profile["ProvisionedDevices"] = [PHONE]
        self.ipa.write_bytes(b"changed")
        with self.assertRaises(SystemExit):
            update.main("share")
        self.sharing.assert_not_called()

    def test_replacement_is_verified_and_same_build_remains_shareable(self):
        update.main("prepare")
        update.main("install")
        self.assertEqual(update.mac_info(update.HOST), NEXT)
        self.assertEqual(self.events()[-1]["event"], "installed")
        update.main("status")
        self.assertEqual(self.events()[-1]["event"], "available")
        update.main("share")
        self.sharing.assert_called_once()
        with self.assertRaises(SystemExit):
            update.main("install")
        self.assertEqual(self.swap.call_count, 1)

    def test_failed_staging_rename_recovers_previous_preparation(self):
        update.main("prepare")
        before = self.ipa.read_bytes()
        temp = update.BASE / "staging"
        stage = temp / "new"
        stage.mkdir(parents=True)
        rename = Path.rename
        def fail_second(path, target):
            if path == stage:
                raise OSError("Could not move the prepared preview")
            return rename(path, target)
        with patch.object(Path, "rename", fail_second), self.assertRaises(OSError):
            update.save(stage, {})
        self.assertEqual(self.ipa.read_bytes(), before)
        update.main("status")
        self.assertEqual(self.events()[-1]["event"], "staged")

    def test_failed_postinstall_check_rolls_back(self):
        update.main("prepare")
        def fail_on_recheck(*args):
            if args == ("codesign", "--verify", "--strict", update.HOST):
                raise subprocess.CalledProcessError(1, "codesign")
            self.apple_tool(*args)
        self.apple.side_effect = fail_on_recheck
        with self.assertRaises(subprocess.CalledProcessError):
            update.main("install")
        self.assertEqual(self.swap.call_count, 2)
        self.assertEqual(update.mac_info(update.HOST), RUNNING)
        self.assertEqual(update.mac_info(update.PENDING / sign.APP), NEXT)
        self.assertNotIn("installed", [event["event"] for event in self.events()])


if __name__ == "__main__":
    unittest.main()
