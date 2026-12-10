"""Driver for tests/run_viewport_catalyst_test.sh (not meant to be run on its own)."""
import json
import os
import queue
import re
import socket
import struct
import subprocess
import sys
import threading
import time

ROOT = sys.argv[1]
sys.path.insert(0, ROOT)
os.environ['PLAYTOUCH_INJECT'] = 'full'
import host  # noqa: E402

NATIVE_PORT, VIDEO_PORT = 19497, 19498   # private: the real bridge uses 19471 / 19472
host.BUILD = host.ROOT / 'build' / 'vptest'
host.RUNTIME = host.BUILD / 'runtime'   # not the PlayCover container: a running game's dylib must not be overwritten
host.TOKEN = '0123456789abcdef' * 4
host.NATIVE_PORT = NATIVE_PORT
host.build_dylib()
full_dylib = host.BUILD / 'TouchBridgeFull.dylib'
host.FULL, host.DYLIB_NAME = False, 'TouchBridge.dylib'   # the minimal build, to see its viewport reply
host.build_dylib()
min_dylib = host.BUILD / 'TouchBridge.dylib'
host.FULL, host.DYLIB_NAME = True, 'TouchBridgeFull.dylib'
failures = 0


def check(cond, message):
    global failures
    print(('ok:   ' if cond else 'FAIL: ') + message)
    failures += 0 if cond else 1


def aspect_close(a, b, tol=0.015):
    return abs(a / b - 1) <= tol


