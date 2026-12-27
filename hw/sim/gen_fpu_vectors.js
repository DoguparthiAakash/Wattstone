// Random and corner-case vectors for tb_fpu.sv. Expected values come from the
// JavaScript model's FPU, which computes each result exactly and rounds once.
// Usage: node gen_fpu_vectors.js <count>   (the sequence is always the same)
'use strict';
const Fpu = require('../../web/fpu.js');

let seed = 0x9E3779B97F4A7C15n;
const next = () => {                                      // xorshift64
  seed ^= BigInt.asUintN(64, seed << 13n); seed ^= seed >> 7n; seed ^= BigInt.asUintN(64, seed << 17n);
  return seed;
};
const below = (n) => Number(next() % BigInt(n));
const pick = (list) => list[below(list.length)];

function operand(dbl) {
  const ebits = dbl ? 11 : 8, mbits = dbl ? 52 : 23, emax = (1 << ebits) - 1, bias = emax >> 1;
  const mask = (1n << BigInt(mbits)) - 1n;
  let m = next() & mask, e = below(emax + 1);
  switch (below(4)) {                                     // mantissas that stress rounding
    case 0: m = 0n; break;
    case 1: m = mask ^ (1n << BigInt(below(mbits)) >> 1n); break;
    case 2: m = 1n << BigInt(below(mbits)); break;
  }
  switch (below(8)) {
    case 0: e = 0; break;                                 // zero and subnormals
    case 1: e = emax; break;                              // infinity and NaNs
    case 2: e = pick([1, 2, emax - 1, emax - 2]); break;
    case 3: case 4: case 5: e = bias + below(130) - 65; break;
    case 6: e = pick([bias / 2, bias + (bias >> 1), bias - 24, bias + 63]) + below(5) - 2 | 0; break;
  }
  const bits = BigInt(below(2)) << BigInt(ebits + mbits) | BigInt(e) << BigInt(mbits) | m;
  if (dbl) return bits;
  return below(32) === 0 ? bits | BigInt(below(0x7FFFFFFF)) << 32n : 0xFFFFFFFFn << 32n | bits;
}

const regs = new Array(32).fill(0n);
const count = +process.argv[2] || 100000;
let out = '';
for (let n = 0; n < count; n++) {
  const dbl = below(2), rm = below(5), frm = below(5), dynamic = below(4) === 0;
  const f3rm = dynamic ? 7 : rm;
  const kind = pick([0, 0, 1, 1, 2, 2, 3, 0x0B, 0x04, 0x05, 0x08, 0x14, 0x18, 0x1A, 0x1C, 0x1E, -1, -1, -1]);
  let op = 0x53, f3 = f3rm, rs2 = 2, f5 = kind;
  if (kind === -1) { op = pick([0x43, 0x47, 0x4B, 0x4F]); f5 = 3; }          // rs3 = f3
  if (kind === 0x0B) rs2 = 0;
  if (kind === 0x04) f3 = below(3);
  if (kind === 0x05) f3 = below(2);
  if (kind === 0x14) f3 = below(3);
  if (kind === 0x08) rs2 = dbl ^ 1;
  if (kind === 0x18 || kind === 0x1A) rs2 = below(4);
  if (kind === 0x1C) { rs2 = 0; f3 = below(2); }
  if (kind === 0x1E) { rs2 = 0; f3 = 0; }
  const ins = (f5 << 27 | dbl << 25 | rs2 << 20 | 1 << 15 | f3 << 12 | 5 << 7 | op) >>> 0;

  const source = kind === 0x08 ? dbl ^ 1 : dbl;
  let a = operand(source), b = operand(dbl), c = operand(dbl);
  if (below(8) === 0) b = a ^ (BigInt(below(2)) << (dbl ? 63n : 31n)) ^ BigInt(below(4));
  if (kind === 0x18 && below(2)) {                        // near the integer limits
    const e = pick([-1, 0, 1, 30, 31, 32, 62, 63, 64]) + (dbl ? 1023 : 127);
    a = BigInt(below(2)) << (dbl ? 63n : 31n) | BigInt(e) << (dbl ? 52n : 23n) |
        (next() & (below(2) ? 3n : dbl ? (1n << 52n) - 1n : (1n << 23n) - 1n));
    if (!dbl) a |= 0xFFFFFFFFn << 32n;
  }
  const x = below(3) ? next() >> BigInt(below(64)) : BigInt.asUintN(64, -(next() >> BigInt(below(64))));
  if (kind === -1 && below(3) === 0) {                    // c close to -(a * b)
    regs[1] = a; regs[2] = b;
    const product = Fpu.operate((2 << 27 | dbl << 25 | 2 << 20 | 1 << 15 | 0x53) >>> 0, regs, 0n, 0).value;
    c = product ^ (BigInt(below(2)) << (dbl ? 63n : 31n)) ^ BigInt(below(3));
  }
  regs[1] = a; regs[2] = b; regs[3] = c;
  const r = Fpu.operate(ins, regs, x, frm);
  if (!r) throw new Error(`no result for ${ins.toString(16)}`);
  out += `${ins.toString(16)} ${frm} ${a.toString(16)} ${b.toString(16)} ${c.toString(16)} ` +
         `${x.toString(16)} ${r.value.toString(16)} ${r.flags.toString(16)}\n`;
  if (out.length > 1 << 16) { process.stdout.write(out); out = ''; }
}
process.stdout.write(out);
