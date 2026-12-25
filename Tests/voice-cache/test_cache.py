"""Exercise renewal cache handling entirely inside temporary home directories."""
import hashlib
import importlib.util
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[2] / "Scripts/voice_cache.py"
spec = importlib.util.spec_from_file_location("voice_cache", SOURCE)
cache = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cache)
TEAM = "ABCD123456"
UDID = "00008120-000041B623F0001E"
BUNDLE = "com.dibstern.sillvoice"
UUID = "44123114-81BF-4184-8856-C7021073F12F"


def profile():
    return {
        "UUID": UUID, "TeamIdentifier": [TEAM], "IsXcodeManaged": True,
        "Name": "iOS Team Ad Hoc Provisioning Profile: " + BUNDLE,
        "Platform": ["iOS"], "ProvisionedDevices": [UDID.lower()],
        "ApplicationIdentifierPrefix": ["OTHER01234"], "DeveloperCertificates": [b"demo"],
        "Entitlements": {"get-task-allow": False, "application-identifier": "OTHER01234." + BUNDLE,
                         "com.apple.developer.team-identifier": TEAM},
    }


def decode(path):
    return plistlib.loads(path.read_bytes())


class CacheTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        fake_home = patch.object(Path, "home", return_value=self.home)
        fake_home.start()
        self.addCleanup(fake_home.stop)
        self.backup = self.home / "Library/Application Support/Sill Voice/Profile backup"
        self.current = self.home / "Library/Developer/Xcode/UserData/Provisioning Profiles"
        self.legacy = self.home / "Library/MobileDevice/Provisioning Profiles"
        self.current.mkdir(parents=True)
        self.legacy.mkdir(parents=True)
        self.path = self.current / (UUID + ".mobileprovision")
        self.path.write_bytes(plistlib.dumps(profile()))

    def refresh(self, reader=decode, digest=None):
        return cache.refresh_cache(TEAM, UDID, BUNDLE, reader, self.backup, digest)

    def test_legacy_and_modern_are_restored(self):
        other = self.legacy / self.path.name.lower()
        other.write_bytes(self.path.read_bytes())
        originals = {p: p.read_bytes() for p in [self.path, other]}
        with self.refresh() as moved:
            self.assertEqual(moved, 2)
            self.assertTrue(all(not p.exists() for p in originals))
            self.assertEqual(self.backup.stat().st_mode & 0o777, 0o700)
        self.assertEqual({p: p.read_bytes() for p in originals}, originals)
        self.assertFalse(list(self.backup.glob("*.mobileprovision")))

    def test_ineligible_profiles_stay_put(self):
        ent = profile()["Entitlements"]
        for change in [
            {"TeamIdentifier": ["OTHER01234"]}, {"Platform": ["OSX"]}, {"UUID": "other"},
            {"IsXcodeManaged": False}, {"IsXcodeManaged": 1}, {"DeveloperCertificates": []},
            {"ProvisionedDevices": []}, {"ProvisionedDevices": [UDID[:-1] + "9"]},
            {"ProvisionsAllDevices": True}, {"ApplicationIdentifierPrefix": [TEAM]},
            *({"Entitlements": dict(ent, **{key: value})} for key, value in [
                ("get-task-allow", True), ("beta-reports-active", True),
                ("application-identifier", "OTHER01234.*"),
                ("application-identifier", "OTHER01234." + BUNDLE + ".other"),
                ("com.apple.developer.team-identifier", "OTHER01234")]),
        ]:
            with self.subTest(change=change):
                data = plistlib.dumps(dict(profile(), **change))
                self.path.write_bytes(data)
                with self.refresh(digest=hashlib.sha256(data).hexdigest()) as count:
                    self.assertEqual(count, 0)
                    self.assertEqual(data, self.path.read_bytes())

    def test_missing_flag_needs_known_digest_and_name(self):
        p = profile()
        del p["IsXcodeManaged"]
        data = plistlib.dumps(p)
        self.path.write_bytes(data)
        for digest in [None, "a" * 64]:
            with self.refresh(digest=digest) as count:
                self.assertEqual(count, 0)
        with self.refresh(digest=hashlib.sha256(data).hexdigest()) as count:
            self.assertEqual(count, 1)
            self.assertFalse(self.path.exists())
        p["Name"] = "Someone's profile"
        data = plistlib.dumps(p)
        self.path.write_bytes(data)
        with self.refresh(digest=hashlib.sha256(data).hexdigest()) as count:
            self.assertEqual(count, 0)

    def test_restore_on_failure(self):
        with self.assertRaises(KeyboardInterrupt):
            with self.refresh():
                self.assertFalse(self.path.exists())
                raise KeyboardInterrupt()
        self.assertEqual(decode(self.path), profile())

    def test_unreadable_or_changed_during_read(self):
        self.path.write_bytes(b"broken")
        with self.refresh() as count:
            self.assertEqual(count, 0)

        def replaced(path):
            path.unlink()
            path.write_bytes(b"replacement")
            return profile()

        with self.refresh(reader=replaced) as count:
            self.assertEqual(count, 0)
        self.assertEqual(self.path.read_bytes(), b"replacement")

    def test_new_file_wins(self):
        with self.refresh():
            self.path.write_bytes(b"fresh export")
        cache.recover(self.backup)
        self.assertEqual(self.path.read_bytes(), b"fresh export")
        self.assertTrue(any(p.read_bytes() == plistlib.dumps(profile()) for p in self.backup.iterdir()))

        self.path.unlink()
        cache.recover(self.backup)
        self.assertFalse(self.path.exists())

    def test_no_symlinks_or_shared_files(self):
        self.path.rename(self.home / "external")
        self.path.symlink_to(self.home / "external")
        self.legacy.rmdir()
        self.legacy.symlink_to(self.current, target_is_directory=True)
        with self.refresh(reader=lambda _: self.fail("Read a linked profile")) as count:
            self.assertEqual(count, 0)
        self.path.unlink()
        os.link(self.home / "external", self.path)
        with self.refresh(reader=lambda _: self.fail("Read a shared profile")) as count:
            self.assertEqual(count, 0)

    def test_untrusted_backup(self):
        self.backup.mkdir(parents=True)
        self.backup.chmod(0o755)
        with self.assertRaises(OSError), self.refresh():
            self.fail("Insecure permissions")
        self.backup.rmdir()
        self.backup.symlink_to(self.home, target_is_directory=True)
        with self.assertRaises(OSError), self.refresh():
            self.fail("Redirected backup")
        self.assertEqual(decode(self.path), profile())

    def test_symlinked_cache_parent_skipped(self):
        actual = self.home / "redirect"
        self.current.parent.rename(actual)
        self.current.parent.symlink_to(actual, target_is_directory=True)
        with self.refresh(reader=lambda _: self.fail("Read a redirected cache")) as count:
            self.assertEqual(count, 0)
        self.assertEqual(decode(self.path), profile())

    def test_concurrent_cleanup_cannot_restore_during_export(self):
        with self.refresh():
            with self.assertRaises(OSError):
                cache.recover(self.backup)
            self.assertFalse(self.path.exists())

    def crash(self):
        script = """
from pathlib import Path
import os, plistlib, runpy, sys
module = runpy.run_path(sys.argv[1])
with module["refresh_cache"](*sys.argv[2:5], lambda p: plistlib.loads(p.read_bytes()), Path(sys.argv[5])) as count:
    os._exit(13 if count == 1 else 14)
"""
        proc = subprocess.run([sys.executable, "-I", "-B", "-c", script, SOURCE, TEAM, UDID, BUNDLE, self.backup],
                              env=dict(os.environ, HOME=str(self.home)), check=False)
        self.assertEqual(proc.returncode, 13)
        self.assertFalse(self.path.exists())

    def test_killed_export_recovered_on_next_run(self):
        self.crash()
        cache.recover(self.backup)
        self.assertEqual(decode(self.path), profile())
        self.crash()
        with self.refresh() as moved:
            self.assertEqual(moved, 1)
        self.assertEqual(decode(self.path), profile())

    def test_interrupted_hardlink_transition(self):
        self.crash()
        saved, = self.backup.glob("*.mobileprovision")
        os.link(saved, self.path)
        cache.recover(self.backup)
        self.assertFalse(saved.exists())
        self.assertEqual(decode(self.path), profile())

    def test_tampered_backup_never_restored(self):
        self.crash()
        saved, = self.backup.glob("*.mobileprovision")
        saved.write_bytes(b"changed")
        with self.assertRaises(OSError):
            cache.recover(self.backup)
        self.assertFalse(self.path.exists())


if __name__ == "__main__":
    unittest.main()
