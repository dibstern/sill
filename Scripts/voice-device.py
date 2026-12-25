"""Select one USB iPhone for setup and refresh only that phone via Xcode."""

import datetime
import json
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

UDID = re.compile(r"(?:[a-fA-F0-9]{8}-[a-fA-F0-9]{16}|[a-fA-F0-9]{40})")
CORE_ID = re.compile(r"[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}")
TEAM = re.compile(r"[A-Z0-9]{10}")
BUNDLE = "com.dibstern.sillvoice"

# -exportArchive has no physical run destination. Give Xcode's automatic
# signing a tiny Debug target with the real bundle ID to register the phone.
# This target is never installed. The signed archive is exported separately.
PROJECT = """// !$*UTF8*$!
{
    archiveVersion = 1;
    classes = {};
    objectVersion = 56;
    objects = {
        A00000000000000000000001 = {
            isa = PBXProject;
            buildConfigurationList = A00000000000000000000002;
            compatibilityVersion = "Xcode 14.0";
            developmentRegion = en;
            knownRegions = (en, Base);
            mainGroup = A00000000000000000000003;
            productRefGroup = A00000000000000000000004;
            projectDirPath = "";
            projectRoot = "";
            targets = (A00000000000000000000005);
        };
        A00000000000000000000002 = {isa = XCConfigurationList; buildConfigurations = (A00000000000000000000006); defaultConfigurationName = Debug; };
        A00000000000000000000003 = {isa = PBXGroup; children = (A00000000000000000000007, A00000000000000000000004); sourceTree = "<group>"; };
        A00000000000000000000004 = {isa = PBXGroup; children = (A00000000000000000000008); name = Products; sourceTree = "<group>"; };
        A00000000000000000000005 = {
            isa = PBXNativeTarget;
            buildConfigurationList = A00000000000000000000009;
            buildPhases = (A0000000000000000000000A);
            buildRules = ();
            dependencies = ();
            name = Registration;
            productName = Registration;
            productReference = A00000000000000000000008;
            productType = "com.apple.product-type.application";
        };
        A00000000000000000000006 = {isa = XCBuildConfiguration; buildSettings = {SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 17.0; }; name = Debug; };
        A00000000000000000000007 = {isa = PBXFileReference; lastKnownFileType = sourcecode.c.c; path = main.c; sourceTree = "<group>"; };
        A00000000000000000000008 = {isa = PBXFileReference; explicitFileType = wrapper.application; path = Registration.app; sourceTree = BUILT_PRODUCTS_DIR; };
        A00000000000000000000009 = {isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000B); defaultConfigurationName = Debug; };
        A0000000000000000000000A = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (A0000000000000000000000C); runOnlyForDeploymentPostprocessing = 0; };
        A0000000000000000000000B = {
            isa = XCBuildConfiguration;
            buildSettings = {
                CODE_SIGN_STYLE = Automatic;
                CURRENT_PROJECT_VERSION = 1;
                GENERATE_INFOPLIST_FILE = YES;
                MARKETING_VERSION = 1.0;
                PRODUCT_BUNDLE_IDENTIFIER = com.dibstern.sillvoice;
                PRODUCT_NAME = Registration;
                TARGETED_DEVICE_FAMILY = "1,2";
            };
            name = Debug;
        };
        A0000000000000000000000C = {isa = PBXBuildFile; fileRef = A00000000000000000000007; };
    };
    rootObject = A00000000000000000000001;
}
"""


def registration_target(folder):
    project = folder / "Registration.xcodeproj"
    project.mkdir()
    (project / "project.pbxproj").write_text(PROJECT)
    (folder / "main.c").write_text("int main(void) { return 0; }\n")
    return ["xcrun", "xcodebuild", "-quiet", "-project", str(project),
            "-scheme", "Registration", "-configuration", "Debug",
            "-derivedDataPath", str(folder / "DerivedData")]


def register(team, udid):
    print("Asking Xcode to register the iPhone if needed. Keep it connected and unlocked.", flush=True)
    with tempfile.TemporaryDirectory() as folder:
        subprocess.run(registration_target(Path(folder)) + [
            "-destination", f"platform=iOS,id={udid}", f"DEVELOPMENT_TEAM={team}",
            "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration", "build"
        ], check=True, timeout=300)


def device_info(*args, timeout=30):
    with tempfile.TemporaryDirectory() as folder:
        output = Path(folder) / "result.json"
        subprocess.run(["xcrun", "devicectl", *args, "--json-output", str(output)],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, check=True, timeout=timeout)
        report = json.loads(output.read_bytes())
        if report.get("info", {}).get("outcome", "success") != "success":
            raise ValueError("devicectl operation did not succeed.")
        return report["result"]


