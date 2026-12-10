// Checks index.html's rolling statistics, clock sync (NTP-style offset) and latency maths with the same vectors as the Swift tests.
// Run: node ios/tests/stats_check.mjs   (the code is taken straight out of index.html between STATS markers)
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const html = readFileSync(join(here, '..', '..', 'index.html'), 'utf8');
const block = html.slice(html.indexOf('/*STATS-BEGIN*/'), html.indexOf('/*STATS-END*/'));
if (!block) throw new Error('STATS block not found in index.html');
const { statMedian, statP95, Rolling, ClockSync, latencyUs } = new Function(block + '\nreturn {statMedian, statP95, Rolling, ClockSync, latencyUs};')();
const vectors = JSON.parse(readFileSync(join(here, 'stats_vectors.json'), 'utf8'));
let failures = 0;
const check = (cond, msg) => { console.log((cond ? 'ok:   ' : 'FAIL: ') + msg); if (!cond) failures++; };
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);
for (const v of vectors.median) check(eq(statMedian(v.in), v.out), `median ${JSON.stringify(v.in)} = ${v.out}`);
for (const v of vectors.p95) check(eq(statP95(v.in), v.out), `p95 of ${v.in.length} values = ${v.out}`);
for (const v of vectors.rolling) {
  const r = Rolling(v.capacity);
  for (const x of v.adds) r.add(x);
  check(eq(r.values(), v.values) && eq(r.median(), v.median) && eq(r.p95(), v.p95) && eq(r.last(), v.last), `rolling window of ${v.capacity} after ${v.adds.length} adds keeps ${JSON.stringify(v.values)}`);
}
for (const v of vectors.clock) {
  const c = ClockSync();
  for (const s of v.samples) c.add(s);
  check(eq(c.offset(), v.offset) && eq(c.rtt(), v.rtt) && eq(c.rttMedian(), v.rttMedian), `clock sync: ${v.name} (offset ${c.offset()}, best rtt ${c.rtt()}, median rtt ${c.rttMedian()})`);
}
for (const v of vectors.latency) check(latencyUs(v.displayUs, v.offset, v.ptsBaseUs, v.pts) === v.expectUs, `latency ${v.expectUs} us`);
process.exit(failures ? 1 : 0);
