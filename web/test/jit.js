// Differential test of the translator: random programs run once interpreted and
// once translated must leave the same registers, pc, counters and memory.
// Usage: node jit.js [programs]
'use strict';
const { Machine, RAM_BASE, expand } = require('../wattstone.js');

let state = 1;
const random = (n) => {
  state ^= state << 13; state >>>= 0; state ^= state >>> 17; state ^= state << 5; state >>>= 0;
  return state % n;
};
const r = (op, rd, f3, rs1, rs2, f7) => (op | rd << 7 | f3 << 12 | rs1 << 15 | rs2 << 20 | f7 << 25) >>> 0;
const i = (op, rd, f3, rs1, imm) => (op | rd << 7 | f3 << 12 | rs1 << 15 | (imm & 0xFFF) << 20) >>> 0;
const s = (f3, rs1, rs2, imm) => (0x23 | (imm & 31) << 7 | f3 << 12 | rs1 << 15 | rs2 << 20 | (imm >> 5 & 127) << 25) >>> 0;
const b = (f3, rs1, rs2, imm) => (0x63 | (imm >> 11 & 1) << 7 | (imm >> 1 & 15) << 8 | f3 << 12 | rs1 << 15 |
  rs2 << 20 | (imm >> 5 & 63) << 25 | (imm >> 12 & 1) << 31) >>> 0;
const jal = (rd, imm) => (0x6F | rd << 7 | (imm >> 12 & 255) << 12 | (imm >> 11 & 1) << 20 |
  (imm >> 1 & 1023) << 21 | (imm >> 20 & 1) << 31) >>> 0;

// x8 points at the data, x9 counts loop passes and x31 belongs to the trap
// handler; nothing else writes them.
const reg = () => { let n; do n = random(32); while (n === 8 || n === 9 || n === 31); return n; };
const any = () => random(32);

function instruction() {
  switch (random(12)) {
    case 0: return i(0x13, reg(), [0, 2, 3, 4, 6, 7][random(6)], any(), random(4096));
    case 1: return random(2) ? i(0x13, reg(), 1, any(), random(64)) : i(0x13, reg(), 5, any(), random(64) | random(2) << 10);
    case 2: return random(2) ? i(0x1B, reg(), 0, any(), random(4096))
      : [i(0x1B, reg(), 1, any(), random(32)), i(0x1B, reg(), 5, any(), random(32) | random(2) << 10)][random(2)];
    case 3: { const f3 = random(8), f7 = [0, 0, 1, 32][random(4)];
      return r(0x33, reg(), f7 === 32 ? [0, 5][random(2)] : f3, any(), any(), f7); }
    case 4: { const f7 = [0, 1, 32][random(3)];
      return r(0x3B, reg(), f7 === 1 ? [0, 4, 5, 6, 7][random(5)] : f7 === 32 ? [0, 5][random(2)] : [0, 1, 5][random(3)], any(), any(), f7); }
    case 5: return (random(1 << 20) << 12 | reg() << 7 | [0x37, 0x17][random(2)]) >>> 0;
    case 6: { const f3 = random(7); return i(0x03, reg(), f3, 8, (random(200) - 100) << (random(8) ? f3 & 3 : 0)); }
    case 7: { const f3 = random(4); return s(f3, 8, any(), (random(200) - 100) << (random(8) ? f3 : 0)); }
    case 8: { const f3 = 2 + random(2), f5 = [0, 1, 4, 8, 12, 16, 20, 24, 28, 2, 3][random(11)];
      return r(0x2F, reg(), f3, 8, f5 === 2 ? 0 : any(), f5 << 2); }
    case 9: return i(0x03, reg(), 3, 0, 0x100);                 // load that faults
    default: {                                                  // compressed
      for (;;) {
        const half = random(65536);
        if ((half & 3) === 3) continue;
        const ins = expand(half), op = ins & 0x7F, rd = ins >>> 7 & 31, rs1 = ins >>> 15 & 31;
        if (![0x13, 0x1B, 0x33, 0x3B, 0x37].includes(op) || rd === 8 || rd === 9 || rd === 31 || rs1 === 31) continue;
        return { half };
      }
    }
  }
}

function program() {
  const bytes = [];
  const put = (word, size = 4) => { for (let k = 0; k < size; k++) bytes.push(word >>> (8 * k) & 255); };
  const block = (length) => {
    for (let n = 0; n < length; n++) {
      const ins = instruction();
      if (typeof ins === 'number') put(ins); else put(ins.half, 2);
    }
  };
  put(i(0x13, 9, 0, 0, 60));                                    // loop passes
  const loop = bytes.length;
  for (let part = 0; part < 6; part++) {
    block(1 + random(12));
    // Skip some instructions, forward: a branch, jal or jalr.
    const skipped = [];
    const save = bytes.length;
    block(1 + random(4));
    skipped.push(...bytes.splice(save));
    const kind = random(3);
    if (kind === 0) put(b([0, 1, 4, 5, 6, 7][random(6)], any(), any(), skipped.length + 4));
    else if (kind === 1) put(jal(reg(), skipped.length + 4));
    else { const t = 30; put(0x17 | t << 7); put(i(0x67, reg(), 0, t, skipped.length + 8)); }
    bytes.push(...skipped);
  }
  put(i(0x13, 9, 0, 9, -1));
  const back = loop - bytes.length;
  put(b(0, 9, 0, 8));
  put(jal(0, back - 4));
  put(jal(0, 0));
  return new Uint8Array(bytes);
}