def phones(*, allow_wifi=False):
    result = {}
    transports = ("wired", "usb", "localNetwork") if allow_wifi else ("wired", "usb")
    for device in device_info("list", "devices")["devices"]:
        # Xcode 27 (JSON v5) moved device details under properties.
        props = device.get("properties") or {}
        hw = props.get("hardware") or device.get("hardwareProperties") or {}
        conn = props.get("connection") or device.get("connectionProperties") or {}
        legacy = device.get("deviceProperties") or {}
        state = props.get("state") or {}
        udid = hw.get("udid")
        core_id = device.get("identifier")
        if (hw.get("deviceType") != "iPhone" or hw.get("platform") != "iOS"
                or hw.get("reality", "physical") != "physical"
                or conn.get("transportType") not in transports
                or conn.get("pairingState") != "paired"
                or state.get("developerModeStatus", legacy.get("developerModeStatus")) == "disabled"
                or not isinstance(udid, str) or not UDID.fullmatch(udid)
                or not isinstance(core_id, str) or not CORE_ID.fullmatch(core_id)):
            continue
        name = str(legacy.get("name") or hw.get("marketingName") or "iPhone")
        name = "".join(c for c in name if c.isprintable())[:70]
        result[udid.upper()] = (f"{name} (…{udid[-6:]})", core_id)
    return result


def reinstall(udid, app, expected_build):
    """Refresh a previously verified export only on its enrolled, unlocked iPhone.

    The caller verifies the signature, team and provisioning profile. A stale
    device list alone never suffices. Require a live app query and lock check.
    """
    if (not isinstance(udid, str) or not UDID.fullmatch(udid)
            or not isinstance(expected_build, str) or not expected_build):
        return "unverified"
    udid = udid.upper()
    try:
        local = plistlib.loads((app / "Info.plist").read_bytes())
        if local.get("CFBundleIdentifier") != BUNDLE or local.get("CFBundleVersion") != expected_build:
            return "unverified"
    except (OSError, ValueError, AttributeError, TypeError, plistlib.InvalidFileException):
        return "unverified"

    def unlocked(core):
        lock = device_info("device", "info", "lockState", "--device", core)
        return lock.get("passcodeRequired") is False and lock.get("unlockedSinceBoot") is not False

    try:
        current = phones(allow_wifi=True).get(udid)
        if not current:
            return "offline"
        core = current[1]
        if not unlocked(core):
            return "offline"
        # bundleVersion is CFBundleVersion. version is the marketing version.
        apps = device_info("device", "info", "apps", "--device", core, "--bundle-id", BUNDLE)["apps"]
        if not isinstance(apps, list) or len(apps) > 1:
            return "unverified"
        if not apps:
            return "different-build"  # Respect removal, including on the same phone.
        if apps[0].get("bundleIdentifier") != BUNDLE or not apps[0].get("bundleVersion"):
            return "unverified"
        if str(apps[0]["bundleVersion"]) != expected_build:
            return "different-build"
        # Do not silently retarget an install if a reconnect changed the ID.
        latest = phones(allow_wifi=True).get(udid)
        if not latest or latest[1] != core or not unlocked(core):
            return "offline"
    except (OSError, subprocess.SubprocessError):
        return "offline"
    except (AttributeError, TypeError, KeyError, ValueError):
        return "unverified"

    try:
        receipt = device_info("device", "install", "app", "--device", core, str(app.resolve()), timeout=180)
        installed = receipt["installedApplications"]
        if isinstance(installed, list) and len(installed) == 1 and installed[0].get("bundleID") == BUNDLE:
            return "installed"
        return "unverified"
    except (OSError, subprocess.SubprocessError):
        return "failed"
    except (AttributeError, TypeError, KeyError, ValueError):
        return "unverified"


def require_connected(udid):
    # The device list can retain stale wired entries. Check reachability and
    # lock state instead of assuming an idle CoreDevice tunnel is disconnected.
    while True:
        current = phones().get(udid)
        if not current:
            raise SystemExit("Selected iPhone unavailable. Reconnect it via USB, unlock it and retry.")
        try:
            lock = device_info("device", "info", "lockState", "--device", current[1])
        except (OSError, subprocess.SubprocessError, KeyError, ValueError):
            raise SystemExit("Cannot reach the iPhone. Connect and unlock it, then check pairing in Xcode.")
        if lock.get("passcodeRequired") is False and lock.get("unlockedSinceBoot") is not False:
            return current[1]
        if lock.get("passcodeRequired") is not True:
            raise SystemExit("Cannot confirm the iPhone is unlocked. Check its connection in Xcode.")
        # Archive export can outlast the phone's normal auto-lock interval.
        if input("Unlock the iPhone and press Return to retry, or [q]uit > ").strip():
            raise SystemExit("Cancelled.")


