#!/usr/bin/env python3
"""Drives a Mac Catalyst probe (tests/catalyst_probe.m, PROBE_MIC=1) with the real dylib injected: game audio captured INSIDE the game (AudioTap.m).
Scenario `unit-rioc` / `unit-def` / `unit-def16` / `engine` plays a quiet 440 Hz sine through an output AudioUnit render callback (float planar 48 kHz /
float planar 48 kHz DefaultOutput / int16 interleaved 44.1 kHz = resampled) or an AVAudioEngine source node. Checks: launches and stays alive; DORMANT until
asked (no audio info, audio port closed, the wrapped callback only passes through); "audio on" opens the loopback audio port; a wrong token is refused; the
packets (config + AAC-ELD) decode with the real Core Audio decoder to ~440 Hz at the right level, stereo, pts increasing and on the uptime clock; the
reported source names the hook path; "audio off" stops the stream; the probe stays alive. Private ports only.
usage: audio_probe_test.py DYLIB PROBE_BINARY DECODER SCENARIO NATIVE_PORT AUDIO_PORT"""
import json, os, socket, subprocess, sys, tempfile, threading, time

dylib, probe, decoder, scenario, port, audio_port = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5]), int(sys.argv[6])
assert not any(19469 <= p <= 19474 for p in (port, port + 1, audio_port)), 'never use the real ports'
TOKEN = '0123456789abcdef0123456789abcdef0123'
AMP = 0.05
commands = {'unit-rioc': ('tone unit rioc f32p 48000 %s' % AMP, 'AudioUnit:RemoteIO', 48000, None),
            'unit-def': ('tone unit def f32p 48000 %s' % AMP, 'AudioUnit:DefaultOutput', 48000, None),
            'unit-def16': ('tone unit def s16 44100 %s' % AMP, 'AudioUnit:DefaultOutput', 44100, None),
            'engine': ('tone engine %s' % AMP, 'AVAudioEngine', 44100, None)}
command, expected_source, _, _ = commands[scenario]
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
       'PLAYTOUCH_VIDEO_PORT': str(port + 1), 'PLAYTOUCH_AUDIO_PORT': str(audio_port), 'PROBE_MIC': '1'}
proc = subprocess.Popen([probe, '30'], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
threading.Thread(target=lambda: [lines.append(l.strip()) for l in proc.stdout], daemon=True).start()


def ask(cmd, key, timeout=5):
    before = len(lines)
    proc.stdin.write(cmd + '\n'); proc.stdin.flush()
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        for l in lines[before:]:
            if key in l:
                return l
        time.sleep(0.05)
    return ''


def port_open():
    try:
        socket.create_connection(('127.0.0.1', audio_port), timeout=1).close()
        return True
    except OSError:
        return False


def audio_connect(token):
    s = socket.create_connection(('127.0.0.1', audio_port), timeout=3)
    s.sendall((json.dumps({'token': token}) + '\n').encode())
    return s


def record(seconds):
    s = audio_connect(TOKEN)
    s.settimeout(1)
    data = b''
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        try:
            block = s.recv(65536)
        except socket.timeout:
            continue
        if not block:
            break
        data += block
    s.close()
    return data


try:
    for _ in range(40):
        if any('t=1s' in l for l in lines) or proc.poll() is not None:
            break
        time.sleep(0.25)
    check(proc.poll() is None, 'probe launched with the dylib')
    check(native({'op': 'ping'}).get('ok') is True, 'native socket answers ping')
    check('audio' not in native({'op': 'status'}), 'dormant: no audio info before the first request')
    check(not port_open(), 'dormant: the audio port is not open')
    started = ask(command, 'tone ', 8)
    print('     ', started, flush=True)
    time.sleep(1.2)   # the tone has been rendering while the tap was dormant
    calls = int(ask('tonestate', 'tonestate').split('calls=')[1] or 0)
    check(calls > 20, 'the game renders its tone while dormant (%d callbacks)' % calls)
    check(not port_open() and 'audio' not in native({'op': 'status'}), 'still dormant after the game played audio: no port, no capture state')
    check(proc.poll() is None, 'probe alive while dormant')

    on = native({'op': 'audio', 'on': True})
    check(on.get('ok') is True and on.get('active') is True, 'audio on accepted')
    print('      hooks:', on.get('hooks'), 'codec:', on.get('codec'), flush=True)
    check(port_open(), 'the audio port opens after "on"')
    wrong = audio_connect('x' * 36); wrong.settimeout(1)
    try:
        got = wrong.recv(100)
    except (socket.timeout, OSError):
        got = b''
    wrong.close()
    check(got == b'', 'a client with the wrong token gets nothing')
    status = native({'op': 'status'}).get('audio', {})
    if scenario != 'engine':   # the engine path has no wrapper: its tap is only installed once audio is on
        check(status.get('passThrough', 0) > 20, 'the wrapper passed %s callbacks through while dormant' % status.get('passThrough'))
    clock_before = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000
    data = record(3.0)
    clock_after = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000
    check(len(data) > 3000, 'received %d bytes of audio packets in 3 s' % len(data))
    with tempfile.NamedTemporaryFile(suffix='.bin', delete=False) as f:
        f.write(data)
    result = json.loads(subprocess.run([decoder, f.name], capture_output=True, text=True).stdout or '{}')
    os.unlink(f.name)
    print('      decoded:', result, flush=True)
    expected_rms = AMP / 2 ** 0.5
    check(result.get('codec') in ('aace', 'aac'), 'config packet first, codec %s' % result.get('codec'))
    check(abs(result.get('hz', 0) - 440) < 12, 'decoded frequency is 440 Hz (%s)' % result.get('hz'))
    check(abs(result.get('rms', 0) - expected_rms) < expected_rms * 0.15, 'decoded level matches (rms %.4f, expected %.4f)' % (result.get('rms', 0), expected_rms))
    check(result.get('stereoSame') is True and result.get('ptsIncreasing') is True and result.get('frames', 0) > 48000, 'stereo, pts increasing, %s frames' % result.get('frames'))
    first = result.get('firstPtsUs', 0)
    check(clock_before - 3_000_000 < first < clock_after + 500_000, 'pts is on the uptime clock (%d us from "now")' % (first - clock_before))
    status = native({'op': 'status'}).get('audio', {})
    print('      status:', json.dumps(status), flush=True)
    check(status.get('source') == expected_source, 'reported source is %s (%s)' % (expected_source, status.get('source')))
    check(status.get('packets', 0) > 100, 'packets counted (%s)' % status.get('packets'))
    stats = native({'op': 'stats'}).get('audio', {})
    check(stats.get('source') == expected_source, 'stats op reports the source too')

    off = native({'op': 'audio', 'on': False})
    check(off.get('ok') is True and off.get('active') is False, 'audio off accepted')
    time.sleep(0.5)
    before = native({'op': 'status'})['audio']['packets']
    time.sleep(0.6)
    check(native({'op': 'status'})['audio']['packets'] == before, 'no packets after "off"')
    check('error' in native({'op': 'audio'}), 'a malformed audio request is refused')
    again = native({'op': 'audio', 'on': True})
    check(again.get('ok') is True, 'audio can be turned on again')
    data = record(1.5)
    check(len(data) > 1500, 'audio flows again after on / off / on (%d bytes)' % len(data))
    native({'op': 'audio', 'on': False})
    time.sleep(0.8)
    check(proc.poll() is None, 'probe still alive with the audio tap installed')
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
