// Checks index.html's viewportPx (adaptive viewport size) with the same vectors as the Swift Viewport.pixels tests.
// Run: node ios/tests/viewport_check.mjs   (the function text is taken straight out of index.html between VIEWPORT markers)
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const html = readFileSync(join(here, '..', '..', 'index.html'), 'utf8');
const block = html.slice(html.indexOf('/*VIEWPORT-BEGIN*/'), html.indexOf('/*VIEWPORT-END*/'));
if (!block) throw new Error('VIEWPORT block not found in index.html');
const { viewportPx } = new Function(block + '\nreturn {viewportPx};')();
const vectors = JSON.parse(readFileSync(join(here, 'viewport_vectors.json'), 'utf8'));
let failures = 0;
for (const v of vectors) {
  const got = viewportPx(v.w, v.h, v.scale);
  const ok = JSON.stringify(got) === JSON.stringify(v.expect);
  console.log((ok ? 'ok:   ' : 'FAIL: ') + 'viewportPx: ' + v.name + ' -> ' + JSON.stringify(got));
  if (!ok) failures++;
}
process.exit(failures ? 1 : 0);