def choose(team):
    while True:
        try:
            devices = phones()
        except (OSError, subprocess.SubprocessError, KeyError, ValueError):
            print("Could not list devices. Check the selected Xcode under Settings > Locations.")
            devices = {}
        if devices:
            for index, (label, _) in enumerate(devices.values(), start=1):
                print(f"  {index}. {label}")
        else:
            print("No ready USB iPhone. Connect and unlock it, tap Trust and pair in Xcode.\n"
                  "Enable Settings > Privacy & Security > Developer Mode on iPhone and restart.")
        choice = input("Choose an iPhone number, [r]escan, [e]xport only or [q]uit > ").strip().lower()
        if choice == "e":
            return None
        if choice == "q":
            raise SystemExit("Cancelled.")
        if choice not in {str(i + 1) for i in range(len(devices))}:
            continue
        udid = list(devices)[int(choice) - 1]
        print(f"Install Sill Voice on {devices[udid][0]} using paid team {team}.\n"
              "Registration sends the device name and ID to Apple and uses a yearly device slot\n"
              "if new. Xcode may update signing assets. A temporary signing target will be\n"
              "built and deleted on this Mac. Only the exported Sill Voice app is installed.")
        mode = input("[r]egister if needed and install, [i]nstall if already registered, "
                     "[e]xport only or [b]ack > ").strip().lower()
        if mode == "e":
            return None
        if mode == "i":
            return udid
        if mode == "r":
            require_connected(udid)
            try:
                register(team, udid)
                return udid
            except subprocess.SubprocessError:
                print("Automatic registration failed. Check Xcode's Apple Account for this team,\n"
                      "or register manually in developer.apple.com/account > Devices.\n"
                      "Choose the phone again after registering, or select export only.")


def prepare(team, path):
    if not TEAM.fullmatch(team):
        raise SystemExit("Invalid Apple team.")
    udid = choose(team)
    # Parent provides a private, disposable directory, removed on exit.
    with path.open("x") as output:
        json.dump({"team": team, "udid": udid}, output)


def install(state_path, profile_path, app):
    state = json.loads(state_path.read_bytes())
    team, udid = state["team"], state["udid"]
    if udid is None:
        print("Export only. No iPhone installation requested.")
        return
    if not TEAM.fullmatch(team) or not UDID.fullmatch(udid):
        raise SystemExit("Invalid iPhone selection.")
    profile = plistlib.loads(profile_path.read_bytes())
    if profile.get("TeamIdentifier") != [team]:
        raise SystemExit("Provisioning profile belongs to another team.")
    expires = profile.get("ExpirationDate")
    # plistlib returns naive UTC dates on the Python bundled with Xcode.
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    if not isinstance(expires, datetime.datetime) or expires <= now:
        raise SystemExit("Missing or expired iPhone provisioning profile date.")
    if udid not in {device.upper() for device in profile.get("ProvisionedDevices", [])}:
        raise SystemExit("This iPhone is missing from the exported profile. Register it on the "
                         "selected team and export again after Apple finishes processing it.")
    core_id = require_connected(udid)
    print("Installing Sill Voice. Keep the iPhone unlocked.", flush=True)
    try:
        subprocess.run(["xcrun", "devicectl", "device", "install", "app",
                        "--device", core_id, str(app.resolve())], check=True, timeout=180)
    except subprocess.SubprocessError:
        raise SystemExit("Installation failed. The IPA is saved. Check Trust and Developer Mode, "
                         "then install it in Xcode or Apple Configurator.")
    print("Sill Voice installed. Open it on your iPhone.")


if __name__ == "__main__":
    try:
        if len(sys.argv) == 4 and sys.argv[1] == "prepare":
            prepare(sys.argv[2], Path(sys.argv[3]))
        elif len(sys.argv) == 5 and sys.argv[1] == "install":
            install(*map(Path, sys.argv[2:]))
        else:
            raise SystemExit("Run Sign-Voice.command to select and install on your iPhone.")
    except (EOFError, KeyboardInterrupt):
        raise SystemExit("Cancelled.")
    except (OSError, ValueError, KeyError, TypeError, AttributeError,
            plistlib.InvalidFileException, subprocess.SubprocessError):
        raise SystemExit("Could not verify iPhone or signing data. Check Xcode and try again.")
