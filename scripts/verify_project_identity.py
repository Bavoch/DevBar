"""Project identity: preserve saved data and independent apps; consolidate product components."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BINARY = os.environ.get('DEVBAR_TEST_BINARY', str(ROOT / '.build/release/DevBar'))
(ROOT / 'work').mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix='Project identity ', dir=ROOT / 'work') as folder:
    base = Path(folder).resolve()
    state = base / 'state'
    env = dict(os.environ, DEVBAR_HEADLESS='1', DEVBAR_DATA_DIR=str(state))
    product = base / 'product'
    children = [product / 'web', product / 'worker']
    server = '''import http.server, pathlib
server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), http.server.SimpleHTTPRequestHandler)
pathlib.Path('port').write_text(str(server.server_port))
server.serve_forever()
'''
    for directory in [product, *children]:
        directory.mkdir(parents=True, exist_ok=True)
        package = {'name': directory.name, 'scripts': {'dev': 'python3 server.py'}}
        if directory == product:
            package['workspaces'] = ['web', 'worker']
        (directory / 'package.json').write_text(json.dumps(package))
        (directory / 'server.py').write_text(server)
        (directory / 'index.html').write_text('<title>' + directory.name + '</title>')

    def cli(*args, check=True):
        return subprocess.run([BINARY, *map(str, args)], env=env, text=True, capture_output=True, check=check, timeout=50)

    def rows():
        return [r for r in json.loads(cli('--menu-json').stdout) if str(r.get('value', '')).startswith(str(product))]

    def wait(predicate):
        deadline = time.monotonic() + 35
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(.1)
        raise AssertionError('identity flow timed out')

    ids = [cli('--add-project', directory).stdout.strip() for directory in [product, *children]]
    file = state / 'projects.json'
    original = file.read_bytes()
    configs = json.loads(original)
    assert [r['value'] for r in rows()] == [str(product)], rows()
    assert file.read_bytes() == original, 'Consolidation must not delete or rewrite user configurations'
    # Explicit customization, a separate checkout, and a container-only workspace are distinct applications.
    changed = json.loads(original)
    changed[1]['customDevelopmentCommand'] = True
    file.write_text(json.dumps(changed))
    assert {r['value'] for r in rows()} == {str(product), str(children[0])}
    file.write_bytes(original)
    changed = json.loads(original)
    changed[1]['command'] = 'python3 independent.py'
    file.write_text(json.dumps(changed))
    assert {r['value'] for r in rows()} == {str(product), str(children[0])}, 'Legacy custom commands without a flag must remain independent'
    file.write_bytes(original)
    changed = json.loads(original)
    changed[1]['name'] = 'Independent website'
    file.write_text(json.dumps(changed))
    assert {r['value'] for r in rows()} == {str(product), str(children[0])}
    file.write_bytes(original)
    (children[0] / '.git').mkdir()
    assert {r['value'] for r in rows()} == {str(product), str(children[0])}
    (children[0] / '.git').rmdir()
    package_file = product / 'package.json'
    package = package_file.read_bytes()
    for name in ['server.py', 'index.html']:
        (product / name).rename(product / (name + '.held'))
    package_file.write_text(json.dumps({'workspaces': ['web', 'worker']}))
    assert len(rows()) == 3, 'A workspace container must retain independently runnable child apps'
    package_file.write_bytes(package)
    for name in ['server.py', 'index.html']:
        (product / (name + '.held')).rename(product / name)
    print('PASS: default component aliases consolidate; customized, renamed, nested-checkout and independent workspace apps remain distinct', flush=True)
    ports = []
    try:
        for ident, child in zip(ids[1:], children):
            cli('--start-project', ident)
            wait(lambda: (child / 'port').exists())
            ports.append(int((child / 'port').read_text()))
        active = rows()
        assert [r['value'] for r in active] == [str(product)], active
        assert any(i.get('action') == 'stopProject:' for i in active[0]['items']), active
        # A root Stop must consume child receipts as well as observed process identities.
        cli('--stop-project', ids[0])
        def released():
            for port in ports:
                with socket.socket() as probe:
                    if probe.connect_ex(('127.0.0.1', port)) == 0:
                        return False
            return True
        wait(released)
        inactive = rows()
        assert [r['value'] for r in inactive] == [str(product)], inactive
        assert any(i.get('action') == 'startProject:' for i in inactive[0]['items']), inactive
        assert file.read_bytes() == original
        print('PASS: live and stopped products show one row; root Stop closes managed child sessions; saved configuration preserved', flush=True)
        independent = json.loads(original)
        independent[2]['customDevelopmentCommand'] = True
        file.write_text(json.dumps(independent))
        (children[1] / 'port').unlink()
        cli('--start-project', ids[2])
        wait(lambda: (children[1] / 'port').exists())
        independent_port = int((children[1] / 'port').read_text())
        cli('--stop-project', ids[0])
        with socket.socket() as probe:
            assert probe.connect_ex(('127.0.0.1', independent_port)) == 0, 'Product Stop must preserve independently configured child apps'
        print('PASS: product Stop preserves independently configured child processes', flush=True)
    finally:
        file.write_bytes(original)
        for ident in reversed(ids):
            cli('--stop-project', ident, check=False)
        for child in children:
            if (child / 'port').exists():
                port = int((child / 'port').read_text())
                with socket.socket() as probe:
                    assert probe.connect_ex(('127.0.0.1', port)) != 0, f'Temporary port {port} was not released'
        print('PASS: temporary project ports released', flush=True)
