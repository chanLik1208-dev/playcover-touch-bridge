#!/usr/bin/env python3
"""LAN video + independent native touch contacts for a PlayCover game, driven from iPhone Safari. No dependencies.

PLAYTOUCH_INJECT selects what is injected into the game process (one switch for input AND video):
  minimal (default)  TouchBridge.dylib only: touch input. Video = ScreenCaptureKit helper (Capture.swift, JPEG).
  full               TouchBridgeFull.dylib = touch + FrameTap (native H.264 frames from the game's own Metal output,
                     no Screen Recording permission). Served over HTTPS because WebCodecs needs a secure context.
PLAYTOUCH_HEADLESS (default 1, full mode only): Headless.m makes the game window invisible on the Mac (alpha 0, no
Dock icon / Cmd-Tab entry, no mouse capture) while the game keeps rendering. PLAYTOUCH_HEADLESS=0 shows it normally.
"""
import atexit
import hmac
import http.server
import json
import os
from pathlib import Path
import secrets
import select
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
from collections import deque
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parent
BUILD = ROOT / 'build'
RUNTIME = Path.home() / 'Library/Containers/io.playcover.PlayCover/TouchBridge'
APPS = Path.home() / 'Library/Containers/io.playcover.PlayCover/Applications'
APP = None   # 由 pick_app() 決定：PLAYTOUCH_APP=<bundle id>，或 PlayCover 裡只有一款遊戲時自動選
LAN_IP = '127.0.0.1'
PORT = 19470
NATIVE_PORT = 19471
VIDEO_PORT = 19472   # FrameTap stream inside the game (full mode)
AUDIO_PORT = int(os.environ.get('PLAYTOUCH_AUDIO_PORT', '19473'))   # build/audio (Audio.swift) listens here, loopback only
AUDIO_MODE = os.environ.get('PLAYTOUCH_AUDIO', 'hook').strip().lower()   # hook: capture inside the game (AudioTap.m, no permission); sck: ScreenCaptureKit helper (Screen Recording)
if AUDIO_MODE not in ('hook', 'sck'):
    raise SystemExit('PLAYTOUCH_AUDIO 只能是 hook 或 sck')
MIC_PORT = int(os.environ.get('PLAYTOUCH_MIC_PORT', '19474'))       # Mic.m inside the game listens here (opened by the first {"op":"mic","on":true})
INJECT = os.environ.get('PLAYTOUCH_INJECT', 'minimal').strip().lower()
if INJECT not in ('minimal', 'full'):
    raise SystemExit('PLAYTOUCH_INJECT 只能是 minimal 或 full')
FULL = INJECT == 'full'
DYLIB_NAME = 'TouchBridgeFull.dylib' if FULL else 'TouchBridge.dylib'
TLS = FULL and os.environ.get('PLAYTOUCH_TLS', '1') != '0'
HEADLESS_ASKED = os.environ.get('PLAYTOUCH_HEADLESS', '1').strip() != '0'
HEADLESS = FULL and HEADLESS_ASKED   # only meaningful in full mode: it lives in TouchBridgeFull.dylib
SCHEME = 'https' if TLS else 'http'
TOKEN = ''
native_lock = threading.Lock()
frames = threading.Condition()
latest_frame = b''
frame_number = 0
capture_error = ''
children = []
CODECS = ('h264', 'hevc')   # full mode only; minimal (JPEG) ignores it
# width 0 = "native" (full mode: the client's viewport width, capped by the game's drawable); bitrate in Mbit/s, 0 = automatic (full mode only).
# Full mode defaults to 2560 (FrameTap also caps at the client's width and the drawable); minimal (JPEG) keeps 960.
WIDTHS = (0, 640, 960, 1280, 1600, 1920, 2560)
BITRATES = (0, 5, 10, 20, 30, 50)
FPS_CHOICES = (30, 45, 60, 120)
JPEG_WIDTHS, JPEG_FPS = (640, 960, 1280, 1600), (30, 45, 60)   # what the ScreenCaptureKit helper (Capture.swift) accepts
DEFAULT_QUALITY = 45
DEFAULT_SETTINGS = {'fps': 60, 'width': 2560 if FULL else 960, 'quality': DEFAULT_QUALITY, 'showTouches': True, 'codec': 'h264', 'bitrate': 0}
stream_settings = DEFAULT_SETTINGS.copy()
applied_settings = {}
settings_lock = threading.Lock()
capture_command_lock = threading.Lock()
capture_process = None
capture_started = False
capture_start_lock = threading.Lock()
startup_status = {}
frame_times = deque(maxlen=120)
client_stats = {}   # id -> (monotonic time, stats dict) pushed by the clients' debug overlays (POST /stats), served back by GET /stats
client_stats_lock = threading.Lock()
STARTED = time.monotonic()
VD_DEFAULT_SIZE = (2556, 1179)   # virtual display size until a client reports its viewport
vd_lock = threading.RLock()
vd = {}            # active virtual display: {'proc', 'displayID', 'x', 'y', 'w', 'h', 'hz'}; empty = none
vd_notice = {'id': 0, 'zh': '', 'en': ''}   # shown once by each client (dismissible toast), keyed by id
last_viewport = []   # [w, h] of the newest client viewport
KEEPALIVE = struct.pack('!IBQ', 9, 3, 0)   # packet type 3: sent to idle viewers so dead sockets are noticed


def validate_settings(value):
    if isinstance(value, dict):   # older clients / the JPEG capture helper do not know the codec or the bitrate
        value = {**{k: DEFAULT_SETTINGS[k] for k in ('codec', 'bitrate') if k not in value}, **value}
    if not isinstance(value, dict) or set(value) != set(DEFAULT_SETTINGS):
        raise ValueError('Incomplete stream settings')
    if value['codec'] not in CODECS:
        raise ValueError('Codec must be h264 or hevc')
    if any(type(value[key]) is not int for key in ('fps', 'width', 'quality', 'bitrate')) or type(value['showTouches']) is not bool:
        raise ValueError('Invalid setting types')
    if value['fps'] not in FPS_CHOICES or value['width'] not in WIDTHS or not 0 <= value['bitrate'] <= 50 or not 20 <= value['quality'] <= 90:
        raise ValueError('FPS, resolution, bitrate, or quality outside the available choices')
    return value.copy()


def send_capture(message):
    with capture_command_lock:
        if capture_process is None or capture_process.poll() is not None:
            raise OSError('Capture is not ready yet')
        capture_process.stdin.write((json.dumps(message) + '\n').encode())
        capture_process.stdin.flush()


def show_contacts(status):
    if not status.get('width') or not status.get('height'):
        return
    points = []
    for contact in status.get('active', []):
        x, y = map(float, contact['point'].strip('{}').split(','))
        points.append({'id': contact['id'], 'x': x / status['width'], 'y': y / status['height']})
    try:
        send_capture({'type': 'touches', 'points': points})
    except OSError:
        pass


def native_params(settings):
    # Full mode: fps -> encoder fps cap, width -> max output width (0 = client's width), bitrate (Mbit/s) -> encoder bitrate, codec -> h264|hevc.
    # bitrate 0 = automatic: 20 Mbit/s HEVC, 25 Mbit/s H.264. Legacy clients only know quality (20-90 -> 2-9 Mbit/s): honoured when they moved it off the default.
    bitrate = settings['bitrate'] * 1_000_000
    if not bitrate and settings['quality'] != DEFAULT_QUALITY:
        bitrate = settings['quality'] * 100_000
    if not bitrate:
        bitrate = 20_000_000 if settings['codec'] == 'hevc' else 25_000_000
    return {'fps': settings['fps'], 'maxWidth': settings['width'], 'bitrate': bitrate, 'codec': settings['codec']}


