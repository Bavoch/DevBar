"""Exercise one project Run, its physical-device watchers and project Stop."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
from urllib.request import urlopen

root = Path(__file__).resolve().parents[1]
binary = os.environ.get("DEVBAR_TEST_BINARY", str(root / "dist/DevBar.app/Contents/MacOS/DevBar"))

with tempfile.TemporaryDirectory(prefix="DevBar full development ") as folder:
    base = Path(folder).resolve()
    project = base / "工作区"
    project.mkdir()
    env = dict(os.environ, DEVBAR_DATA_DIR=str(base / "profile"), DEVBAR_HEADLESS="1")

    def cli(*args, check=True):
        return subprocess.run([binary, *map(str, args)], env=env, text=True, capture_output=True, check=check, timeout=45)

    def until(predicate):
        deadline = time.monotonic() + 40
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(.1)
        raise AssertionError("development flow timed out")

    server = """import http.server, os, pathlib, threading, time
def fail_on_request():
    while not pathlib.Path('fail').exists():
        time.sleep(.05)
    os._exit(9)
threading.Thread(target=fail_on_request, daemon=True).start()
httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), http.server.SimpleHTTPRequestHandler)
pathlib.Path('port').write_text(str(httpd.server_port))
httpd.serve_forever()
"""
    watcher = """import pathlib, time
while True:
    for device in ('phone', 'tablet'):
        pathlib.Path(device + '.received').write_text(pathlib.Path(device + '.source').read_text())
    time.sleep(.05)
"""
    api = project / "services/api"
    api.mkdir(parents=True)
    for directory in [project, api]:
        (directory / "server.py").write_text(server)
        (directory / "index.html").write_text(directory.name)
    (project / "watch.py").write_text(watcher)
    for device in ("phone", "tablet"):
        (project / (device + ".source")).write_text("v1")
    scripts = {"dev": "python3 server.py", "ios:dev:devices": "python3 watch.py",
               "ios:dev:iphone": "exit 97"}
    (project / "package.json").write_text(json.dumps({"scripts": scripts}))
    (api / "package.json").write_text(json.dumps({"scripts": {"dev": "python3 server.py"}}))
    profile = json.loads(cli("--profile-project", project).stdout)
    entry = next(t for t in profile["targets"] if t["id"] == profile["developmentTargetID"])
    assert set(entry["members"]) == {"dev", "ios:dev:devices", "services/api:dev"}, entry
    ident = cli("--add-project", project).stdout.strip()
    # Simulate an existing saved desktop-only selection from before project runs.
    records_path = base / "profile/projects.json"
    records = json.loads(records_path.read_text())
    records[0].update(command="npm run dev", targetID="dev")
    records_path.write_text(json.dumps(records))
    ports = []
    try:
        cli("--start-project", ident)
        until(lambda: all((d / "port").exists() for d in [project, api]) and (project / "tablet.received").exists())
        for directory in [project, api]:
            port = int((directory / "port").read_text())
            ports.append(port)
            assert urlopen(f"http://127.0.0.1:{port}/", timeout=3).read().decode() == directory.name
        assert cli("--start-project", ident, "--target", "dev", check=False).returncode != 0
        for device in ("phone", "tablet"):
            (project / (device + ".source")).write_text("v2")
        until(lambda: all((project / (d + ".received")).read_text() == "v2" for d in ("phone", "tablet")))
    finally:
        cli("--stop-project", ident)
    for port in ports:
        with socket.socket() as probe:
            assert probe.connect_ex(("127.0.0.1", port)) != 0
    for directory in [project, api]:
        (directory / "port").unlink()
    try:
        cli("--start-project", ident)
        until(lambda: all((d / "port").exists() for d in [project, api]))
        ports = [int((d / "port").read_text()) for d in [project, api]]
        (api / "fail").touch()
        def released():
            for port in ports:
                with socket.socket() as probe:
                    if probe.connect_ex(("127.0.0.1", port)) == 0:
                        return False
            return True
        until(released)
        until(lambda: any(json.loads(f.read_text()).get("phase") == "failed" for f in (base / "profile/development").glob("*.json")))
    finally:
        cli("--stop-project", ident, check=False)
    (project / "package.json").write_text(json.dumps({"scripts": {"dev:all": "xcrun simctl boot fixture"}}))
    assert "developmentTargetID" not in json.loads(cli("--profile-project", project).stdout)
    print("PASS: a failed workspace member releases sibling ports; simulator-only project entry stays unselected")
    print("PASS: saved component upgrades to a project run, both endpoints and device watchers update, Stop releases both ports")
