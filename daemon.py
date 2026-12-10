#!/usr/bin/env python3
"""Always-on Mac side of PlayTouch: the game library for the iPhone app. No dependencies.

  python3 daemon.py            serve on the LAN (HTTPS, port 19469, host.py's self-signed cert)
  python3 daemon.py --pair     print + save a QR code the app scans once   (--rotate = new secret, old pairings stop working)

Authenticated endpoints (header X-PlayTouch-Pair: <pairing secret>, build/daemon.json, mode 0600):
  GET  /games         [{bundleId, name, version, iconURL}] for every *.app in PlayCover's Applications folder
  GET  /icon/<id>     PNG icon of that app (CgBI-crushed iOS PNGs are converted with sips)
  GET  /session       {running, bundleId, url, token, inject, headless, codec} or {running: false}
  POST /start         {bundleId, inject, headless, codec[, fps][, restart]} -> starts host.py (one game at a time), returns the session
  POST /stop          stops host.py (SIGTERM, SIGKILL after 5 s) and quits the game it launched (SIGTERM)

A host.py that is already running (build/session.json + its port answers) is adopted, so a session started by hand or
before a daemon restart keeps working. The daemon only ever stops what /stop (or /start of another game) asks it to.
"""
import hmac
import http.client
import http.server
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import signal
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
from collections import deque
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent
BUILD = Path(os.environ.get('PLAYTOUCH_BUILD_DIR') or ROOT / 'build')
APPS = Path(os.environ.get('PLAYTOUCH_APPS') or Path.home() / 'Library/Containers/io.playcover.PlayCover/Applications')
HOST_SCRIPT = Path(os.environ.get('PLAYTOUCH_HOST_SCRIPT') or ROOT / 'host.py')
PORT = int(os.environ.get('PLAYTOUCH_DAEMON_PORT') or 19469)
SESSION_PORT = int(os.environ.get('PLAYTOUCH_SESSION_PORT') or 19470)   # where host.py listens (host.py hard-codes 19470)
LAN_IP = '127.0.0.1'
START_TIMEOUT = 150   # host.py may compile its dylib and waits up to 60 s for the game window
BUNDLE_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$')
TOKEN_RE = re.compile(r'^[A-Za-z0-9_-]{8,256}$')
URL_RE = re.compile(r'(https?)://[^\s/]+/#([A-Za-z0-9_-]{8,256})')
SECRET_PARAM = 'pair'
INJECTS = ('minimal', 'full')
CODECS = ('h264', 'hevc')
PLIST_ICON_KEYS = ('CFBundleIcons', 'CFBundleIcons~ipad')


def log(message):
    print(time.strftime('%H:%M:%S ') + message, flush=True)   # never pass tokens / secrets / session URLs in here


def lan_ip():
    # same detection as host.py: the interface of the default route; nothing is sent
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(('192.168.0.1', 9))
            return s.getsockname()[0]
        except OSError:
            return '127.0.0.1'


# ---------------------------------------------------------------- pairing secret

class Secret:
    """build/daemon.json {"secret": ...}, mode 0600. Re-read when the file changes so --rotate needs no restart."""

    def __init__(self):
        self.path = BUILD / 'daemon.json'
        self.lock = threading.Lock()
        self.stamp = None
        self.value = ''

    def create(self, rotate=False):
        BUILD.mkdir(parents=True, exist_ok=True)
        with self.lock:
            if self.path.exists() and not rotate:
                return self.get_locked()
            value = secrets.token_hex(32)
            tmp = self.path.with_suffix('.tmp')
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, 'w') as handle:
                handle.write(json.dumps({'secret': value}))
            os.replace(tmp, self.path)
            self.path.chmod(0o600)
            self.stamp = None
            return self.get_locked()

    def get_locked(self):
        try:
            stat = self.path.stat()
            key = (stat.st_mtime_ns, stat.st_size)
            if key != self.stamp:
                data = json.loads(self.path.read_text())
                value = data.get('secret', '')
                self.value = value if isinstance(value, str) and TOKEN_RE.match(value) else ''
                self.stamp = key
        except (OSError, ValueError):
            self.value = ''
            self.stamp = None
        return self.value

    def get(self):
        with self.lock:
            return self.get_locked()