def save_settings(wanted):
    temporary = BUILD / 'stream-settings.tmp'
    temporary.write_text(json.dumps(wanted))
    temporary.replace(BUILD / 'stream-settings.json')


def apply_settings(value):
    global stream_settings, applied_settings
    auto = False
    if isinstance(value, dict) and 'auto' in value:   # {"auto": true}: the client's adaptive-quality controller; applied now, but not saved
        value = dict(value)
        auto = value.pop('auto') is True
    if isinstance(value, dict) and 'codec' not in value:
        value = {**value, 'codec': stream_settings['codec']}   # a client that does not send the codec keeps the current one
    wanted = validate_settings(value)
    if FULL:
        with settings_lock:
            stream.send(native_params(wanted))
            stream_settings = applied_settings = wanted
            if not auto:
                save_settings(wanted)
        ensure_display()
        return wanted
    if wanted['fps'] not in JPEG_FPS or wanted['width'] not in JPEG_WIDTHS:
        raise ValueError('This FPS or resolution needs full mode (PLAYTOUCH_INJECT=full)')
    with settings_lock:
        expected = {**wanted, 'codec': DEFAULT_SETTINGS['codec'], 'bitrate': 0}   # the capture helper only knows the JPEG settings
        send_capture({'type': 'settings', 'settings': expected})
        with frames:
            if not frames.wait_for(lambda: applied_settings == expected or bool(capture_error), timeout=6) or applied_settings != expected:
                raise ValueError('Settings have not been applied yet. Try again after the picture appears.')
            stream_settings = wanted
        save_settings(wanted)
    return wanted


TEXT_LIMIT = 512   # UTF-16 code units per text op; TouchBridge.m enforces the same limits


def validate_text(req):
    """{"op":"text","insert":str,"backspace":int,"submit":bool} -> only these keys are forwarded to the game."""
    insert, backspace, submit = req.get('insert', ''), req.get('backspace', 0), req.get('submit', False)
    if not isinstance(insert, str) or type(backspace) is not int or type(submit) is not bool:
        raise ValueError('Invalid text request')
    if len(insert.encode('utf-16-le', 'surrogatepass')) // 2 > TEXT_LIMIT or not 0 <= backspace <= TEXT_LIMIT:
        raise ValueError('Text request out of range')
    return {'op': 'text', 'insert': insert, 'backspace': backspace, 'submit': submit}


PAD_SLOTS, PAD_BITS = 4, 15   # controller ids 0..3; button bitmask (A B X Y L1 R1 L3 R3 menu options home up down left right)


def _pad_number(value, low, high):
    if type(value) not in (int, float) or value != value or not low <= value <= high:   # bool is rejected, NaN fails the comparison
        raise ValueError('Pad value out of range')
    return round(float(value), 4)


def validate_pad(req):
    """{"op":"pad","id":0,"state":{"c":0}} | {"c":1,"nm":str,"b":bits,"lt","rt":0..1,"lx","ly","rx","ry":-1..1}; forwarded as a new dict."""
    pad_id, state = req.get('id', 0), req.get('state')
    if type(pad_id) is not int or not 0 <= pad_id < PAD_SLOTS or not isinstance(state, dict) or len(state) > 12:
        raise ValueError('Invalid pad request')
    if state.get('c', 1) in (0, False) and 'c' in state:
        return {'op': 'pad', 'id': pad_id, 'state': {'c': 0}}
    bits = state.get('b', 0)
    if type(bits) is not int or not 0 <= bits < (1 << PAD_BITS):
        raise ValueError('Pad buttons out of range')
    out = {'c': 1, 'b': bits}
    for key in ('lt', 'rt'):
        out[key] = _pad_number(state.get(key, 0), 0, 1)
    for key in ('lx', 'ly', 'rx', 'ry'):
        out[key] = _pad_number(state.get(key, 0), -1, 1)
    name = state.get('nm')
    if name is not None:
        if not isinstance(name, str) or len(name) > 64:
            raise ValueError('Pad name too long')
        out['nm'] = name
    return {'op': 'pad', 'id': pad_id, 'state': out}


VIEWPORT_MIN, VIEWPORT_MAX, VIEWPORT_ASPECT = 200, 8192, 3   # px per side; aspect between 1:3 and 3:1


def validate_viewport(req):
    """{"op":"viewport","w":px,"h":px} -> only these keys are forwarded to the game."""
    w, h = req.get('w'), req.get('h')
    if type(w) is not int or type(h) is not int:
        raise ValueError('Invalid viewport')
    if not (VIEWPORT_MIN <= w <= VIEWPORT_MAX and VIEWPORT_MIN <= h <= VIEWPORT_MAX) or w > h * VIEWPORT_ASPECT or h > w * VIEWPORT_ASPECT:
        raise ValueError('Viewport out of range')
    return {'op': 'viewport', 'w': w, 'h': h}


# ---- 120 fps: the game's CADisplayLink follows the display its window is on. A 60 Hz Mac panel caps it at 60 even without vsync,
# so (full + headless mode, effective fps 120, window's display < 120 Hz) the window is moved onto a 120 Hz virtual display. ----
def set_notice(zh, en):
    vd_notice.update(id=vd_notice['id'] + 1, zh=zh, en=en)
    print(zh, flush=True)


def clear_notice():
    vd_notice.update(zh='', en='')


def notice_fields():
    return {'notice': vd_notice['zh'], 'noticeEn': vd_notice['en'], 'noticeId': vd_notice['id']}


def stop_display(restore=True):
    with vd_lock:
        proc = vd.get('proc')
        if restore and proc and proc.poll() is None:
            try:
                native({'op': 'display', 'off': True})   # window first, then the display goes away
            except (OSError, ValueError):
                pass
        vd.clear()
        if proc:
            try:
                proc.stdin.close()   # EOF = the helper destroys the display and exits
            except OSError:
                pass
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.terminate()


def main_display_hz():
    """The fastest refresh rate the Mac's main screen offers (0 = unknown); asked before the game exists, so no native bridge to ask."""
    try:
        build_virtualdisplay()
        return int(subprocess.run([str(BUILD / 'virtualdisplay'), '--main-hz'], capture_output=True, text=True, timeout=10).stdout.strip() or 0)
    except (OSError, ValueError, subprocess.SubprocessError):
        return 0


