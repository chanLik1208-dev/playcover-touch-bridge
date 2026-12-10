// Debug overlay in a real (headless) Chrome with WebCodecs: index.html served over HTTPS by the real host.py Handler (ios/tests/live_host.py full),
// behind it the real FrameTap.m rendering solid colours (tests/frametap_server.m, which also writes ftStats() to a file for the fake touch bridge).
// Phone, host and "game" are processes on this Mac, so they share one monotonic clock and the measured capture->display latency is a true value.
// Private ports 19487 (host) / 19488 (DevTools) / 19489 (FrameTap). Needs Google Chrome, Node 22+ and Xcode tools. Run: node tests/debug_overlay_browser_test.mjs
import { spawn, execFileSync } from 'node:child_process';
import { mkdtempSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
const TOKEN = 'cd'.repeat(32), PORT = 19487, DBG = 19488, FT = 19489;
const root = join(dirname(fileURLToPath(import.meta.url)), '..'), work = mkdtempSync(join(tmpdir(), 'dbgoverlay-'));
execFileSync('xcrun', ['clang', `-DFT_PORT=${FT}`, '-fobjc-arc', '-Wno-unused-function', '-Wno-unused-variable', '-o', join(work, 'frametap_server'), join(root, 'tests/frametap_server.m'),
  '-framework', 'Foundation', '-framework', 'CoreGraphics', '-framework', 'Metal', '-framework', 'QuartzCore', '-framework', 'VideoToolbox', '-framework', 'CoreMedia', '-framework', 'CoreVideo', '-framework', 'IOSurface']);
const stats = join(work, 'stats.json');
const game = spawn(join(work, 'frametap_server'), [TOKEN, '40', stats], { stdio: 'ignore' });
const hostProc = spawn('python3', [join(root, 'ios/tests/live_host.py'), 'full', String(PORT), String(FT), TOKEN, join(work, 'rec.json')], { stdio: 'ignore', env: { ...process.env, FT_STATS_FILE: stats } });
const chrome = spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', ['--headless=new', `--remote-debugging-port=${DBG}`, `--user-data-dir=${join(work, 'chrome')}`, '--no-first-run', '--ignore-certificate-errors', '--window-size=900,420', 'about:blank'], { stdio: 'ignore' });
const sleep = ms => new Promise(r => setTimeout(r, ms));
const stop = () => { try { game.kill(); hostProc.kill(); chrome.kill() } catch {} };
let list;
for (let i = 0; i < 50; i++) { try { list = await (await fetch(`http://127.0.0.1:${DBG}/json`)).json(); if (list.length) break } catch {} await sleep(200) }
const ws = new WebSocket(list.find(t => t.type === 'page').webSocketDebuggerUrl);
await new Promise(r => ws.onopen = r);
let id = 0; const pending = new Map();
ws.onmessage = m => { const d = JSON.parse(m.data); if (d.id && pending.has(d.id)) pending.get(d.id)(d) };
const send = (method, params = {}) => new Promise(r => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })) });
const ev = async expr => (await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true })).result.result.value;
let fail = 0; const check = (c, m) => { console.log((c ? 'ok:   ' : 'FAIL: ') + m); if (!c) fail++ };
await send('Page.navigate', { url: `https://127.0.0.1:${PORT}/#${TOKEN}` });
await sleep(3500);
check(await ev('window.playTouchDiagnostics().renderer') === 'webcodecs', 'page uses the WebCodecs renderer (full mode)');
check(await ev('document.querySelector("#dbg").hidden') === true && await ev('document.querySelector("#dbgBtn").textContent') === 'Debug: off', 'overlay is off by default');
await ev('document.querySelector("#dbgBtn").click();1');
check(await ev('document.querySelector("#dbg").hidden') === false && await ev('document.querySelector("#dbg").textContent.includes(" · ")'), 'first click: one-line mode');
await ev('document.querySelector("#dbgBtn").click();1');
await sleep(4500);
const text = await ev('document.querySelector("#dbg").textContent');
console.log(text.split('\n').map(l => '      ' + l).join('\n'));
const d = await ev('JSON.stringify(window.playTouchDiagnostics().debug)').then(JSON.parse);
check(d.transport === 'HTTPS chunked /stream' && d.codec === 'h264' && d.stream.w === 960, `transport / codec / stream size (${d.transport}, ${d.codec}, ${d.stream.w}x${d.stream.h})`);
check(d.rxFps > 20 && d.kbps > 0 && d.keyframes >= 1, `received ${d.rxFps} fps, ${d.kbps} kbps, ${d.keyframes} keyframes, late ${d.late}, decoder errors ${d.decoderErrors}`);
check(d.rttMs.n >= 3 && d.rttMs.median < 100, `network RTT median ${d.rttMs.median} ms (best ${d.rttMs.best}, n=${d.rttMs.n})`);
check(d.latencyMs.n > 20 && d.latencyMs.median >= 0 && d.latencyMs.median < 500, `capture->display latency median ${d.latencyMs.median} ms, p95 ${d.latencyMs.p95} ms, estimate +-${d.latencyMs.errorMs} ms (n=${d.latencyMs.n})`);
check(text.includes('ESTIMATE') && text.includes('encode avg') && text.includes('decoder errors 0'), 'full view says ESTIMATE and shows the Mac encoder line');
check(await ev('getComputedStyle(document.querySelector("#dbg")).pointerEvents') === 'none', 'overlay has pointer-events: none');
check(await ev('(()=>{const r=document.querySelector("#dbg").getBoundingClientRect(),e=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);return !e||e.id!=="dbg"})()') === true, 'a touch on the overlay hits what is underneath (hit test skips it)');
check(await ev('localStorage.getItem("playtouch-debug")') === '2', 'mode is remembered in localStorage');
const host = await ev('fetch("/stats",{headers}).then(r=>r.json()).then(j=>JSON.stringify({clients:Object.keys(j.clients),enc:j.game.encoderMs&&j.game.encoderMs.n,kbps:j.host.relayKbps,viewers:j.host.viewers}))').then(JSON.parse);
check(host.clients.length === 1 && host.clients[0].startsWith('web-') && host.enc > 0 && host.viewers === 1, `GET /stats shows this page's report and the game's encoder (${JSON.stringify(host)})`);
ws.close(); stop();
console.log(fail ? 'RESULT: FAIL' : 'RESULT: PASS'); process.exit(fail ? 1 : 0);
