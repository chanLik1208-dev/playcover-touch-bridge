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
host.NATIVE_PORT = 19493  # private port: never talk to a real game's touch bridge on 19471
controls = []
native_requests = []      # what the fake touch bridge received (token included, like the real one)
FAKE_KEYBOARD = {'active': True, 'text': 'abc', 'secure': False, 'keyboardType': 7, 'returnKeyType': 9}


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


def fake_native_bridge():
    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(('127.0.0.1', host.NATIVE_PORT))
    server.listen(4)
    while True:
        conn, _ = server.accept()
        with conn:
            req = json.loads(conn.makefile('rb').readline())
            native_requests.append(req)
            reply = {'ok': True, 'windowReady': 1, 'width': 1280, 'height': 720, 'active': [], 'keyboard': FAKE_KEYBOARD}
            if req.get('op') == 'ping':
                reply = {'ok': True, 'nowUs': 123456789, 'ptsBaseUs': 120000000}
            if req.get('op') == 'stats':
                reply = {'ok': True, 'nowUs': 123456789, 'ptsBaseUs': 120000000, 'encoderMs': {'avg': 2.5, 'p95': 3.4, 'max': 9, 'n': 100}, 'captureToSendMs': {'avg': 3.4, 'p95': 4.5, 'max': 20, 'n': 100}, 'encoderFps': 60.0}
            if req.get('op') == 'viewport':
                reply = {'ok': True, 'viewport': {'w': req['w'], 'h': req['h'], 'applied': True}}
                if req.get('w') == 1234:   # stands in for the minimal build's answer
                    reply = {'error': 'viewport needs full mode'}
            if req.get('op') == 'text' and req.get('insert') == 'FAIL':
                reply = {'error': 'No text field is focused'}
            conn.sendall(json.dumps(reply).encode())


threading.Thread(target=fake_native_bridge, daemon=True).start()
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
assert {'fps': 60, 'maxWidth': host.DEFAULT_SETTINGS['width'], 'bitrate': 5000000, 'codec': 'h264'} in controls, controls
# codec setting: validated, forwarded to FrameTap, persisted; a client that omits it keeps the current codec
host.apply_settings({**host.DEFAULT_SETTINGS, 'codec': 'hevc'})
time.sleep(0.2)
assert {'fps': 60, 'maxWidth': host.DEFAULT_SETTINGS['width'], 'bitrate': 20000000, 'codec': 'hevc'} in controls, controls
assert json.loads((host.BUILD / 'stream-settings.json').read_text())['codec'] == 'hevc'
# adaptive quality: any integer bitrate 0..50, {"auto": true} is applied but not saved
saved_before = (host.BUILD / 'stream-settings.json').read_text()
host.apply_settings({**host.DEFAULT_SETTINGS, 'codec': 'hevc', 'bitrate': 18, 'width': 1920, 'auto': True})
time.sleep(0.2)
assert {'fps': 60, 'maxWidth': 1920, 'bitrate': 18000000, 'codec': 'hevc'} in controls, controls
assert (host.BUILD / 'stream-settings.json').read_text() == saved_before, 'auto settings must not be persisted'
assert host.stream_settings['bitrate'] == 18
for bad_bitrate in (-1, 51, 2.5):
    try:
        host.apply_settings({**host.DEFAULT_SETTINGS, 'codec': 'hevc', 'bitrate': bad_bitrate})
        raise SystemExit('bitrate %r should be refused' % bad_bitrate)
    except ValueError:
        pass
host.apply_settings({**host.DEFAULT_SETTINGS, 'codec': 'hevc'})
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


# --- remote keyboard: op "text" through POST /input (same auth / size / origin checks), status.keyboard through /health ---
def post(path, body, token=TOKEN, headers=None):
    c = http.client.HTTPConnection('127.0.0.1', host.PORT, timeout=5)
    raw = body if isinstance(body, bytes) else json.dumps(body).encode()
    c.request('POST', path, raw, {'X-PlayTouch-Token': token, 'Content-Type': 'application/json', **(headers or {})} if token else {})
    r = c.getresponse()
    data = json.loads(r.read() or b'{}')
    c.close()
    return r.status, data