def start_display(w, h, launch=False):
    """launch=True: the game does not exist yet; it is told where the display is (PLAYTOUCH_DISPLAY) and moves its own window onto it."""
    build_virtualdisplay()
    log = open(BUILD / 'virtualdisplay.log', 'ab')
    proc = subprocess.Popen([str(BUILD / 'virtualdisplay'), str(w), str(h), '120'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)
    try:
        if not select.select([proc.stdout], [], [], 8)[0]:
            raise ValueError('virtual display helper timed out')
        info = json.loads(proc.stdout.readline())
        if not launch:
            reply = native({'op': 'display', 'x': info['x'], 'y': info['y'], 'w': info['w'], 'h': info['h']})
            if 'error' in reply:
                raise ValueError(reply['error'])
    except (ValueError, OSError, KeyError) as error:
        vd['proc'] = proc
        stop_display(restore=False)
        raise ValueError(str(error))
    vd.update(proc=proc, **info)


def ensure_display():
    """Called when the fps setting or the client's viewport changes, and at startup: starts / stops / resizes the virtual display."""
    if not FULL or not HEADLESS_ASKED:
        return
    with vd_lock:
        if vd and vd['proc'].poll() is not None:   # the helper died: macOS already moved the window back
            vd.clear()
            clear_notice()
        want = stream_settings['fps'] >= 120
        if not want:
            if vd:
                stop_display()
                clear_notice()
                print('已關閉 120Hz 虛擬螢幕，遊戲視窗回到 Mac 螢幕。', flush=True)
            return
        size = tuple(last_viewport) or VD_DEFAULT_SIZE
        if vd:
            if abs(size[0] / size[1] / (vd['w'] / vd['h']) - 1) > 0.01:   # the client's aspect changed: rebuild at the new size
                stop_display()
            else:
                return
        else:
            try:
                screen = native({'op': 'status'}).get('screen') or {}
            except (OSError, ValueError):
                return
            if not screen.get('maxFps') or screen['maxFps'] >= 120:
                return   # the window's own display already does 120 Hz (or the game has no window yet): nothing extra
        try:
            start_display(*size)
        except (ValueError, OSError) as error:
            set_notice('無法建立 120Hz 虛擬螢幕（' + str(error) + '），遊戲只能維持在 Mac 螢幕的 60fps。',
                       'Could not create the 120 Hz virtual display (' + str(error) + '); the game stays at the Mac display\'s 60 fps.')
            return
        try:
            launched = native({'op': 'status'}).get('launchDisplayHz', 0) >= 120
        except (OSError, ValueError):
            launched = False
        if not launched:   # a Unity game reads the screen rate once at launch: it started on the 60 Hz screen, so it needs a restart
            set_notice('已建立 120Hz 虛擬螢幕，但這個遊戲是以 60fps 啟動的，遊戲只在啟動時讀取螢幕幀率。請回到遊戲庫，選好 120 fps 再重新啟動遊戲，120 才會生效。',
                       'A 120 Hz virtual display is up, but this game was launched at 60 fps and reads the screen rate only at launch. Go back to the game library, choose 120 fps and restart the game for 120 to take effect.')
            return
        set_notice('Mac 螢幕只有 60Hz，已改用 120Hz 虛擬螢幕讓遊戲跑 120fps。遊戲內的幀率選項可能也要設成 120；MacBook Air 沒有風扇，長時間可能因過熱而降頻。',
                   'The Mac display is only 60 Hz, so a 120 Hz virtual display is now used to let the game run at 120 fps. The game\'s own FPS option may also need to be set to 120, and a fanless MacBook Air may thermal-throttle after a while.')


def validate_client_stats(req):
    """POST /stats {"id": "...", "stats": {...}}: what a client's debug overlay measured (served back by GET /stats)."""
    ident, stats = (req.get('id'), req.get('stats')) if isinstance(req, dict) else (None, None)
    if not isinstance(ident, str) or not 1 <= len(ident) <= 32 or not all(c.isalnum() or c in '-_' for c in ident) or not isinstance(stats, dict):
        raise ValueError('Invalid stats')
    return ident, stats


def collect_stats():
    """Everything the debug overlay shows, as JSON: this host's relay, the game's encoder / clock, and the last report of each client."""
    game = None
    try:
        game = native({'op': 'stats'})
    except (OSError, ValueError) as error:
        game = {'error': str(error)}
    now = time.monotonic()
    with client_stats_lock:
        for key in [k for k, (t, _) in client_stats.items() if now - t > 30]:
            del client_stats[key]
        clients = {k: {**v, 'ageMs': round((now - t) * 1000)} for k, (t, v) in client_stats.items()}
    with vd_lock:
        virtual = {'active': bool(vd), 'hz': vd.get('hz', 0), 'w': vd.get('w', 0), 'h': vd.get('h', 0), 'displayID': vd.get('displayID', 0),
                   'presentFps': (game or {}).get('presentFps'), 'screen': (game or {}).get('screen')}
    return {'inject': INJECT, 'uptimeS': round(now - STARTED), 'settings': stream_settings, 'virtualDisplay': virtual, **notice_fields(),
            'host': {'viewers': len(stream.viewers), 'relayFps': stream.fps(), 'relayKbps': stream.kbps(), 'packets': stream.count, 'keyframes': stream.keys,
                     'streamError': stream.error if FULL else capture_error},
            'audio': {'viewers': len(audio.viewers), 'kbps': audio.kbps(), 'error': audio.error, 'macMuted': mute['saved'] is not None, 'mode': AUDIO_MODE,
                      'source': audio_source(game)},
            'mic': mic_stats(),
            'game': game, 'clients': clients}


def audio_source(game):
    """Which capture path delivers the game's audio: the in-game hook path(s) that actually produced samples (AudioUnit:RemoteIO, AVAudioEngine, ...), or ScreenCaptureKit."""
    if AUDIO_MODE == 'sck':
        return 'ScreenCaptureKit'
    return ((game or {}).get('audio') or {}).get('source') or ''


def native(req):
    with native_lock, socket.create_connection(('127.0.0.1', NATIVE_PORT), timeout=2) as conn:
        conn.sendall((json.dumps({**req, 'token': TOKEN}) + '\n').encode())
        data = bytearray()
        while block := conn.recv(16384):
            data.extend(block)
            if len(data) > 65536:
                raise ValueError('Native reply too large')
        result = json.loads(data)
    show_contacts(result)
    return result


def build_dylib():
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    sources = ['TouchBridge.m', 'Gamepad.m', 'Mic.m', 'AudioTap.m'] + (['FrameTap.m', 'Headless.m', 'Viewport.m'] if FULL else [])
    dylib = BUILD / DYLIB_NAME
    newest = max((ROOT / name).stat().st_mtime for name in sources)
    if not dylib.exists() or dylib.stat().st_mtime < newest:
        frameworks = ['UIKit', 'Foundation'] + (['CoreGraphics', 'Metal', 'QuartzCore', 'VideoToolbox', 'CoreMedia', 'CoreVideo', 'IOSurface'] if FULL else [])
        command = ['xcrun', 'clang', '-dynamiclib', '-fobjc-arc', '-target', 'arm64-apple-ios15.0-macabi', '-isysroot', sdk,
                   '-iframework', sdk + '/System/iOSSupport/System/Library/Frameworks']
        if FULL:
            command.append('-DPLAYTOUCH_FULL')   # also enables the sendEvent: diagnostics in TouchBridge.m
        for name in frameworks:
            command += ['-framework', name]
        subprocess.run(command + [str(ROOT / name) for name in sources] + ['-o', str(dylib)], check=True)
        subprocess.run(['codesign', '--force', '--sign', '-', str(dylib)], check=True)
    RUNTIME.mkdir(parents=True, exist_ok=True)
    shutil.copy2(dylib, RUNTIME / dylib.name)


def build_capture():
    capture = BUILD / 'capture'
    if not capture.exists() or capture.stat().st_mtime < (ROOT / 'Capture.swift').stat().st_mtime:
        subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-O', '-target', 'arm64-apple-macos14.0', str(ROOT / 'Capture.swift'), '-o', str(capture)], check=True)


def build_audio():
    helper = BUILD / 'audio'
    if not helper.exists() or helper.stat().st_mtime < (ROOT / 'Audio.swift').stat().st_mtime:
        subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-O', '-target', 'arm64-apple-macos14.0', str(ROOT / 'Audio.swift'), '-o', str(helper)], check=True)


def build_virtualdisplay():
    helper = BUILD / 'virtualdisplay'
    sources = [ROOT / 'VirtualDisplay.swift', ROOT / 'VirtualDisplayPrivate.h']
    if not helper.exists() or helper.stat().st_mtime < max(source.stat().st_mtime for source in sources):
        subprocess.run(['xcrun', 'swiftc', '-O', '-target', 'arm64-apple-macos14.0', '-import-objc-header', str(sources[1]), str(sources[0]), '-o', str(helper)], check=True)


def build():
    BUILD.mkdir(exist_ok=True)
    build_dylib()
    try:
        build_audio()   # game audio -> iPhone is optional: a failed build only switches it off
    except (subprocess.CalledProcessError, OSError) as error:
        print('音訊輔助程式編譯失敗，手機不會有遊戲聲音：' + str(error), flush=True)
    if FULL:
        build_virtualdisplay()
    else:
        build_capture()


def start_screen_capture():
    # Minimal mode always; full mode only if a browser asks for the JPEG fallback (needs Screen Recording permission).
    global capture_started
    with capture_start_lock:
        if capture_started:
            return
        capture_started = True
    build_capture()
    threading.Thread(target=capture_video, args=(startup_status,), daemon=True).start()


def ensure_cert():
    cert, key, marker = BUILD / 'tls.crt', BUILD / 'tls.key', BUILD / 'tls.ip'
    if not (cert.exists() and key.exists() and marker.exists() and marker.read_text() == LAN_IP):
        subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '825', '-subj', '/CN=PlayTouch',
                        '-addext', f'subjectAltName=IP:{LAN_IP},IP:127.0.0.1', '-keyout', str(key), '-out', str(cert)],
                       check=True, capture_output=True)
        key.chmod(0o600)
        marker.write_text(LAN_IP)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    return context