secret = Secret()


class AuthLimiter:
    """Failed authentication: 5 per client address per minute locks that address for a minute; 60 per minute overall locks everyone."""
    MAX_FAIL, WINDOW, LOCK, GLOBAL_MAX = int(os.environ.get('PLAYTOUCH_DAEMON_MAXFAIL') or 5), 60.0, 60.0, 60

    def __init__(self):
        self.lock = threading.Lock()
        self.fails = {}
        self.locked_until = {}
        self.all_fails = deque()
        self.global_until = 0.0

    def retry_after(self, ip):
        now = time.monotonic()
        with self.lock:
            return max(0, int(max(self.locked_until.get(ip, 0), self.global_until) - now + 0.999))

    def fail(self, ip):
        now = time.monotonic()
        with self.lock:
            recent = [t for t in self.fails.get(ip, []) if now - t < self.WINDOW] + [now]
            self.fails[ip] = recent
            if len(recent) >= self.MAX_FAIL:
                self.locked_until[ip] = now + self.LOCK
                self.fails[ip] = []
            self.all_fails.append(now)
            while self.all_fails and now - self.all_fails[0] > self.WINDOW:
                self.all_fails.popleft()
            if len(self.all_fails) >= self.GLOBAL_MAX:
                self.global_until = now + self.LOCK
            if len(self.fails) > 1000:   # bounded memory under a flood from many addresses
                self.fails = {k: v for k, v in self.fails.items() if v}
                self.locked_until = {k: v for k, v in self.locked_until.items() if v > now}

    def ok(self, ip):
        with self.lock:
            self.fails.pop(ip, None)


limiter = AuthLimiter()


# ---------------------------------------------------------------- the PlayCover library

def png_width(path):
    """Width from the IHDR chunk. Also works for CgBI-crushed iOS PNGs, which have an extra chunk before IHDR."""
    try:
        with open(path, 'rb') as handle:
            if handle.read(8) != b'\x89PNG\r\n\x1a\n':
                return 0
            for _ in range(4):
                head = handle.read(8)
                if len(head) < 8:
                    return 0
                length, kind = struct.unpack('!I4s', head)
                if kind == b'IHDR':
                    return struct.unpack('!I', handle.read(4))[0]
                handle.seek(length + 4, 1)
    except (OSError, struct.error):
        pass
    return 0


def icon_names(info):
    names = []
    for key in PLIST_ICON_KEYS:
        icons = info.get(key)
        primary = icons.get('CFBundlePrimaryIcon') if isinstance(icons, dict) else None
        if isinstance(primary, dict):
            names += primary.get('CFBundleIconFiles') or []
            names.append(primary.get('CFBundleIconName'))
        elif isinstance(primary, str):
            names.append(primary)
    names += info.get('CFBundleIconFiles') or []
    names.append(info.get('CFBundleIconFile'))
    return [n for n in names if isinstance(n, str) and n]


def find_icon(app_dir, info):
    """Largest PNG in the bundle root that belongs to the declared icon names (or looks like an icon)."""
    try:
        pngs = [p for p in app_dir.iterdir() if p.suffix.lower() == '.png' and p.is_file() and p.resolve().parent == app_dir.resolve()]
    except OSError:
        return None
    names = icon_names(info)
    chosen = [p for p in pngs if any(p.name.startswith(n) for n in names)] or [p for p in pngs if re.search('icon', p.name, re.I)]
    chosen = [p for p in chosen if png_width(p) > 0]
    return max(chosen, key=png_width) if chosen else None


