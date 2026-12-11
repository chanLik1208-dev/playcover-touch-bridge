#!/usr/bin/env python3
"""Drives a Mac Catalyst probe (tests/catalyst_probe.m, PROBE_MIC=1, linking AVFoundation + AudioToolbox like a voice-chat game) with the real dylib injected,
through the native socket and the mic port on PRIVATE ports. Checks: launches and stays alive; DORMANT until asked (no hooks, no mic listener);
"mic on" arms the hooks (reports which) and opens the loopback mic port; a wrong token is refused; real audio sent to the port comes out of the
same resampler a game input callback uses (16 kHz -> 48 kHz, level preserved); silence once the stream stops or the mic is turned off;
an AVAudioEngine input tap installed after "mic on" is wrapped; AudioUnitRender calls from the game's image go through the rebound symbol.
usage: mic_probe_test.py DYLIB PROBE_BINARY NATIVE_PORT MIC_PORT"""
import json, math, os, socket, struct, subprocess, sys, threading, time

dylib, probe, port, mic_port = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
assert not any(19469 <= p <= 19474 for p in (port, port + 1, mic_port)), 'never use the real ports'
TOKEN = '0123456789abcdef0123456789abcdef0123'
failures, lines = [], []


def check(ok, text):
    print(('ok:   ' if ok else 'FAIL: ') + text, flush=True)
    if not ok:
        failures.append(text)


def native(req):
    with socket.create_connection(('127.0.0.1', port), timeout=4) as s:
        s.sendall((json.dumps({**req, 'token': TOKEN}) + '\n').encode())
        data = b''
        while block := s.recv(65536):
            data += block
    return json.loads(data)


env = {**os.environ, 'DYLD_INSERT_LIBRARIES': dylib, 'PLAYTOUCH_TOKEN': TOKEN, 'PLAYTOUCH_HEADLESS': '1', 'PLAYTOUCH_NATIVE_PORT': str(port),
       'PLAYTOUCH_VIDEO_PORT': str(port + 1), 'PLAYTOUCH_MIC_PORT': str(mic_port), 'PROBE_MIC': '1'}
proc = subprocess.Popen([probe, '16'], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
threading.Thread(target=lambda: [lines.append(l.strip()) for l in proc.stdout], daemon=True).start()


def ask(cmd, key, timeout=4):
    before = len(lines)
    proc.stdin.write(cmd + '\n'); proc.stdin.flush()
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        for l in lines[before:]:
            if key in l:
                return l
        time.sleep(0.05)
    return ''


def mic_connect(token):
    s = socket.create_connection(('127.0.0.1', mic_port), timeout=3)
    s.sendall((json.dumps({'token': token}) + '\n').encode())
    return s


def sine_packet(start, amp=0.5, hz=300):
    samples = [int(amp * 32767 * math.sin(2 * math.pi * hz * (start + i) / 16000)) for i in range(320)]
    return struct.pack('!I', 640) + struct.pack('<320h', *samples)


try:
    for _ in range(40):
        if any('t=1s' in l for l in lines) or proc.poll() is not None:
            break
        time.sleep(0.25)
    check(proc.poll() is None, 'probe launched with the dylib')
    check(native({'op': 'ping'}).get('ok') is True, 'native socket answers ping')
    status = native({'op': 'status'})
    check('mic' not in status, 'dormant: no mic info before the first request')
    try:
        socket.create_connection(('127.0.0.1', mic_port), timeout=1).close(); listening = True
    except OSError:
        listening = False
    check(not listening, 'dormant: the mic port is not open')
    bad = native({'op': 'mic'})
    check('error' in bad, 'a malformed mic request is refused')

    on = native({'op': 'mic', 'on': True})
    check(on.get('ok') is True and on.get('active') is True, 'mic on accepted')
    print('      hooks installed:', on.get('hooks'), flush=True)
    check('AVAudioNode.installTap' in on.get('hooks', []), 'AVAudioNode installTap hook installed')
    check('AudioUnitRender' in on.get('hooks', []), 'AudioUnitRender hook installed (symbol rebinding)')
    time.sleep(0.4)
    check(proc.poll() is None, 'probe survives arming the hooks')
    wrong = mic_connect('x' * 36)
    try:
        wrong.sendall(sine_packet(0)); time.sleep(0.3); wrong.sendall(sine_packet(320))
    except OSError:
        pass
    wrong.close()
    check(native({'op': 'mic', 'read': 480}).get('real') is False, 'a client with the wrong token is ignored (silence)')

    silent = native({'op': 'mic', 'read': 480})
    check(silent.get('rms') == 0, 'silence while nothing was sent')
    s = mic_connect(TOKEN)
    for i in range(25):   # 500 ms of a 300 Hz sine at amplitude 0.5, paced like 20 ms chunks
        s.sendall(sine_packet(i * 320)); time.sleep(0.02)
    time.sleep(0.05)
    got = native({'op': 'mic', 'read': 480})   # 10 ms at 48 kHz = 160 samples of mic data... ask for 480 = 10 ms of 16 kHz source
    check(got.get('real') is True and abs(got.get('rms', 0) - 0.5 / math.sqrt(2)) < 0.06, 'mic audio comes out resampled with its level kept (rms %.3f)' % got.get('rms', -1))
    info = native({'op': 'status'}).get('mic', {})
    check(info.get('rxBytes', 0) >= 25 * 640 and info.get('active') is True, 'status reports mic bytes received (%s)' % info.get('rxBytes'))
    time.sleep(0.8)
    check(native({'op': 'mic', 'read': 480}).get('real') is False, 'silence again when the stream stops (stale > 0.5 s)')
    s.close()

    tap = ask('mictap', 'mictap')
    print('     ', tap, flush=True)
    if 'installed' in tap:
        check(native({'op': 'status'}).get('mic', {}).get('tapInstalls') == 1, 'the input-node tap was wrapped by the hook')
    else:
        print('skip: no input node on this machine (' + tap + ')', flush=True)
    check('status=' in ask('render', 'render status='), 'AudioUnitRender through the game image still works (passes through)')
    rebound = native({'op': 'status'}).get('mic', {}).get('rebound', 0)
    check(rebound >= 1, 'AudioUnitRender symbol rebound in %d game image slot(s)' % rebound)

    off = native({'op': 'mic', 'on': False})
    check(off.get('ok') is True and off.get('active') is False, 'mic off accepted')
    s = mic_connect(TOKEN); s.sendall(sine_packet(0)); time.sleep(0.2)
    check(native({'op': 'mic', 'read': 480}).get('real') is False, 'off: the game hears silence even while the phone keeps sending')
    s.close()
    time.sleep(1)
    check(proc.poll() is None, 'probe still alive with the mic hooks installed')
finally:
    try:
        proc.stdin.write('quit\n'); proc.stdin.flush()
    except OSError:
        pass
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.terminate()
print('RESULT: ' + ('PASS' if not failures else 'FAIL (%d)' % len(failures)))
sys.exit(1 if failures else 0)
