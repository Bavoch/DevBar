"""Exercise entry selection, page rendering and project-level Stop from the packaged binary."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
from urllib.parse import quote, urlsplit
from urllib.request import ProxyHandler, build_opener

root = Path(__file__).resolve().parents[1]
binary = os.environ.get("DEVBAR_TEST_BINARY", str(root / "dist/DevBar.app/Contents/MacOS/DevBar"))
opener = build_opener(ProxyHandler({}))

with tempfile.TemporaryDirectory(prefix="DevBar core flow ") as folder:
    base = Path(folder).resolve()
    env = dict(os.environ, DEVBAR_DATA_DIR=str(base / "profile"), DEVBAR_HEADLESS="1")
    def cli(*args):
        return subprocess.check_output([binary, *map(str, args)], env=env, text=True, timeout=45).strip()

    def row(path):
        return next(item for item in json.loads(cli("--menu-json")) if item.get("value")
                    and item["value"].startswith("/") and Path(item["value"]).resolve() == path)

    def urls(path, expected):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            items = row(path)["items"]
            actions = [entry for item in items for entry in [item, *item["items"]]]
            opened = {entry["value"] for entry in actions if entry.get("action") == "openURL:"}
            if len(opened) == expected:
                return opened
        raise AssertionError((path, opened))

    pages = base / "静态网页"
    pages.mkdir()
    filenames = ["index.html", "报名 #50%.htm"]
    for name in filenames:
        (pages / name).write_text("<title>" + name + "</title>")
    blank = base / "作品资料"
    blank.mkdir()
    cli("--add-project", blank)

    desktop = base / "桌面端只有前端"
    desktop.mkdir()
    (desktop / "node_modules").mkdir()
    (desktop / "package.json").write_text(json.dumps({"scripts": {"dev": "vite"}, "devDependencies": {"electron": "1"}}))
    cli("--add-project", desktop)
    configs = json.loads(cli("--list-projects"))
    config = next(config for config in configs if config["name"] == desktop.name)
    assert config["command"] == ""
    missing = base / "已移走"
    missing.mkdir()
    cli("--add-project", missing, "--command", "npm run dev")
    missing.rmdir()
    menu = json.loads(cli("--menu-json"))
    assert not {str(blank), str(desktop), str(missing)}.intersection(item.get("value") for item in menu)
    assert "editProject:" not in str(menu)
    (blank / "index.html").write_text("<title>Recovered</title>")
    assert any(item.get("action") == "startProject:" for item in row(blank)["items"])
    print("PASS: unavailable entries stay hidden and return when recognized", flush=True)

    workspace = base / "多端工作区"
    mobile = workspace / "apps" / "phone"
    (mobile / "node_modules").mkdir(parents=True)
    (workspace / "package.json").write_text(json.dumps({"workspaces": ["apps/*"]}))
    (mobile / "package.json").write_text(json.dumps({
        "dependencies": {"expo": "1"},
        "scripts": {"start": "expo start", "ios": "expo run:ios", "ios:dev:devices": "zsh devices.sh"}
    }))
    workspace_id = cli("--add-project", workspace)
    saved = next(config for config in json.loads(cli("--list-projects")) if config["id"] == workspace_id)
    assert saved["command"].endswith("npm run ios:dev:devices"), saved
    targets = json.loads(cli("--profile-project", workspace))["targets"]
    assert next(t for t in targets if t["id"] == "apps/phone:ios:dev:devices")["physicalDevice"]

    extension = base / "全新插件工程"
    (extension / "node_modules").mkdir(parents=True)
    (extension / "package.json").write_text(json.dumps({"devDependencies": {"wxt": "1"}, "scripts": {"dev": "wxt"}}))
    extension_id = cli("--add-project", extension)
    saved = next(config for config in json.loads(cli("--list-projects")) if config["id"] == extension_id)
    assert saved["command"] == "npm run dev", saved
    print("PASS: workspace selects physical-device development over the simulator or Metro; WXT needs no previous build")

    ident = cli("--add-project", pages)
    try:
        cli("--start-project", ident)
        first, = urls(pages, 1)
        assert urlsplit(first).path == "/index.html"
        cli("--start-project", ident, "--target", "static:" + filenames[1])
        links = urls(pages, 2)
        assert {urlsplit(link).path for link in links} == {"/" + quote(name) for name in filenames}
        for name in filenames:
            link = next(link for link in links if urlsplit(link).path == "/" + quote(name))
            assert ("<title>" + name + "</title>").encode() in opener.open(link, timeout=3).read()
        (pages / filenames[0]).write_text("<title>修改已生效</title>")
        assert "修改已生效".encode() in opener.open(first, timeout=3).read()
        cli("--stop-project", ident)
        for link in links:
            with socket.socket() as probe:
                assert probe.connect_ex(("127.0.0.1", urlsplit(link).port)) != 0
        assert any(item.get("action") == "startProject:" for item in row(pages)["items"])
        print("PASS: default and concurrent static entries serve the exact page; edits appear and Stop closes both ports")
    finally:
        for name in filenames:
            subprocess.run([binary, "--stop-project", ident, "--target", "static:" + name], env=env, capture_output=True, timeout=45)