class Viewer:
    """One browser watching /stream: a bounded packet queue that always restarts at a keyframe."""
    MAX_BYTES = 2_000_000

    def __init__(self):
        self.cond = threading.Condition()
        self.items = deque()
        self.size = 0
        self.need_key = True

    def push(self, ptype, packet):
        overflow = False
        with self.cond:
            if ptype == 2 and self.need_key:
                return False
            if ptype == 1:
                self.need_key = False
            self.items.append(packet)
            self.size += len(packet)
            if self.size > self.MAX_BYTES:   # browser too slow: drop everything and wait for a fresh keyframe
                self.items.clear()
                self.size = 0
                self.need_key = overflow = True
            self.cond.notify()
        return overflow

    def get(self, timeout):
        with self.cond:
            if not self.items:
                self.cond.wait(timeout)
            if not self.items:
                return None
            packet = self.items.popleft()
            self.size -= len(packet)
            return packet


class NativeStream:
    """Client of FrameTap's loopback port inside the game; relays its packets unchanged to browsers."""

    def __init__(self):
        self.lock = threading.Lock()
        self.send_lock = threading.Lock()
        self.viewers = set()
        self.sock = None
        self.config = None
        self.error = 'not connected yet'
        self.count = 0
        self.keys = 0
        self.times = deque(maxlen=240)
        self.byte_times = deque(maxlen=2000)   # (time, packet size) for the relay bitrate

    def send(self, message):
        with self.send_lock:
            if self.sock is None:
                raise OSError('Video stream is not ready yet')
            self.sock.sendall((json.dumps(message) + '\n').encode())

    def try_send(self, message):
        try:
            self.send(message)
        except OSError:
            pass

    def add_viewer(self):
        viewer = Viewer()
        with self.lock:
            if self.config:
                viewer.items.append(self.config)
                viewer.size = len(self.config)
            self.viewers.add(viewer)
        self.try_send({'active': True, 'keyframe': True})
        return viewer

    def remove_viewer(self, viewer):
        with self.lock:
            self.viewers.discard(viewer)
            idle = not self.viewers
        if idle:
            self.try_send({'active': False})

    def fps(self):
        now = time.monotonic()
        recent = [t for t in list(self.times) if now - t < 2]
        return round((len(recent) - 1) / (recent[-1] - recent[0]), 1) if len(recent) > 1 else 0

    def run(self):
        while True:
            try:
                with socket.create_connection(('127.0.0.1', VIDEO_PORT), timeout=3) as conn:
                    conn.settimeout(None)
                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    self.sock = conn
                    conn.sendall((json.dumps({'token': TOKEN}) + '\n').encode())
                    self.send(native_params(stream_settings))
                    self.send({'active': bool(self.viewers), 'keyframe': True})
                    self.error = ''
                    reader = conn.makefile('rb')
                    while True:
                        header = read_exact(reader, 4)
                        size, = struct.unpack('!I', header)
                        if not 9 <= size <= 8_000_000:
                            raise ValueError('Invalid video packet size')
                        body = read_exact(reader, size)
                        self.publish(body[0], header + body)
            except (OSError, EOFError, ValueError) as error:
                self.error = str(error) or error.__class__.__name__
            finally:
                self.sock = None
            time.sleep(1)

    def kbps(self):
        now = time.monotonic()
        recent = [(t, n) for t, n in list(self.byte_times) if now - t < 2]
        return round(sum(n for _, n in recent) * 8 / 1000 / 2) if recent else 0

    def publish(self, ptype, packet):
        self.byte_times.append((time.monotonic(), len(packet)))
        if ptype == 0:
            self.config = packet
        else:
            self.count += 1
            self.keys += ptype == 1
            self.times.append(time.monotonic())
        with self.lock:
            viewers = list(self.viewers)
        if any([viewer.push(ptype, packet) for viewer in viewers]):
            self.try_send({'keyframe': True})


stream = NativeStream()


class AudioViewer:
    """One client on /audio: a small bounded queue (old audio is worthless, so overflow drops the oldest packets, never the config)."""
    MAX_BYTES = 150_000

    def __init__(self):
        self.cond = threading.Condition()
        self.items = deque()
        self.size = 0

    def push(self, packet, config=False):
        with self.cond:
            self.items.append((config, packet))
            self.size += len(packet)
            while self.size > self.MAX_BYTES:
                for index, (is_config, old) in enumerate(self.items):
                    if not is_config:
                        del self.items[index]
                        self.size -= len(old)
                        break
                else:
                    break
            self.cond.notify()

    def get(self, timeout):
        with self.cond:
            if not self.items:
                self.cond.wait(timeout)
            if not self.items:
                return None
            _, packet = self.items.popleft()
            self.size -= len(packet)
            return packet


