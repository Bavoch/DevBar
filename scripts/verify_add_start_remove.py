"""Exercise add/reveal, early stop and inter-process removal using an isolated web project."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
APP = os.environ.get("DEVBAR_TEST_BINARY", str(ROOT / ".build/release/DevBar"))


def wait_for_open(process, file):
    deadline = time.monotonic() + 20
    while process.poll() is None and time.monotonic() < deadline:
        result = subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(process.pid), "-Fn", str(file)],
                                capture_output=True, text=True)
        if "n" + str(file) in result.stdout.splitlines():
            return
        time.sleep(.05)
    raise AssertionError(f"Process did not wait on {file.name}")


with tempfile.TemporaryDirectory(prefix="Project lifecycle ", dir=ROOT / "work") as folder:
    base = Path(folder)
    project = base / "Slow website"
    project.mkdir()
    state = base / "state"
    env = dict(os.environ, DEVBAR_DATA_DIR=str(state), DEVBAR_HEADLESS="1")
    (project / "package.json").write_text(json.dumps({"scripts": {"dev:web": "node server.js"}}))
    (project / "server.js").write_text("setInterval(() => {}, 1000);\n")

    def cli(*args, check=True):
        result = subprocess.run([APP, *args], env=env, capture_output=True, text=True, timeout=100)
        if check and result.returncode:
            raise AssertionError((args, result.returncode, result.stderr))
        return result

    def begin(*args):
        return subprocess.Popen([APP, *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    queued = []
    try:
        ui = cli("--self-test-added-project", str(project), check=False)
        if ui.returncode != 0:
            for log in state.glob("*.log"):
                print(log.read_text(errors="replace")[-4000:], flush=True)
            raise AssertionError((ui.returncode, ui.stdout, ui.stderr))
        print(ui.stdout.strip(), flush=True)
        ident = json.loads(cli("--list-projects").stdout)[0]["id"]
        cli("--start-project", ident)
        assert cli("--remove-project", ident, check=False).returncode != 0
        cli("--stop-project", ident)
        project_lock = state / "locks" / (hashlib.sha256(str(project).encode()).hexdigest() + ".lock")

        # Hold only the registry lock. Removal already owns the project lock while
        # a different CLI has read its old configuration and is waiting to start.
        with (state / ".lock").open("rb") as registry:
            fcntl.flock(registry, fcntl.LOCK_EX)
            remove = begin("--remove-project", ident)
            queued.append(remove)
            wait_for_open(remove, state / ".lock")
            start = begin("--start-project", ident)
            queued.append(start)
            wait_for_open(start, project_lock)
        assert remove.communicate(timeout=20)[1] == "" and remove.returncode == 0
        _, reason = start.communicate(timeout=20)
        assert start.returncode != 0 and "已移除" in reason, reason
        assert json.loads(cli("--list-projects").stdout) == []
        print("PASS: active runs prevent removal; removal wins against a stale concurrent start")
    finally:
        for process in queued:
            if process.poll() is None:
                process.kill()
                process.wait()
        for row in json.loads(cli("--list-projects").stdout):
            cli("--stop-project", row["id"], check=False)
