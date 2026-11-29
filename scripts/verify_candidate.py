"""Verify the downloaded Apple Silicon ZIP, first launch and upgrade in an isolated installation."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
archive, previous = (Path(arg).resolve() for arg in sys.argv[1:3])
tag = sys.argv[3]
checksum = Path(str(archive) + ".sha256").read_text().strip().split()
assert checksum == [hashlib.sha256(archive.read_bytes()).hexdigest(), archive.name]
assert archive.name == f"DevBar-{tag.removeprefix('v')}-arm64-adhoc.zip"


def run(*args, **kwargs):
    return subprocess.run(args, text=True, capture_output=True, check=True, timeout=60, **kwargs).stdout.strip()


def wait(check, description):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(.15)
    raise AssertionError(description)


# Filter by the installed bundle's absolute path even if another DevBar is running.
app_control = """
ObjC.import('AppKit')
function run(argv) {
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier('local.devbar.app')
    for (let i = 0; i < apps.count; i++) {
        const app = apps.objectAtIndex(i)
        if (app.bundleURL.path.js === argv[0]) {
            if (argv[1] === 'quit') return String(app.terminate)
            return app.finishedLaunching ? 'ready' : 'launching'
        }
    }
    return 'closed'
}
"""

(ROOT / "work").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix="Downloaded candidate ", dir=ROOT / "work") as folder:
    base = Path(folder)
    installed = base / "Applications" / "DevBar.app"
    restored = base / "download" / "DevBar.app"
    state = base / "profile"
    project = base / "Website"
    installed.parent.mkdir()
    restored.parent.mkdir()
    project.mkdir()
    env = dict(os.environ, DEVBAR_DATA_DIR=str(state), DEVBAR_HEADLESS="1")

    def cli(*args):
        return run(installed / "Contents/MacOS/DevBar", *args, env=env)

    def gui(action="status"):
        return run("/usr/bin/osascript", "-l", "JavaScript", "-e", app_control, str(installed), action)

    def launch():
        run("/usr/bin/open", "-n", "-g", "--env", "DEVBAR_DATA_DIR=" + str(state),
            "--env", "DEVBAR_HEADLESS=1", str(installed))
        wait(lambda: gui() == "ready", "Application did not finish launching at its installed path")

    def quit_app():
        if gui() != "closed":
            assert gui("quit") == "true", "The installed application refused Quit"
            wait(lambda: gui() == "closed", "The installed application did not exit")

    run("ditto", "-x", "-k", archive, restored.parent)
    binary = restored / "Contents/MacOS/DevBar"
    assert run("lipo", "-archs", binary) == "arm64"
    run("codesign", "--verify", "--deep", "--strict", restored)
    signature = subprocess.check_output(["codesign", "-dvv", str(restored)], stderr=subprocess.STDOUT, text=True)
    assert "Signature=adhoc" in signature
    info = plistlib.loads((restored / "Contents/Info.plist").read_bytes())
    assert "v" + info["DevBarReleaseVersion"] == tag
    assert info["CFBundleIdentifier"] == "local.devbar.app"
    assert run(binary, "--version") == f"DevBar {tag[1:]} ({info['CFBundleVersion']})"
    assessment = subprocess.run(["spctl", "--assess", "--type", "execute", "-v", str(restored)],
                                capture_output=True, text=True, timeout=90)
    print(f"Gatekeeper assessment ({assessment.returncode}): {assessment.stderr.strip()}", flush=True)
    print(f"PASS: {tag}, arm64, ZIP SHA-256 {checksum[0]}, strict ad-hoc signature; macOS {run('sw_vers','-productVersion')}", flush=True)

    run("ditto", restored, installed)
    ident = None
    port = None
    try:
        launch()
        assert json.loads(cli("--list-projects")) == []
        quit_app()
        print("PASS: Launch Services opened the downloaded candidate with an empty profile and the app quit normally", flush=True)

        # Start a real website in the previous version. Leave it serving while its
        # manager is closed and replaced, then manage it from the downloaded version.
        shutil.rmtree(installed)
        run("ditto", previous, installed)
        assert "0.16.0" in cli("--version")
        launch()
        (project / "package.json").write_text(json.dumps({"scripts": {"dev:web": "node server.js"}}))
        (project / "server.js").write_text(
            "const fs = require('node:fs');\n"
            "const app = require('node:http').createServer((q,r) => {\n"
            "  r.writeHead(200, {'Content-Type':'text/html'}); r.end('<title>DevBar RC acceptance</title>');\n"
            "});\napp.listen(0, '127.0.0.1', () => fs.writeFileSync('port', String(app.address().port)));\n")
        ident = cli("--add-project", str(project))
        original = json.loads(cli("--list-projects"))
        cli("--start-project", ident)
        port_file = project / "port"
        port = int(wait(lambda: port_file.is_file() and port_file.read_text(), "Website did not start"))
        address = f"http://127.0.0.1:{port}"

        def website():
            with urllib.request.urlopen(address, timeout=3) as response:
                return b"DevBar RC acceptance" in response.read()

        assert website()
        quit_app()
        assert website()
        installed.rename(base / "Previous.app")
        run("ditto", restored, installed)
        launch()
        assert json.loads(cli("--list-projects")) == original
        def ready_entry():
            rows = json.loads(cli("--menu-json"))
            row = next((item for item in rows if item.get("value") == str(project)), None)
            items = row["items"] if row else []
            entry = next((item for item in items if item.get("action") == "openURL:"), None)
            return (row, entry) if entry else None

        # Launch Services readiness precedes discovery of the website's HTTP entry.
        row, entry = wait(ready_entry, "The upgraded manager did not rediscover the website")
        assert urllib.request.urlopen(entry["value"], timeout=3).read() == b"<title>DevBar RC acceptance</title>"
        assert any(item.get("action") == "stopProject:" for item in row["items"])
        cli("--stop-project", ident)
        with socket.socket() as probe:
            assert probe.connect_ex(("127.0.0.1", port)) != 0
        assert json.loads(cli("--list-projects")) == original
        quit_app()
        print("PASS: v0.16.0 upgrade, preserved project and running website, correct Open URL, Stop closed its port, normal Quit", flush=True)
    finally:
        try:
            if ident:
                subprocess.run([installed / "Contents/MacOS/DevBar", "--stop-project", ident],
                               env=env, timeout=45, capture_output=True)
        finally:
            quit_app()
