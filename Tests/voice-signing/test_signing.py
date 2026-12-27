"""No user keychain, Apple account or network required."""
import base64
import contextlib
import datetime
import hashlib
import importlib.util
import io
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("signing", Path(__file__).resolve().parents[2] / "Scripts/voice-signing.py")
sign = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sign)
TEAM = "A123456789"
UDID = "00000000-1000000000000000"
MAC = sign.Identity("A" * 40, "Apple Development: Tester (PERSON1234)", TEAM)
DIST = sign.Identity(hashlib.sha1(b"demo").hexdigest().upper(), "Apple Distribution: Tester", TEAM)


def profile():
    return {"ApplicationIdentifierPrefix": ["OLDPFX1234"],
            "Entitlements": {"application-identifier": "OLDPFX1234." + sign.IOS},
            "ExpirationDate": datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) + datetime.timedelta(days=10),
            "TeamIdentifier": [TEAM], "ProvisionedDevices": [UDID], "DeveloperCertificates": [b"demo"]}


class Signing(unittest.TestCase):
    def test_actual_ou_over_development_common_name(self):
        # Exercise the same openssl subject format as the shipping Mac script.
        with tempfile.TemporaryDirectory() as temp:
            der = subprocess.check_output(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
                "-keyout", str(Path(temp) / "temporary.key"), "-nodes", "-outform", "DER",
                "-subj", "/CN=" + MAC.name + "/OU=" + TEAM], stderr=subprocess.DEVNULL)
        expected = hashlib.sha1(der).hexdigest().upper()
        pem = b"-----BEGIN CERTIFICATE-----\n" + base64.b64encode(der) + b"\n-----END CERTIFICATE-----\n"
        identity = f'  1) {expected} "{MAC.name}"\n'
        self.assertEqual(sign.identities(identity, pem + pem), [sign.Identity(expected, MAC.name, TEAM)])
        self.assertFalse(sign.identities("", pem))
        self.assertFalse(sign.identities(identity.replace("Apple Development", "Developer ID Installer"), pem))

    def test_ambiguous_team(self):
        with patch.object(subprocess, "check_output", return_value=b" OU=A123456789\n OU=B123456789\n"):
            self.assertIsNone(sign.certificate_team(b"x"))

    def test_numbered_choices_stay_on_one_team(self):
        other = sign.Identity("C" * 40, "Apple Development: Another", "B123456789")
        developer_id = sign.Identity("D" * 40, "Developer ID Application: Tester", TEAM)
        with patch("builtins.input", side_effect=["5", "1", "2", "2"]), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(sign.select([other, MAC, developer_id, DIST]), (developer_id, DIST))
        with patch("builtins.input", side_effect=["2", "", ""]), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(sign.select([other, MAC, DIST]), (other, None))
        with self.assertRaises(SystemExit):
            sign.select([DIST])

    def test_release_testing_only(self):
        auto = sign.options(TEAM)
        self.assertEqual(auto["method"], "release-testing")
        self.assertEqual(auto["destination"], "export")
        self.assertNotIn("signingCertificate", auto)
        self.assertEqual(auto["signingStyle"], "automatic")
        self.assertNotIn("provisioningProfiles", auto)

    def test_default_with_local_distribution_identity(self):
        with patch("builtins.input", side_effect=["", "", ""]), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(sign.select([MAC, DIST]), (MAC, None))

    def test_device_team_app_certificate_and_expiry(self):
        self.assertTrue(sign.valid_profile(profile(), TEAM, UDID, DIST))
        for key, value in [("TeamIdentifier", ["B123456789"]), ("ProvisionedDevices", ["other"]),
                           ("ExpirationDate", datetime.datetime(2000, 1, 1)), ("DeveloperCertificates", [b"bad"]),
                           ("Entitlements", {"application-identifier": "OLDPFX1234.different"}),
                           ("Entitlements", dict(profile()["Entitlements"], **{"get-task-allow": True}))]:
            self.assertFalse(sign.valid_profile(dict(profile(), **{key: value}), TEAM, UDID, DIST), key)

    def test_running_host_signature_failure_identifies_repair(self):
        with patch.object(sign, "run", side_effect=subprocess.CalledProcessError(1, "codesign")), \
                patch.object(subprocess, "check_output") as inspect:
            with self.assertRaisesRegex(SystemExit, r"Running Mac app is unsigned.*Repair-Voice\.command"):
                sign.verify(Path(sign.APP), TEAM, MAC, None, stage="Running Mac app")
            inspect.assert_not_called()

    def test_running_host_rejects_ad_hoc_missing_duplicate_and_wrong_team(self):
        for details, error in [
            ("Signature=adhoc\nTeamIdentifier=not set", "ad hoc"),
            ("Signature=adhoc\nTeamIdentifier=" + TEAM, "ad hoc"),
            ("Authority=Apple Development", "missing or invalid"),
            ("TeamIdentifier=not set", "missing or invalid"),
            ("TeamIdentifier=" + TEAM + "extra", "missing or invalid"),
            ("TeamIdentifier=" + TEAM + "\nTeamIdentifier=B123456789", "multiple"),
            ("TeamIdentifier=" + TEAM + "\nTeamIdentifier=" + TEAM, "multiple"),
            ("TeamIdentifier=B123456789", "different Apple team"),
        ]:
            with self.subTest(details=details), patch.object(sign, "run") as run, \
                    patch.object(subprocess, "check_output", return_value=details):
                with self.assertRaisesRegex(SystemExit, rf"Running Mac app .*{error}.*Repair-Voice\.command"):
                    sign.verify(Path(sign.APP), TEAM, MAC, None, stage="Running Mac app")
                run.assert_called_once_with("codesign", "--verify", "--strict", Path(sign.APP))

    def test_verify_exact_leaf_for_each_call_even_with_reused_scratch(self):
        def codesign(*args):
            if args[1] == "-d":
                prefix = args[2].split("=", 1)[1]
                if leaf:
                    Path(prefix + "0").write_bytes(leaf)
                Path(prefix + "1").write_bytes(b"demo")  # A matching issuer never counts.

        with tempfile.TemporaryDirectory() as folder, patch.object(sign, "run", side_effect=codesign), \
                patch.object(subprocess, "check_output", return_value="Authority=Example\n TeamIdentifier = " + TEAM + "  \r\n"):
            scratch = Path(folder)
            app = scratch / "Sill.app"
            leaf = b"demo"
            sign.verify(app, TEAM, DIST, scratch)
            sign.verify(app, TEAM, None, scratch)  # Automatic still requires a signed app on the selected team.
            leaf = b"another"
            with self.assertRaisesRegex(SystemExit, "iPhone export uses a different certificate on the same Apple team"):
                sign.verify(app, TEAM, DIST, scratch)
            with self.assertRaisesRegex(SystemExit, r"Running Mac app uses a different certificate.*Repair-Voice\.command"):
                sign.verify(scratch / sign.APP, TEAM, MAC, scratch, stage="Running Mac app")
            leaf = None
            with self.assertRaisesRegex(SystemExit, "iPhone export has no readable signing certificate"):
                sign.verify(app, TEAM, DIST, scratch)

    def test_wrong_team_has_stage_specific_guidance_even_with_automatic_signing(self):
        with patch.object(sign, "run"), patch.object(subprocess, "check_output", return_value="TeamIdentifier=B123456789"):
            for app, stage, label, remedy in [
                (sign.APP, None, "Mac app", "Keychain"),
                (sign.APP, "New Mac app", "New Mac app", "Keychain"),
                ("Sill.app", None, "iPhone export", "profiles"),
                ("Spaceman Voice.app", None, "Spaceman Voice", "Sign-Spaceman.command"),
            ]:
                with self.subTest(app=app, stage=stage), \
                        self.assertRaisesRegex(SystemExit, rf"{label} was signed by a different Apple team.*{remedy}"):
                    sign.verify(Path(app), TEAM, None, None, stage=stage)

    def test_cached_managed_profile_and_explicit_certificate(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(Path, "home", return_value=Path(folder)), \
                patch.object(sign, "verify") as verify, patch.object(sign, "decode", return_value=profile()), \
                patch.object(sign, "run") as run, contextlib.redirect_stdout(io.StringIO()):
            root = Path(folder)
            cache = root / "Library/Developer/Xcode/UserData/Provisioning Profiles"
            cache.mkdir(parents=True)
            (cache / "managed.mobileprovision").touch()
            sign.decode.return_value = dict(profile(), UUID="example", IsXcodeManaged=True,
                                             Name="iOS Team Ad Hoc Provisioning Profile: " + sign.IOS)
            app = root / "export/Payload/Sill.app"
            app.mkdir(parents=True)
            (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": sign.IOS}))
            (root / "iPhone").mkdir()
            (root / "iPhone/Sill.ipa").touch()
            self.assertEqual(sign.export(root, root, TEAM, DIST, UDID), app)
            self.assertTrue((root / "iPhone/Sill-Voice.ipa").exists())
            self.assertIn("-allowProvisioningUpdates", run.call_args_list[0].args)
            exported = sign.info(root / "ExportOptions.plist")
            self.assertEqual(exported["signingStyle"], "automatic")
            self.assertNotIn("provisioningProfiles", exported)
            self.assertNotIn("signingCertificate", exported)
            verify.assert_called_once_with(app, TEAM, DIST, root)
            self.assertEqual(sign.info(root / "profile.plist")["ProvisionedDevices"], [UDID])


if __name__ == "__main__":
    unittest.main()
