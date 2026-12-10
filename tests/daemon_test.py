"""daemon.py against a fake PlayCover Applications folder and a fake host.py (tests/fake_host.py). No real game, no real ports.

    python3 tests/daemon_test.py [--swift build/ios_tests]

Private ports only: daemon 19495, fake host 19496. Everything (apps, build dir, certificate) lives in a temp folder, so a running
real bridge (host.py on 19470, game on 19471/19472) and its build/ files are never touched. With --swift the iOS client's DaemonAPI
is also run against the daemon (ios_tests live-daemon).
"""
import http.client
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import signal
import ssl
import struct
import subprocess
import sys
import tempfile
import time
import zlib

ROOT = Path(__file__).resolve().parent.parent
DPORT, SPORT = 19495, 19496
tmp = Path(tempfile.mkdtemp(prefix='playtouch-daemon-test-'))
apps, build = tmp / 'Applications', tmp / 'build'
apps.mkdir()
build.mkdir()
failures = 0
daemon = None


def check(cond, message):
    global failures
    print(('ok:   ' if cond else 'FAIL: ') + message)
    if not cond:
        failures += 1


def chunk(kind, data):
    return struct.pack('!I', len(data)) + kind + data + struct.pack('!I', zlib.crc32(kind + data))


def png(size, cgbi=False):
    """Solid colour square. cgbi=True makes an Apple 'CgBI' PNG (extra chunk, raw deflate, BGRA) like the ones inside iOS apps."""
    pixel = bytes((30, 60, 200, 255)) if not cgbi else bytes((200, 60, 30, 255))
    raw = b''.join(b'\x00' + pixel * size for _ in range(size))
    ihdr = chunk(b'IHDR', struct.pack('!IIBBBBB', size, size, 8, 6, 0, 0, 0))
    if cgbi:
        packer = zlib.compressobj(9, zlib.DEFLATED, -15)
        return b'\x89PNG\r\n\x1a\n' + chunk(b'CgBI', bytes((0x50, 0, 0x20, 6))) + ihdr + chunk(b'IDAT', packer.compress(raw) + packer.flush()) + chunk(b'IEND', b'')
    return b'\x89PNG\r\n\x1a\n' + ihdr + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')


def make_app(bundle, executable, name, icons):
    directory = apps / (bundle + '.app')
    directory.mkdir()
    info = {'CFBundleIdentifier': bundle, 'CFBundleExecutable': executable, 'CFBundleShortVersionString': '1.2.3', 'CFBundleName': 'short'}
    if name:
        info['CFBundleDisplayName'] = name
    if icons:
        info['CFBundleIcons'] = {'CFBundlePrimaryIcon': {'CFBundleIconFiles': ['AppIcon60x60'], 'CFBundleIconName': 'AppIcon'}}
    (directory / 'Info.plist').write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    for filename, data in icons.items():
        (directory / filename).write_bytes(data)
    shutil.copy2(tmp / 'game_binary', directory / executable)
    return str(directory / executable)


def game_pids(executable):
    out = subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True).stdout
    found = []
    for line in out.splitlines():
        pid, _, command = line.strip().partition(' ')
        if command.strip() == executable:
            found.append(int(pid))
    return found


