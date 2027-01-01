// Wattstone in JavaScript: translates blocks of RISC-V instructions into
// JavaScript, so that code which runs often is not decoded again every time.
// Copyright the Wattstone authors. Apache License 2.0.
//
// A block starts where control arrives and lies within one 4 KB page. It is
// found by the physical address of that page, so one translation serves every
// mapping. Writing over translated code throws the page's blocks away. Anything unusual (system
// instructions, floating point, illegal encodings) ends the block and is left
// to the interpreter in wattstone.js.
//
// A block is called as block(machine, registers, pcLo, pcHi, budget). It runs
// at most `budget` instructions, leaves the machine's pc after the last one and
// returns how many ran. Before anything that can trap, it sets the machine's
// pc and `jitDone`, so that a trap is taken exactly as the interpreter does.
(function (root) {
'use strict';

const MAX_LENGTH = 64;

// The page may forbid turning text into code; then there is no translation.
let available = true;
try { new Function('return 1')(); } catch (e) { available = false; }

const lo = (r) => (r ? `x[${2 * r}]` : '0');
const hi = (r) => (r ? `x[${2 * r + 1}]` : '0');
const set = (rd, l, h) => (rd ? `x[${2 * rd}]=${l};x[${2 * rd + 1}]=${h};` : '');
// rd = a 32-bit result, sign-extended.
const word = (rd, v) => (rd ? `{const v=${v};x[${2 * rd}]=v;x[${2 * rd + 1}]=v>>31;}` : '');
// The address `delta` bytes from the block's start, as two halves.
const pcLo = (delta) => (delta ? `(p+${delta})|0` : 'p');
const pcHi = (delta) => `(h+${delta >> 31}+((${pcLo(delta)})>>>0<p>>>0?1:0))|0`;
const goto_ = (delta) => `m.pcLo=${pcLo(delta)};m.pcHi=${pcHi(delta)};`;

// JavaScript for a register-to-register or register-immediate operation, or
// null if the encoding is not one this translator knows.
function arithmetic(ins) {
  const op = ins & 0x7F, rd = ins >>> 7 & 31, f3 = ins >>> 12 & 7;
  const rs1 = ins >>> 15 & 31, rs2 = ins >>> 20 & 31, f7 = ins >>> 25;
  const al = lo(rs1), ah = hi(rs1);
  // 64-bit operation whose statements set l and h.
  const wide = (body) => (rd ? `{let l,h2;${body}x[${2 * rd}]=l;x[${2 * rd + 1}]=h2;}` : '');
  const add = (bl, bh) => wide(`const a=${al};l=(a+${bl})|0;h2=(${ah}+${bh}+((l>>>0)<(a>>>0)?1:0))|0;`);
  const less = (bl, bh, unsigned) => {
    const u = unsigned ? '>>>0' : '';
    return set(rd, `((${ah}${u})<(${bh}${u})||(${ah}===${bh}&&(${al}>>>0)<(${bl}>>>0))?1:0)`, '0');
  };
  const shiftLeft = (s) => wide(
    `const s=${s};if(s===0){l=${al};h2=${ah};}else if(s<32){l=${al}<<s;h2=(${ah}<<s)|(${al}>>>(32-s));}else{l=0;h2=${al}<<(s-32);}`);
  const shiftRight = (s, arith) => {
    const shift = arith ? '>>' : '>>>';
    return wide(`const s=${s};if(s===0){l=${al};h2=${ah};}else if(s<32){l=(${al}>>>s)|(${ah}<<(32-s));h2=${ah}${shift}s;}` +
                `else{l=${ah}${shift}(s-32);h2=${arith ? `${ah}>>31` : '0'};}`);
  };
  switch (op) {
    case 0x13: {
      const imm = ins >> 20, top = imm >> 31;
      switch (f3) {
        case 0:
          if (!rs1) return set(rd, `${imm}`, `${top}`);
          return imm === 0 ? set(rd, al, ah) : add(`${imm}`, `${top}`);
        case 1: return ins >>> 26 ? null : shiftLeft(`${imm & 63}`);
        case 2: return set(rd, `(${ah}<${top}||(${ah}===${top}&&(${al}>>>0)<${imm >>> 0})?1:0)`, '0');
        case 3: return set(rd, `((${ah}>>>0)<${top >>> 0}||(${ah}===${top}&&(${al}>>>0)<${imm >>> 0})?1:0)`, '0');
        case 4: return set(rd, `${al}^${imm}`, `${ah}^${top}`);
        case 5: {
          const kind = ins >>> 26;
          return kind !== 0 && kind !== 16 ? null : shiftRight(`${imm & 63}`, kind === 16);
        }
        case 6: return set(rd, `${al}|${imm}`, `${ah}|${top}`);
        default: return set(rd, `${al}&${imm}`, `${ah}&${top}`);
      }
    }
    case 0x1B:
      if (f3 === 0) return word(rd, `(${al}+${ins >> 20})|0`);
      if (f3 === 1 && f7 === 0) return word(rd, `${al}<<${rs2}`);
      if (f3 === 5 && f7 === 0) return word(rd, `(${al}>>>${rs2})|0`);
      if (f3 === 5 && f7 === 32) return word(rd, `${al}>>${rs2}`);
      return null;
    case 0x33: {
      const bl = lo(rs2), bh = hi(rs2);
      if (f7 === 1) {
        if (f3 === 0) return rd ? `{const a=${al},b=${bl};const a0=a&65535,a1=a>>>16,b0=b&65535,b1=b>>>16;` +
          `const p00=a0*b0,p01=a0*b1,p10=a1*b0;const mid=(p00>>>16)+(p01&65535)+(p10&65535);` +
          `const h2=(a1*b1+(p01>>>16)+(p10>>>16)+(mid>>>16)+Math.imul(a,${bh})+Math.imul(${ah},b))|0;` +
          `x[${2 * rd}]=((mid<<16)|(p00&65535))|0;x[${2 * rd + 1}]=h2;}` : '';
        return rd ? `{const r=m.wide(${f3},${al},${ah},${bl},${bh});x[${2 * rd}]=r[0];x[${2 * rd + 1}]=r[1];}` : '';
      }
      if (f7 === 0) {
        switch (f3) {
          case 0: return add(bl, bh);
          case 1: return shiftLeft(`${bl}&63`);
          case 2: return less(bl, bh, false);
          case 3: return less(bl, bh, true);
          case 4: return set(rd, `${al}^${bl}`, `${ah}^${bh}`);
          case 5: return shiftRight(`${bl}&63`, false);
          case 6: return set(rd, `${al}|${bl}`, `${ah}|${bh}`);
          default: return set(rd, `${al}&${bl}`, `${ah}&${bh}`);
        }
      }
      if (f7 === 32 && f3 === 0)
        return wide(`const a=${al},b=${bl};l=(a-b)|0;h2=(${ah}-${bh}-((a>>>0)<(b>>>0)?1:0))|0;`);
      if (f7 === 32 && f3 === 5) return shiftRight(`${bl}&63`, true);
      return null;
    }
    case 0x3B: {
      const bl = lo(rs2);
      if (f7 === 0 && f3 === 0) return word(rd, `(${al}+${bl})|0`);
      if (f7 === 32 && f3 === 0) return word(rd, `(${al}-${bl})|0`);
      if (f7 === 0 && f3 === 1) return word(rd, `${al}<<(${bl}&31)`);
      if (f7 === 0 && f3 === 5) return word(rd, `(${al}>>>(${bl}&31))|0`);
      if (f7 === 32 && f3 === 5) return word(rd, `${al}>>(${bl}&31)`);
      if (f7 !== 1) return null;
      if (f3 === 0) return word(rd, `Math.imul(${al},${bl})`);
      if (f3 === 4) return word(rd, `${bl}===0?-1:(${al}/${bl})|0`);
      if (f3 === 5) return word(rd, `${bl}===0?-1:((${al}>>>0)/(${bl}>>>0))|0`);
      if (f3 === 6) return word(rd, `${bl}===0?${al}:(${al}%${bl})|0`);
      if (f3 === 7) return word(rd, `${bl}===0?${al}:((${al}>>>0)%(${bl}>>>0))|0`);
      return null;
    }
  }
  return null;
}

// The source of the block at `offset` in RAM, or null if not even one
// instruction can be translated. `expand` widens a compressed instruction.
function translate(ram16, offset, expand) {
  const start = offset & 0xFFF, page = offset - start;
  const code = [];
  let delta = 0, count = 0, ended = false;
  // What follows an instruction that may have touched a device or this code:
  // leave at once if asked to.
  const leave = (next) => `if(m.stop){${goto_(next)}return n+${count + 1};}`;
  // Before anything that may trap.
  const mark = () => `m.pcLo=${pcLo(delta)};m.jitDone=n+${count};`;

  while (!ended && count < MAX_LENGTH) {
    const at = start + delta;
    if (at > 0xFFE) break;
    let ins = ram16[(page + at) >> 1], size = 2;
    if ((ins & 3) === 3) {
      if (at > 0xFFC) break;
      ins |= ram16[(page + at + 2) >> 1] << 16;
      size = 4;
    } else ins = expand(ins);
    const op = ins & 0x7F, rd = ins >>> 7 & 31, f3 = ins >>> 12 & 7;
    const rs1 = ins >>> 15 & 31, rs2 = ins >>> 20 & 31;
    const next = delta + size;
    let text = null;

    // The address rs1 + imm, as va (low half) and vh.
    const address = (imm) => `const a=${lo(rs1)},va=(a+${imm})|0,vh=(${hi(rs1)}+${imm >> 31}+((va>>>0)<(a>>>0)?1:0))|0;`;

    if (op === 0x37) text = set(rd, `${ins & 0xFFFFF000}`, `${(ins & 0xFFFFF000) >> 31}`);
    else if (op === 0x17) {
      const target = delta + (ins & 0xFFFFF000);
      // The offset may not fit 32 bits once added, so add the halves here.
      if ((target | 0) === target) text = rd ? `{const l=${pcLo(target)};x[${2 * rd}]=l;x[${2 * rd + 1}]=${pcHi(target)};}` : '';
    } else if (op === 0x6F) {
      const imm = ((ins >> 31) << 20) | (ins & 0xFF000) | ((ins >>> 9) & 0x800) | ((ins >>> 20) & 0x7FE);
      const out = `${goto_(delta + imm)}return n+${count + 1};`;
      // A jump back to the start stays inside the block while budget lasts.
      text = set(rd, pcLo(next), pcHi(next)) +
        (delta + imm === 0 ? `n+=${count + 1};if(n+LENGTH<=budget)continue;${goto_(0)}return n;` : out);
      ended = true;
    } else if (op === 0x67 && f3 === 0) {
      const imm = ins >> 20;
      text = `{${address(imm)}${set(rd, pcLo(next), pcHi(next))}m.pcLo=va&~1;m.pcHi=vh;return n+${count + 1};}`;
      ended = true;
    } else if (op === 0x63 && f3 !== 2 && f3 !== 3) {
      const al = lo(rs1), ah = hi(rs1), bl = lo(rs2), bh = hi(rs2);
      const below = (u) => `((${ah}${u})<(${bh}${u})||(${ah}===${bh}&&(${al}>>>0)<(${bl}>>>0)))`;
      const taken = f3 === 0 ? `${al}===${bl}&&${ah}===${bh}` : f3 === 1 ? `${al}!==${bl}||${ah}!==${bh}`
        : f3 === 4 ? below('') : f3 === 5 ? `!${below('')}` : f3 === 6 ? below('>>>0') : `!${below('>>>0')}`;
      const imm = ((ins >> 31) << 12) | ((ins << 4) & 0x800) | ((ins >>> 20) & 0x7E0) | ((ins >>> 7) & 0x1E);
      const target = delta + imm;
      // A branch back to the start stays inside the block while budget lasts.
      const again = target === 0 ? `n+=${count + 1};if(n+LENGTH<=budget)continue;${goto_(0)}return n;`
        : `${goto_(target)}return n+${count + 1};`;
      text = `if(${taken}){${again}}`;
    } else if (op === 0x03 && f3 !== 7) {
      const bytes = 1 << (f3 & 3), signed = f3 < 4;
      const get = (o) => (bytes >= 4 ? `ram32[${o}>>2]` : bytes === 2 ? `ram16[${o}>>1]` : `ram8[${o}]`);
      const extend = (v) => (bytes === 1 ? (signed ? `${v}<<24>>24` : `${v}&255`)
        : bytes === 2 ? (signed ? `${v}<<16>>16` : `${v}&65535`) : v);
      const top = bytes === 8 ? 'u' : signed ? 'v>>31' : '0';
      const slow = bytes === 8
        ? `if(va&7)m.misaligned(4,va,vh);v=m.loadValue(va,vh,4);u=m.loadValue((va+4)|0,vh,4);`
        : `v=m.loadValue(va,vh,${bytes});`;
      text = `{${address(ins >> 20)}const i=va>>>12&1023;let v,u,fast=false;` +
        `if(!(va&${bytes - 1})&&dr.tag[i]===va>>>12&&dr.hi[i]===vh){const o=dr.page[i]|(va&4095);` +
        `v=${get('o')};${bytes === 8 ? 'u=ram32[(o>>2)+1];' : ''}fast=true;}else{${mark()}${slow}}` +
        `v=${extend('v')};${set(rd, 'v', top)}if(!fast){${leave(next)}}}`;
    } else if (op === 0x23 && f3 < 4) {
      const imm = ((ins >> 25) << 5) | rd, bytes = 1 << f3;
      const put = bytes >= 4 ? 'ram32[o>>2]' : bytes === 2 ? 'ram16[o>>1]' : 'ram8[o]';
      const slow = bytes === 8
        ? `if(va&7)m.misaligned(6,va,vh);m.storeValue(va,vh,4,${lo(rs2)});m.storeValue((va+4)|0,vh,4,${hi(rs2)});`
        : `m.storeValue(va,vh,${bytes},${lo(rs2)});`;
      text = `{${address(imm)}const i=va>>>12&1023;` +
        `if(!(va&${bytes - 1})&&dw.tag[i]===va>>>12&&dw.hi[i]===vh){const o=dw.page[i]|(va&4095);` +
        `${put}=${lo(rs2)};${bytes === 8 ? `ram32[(o>>2)+1]=${hi(rs2)};` : ''}` +
        `if(flags[o>>>12]){m.written(o,${bytes});${leave(next)}}}else{${mark()}${slow}${leave(next)}}}`;
    } else if (op === 0x2F) {
      // Atomics go through the interpreter's routine.
      const f5 = ins >>> 27, known = f5 === 2 || f5 === 3 || f5 === 1 || (f5 & 3) === 0;
      if (known && (f3 === 2 || f3 === 3) && (f5 !== 2 || rs2 === 0))
        text = `{${mark()}const r=m.atomic(${ins},${size},0,${f3},${rs2},${lo(rs1)},${hi(rs1)});` +
          `${set(rd, 'r[0]', 'r[1]')}${leave(next)}}`;
    } else if (op === 0x0F && f3 === 0) text = '';
    else text = arithmetic(ins);

    if (text === null) break;
    code.push(text);
    delta = next;
    count++;
  }
  if (!count) return null;
  if (!ended) code.push(`${goto_(delta)}return n+${count};`);
  const body = code.join('\n').replace(/LENGTH/g, String(count));
  return { count, bytes: delta, source:
    `const dr=m.dr,dw=m.dw,ram8=m.ram8,ram16=m.ram16,ram32=m.ram32,flags=m.codeFlags;let n=0;\n` +
    `for(;;){\n${body}\n}` };
}

function compile(ram16, offset, expand) {
  const t = translate(ram16, offset, expand);
  if (!t) return null;
  const block = new Function('m', 'x', 'p', 'h', 'budget', t.source);
  block.count = t.count;
  block.bytes = t.bytes;
  return block;
}

const api = { compile, translate, available };
if (typeof module !== 'undefined' && module.exports) module.exports = api;
else root.WattstoneJit = api;
})(typeof self !== 'undefined' ? self : this);
