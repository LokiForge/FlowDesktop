"""Exercise the shared worker with a real local engine and a fake macOS preferences host."""
import base64
import json
import pathlib
import shutil
import socket
import subprocess
import tempfile
import sys

root = pathlib.Path(__file__).resolve().parents[1]
if sys.platform != "darwin":
    raise SystemExit("This isolated test requires the macOS bridge build.")
fixture = """#!/usr/bin/env python3
import json, pathlib, sys
marker = pathlib.Path(__file__).with_name("proxy-port")
for line in sys.stdin:
    msg = json.loads(line)
    if msg['method'] == 'proxy-on':
        marker.write_text(str(msg['data']))
    elif msg['method'] == 'proxy-off':
        marker.unlink(missing_ok=True)
    elif msg['method'] == 'proxy-check':
        assert marker.read_text() == str(msg['data'])
    else:
        raise ValueError(msg['method'])
    print('{"data":true}', flush=True)
"""
with tempfile.TemporaryDirectory() as d:
    # Never run the actual preferences host in this check.
    contents = pathlib.Path(d)
    folder = contents / 'MacOS'
    folder.mkdir()
    host = folder / 'VeyKiteHost'
    host.write_text(fixture)
    host.chmod(0o700)
    binary = folder / 'VeyKite'
    shutil.copy2(root / 'dist/VeyKite.app/Contents/MacOS/VeyKite', binary)
    (contents / 'Resources').mkdir()
    (contents / 'Resources/Service').symlink_to(root / 'dist/VeyKite.app/Contents/Resources/Service')
    marker = folder / 'proxy-port'
    feed = base64.b64encode(b'{"proxies":[{"name":"Loop","type":"direct"}]}').decode()
    for explicit in [True, False]:
        with subprocess.Popen([binary, '--system-worker'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True, encoding="utf-8") as child:
            def call(method, data=None):
                print(json.dumps(dict(method=method, data=data)), file=child.stdin, flush=True)
                reply = json.loads(child.stdout.readline())
                assert 'error' not in reply, reply
                return reply['data']

            plan = dict(sources=[feed], selection="Loop", page=dict(name="绕过大陆", mode="绕过大陆", rules=[]))
            assert call('start', plan)['selection'] == "Loop"
            port = int(marker.read_text())
            assert 1024 <= port <= 65535
            assert 'activity' in call('sample')
            plan['page']['mode'] = '直连'
            assert call('start', plan)['selection'] == 'Loop'
            assert int(marker.read_text()) == port
            call('select', 'Loop')
            if explicit:
                assert call('stop')
            child.stdin.close()
            assert child.wait(timeout=10) == 0
        assert not marker.exists()
        with socket.socket() as s:
            assert s.connect_ex(('127.0.0.1', port)) != 0
        print('PASS system proxy cleanup on', 'stop' if explicit else 'parent EOF')
