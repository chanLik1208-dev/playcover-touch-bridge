"""Stand-in for host.py in tests/daemon_test.py. Same contract as the real one as far as daemon.py cares:

  env in:  PLAYTOUCH_APP / _INJECT / _HOST / _HEADLESS / _CODEC (+ PLAYTOUCH_APPS, PLAYTOUCH_BUILD_DIR, PLAYTOUCH_SESSION_PORT for the sandbox)
  does:    refuses to start if the game is already running (like host.py), launches the game executable detached, writes
           build/session.json {token}, serves GET /settings (token header) over HTTPS in full mode / HTTP in minimal mode,
           prints the session URL; SIGTERM ends it and leaves the game running (the real host.py does the same).
Also writes build/fake-host-env.json so the test can see what it was started with.
"""
import http.server
import json
import os
from pathlib import Path
import plistlib
import secrets
import signal
import ssl
import subprocess
import sys

apps = Path(os.environ['PLAYTOUCH_APPS'])
build = Path(os.environ['PLAYTOUCH_BUILD_DIR'])
port = int(os.environ['PLAYTOUCH_SESSION_PORT'])
host = os.environ['PLAYTOUCH_HOST']
inject = os.environ.get('PLAYTOUCH_INJECT', 'minimal')
codec = os.environ.get('PLAYTOUCH_CODEC', 'h264')
app = os.environ['PLAYTOUCH_APP']
directory = apps / (app + '.app')
executable = str(directory / plistlib.loads((directory / 'Info.plist').read_bytes())['CFBundleExecutable'])

running = subprocess.run(['/bin/ps', '-axo', 'command='], capture_output=True, text=True).stdout.splitlines()
if any(line.strip() == executable for line in running):
    print(f'先把 {app} 關掉再執行 Start.command，遊戲必須由 bridge 帶著觸控模組啟動。', flush=True)
    sys.exit(1)

token = secrets.token_hex(32)
(build / 'fake-host-env.json').write_text(json.dumps({'app': app, 'inject': inject, 'headless': os.environ.get('PLAYTOUCH_HEADLESS'),
                                                      'codec': os.environ.get('PLAYTOUCH_CODEC'), 'pid': os.getpid()}))
(build / 'session.json').write_text(json.dumps({'token': token}))
subprocess.Popen([executable], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        ok = self.headers.get('X-PlayTouch-Token') == token and self.headers.get('Host') == f'{host}:{port}' and self.path == '/settings'
        body = json.dumps({'settings': {'fps': 60, 'width': 960, 'quality': 45, 'showTouches': True, 'codec': codec}, 'applied': {}, 'inject': inject} if ok else {'error': 'Unauthorized'}).encode()
        self.send_response(200 if ok else 403)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


server = http.server.ThreadingHTTPServer((host, port), Handler)
scheme = 'http'
if inject == 'full':
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(build / 'tls.crt', build / 'tls.key')
    server.socket = context.wrap_socket(server.socket, server_side=True)
    scheme = 'https'
signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(KeyboardInterrupt()))
print(f'\n用 iPhone 相機掃這個 QR\n{scheme}://{host}:{port}/#{token}\n', flush=True)
try:
    server.serve_forever()
except KeyboardInterrupt:
    pass