class Game:
    def __init__(self, directory):
        self.directory = directory
        self.id = directory.stem   # PlayCover names the folder <bundle id>.app, and host.py's PLAYTOUCH_APP matches this name
        with open(directory / 'Info.plist', 'rb') as handle:
            self.info = plistlib.load(handle)
        self.name = str(self.info.get('CFBundleDisplayName') or self.info.get('CFBundleName') or self.id)
        self.version = str(self.info.get('CFBundleShortVersionString') or self.info.get('CFBundleVersion') or '')
        executable = self.info.get('CFBundleExecutable')
        self.executable = str(directory / executable) if isinstance(executable, str) and '/' not in executable else None

    def public(self):
        return {'bundleId': self.id, 'name': self.name, 'version': self.version, 'iconURL': '/icon/' + self.id}


def scan_games():
    games = {}
    try:
        entries = sorted(APPS.glob('*.app'))
    except OSError:
        return games
    for directory in entries:
        if not directory.is_dir() or not BUNDLE_RE.match(directory.stem):
            continue
        try:
            games[directory.stem] = Game(directory)
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue   # half-installed or unreadable app: skip it
    return games


icon_lock = threading.Lock()


def icon_png(game):
    """PNG bytes for the game's icon, converted (and cached under build/icons) with sips so CgBI PNGs become normal ones."""
    source = find_icon(game.directory, game.info)
    if source is None:
        return None
    cache_dir = BUILD / 'icons'
    cache = cache_dir / (game.id + '.png')
    with icon_lock:
        cache_dir.mkdir(parents=True, exist_ok=True)
        if not cache.exists() or cache.stat().st_mtime < source.stat().st_mtime:
            tmp = cache_dir / (game.id + '.tmp.png')
            result = subprocess.run(['/usr/bin/sips', '-s', 'format', 'png', str(source), '--out', str(tmp)], capture_output=True, timeout=20)
            if result.returncode != 0 or not tmp.exists():
                return None
            os.replace(tmp, cache)
        return cache.read_bytes()


# ---------------------------------------------------------------- processes

def ps_table():
    out = subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True, timeout=10).stdout
    rows = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(' ')
        if pid.isdigit():
            rows.append((int(pid), command.strip()))
    return rows


def game_pids(game):
    """Processes whose executable is this PlayCover app's executable."""
    if not game.executable:
        return []
    return [pid for pid, command in ps_table() if command == game.executable or command.startswith(game.executable + ' ')]


