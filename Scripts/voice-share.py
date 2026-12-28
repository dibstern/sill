"""Short, interactive Sill Voice installation over a private Tailscale Serve session.

The caller verifies the IPA's code signature, team, profile and phone first.
No files, profiles, keys, permanent listeners or Tailscale settings are written.
"""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import signal
import subprocess
import sys
import time
from urllib.parse import quote
import zipfile

ROOT = Path(__file__).resolve().parent
PORT = "8746"
BUNDLE = "com.dibstern.sillvoice"
LIFETIME = 15 * 60
ENV = dict(os.environ, TAILSCALE_BE_CLI="1")


def cli():
    for path in ("/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                 "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"):
        if Path(path).is_file() and os.access(path, os.X_OK):
            return path
    raise SystemExit("Install and connect Tailscale on this Mac first.")


def report(binary, *args):
    output = subprocess.check_output([binary, *args, "--json"], timeout=8,
                                     stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=ENV)
    value = json.loads(output)
    if value is None and args == ("serve", "status"):
        return {}
    if not isinstance(value, dict):
        raise SystemExit("Could not verify Tailscale status.")
    return value


def identity(status):
    node = status.get("Self") or {}
    host = (node.get("DNSName") or "").lower().rstrip(".")
    if status.get("BackendState") != "Running" or not node.get("Online"):
        raise SystemExit("Connect this Mac to Tailscale and try again.")
    if not ((status.get("CurrentTailnet") or {}).get("MagicDNSEnabled") is True
            and re.fullmatch(r"(?:[a-z0-9][a-z0-9-]{0,62}\.)+ts\.net", host)
            and host in (status.get("CertDomains") or [])):
        raise SystemExit("This option requires MagicDNS and Tailscale HTTPS certificates. "
                         "A certificate publishes the Mac’s DNS name in public certificate logs.")
    login = (status.get("User") or {}).get(str(node.get("UserID")), {}).get("LoginName")
    if not login or node.get("Tags"):
        raise SystemExit("Use a personal Mac and phone signed into the same Tailscale account.")
    return host + ":" + PORT, login


def check_config(config, origin, target=None):
    # serve status --json includes both Serve and Funnel in the root and all
    # foreground sessions. Never change another session or an existing listener.
    found = False
    for group in (config, *(config.get("Foreground") or {}).values()):
        http = group.get("Web") or {}
        tcp = group.get("TCP") or {}
        if any(key.endswith(":" + PORT) and active
               for key, active in (group.get("AllowFunnel") or {}).items()):
            raise SystemExit("Sharing stopped. Funnel is enabled on this port.")
        routes = [key for key in http if key.endswith(":" + PORT)]
        if PORT not in tcp and not routes:
            continue
        if (group is not config and target and not found and routes == [origin]
                and tcp.get(PORT, {}).get("HTTPS") is True
                and http[origin].get("Handlers", {}).get("/", {}).get("Proxy", "").rstrip("/") == target):
            found = True
        else:
            raise SystemExit(f"Tailscale port {PORT} is in use. Existing settings are unchanged.")
    return found


@contextmanager
def private_proxy(binary, origin, local_port):
    check_config(report(binary, "serve", "status"), origin)
    target = f"http://127.0.0.1:{local_port}"
    # Without --bg the CLI owns this temporary Serve session. No 'off' or
    # 'reset' command is necessary, even if another person changes Serve.
    process = subprocess.Popen([binary, "serve", "--https=" + PORT, target], env=ENV,
                               stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        end = time.monotonic() + 25
        while process.poll() is None and time.monotonic() < end:
            if check_config(report(binary, "serve", "status"), origin, target):
                yield process
                return
            time.sleep(0.5)
        raise SystemExit("Could not confirm a private HTTPS listener. Check Tailscale Serve access.")
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def content(ipa, build, origin):
    # Pin all five responses in memory. No request paths map to the filesystem.
    if not re.fullmatch(r"\d{1,10}(?:\.\d{1,10}){0,2}", build, re.ASCII):
        raise SystemExit("Unexpected build number.")
    blob = ipa.read_bytes()
    with zipfile.ZipFile(BytesIO(blob)) as archive:
        app = "Payload/Sill.app/"
        info = plistlib.loads(archive.read(app + "Info.plist"))
        if (info.get("CFBundleIdentifier") != BUNDLE or info.get("CFBundleVersion") != build
                or not archive.getinfo(app + "_CodeSignature/CodeResources").file_size
                or not archive.getinfo(app + "embedded.mobileprovision").file_size):
            raise SystemExit("Share only the verified, signed Sill Voice iPhone export.")
    path = "/" + secrets.token_urlsafe(32) + "/"
    base = "https://" + origin + path
    assets = [{"kind": kind, "url": base + name} for kind, name in (
        ("software-package", "Sill-Voice.ipa"), ("display-image", "Voice57.png"),
        ("full-size-image", "Voice512.png"))]
    metadata = {"bundle-identifier": BUNDLE, "bundle-version": build, "kind": "software", "title": "Sill Voice"}
    manifest = plistlib.dumps({"items": [{"assets": assets, "metadata": metadata}]})
    link = "itms-services://?action=download-manifest&amp;url=" + quote(base + "manifest.plist", safe="")
    page = f"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Install Sill Voice</title><style>
body {{background:#130c38;color:#f6f4ff;font:18px/1.5 system-ui;text-align:center;padding:12vh 5vw}}
img {{width:88px;border-radius:22px}}a {{display:block;max-width:18rem;padding:14px;margin:28px auto;
background:#6ff4df;color:#160b30;border-radius:16px;text-decoration:none;font-weight:650}}
</style><img src="Voice512.png" alt=""><h1>Sill Voice</h1><p>Personal build {build}</p>
<a href="{link}">Install Sill Voice</a>
<p>Confirm Install, then go to the Home Screen. Reopen Sill Voice after installation and check for build {build}.<br>Keep Tailscale connected and the Mac awake.</p></html>"""
    return base, {
        path: ("text/html; charset=utf-8", page.encode()),
        path + "manifest.plist": ("text/xml", manifest),
        path + "Sill-Voice.ipa": ("application/octet-stream", blob),
        **{path + icon: ("image/png", (ROOT / icon).read_bytes()) for icon in ("Voice57.png", "Voice512.png")}
    }


def handler(routes, login, expires):
    class Install(BaseHTTPRequestHandler):
        timeout = 15

        def log_message(self, *args):
            pass  # Neither access logs nor error messages should capture the link.

        def do_HEAD(self):
            self.do_GET()

        def do_GET(self):
            # Serve removes client-supplied identity headers and sets its own
            # for tailnet traffic. Public Funnel requests have no identity.
            route = routes.get(self.path)
            if not route or expires() or self.headers.get_all("Tailscale-User-Login") != [login]:
                self.send_error(404)
                return
            mime, body = route
            total = len(body)
            start, end = 0, total - 1
            if "Range" in self.headers:
                match = re.fullmatch(r"bytes=([0-9]{1,16})-([0-9]{0,16})", self.headers["Range"])
                if not match or int(match[1]) > min(end, int(match[2] or end)):
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{total}")
                    self.end_headers()
                    return
                start, end = int(match[1]), min(end, int(match[2] or end))
                self.send_response(206)
                self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            else:
                self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(end - start + 1))
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
            if self.command == "GET":
                try:
                    self.wfile.write(memoryview(body)[start:end + 1])
                except OSError:
                    pass

        def end_headers(self):
            self.send_header("Cache-Control", "private, no-store")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy", "default-src 'none'; img-src 'self'; "
                             "style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'")
            super().end_headers()
    return Install


def share(ipa, build, *, on_ready=None, cancelled=lambda: False):
    if on_ready is None and not sys.stdout.isatty():
        raise SystemExit("Open this command in Terminal so the private link stays out of logs.")
    binary = cli()
    origin, login = identity(report(binary, "status"))
    url, routes = content(ipa, build, origin)
    # Wall time covers sleep on macOS. Monotonic time bounds clock rollback.
    stop, wall = time.monotonic() + LIFETIME, time.time() + LIFETIME

    def expired():
        return time.monotonic() >= stop or time.time() >= wall

    with ThreadingHTTPServer(("127.0.0.1", 0), handler(routes, login, expired)) as server:
        with private_proxy(binary, origin, server.server_port) as proxy:
            if on_ready:
                on_ready(url + "manifest.plist", int(wall))
            else:
                print("Open this private link in Safari on your iPhone, then tap Install Sill Voice.\n"
                      "Keep both devices on the same Tailscale account. Do not share the link.\n"
                      "Available for up to 15 minutes. Press Control-C to close it sooner.\n\n" + url, flush=True)
            server.timeout = 0.5
            while not expired() and not cancelled():
                if proxy.poll() is not None:
                    raise SystemExit("The Tailscale sharing session ended.")
                server.handle_request()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Use the Sill Voice renewal command to share a verified iPhone app.")
    try:
        signal.signal(signal.SIGHUP, signal.default_int_handler)
        signal.signal(signal.SIGTERM, signal.default_int_handler)
        share(Path(sys.argv[1]), sys.argv[2])
    except KeyboardInterrupt:
        pass
    except (OSError, KeyError, ValueError, AttributeError, TypeError, subprocess.SubprocessError,
            zipfile.BadZipFile, plistlib.InvalidFileException):
        raise SystemExit("Could not start private sharing. Check Tailscale, the app export and both icons.")
    print("Private sharing closed.")
