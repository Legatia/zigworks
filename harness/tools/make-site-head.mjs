// Dev only: the site's head (gweyn-site/head.bin), made from the desk's base
// head (desk-assets/base-head.bin, ICT-FaceKit, MIT).
//
//   node tools/make-site-head.mjs desk-assets/base-head.bin ../gweyn-site/head.bin
//
// Keeps the head's surface without the mouth's inside, adds two eyeballs,
// and stores positions and the jawOpen and eyeBlink (left and right summed)
// shapes as 16-bit numbers (30000 = half the head's largest extent), the
// normals as bytes (the fourth byte is 1 on an eyeball) and the triangles.
import { readFileSync, writeFileSync } from 'node:fs';
const [src, out] = process.argv.slice(2);
if (!src || !out) { console.error('usage: node tools/make-site-head.mjs BASE-HEAD OUT'); process.exit(2); }
const b = readFileSync(src);
const hlen = b.readUInt32LE(12), meta = JSON.parse(b.subarray(16, 16 + hlen).toString()), base = 16 + hlen;
const sl = (n, sz) => { const d = meta.arrays[n]; return b.buffer.slice(b.byteOffset + base + d[1], b.byteOffset + base + d[1] + d[2] * sz); };
const f32 = (n) => new Float32Array(sl(n, 4));
const idx = new Uint16Array(sl('head.idx', 2)), part = new Uint8Array(sl('head.part', 1)), pos = f32('head.pos');
const jaw = f32('shape.jawOpen.pos'), bl = f32('shape.eyeBlink_L.pos'), br = f32('shape.eyeBlink_R.pos');

const tris = [];
for (let t = 0; t < idx.length; t += 3) if (!part[idx[t]] && !part[idx[t + 1]] && !part[idx[t + 2]]) tris.push(idx[t], idx[t + 1], idx[t + 2]);
const map = new Int32Array(pos.length / 3).fill(-1); let n = 0;
for (const v of tris) if (map[v] < 0) map[v] = n++;
const keep = new Int32Array(n); map.forEach((m, i) => { if (m >= 0) keep[m] = i; });

const P = [], J = [], B = [], N = [], T = [];
const nrm = new Float32Array(n * 3);
for (let t = 0; t < tris.length; t += 3) {
  const a = tris[t] * 3, c = tris[t + 1] * 3, d = tris[t + 2] * 3;
  const ux = pos[c] - pos[a], uy = pos[c + 1] - pos[a + 1], uz = pos[c + 2] - pos[a + 2], vx = pos[d] - pos[a], vy = pos[d + 1] - pos[a + 1], vz = pos[d + 2] - pos[a + 2];
  const x = uy * vz - uz * vy, y = uz * vx - ux * vz, z = ux * vy - uy * vx;
  for (const v of [tris[t], tris[t + 1], tris[t + 2]]) { const m = map[v] * 3; nrm[m] += x; nrm[m + 1] += y; nrm[m + 2] += z; }
  T.push(map[tris[t]], map[tris[t + 1]], map[tris[t + 2]]);
}
let tip = 0;
for (let i = 0; i < n; i++) if (pos[keep[i] * 3 + 2] > pos[keep[tip] * 3 + 2]) tip = i;
const sgn = nrm[tip * 3 + 2] < 0 ? -1 : 1;
const mn = [1e9, 1e9, 1e9], mx = [-1e9, -1e9, -1e9];
for (let i = 0; i < n; i++) for (let k = 0; k < 3; k++) { const v = pos[keep[i] * 3 + k]; mn[k] = Math.min(mn[k], v); mx[k] = Math.max(mx[k], v); }
const c0 = mn.map((v, k) => (v + mx[k]) / 2), half = Math.max(...mn.map((v, k) => mx[k] - v)) / 2;
const q = (v) => Math.max(-32767, Math.min(32767, Math.round(v / half * 30000)));
for (let i = 0; i < n; i++) {
  const s = keep[i] * 3, l = Math.hypot(nrm[i * 3], nrm[i * 3 + 1], nrm[i * 3 + 2]) || 1;
  for (let k = 0; k < 3; k++) { P.push(q(pos[s + k] - c0[k])); J.push(q(jaw[s + k])); B.push(q(bl[s + k] + br[s + k])); N.push(Math.round(sgn * nrm[i * 3 + k] / l * 127)); }
  N.push(0);
}
// The eyeballs: a sphere behind each lid (the vertices a blink moves).
let count = n;
for (const side of [-1, 1]) {
  const shape = side < 0 ? (Math.abs(sum(bl, -1)) > Math.abs(sum(br, -1)) ? bl : br) : (Math.abs(sum(bl, 1)) > Math.abs(sum(br, 1)) ? bl : br);
  let big = 0;
  for (let i = 0; i < n; i++) { const s = keep[i] * 3; if (pos[s] * side > 0) big = Math.max(big, Math.hypot(shape[s], shape[s + 1], shape[s + 2])); }
  const lo = [1e9, 1e9, 1e9], hi = [-1e9, -1e9, -1e9];
  for (let i = 0; i < n; i++) {
    const s = keep[i] * 3;
    if (pos[s] * side <= 0 || Math.hypot(shape[s], shape[s + 1], shape[s + 2]) < big * 0.35) continue;
    for (let k = 0; k < 3; k++) { lo[k] = Math.min(lo[k], pos[s + k]); hi[k] = Math.max(hi[k], pos[s + k]); }
  }
  const r = (hi[0] - lo[0]) * 0.56;
  const c = [(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2 - (hi[1] - lo[1]) * 0.25, hi[2] - r * 0.92];
  console.log('eye', side, 'centre', c.map((v) => v.toFixed(2)).join(','), 'radius', r.toFixed(2));
  const rows = 10, cols = 16, first = count;
  for (let i = 0; i <= rows; i++) for (let j = 0; j <= cols; j++) {
    const th = i / rows * Math.PI, ph = j / cols * 2 * Math.PI;
    const d = [Math.sin(th) * Math.cos(ph), Math.cos(th), Math.sin(th) * Math.sin(ph)];
    for (let k = 0; k < 3; k++) { P.push(q(c[k] + d[k] * r - c0[k])); J.push(0); B.push(0); N.push(Math.round(d[k] * 127)); }
    N.push(1); count++;
  }
  for (let i = 0; i < rows; i++) for (let j = 0; j < cols; j++) {
    const a = first + i * (cols + 1) + j, d = a + cols + 1;
    T.push(a, d, a + 1, a + 1, d, d + 1);
  }
}
function sum(shape, side) { let s = 0; for (let i = 0; i < n; i++) { const k = keep[i] * 3; if (pos[k] * side > 0) s += Math.abs(shape[k + 1]); } return s; }

const head = new Uint32Array([0x33594547, count, T.length / 3, 0]);
writeFileSync(out, Buffer.concat([head, new Int16Array(P), new Int16Array(J), new Int16Array(B), new Int8Array(N), new Uint16Array(T)].map((a) => Buffer.from(a.buffer))));
console.log('vertices', count, 'triangles', T.length / 3);
