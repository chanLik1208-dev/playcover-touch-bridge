#!/usr/bin/env python3
"""Drives build/Probe.app (tests/catalyst_probe.m, PROBE_GAMEPAD=1) with the real dylib injected, through the native socket on a PRIVATE port.
Checks: the process launches and stays alive; nothing is hooked until asked (dormant); a `pad` op creates a virtual GCController the game
sees (+controllers, +current, connect notification, element values); haptic calls come back as haptics:[...] only for "hap":true; a pad that
stops sending is disconnected after ~3 s. usage: gamepad_probe_test.py DYLIB PROBE_BINARY PORT"""
import json, os, socket, subprocess, sys, threading, time

dylib, probe, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
assert not 19469 <= port <= 19472, 'never use the real ports'
TOKEN = '0123456789abcdef0123456789abcdef0123'
failures = []
lines = []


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


env = {**os.environ, 'DYLD_INSERT_LIBRARIES': dylib, 'PLAYTOUCH_TOKEN': TOKEN, 'PLAYTOUCH_HEADLESS': '1', 'PLAYTOUCH_NATIVE_PORT': str(port), 'PLAYTOUCH_VIDEO_PORT': str(port + 1), 'PROBE_GAMEPAD': '1'}
proc = subprocess.Popen([probe, '24'], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
threading.Thread(target=lambda: [lines.append(l.strip()) for l in proc.stdout], daemon=True).start()
started = time.monotonic()


def ask(cmd, key, timeout=3):
    before = len(lines)
    proc.stdin.write(cmd + '\n'); proc.stdin.flush()
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        for l in lines[before:]:
            if key in l:
                return l
        time.sleep(0.05)
    return ''


def kv(line):
    return dict(p.split('=', 1) for p in line.split() if '=' in p)


try:
    for _ in range(40):
        if any('t=1s' in l for l in lines) or proc.poll() is not None:
            break
        time.sleep(0.25)
    check(proc.poll() is None, 'probe launched with the dylib')
    ping = native({'op': 'ping'})
    check(ping.get('ok') is True, 'native socket answers ping')
    status = native({'op': 'status'})
    check('pads' not in status and 'hapTotal' not in status and 'haptics' not in status, 'dormant: a plain status request hooks nothing and reports nothing')
    gp = kv(ask('gp', '[probe] gp'))
    check(gp.get('controllers') == '0' and gp.get('connects') == '0', 'no controller before any pad op')

    r = native({'op': 'pad', 'id': 0, 'state': {'c': 1, 'b': 1, 'lx': 0.5, 'rt': 0.75}})
    check(r.get('ok') is True and r.get('pads') == 1, f'pad op accepted, host reports 1 pad ({r})')
    gp = kv(ask('gp', '[probe] gp'))
    check(gp.get('controllers') == '1' and gp.get('current') == '1' and gp.get('connects') == '1', f'game sees the controller via +controllers / +current / notification ({gp})')
    check(gp.get('A') == '1.00' and gp.get('pressed') == '1' and gp.get('lx') == '0.50' and gp.get('rt') == '0.75', f'element values arrive ({gp})')
    native({'op': 'pad', 'id': 0, 'state': {'c': 1, 'b': 0, 'lx': -1, 'rt': 0}})
    gp = kv(ask('gp', '[probe] gp'))
    check(gp.get('A') == '0.00' and gp.get('lx') == '-1.00' and gp.get('connects') == '1', f'update changes values without a second connect ({gp})')
    check(native({'op': 'pad', 'id': 0, 'state': {'c': 1, 'b': 'x'}}).get('error'), 'bad pad state is rejected')

    ask('haptic', 'haptic fired')
    r = native({'op': 'status'})
    check('haptics' not in r, 'haptic call before a client opted in is not queued')
    r = native({'op': 'status', 'hap': True})
    time.sleep(0.6)   # hooks go in on the next main-queue turn
    ask('haptic', 'haptic fired')
    r = native({'op': 'status', 'hap': True})
    kinds = [h['kind'] for h in r.get('haptics', [])]
    check(kinds == ['impact', 'impact', 'success', 'selection'], f'haptics come back in order ({r.get("haptics")})')
    check(r['haptics'][1]['intensity'] == 0.7 and all(set(h) == {'kind', 'intensity', 'durationMs'} for h in r['haptics']), 'haptic fields and explicit intensity')
    check(native({'op': 'status', 'hap': True}).get('haptics') == [], 'drained: the next reply has none')
    check(r.get('hapTotal', 0) >= 4 and r.get('hapHooks', 0) >= 8, f'overlay counters present (total {r.get("hapTotal")}, hooks {r.get("hapHooks")})')

    time.sleep(3.6)   # no keepalive
    gp = kv(ask('gp', '[probe] gp'))
    check(gp.get('controllers') == '0' and gp.get('disconnects') == '1', f'3 s without keepalive disconnects the pad ({gp})')
    left = 5.5 - (time.monotonic() - started)
    if left > 0:
        time.sleep(left)
    check(proc.poll() is None, 'probe still alive after >= 5 s')
finally:
    try:
        proc.stdin.write('quit\n'); proc.stdin.flush()
    except Exception:
        pass
    time.sleep(0.5)
    if proc.poll() is None:
        proc.terminate()
print('RESULT: ' + ('FAIL' if failures else 'PASS'))
sys.exit(1 if failures else 0)
