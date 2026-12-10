// Remote keyboard bar in a real (headless) Chrome: index.html served by the real host.py Handler with a fake game text field
// (ios/tests/live_host.py). Private ports 19485 (host) / 19486 (DevTools). Needs Google Chrome and Node 22+.
// Run: node tests/keyboard_browser_test.mjs
import { spawn } from 'node:child_process';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
const TOKEN = 'ab'.repeat(32), PORT = 19485, DBG = 19486;
const root = join(dirname(fileURLToPath(import.meta.url)), '..'), work = mkdtempSync(join(tmpdir(), 'kbbrowser-'));
writeFileSync(join(work, 'dummy.jpg'), Buffer.from([0xff, 0xd8, 0xff, 0xd9]));
const hostProc = spawn('python3', [join(root, 'ios/tests/live_host.py'), 'minimal', String(PORT), join(work, 'dummy.jpg'), TOKEN, join(work, 'rec.json')], { stdio: 'ignore' });
const chrome = spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', ['--headless=new', `--remote-debugging-port=${DBG}`, `--user-data-dir=${join(work, 'chrome')}`, '--no-first-run', '--window-size=900,420', 'about:blank'], { stdio: 'ignore' });
const sleep = ms => new Promise(r => setTimeout(r, ms));
let list;
for (let i = 0; i < 50; i++) { try { list = await (await fetch(`http://127.0.0.1:${DBG}/json`)).json(); if (list.length) break } catch {} await sleep(200) }
const ws = new WebSocket(list.find(t => t.type === 'page').webSocketDebuggerUrl);
await new Promise(r => ws.onopen = r);
let id = 0; const pending = new Map();
ws.onmessage = m => { const d = JSON.parse(m.data); if (d.id && pending.has(d.id)) pending.get(d.id)(d) };
const send = (method, params = {}) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })) });
const ev = async expr => (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result.result.value;
let fail = 0; const check = (c, m) => { console.log((c ? 'ok:   ' : 'FAIL: ') + m); if (!c) fail++ };
await send('Page.navigate', { url: `http://127.0.0.1:${PORT}/#${TOKEN}` });
await sleep(3000);
check(await ev('!document.querySelector("#kbBar").hidden') === true, 'bar shown when status.keyboard.active');
check(await ev('kbInput.value') === 'hi', 'input prefilled with keyboard.text');
check(await ev('kbInput.type+"|"+kbInput.enterKeyHint+"|"+kbInput.inputMode') === 'text|done|text', 'type/enterkeyhint/inputmode mapped from keyboard');
check(await ev('getComputedStyle(kbOpen).display') !== 'none', '"輸入文字" button visible while input is not focused');
await ev('kbInput.focus()');
check(await ev('getComputedStyle(kbOpen).display') === 'none', 'button hides once the input is focused');
// type "e","y" after "hi" -> "hiey"? the fake game has "hi"; user edits the box to "hey"
await ev('kbInput.value="hey";kbInput.dispatchEvent(new InputEvent("input",{bubbles:true}));1');
await sleep(1500);
check(await ev('kbLast') === 'hey' && await ev('kbPending') === 0, 'diff sent, nothing pending');
check(await ev('fetch("/input",{method:"POST",headers,body:JSON.stringify({op:"status"})}).then(r=>r.json()).then(s=>s.keyboard.text)') === 'hey', 'game text field now reads "hey" (host.py -> fake bridge)');
await ev('kbInput.dispatchEvent(new KeyboardEvent("keydown",{key:"Enter",bubbles:true,cancelable:true}));1');
await sleep(2200);
check(await ev('kbBar.hidden') === true && await ev('document.activeElement===kbInput') === false, 'submit closed the game field -> bar hidden, input blurred');
console.log(await ev('JSON.stringify(window.playTouchDiagnostics().keyboard)'));
ws.close(); chrome.kill(); hostProc.kill();
console.log(fail ? 'RESULT: FAIL' : 'RESULT: PASS'); process.exit(fail ? 1 : 0);
