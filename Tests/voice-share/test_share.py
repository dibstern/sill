"""No Apple or Tailscale account needed. All real requests use loopback."""
import html
import http.client
import importlib.util
import plistlib
import re
import subprocess
import tempfile
import threading
import unittest
import zipfile
from pathlib import Path
from unittest.mock import Mock, patch
from urllib.parse import parse_qs, urlsplit


source = Path(__file__).resolve().parents[2] / "Scripts" / "voice-share.py"
spec = importlib.util.spec_from_file_location("voice_share", source)
s = importlib.util.module_from_spec(spec)
spec.loader.exec_module(s)
HOST = "studio.test.ts.net"
ORIGIN = HOST + ":8746"
LOGIN = "me@example.org"
TARGET = "http://127.0.0.1:54321"


def status():
    return {"BackendState": "Running", "CurrentTailnet": {"MagicDNSEnabled": True},
            "CertDomains": [HOST], "Self": {"DNSName": HOST + ".", "Online": True, "UserID": 1},
            "User": {"1": {"LoginName": LOGIN}}}


def active():
    return {"Foreground": {"temporary": {
        "TCP": {"8746": {"HTTPS": True}}, "Web": {ORIGIN: {"Handlers": {"/": {"Proxy": TARGET}}}}}}}


class Configuration(unittest.TestCase):
    def test_require_https_and_known_owner(self):
        self.assertEqual(s.identity(status()), (ORIGIN, LOGIN))
        for key, value in [("BackendState", "Stopped"), ("CurrentTailnet", {}), ("CertDomains", []),
                           ("Self", {}), ("User", {}), ("CertDomains", ["other.test.ts.net"])]:
            with self.subTest(key=key), self.assertRaises(SystemExit):
                s.identity(dict(status(), **{key: value}))

    def test_refuse_unsafe_hostname(self):
        state = status()
        state["Self"]["DNSName"] = "studio@evil.test.ts.net"
        state["CertDomains"] = [state["Self"]["DNSName"]]
        with self.assertRaises(SystemExit):
            s.identity(state)

    def test_existing_listener_untouched(self):
        for config in (active(), {"TCP": {"8746": {"TCPForward": "localhost:1234"}}},
                       {"AllowFunnel": {ORIGIN: True}}, {"Web": {ORIGIN: {}}},
                       {"Foreground": {"elsewhere": {"AllowFunnel": {ORIGIN: True}}}}):
            with patch.object(s, "report", return_value=config), patch.object(subprocess, "Popen") as popen:
                with self.assertRaises(SystemExit), s.private_proxy("/test", ORIGIN, 54321):
                    self.fail("previous listener replaced")
                popen.assert_not_called()

    def test_no_public_or_background_listener(self):
        process = Mock()
        process.poll.return_value = None
        with patch.object(s, "report", side_effect=[{"TCP": {"443": {"HTTPS": True}}}, active()]), \
                patch.object(subprocess, "Popen", return_value=process) as popen:
            with self.assertRaises(KeyboardInterrupt), s.private_proxy("/test", ORIGIN, 54321):
                self.assertEqual(popen.call_args.args[0], ["/test", "serve", "--https=8746", TARGET])
                self.assertEqual(popen.call_count, 1)
                raise KeyboardInterrupt
            process.terminate.assert_called_once()
            process.wait.assert_called_once()

    def test_check_before_showing_url(self):
        for config in (dict(active(), AllowFunnel={ORIGIN: True}),
                       {"TCP": {"8746": {"HTTPS": True}}}, active()):
            with self.assertRaises(SystemExit):
                s.check_config(config, ORIGIN, TARGET + "0")

    def test_no_link_in_redirected_output(self):
        with patch.object(s.sys.stdout, "isatty", return_value=False), self.assertRaises(SystemExit):
            s.share(None, "12")