class AudioRelay:
    """Runs build/audio (ScreenCaptureKit, only the game's app audio) while at least one client listens on /audio, and relays its packets
    unchanged ([u32 length][u8 type][u64 pts][payload]; pts = microseconds on CLOCK_UPTIME_RAW, i.e. video capture time = ptsBaseUs + video pts)."""

    def __init__(self):
        self.lock = threading.Lock()
        self.viewers = set()
        self.config = None
        self.error = ''
        self.process = None
        self.thread = None
        self.byte_times = deque(maxlen=2000)

    @property
    def available(self):
        return AUDIO_MODE == 'hook' or (BUILD / 'audio').exists()

    def add_viewer(self):
        viewer = AudioViewer()
        with self.lock:
            if self.config:
                viewer.push(self.config, config=True)
            self.viewers.add(viewer)
            if self.thread is None or not self.thread.is_alive():
                self.thread = threading.Thread(target=self.run if AUDIO_MODE == 'sck' else self.run_hook, daemon=True)
                self.thread.start()
        return viewer

    def remove_viewer(self, viewer):
        with self.lock:
            self.viewers.discard(viewer)

    def kbps(self):
        now = time.monotonic()
        recent = [n for t, n in list(self.byte_times) if now - t < 2]
        return round(sum(recent) * 8 / 1000 / 2)

    def game_pid(self):
        pid = startup_status.get('pid')
        if not pid:
            try:
                pid = native({'op': 'status'}).get('pid')
            except (OSError, ValueError):
                pid = None
        return int(pid) if pid else 0

    def stop_process(self):
        process, self.process = self.process, None
        if process and process.poll() is None:
            try:
                process.stdin.close()   # the helper exits when its stdin closes
            except OSError:
                pass
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.terminate()

    def run_hook(self):
        """Hook mode: ask the game (AudioTap.m) to start capturing while someone listens, read its loopback audio port, relay the packets unchanged."""
        failures = 0
        while True:
            with self.lock:
                if not self.viewers:
                    self.config = None
                    break
            started = time.monotonic()
            try:
                reply = native({'op': 'audio', 'on': True})
                if 'error' in reply:
                    raise OSError(reply['error'])
                conn = None
                for _ in range(30):   # the game opens its audio port while handling the request; retry briefly
                    try:
                        conn = socket.create_connection(('127.0.0.1', AUDIO_PORT), timeout=1)
                        break
                    except OSError:
                        time.sleep(.1)
                if conn is None:
                    raise OSError('The game did not open its audio port')
                with conn:
                    conn.settimeout(2)
                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    conn.sendall((json.dumps({'token': TOKEN}) + '\n').encode())
                    self.error = ''
                    while True:
                        if not self.viewers:
                            break
                        header = self.recv_exact(conn, 4, idle=True)
                        if header is None:   # nothing is playing: keep waiting (the game only sends while it renders audio)
                            continue
                        size, = struct.unpack('!I', header)
                        if not 9 <= size <= 100_000:
                            raise ValueError('Invalid audio packet size')
                        body = self.recv_exact(conn, size)
                        self.publish(body[0], header + body)
                        failures = 0
            except (OSError, EOFError, ValueError) as error:
                self.error = str(error) or error.__class__.__name__
                failures += 1
            with self.lock:
                idle = not self.viewers
            if idle:
                try:
                    native({'op': 'audio', 'on': False})
                except (OSError, ValueError):
                    pass
            if time.monotonic() - started < 3:
                time.sleep(min(5, 1 + failures))

    def run(self):
        failures = 0
        while True:
            with self.lock:
                if not self.viewers:
                    self.config = None
                    break
            pid = self.game_pid()
            if not pid:
                self.error = 'game process not found'
                time.sleep(1)
                continue
            log = open(BUILD / 'audio.log', 'ab')
            try:
                self.process = subprocess.Popen([str(BUILD / 'audio'), 'serve', str(pid), str(AUDIO_PORT)], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                                stderr=log, env={**os.environ, 'PLAYTOUCH_TOKEN': TOKEN})
            except OSError as error:
                self.error = str(error)
                time.sleep(2)
                continue
            started = time.monotonic()
            try:
                conn = None
                for _ in range(100):   # the helper first looks for the game's app (up to 60 s), then listens
                    if self.process.poll() is not None:
                        raise OSError('audio helper exited (%s); see build/audio.log - it needs the Screen Recording permission' % self.process.returncode)
                    try:
                        conn = socket.create_connection(('127.0.0.1', AUDIO_PORT), timeout=1)
                        break
                    except OSError:
                        time.sleep(.3)
                if conn is None:
                    raise OSError('audio helper did not start listening')
                with conn:
                    conn.settimeout(2)
                    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    conn.sendall((json.dumps({'token': TOKEN}) + '\n').encode())
                    self.error = ''
                    while True:
                        if not self.viewers:
                            break
                        header = self.recv_exact(conn, 4, idle=True)
                        if header is None:   # the game is silent: re-check that someone still listens
                            with self.lock:
                                if not self.viewers:
                                    break
                            continue
                        size, = struct.unpack('!I', header)
                        if not 9 <= size <= 100_000:
                            raise ValueError('Invalid audio packet size')
                        body = self.recv_exact(conn, size)
                        self.publish(body[0], header + body)
                        failures = 0
            except (OSError, EOFError, ValueError) as error:
                self.error = str(error) or error.__class__.__name__
                failures += 1
            finally:
                self.stop_process()
            if time.monotonic() - started < 3:   # failing at once (no permission, no such app): back off instead of spinning
                time.sleep(min(5, 1 + failures))
        self.stop_process()

    @staticmethod
    def recv_exact(conn, count, idle=False):
        """Exactly `count` bytes; with idle=True a timeout before the first byte returns None (socket timeouts are safe to retry on a raw socket)."""
        data = bytearray()
        while len(data) < count:
            try:
                block = conn.recv(count - len(data))
            except socket.timeout:
                if idle and not data:
                    return None
                continue
            if not block:
                raise EOFError('Audio helper closed the connection')
            data.extend(block)
        return bytes(data)

    def publish(self, ptype, packet):
        self.byte_times.append((time.monotonic(), len(packet)))
        if ptype == 0:
            self.config = packet
        with self.lock:
            viewers = list(self.viewers)
        for viewer in viewers:
            viewer.push(packet, config=ptype == 0)


audio = AudioRelay()


# ---- "Mac mute": keep the Mac quiet while the phone plays the game. A lease: the client re-asserts it every few seconds, so a client that
# disappears (crash, Wi-Fi) cannot leave the Mac muted. The previous state is restored on unmute, lease expiry and host exit.
MUTE_LEASE = 15
mute_lock = threading.Lock()
mute = {'saved': None, 'until': 0.0, 'thread': None}


