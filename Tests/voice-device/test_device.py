import datetime
import importlib.util
import io
import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

source = Path(__file__).resolve().parents[2] / "Scripts" / "voice-device.py"
spec = importlib.util.spec_from_file_location("voice_device", source)
device = importlib.util.module_from_spec(spec)
spec.loader.exec_module(device)

TEAM = "ABCD123456"
UDID = "00008120-000041B623F0001E"
OTHER = "00008120-000041B623F0002E"
CORE = "FF5740A8-0001-2345-6789-0123456789AB"


def phone(udid=UDID, core=CORE):
    return {
        "identifier": core,
        "hardwareProperties": {"udid": udid, "platform": "iOS", "deviceType": "iPhone",
                               "reality": "physical"},
        "deviceProperties": {"name": "Alice's iPhone\n\x1b[31m", "developerModeStatus": "enabled"},
        "connectionProperties": {"pairingState": "paired", "transportType": "wired"}
    }


class DeviceTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.state = self.folder / "device.json"
        self.profile = self.folder / "profile.plist"
        self.app = self.folder / "Sill Voice.app"
        self.devices = [phone()]
        self.lock = {"passcodeRequired": False, "unlockedSinceBoot": True}
        self.apps = [{"bundleIdentifier": device.BUNDLE, "bundleVersion": "2367", "version": "0.7.1"}]
        self.receipt = {"installedApplications": [{"bundleID": device.BUNDLE}]}
        self.actions = []
        runner = patch.object(subprocess, "run", side_effect=self.xcrun)
        runner.start()
        self.addCleanup(runner.stop)
        self.log = io.StringIO()
        stdout = redirect_stdout(self.log)
        stdout.__enter__()
        self.addCleanup(stdout.__exit__, None, None, None)

    def xcrun(self, command, **opts):
        self.assertTrue(opts["check"])
        self.assertFalse(opts.get("shell"))
        if command[:4] == ["xcrun", "devicectl", "list", "devices"]:
            self.assertEqual(command[4], "--json-output")
            Path(command[5]).write_text(json.dumps({"result": {"devices": self.devices}}))
        elif command[:5] == ["xcrun", "devicectl", "device", "info", "lockState"]:
            self.assertEqual(command[5:8], ["--device", CORE, "--json-output"])
            Path(command[8]).write_text(json.dumps({"result": self.lock}))
        elif command[:5] == ["xcrun", "devicectl", "device", "info", "apps"]:
            self.assertEqual(command[5:10], ["--device", CORE, "--bundle-id", device.BUNDLE, "--json-output"])
            Path(command[10]).write_text(json.dumps({"result": {"apps": self.apps}}))
        elif command[2:5] == ["device", "install", "app"] and "--json-output" in command:
            self.assertEqual(command[5:9], ["--device", CORE, str(self.app.resolve()), "--json-output"])
            self.assertEqual(opts["stdin"], subprocess.DEVNULL)
            self.assertEqual(opts["timeout"], 180)
            self.actions.append(command)
            if isinstance(self.receipt, Exception):
                raise self.receipt
            Path(command[9]).write_text(json.dumps({"info": {"outcome": "success"}, "result": self.receipt}))
        else:
            self.actions.append(command)

    def prepare(self, *answers):
        with patch("builtins.input", side_effect=answers):
            device.prepare(TEAM, self.state)

    def install(self, **overrides):
        data = {"TeamIdentifier": [TEAM], "ProvisionedDevices": [UDID.lower()],
                "ExpirationDate": datetime.datetime(2099, 1, 1)}
        data.update(overrides)
        self.profile.write_bytes(plistlib.dumps(data))
        device.install(self.state, self.profile, self.app)

    def test_selected_phone_and_temporary_signing_target(self):
        self.devices.insert(0, phone(OTHER, CORE.replace("FF", "AA")))
        self.prepare("2", "r")
        self.assertNotIn("\x1b", self.log.getvalue())
        self.assertNotIn(UDID, self.log.getvalue())
        self.assertIn("yearly device slot", self.log.getvalue())
        self.assertEqual(json.loads(self.state.read_bytes()), {"team": TEAM, "udid": UDID})
        register, = self.actions
        self.assertEqual(register[:2], ["xcrun", "xcodebuild"])
        self.assertIn(f"DEVELOPMENT_TEAM={TEAM}", register)
        self.assertIn(f"platform=iOS,id={UDID}", register)
        self.assertIn("-allowProvisioningUpdates", register)
        self.assertIn("-allowProvisioningDeviceRegistration", register)
        self.assertFalse(Path(register[register.index("-project") + 1]).exists())
        self.install()
        self.assertEqual(self.actions[1], ["xcrun", "devicectl", "device", "install", "app",
                                           "--device", CORE, str(self.app.resolve())])

    def test_only_physical_paired_usb_iphones(self):
        for section, key, bad in [
            ("hardwareProperties", "deviceType", "iPad"),
            ("hardwareProperties", "platform", "watchOS"),
            ("hardwareProperties", "reality", "simulator"),
            ("hardwareProperties", "udid", "bad,other=value"),
            ("connectionProperties", "pairingState", "unpaired"),
            ("connectionProperties", "transportType", "localNetwork"),
            ("deviceProperties", "developerModeStatus", "disabled"),
        ]:
            with self.subTest(key=key):
                self.devices = [phone()]
                self.devices[0][section][key] = bad
                self.assertEqual(device.phones(), {})
        self.devices = [phone(core="--help")]
        self.assertEqual(device.phones(), {})

    def test_no_device_export_only(self):
        self.devices = []
        self.prepare("r", "e")
        self.assertIsNone(json.loads(self.state.read_bytes())["udid"])
        self.install()
        self.assertEqual(self.actions, [])

    def test_xcode_27_properties_without_legacy_fields(self):
        self.devices = [{
            "identifier": CORE,
            "properties": {
                "hardware": {"udid": UDID, "platform": "iOS", "deviceType": "iPhone",
                             "marketingName": "iPhone 16"},
                "connection": {"pairingState": "paired", "transportType": "wired",
                               "tunnelState": "disconnected"},
                "state": {"developerModeStatus": "enabled"},
            }
        }]
        self.assertIn("iPhone 16", device.phones()[UDID][0])
        self.prepare("1", "i")
        self.install()
        self.assertEqual(len(self.actions), 1)
        self.devices[0]["properties"]["connection"]["transportType"] = "sameMachine"
        self.assertEqual(device.phones(), {})

    def test_locked_device_blocks_registration(self):
        self.lock["passcodeRequired"] = True
        with self.assertRaisesRegex(SystemExit, "Cancelled"):
            self.prepare("1", "r", "q")
        self.assertEqual(self.actions, [])

    def test_auto_lock_during_export_can_retry_install(self):
        self.prepare("1", "i")
        self.lock["passcodeRequired"] = True

        def unlock(prompt):
            self.assertIn("Unlock", prompt)
            self.assertEqual(self.actions, [])
            self.lock["passcodeRequired"] = False
            return ""

        with patch("builtins.input", side_effect=unlock):
            self.install()
        self.assertIn("install", self.actions[0])

    def test_stale_cached_wired_device_blocks_install(self):
        self.prepare("1", "i")
        self.lock = {}
        with self.assertRaises(SystemExit):
            self.install()
        self.assertEqual(self.actions, [])

    def test_already_registered_skips_registration(self):
        self.prepare("1", "i")
        self.install()
        self.assertEqual(len(self.actions), 1)
        self.assertIn("install", self.actions[0])

    def test_decline_after_selecting_device(self):
        self.prepare("1", "e")
        self.install()
        self.assertEqual(self.actions, [])

    def test_unavailable_or_substituted_phone(self):
        self.prepare("1", "i")
        self.devices = [phone(OTHER)]
        with self.assertRaisesRegex(SystemExit, "unavailable"):
            self.install()
        self.assertEqual(self.actions, [])

    def test_invalid_profile_blocks_install(self):
        self.prepare("1", "i")
        for bad in [{"TeamIdentifier": ["123456ABCD"]}, {"ProvisionedDevices": [OTHER]},
                    {"ExpirationDate": datetime.datetime(2000, 1, 1)}]:
            with self.subTest(profile=bad), self.assertRaises(SystemExit):
                self.install(**bad)
        self.assertEqual(self.actions, [])

    def test_registration_failure_offers_manual_fallback(self):
        with patch.object(device, "register", side_effect=subprocess.CalledProcessError(1, "xcodebuild")):
            self.prepare("1", "r", "e")
        self.assertIn("register manually", self.log.getvalue())
        self.assertEqual(self.actions, [])

    def test_team_validation(self):
        with self.assertRaisesRegex(SystemExit, "Invalid Apple team"):
            device.prepare("-other=value", self.state)
        self.assertEqual(self.actions, [])

    def renew(self, udid=UDID, bundle=device.BUNDLE, build="2367"):
        self.app.mkdir(exist_ok=True)
        (self.app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle, "CFBundleVersion": build}))
        with patch("builtins.input", side_effect=AssertionError("Prompted during renewal")):
            return device.reinstall(udid, self.app, "2367")

    def test_refresh_over_usb_and_paired_wifi(self):
        self.devices.insert(0, phone(OTHER, CORE.replace("FF", "AA")))
        self.assertEqual(self.renew(), "installed")
        self.devices[1]["connectionProperties"]["transportType"] = "localNetwork"
        self.assertNotIn(UDID, device.phones())  # No network targets in the first-time chooser.
        self.assertEqual(self.renew(udid=UDID.lower()), "installed")
        self.assertEqual(len(self.actions), 2)

    def test_refresh_requires_valid_selection_and_local_bundle(self):
        self.assertEqual(self.renew(udid="--device"), "unverified")
        self.assertEqual(self.renew(bundle="another.app"), "unverified")
        self.assertEqual(self.renew(build="2366"), "unverified")
        self.assertEqual(self.actions, [])

    def test_refresh_never_unlocks_or_prompts(self):
        for lock in [{}, {"passcodeRequired": True}, {"passcodeRequired": False, "unlockedSinceBoot": False}]:
            self.lock = lock
            self.assertEqual(self.renew(), "offline")
        with patch.object(device, "phones", return_value={UDID: ("iPhone", CORE)}), \
                patch.object(device, "device_info", side_effect=[
                    {"passcodeRequired": False}, {"apps": self.apps}, {"passcodeRequired": True}]):
            self.assertEqual(self.renew(), "offline")
        self.assertEqual(self.actions, [])

    def test_refresh_requires_reachable_paired_device(self):
        self.devices = [phone(OTHER)]
        self.assertEqual(self.renew(), "offline")
        self.devices = [phone()]
        self.devices[0]["connectionProperties"]["pairingState"] = "unpaired"
        self.assertEqual(self.renew(), "offline")
        with patch.object(device, "device_info", side_effect=subprocess.TimeoutExpired("devicectl", 30)):
            self.assertEqual(self.renew(), "offline")
        with patch.object(device, "phones", side_effect=[{UDID: ("iPhone", CORE)}, {}]):
            self.assertEqual(self.renew(), "offline")
        self.assertEqual(self.actions, [])

    def test_refresh_respects_deletion_and_other_builds(self):
        self.apps = []
        self.assertEqual(self.renew(), "different-build")
        self.apps = [{"bundleIdentifier": device.BUNDLE, "bundleVersion": "2368", "version": "2367"}]
        self.assertEqual(self.renew(), "different-build")
        for apps in [[{"bundleIdentifier": device.BUNDLE, "version": "2367"}],
                     [{"bundleIdentifier": "another.app", "bundleVersion": "2367"}],
                     self.apps * 2, None]:
            self.apps = apps
            self.assertEqual(self.renew(), "unverified")
        self.assertEqual(self.actions, [])

    def test_refresh_requires_install_receipt_for_voice(self):
        self.receipt = {"installedApplications": [{"bundleID": "another.app"}]}
        self.assertEqual(self.renew(), "unverified")
        self.receipt = subprocess.CalledProcessError(1, "devicectl")
        self.assertEqual(self.renew(), "failed")


@unittest.skipUnless(sys.platform == "darwin", "Requires Xcode and iOS SDK")
class RegistrationProjectTest(unittest.TestCase):
    def test_compiles_without_credentials_or_phone(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            subprocess.run(device.registration_target(root) + [
                "-destination", "generic/platform=iOS", "CODE_SIGNING_ALLOWED=NO", "build"
            ], check=True, timeout=180)
            app = root / "DerivedData/Build/Products/Debug-iphoneos/Registration.app"
            self.assertTrue((app / "Registration").is_file())
            self.assertEqual(plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"],
                             "com.dibstern.sillvoice")


if __name__ == "__main__":
    unittest.main()