native_requests.clear()
status, data = post('/input', {'op': 'text', 'insert': 'héllo 你好 😀', 'backspace': 3, 'submit': True})
assert status == 200 and data['keyboard'] == FAKE_KEYBOARD, (status, data)
assert native_requests == [{'op': 'text', 'insert': 'héllo 你好 😀', 'backspace': 3, 'submit': True, 'token': TOKEN}], native_requests
native_requests.clear()
status, data = post('/input', {'op': 'text', 'insert': 'x'})   # missing fields default to backspace 0 / submit false
assert status == 200 and native_requests[0] == {'op': 'text', 'insert': 'x', 'backspace': 0, 'submit': False, 'token': TOKEN}, native_requests
native_requests.clear()
status, data = post('/input', {'op': 'text', 'backspace': 512, 'insert': '😀' * 256, 'junk': 'dropped'})   # exactly 512 UTF-16 units
assert status == 200 and 'junk' not in native_requests[0], (status, native_requests)
for bad in ({'op': 'text', 'insert': 'x' * 513}, {'op': 'text', 'insert': '😀' * 257}, {'op': 'text', 'backspace': 513}, {'op': 'text', 'backspace': -1},
            {'op': 'text', 'backspace': 1.5}, {'op': 'text', 'backspace': True}, {'op': 'text', 'insert': 5}, {'op': 'text', 'submit': 1}, {'op': 'text', 'insert': ['a']}):
    native_requests.clear()
    status, data = post('/input', bad)
    assert status == 400 and 'error' in data and not native_requests, (bad, status, data)
status, data = post('/input', {'op': 'text', 'insert': '\ud800'})   # lone surrogate: counted, forwarded or refused, but never a crash
assert status in (200, 400), status
status, data = post('/input', {'op': 'text', 'insert': 'FAIL'})      # the game has no focused text field -> its error comes back as 400
assert status == 400 and data == {'error': 'No text field is focused'}, (status, data)
status, data = post('/input', {'op': 'text', 'insert': 'x'}, token='b' * 64)
assert status == 403, status
status, data = post('/input', {'op': 'text', 'insert': 'x'}, token=None)
assert status == 403, status
status, data = post('/input', {'op': 'text', 'insert': 'x'}, headers={'Origin': 'https://evil.example'})
assert status == 403, status
status, data = post('/input', b'{"op":"text","insert":"' + b'x' * 17000 + b'"}')
assert status == 400, status   # request size cap (16000 bytes) still applies
status, data = post('/input', {'op': 'type'})
assert status == 400, status   # unknown ops are still refused
get_c, h = get('/health')
health = json.loads(h.read())
assert h.status == 200 and health['keyboard'] == FAKE_KEYBOARD, health
print('PASS: text op passthrough (validation, defaults, limits, auth/origin/size, game error -> 400), keyboard state in /health')


# --- adaptive viewport: op "viewport" through POST /input (validated, only w/h forwarded, minimal-mode error is not an error) ---
native_requests.clear()
status, data = post('/input', {'op': 'viewport', 'w': 2622, 'h': 1206, 'junk': 'dropped'})
assert status == 200 and data['viewport'] == {'w': 2622, 'h': 1206, 'applied': True}, (status, data)
assert native_requests == [{'op': 'viewport', 'w': 2622, 'h': 1206, 'token': TOKEN}], native_requests
for ok in ({'w': 200, 'h': 200}, {'w': 8192, 'h': 4096}, {'w': 3000, 'h': 1000}, {'w': 1000, 'h': 3000}):
    status, data = post('/input', {'op': 'viewport', **ok})
    assert status == 200, (ok, status, data)