def alive(pid):
    out = subprocess.run(['/bin/ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(out) and not out.startswith('Z')


def wait_for(condition, seconds=15):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if condition():
            return True
        time.sleep(0.1)
    return condition()


context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
context.check_hostname = False
context.verify_mode = ssl.CERT_NONE


def request(method, path, body=None, secret=None, timeout=60):
    conn = http.client.HTTPSConnection('127.0.0.1', DPORT, timeout=timeout, context=context)
    headers = {'X-PlayTouch-Pair': secret} if secret else {}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers['Content-Type'] = 'application/json'
    try:
        conn.putrequest(method, path, skip_accept_encoding=True)   # the path goes out exactly as given (no normalisation)
        for key, value in headers.items():
            conn.putheader(key, value)
        conn.putheader('Content-Length', str(len(data or b'')))
        conn.endheaders(data)
        response = conn.getresponse()
        payload = response.read()
        return response.status, dict(response.getheaders()), payload
    finally:
        conn.close()


def jreq(method, path, body=None, secret=None):
    status, headers, payload = request(method, path, body, secret)
    try:
        return status, json.loads(payload)
    except ValueError:
        return status, None


def env(maxfail='1000'):
    values = {key: value for key, value in os.environ.items() if not key.startswith('PLAYTOUCH_')}
    values.update({'PLAYTOUCH_BUILD_DIR': str(build), 'PLAYTOUCH_APPS': str(apps), 'PLAYTOUCH_HOST_SCRIPT': str(ROOT / 'tests/fake_host.py'),
                   'PLAYTOUCH_DAEMON_PORT': str(DPORT), 'PLAYTOUCH_SESSION_PORT': str(SPORT), 'PLAYTOUCH_HOST': '127.0.0.1', 'PLAYTOUCH_DAEMON_MAXFAIL': maxfail})
    return values


output_files = []


def start_daemon(maxfail='1000'):   # the lock-out threshold is raised so the other checks cannot trip it; the last test uses the default
    global daemon
    path = tmp / f'daemon-{len(output_files)}.out'
    output_files.append(path)
    daemon = subprocess.Popen([sys.executable, str(ROOT / 'daemon.py')], env=env(maxfail), stdout=open(path, 'wb'), stderr=subprocess.STDOUT)
    def up():   # a plain TCP connect: an unauthenticated request would count as a failed login
        try:
            socket.create_connection(('127.0.0.1', DPORT), timeout=1).close()
            return True
        except OSError:
            return False
    if not wait_for(up, 40):
        raise SystemExit('daemon did not come up: ' + path.read_text())


def stop_daemon(sig=signal.SIGTERM):
    global daemon
    daemon.send_signal(sig)
    daemon.wait(timeout=15)
    daemon = None


def fake_env():
    return json.loads((build / 'fake-host-env.json').read_text())


def cleanup():
    if daemon and daemon.poll() is None:
        daemon.kill()
    try:
        pid = fake_env()['pid']
        if alive(pid):
            os.kill(pid, signal.SIGKILL)
    except (OSError, ValueError, KeyError):
        pass
    for app in apps.glob('*.app'):
        try:
            executable = plistlib.loads((app / 'Info.plist').read_bytes())['CFBundleExecutable']
        except (OSError, ValueError, KeyError):
            continue
        for pid in game_pids(str(app / executable)):
            os.kill(pid, signal.SIGKILL)


def main():
    global daemon
    (tmp / 'game.c').write_text('#include <unistd.h>\nint main(void){sleep(600);return 0;}\n')
    subprocess.run(['xcrun', 'clang', '-o', str(tmp / 'game_binary'), str(tmp / 'game.c')], check=True)
    fake_exe = make_app('com.example.fake', 'FakeGame', 'Fake Game', {'AppIcon60x60@2x.png': png(120), 'AppIcon60x60@3x.png': png(180, cgbi=True), 'Unrelated.png': png(512)})
    other_exe = make_app('com.example.other', 'OtherGame', None, {})
    (apps / 'junk.app').write_text('not a directory')
    (apps / 'broken.app').mkdir()
    (apps / 'notes.txt').write_text('x')

    start_daemon()
    secret = json.loads((build / 'daemon.json').read_text())['secret']
    check((build / 'daemon.json').stat().st_mode & 0o777 == 0o600, 'build/daemon.json is mode 0600')
    check((build / 'tls.crt').exists(), 'daemon created the self-signed certificate in the build dir')

    # --- auth
    check(jreq('GET', '/games')[0] == 403, 'no pairing header -> 403')
    check(jreq('GET', '/games', secret='x' * 64)[0] == 403, 'wrong pairing secret -> 403')
    check(jreq('GET', '/games', secret=secret[:-1])[0] == 403, 'truncated secret -> 403')
    for method, path in (('GET', '/session'), ('GET', '/icon/com.example.fake'), ('POST', '/start'), ('POST', '/stop')):
        check(jreq(method, path)[0] == 403, f'{method} {path} needs the secret')

    # --- /games
    status, games = jreq('GET', '/games', secret=secret)
    check(status == 200 and isinstance(games, list) and [g['bundleId'] for g in games] == ['com.example.fake', 'com.example.other'],
          'GET /games lists the two real .app folders (file, empty folder and non-folder .app ignored)')
    fake = next(g for g in games if g['bundleId'] == 'com.example.fake')
    other = next(g for g in games if g['bundleId'] == 'com.example.other')
    check(fake['name'] == 'Fake Game' and fake['version'] == '1.2.3' and fake['iconURL'] == '/icon/com.example.fake', 'name = CFBundleDisplayName, version, iconURL')
    check(other['name'] == 'short', 'name falls back to CFBundleName')

    # --- /icon
    status, headers, payload = request('GET', fake['iconURL'], secret=secret)
    check(status == 200 and headers.get('Content-Type') == 'image/png' and payload[:8] == b'\x89PNG\r\n\x1a\n', '/icon returns a PNG')
    check(b'CgBI' not in payload[:40] and struct.unpack('!II', payload[16:24]) == (180, 180), 'icon is the largest declared one (180 px) and no longer CgBI-crushed')
    check(request('GET', '/icon/com.example.other', secret=secret)[0] == 404, 'game without icon -> 404')
    check((build / 'icons' / 'com.example.fake.png').exists(), 'converted icon cached under build/icons')
    for path in ('/icon/../../etc/passwd', '/icon/..%2f..%2fetc%2fpasswd', '/icon/com.example.fake/../com.example.other', '/icon/%2e%2e', '/icon/', '/icon/..',
                 '/icon/com.example.fake.app', '/icon/com.example.fake%00', '/icon/' + 'a' * 300, '/icon/./com.example.fake', '/icon/com.example.fake/'):
        status = request('GET', path, secret=secret)[0]
        check(status in (400, 404), f'traversal / junk id {path[:48]!r} rejected ({status})')

    # --- session / start / stop (daemon-managed)
    check(jreq('GET', '/session', secret=secret) == (200, {'running': False, 'starting': False}), 'no session at first')
    check(jreq('POST', '/start', {'bundleId': 'com.nope'}, secret)[0] == 404, 'start of an unknown game -> 404')
    check(jreq('POST', '/start', {'bundleId': '../x'}, secret)[0] == 400, 'start with a path-like bundleId -> 400')
    check(jreq('POST', '/start', {'bundleId': 'com.example.fake', 'inject': 'turbo'}, secret)[0] == 400, 'bad inject -> 400')
    check(jreq('POST', '/start', {'bundleId': 'com.example.fake', 'headless': 'yes'}, secret)[0] == 400, 'bad headless type -> 400')
    check(jreq('POST', '/start', {'bundleId': 'com.example.fake', 'codec': 'vp9'}, secret)[0] == 400, 'bad codec -> 400')
    check(not game_pids(fake_exe), 'rejected starts launched nothing')

    status, one = jreq('POST', '/start', {'bundleId': 'com.example.fake', 'inject': 'minimal', 'headless': True, 'codec': 'h264'}, secret)
    check(status == 200 and one['running'] and one['bundleId'] == 'com.example.fake' and one['inject'] == 'minimal' and one['headless'] is False and one['codec'] == 'h264',
          'POST /start (minimal) returns the session')
    check(one['url'] == f"http://127.0.0.1:{SPORT}/#{one['token']}" and len(one['token']) == 64, 'session url = host.py url, token in the fragment')
    seen = fake_env()
    check(seen['app'] == 'com.example.fake' and seen['inject'] == 'minimal' and seen['headless'] is None and seen['codec'] is None, 'host.py got PLAYTOUCH_APP/INJECT, no headless/codec in minimal mode')
    check(len(game_pids(fake_exe)) == 1, 'the game process is running')
    check(one['token'] not in (build / 'host-daemon.log').read_text(), 'host output with the token was wiped from build/host-daemon.log')
    check((build / 'host-daemon.log').stat().st_mode & 0o777 == 0o600, 'host-daemon.log is 0600')
    check(jreq('GET', '/session', secret=secret)[1]['token'] == one['token'], 'GET /session agrees')

    status, again = jreq('POST', '/start', {'bundleId': 'com.example.fake', 'inject': 'minimal'}, secret)
    check(status == 200 and again['reused'] is True and again['token'] == one['token'], 'same game + same options again -> existing session, nothing restarted')
    old_host, old_game = fake_env()['pid'], game_pids(fake_exe)

    status, two = jreq('POST', '/start', {'bundleId': 'com.example.other', 'inject': 'full', 'headless': False, 'codec': 'hevc'}, secret)
    check(status == 200 and two['bundleId'] == 'com.example.other' and two['url'].startswith(f'https://127.0.0.1:{SPORT}/#') and two['codec'] == 'hevc' and two['headless'] is False,
          'start of another game (full, hevc, window visible) works')
    check(wait_for(lambda: not alive(old_host)) and wait_for(lambda: not game_pids(fake_exe)) and not any(alive(p) for p in old_game), 'the first game and its host.py were stopped first')
    seen = fake_env()
    check(seen['inject'] == 'full' and seen['headless'] == '0' and seen['codec'] == 'hevc', 'env passed to host.py: INJECT=full HEADLESS=0 CODEC=hevc')
    check(len(game_pids(other_exe)) == 1 and two['token'] != one['token'], 'only the new game runs, with a new token')

    status, three = jreq('POST', '/start', {'bundleId': 'com.example.other', 'inject': 'full', 'headless': True, 'codec': 'h264'}, secret)
    check(status == 200 and three['reused'] is False and fake_env()['headless'] == '1' and three['token'] != two['token'], 'changing headless restarts the session')
    status, four = jreq('POST', '/start', {'bundleId': 'com.example.other', 'inject': 'full', 'headless': True, 'restart': True}, secret)
    check(status == 200 and four['token'] != three['token'], 'restart:true restarts')

    host_pid, game_now = fake_env()['pid'], game_pids(other_exe)
    status, stopped = jreq('POST', '/stop', {}, secret)
    check(status == 200 and stopped['hostStopped'] and stopped['gameQuit'] and stopped['running'] is False, 'POST /stop reports host stopped + game quit')
    check(not alive(host_pid) and not any(alive(p) for p in game_now) and jreq('GET', '/session', secret=secret)[1]['running'] is False, 'host.py and the game are gone, session is not running')
    check(jreq('POST', '/stop', {}, secret)[0] == 200, '/stop with nothing running is fine')

    # --- the daemon going away leaves the session alone; a new daemon adopts it
    status, five = jreq('POST', '/start', {'bundleId': 'com.example.fake', 'inject': 'minimal'}, secret)
    host_pid, game_now = fake_env()['pid'], game_pids(fake_exe)
    stop_daemon()
    check(alive(host_pid) and all(alive(p) for p in game_now), 'host.py and the game survive a daemon exit')
    start_daemon()
    status, session = jreq('GET', '/session', secret=secret)
    check(status == 200 and session['running'] and session['adopted'] is True and session['token'] == five['token'] and session['bundleId'] == 'com.example.fake'
          and session['inject'] == 'minimal' and session['url'] == five['url'], 'restarted daemon adopts the running session (token, game, inject)')
    status, reused = jreq('POST', '/start', {'bundleId': 'com.example.fake', 'inject': 'minimal'}, secret)
    check(status == 200 and reused['reused'] is True and alive(host_pid), 'start of the adopted game with the same options reuses it')
    status, stopped = jreq('POST', '/stop', {}, secret)
    check(status == 200 and stopped['hostStopped'] and wait_for(lambda: not alive(host_pid)) and wait_for(lambda: not any(alive(p) for p in game_now)), '/stop ends an adopted session (host.py found by its port, game by its executable)')

    # --- a session started by hand (like the live one): adopted, never touched until /stop
    manual = subprocess.Popen([sys.executable, str(ROOT / 'tests/fake_host.py')], env={**env(), 'PLAYTOUCH_APP': 'com.example.fake', 'PLAYTOUCH_INJECT': 'full', 'PLAYTOUCH_HEADLESS': '1'},
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    check(wait_for(lambda: jreq('GET', '/session', secret=secret)[1].get('running') is True, 20), 'manually started host.py is seen by the daemon')
    session = jreq('GET', '/session', secret=secret)[1]
    check(session['adopted'] is True and session['inject'] == 'full' and session['bundleId'] == 'com.example.fake' and session['url'].startswith('https://'), 'adopted info: inject full, https url, game identified')
    jreq('GET', '/games', secret=secret)
    jreq('GET', '/icon/com.example.fake', secret=secret)
    check(manual.poll() is None and len(game_pids(fake_exe)) == 1, 'daemon requests do not disturb a session it did not start')
    # a game already open that host.py refuses (not ours) must survive a failed start
    other_proc = subprocess.Popen([other_exe], start_new_session=True)
    status, failed = jreq('POST', '/start', {'bundleId': 'com.example.other', 'inject': 'minimal'}, secret)
    check(status == 409 and '關掉' in failed['error'] and failed.get('error', '').count('#') == 0, 'start refused by host.py -> 409 with its message')
    check(other_proc.poll() is None, 'a game that was open before the failed start is not killed')
    other_proc.kill()
    other_proc.wait()
    # the failed start above stopped the adopted session first (start of another game stops the current one); that is the specified behaviour
    check(wait_for(lambda: manual.poll() is not None, 10), 'starting another game stops the adopted session first')
    jreq('POST', '/stop', {}, secret)

    # --- pairing helper
    result = subprocess.run([sys.executable, str(ROOT / 'daemon.py'), '--pair'], env=env(), capture_output=True, text=True, timeout=300)
    check(result.returncode == 0 and f'https://127.0.0.1:{DPORT}/#pair={secret}' in result.stdout, '--pair prints the pairing URL with the secret')
    check((build / 'pair-qr.png').read_bytes()[:8] == b'\x89PNG\r\n\x1a\n' and '▀' in result.stdout + '▀', '--pair writes build/pair-qr.png')
    result = subprocess.run([sys.executable, str(ROOT / 'daemon.py'), '--pair', '--rotate'], env=env(), capture_output=True, text=True, timeout=300)
    new_secret = json.loads((build / 'daemon.json').read_text())['secret']
    check(result.returncode == 0 and new_secret != secret and new_secret in result.stdout, '--pair --rotate makes a new secret')
    check(jreq('GET', '/games', secret=new_secret)[0] == 200, 'running daemon accepts the rotated secret without a restart')
    check(jreq('GET', '/games', secret=secret)[0] == 403, '... and rejects the old one')
    secret = new_secret

    # --- iOS client against the daemon
    swift = sys.argv[sys.argv.index('--swift') + 1] if '--swift' in sys.argv else None
    if swift:
        result = subprocess.run([swift, 'live-daemon', f'https://127.0.0.1:{DPORT}/#pair={secret}'], env=env(), capture_output=True, text=True, timeout=300)
        print(result.stdout, end='')
        check(result.returncode == 0, 'Swift DaemonAPI live test passed')
        check(jreq('GET', '/session', secret=secret)[1]['running'] is False, 'Swift live test left nothing running')

    # --- nothing secret in the daemon output
    start_all = ''.join(path.read_text() for path in output_files if path.exists())
    check(secret not in start_all and all(token not in start_all for token in (one['token'], two['token'], three['token'], four['token'], five['token'])), 'daemon output contains no pairing secret or session token')

    # --- failed-auth rate limit (fresh daemon so earlier failures do not count)
    stop_daemon()
    start_daemon('')
    codes = [request('GET', '/games', secret='bad' + str(i))[0] for i in range(5)]
    check(codes == [403] * 5, 'five bad attempts are answered 403')
    status, headers, _ = request('GET', '/games', secret='bad6')
    check(status == 429 and int(headers.get('Retry-After', 0)) > 0, 'the sixth is locked out (429 + Retry-After)')
    check(request('GET', '/games', secret=secret)[0] == 429, 'even the right secret is refused from that address while locked out')
    stop_daemon()


try:
    main()
finally:
    cleanup()
    shutil.rmtree(tmp, ignore_errors=True)
print('RESULT: ' + ('PASS' if failures == 0 else f'FAIL ({failures})'))
sys.exit(1 if failures else 0)
