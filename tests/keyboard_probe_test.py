"""Driver for tests/run_keyboard_catalyst_test.sh (not meant to be run on its own)."""
import json
import os
import queue
import subprocess
import sys
import threading
import time

ROOT = sys.argv[1]
sys.path.insert(0, ROOT)
os.environ['PLAYTOUCH_INJECT'] = 'minimal'
import host  # noqa: E402

PORT = 19491   # private: the real bridge in a running game uses 19471
SECRET = 's3cret-Pw-9'
host.BUILD = host.ROOT / 'build' / 'kbtest'
host.RUNTIME = host.BUILD / 'runtime'   # not the PlayCover container: the running game's dylib must not be overwritten
host.build_dylib()
host.TOKEN = '0123456789abcdef' * 4
host.NATIVE_PORT = PORT
env = {**os.environ, 'DYLD_INSERT_LIBRARIES': str(host.BUILD / 'TouchBridge.dylib'), 'PLAYTOUCH_TOKEN': host.TOKEN,
       'PLAYTOUCH_NATIVE_PORT': str(PORT), 'PROBE_KEYBOARD': '1'}
probe = subprocess.Popen([ROOT + '/build/kbtest/Probe.app/Contents/MacOS/catalyst_probe', '120'], env=env, stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
lines = queue.Queue()
everything = []   # every line the probe process printed, for the "secret never appears" check
threading.Thread(target=lambda: [(everything.append(l), lines.put(l)) for l in probe.stdout], daemon=True).start()
failures = 0


def check(cond, message):
    global failures
    print(('ok:   ' if cond else 'FAIL: ') + message)
    failures += 0 if cond else 1


def command(text, wait_for):
    probe.stdin.write(text + '\n')
    probe.stdin.flush()
    deadline = time.time() + 5
    while time.time() < deadline:
        try:
            line = lines.get(timeout=0.2)
        except queue.Empty:
            continue
        if line.startswith('[probe] ' + wait_for):
            return line.strip()
    raise SystemExit(f'probe did not answer "{text}"')


def dump():
    fields = dict(part.split('=', 1) for part in command('dump', 'dump').split()[2:] if '=' in part)
    return fields


def keyboard():
    return host.native({'op': 'status'})['keyboard']


def text_op(**fields):
    return host.native({'op': 'text', **fields})


try:
    for _ in range(100):
        try:
            host.native({'op': 'status'})
            break
        except OSError:
            time.sleep(0.1)
    else:
        raise SystemExit('bridge did not come up on the private port; probe output: ' + ''.join(everything)[-600:] + f' exit={probe.poll()}')
    time.sleep(1.0)   # let the probe window become key
    status = host.native({'op': 'status'})
    check(status.get('ok') and not status['keyboard']['active'] and status['keyboard']['text'] == '', f"status.keyboard inactive before anything is focused: {status['keyboard']}")
    check(set(status['keyboard']) >= {'active', 'text', 'secure', 'keyboardType', 'returnKeyType'}, 'keyboard has active/text/secure/keyboardType/returnKeyType')
    check(text_op(insert='x').get('error') == 'No text field is focused', 'text op without a focused field is an error')

    check('first=1' in command('focus plain', 'focus'), 'plain UITextField became first responder')
    time.sleep(0.3)
    k = keyboard()
    check(k['active'] and k['text'] == 'hi' and not k['secure'] and k['keyboardType'] == 7 and k['returnKeyType'] == 1, f'status.keyboard for the plain field (text, email keyboard, Go): {k}')
    r = text_op(insert=' there')
    check(r.get('ok') and r['keyboard']['text'] == 'hi there', f"insert: {r['keyboard']['text']!r}")
    r = text_op(backspace=2)
    check(r['keyboard']['text'] == 'hi the', f"backspace 2: {r['keyboard']['text']!r}")
    r = text_op(insert='你好😀', backspace=1)
    check(r['keyboard']['text'] == 'hi th你好😀', f"backspace + insert in one op, CJK and emoji: {r['keyboard']['text']!r}")
    r = text_op(backspace=1)
    check(r['keyboard']['text'] == 'hi th你好', 'one backspace removes the whole emoji')
    r = text_op(backspace=100)
    check(r.get('ok') and r['keyboard']['text'] == '', 'more backspaces than characters is harmless')
    r = text_op(insert='a' * 300)
    check(len(r['keyboard']['text']) == 256, f"status text is truncated to 256 chars (field holds 300): {len(r['keyboard']['text'])}")
    text_op(backspace=300)
    text_op(insert='me')
    before = dump()
    r = text_op(submit=True)
    after = dump()
    check(r.get('ok') and int(after['returns']) == int(before['returns']) + 1, 'submit called textFieldShouldReturn: on the delegate')
    check(int(after['exit']) == int(before['exit']) + 1 and int(after['primary']) == int(before['primary']) + 1, 'submit sent EditingDidEndOnExit once, which fires the primary action exactly once (no double submit)')
    check(keyboard()['text'] == 'me', 'submit leaves the text alone')

    for bad, why in (({'insert': 'x' * 513}, 'insert 513 units'), ({'insert': '😀' * 257}, 'insert 514 units (emoji)'), ({'backspace': 513}, 'backspace 513'),
                     ({'backspace': -1}, 'backspace -1'), ({'backspace': 1.5}, 'backspace 1.5'), ({'insert': 5}, 'insert not a string'), ({'submit': 'yes'}, 'submit not a bool')):
        reply = host.native({'op': 'text', **bad})
        check('error' in reply, f'bridge itself refuses: {why} ({reply.get("error")})')
    check(text_op(insert='😀' * 256, backspace=512).get('ok'), 'exactly 512 UTF-16 units / 512 backspaces is accepted')
    check(keyboard()['text'] == '😀' * 128, 'status text of 256 emoji (512 units) is cut at a character boundary: 128 emoji = 256 UTF-16 units')
    wrong = host.TOKEN
    host.TOKEN = 'f' * 64
    check(host.native({'op': 'text', 'insert': 'z'}).get('error') == 'unauthorized', 'wrong token is refused')
    host.TOKEN = wrong
    text_op(backspace=512)

    check('first=1' in command('focus secure', 'focus'), 'secure UITextField became first responder')
    time.sleep(0.3)
    k = keyboard()
    check(k['active'] and k['secure'] and k['text'] == '', f'status.keyboard for the secure field: secure, text empty: {k}')
    r = text_op(insert=SECRET)
    check(r.get('ok') and r['keyboard']['text'] == '' and r['keyboard']['secure'], 'insert into a secure field works but the reply carries no text')
    check('secure_matches=1' in command('expect-secure ' + SECRET, 'secure_matches'), 'the secure field really holds the inserted text')
    text_op(backspace=3)
    check('secure_matches=1' in command('expect-secure ' + SECRET[:-3], 'secure_matches'), 'backspace works on the secure field')
    check(SECRET not in json.dumps(host.native({'op': 'status'})) and SECRET[:-3] not in json.dumps(host.native({'op': 'keepalive'})), 'status / keepalive replies never contain the secure text')
    text_op(submit=True)
    check(int(dump()['secureReturns']) == 1, 'submit on the secure field reached its delegate')

    command('resign', 'resigned')
    time.sleep(0.3)
    check(not keyboard()['active'], 'status.keyboard.active is false after the field resigns')
    check(text_op(insert='x').get('error') == 'No text field is focused', 'text op after resign is an error again')
finally:
    try:
        probe.stdin.write('quit\n')
        probe.stdin.flush()
    except OSError:
        pass
    try:
        probe.wait(timeout=5)
    except subprocess.TimeoutExpired:
        probe.kill()

output = ''.join(everything)
check(SECRET not in output and SECRET[:-3] not in output, 'the secure text never appears in the probe process output (stdout/stderr)')
check('[PlayTouch] Native touch bridge listening on loopback:19491' in output, 'the bridge listened on the private port only')
print('RESULT: ' + ('PASS' if not failures else f'FAIL ({failures})'))
sys.exit(1 if failures else 0)
