// Checks index.html's kbDiff (remote keyboard text diff) with the same vectors as the Swift TextDiff tests.
// Run: node ios/tests/textdiff_check.mjs   (the script text is taken straight out of index.html between KBDIFF markers)
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const html = readFileSync(join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'index.html'), 'utf8');
const block = html.slice(html.indexOf('/*KBDIFF-BEGIN*/'), html.indexOf('/*KBDIFF-END*/'));
if (!block) throw new Error('KBDIFF block not found in index.html');
const { kbDiff, kbSegment } = new Function('window', block + '\nreturn {kbDiff, kbSegment};')({ Intl });

let failures = 0;
const check = (cond, msg) => { console.log((cond ? 'ok:   ' : 'FAIL: ') + msg); if (!cond) failures++; };
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);
// the same vectors as Tests.swift textTests()
check(eq(kbDiff('', 'abc'), [{ insert: 'abc' }]), 'typing into an empty field is one insert');
check(eq(kbDiff('abc', 'abcd'), [{ insert: 'd' }]), 'append one character');
check(eq(kbDiff('abcd', 'abc'), [{ backspace: 1 }]), 'delete the last character');
check(eq(kbDiff('abc', 'abc'), []), 'no change, no ops');
check(eq(kbDiff('hello', 'help'), [{ backspace: 2, insert: 'p' }]), 'replace the tail = backspace + insert in one op');
check(eq(kbDiff('abc', ''), [{ backspace: 3 }]), 'clearing the field');
check(eq(kbDiff('好', '你好'), [{ backspace: 1, insert: '你好' }]), 'no common prefix');
check(eq(kbDiff('a😀', 'a'), [{ backspace: 1 }]), 'an emoji (2 UTF-16 units) is one backspace');
check(eq(kbDiff('é', ''), [{ backspace: 1 }]), 'a combining sequence is one backspace');
check(eq(kbDiff('🇯🇵🇹🇼', '🇯🇵'), [{ backspace: 1 }]), 'a flag (2 scalars) is one backspace');
check(eq(kbDiff('ab', 'ab😀'), [{ insert: '😀' }]), 'insert an emoji');
const apply = (ops, text) => { let g = kbSegment(text); for (const o of ops) { if (o.backspace) g = g.slice(0, Math.max(0, g.length - o.backspace)); if (o.insert) g = g.concat(kbSegment(o.insert)); } return g.join(''); };
const within = ops => ops.every(o => (o.backspace || 0) <= 512 && (o.insert || '').length <= 512);
let ops = kbDiff('', 'x'.repeat(1300));
check(ops.length === 3 && within(ops) && apply(ops, '') === 'x'.repeat(1300), '1300 characters split into inserts of at most 512 UTF-16 units');
ops = kbDiff('', '😀'.repeat(300));
check(ops.length === 2 && within(ops) && apply(ops, '') === '😀'.repeat(300), 'chunks never split a surrogate pair');
check(eq(kbDiff('y'.repeat(1100), 'z'), [{ backspace: 512 }, { backspace: 512 }, { backspace: 76, insert: 'z' }]), '1100 backspaces split at 512, insert joins the last one');
const alphabet = ['a', 'b', '好', '😀', 'é', '🇯🇵', ' ', '\n'];
const rnd = () => Array.from({ length: Math.floor(Math.random() * 13) }, () => alphabet[Math.floor(Math.random() * alphabet.length)]).join('');
let okRandom = true;
for (let i = 0; i < 500 && okRandom; i++) { const a = rnd(), b = rnd(), o = kbDiff(a, b); okRandom = apply(o, a) === b && within(o); }
check(okRandom, '500 random pairs round-trip (apply(diff(a, b), a) === b)');
console.log(failures ? 'RESULT: FAIL' : 'RESULT: PASS');
process.exit(failures ? 1 : 0);
