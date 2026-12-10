// Checks index.html's HEVC helpers (stripEPB / hevcConfig) against a real VideoToolbox HEVC config packet:
// codec string and the profile/level bytes of the hvcC must match what the encoder itself reports.
import { readFileSync } from 'node:fs';
const html = readFileSync(new URL('../../index.html', import.meta.url), 'utf8');
const start = html.indexOf('function stripEPB');
const end = html.indexOf('let activeCodec');
const code = html.slice(start, end) + `
function splitAnnexB(d){const nals=[];let i=0,start=-1;while(i+2<d.length){if(d[i]===0&&d[i+1]===0&&d[i+2]===1){if(start>=0){let e=i;if(d[e-1]===0)e--;nals.push(d.subarray(start,e))}start=i+3;i+=3}else i++}if(start>=0)nals.push(d.subarray(start));return nals}
return {hevcConfig, splitAnnexB};`;
const { hevcConfig, splitAnnexB } = new Function(code)();
const configs = JSON.parse(readFileSync(process.argv[2], 'utf8'));
const payload = Uint8Array.from(configs.hevc);
let fail = 0;
const check = (c, m) => { console.log((c ? 'ok:   ' : 'FAIL: ') + m); if (!c) fail++; };
check(payload[0] === 2, 'config packet starts with codec id 2 (HEVC)');
const nals = splitAnnexB(payload.subarray(1));
const t = x => (x[0] >> 1) & 63;
const [vps, sps, pps] = [32, 33, 34].map(n => nals.find(x => t(x) === n));
check(vps && sps && pps, 'VPS, SPS, PPS found in the config');
const { codec, description } = hevcConfig(vps, sps, pps);
console.log('codec string:', codec, ' hvcC bytes:', description.length);
check(/^hvc1\.1\.6\.L\d+(\.B0)?$/.test(codec), 'Main profile codec string (hvc1.1.6.L<level>[.B0]): ' + codec);
check(description[0] === 1 && (description[1] & 31) === 1 && description[12] === Number(codec.match(/\.L(\d+)/)[1]), 'hvcC: version 1, profile_idc 1 (Main), level matches codec string');
check((description[21] & 3) === 3, 'hvcC: 4-byte NAL length size');
check(description[22] === 3, 'hvcC: three NAL arrays (VPS/SPS/PPS)');
let o = 23, types = [];
for (let i = 0; i < 3; i++) { types.push(description[o] & 63); const n = (description[o + 3] << 8) | description[o + 4]; o += 5 + n; }
check(types.join() === '32,33,34' && o === description.length, 'hvcC arrays are VPS,SPS,PPS and fill the buffer exactly');
process.exit(fail ? 1 : 0);
