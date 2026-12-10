"""host.py full-mode relay test with a fake FrameTap server (no game, no Metal). Run: python3 tests/host_relay_test.py"""
import http.client
import json
import os
import socket
import ssl
import struct
import sys
import tempfile
import threading
import time
from pathlib import Path

os.environ['PLAYTOUCH_INJECT'] = 'full'
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import host  # noqa: E402

TOKEN = 'a' * 64
host.TOKEN = TOKEN
host.BUILD = Path(tempfile.mkdtemp())
host.VIDEO_PORT = 19492   # private port: never talk to a real game's FrameTap on 19472
controls = []


def packet(ptype, pts, payload):
    return struct.pack('!IBQ', 9 + len(payload), ptype, pts) + payload


def fake_game():
    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(('127.0.0.1', host.VIDEO_PORT))
    server.listen(2)
    conn, _ = server.accept()
    reader = conn.makefile('rb')
    assert json.loads(reader.readline())['token'] == TOKEN
    threading.Thread(target=lambda: [controls.append(json.loads(line)) for line in reader], daemon=True).start()
    n = 0
    while True:
        if n % 30 == 0:
            conn.sendall(packet(0, n, b'\0\0\0\1gB') + packet(1, n, b'\0\0\0\1e' + bytes([n // 30])))
        else:
            conn.sendall(packet(2, n, b'\0\0\0\1A' + bytes([n % 256])))
        n += 1
        time.sleep(0.01)


threading.Thread(target=fake_game, daemon=True).start()
threading.Thread(target=host.stream.run, daemon=True).start()
server = host.http.server.ThreadingHTTPServer(('127.0.0.1', 0), host.Handler)
server.daemon_threads = True
host.PORT = server.server_address[1]
host.LAN_IP = '127.0.0.1'
threading.Thread(target=server.serve_forever, daemon=True).start()
time.sleep(0.5)


def get(path, token=TOKEN):
    c = http.client.HTTPConnection('127.0.0.1', host.PORT, timeout=5)
    c.request('GET', path, headers={'X-PlayTouch-Token': token} if token else {})
    return c, c.getresponse()


c, r = get('/stream', None)
assert r.status == 403, r.status
c, r = get('/stream', 'b' * 64)
assert r.status == 403, r.status
c, r = get('/stream')
assert r.status == 200 and r.getheader('Transfer-Encoding') == 'chunked'
types = []
for _ in range(40):
    head = r.read(4)
    size, = struct.unpack('!I', head)
    body = r.read(size)
    types.append(body[0])
assert types[0] == 0, types[:3]          # config first, then a keyframe, no delta before it
assert [t for t in types if t != 0][0] == 1, types[:4]
assert 2 in types and types.count(0) >= 1
assert {'active': True, 'keyframe': True} in controls, controls
r.close()
c.close()
time.sleep(0.5)
get_c, h = get('/health')
print('health status', h.status)
assert {'active': False} in controls, controls   # last viewer left -> game stops encoding
host.stream_settings = host.validate_settings({**host.DEFAULT_SETTINGS, 'quality': 50})
host.apply_settings(host.stream_settings)
time.sleep(0.2)
assert {'fps': 60, 'maxWidth': 960, 'bitrate': 5000000, 'codec': 'h264'} in controls, controls
# codec setting: validated, forwarded to FrameTap, persisted; a client that omits it keeps the current codec
host.apply_settings({**host.DEFAULT_SETTINGS, 'codec': 'hevc'})
time.sleep(0.2)
assert {'fps': 60, 'maxWidth': 960, 'bitrate': 4500000, 'codec': 'hevc'} in controls, controls
assert json.loads((host.BUILD / 'stream-settings.json').read_text())['codec'] == 'hevc'
older = {k: v for k, v in host.DEFAULT_SETTINGS.items() if k != 'codec'}
assert host.apply_settings(older)['codec'] == 'hevc'
for bad in ('av1', '', 5, None):
    try:
        host.validate_settings({**host.DEFAULT_SETTINGS, 'codec': bad})
        raise SystemExit(f'codec {bad!r} should be rejected')
    except ValueError:
        pass
host.apply_settings({**host.DEFAULT_SETTINGS, 'codec': 'h264'})
print('PASS: relay framing, auth, keyframe-on-connect, idle pause, settings mapping, codec setting')