// mepc += 4; mret
const handler = new Uint32Array([0x34102FF3, 0x004F8F93, 0x341F9073, 0x30200073]);
const DATA = 0x10000, HANDLER = 0x20000;

// Odd-numbered programs run in supervisor mode under Sv39, with the RAM mapped
// where it is (one gigapage), so the same code goes through address translation.
function run(code, seed, jit, paged) {
  const m = new Machine({ ramSize: 1 << 18, jit, hot: 1 });
  m.load(code, RAM_BASE);
  m.load(new Uint8Array(handler.buffer), RAM_BASE + HANDLER);
  m.csr.mtvec = [(RAM_BASE + HANDLER) | 0, 0];
  if (paged) {
    const table = 0x30000, pte = (RAM_BASE / 4096) * 1024 + 0xCF;     // D A X W R V
    m.ram32[(table >> 2) + 4] = pte | 0;
    m.csr.satp = [(RAM_BASE + table) / 4096, 0x80000000 | 0];
    m.priv = 1;
    m.updateContext();
  }
  state = seed;
  for (let n = 1; n < 32; n++) {
    const pick = random(4);
    m.x[2 * n] = pick === 0 ? random(8) - 4 : pick === 1 ? 0x80000000 | 0 : (random(65536) << 16 | random(65536)) | 0;
    m.x[2 * n + 1] = pick < 2 ? m.x[2 * n] >> 31 : (random(65536) << 16 | random(65536)) | 0;
  }
  m.x[16] = (RAM_BASE + DATA) | 0; m.x[17] = 0;
  for (let n = 0; n < 1024; n++) m.ram32[(DATA - 2048 >> 2) + n] = (random(65536) << 16 | random(65536)) | 0;
  // Uneven slices, so blocks are also cut off by the budget.
  let left = 20000;
  while (left > 0) {
    const slice = Math.min(left, 1 + random(700));
    m.run(slice);
    left -= slice;
  }
  return m;
}

const programs = Number(process.argv[2] || 3000);
let failed = 0, translated = 0;
for (let n = 1; n <= programs && failed < 5; n++) {
  state = n * 2654435761 >>> 0 || 1;
  const code = program(), seed = state;
  const a = run(code, seed, false, n & 1), c = run(code, seed, true, n & 1);
  translated += c.blockCount;
  const differences = [];
  for (let k = 0; k < 64; k++) if (a.x[k] !== c.x[k]) differences.push(`x${k >> 1}${k & 1 ? ' high' : ''}`);
  for (const key of ['pcLo', 'pcHi', 'instret', 'mtime', 'priv', 'mstatus'])
    if (a[key] !== c[key]) differences.push(`${key} ${a[key]} != ${c[key]}`);
  if (Buffer.compare(Buffer.from(a.ram8.buffer), Buffer.from(c.ram8.buffer))) differences.push('memory');
  if (differences.length) { failed++; console.log(`program ${n}: ${differences.slice(0, 6).join(', ')}`); }
}

// Code that rewrites itself must not run stale translations: the loop adds 1 to
// the immediate of its own addi on every pass.
{
  const code = new Uint32Array([
    i(0x13, 9, 0, 0, 100), 0x00000297, i(0x13, 5, 0, 5, 8),         // x5 -> the addi below
    i(0x13, 10, 0, 10, 0), i(0x03, 6, 2, 5, 0), (0x00100000 | 6 << 15 | 6 << 7 | 0x3B) >>> 0,
    0x00100337 | 7 << 7, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
  code.set([i(0x13, 10, 0, 10, 0),           // addi a0, a0, 0 (patched)
    i(0x03, 6, 2, 5, 0),                     // lw  t1, 0(t0)
    0x001003B7,                              // lui t2, 0x100
    r(0x3B, 6, 0, 6, 7, 0),                  // addw t1, t1, t2
    s(2, 5, 6, 0),                           // sw  t1, 0(t0)
    i(0x13, 9, 0, 9, -1),
    b(1, 9, 0, -24), jal(0, 0)], 3);
  for (const jit of [false, true]) {
    const m = new Machine({ ramSize: 1 << 16, jit, hot: 1 });
    m.load(new Uint8Array(code.buffer), RAM_BASE);
    m.run(5000);
    if (m.x[20] !== 4950) { failed++; console.log(`self-modifying code, jit ${jit}: ${m.x[20]} != 4950`); }
  }
}
console.log(`translator: ${programs} random programs, ${translated} blocks translated, ${failed} failures`);
process.exit(failed || !translated ? 1 : 0);