def audio_output(*args):
    try:
        out = subprocess.run([str(BUILD / 'audio'), 'output', *args], capture_output=True, text=True, timeout=5)
        return json.loads(out.stdout) if out.returncode == 0 else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def osascript(code):
    try:
        return subprocess.run(['osascript', '-e', code], capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ''


def mac_mute_on():
    if mute['saved'] is None:
        state = audio_output('get')
        if state and state.get('canMute'):
            mute['saved'] = {'how': 'mute', 'muted': bool(state.get('muted'))}
            audio_output('set', '1', '-')
        elif state and state.get('canVolume') and state.get('volume') is not None:
            mute['saved'] = {'how': 'volume', 'volume': state['volume']}
            audio_output('set', '-', '0')
        else:   # an output without mute / volume controls over CoreAudio: let the system's own scripting try
            was = osascript('output muted of (get volume settings)') == 'true'
            mute['saved'] = {'how': 'osa', 'muted': was}
            osascript('set volume with output muted')
    mute['until'] = time.monotonic() + MUTE_LEASE
    if mute['thread'] is None or not mute['thread'].is_alive():
        mute['thread'] = threading.Thread(target=mute_watchdog, daemon=True)
        mute['thread'].start()


def mac_mute_off():
    saved, mute['saved'] = mute['saved'], None
    if not saved:
        return
    if saved['how'] == 'mute':
        audio_output('set', '1' if saved['muted'] else '0', '-')
    elif saved['how'] == 'volume':
        audio_output('set', '-', '%.4f' % saved['volume'])
    else:
        osascript('set volume %s output muted' % ('with' if saved['muted'] else 'without'))


def set_mac_mute(on):
    with mute_lock:
        mac_mute_on() if on else mac_mute_off()
        return mute['saved'] is not None


def mute_watchdog():
    while True:
        time.sleep(2)
        with mute_lock:
            if mute['saved'] is None:
                return
            if time.monotonic() > mute['until']:
                mac_mute_off()
                return


atexit.register(lambda: set_mac_mute(False))


# ---- microphone: iPhone -> game (inside the game, opt-in). POST /mic is one long chunked upload of 16 kHz mono int16 LE PCM; it is re-cut into
# 20 ms packets ([u32 length][PCM]) for the game's loopback mic port. Mic.m (in the dylib) hooks the game's audio input lazily when the upload starts.
MIC_PACKET = 640   # bytes = 20 ms
mic_lock = threading.Lock()
mic_state = {'generation': 0, 'active': False, 'bytes': 0, 'error': '', 'hooks': []}


def mic_stats():
    return {'active': mic_state['active'], 'bytes': mic_state['bytes'], 'error': mic_state['error'], 'hooks': mic_state['hooks']}


def read_request_body(rfile, headers):
    """Yields the request body in pieces: chunked transfer encoding, or Content-Length."""
    if 'chunked' in headers.get('Transfer-Encoding', '').lower():
        while True:
            line = rfile.readline(64)
            if not line:
                raise EOFError('Upload ended')
            size = int(line.split(b';')[0].strip() or b'0', 16)
            if size == 0:
                rfile.readline(64)
                return
            if size > 1_000_000:
                raise ValueError('Chunk too large')
            data = rfile.read(size)
            if len(data) != size:
                raise EOFError('Upload ended')
            rfile.readline(4)   # the CRLF after the chunk
            yield data
        return
    remaining = int(headers.get('Content-Length', '0'))
    if not 0 < remaining <= 64_000_000:
        raise ValueError('Invalid mic upload size')
    while remaining:
        data = rfile.read(min(remaining, 65536))
        if not data:
            raise EOFError('Upload ended')
        remaining -= len(data)
        yield data


def mic_open():
    """Arms the game's mic hooks (idempotent) and connects to its loopback mic port."""
    reply = native({'op': 'mic', 'on': True})
    if 'error' in reply:
        raise OSError(reply['error'])
    mic_state['hooks'] = reply.get('hooks', [])
    for _ in range(20):   # the listener thread starts asynchronously
        try:
            conn = socket.create_connection(('127.0.0.1', MIC_PORT), timeout=2)
            conn.settimeout(5)
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn.sendall((json.dumps({'token': TOKEN}) + '\n').encode())
            return conn
        except OSError:
            time.sleep(.1)
    raise OSError('The game did not open its microphone port')


def relay_mic(rfile, headers):
    """Returns the number of bytes forwarded. Raises on errors; a newer upload replaces this one."""
    with mic_lock:
        mic_state['generation'] += 1
        generation = mic_state['generation']
    conn = mic_open()
    sent, pending = 0, b''
    mic_state.update(active=True, error='')
    try:
        for data in read_request_body(rfile, headers):
            if mic_state['generation'] != generation:
                break   # replaced by a newer upload
            pending += data
            while len(pending) >= MIC_PACKET:
                conn.sendall(struct.pack('!I', MIC_PACKET) + pending[:MIC_PACKET])
                pending = pending[MIC_PACKET:]
                sent += MIC_PACKET
            mic_state['bytes'] += len(data)
    finally:
        conn.close()
        with mic_lock:
            if mic_state['generation'] == generation:
                mic_state['active'] = False
                try:
                    native({'op': 'mic', 'on': False})   # the game hears silence again
                except (OSError, ValueError):
                    pass
    return sent


def read_exact(stream, count):
    result = bytearray()
    while len(result) < count:
        block = stream.read(count - len(result))
        if not block:
            raise EOFError('Capture ended')
        result.extend(block)
    return bytes(result)


def capture_video(status):
    global latest_frame, frame_number, capture_error, capture_process, applied_settings
    log = open(BUILD / 'capture.log', 'ab')
    process = subprocess.Popen([str(BUILD / 'capture'), str(status['pid']), str(status['width']), str(status['height']), json.dumps(stream_settings)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)
    capture_process = process
    children.append(process)
    show_contacts(status)
    try:
        while True:
            size, = struct.unpack('!I', read_exact(process.stdout, 4))
            if not 0 < size <= 10_000_000:
                raise ValueError('Invalid capture frame size')
            frame = read_exact(process.stdout, size)
            if frame.startswith(b'{'):
                message = json.loads(frame)
                if message.get('type') == 'settings':
                    with frames:
                        applied_settings = validate_settings(message['settings'])
                        frames.notify_all()
                continue
            with frames:
                latest_frame = frame
                frame_number += 1
                frame_times.append(time.monotonic())
                frames.notify_all()
    except (EOFError, ValueError) as error:
        capture_error = str(error)
        print('The picture stopped. Check the Screen Recording permission and build/capture.log.', flush=True)
    finally:
        process.terminate()
        log.close()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass  # Tokens and game frames must not end up in access logs.

    def reply(self, code, body, content_type='application/json'):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Frame-Options', 'DENY')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.end_headers()
        self.wfile.write(body)

    def allowed_host(self):
        return self.headers.get('Host') in (f'127.0.0.1:{PORT}', f'{LAN_IP}:{PORT}')

    def valid_token(self, value):
        return bool(TOKEN and value and hmac.compare_digest(value, TOKEN))

    def do_GET(self):
        url = urlsplit(self.path)
        if not self.allowed_host():
            return self.reply(403, {'error': 'Invalid host'})
        if url.path == '/':
            return self.reply(200, (ROOT / 'index.html').read_bytes(), 'text/html; charset=utf-8')
        authenticated = self.valid_token(self.headers.get('X-PlayTouch-Token'))
        if url.path == '/settings' and authenticated:
            return self.reply(200, {'settings': stream_settings, 'applied': applied_settings, 'inject': INJECT, 'audio': audio.available})
        if url.path == '/stream' and authenticated:
            return self.relay_stream()
        if url.path == '/audio' and authenticated:
            return self.relay_audio()
        if url.path in ('/frame', '/video') and FULL and (authenticated or self.valid_token(parse_qs(url.query).get('token', [''])[0])):
            start_screen_capture()   # JPEG fallback for browsers without WebCodecs
        if url.path == '/frame' and authenticated:
            try:
                after = int(parse_qs(url.query).get('after', ['-1'])[0])
            except ValueError:
                return self.reply(400, {'error': 'Invalid frame number'})
            with frames:
                # A restarted host resets its counter; an old browser cursor must also resume.
                fresh = frames.wait_for(lambda: frame_number != after and bool(latest_frame), timeout=5)
                data, number = latest_frame, frame_number
            if not fresh:
                return self.reply(204, b'')
            self.send_response(200)
            self.send_header('Content-Type', 'image/jpeg')
            self.send_header('Content-Length', str(len(data)))
            self.send_header('X-Frame-Number', str(number))
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            self.wfile.write(data)
            return
        if url.path == '/ping' and authenticated:   # clock exchange + RTT for the debug overlay: the game's clock, same clock as the packet pts
            try:
                result = native({'op': 'ping'})
            except (OSError, ValueError) as error:
                return self.reply(503, {'error': str(error)})
            if 'error' in result or 'nowUs' not in result:
                return self.reply(503, {'error': result.get('error', 'ping not supported')})
            return self.reply(200, {'ok': True, 'nowUs': result['nowUs'], 'ptsBaseUs': result.get('ptsBaseUs', 0)})
        if url.path == '/stats' and authenticated:
            return self.reply(200, collect_stats())
        if url.path == '/health' and authenticated:
            try:
                if FULL:
                    return self.reply(200, {**native({'op': 'status'}), 'inject': INJECT, 'videoFrames': stream.count, 'captureError': stream.error,
                                            'settings': stream_settings, 'encoderFPS': stream.fps(), 'viewers': len(stream.viewers), **notice_fields(), 'virtualDisplay': {'active': bool(vd), 'hz': vd.get('hz', 0)}})
                now = time.monotonic()
                with frames:
                    recent = [t for t in frame_times if now - t < 2]
                capture_fps = round((len(recent) - 1) / (recent[-1] - recent[0]), 1) if len(recent) > 1 else 0
                return self.reply(200, {**native({'op': 'status'}), 'inject': INJECT, 'videoFrames': frame_number, 'captureError': capture_error, 'settings': stream_settings, 'captureFPS': capture_fps, **notice_fields()})
            except (OSError, ValueError) as error:
                return self.reply(503, {'error': str(error)})
        if url.path != '/video' or not self.valid_token(parse_qs(url.query).get('token', [''])[0]):
            return self.reply(403, {'error': 'Unauthorized'})
        self.send_response(200)
        self.send_header('Content-Type', 'multipart/x-mixed-replace; boundary=frame')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Connection', 'close')
        self.end_headers()
        previous = -1
        try:
            while True:
                with frames:
                    frames.wait_for(lambda: frame_number != previous and bool(latest_frame), timeout=5)
                    if not latest_frame:
                        continue
                    data, previous = latest_frame, frame_number
                self.wfile.write(b'--frame\r\nContent-Type: image/jpeg\r\nContent-Length: ' + str(len(data)).encode() + b'\r\n\r\n' + data + b'\r\n')
                self.wfile.flush()
        except (OSError, ConnectionError):
            pass
        self.close_connection = True

    def relay_stream(self):
        # Long-lived chunked response: each chunk is one FrameTap packet (4-byte length, type, 8-byte pts, payload).
        if not FULL:
            return self.reply(404, {'error': 'Native stream needs PLAYTOUCH_INJECT=full'})
        viewer = stream.add_viewer()
        self.send_response(200)
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Transfer-Encoding', 'chunked')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Connection', 'close')
        self.end_headers()
        try:
            while True:
                packet = viewer.get(5) or KEEPALIVE
                self.wfile.write(b'%x\r\n' % len(packet) + packet + b'\r\n')
        except OSError:
            pass
        finally:
            stream.remove_viewer(viewer)
        self.close_connection = True

    def relay_audio(self):
        # Same chunked framing as /stream: each chunk is one packet (config first). 404 when the helper could not be built.
        if not audio.available:
            return self.reply(404, {'error': 'Audio needs the build/audio helper (Audio.swift) in PLAYTOUCH_AUDIO=sck mode'})
        viewer = audio.add_viewer()
        self.send_response(200)
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Transfer-Encoding', 'chunked')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Connection', 'close')
        self.end_headers()
        try:
            while True:
                packet = viewer.get(5) or KEEPALIVE
                self.wfile.write(b'%x\r\n' % len(packet) + packet + b'\r\n')
        except OSError:
            pass
        finally:
            audio.remove_viewer(viewer)
        self.close_connection = True

    def do_POST(self):
        if self.path not in ('/input', '/settings', '/keyframe', '/stats', '/mute', '/mic') or not self.allowed_host() or not self.valid_token(self.headers.get('X-PlayTouch-Token')):
            self.close_connection = True
            return self.reply(403, {'error': 'Unauthorized'})
        if self.headers.get('Origin') not in (None, f'{SCHEME}://127.0.0.1:{PORT}', f'{SCHEME}://{LAN_IP}:{PORT}'):
            self.close_connection = True
            return self.reply(403, {'error': 'Invalid origin'})
        if self.path == '/mic':
            try:
                sent = relay_mic(self.rfile, self.headers)
            except (OSError, EOFError, ValueError) as error:
                mic_state['error'] = str(error) or error.__class__.__name__
                self.close_connection = True
                return self.reply(503, {'error': mic_state['error']})
            return self.reply(200, {'ok': True, 'bytes': sent})
        if self.path == '/keyframe':
            stream.try_send({'keyframe': True})   # browser decoder fell behind and wants a fresh keyframe
            return self.reply(200, {'ok': True})
        try:
            count = int(self.headers.get('Content-Length', '0'))
            if not 0 < count <= 16000:
                raise ValueError('Invalid request size')
            req = json.loads(self.rfile.read(count))
            if self.path == '/settings':
                return self.reply(200, {'settings': apply_settings(req)})
            if self.path == '/mute':   # {"on": true|false}: mute the Mac's output (a 15 s lease: send again to keep it)
                if not isinstance(req, dict) or type(req.get('on')) is not bool:
                    raise ValueError('Invalid mute request')
                return self.reply(200, {'ok': True, 'muted': set_mac_mute(req['on'])})
            if self.path == '/stats':
                ident, stats = validate_client_stats(req)
                with client_stats_lock:
                    client_stats[ident] = (time.monotonic(), stats)
                    while len(client_stats) > 8:
                        del client_stats[min(client_stats, key=lambda k: client_stats[k][0])]
                return self.reply(200, {'ok': True})
            if not isinstance(req, dict) or req.get('op') not in ('touch', 'reset', 'status', 'keepalive', 'text', 'viewport', 'pad'):
                raise ValueError('Invalid operation')
            hap = req.get('hap') is True   # opt-in: this client plays game haptics (the reply carries "haptics":[{kind,intensity,durationMs}])
            if req['op'] == 'text':
                req = validate_text(req)
            if req['op'] == 'pad':
                req = {**validate_pad(req), 'hap': hap}
            elif hap or 'hap' in req:
                req = {**req, 'hap': hap}
            if req['op'] == 'viewport':
                req = validate_viewport(req)
                last_viewport[:] = [req['w'], req['h']]
                result = native(req)
                threading.Thread(target=ensure_display, daemon=True).start()   # a new aspect while the virtual display is up rebuilds it
                if 'error' in result:   # minimal mode ("viewport needs full mode") or a build without it: not an error for the client
                    return self.reply(200, {'ok': False, 'ignored': True, 'error': result['error'], 'viewport': {'w': req['w'], 'h': req['h'], 'applied': False}})
                return self.reply(200, result)
            result = native(req)
            if req['op'] in ('status', 'keepalive') and 'error' not in result:
                result = {**result, **notice_fields()}   # the clients poll these: they show the notice once, as a toast
            return self.reply(400 if 'error' in result else 200, result)
        except (ValueError, OSError) as error:
            self.close_connection = True
            return self.reply(400, {'error': str(error)})


