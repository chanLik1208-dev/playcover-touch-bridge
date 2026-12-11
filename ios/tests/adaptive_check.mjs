// Checks index.html's adaptive-quality controller (AUTOQ block) against ios/tests/adaptive_vectors.json, the same vectors as AutoQuality.swift.
// Run: node ios/tests/adaptive_check.mjs
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const html = readFileSync(join(here, '..', '..', 'index.html'), 'utf8');
const block = html.slice(html.indexOf('/*AUTOQ-BEGIN*/'), html.indexOf('/*AUTOQ-END*/'));
if (!block) throw new Error('AUTOQ block not found in index.html');
const { AutoQuality } = new Function(block + '\nreturn {AutoQuality};')();
const vectors = JSON.parse(readFileSync(join(here, 'adaptive_vectors.json'), 'utf8'));
let failures = 0;
const check = (cond, msg) => { console.log((cond ? 'ok:   ' : 'FAIL: ') + msg); if (!cond) failures++; };
for (const c of vectors.cases) {
  const q = AutoQuality(c.start, c.max ?? 50, c.native ?? 0);
  const changes = [];
  let t = 0;
  for (const step of c.steps) for (let i = 0; i < step.n; i++, t++) {
    const sample = { rxFps: 60, targetFps: 60, rxKbps: 0, targetKbps: 0, lateDelta: 0, ...step.sample };
    if (q.update(sample, t)) changes.push([t, q.bitrate, q.width]);
  }
  check(JSON.stringify(changes) === JSON.stringify(c.changes), `${c.name}: changes ${JSON.stringify(changes)}`);
  check(q.summary(2556).startsWith(`auto: ${c.final[0]} Mbps ${c.final[1] || 2556}px`) && q.reason.includes(c.reason), `${c.name}: final ${q.summary(2556)}`);
}
process.exit(failures ? 1 : 0);