def pid_alive(pid):
    out = subprocess.run(['/bin/ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True, timeout=5).stdout.strip()
    return bool(out) and not out.startswith('Z')   # a zombie has already exited


def wait_gone(pids, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if not any(pid_alive(pid) for pid in pids):
            return True
        time.sleep(0.1)
    return not any(pid_alive(pid) for pid in pids)


def send_signal(pid, sig):
    try:
        os.kill(pid, sig)
    except (ProcessLookupError, PermissionError):
        pass


def listener_pid(port):
    out = subprocess.run(['/usr/sbin/lsof', '-nP', f'-iTCP:{port}', '-sTCP:LISTEN', '-t'], capture_output=True, text=True, timeout=10).stdout.split()
    return int(out[0]) if out and out[0].isdigit() else None


def process_env(pid, name):
    """Best effort: one variable from another process of the same user (ps eww). None when it cannot be read."""
    out = subprocess.run(['/bin/ps', 'eww', '-o', 'command=', '-p', str(pid)], capture_output=True, text=True, timeout=5).stdout
    found = re.search(r'(?:^|\s)' + re.escape(name) + r'=(\S*)', out)
    return found.group(1) if found else None


def redact(text):
    return re.sub(r'#[A-Za-z0-9_-]{8,}', '#<token>', text)


# ---------------------------------------------------------------- host.py sessions

def probe_host(token):
    """Is a host.py answering on SESSION_PORT with this token? -> {scheme, inject, codec} or None."""
    for scheme in ('https', 'http'):
        try:
            if scheme == 'https':
                context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
                context.check_hostname = False
                context.verify_mode = ssl.CERT_NONE
                conn = http.client.HTTPSConnection(LAN_IP, SESSION_PORT, timeout=3, context=context)
            else:
                conn = http.client.HTTPConnection(LAN_IP, SESSION_PORT, timeout=3)
            try:
                conn.request('GET', '/settings', headers={'X-PlayTouch-Token': token})
                response = conn.getresponse()
                body = response.read(65536)
            finally:
                conn.close()
            if response.status == 200:
                data = json.loads(body)
                settings = data.get('settings') if isinstance(data, dict) else None
                codec = settings.get('codec') if isinstance(settings, dict) else None
                inject = data.get('inject') if isinstance(data.get('inject'), str) else None
                return {'scheme': scheme, 'inject': inject, 'codec': codec if codec in CODECS else 'h264'}
        except (OSError, ValueError, http.client.HTTPException):
            continue
    return None


class Managed:
    """A host.py this daemon started."""

    def __init__(self, process, game, inject, headless, codec, scheme, token):
        self.process, self.game = process, game
        self.inject, self.headless, self.codec = inject, headless, codec
        self.scheme, self.token = scheme, token


class Sessions:
    def __init__(self):
        self.state = threading.Lock()   # protects `managed` / `starting`
        self.op = threading.Lock()      # one start/stop at a time
        self.abort = threading.Event()  # /stop while a start is waiting for host.py
        self.managed = None
        self.starting = False

    # -- reading
    def adopted(self):
        try:
            token = json.loads((BUILD / 'session.json').read_text()).get('token', '')
        except (OSError, ValueError, AttributeError):
            return None
        if not isinstance(token, str) or not TOKEN_RE.match(token):
            return None
        info = probe_host(token)
        if info is None:
            return None
        game = None
        for candidate in scan_games().values():
            if game_pids(candidate):
                game = candidate
                break
        headless = None
        if info['inject'] == 'full' and game:
            pids = game_pids(game)
            value = process_env(pids[0], 'PLAYTOUCH_HEADLESS') if pids else None
            headless = None if value is None else value == '1'
        elif info['inject'] == 'minimal':
            headless = False
        return {'scheme': info['scheme'], 'token': token, 'inject': info['inject'], 'codec': info['codec'], 'headless': headless, 'game': game}

    def current(self):
        """The running session as a dict (or None), plus whether this daemon started it."""
        with self.state:
            managed = self.managed
            if managed and managed.process.poll() is not None:
                self.managed = managed = None   # host.py ended by itself
        if managed:
            return {'bundleId': managed.game.id, 'name': managed.game.name, 'url': f'{managed.scheme}://{LAN_IP}:{SESSION_PORT}/#{managed.token}',
                    'token': managed.token, 'inject': managed.inject, 'headless': managed.headless, 'codec': managed.codec, 'adopted': False}
        found = self.adopted()
        if found is None:
            return None
        game = found['game']
        return {'bundleId': game.id if game else None, 'name': game.name if game else None,
                'url': f"{found['scheme']}://{LAN_IP}:{SESSION_PORT}/#{found['token']}", 'token': found['token'], 'inject': found['inject'],
                'headless': found['headless'], 'codec': found['codec'], 'adopted': True}

    def describe(self):
        current = self.current()
        if current is None:
            return {'running': False, 'starting': self.starting}
        return {'running': True, 'starting': self.starting, **current}

    # -- stopping
    def stop_locked(self):
        """Stop host.py and the game it launched. Returns what happened."""
        result = {'hostStopped': False, 'gameQuit': False}
        with self.state:
            managed, self.managed = self.managed, None
        game = managed.game if managed else None
        host_pids = []
        if managed and managed.process.poll() is None:
            host_pids = [managed.process.pid]
        elif not managed:
            found = self.adopted()
            if found:
                game = found['game']
                pid = listener_pid(SESSION_PORT)
                if pid:
                    host_pids = [pid]
        for pid in host_pids:
            send_signal(pid, signal.SIGTERM)
        if managed and host_pids:
            try:
                managed.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                managed.process.kill()
                managed.process.wait(timeout=5)
        elif host_pids and not wait_gone(host_pids, 5):
            for pid in host_pids:
                send_signal(pid, signal.SIGKILL)
            wait_gone(host_pids, 5)
        result['hostStopped'] = bool(host_pids)
        if game:
            pids = game_pids(game)
            for pid in pids:
                send_signal(pid, signal.SIGTERM)
            result['gameQuit'] = bool(pids) and wait_gone(pids, 10)
            if pids and not result['gameQuit']:
                log(f'{game.id}: still running 10 s after SIGTERM')
        return result

    def stop(self):
        self.abort.set()   # lets a start that is still waiting for host.py give up
        with self.op:
            self.abort.clear()
            result = self.stop_locked()
        log(f"stop: host={'stopped' if result['hostStopped'] else 'none'} game={'quit' if result['gameQuit'] else 'none'}")
        return result

    # -- starting
    def start(self, game, inject, headless, codec, restart, fps=0):
        if not self.op.acquire(blocking=False):
            raise Busy('Another start or stop is in progress')
        try:
            self.abort.clear()
            existing = self.current()
            if existing and not restart and existing['bundleId'] == game.id and existing['inject'] == inject \
                    and (inject == 'minimal' or existing['headless'] in (headless, None)):
                return {'running': True, 'starting': False, 'reused': True, **existing}
            if existing:
                self.stop_locked()
            with self.state:
                self.starting = True
            try:
                managed = self.spawn(game, inject, headless, codec, fps)
            finally:
                with self.state:
                    self.starting = False
            with self.state:
                self.managed = managed
            log(f'start: {game.id} inject={inject} headless={headless} codec={codec}')
            return {'running': True, 'starting': False, 'reused': False, **self.current()}
        finally:
            self.op.release()

    def spawn(self, game, inject, headless, codec, fps=0):
        env = {key: value for key, value in os.environ.items() if key not in ('PLAYTOUCH_HEADLESS', 'PLAYTOUCH_CODEC', 'PLAYTOUCH_FPS', 'PLAYTOUCH_TOKEN')}
        env.update({'PLAYTOUCH_APP': game.id, 'PLAYTOUCH_INJECT': inject, 'PLAYTOUCH_HOST': LAN_IP, 'PYTHONUNBUFFERED': '1'})
        if inject == 'full':
            env['PLAYTOUCH_HEADLESS'] = '1' if headless else '0'
            env['PLAYTOUCH_CODEC'] = codec
            if fps:
                env['PLAYTOUCH_FPS'] = str(fps)   # 120 makes host.py create the virtual display before the game launches
        BUILD.mkdir(parents=True, exist_ok=True)
        log_path = BUILD / 'host-daemon.log'
        # host.py's output has the session URL (token) in it: keep the file private and wipe it once the URL has been read.
        fd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        os.fchmod(fd, 0o600)
        start_offset = os.fstat(fd).st_size
        was_running = bool(game_pids(game))   # a game that was already open is not ours to quit if the start fails
        process = subprocess.Popen([sys.executable, '-u', str(HOST_SCRIPT)], env=env, cwd=str(ROOT), stdin=subprocess.DEVNULL,
                                   stdout=fd, stderr=fd, start_new_session=True)
        os.close(fd)
        deadline = time.monotonic() + START_TIMEOUT
        try:
            while True:
                text = read_from(log_path, start_offset)
                found = URL_RE.search(text)
                if found:
                    with open(log_path, 'r+b') as handle:
                        handle.truncate(0)
                        handle.write(b'(host.py output cleared after start: it contains the session token)\n')
                    return Managed(process, game, inject, headless, codec, found.group(1), found.group(2))
                if process.poll() is not None:
                    raise StartFailed(redact(text).strip()[-600:] or f'host.py exited with code {process.returncode}')
                if self.abort.is_set():
                    raise StartFailed('Cancelled')
                if time.monotonic() > deadline:
                    raise StartFailed('Timed out waiting for host.py (see build/game.log)')
                time.sleep(0.25)
        except BaseException:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
            if not was_running:   # host.py may have launched the game before the start failed or was cancelled
                for pid in game_pids(game):
                    send_signal(pid, signal.SIGTERM)
            raise


def read_from(path, offset):
    try:
        with open(path, 'rb') as handle:
            handle.seek(offset)
            return handle.read(65536).decode('utf-8', 'replace')
    except OSError:
        return ''


class Busy(Exception):
    pass


class StartFailed(Exception):
    pass


sessions = Sessions()


# ---------------------------------------------------------------- HTTP

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def finish_log(self, code):
        shown = re.sub(r'[^\x20-\x7e]', '?', self.path.split('?')[0])[:80]
        log(f'{self.client_address[0]} {self.command} {shown} -> {code}')

    def reply(self, code, body, content_type='application/json', extra=None):
        if not isinstance(body, bytes):
            body = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)
        self.finish_log(code)

    def authorized(self):
        ip = self.client_address[0]
        wait = limiter.retry_after(ip)
        if wait:
            self.close_connection = True
            self.reply(429, {'error': 'Too many failed attempts'}, extra={'Retry-After': str(wait)})
            return False
        given, wanted = self.headers.get('X-PlayTouch-Pair', ''), secret.get()
        if wanted and given and hmac.compare_digest(given.encode(), wanted.encode()):
            limiter.ok(ip)
            return True
        limiter.fail(ip)
        self.close_connection = True
        self.reply(403, {'error': 'Unauthorized'})
        return False

    def do_GET(self):
        if not self.authorized():
            return
        path = urlsplit(self.path).path
        try:
            if path == '/games':
                return self.reply(200, [game.public() for game in sorted(scan_games().values(), key=lambda g: g.name.lower())])
            if path.startswith('/icon/'):
                game = scan_games().get(path[len('/icon/'):])   # only ids that exist as folders in the Applications dir; no path is ever built from the request
                if game is None:
                    return self.reply(404, {'error': 'Unknown game'})
                png = icon_png(game)
                if png is None:
                    return self.reply(404, {'error': 'No icon'})
                return self.reply(200, png, 'image/png', {'Cache-Control': 'private, max-age=600'})
            if path == '/session':
                return self.reply(200, sessions.describe())
        except (OSError, subprocess.SubprocessError) as error:
            return self.reply(500, {'error': error.__class__.__name__})
        return self.reply(404, {'error': 'Not found'})

    def do_POST(self):
        if not self.authorized():
            return
        path = urlsplit(self.path).path
        try:
            count = int(self.headers.get('Content-Length') or 0)
            if not 0 <= count <= 4096:
                raise ValueError('Invalid request size')
            req = json.loads(self.rfile.read(count) or b'{}')
            if not isinstance(req, dict):
                raise ValueError('Expected a JSON object')
            if path == '/stop':
                return self.reply(200, {'ok': True, **sessions.stop(), 'running': False})
            if path == '/start':
                return self.start(req)
        except (ValueError, UnicodeDecodeError) as error:
            self.close_connection = True
            return self.reply(400, {'error': str(error)})
        except (OSError, subprocess.SubprocessError) as error:
            return self.reply(500, {'error': error.__class__.__name__})
        return self.reply(404, {'error': 'Not found'})

    def start(self, req):
        bundle = req.get('bundleId')
        inject, headless, codec, restart = req.get('inject', 'minimal'), req.get('headless', True), req.get('codec', 'h264'), req.get('restart', False)
        fps = req.get('fps', 0)   # 0 = keep the saved stream setting; 60 / 120 = start the game with that fps
        if not isinstance(bundle, str) or not BUNDLE_RE.match(bundle):
            raise ValueError('Invalid bundleId')
        if inject not in INJECTS or codec not in CODECS or type(headless) is not bool or type(restart) is not bool \
                or type(fps) is not int or fps not in (0, 60, 120):
            raise ValueError('Invalid options')
        game = scan_games().get(bundle)
        if game is None:
            return self.reply(404, {'error': 'Unknown game'})
        if inject == 'minimal':
            headless = False   # headless only exists in full mode
        try:
            return self.reply(200, sessions.start(game, inject, headless, codec, restart, fps))
        except Busy as error:
            return self.reply(409, {'error': str(error)})
        except StartFailed as error:
            return self.reply(409, {'error': str(error)})


def make_server():
    context = host_module().ensure_cert()

    class Server(http.server.ThreadingHTTPServer):
        def get_request(self):
            connection, address = super().get_request()
            connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            connection.settimeout(200)   # /start can take a while
            return connection, address

        def finish_request(self, request, client_address):
            try:   # handshake in the worker thread so a stalled client cannot block accept()
                request.settimeout(10)
                request = context.wrap_socket(request, server_side=True)
                request.settimeout(200)
            except (ssl.SSLError, OSError):
                return
            self.RequestHandlerClass(request, client_address, self)

    server = Server((LAN_IP, PORT), Handler)
    server.daemon_threads = True
    return server


def host_module():
    """host.py's certificate code (same files, same marker), without running anything of it."""
    saved = os.environ.pop('PLAYTOUCH_INJECT', None)
    try:
        sys.path.insert(0, str(ROOT))
        import host
    finally:
        sys.path.pop(0)
        if saved is not None:
            os.environ['PLAYTOUCH_INJECT'] = saved
    host.BUILD = BUILD
    host.LAN_IP = LAN_IP
    return host


def build_qr():
    qr, source = BUILD / 'qr', ROOT / 'QR.swift'
    if not qr.exists() or qr.stat().st_mtime < source.stat().st_mtime:
        subprocess.run(['xcrun', 'swiftc', '-O', '-target', 'arm64-apple-macos14.0', str(source), '-o', str(qr)], check=True)
    return qr


def detect_ip():
    return os.environ.get('PLAYTOUCH_HOST') or lan_ip()


def pair(rotate):
    global LAN_IP
    LAN_IP = detect_ip()
    BUILD.mkdir(parents=True, exist_ok=True)
    value = secret.create(rotate)
    url = f'https://{LAN_IP}:{PORT}/#{SECRET_PARAM}={value}'
    png = BUILD / 'pair-qr.png'
    subprocess.run([str(build_qr()), url, str(png)], check=True)
    print('\n在 iPhone 的 PlayTouch 裡選「掃描 Mac 配對 QR」，掃上面的 QR（同一個 Wi-Fi）。只需要一次。')
    print('也可以把這個網址貼進 App：\n' + url)
    print(f'\nQR 圖片：{png}（這張圖和網址等於配對密碼，不要分享；用完可以刪掉）')
    if rotate:
        print('已換新密碼，之前配對過的 iPhone 要重新掃描。')
    if LAN_IP == '127.0.0.1':
        print('注意：找不到區網 IP，網址裡是 127.0.0.1。連上 Wi-Fi 後再執行一次，或設定 PLAYTOUCH_HOST。')


def serve():
    global LAN_IP
    LAN_IP = detect_ip()
    while LAN_IP == '127.0.0.1' and not os.environ.get('PLAYTOUCH_HOST'):   # launched at login before Wi-Fi is up
        log('waiting for a LAN address ...')
        time.sleep(5)
        LAN_IP = detect_ip()
    BUILD.mkdir(parents=True, exist_ok=True)
    if not secret.get():
        secret.create()
        log('created a pairing secret; run: python3 daemon.py --pair')
    server = make_server()
    shown = LAN_IP

    def watch_ip():   # the Mac moved to another network: exit so launchd restarts us with the new address (sessions are adopted again)
        while True:
            time.sleep(30)
            if not os.environ.get('PLAYTOUCH_HOST') and lan_ip() not in (shown, '127.0.0.1'):
                log('LAN address changed, restarting')
                os._exit(0)
    threading.Thread(target=watch_ip, daemon=True).start()

    def stop(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    log(f'PlayTouch daemon listening on https://{LAN_IP}:{PORT} (apps: {APPS})')
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        log('stopping (a running game session is left alone)')
    finally:
        server.server_close()


def main():
    args = sys.argv[1:]
    if '--pair' in args:
        return pair('--rotate' in args)
    if args:
        raise SystemExit(__doc__)
    serve()


if __name__ == '__main__':
    main()