def lan_ip():
    # 找預設路由那張網卡的 IP；不真的送封包
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(('192.168.0.1', 9)); return s.getsockname()[0]
        except OSError:
            return '127.0.0.1'


def pick_app():
    apps = sorted(APPS.glob('*.app')) if APPS.exists() else []
    want = os.environ.get('PLAYTOUCH_APP')
    if want:
        apps = [a for a in apps if a.stem == want or a.name == want]
    if len(apps) != 1:
        names = '\n  '.join(a.stem for a in sorted(APPS.glob('*.app'))) if APPS.exists() else '（PlayCover 裡還沒有遊戲）'
        raise SystemExit('請用 PLAYTOUCH_APP=<bundle id> 指定遊戲：\n  ' + names)
    info = apps[0] / 'Info.plist'
    exe = subprocess.check_output(['/usr/libexec/PlistBuddy', '-c', 'Print :CFBundleExecutable', str(info)], text=True).strip()
    return apps[0] / exe


def main():
    global TOKEN, stream_settings, APP, LAN_IP, startup_status
    APP = pick_app()
    LAN_IP = os.environ.get('PLAYTOUCH_HOST') or lan_ip()
    print('注入模式：' + ('full（觸控 + 原生畫面輸出，不需要螢幕錄製權限）' if FULL else 'minimal（只有觸控）'), flush=True)
    if HEADLESS:
        print('無頭模式：遊戲視窗在 Mac 上不可見（透明、不進 Dock / Cmd-Tab），遊戲照常全速渲染。要看到視窗請設 PLAYTOUCH_HEADLESS=0。', flush=True)
    elif 'PLAYTOUCH_HEADLESS' in os.environ and HEADLESS_ASKED:
        print('注意：無頭模式（PLAYTOUCH_HEADLESS）需要 full 模式，請改用 PLAYTOUCH_INJECT=full。目前照常執行，遊戲視窗會正常顯示。', flush=True)
    build()
    try:
        stream_settings = validate_settings(json.loads((BUILD / 'stream-settings.json').read_text()))
    except (OSError, ValueError):
        stream_settings = DEFAULT_SETTINGS.copy()
    if FULL and os.environ.get('PLAYTOUCH_CODEC') in CODECS:   # set by daemon.py: the codec chosen in the app for this start
        stream_settings = {**stream_settings, 'codec': os.environ['PLAYTOUCH_CODEC']}
    if FULL and os.environ.get('PLAYTOUCH_FPS', '').isdigit() and int(os.environ['PLAYTOUCH_FPS']) in FPS_CHOICES:   # the fps chosen in the app's start sheet
        stream_settings = {**stream_settings, 'fps': int(os.environ['PLAYTOUCH_FPS'])}
        save_settings(stream_settings)
    session = BUILD / 'session.json'
    if session.exists():
        TOKEN = json.loads(session.read_text())['token']
    else:
        TOKEN = secrets.token_hex(32)
    try:
        status = native({'op': 'status'})
    except OSError:
        running = subprocess.run(['pgrep', '-x', APP.name], capture_output=True, text=True)
        if running.returncode == 0:
            raise SystemExit(f'先把 {APP.name} 關掉再執行 Start.command，遊戲必須由 bridge 帶著觸控模組啟動。')
        # 保留同一個 token，手機不用每次重新綁定；PLAYTOUCH_NEW_TOKEN=1 可換新（舊的配對立即失效）
        if not TOKEN or os.environ.get('PLAYTOUCH_NEW_TOKEN') == '1':
            TOKEN = secrets.token_hex(32)
        session.write_text(json.dumps({'token': TOKEN}))
        session.chmod(0o600)
        env = {**os.environ, 'DYLD_INSERT_LIBRARIES': str(RUNTIME / DYLIB_NAME), 'PLAYTOUCH_TOKEN': TOKEN, 'PLAYTOUCH_HEADLESS': '1' if HEADLESS else '0', 'PLAYTOUCH_AUDIO': AUDIO_MODE}
        if FULL and HEADLESS_ASKED and stream_settings['fps'] >= 120 and 0 < main_display_hz() < 120:
            # 120 fps wanted on a 60 Hz Mac: the game reads its screen rate at launch, so the virtual display must exist first
            try:
                start_display(*VD_DEFAULT_SIZE, launch=True)
                env['PLAYTOUCH_DISPLAY'] = '%d,%d,%d,%d,%d' % (vd['x'], vd['y'], vd['w'], vd['h'], round(vd['hz']))
                print('Mac 螢幕只有 60Hz：已先建立 120Hz 虛擬螢幕再啟動遊戲，讓遊戲一開始就以 120Hz 為準。', flush=True)
            except (ValueError, OSError) as error:
                print('啟動前無法建立 120Hz 虛擬螢幕（' + str(error) + '），遊戲會照常啟動。', flush=True)
        game_log = open(BUILD / 'game.log', 'ab')
        subprocess.Popen([str(APP)], env=env, stdout=game_log, stderr=game_log, start_new_session=True)
        for _ in range(120):
            try:
                status = native({'op': 'status'})
                if status.get('windowReady'):
                    break
            except OSError:
                pass
            time.sleep(.5)
        else:
            raise SystemExit('遊戲視窗還沒出現，看 build/game.log。')
    if 'error' in status:
        raise SystemExit(status['error'])
    tls_context = ensure_cert() if TLS else None
    class Server(http.server.ThreadingHTTPServer):
        def get_request(self):
            connection, address = super().get_request()
            connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            connection.settimeout(15)
            return connection, address

        def finish_request(self, request, client_address):
            if tls_context:   # handshake in the worker thread so a stalled client cannot block accept()
                try:
                    request = tls_context.wrap_socket(request, server_side=True)
                except (ssl.SSLError, OSError):
                    return
            self.RequestHandlerClass(request, client_address, self)
    server = Server((LAN_IP, PORT), Handler)
    server.daemon_threads = True
    startup_status = status
    if FULL:
        threading.Thread(target=stream.run, daemon=True).start()
        threading.Thread(target=ensure_display, daemon=True).start()   # saved fps may already be 120
    else:
        start_screen_capture()
    url = f'{SCHEME}://{LAN_IP}:{PORT}/#{TOKEN}'
    print('\n用 iPhone 相機掃這個 QR（同一個 Wi-Fi），或在 Safari 打開下面網址：', flush=True)
    if shutil.which('qrencode'):
        subprocess.run(['qrencode', '-t', 'ansiutf8', url])
    if TLS:
        print('（full 模式用自簽憑證的 HTTPS，WebCodecs 需要安全連線：Safari 第一次會問，選「顯示詳細資訊 → 瀏覽此網站」。）', flush=True)
    print(url + '\n建議 Safari「分享 → 加入主畫面」，從主畫面打開才是全螢幕。Ctrl+C 停止。', flush=True)
    def stop(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, stop)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print('Releasing all touches and stopping the bridge.', flush=True)
    finally:
        try:
            native({'op': 'reset'})
        except OSError:
            pass
        stop_display()
        set_mac_mute(False)
        audio.stop_process()
        server.server_close()
        for process in children:
            process.terminate()


if __name__ == '__main__':
    main()