for bad in ({'w': 199, 'h': 500}, {'w': 8193, 'h': 4000}, {'w': 3001, 'h': 1000}, {'w': 1000, 'h': 3001}, {'w': '2622', 'h': 1206}, {'w': 2622.5, 'h': 1206},
            {'w': True, 'h': 500}, {'w': None, 'h': 500}, {'w': 800}, {}):
    native_requests.clear()
    status, data = post('/input', {'op': 'viewport', **bad})
    assert status == 400 and 'error' in data and not native_requests, (bad, status, data)
status, data = post('/input', {'op': 'viewport', 'w': 1234, 'h': 700})   # the game says "viewport needs full mode": 200, ignored
assert status == 200 and data['ok'] is False and data['ignored'] is True and data['viewport']['applied'] is False, (status, data)
status, data = post('/input', {'op': 'viewport', 'w': 2622, 'h': 1206}, token='b' * 64)
assert status == 403, status
status, data = post('/input', {'op': 'viewport', 'w': 2622, 'h': 1206}, headers={'Origin': 'https://evil.example'})
assert status == 403, status
print('PASS: viewport op passthrough (validation 200..8192 / aspect 1:3..3:1, only w/h forwarded, game error ignored, auth/origin)')


# --- debug overlay endpoints: GET /ping (game clock), GET /stats (host + game + clients), POST /stats (client report) ---
for path in ('/ping', '/stats'):
    c, r = get(path, None)
    assert r.status == 403, (path, r.status)
    c, r = get(path, 'b' * 64)
    assert r.status == 403, (path, r.status)
c, r = get('/ping')
ping = json.loads(r.read())
assert r.status == 200 and ping == {'ok': True, 'nowUs': 123456789, 'ptsBaseUs': 120000000}, (r.status, ping)
assert {'op': 'ping', 'token': TOKEN} in native_requests, native_requests[-3:]
c, r = get('/stats')
stats = json.loads(r.read())
assert r.status == 200 and stats['inject'] == 'full' and stats['game']['encoderMs']['avg'] == 2.5 and stats['clients'] == {}, stats
assert {'viewers', 'relayFps', 'relayKbps', 'packets', 'keyframes'} <= set(stats['host']), stats['host']
report = {'transport': 'HTTPS chunked /stream', 'latencyMs': {'median': 41.0, 'p95': 58.2, 'n': 100, 'errorMs': 2.1}, 'touchMs': {'median': 8, 'p95': 14, 'n': 50}}
status, data = post('/stats', {'id': 'ios-ab12cd', 'stats': report})
assert status == 200 and data == {'ok': True}, (status, data)
c, r = get('/stats')
stats = json.loads(r.read())
assert stats['clients']['ios-ab12cd']['latencyMs'] == report['latencyMs'] and stats['clients']['ios-ab12cd']['ageMs'] < 2000, stats['clients']
for bad in ({'id': '', 'stats': {}}, {'id': 'x' * 33, 'stats': {}}, {'id': 'a b', 'stats': {}}, {'id': '../x', 'stats': {}}, {'id': 'ok', 'stats': 5}, {'id': 'ok'}, {'stats': {}}, [1, 2]):
    status, data = post('/stats', bad)
    assert status == 400, (bad, status, data)
for token in ('b' * 64, None):
    status, data = post('/stats', {'id': 'evil', 'stats': {}}, token=token)
    assert status == 403, (token, status)
status, data = post('/stats', {'id': 'evil', 'stats': {}}, headers={'Origin': 'https://evil.example'})
assert status == 403, status
for i in range(12):
    post('/stats', {'id': f'c{i}', 'stats': {'i': i}})
c, r = get('/stats')
clients = json.loads(r.read())['clients']
assert len(clients) == 8 and 'c11' in clients and 'c0' not in clients, sorted(clients)   # at most 8 clients, the oldest are dropped
assert host.stream.kbps() >= 0
print('PASS: /ping (game clock, auth), /stats (host + game + client reports, auth/origin/validation, 8 clients max)')
sys.stdout.flush()
os._exit(0)   # daemon server threads still hold sockets: skip interpreter teardown (it can abort on a stderr lock)
