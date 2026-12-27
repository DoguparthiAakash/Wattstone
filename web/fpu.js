// F and D extensions (IEEE 754) for the JavaScript model. Every result is
// computed exactly with BigInt and rounded once, so rounding modes and flags
// are right by construction. hw/sim/tb_fpu.sv checks the chip's FPU against this one.
// Copyright the Wattstone authors. Apache License 2.0.
(function (root) {
'use strict';

const NV = 16, DZ = 8, OF = 4, UF = 2, NX = 1;
const RNE = 0, RTZ = 1, RDN = 2, RUP = 3, RMM = 4;
const M32 = 0xFFFFFFFFn, BOX = 0xFFFFFFFF00000000n;

const format = (w, e, p) => ({ w, p, emax: (1 << (e - 1)) - 1, emin: 2 - (1 << (e - 1)),
  sign: 1n << BigInt(w - 1), frac: (1n << BigInt(p - 1)) - 1n, ones: (1 << e) - 1,
  inf: BigInt((1 << e) - 1) << BigInt(p - 1),
  nan: (BigInt((1 << e) - 1) << BigInt(p - 1)) | (1n << BigInt(p - 2)) });
const FMT = [format(32, 8, 24), format(64, 11, 53)];

const bitLength = (n) => { const h = n.toString(16); return (h.length - 1) * 4 + 32 - Math.clz32(parseInt(h[0], 16)); };

// Register value to the bits of one format. A single must be NaN-boxed.
const bitsOf = (reg, f) => f.w === 64 ? reg : (reg & BOX) === BOX ? reg & M32 : f.nan;
const boxed = (bits, f) => f.w === 64 ? bits : BOX | bits;

// {s, sig, exp} has the value (-1)^s * sig * 2^exp.
function unpack(bits, f) {
  const s = bits & f.sign ? 1 : 0;
  const e = Number(bits >> BigInt(f.p - 1)) & f.ones, m = bits & f.frac;
  if (e === f.ones) return m ? { s, nan: true, snan: !(m >> BigInt(f.p - 2)), sig: 0n, exp: 0 } : { s, inf: true, sig: 0n, exp: 0 };
  return { s, sig: e ? m | (1n << BigInt(f.p - 1)) : m, exp: (e || 1) - f.emax - (f.p - 1) };
}
const isZero = (v) => !v.nan && !v.inf && v.sig === 0n;

// Round a positive integer by dropping `shift` bits.
function shiftRound(sig, shift, rm, s) {
  if (shift <= 0) return { q: sig << BigInt(-shift), inexact: false };
  const n = BigInt(shift);
  let q = sig >> n;
  const rem = sig - (q << n), half = 1n << (n - 1n);
  if (rem) {
    if (rm === RNE ? rem > half || (rem === half && q & 1n) : rm === RMM ? rem >= half : rm === (s ? RDN : RUP)) q += 1n;
  }
  return { q, inexact: rem !== 0n };
}

// Round an exact value (plus a sticky "there is more") into a format.
function pack(st, f, rm, s, sig, exp, sticky) {
  const sign = s ? f.sign : 0n;
  if (sig === 0n && !sticky) return sign;
  sig = (sig << 3n) | (sticky ? 1n : 0n); exp -= 3;
  const top = exp + bitLength(sig) - 1;
  let q = Math.max(top, f.emin) - (f.p - 1);
  const r = shiftRound(sig, q - exp, rm, s);
  let m = r.q;
  if (r.inexact) {
    st.flags |= NX;
    // Underflow: still below the smallest normal after unbounded rounding.
    if (top < f.emin && !(top === f.emin - 1 && shiftRound(sig, top - (f.p - 1) - exp, rm, s).q >> BigInt(f.p))) st.flags |= UF;
  }
  if (m >> BigInt(f.p)) { m >>= 1n; q += 1; }
  if (!(m >> BigInt(f.p - 1))) return sign | m;                      // subnormal
  const e = q + f.p - 1;
  if (e > f.emax) {
    st.flags |= OF | NX;
    const toInf = rm === RNE || rm === RMM || rm === (s ? RDN : RUP);
    return sign | (toInf ? f.inf : f.inf - 1n);
  }
  return sign | (BigInt(e + f.emax) << BigInt(f.p - 1)) | (m & f.frac);
}

function invalid(st, f) { st.flags |= NV; return f.nan; }
function nanResult(st, f, ...values) {
  if (values.some((v) => v.snan)) st.flags |= NV;
  return f.nan;
}

// Sum of two exact finite values, rounded.
function sum(st, f, rm, a, b) {
  const exp = Math.min(a.exp, b.exp);
  const x = (a.s ? -1n : 1n) * (a.sig << BigInt(a.exp - exp));
  const y = (b.s ? -1n : 1n) * (b.sig << BigInt(b.exp - exp));
  const t = x + y;
  if (t === 0n) return (a.s === b.s ? a.s : rm === RDN) ? f.sign : 0n;
  return pack(st, f, rm, t < 0n ? 1 : 0, t < 0n ? -t : t, exp, false);
}
function add(st, f, rm, a, b) {
  if (a.nan || b.nan) return nanResult(st, f, a, b);
  if (a.inf) return b.inf && a.s !== b.s ? invalid(st, f) : (a.s ? f.sign : 0n) | f.inf;
  if (b.inf) return (b.s ? f.sign : 0n) | f.inf;
  return sum(st, f, rm, a, b);
}
function mul(st, f, rm, a, b) {
  if (a.nan || b.nan) return nanResult(st, f, a, b);
  const s = a.s ^ b.s;
  if (a.inf || b.inf) return isZero(a) || isZero(b) ? invalid(st, f) : (s ? f.sign : 0n) | f.inf;
  return pack(st, f, rm, s, a.sig * b.sig, a.exp + b.exp, false);
}
function fma(st, f, rm, a, b, c) {
  const s = a.s ^ b.s;
  const bad = (a.inf && isZero(b)) || (b.inf && isZero(a));
  if (bad) st.flags |= NV;
  if (a.nan || b.nan || c.nan) return nanResult(st, f, a, b, c);
  if (bad) return f.nan;
  if (a.inf || b.inf) return c.inf && c.s !== s ? invalid(st, f) : (s ? f.sign : 0n) | f.inf;
  if (c.inf) return (c.s ? f.sign : 0n) | f.inf;
  return sum(st, f, rm, { s, sig: a.sig * b.sig, exp: a.exp + b.exp }, c);
}
function div(st, f, rm, a, b) {
  if (a.nan || b.nan) return nanResult(st, f, a, b);
  const s = a.s ^ b.s, sign = s ? f.sign : 0n;
  if (a.inf) return b.inf ? invalid(st, f) : sign | f.inf;
  if (b.inf) return sign;
  if (b.sig === 0n) {
    if (a.sig === 0n) return invalid(st, f);
    st.flags |= DZ; return sign | f.inf;
  }
  if (a.sig === 0n) return sign;
  const k = f.p + 4 + bitLength(b.sig), n = a.sig << BigInt(k);
  return pack(st, f, rm, s, n / b.sig, a.exp - b.exp - k, n % b.sig !== 0n);
}
function sqrt(st, f, rm, a) {
  if (a.nan) return nanResult(st, f, a);
  if (isZero(a)) return a.s ? f.sign : 0n;
  if (a.s) return invalid(st, f);
  if (a.inf) return f.inf;
  let k = 2 * f.p + 8;
  if ((a.exp - k) & 1) k++;
  const n = a.sig << BigInt(k);
  let r = 1n << BigInt((bitLength(n) + 1) >> 1), next = (r + n / r) >> 1n;
  while (next < r) { r = next; next = (r + n / r) >> 1n; }
  return pack(st, f, rm, 0, r, (a.exp - k) / 2, r * r !== n);
}

// Ordering of two non-NaN bit patterns; -0 sorts below +0.
const key = (bits, f) => bits & f.sign ? -(bits & ~f.sign) - 1n : bits;

function minMax(st, f, max, x, y) {
  const a = unpack(x, f), b = unpack(y, f);
  if (a.snan || b.snan) st.flags |= NV;
  if (a.nan) return b.nan ? f.nan : y;
  if (b.nan) return x;
  return (key(x, f) < key(y, f)) !== max ? x : y;
}
function compare(st, f, op, x, y) {                    // 0 fle, 1 flt, 2 feq
  const a = unpack(x, f), b = unpack(y, f);
  if (a.nan || b.nan) { if (op !== 2 || a.snan || b.snan) st.flags |= NV; return 0n; }
  const bothZero = isZero(a) && isZero(b);
  const eq = bothZero || x === y, lt = !bothZero && key(x, f) < key(y, f);
  return (op === 2 ? eq : op === 1 ? lt : lt || eq) ? 1n : 0n;
}
function classify(x, f) {
  const v = unpack(x, f);
  if (v.nan) return v.snan ? 0x100n : 0x200n;
  const bit = v.inf ? 0 : v.sig === 0n ? 3 : v.sig >> BigInt(f.p - 1) ? 1 : 2;
  return 1n << BigInt(v.s ? bit : 7 - bit);
}

// type: 0 w, 1 wu, 2 l, 3 lu. Returns the 64-bit register value.
function toInt(st, rm, v, type) {
  const width = type < 2 ? 32 : 64, signed = !(type & 1);
  const max = (1n << BigInt(width - (signed ? 1 : 0))) - 1n, min = signed ? -max - 1n : 0n;
  let r, inexact = false;
  if (v.nan) r = null;
  else if (v.inf) r = v.s ? min - 1n : max + 1n;
  else {
    const rounded = shiftRound(v.sig, -v.exp, rm, v.s);
    r = v.s ? -rounded.q : rounded.q;
    inexact = rounded.inexact;
  }
  if (r === null || r > max || r < min) { st.flags |= NV; r = r !== null && r < min ? min : max; }
  else if (inexact) st.flags |= NX;
  return BigInt.asUintN(64, BigInt.asIntN(width, r));
}
function fromInt(st, f, rm, reg, type) {
  const width = type < 2 ? 32 : 64;
  const n = type & 1 ? BigInt.asUintN(width, reg) : BigInt.asIntN(width, reg);
  return pack(st, f, rm, n < 0n ? 1 : 0, n < 0n ? -n : n, 0, false);
}
function convert(st, to, from, rm, x) {
  const v = unpack(x, from);
  if (v.nan) return nanResult(st, to, v);
  if (v.inf) return (v.s ? to.sign : 0n) | to.inf;
  return pack(st, to, rm, v.s, v.sig, v.exp, false);
}

// OP-FP and the fused multiply-adds. `regs` holds the f registers, `int` is
// the value of integer register rs1. Returns null for an illegal encoding,
// else {value, toInt, flags}.
function operate(ins, regs, int, frm) {
  const op = ins & 0x7F, f3 = ins >>> 12 & 7, rs1 = ins >>> 15 & 31, rs2 = ins >>> 20 & 31;
  const fmt = ins >>> 25 & 3;
  if (fmt > 1) return null;
  const f = FMT[fmt], st = { flags: 0 };
  const rm = f3 === 7 ? frm : f3;
  const x = bitsOf(regs[rs1], f), y = bitsOf(regs[rs2], f);
  const freg = (bits, ff = f) => ({ value: boxed(bits, ff), toInt: false, flags: st.flags });
  const ireg = (value) => ({ value, toInt: true, flags: st.flags });

  if (op !== 0x53) {                                   // fmadd fmsub fnmsub fnmadd
    if (rm > RMM) return null;
    const a = unpack(x, f), b = unpack(y, f), c = unpack(bitsOf(regs[ins >>> 27], f), f);
    if (op === 0x4B || op === 0x4F) a.s ^= 1;
    if (op === 0x47 || op === 0x4F) c.s ^= 1;
    return freg(fma(st, f, rm, a, b, c));
  }
  switch (ins >>> 27) {
    case 0: case 1: case 2: case 3: {
      if (rm > RMM) return null;
      const a = unpack(x, f), b = unpack(y, f);
      const kind = ins >>> 27;
      if (kind === 1) b.s ^= 1;
      return freg((kind === 2 ? mul : kind === 3 ? div : add)(st, f, rm, a, b));
    }
    case 0x0B:
      return rm > RMM || rs2 ? null : freg(sqrt(st, f, rm, unpack(x, f)));
    case 0x04: {                                       // sign injection
      if (f3 > 2) return null;
      const sign = (f3 === 0 ? y : f3 === 1 ? ~y : x ^ y) & f.sign;
      return freg((x & ~f.sign) | sign);
    }
    case 0x05: return f3 > 1 ? null : freg(minMax(st, f, f3 === 1, x, y));
    case 0x08:                                         // between S and D
      if (rm > RMM || rs2 !== (fmt ^ 1)) return null;
      return freg(convert(st, f, FMT[rs2], rm, bitsOf(regs[rs1], FMT[rs2])));
    case 0x14: return f3 > 2 ? null : ireg(compare(st, f, f3, x, y));
    case 0x18: return rm > RMM || rs2 > 3 ? null : ireg(toInt(st, rm, unpack(x, f), rs2));
    case 0x1A: return rm > RMM || rs2 > 3 ? null : freg(fromInt(st, f, rm, int, rs2));
    case 0x1C:
      if (rs2) return null;
      if (f3 === 1) return ireg(classify(x, f));
      if (f3 !== 0) return null;
      return ireg(fmt ? regs[rs1] : BigInt.asUintN(64, BigInt.asIntN(32, regs[rs1])));
    case 0x1E:
      return rs2 || f3 ? null : freg(fmt ? int : int & M32);
    default: return null;
  }
}

const api = { operate, NV, DZ, OF, UF, NX };
if (typeof module !== 'undefined' && module.exports) module.exports = api;
else root.WattstoneFpu = api;
})(typeof self !== 'undefined' ? self : this);