# ---- H.264 SPS -> picture size (config packet = codec byte 1 + Annex-B SPS + PPS) ----
def sps_size(payload):
    assert payload[0] == 1, 'expected an H.264 config'
    parts = payload[1:].split(b'\x00\x00\x00\x01')
    nal = next(p for p in parts if p and (p[0] & 31) == 7)
    rbsp = bytearray()
    zeros = 0
    for b in nal[1:]:
        if zeros >= 2 and b == 3:
            zeros = 0
            continue
        rbsp.append(b)
        zeros = zeros + 1 if b == 0 else 0
    pos = 0

    def bit():
        nonlocal pos
        v = (rbsp[pos // 8] >> (7 - pos % 8)) & 1
        pos += 1
        return v

    def bits(n):
        v = 0
        for _ in range(n):
            v = (v << 1) | bit()
        return v

    def ue():
        zeros = 0
        while bit() == 0:
            zeros += 1
        return (1 << zeros) - 1 + bits(zeros)

    profile = bits(8)
    bits(16)
    ue()
    if profile in (100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135):
        chroma = ue()
        if chroma == 3:
            bit()
        ue(); ue(); bit()
        assert not bit(), 'scaling matrices not supported by this test'
    ue()
    poc = ue()
    if poc == 0:
        ue()
    else:
        assert poc == 2, 'poc type 1 not supported by this test'
    ue(); bit()
    width_mbs, height_units, frame_mbs_only = ue() + 1, ue() + 1, bit()
    if not frame_mbs_only:
        bit()
    bit()
    left = right = top = bottom = 0
    if bit():
        left, right, top, bottom = ue(), ue(), ue(), ue()
    unit_y = 2 * (2 - frame_mbs_only)
    return width_mbs * 16 - 2 * (left + right), height_units * 16 * (2 - frame_mbs_only) - unit_y * (top + bottom)


class Stream:
    """FrameTap client on the private port; remembers every config packet's picture size."""

    def __init__(self):
        self.configs = []   # (time, w, h)
        self.packets = 0
        for _ in range(50):   # the listener starts on a background queue right after the touch bridge
            try:
                self.sock = socket.create_connection(('127.0.0.1', VIDEO_PORT), timeout=3)
                break
            except OSError:
                time.sleep(0.1)
        else:
            raise SystemExit('FrameTap did not listen on the private port')
        self.sock.settimeout(None)
        self.sock.sendall((json.dumps({'token': host.TOKEN}) + '\n' + json.dumps({'fps': 30, 'maxWidth': 640, 'bitrate': 2000000, 'active': True, 'keyframe': True}) + '\n').encode())
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        reader = self.sock.makefile('rb')
        try:
            while True:
                size, = struct.unpack('!I', reader.read(4))
                body = reader.read(size)
                if len(body) < size:
                    return
                self.packets += 1
                if body[0] == 0:
                    w, h = sps_size(body[9:])
                    self.configs.append((time.time(), w, h))
        except (OSError, struct.error):
            return

    def wait_config(self, after, accept, timeout=6):
        deadline = time.time() + timeout
        while time.time() < deadline:
            for t, w, h in self.configs[after:]:
                if accept(w, h):
                    return w, h
            time.sleep(0.05)
        return None


class Probe:
    def __init__(self, dylib, headless, adapt=False, resize=True):
        env = {**os.environ, 'DYLD_INSERT_LIBRARIES': str(dylib), 'PLAYTOUCH_TOKEN': host.TOKEN, 'PLAYTOUCH_NATIVE_PORT': str(NATIVE_PORT),
               'PLAYTOUCH_VIDEO_PORT': str(VIDEO_PORT), 'PLAYTOUCH_HEADLESS': '1' if headless else '0', 'PROBE_RESIZE': '1'}
        env.pop('PLAYTOUCH_ADAPT', None)
        if adapt:
            env['PLAYTOUCH_ADAPT'] = '1'
        self.proc = subprocess.Popen([ROOT + '/build/vptest/Probe.app/Contents/MacOS/catalyst_probe', '120'], env=env, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.lines = queue.Queue()
        threading.Thread(target=lambda: [self.lines.put(l) for l in self.proc.stdout], daemon=True).start()
        for _ in range(150):
            try:
                if host.native({'op': 'status'}).get('windowReady'):
                    break
            except OSError:
                pass
            time.sleep(0.1)
        else:
            raise SystemExit(f'probe did not come up (exit={self.proc.poll()})')
        time.sleep(0.8)

    def command(self, text, wait_for):
        self.proc.stdin.write(text + '\n')
        self.proc.stdin.flush()
        deadline = time.time() + 5
        while time.time() < deadline:
            try:
                line = self.lines.get(timeout=0.2)
            except queue.Empty:
                continue
            if line.startswith('[probe] ' + wait_for):
                return line.strip()
        raise SystemExit(f'probe did not answer "{text}"')

    def dump(self):
        f = dict(part.split('=', 1) for part in self.command('dump-window', 'dump-window').split()[2:] if '=' in part)
        return {k: float(v) for k, v in f.items()}

    def windows(self):
        out = subprocess.run([ROOT + '/build/vptest/headless_test', '--list-windows', str(self.proc.pid)], capture_output=True, text=True).stdout
        found = []
        for m in re.finditer(r'bounds (-?\d+),(-?\d+) (\d+)x(\d+)', out):
            x, y, w, h = map(int, m.groups())
            found.append((x, y, w, h))
        return max(found, key=lambda r: r[2] * r[3]) if found else None

    def stop(self):
        try:
            self.proc.stdin.write('quit\n')
            self.proc.stdin.flush()
        except OSError:
            pass
        try:
            self.proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        time.sleep(0.5)


def viewport(w, h):
    return host.native({'op': 'viewport', 'w': w, 'h': h})


screen_out = subprocess.run([ROOT + '/build/vptest/headless_test', '--screen'], capture_output=True, text=True).stdout
m = re.search(r'visible (-?\d+),(-?\d+) (\d+)x(\d+)', screen_out)
VIS = tuple(map(int, m.groups())) if m else None
print('main screen visible area (x, y, w, h from the top left):', VIS)
check(VIS is not None, 'main screen visible area known')

probe = None
try:
    # ---------------- headless: the window follows the client's aspect ----------------
    print('== headless (PLAYTOUCH_HEADLESS=1)')
    probe = Probe(full_dylib, headless=True)
    status = host.native({'op': 'status'})
    check(status.get('ok') and status['adapt'] is True and status['window']['w'] > 0 and status['window']['h'] > 0, f"status carries window size and adapt flag: window={status.get('window')} adapt={status.get('adapt')}")
    check(set(status) >= {'drawable', 'encoded'}, 'status carries drawable and encoded sizes')
    stream = Stream()
    first = stream.wait_config(0, lambda w, h: True)
    check(first is not None, f'FrameTap config before any viewport: {first}')
    check(host.native({'op': 'status'})['drawable']['w'] > 0, f"status.drawable known while streaming: {host.native({'op': 'status'})['drawable']}")
    start_windows = probe.windows()
    print('   initial window-server frame:', start_windows, 'uiwindow', probe.dump())

    def apply_and_measure(w, h, label):
        before = len(stream.configs)
        t0 = time.time()
        r = viewport(w, h)
        want = w / h
        time.sleep(0.9)
        d = probe.dump()
        win = probe.windows()
        st = host.native({'op': 'status'})
        cfg = stream.wait_config(before, lambda cw, ch: aspect_close(cw / ch, want, 0.02), timeout=5)
        print(f"   {label}: reply={json.dumps({k: r[k] for k in ('ok', 'viewport', 'reason') if k in r})} window(pts)={st['window']} uiwindow={d['uiw']:.0f}x{d['uih']:.0f} "
              f"drawable={d['drawablew']:.0f}x{d['drawableh']:.0f} frame={win} newConfig={cfg} status.drawable={st['drawable']} encoded={st['encoded']}")
        seq = [(w_, h_) for _, w_, h_ in stream.configs[before:]]
        first_new = next((i for i, (w_, h_) in enumerate(seq) if aspect_close(w_ / h_, want, 0.02)), None)
        check(first_new is not None and all(aspect_close(w_ / h_, want, 0.02) for w_, h_ in seq[first_new:]),
              f'{label}: after the first config at the new aspect no config of an older size follows (config sizes after the resize: {seq})')
        return r, d, win, st, cfg

    viewport(1200, 900)   # the probe restores its last window size between runs: start from a known, different aspect
    time.sleep(0.8)
    r, d, win, st, cfg = apply_and_measure(2622, 1206, 'phone 19.5:9 (2622x1206)')
    want = 2622 / 1206
    check(r.get('ok') and r['viewport'] == {'w': 2622, 'h': 1206, 'applied': True}, 'reply: ok, viewport echoed, applied=true')
    check(aspect_close(d['uiw'] / d['uih'], want), f"UIWindow bounds aspect {d['uiw'] / d['uih']:.4f} matches client {want:.4f}")
    check(aspect_close(d['drawablew'] / d['drawableh'], want), f"Metal drawableSize aspect {d['drawablew'] / d['drawableh']:.4f} matches")
    check(aspect_close(st['window']['w'] / st['window']['h'], want), f"status.window (NSWindow content) aspect {st['window']['w'] / st['window']['h']:.4f}")
    check(cfg is not None and aspect_close(cfg[0] / cfg[1], want, 0.02), f'FrameTap next config aspect {cfg[0] / cfg[1]:.4f} (picture {cfg[0]}x{cfg[1]}) matches' if cfg else 'FrameTap sent a new config at the new aspect')
    check(cfg is not None and cfg[0] <= 640 and cfg[0] % 2 == 0 and cfg[1] % 2 == 0, 'encoded size honours maxWidth 640 and is even')
    check(st['encoded']['w'] == (cfg[0] if cfg else -1), f"status.encoded {st['encoded']} equals the picture size in the config packet")
    if VIS and win:
        x, y, w, h = win
        inside = x >= VIS[0] - 1 and y >= VIS[1] - 1 and x + w <= VIS[0] + VIS[2] + 1 and y + h <= VIS[1] + VIS[3] + 1
        check(inside, f'window-server frame {win} is inside the visible screen area {VIS}')
        check(w >= VIS[2] - 4 or h >= VIS[3] - 4, f'window uses all the room the screen gives in one dimension ({w}x{h} of {VIS[2]}x{VIS[3]})')

    time.sleep(0.4)
    r, d, win, st, cfg = apply_and_measure(1000, 1000, 'square (1000x1000)')
    check(r['viewport']['applied'] is True and aspect_close(d['uiw'] / d['uih'], 1.0) and aspect_close(d['drawablew'] / d['drawableh'], 1.0), f"square: UIWindow {d['uiw']:.0f}x{d['uih']:.0f}, drawable {d['drawablew']:.0f}x{d['drawableh']:.0f}")
    check(cfg is not None and aspect_close(cfg[0] / cfg[1], 1.0, 0.02), f'square: FrameTap config picture {cfg}')

    # unchanged aspect (within 1 %) -> no resize
    time.sleep(0.4)
    before_frame = probe.windows()
    r = viewport(1002, 1000)
    check(r['viewport']['applied'] is False and r.get('reason') == 'aspect unchanged', f'aspect within 1 %: applied=false ({r.get("reason")})')
    check(probe.windows() == before_frame, 'window untouched')

    # debounce: A applies, B and C inside 300 ms are collapsed, the newest (C) is applied by the trailing timer
    time.sleep(0.5)
    a = viewport(1600, 900)
    b = viewport(900, 1600 // 2)   # 9:8 -> debounced
    c = viewport(2000, 800)        # 2.5:1 -> debounced, replaces b
    check(a['viewport']['applied'] is True, 'debounce: first request applied at once')
    check(b['viewport']['applied'] is False and b.get('pending') and c['viewport']['applied'] is False and c.get('pending'), 'debounce: requests inside 300 ms are not applied at once (pending)')
    time.sleep(1.2)
    d = probe.dump()
    check(aspect_close(d['uiw'] / d['uih'], 2.5), f"debounce: the newest request won, UIWindow aspect {d['uiw'] / d['uih']:.4f} (wanted 2.5)")

    # validation
    bad = [{'w': 100, 'h': 100}, {'w': 9000, 'h': 1000}, {'w': 3000, 'h': 900}, {'w': 900, 'h': 3000}, {'w': 'x', 'h': 500}, {'w': 800.5, 'h': 500}, {'w': True, 'h': 500}, {'h': 500}]
    errors = [host.native({'op': 'viewport', **b}) for b in bad]
    check(all('error' in e for e in errors), f'dylib rejects out-of-range / malformed viewports: {[e.get("error") for e in errors][:2]}...')
    check('error' not in host.native({'op': 'viewport', 'w': 3000, 'h': 1000}) and 'error' not in host.native({'op': 'viewport', 'w': 1000, 'h': 3000}) and 'error' not in host.native({'op': 'viewport', 'w': 200, 'h': 200}), 'exactly 3:1, 1:3 and the 200 px minimum pass validation')
    # debug overlay ops in the real dylib: answered on the socket thread, game clock = CLOCK_UPTIME_RAW, same clock as the packet pts
    t0 = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000
    ping = host.native({'op': 'ping'})
    t1 = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000
    check(ping.get('ok') and t0 <= ping['nowUs'] <= t1 and ping['ptsBaseUs'] > 0 and ping['ptsBaseUs'] < ping['nowUs'],
          f"ping: nowUs {ping['nowUs']} lies between the local readings {t0}..{t1} (same clock, round trip {t1 - t0} us), ptsBaseUs {ping['ptsBaseUs']}")
    st = host.native({'op': 'stats'})
    check(st.get('ok') and st['encoderMs']['n'] > 0 and st['encoderMs']['avg'] > 0 and st['framesEncoded'] > 0 and st['viewers'] == 1 and st['streaming'] is True,
          f"stats: encoder {st['encoderMs']} ms, capture->send {st['captureToSendMs']} ms, {st['encoderFps']} fps, encoded {st['framesEncoded']}, busy skips {st['skippedBusy']}")
    for op in ('ping', 'stats'):   # these ops skip the main queue but not the token check
        with socket.create_connection(('127.0.0.1', NATIVE_PORT), timeout=3) as conn:
            conn.sendall((json.dumps({'op': op, 'token': 'wrong'}) + '\n').encode())
            reply = json.loads(conn.makefile('rb').readline() or b'{}')
        check(reply == {'error': 'unauthorized'}, f'{op} with a wrong token is refused: {reply}')
    probe.stop()

    # ---------------- visible window, no opt-in -> never touched ----------------
    print('== visible window without PLAYTOUCH_ADAPT')
    probe = Probe(full_dylib, headless=False)
    before = host.native({'op': 'status'})['window']
    r = viewport(2622, 1206)
    time.sleep(0.6)
    after = host.native({'op': 'status'})['window']
    check(r['viewport']['applied'] is False and 'disabled' in r.get('reason', ''), f"visible window: applied=false, reason '{r.get('reason')}'")
    check(before == after, f'visible window size unchanged {before} -> {after}')
    probe.stop()

    # ---------------- visible window with explicit opt-in ----------------
    print('== visible window with PLAYTOUCH_ADAPT=1')
    probe = Probe(full_dylib, headless=False, adapt=True)
    r = viewport(2622, 1206)
    time.sleep(0.9)
    d = probe.dump()
    check(r['viewport']['applied'] is True and aspect_close(d['uiw'] / d['uih'], 2622 / 1206), f"PLAYTOUCH_ADAPT=1 resizes a visible window: UIWindow {d['uiw']:.0f}x{d['uih']:.0f}")
    probe.stop()

    # ---------------- minimal build ----------------
    print('== minimal TouchBridge.dylib')
    probe = Probe(min_dylib, headless=False)
    r = viewport(2622, 1206)
    check(r == {'error': 'viewport needs full mode'}, f'minimal build answers {r}')
    ping = host.native({'op': 'ping'})
    t1 = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000
    check(ping.get('ok') and 0 < t1 - ping['nowUs'] < 2_000_000 and ping['ptsBaseUs'] == 0 and 'encoderMs' not in host.native({'op': 'stats'}), f'minimal build: ping gives the game clock (no pts base), stats has no encoder numbers ({ping})')
    probe.stop()
    probe = None
finally:
    if probe:
        probe.stop()
print('RESULT: ' + ('PASS' if not failures else f'FAIL ({failures})'))
sys.exit(1 if failures else 0)