class PrivateContent(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.ipa = root / "Sill-Voice.ipa"
        self.make_ipa(s.BUNDLE)
        for name in ("Voice512.png", "Voice57.png"):
            (root / name).write_bytes(b"PNG")
        patched = patch.object(s, "ROOT", root)
        patched.start()
        self.addCleanup(patched.stop)
        self.url, self.routes = s.content(self.ipa, "42", ORIGIN)
        self.path = urlsplit(self.url).path
        self.expired = False
        self.server = s.ThreadingHTTPServer(("127.0.0.1", 0),
                                            s.handler(self.routes, LOGIN, lambda: self.expired))
        self.addCleanup(self.server.server_close)
        thread = threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        self.addCleanup(self.server.shutdown)

    def make_ipa(self, identifier):
        app = "Payload/Sill.app/"
        with zipfile.ZipFile(self.ipa, "w") as archive:
            archive.writestr(app + "Info.plist", plistlib.dumps({
                "CFBundleIdentifier": identifier, "CFBundleVersion": "42"}))
            archive.writestr(app + "_CodeSignature/CodeResources", b"test")
            archive.writestr(app + "embedded.mobileprovision", b"test")

    def request(self, path, login=LOGIN, method="GET", **headers):
        if login:
            headers["Tailscale-User-Login"] = login
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        try:
            connection.request(method, path, headers=headers)
            response = connection.getresponse()
            self.assertIn("no-store", response.headers["Cache-Control"])
            return response.status, response.read()
        finally:
            connection.close()

    def test_install_manifest_and_assets(self):
        self.assertNotEqual(self.url, s.content(self.ipa, "42", ORIGIN)[0])
        code, page = self.request(self.path)
        self.assertEqual(code, 200)
        self.assertIn("Install Sill Voice", page.decode())
        link = urlsplit(html.unescape(re.search('href="([^"]+)"', page.decode())[1]))
        self.assertEqual(link.scheme, "itms-services")
        self.assertEqual(parse_qs(link.query), {"action": ["download-manifest"], "url": [self.url + "manifest.plist"]})
        item = plistlib.loads(self.request(self.path + "manifest.plist")[1])["items"][0]
        self.assertEqual(item["metadata"]["bundle-identifier"], s.BUNDLE)
        self.assertEqual(item["metadata"]["bundle-version"], "42")
        self.assertEqual([a["kind"] for a in item["assets"]], ["software-package", "display-image", "full-size-image"])
        for asset in item["assets"]:
            self.assertTrue(asset["url"].startswith(self.url))
            self.assertEqual(self.request(urlsplit(asset["url"]).path)[0], 200)

    def test_missing_token_wrong_owner_expiration(self):
        for path in ("/", "/manifest.plist", self.path + "../Sill-Voice.ipa",
                     self.path + "Sill-Voice.ipa?cache=1", self.path + "unused"):
            self.assertEqual(self.request(path)[0], 404)
        for login in (None, "another@example.org"):
            for path in self.routes:
                self.assertEqual(self.request(path, login)[0], 404)
        self.expired = True
        for path in self.routes:
            self.assertEqual(self.request(path)[0], 404)

    def test_build_or_app_mismatch(self):
        with self.assertRaises(SystemExit):
            s.content(self.ipa, "43", ORIGIN)
        self.make_ipa("other")
        with self.assertRaises(SystemExit):
            s.content(self.ipa, "42", ORIGIN)

    def test_ipa_is_snapshot_and_supports_ranges(self):
        data = self.ipa.read_bytes()
        self.ipa.write_bytes(b"different")
        path = self.path + "Sill-Voice.ipa"
        self.assertEqual(self.request(path, method="HEAD"), (200, b""))
        self.assertEqual(self.request(path), (200, data))
        self.assertEqual(self.request(path, Range="bytes=3-12"), (206, data[3:13]))
        self.assertEqual(self.request(path, Range="bytes=11-"), (206, data[11:]))
        self.assertEqual(self.request(path, Range="bytes=10-3")[0], 416)


if __name__ == "__main__":
    unittest.main()
