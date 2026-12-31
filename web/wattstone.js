// Wattstone in JavaScript: a software model of the chip in hw/rtl.
// Copyright the Wattstone authors. Apache License 2.0.
//
// CPU (RV64GC, M/S/U, Sv39), CLINT, PLIC, 16550 UART, GPU, NPU and TPU,
// following the SystemVerilog. It is an instruction-level model, not
// cycle-accurate: one instruction is one timer tick and accelerator jobs
// finish at once. It also has things the chip does not have yet: virtio disks
// (a CD and a hard disk), a framebuffer, and a virtio keyboard and pointer.
(function (root) {
'use strict';

const Fpu = typeof module !== 'undefined' && module.exports ? require('./fpu.js') : root.WattstoneFpu;
const Jit = typeof module !== 'undefined' && module.exports ? require('./jit.js') : root.WattstoneJit;
const HOT = 16, HOT_AFTER_REWRITES = 2000, MAX_BLOCKS = 60000;
const RAM_BASE = 0x80000000;
const TWO32 = 4294967296;
const TLB_SIZE = 1024, TLB_MASK = TLB_SIZE - 1;
const READ = 0, WRITE = 1, EXEC = 2;

class Trap { constructor(cause, lo, hi) { this.cause = cause; this.lo = lo; this.hi = hi; } }

// ------------------------------------------------------- compressed expander
const LOAD = 0x03, STORE = 0x23, OPIMM = 0x13, OPIMMW = 0x1B, OP = 0x33, OPW = 0x3B,
      LUI = 0x37, JALR = 0x67;
const itype = (imm, rs1, f3, rd, op) =>
  ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
const stype = (imm, rs2, rs1, f3) =>
  ((imm >> 5 & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((imm & 31) << 7) | STORE;
const rtype = (f7, rs2, rs1, f3, rd, op) =>
  (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;

function expand(c) {
  const bit = (n) => c >> n & 1;
  const bits = (h, l) => c >> l & ((1 << (h - l + 1)) - 1);
  const rd = bits(11, 7), rs2 = bits(6, 2);
  const rdp = 8 + bits(4, 2), rs1p = 8 + bits(9, 7);
  const sh = bit(12) << 5 | bits(6, 2);
  const imm6 = bit(12) ? sh - 64 : sh;
  const lwOff = bit(5) << 6 | bits(12, 10) << 3 | bit(6) << 2;
  const ldOff = bits(6, 5) << 6 | bits(12, 10) << 3;
  switch ((c & 3) << 3 | bits(15, 13)) {
    case 0b00001: return itype(ldOff, rs1p, 3, rdp, 0x07);                      // c.fld
    case 0b00101: return stype(ldOff, rdp, rs1p, 3) & ~0x7F | 0x27;             // c.fsd
    case 0b10001: return itype(bits(4, 2) << 6 | bit(12) << 5 | bits(6, 5) << 3, 2, 3, rd, 0x07);
    case 0b10101: return stype(bits(9, 7) << 6 | bits(12, 10) << 3, rs2, 2, 3) & ~0x7F | 0x27;
    case 0b00000: {
      const imm = bits(10, 7) << 6 | bits(12, 11) << 4 | bit(5) << 3 | bit(6) << 2;
      return imm ? itype(imm, 2, 0, rdp, OPIMM) : 0;
    }
    case 0b00010: return itype(lwOff, rs1p, 2, rdp, LOAD);
    case 0b00011: return itype(ldOff, rs1p, 3, rdp, LOAD);
    case 0b00110: return stype(lwOff, rdp, rs1p, 2);
    case 0b00111: return stype(ldOff, rdp, rs1p, 3);
    case 0b01000: return itype(imm6, rd, 0, rd, OPIMM);
    case 0b01001: return rd ? itype(imm6, rd, 0, rd, OPIMMW) : 0;
    case 0b01010: return itype(imm6, 0, 0, rd, OPIMM);
    case 0b01011: {
      if (!sh) return 0;
      if (rd === 2) {
        const imm = bit(12) << 9 | bits(4, 3) << 7 | bit(5) << 6 | bit(2) << 5 | bit(6) << 4;
        return itype(bit(12) ? imm - 1024 : imm, 2, 0, 2, OPIMM);
      }
      return (imm6 << 12) | (rd << 7) | LUI;
    }
    case 0b01100:
      switch (bits(11, 10)) {
        case 0: return itype(sh, rs1p, 5, rs1p, OPIMM);
        case 1: return itype(0x400 | sh, rs1p, 5, rs1p, OPIMM);
        case 2: return itype(imm6, rs1p, 7, rs1p, OPIMM);
        default: {
          const table = [[0x20, 0, OP], [0, 4, OP], [0, 6, OP], [0, 7, OP], [0x20, 0, OPW], [0, 0, OPW]];
          const e = table[bit(12) << 2 | bits(6, 5)];
          return e ? rtype(e[0], rdp, rs1p, e[1], rs1p, e[2]) : 0;
        }
      }
    case 0b01101: {
      let j = bit(12) << 11 | bit(8) << 10 | bits(10, 9) << 8 | bit(6) << 7 |
              bit(7) << 6 | bit(2) << 5 | bit(11) << 4 | bits(5, 3) << 1;
      if (bit(12)) j -= 4096;
      return ((j >> 20 & 1) << 31) | ((j >> 1 & 0x3FF) << 21) | ((j >> 11 & 1) << 20) |
             ((j >> 12 & 0xFF) << 12) | 0x6F;
    }
    case 0b01110:
    case 0b01111: {
      let b = bit(12) << 8 | bits(6, 5) << 6 | bit(2) << 5 | bits(11, 10) << 3 | bits(4, 3) << 1;
      if (bit(12)) b -= 512;
      return ((b >> 12 & 1) << 31) | ((b >> 5 & 0x3F) << 25) | (rs1p << 15) | (bit(13) << 12) |
             ((b >> 1 & 0xF) << 8) | ((b >> 11 & 1) << 7) | 0x63;
    }
    case 0b10000: return itype(sh, rd, 1, rd, OPIMM);
    case 0b10010: return rd ? itype(bits(3, 2) << 6 | bit(12) << 5 | bits(6, 4) << 2, 2, 2, rd, LOAD) : 0;
    case 0b10011: return rd ? itype(bits(4, 2) << 6 | bit(12) << 5 | bits(6, 5) << 3, 2, 3, rd, LOAD) : 0;
    case 0b10100:
      if (rs2) return rtype(0, rs2, bit(12) ? rd : 0, 0, rd, OP);
      if (rd) return itype(0, rd, 0, bit(12), JALR);
      return bit(12) ? 0x00100073 : 0;
    case 0b10110: return stype(bits(8, 7) << 6 | bits(12, 9) << 2, rs2, 2, 2);
    case 0b10111: return stype(bits(9, 7) << 6 | bits(12, 10) << 3, rs2, 2, 3);
    default: return 0;
  }
}

// ------------------------------------------------------------------- devices
class Plic {
  constructor() {
    this.prio = new Int32Array(11);
    this.pending = 0; this.active = 0;
    this.enable = [0, 0]; this.threshold = [0, 0];
    this.level = 0;                       // source lines, bit = id
  }
  best(c) {
    let id = 0, p = 0;
    for (let i = 1; i <= 10; i++)
      if ((this.pending & this.enable[c]) >> i & 1 && this.prio[i] > p) { id = i; p = this.prio[i]; }
    return [id, p];
  }
  set(id, high) {
    if (high) this.level |= 1 << id; else this.level &= ~(1 << id);
    this.pending |= this.level & ~this.active;
  }
  irq(c) { return this.best(c)[1] > this.threshold[c]; }
  read(a) {
    if (a < 0x1000) return a >> 2 <= 10 ? this.prio[a >> 2] : 0;
    if (a === 0x1000) return this.pending;
    if (a === 0x2000) return this.enable[0];
    if (a === 0x2080) return this.enable[1];
    const c = a >> 12 & 1;
    if ((a & ~0x1000) === 0x200000) return this.threshold[c];
    if ((a & ~0x1000) === 0x200004) {
      const id = this.best(c)[0];
      if (id) { this.pending &= ~(1 << id); this.active |= 1 << id; }
      return id;
    }
    return 0;
  }
  write(a, v) {
    if (a < 0x1000) { if (a >> 2 >= 1 && a >> 2 <= 10) this.prio[a >> 2] = v & 7; return; }
    if (a === 0x2000) this.enable[0] = v & 0x7FE;
    else if (a === 0x2080) this.enable[1] = v & 0x7FE;
    else if ((a & ~0x1000) === 0x200000) this.threshold[a >> 12 & 1] = v & 7;
    else if ((a & ~0x1000) === 0x200004 && v <= 10) {
      this.active &= ~(1 << v);
      this.pending |= this.level & ~this.active;
    }
  }
}

class Uart {
  constructor(output) {
    this.output = output;
    this.rx = []; this.head = 0;
    this.ier = 0; this.lcr = 0; this.mcr = 0; this.scr = 0; this.dll = 0; this.dlm = 0;
    this.fifo = false; this.thre = false;
  }
  get available() { return this.head < this.rx.length; }
  push(bytes) {
    if (!this.available) { this.rx = []; this.head = 0; }
    for (const b of bytes) this.rx.push(b);
  }
  iid() {
    if (this.ier & 1 && this.available) return 4;
    if (this.ier & 2 && this.thre) return 2;
    return 1;
  }
  irq() { return this.iid() !== 1; }
  read(a) {
    switch (a) {
      case 0:
        if (this.lcr & 0x80) return this.dll;
        return this.available ? this.rx[this.head++] : 0;
      case 1: return this.lcr & 0x80 ? this.dlm : this.ier;
      case 2: {
        const id = this.iid();
        if (id === 2) this.thre = false;
        return (this.fifo ? 0xC0 : 0) | id;
      }
      case 3: return this.lcr;
      case 4: return this.mcr;
      case 5: return 0x60 | (this.available ? 1 : 0);
      case 6: return 0xB0;
      default: return this.scr;
    }
  }
  write(a, v) {
    switch (a) {
      case 0:
        if (this.lcr & 0x80) { this.dll = v; return; }
        if (this.mcr & 0x10) this.push([v]); else this.output(v);
        this.thre = true;                  // sent at once
        break;
      case 1:
        if (this.lcr & 0x80) { this.dlm = v; return; }
        if (v & 2 && !(this.ier & 2)) this.thre = true;
        this.ier = v & 15;
        break;
      case 2:
        this.fifo = !!(v & 1);
        if (v & 2) { this.rx = []; this.head = 0; }
        break;
      case 3: this.lcr = v; break;
      case 4: this.mcr = v & 31; break;
      case 7: this.scr = v; break;
    }
  }
}

// The GPU (hw/rtl/gpu): 16-bit instructions, 8-bit registers, blocks of four threads.
class Gpu {
  constructor(machine) {
    this.m = machine;
    this.prog = new Uint16Array(256);
    this.threads = 0; this.base = 0; this.done = false; this.error = false;
  }
  read(a) {
    if (a >>> 12 === 1) return this.prog[a >> 2 & 255];
    return a === 4 ? (this.error ? 2 : 0) | (this.done ? 1 : 0) : 0;
  }
  write(a, v) {
    if (a >>> 12 === 1) this.prog[a >> 2 & 255] = v;
    else if (a === 0) {
      if (v & 2) { this.done = false; this.error = false; }
      else if (v & 1) this.run();
    } else if (a === 8) this.threads = v & 255;
    else if (a === 12) this.base = v >>> 0;
  }
  run() {
    const ram = this.m.ram8;
    for (let block = 0; block * 4 < this.threads; block++) {
      const n = Math.min(4, this.threads - block * 4);
      const regs = [];
      for (let t = 0; t < n; t++) {
        const r = new Uint8Array(16);
        r[13] = block; r[14] = 4; r[15] = t;
        regs.push(r);
      }
      let pc = 0, nzp = 0;
      for (let steps = 0; steps < 100000; steps++) {
        const ins = this.prog[pc], op = ins >> 12, d = ins >> 8 & 15, s = ins >> 4 & 15, t = ins & 15;
        let next = (pc + 1) & 255, flags = nzp;
        if (op === 15) break;
        if (op === 1 && nzp & (ins >> 9 & 7)) next = ins & 255;
        for (let i = 0; i < n; i++) {
          const r = regs[i], x = r[s], y = r[t];
          let v;                                   // what goes into rd, if anything
          if (op === 2) { if (i === 0) flags = (x !== y ? 4 : 0) | (x === y ? 2 : 0); }
          else if (op === 3) v = x + y;
          else if (op === 4) v = x - y;
          else if (op === 5) v = x * y;
          else if (op === 6) v = y ? (x / y) | 0 : 255;
          else if (op === 9) v = ins & 255;
          else if (op === 7 || op === 8) {
            const off = this.base + x - RAM_BASE;
            if (off < 0 || off >= ram.length) { this.error = true; if (op === 7) v = 0; }
            else if (op === 7) v = ram[off];
            else { ram[off] = y; this.m.written(off, 1); }
          }
          if (v !== undefined && d < 13) r[d] = v;
        }
        nzp = flags; pc = next;
      }
    }
    this.done = true;
  }
}

// NPU and TPU: C = sum over tiles of A x B, all 8x8, INT8 in, INT32 out.
class Matrix {
  constructor(machine, tiled) {
    this.m = machine; this.tiled = tiled;
    this.a = 0; this.b = 0; this.c = 0; this.tiles = 1; this.done = false; this.error = false;
  }
  read(a) {
    switch (a) {
      case 4: return (this.error ? 2 : 0) | (this.done ? 1 : 0);
      case 8: return this.a;
      case 12: return this.b;
      case 16: return this.c;
      case 20: return this.tiled ? this.tiles : 0;
      default: return 0;
    }
  }
  write(a, v) {
    if (a === 0 && v & 1) this.run();
    else if (a === 8) this.a = v >>> 0;
    else if (a === 12) this.b = v >>> 0;
    else if (a === 16) this.c = v >>> 0;
    else if (a === 20 && this.tiled) this.tiles = (v & 255) || 1;
  }
  run() {
    const len = this.m.ram8.length, tiles = this.tiled ? this.tiles : 1;
    const a = this.a - RAM_BASE, b = this.b - RAM_BASE, c = this.c - RAM_BASE;
    this.done = true;
    this.error = a < 0 || b < 0 || c < 0 || a + 64 * tiles > len || b + 64 * tiles > len || c + 256 > len;
    if (this.error) return;
    const s8 = new Int8Array(this.m.ram8.buffer), out = new Int32Array(64);
    for (let t = 0; t < tiles; t++)
      for (let r = 0; r < 8; r++)
        for (let k = 0; k < 8; k++) {
          const x = s8[a + 64 * t + 8 * r + k];
          for (let col = 0; col < 8; col++) out[8 * r + col] += x * s8[b + 64 * t + 8 * k + col];
        }
    for (let i = 0; i < 64; i++) this.m.ram32[(c >> 2) + i] = out[i];
    this.m.written(c, 256);
  }
}

// The quantum-like unit (hw/rtl/quantum): four cores, each keeping the state of
// four qubits in the same 14-bit fixed point as the chip, so results match bit
// for bit. Gates and measurements finish at once here.
const Q_ONE = 16384, Q_R2 = 11585;
const Q_GATES = [                                     // rows first, [re, im]
  [[0, 0], [Q_ONE, 0], [Q_ONE, 0], [0, 0]],                             // X
  [[0, 0], [0, -Q_ONE], [0, Q_ONE], [0, 0]],                            // Y
  [[Q_ONE, 0], [0, 0], [0, 0], [-Q_ONE, 0]],                            // Z
  [[Q_R2, 0], [Q_R2, 0], [Q_R2, 0], [-Q_R2, 0]],                        // H
  [[Q_ONE, 0], [0, 0], [0, 0], [0, Q_ONE]],                             // S
  [[Q_ONE, 0], [0, 0], [0, 0], [0, -Q_ONE]],                            // S-dagger
  [[Q_ONE, 0], [0, 0], [0, 0], [Q_R2, Q_R2]],                           // T
  [[Q_ONE, 0], [0, 0], [0, 0], [Q_R2, -Q_R2]],                          // T-dagger
];
const qRound = (v) => Math.max(-32768, Math.min(32767, Math.floor((v + 8192) / 16384)));

class QCore {
  constructor(seed) {
    this.re = new Int16Array(16); this.im = new Int16Array(16);
    this.user = new Int32Array(4);
    this.random = seed; this.result = 0;
    this.reset();
  }
  reset() { this.re.fill(0); this.im.fill(0); this.re[0] = Q_ONE; this.result = 0; }
  gate(v) {
    const op = v & 15, target = v >> 8 & 3, control = v >> 12 & 3, controlled = v >> 14 & 1;
    const m = op === 8 ? Array.from(this.user, (w) => [w << 16 >> 16, w >> 16]) : Q_GATES[op];
    if (!m) return;
    const re = this.re, im = this.im, t = 1 << target;
    for (let i0 = 0; i0 < 16; i0++) {
      if (i0 & t || (controlled && !(i0 >> control & 1))) continue;
      const i1 = i0 | t, ar = re[i0], ai = im[i0], br = re[i1], bi = im[i1];
      re[i0] = qRound(m[0][0] * ar - m[0][1] * ai + m[1][0] * br - m[1][1] * bi);
      im[i0] = qRound(m[0][0] * ai + m[0][1] * ar + m[1][0] * bi + m[1][1] * br);
      re[i1] = qRound(m[2][0] * ar - m[2][1] * ai + m[3][0] * br - m[3][1] * bi);
      im[i1] = qRound(m[2][0] * ai + m[2][1] * ar + m[3][0] * bi + m[3][1] * br);
    }
  }
  measure() {
    const p = (i) => Math.floor((this.re[i] * this.re[i] + this.im[i] * this.im[i]) / 16);
    let total = 0;
    for (let i = 0; i < 16; i++) total += p(i);
    let mask = total ? total - 1 : 0;
    for (let s = 1; s <= 16; s *= 2) mask |= mask >>> s;
    let draw;
    do {
      let r = this.random;
      r = (r ^ (r << 13)) >>> 0; r = (r ^ (r >>> 17)) >>> 0; r = (r ^ (r << 5)) >>> 0;
      this.random = r;
      draw = (r & mask) >>> 0;
    } while (total && draw >= total);
    let found = 0;
    if (total) for (let sum = p(0); draw >= sum; sum += p(found)) found++;
    this.re.fill(0); this.im.fill(0); this.re[found] = Q_ONE;
    this.result = found;
  }
  read(a) {
    if ((a & 0xC0) === 0x40) { const i = a >> 2 & 15; return ((this.im[i] << 16) | (this.re[i] & 0xFFFF)) >>> 0; }
    if (a === 0x10) return this.random >>> 0;
    if (a === 0x14) return this.result;
    if ((a & 0xF0) === 0x20) return this.user[a >> 2 & 3] >>> 0;
    return 0;                                        // STATUS: never busy
  }
  write(a, v) {
    if (a === 0x00) { if (v & 1) this.reset(); }
    else if (a === 0x04) this.gate(v);
    else if (a === 0x0C) this.measure();
    else if (a === 0x10) this.random = v >>> 0 || 1;
    else if ((a & 0xF3) === 0x20) this.user[a >> 2 & 3] = v;
  }
}

class Qpu {
  constructor() { this.cores = [1, 2, 3, 4].map((seed) => new QCore(seed)); }
  read(a) { return a < 0x400 ? this.cores[a >> 8].read(a & 0xFF) : 0; }
  write(a, v) { if (a < 0x400) this.cores[a >> 8].write(a & 0xFF, v); }
  // For saved states.
  get state() { return this.cores.map((c) => [Array.from(c.re), Array.from(c.im), Array.from(c.user), c.random, c.result]); }
  set state(saved) {
    saved.forEach(([re, im, user, random, result], n) => {
      const c = this.cores[n];
      c.re.set(re); c.im.set(im); c.user.set(user); c.random = random; c.result = result;
    });
  }
}

// A writable disk held in memory: an optional image underneath, which is never
// changed, and the parts that have been written on top of it.
const CHUNK = 65536;
class OverlayDisk {
  constructor(size, base = null) {
    this.size = size;
    this.base = base;                      // {size, read(offset, length)}
    this.chunks = new Map();               // chunk number -> Uint8Array
  }
  // What a chunk holds before anything is written to it.
  original(n) {
    const out = new Uint8Array(CHUNK), at = n * CHUNK;
    if (this.base && at < this.base.size) out.set(this.base.read(at, Math.min(CHUNK, this.base.size - at)));
    return out;
  }
  read(offset, length) {
    const out = new Uint8Array(length);
    for (let done = 0; done < length;) {
      const at = offset + done, n = Math.floor(at / CHUNK), from = at - n * CHUNK;
      const step = Math.min(CHUNK - from, length - done);
      let chunk = this.chunks.get(n);
      if (!chunk && this.base && n * CHUNK < this.base.size) chunk = this.original(n);
      if (chunk) out.set(chunk.subarray(from, from + step), done);
      done += step;
    }
    return out;
  }
  write(offset, bytes) {
    for (let done = 0; done < bytes.length;) {
      const at = offset + done, n = Math.floor(at / CHUNK), from = at - n * CHUNK;
      const step = Math.min(CHUNK - from, bytes.length - done);
      let chunk = this.chunks.get(n);
      if (!chunk) this.chunks.set(n, chunk = this.original(n));
      chunk.set(bytes.subarray(done, done + step), from);
      done += step;
    }
  }
}

// virtio block device (virtio-mmio version 2), simulator only. The disk is
// writable if it has a write method, like a hard disk; else read-only, like a CD.
class VirtioDisk {
  constructor(machine, disk) {
    this.m = machine; this.disk = disk;    // {size, read(offset, length), write?}
    this.reset();
  }
  get writable() { return !!(this.disk && this.disk.write); }
  reset() {
    this.sel = 0; this.status = 0; this.isr = 0; this.num = 0; this.ready = 0;
    this.desc = 0; this.avail = 0; this.used = 0; this.last = 0;
  }
  read(a) {
    switch (a) {
      case 0x000: return 0x74726976;
      case 0x004: return 2;
      case 0x008: return this.disk ? 2 : 0;
      case 0x00C: return 0x554D4551;
      case 0x010: return this.sel === 0 ? 1 << (this.writable ? 9 /* flush */ : 5 /* read-only */)
        : this.sel === 1 ? 1 /* v1 */ : 0;
      case 0x034: return 128;
      case 0x044: return this.ready;
      case 0x060: return this.isr;
      case 0x070: return this.status;
      case 0x100: return (this.disk ? Math.floor(this.disk.size / 512) : 0) % TWO32 | 0;
      case 0x104: return this.disk ? Math.floor(this.disk.size / 512 / TWO32) : 0;
      default: return 0;
    }
  }
  write(a, v) {
    switch (a) {
      case 0x014: this.sel = v; break;
      case 0x038: this.num = v; break;
      case 0x044: this.ready = v & 1; break;
      case 0x050: this.service(); break;
      case 0x064: this.isr &= ~v; this.m.updateLines(); break;
      case 0x070: if (v === 0) this.reset(); else this.status = v; break;
      case 0x080: this.desc = v >>> 0; break;
      case 0x090: this.avail = v >>> 0; break;
      case 0x0A0: this.used = v >>> 0; break;
    }
  }
  service() {
    const m = this.m, off = (p) => p - RAM_BASE;
    if (!this.ready || !this.num || !this.disk) return;
    const u16 = m.ram16, u32 = m.ram32;
    const avail = off(this.avail) >> 1, end = u16[avail + 1];
    while (this.last !== end) {
      const head = u16[avail + 2 + (this.last % this.num)];
      this.last = (this.last + 1) & 0xFFFF;
      const chain = [];
      for (let i = head, n = 0; n < this.num; n++) {
        const d = (off(this.desc) >> 2) + 4 * i;
        chain.push({ addr: off(u32[d] >>> 0), len: u32[d + 2] >>> 0 });
        const flags = u32[d + 3] & 0xFFFF;
        if (!(flags & 1)) break;
        i = u32[d + 3] >>> 16;
      }
      const hdr = chain[0], type = u32[hdr.addr >> 2];
      let pos = ((u32[(hdr.addr >> 2) + 2] >>> 0) + (u32[(hdr.addr >> 2) + 3] >>> 0) * TWO32) * 512;
      const data = chain.slice(1, -1), status = chain[chain.length - 1];
      const finish = (code, written) => {
        m.ram8[status.addr] = code;
        m.written(status.addr, 1);
        const used = off(this.used), at = u16[(used >> 1) + 1];
        const e = (used >> 2) + 1 + 2 * (at % this.num);
        u32[e] = head; u32[e + 1] = written + 1;
        u16[(used >> 1) + 1] = at + 1;
        m.written(used, 4 + 8 * this.num);
        this.isr |= 1;
        m.updateLines();
      };
      const total = data.reduce((s, d) => s + d.len, 0);
      if (this.writable && type === 4) { finish(0, 0); continue; }          // flush
      if (this.writable && type === 1) {                                    // write
        if (pos + total > this.disk.size) { finish(1, 0); continue; }
        for (const d of data) { this.disk.write(pos, m.ram8.subarray(d.addr, d.addr + d.len)); pos += d.len; }
        finish(0, 0);
        continue;
      }
      if (type !== 0) { finish(type === 8 ? 2 : 1, 0); continue; }
      const copy = (bytes) => {
        let p = 0;
        for (const d of data) {
          m.ram8.set(bytes.subarray(p, Math.min(p + d.len, bytes.length)), d.addr);
          m.written(d.addr, d.len);
          p += d.len;
        }
        finish(0, total);
      };
      const result = this.disk.read(pos, total);
      if (result && typeof result.then === 'function') result.then(copy, () => finish(1, 0));
      else copy(result);
    }
  }
}

// virtio input device (keyboard or absolute pointer), simulator only.
const EV_SYN = 0, EV_KEY = 1, EV_REL = 2, EV_ABS = 3, ABS_MAX = 32767;
class VirtioInput {
  constructor(machine, pointer) {
    this.m = machine; this.pointer = pointer;
    this.select = 0; this.subsel = 0;
    this.reset();
  }
  reset() {
    this.sel = 0; this.status = 0; this.isr = 0; this.qsel = 0;
    this.queues = [0, 1].map(() => ({ num: 0, ready: 0, desc: 0, avail: 0, used: 0, last: 0 }));
    this.backlog = [];
  }
  config() {                               // bytes of the selected item
    const bitmap = (codes) => {
      const b = new Uint8Array(codes.length ? (Math.max(...codes) >> 3) + 1 : 0);
      for (const c of codes) b[c >> 3] |= 1 << (c & 7);
      return b;
    };
    if (this.select === 1)                 // name
      return Uint8Array.from(`Wattstone ${this.pointer ? 'pointer' : 'keyboard'}`, (c) => c.charCodeAt(0));
    if (this.select === 3)                 // bus, vendor, product, version
      return Uint8Array.from([6, 0, 0xF4, 0x1A, this.pointer ? 2 : 1, 0, 1, 0]);
    if (this.select === 0x11) {            // which events
      if (this.subsel === EV_KEY)
        return bitmap(this.pointer ? [0x110, 0x111, 0x112] : Array.from({ length: 127 }, (_, i) => i + 1));
      if (this.subsel === EV_REL && this.pointer) return bitmap([8]);        // wheel
      if (this.subsel === EV_ABS && this.pointer) return bitmap([0, 1]);     // x, y
    }
    if (this.select === 0x12 && this.pointer && this.subsel < 2) {           // axis range
      const b = new Uint8Array(20);
      new DataView(b.buffer).setUint32(4, ABS_MAX, true);
      return b;
    }
    return new Uint8Array(0);
  }
  read(a, size) {
    if (a >= 0x100) {
      const item = this.config();
      let v = 0;
      for (let i = 0; i < size; i++) {
        const at = a - 0x100 + i;
        const byte = at === 0 ? this.select : at === 1 ? this.subsel : at === 2 ? item.length
          : at >= 8 ? item[at - 8] || 0 : 0;
        v |= byte << (8 * i);
      }
      return v;
    }
    const q = this.queues[this.qsel];
    switch (a) {
      case 0x000: return 0x74726976;
      case 0x004: return 2;
      case 0x008: return 18;
      case 0x00C: return 0x554D4551;
      case 0x010: return this.sel === 1 ? 1 /* version 1 */ : 0;
      case 0x034: return q ? 64 : 0;
      case 0x044: return q ? q.ready : 0;
      case 0x060: return this.isr;
      case 0x070: return this.status;
      default: return 0;
    }
  }
  write(a, v) {
    if (a === 0x100) { this.select = v & 255; return; }
    if (a === 0x101) { this.subsel = v & 255; return; }
    const q = this.queues[this.qsel];
    switch (a) {
      case 0x014: this.sel = v; break;
      case 0x030: this.qsel = v; break;
      case 0x038: if (q) q.num = v; break;
      case 0x044: if (q) q.ready = v & 1; break;
      case 0x050: if (v === 1) this.drainStatus(); else this.deliver(); break;
      case 0x064: this.isr &= ~v; break;
      case 0x070: if (v === 0) this.reset(); else this.status = v; break;
      case 0x080: if (q) q.desc = v >>> 0; break;
      case 0x090: if (q) q.avail = v >>> 0; break;
      case 0x0A0: if (q) q.used = v >>> 0; break;
    }
  }
  // Hand one available buffer to `fill`; false if the driver has none ready.
  take(q, fill) {
    const m = this.m, u16 = m.ram16, u32 = m.ram32;
    if (!q.ready || !q.num) return false;
    const avail = (q.avail - RAM_BASE) >> 1;
    if (q.last === u16[avail + 1]) return false;
    const head = u16[avail + 2 + (q.last % q.num)];
    q.last = (q.last + 1) & 0xFFFF;
    const d = ((q.desc - RAM_BASE) >> 2) + 4 * head;
    const buffer = (u32[d] >>> 0) - RAM_BASE;
    const written = fill(buffer);
    m.written(buffer, written);
    const used = q.used - RAM_BASE, at = u16[(used >> 1) + 1];
    const e = (used >> 2) + 1 + 2 * (at % q.num);
    u32[e] = head; u32[e + 1] = written;
    u16[(used >> 1) + 1] = at + 1;
    m.written(used, 4 + 8 * q.num);
    this.isr |= 1;
    return true;
  }
  drainStatus() { while (this.take(this.queues[1], () => 0)); }
  deliver() {
    while (this.backlog.length && this.take(this.queues[0], (at) => {
      const [type, code, value] = this.backlog[0];
      this.m.ram16[at >> 1] = type; this.m.ram16[(at >> 1) + 1] = code; this.m.ram32[(at >> 2) + 1] = value;
      return 8;
    })) this.backlog.shift();
  }
  // events: [type, code, value] triples, completed with a sync event.
  send(events) {
    if (this.backlog.length > 2000) return;
    this.backlog.push(...events, [EV_SYN, 0, 0]);
    this.deliver();
  }
}

// ------------------------------------------------------------------- machine
class Machine {
  constructor(options = {}) {
    const size = options.ramSize || 128 * 1024 * 1024;
    const buffer = new ArrayBuffer(size);
    this.ram8 = new Uint8Array(buffer);
    this.ram16 = new Uint16Array(buffer);
    this.ram32 = new Int32Array(buffer);
    // Timer ticks per instruction once paging is on (an operating system is
    // running). Below 1, the guest sees a faster processor, so the time limits
    // that distributions put on starting services are not hit just because
    // this model is slow. Firmware and boot menus keep the ordinary rate.
    this.pagedTick = options.pagedTick || 1;
    this.tick = 1;
    this.onExit = options.onExit || (() => {});
    this.onTestInput = options.onTestInput || (() => {});

    this.plic = new Plic();
    this.uart = new Uart(options.output || (() => {}));
    this.gpu = new Gpu(this);
    this.npu = new Matrix(this, false);
    this.tpu = new Matrix(this, true);
    this.qpu = new Qpu();
    this.disk = new VirtioDisk(this, options.disk || null);     // the CD
    this.hdd = new VirtioDisk(this, options.hdd || null);
    this.keyboard = new VirtioInput(this, false);
    this.pointer = new VirtioInput(this, true);
    this.framebuffer = null;               // {address, width, height}, XRGB8888

    this.x = new Int32Array(64);           // register i: low word 2i, high 2i+1
    this.fpu = options.fpu !== false;
    this.f = new BigUint64Array(32);
    this.fw = new Int32Array(this.f.buffer);   // the same registers as words
    this.decompressed = new Int32Array(65536);
    this.expanded = new Uint8Array(65536);
    this.expand = (half) => {
      if (!this.expanded[half]) { this.decompressed[half] = expand(half); this.expanded[half] = 1; }
      return this.decompressed[half];
    };

    // Translated code (jit.js), per physical page. codeFlags marks the pages
    // that have any, so that a write to one can throw it away.
    this.jit = options.jit !== false && Jit.available;
    this.hot = options.hot || HOT;          // runs before a block is translated
    const pages = Math.ceil(size / 4096);
    this.codeFlags = new Uint8Array(pages);
    this.codeLow = new Uint16Array(pages);      // the bytes of the page that
    this.codeHigh = new Uint16Array(pages);     // translated code came from
    this.rewrites = new Uint16Array(pages);
    this.rewrittenAt = new Float64Array(pages);   // instret at the last one
    this.blockPages = new Array(pages);
    this.blockCount = 0;
    this.translations = 0; this.discards = 0;   // for measurements
    this.jitDone = 0;

    // One TLB per context (user, supervisor, machine) and access type.
    this.tlbs = [0, 1, 2].map(() => [0, 1, 2].map(() => ({
      tag: new Int32Array(TLB_SIZE), hi: new Int32Array(TLB_SIZE), page: new Int32Array(TLB_SIZE),
    })));
    this.reset();
  }

  reset() {
    this.tick = 1;
    this.x.fill(0); this.f.fill(0n); this.fcsr = 0;
    this.pcLo = RAM_BASE | 0; this.pcHi = 0;
    this.priv = 3;
    this.mstatus = 0;                      // writable bits only
    this.mie = 0; this.mipSoft = 0; this.mideleg = 0; this.medeleg = 0;
    this.csr = {};                         // 64-bit CSRs as [lo, hi]
    for (const n of ['mtvec', 'mscratch', 'mepc', 'mcause', 'mtval',
                     'stvec', 'sscratch', 'sepc', 'scause', 'stval', 'satp']) this.csr[n] = [0, 0];
    this.mcounteren = 0; this.scounteren = 0;
    this.msip = 0; this.mtime = 0;
    this.mtimecmp = [-1, -1];
    this.instret = 0;
    this.resValid = false; this.resLo = 0; this.resHi = 0;
    this.stop = 0; this.waiting = false; this.halted = false;
    this.flushCode();
    this.flushTlb();
    this.updateContext();
  }

  // -------------------------------------------------------- loading
  load(bytes, address) {
    this.ram8.set(bytes, address - RAM_BASE);
    this.written(address - RAM_BASE, bytes.length);
  }

  // ---------------------------------------------------- translated code
  flushCode() {
    this.codeFlags.fill(0); this.rewrites.fill(0); this.blockPages.fill(undefined);
    this.blockCount = 0;
  }
  // RAM was written: throw away the translations of any code that changed.
  written(offset, length) {
    if (length <= 0) return;
    for (let page = offset >>> 12, end = (offset + length - 1) >>> 12; page <= end; page++) {
      const base = page * 4096;
      if (!this.codeFlags[page] || offset >= base + this.codeHigh[page] || offset + length <= base + this.codeLow[page])
        continue;
      this.codeFlags[page] = 0;
      this.blockPages[page] = undefined;
      this.discards++;
      // A page that was last rewritten long ago has probably been reused, and
      // is not one that keeps changing.
      if (this.instret - this.rewrittenAt[page] > 2e6) this.rewrites[page] = 0;
      this.rewrittenAt[page] = this.instret;
      if (this.rewrites[page] < 0xFFFF) this.rewrites[page]++;
      this.stop = 1;               // the block being run may be the one written
    }
  }
  // The block starting at this RAM offset, once it has run often enough.
  blockAt(offset) {
    const page = offset >>> 12, start = offset & 0xFFF, index = start >> 1;
    let table = this.blockPages[page];
    if (table === undefined) table = this.blockPages[page] = new Array(2048);
    let entry = table[index];
    if (typeof entry === 'function') return entry;
    // A number counts visits; it starts below zero where nothing could be
    // translated, to try again much later.
    entry = (entry || 0) + 1;
    if (entry < (this.rewrites[page] > 8 ? HOT_AFTER_REWRITES : this.hot)) { table[index] = entry; return null; }
    if (this.blockCount >= MAX_BLOCKS) { this.flushCode(); return null; }
    const block = Jit.compile(this.ram16, offset, this.expand);
    if (!block) { table[index] = -100000; return null; }
    table[index] = block;
    this.blockCount++;
    this.translations++;
    if (!this.codeFlags[page]) { this.codeFlags[page] = 1; this.codeLow[page] = start; this.codeHigh[page] = start + block.bytes; }
    else {
      this.codeLow[page] = Math.min(this.codeLow[page], start);
      this.codeHigh[page] = Math.max(this.codeHigh[page], start + block.bytes);
    }
    return block;
  }
  wide(f3, aLo, aHi, bLo, bHi) { return wide(f3, aLo, aHi, bLo, bHi); }
  misaligned(cause, lo, hi) { throw new Trap(cause, lo, hi); }
  setRegister(i, value) {
    this.x[2 * i] = value % TWO32 | 0;
    this.x[2 * i + 1] = Math.floor(value / TWO32) | 0;
  }

  // -------------------------------------------------------- translation
  flushTlb() {
    for (const ctx of this.tlbs) for (const t of ctx) t.tag.fill(-1);
    this.codeTag = -1;
  }
  updateContext() {
    const ctx = (p) => (p === 3 ? 2 : p);
    const mprv = this.mstatus >>> 17 & 1;
    const dataPriv = mprv && this.priv === 3 ? this.mstatus >>> 11 & 3 : this.priv;
    this.dataPriv = dataPriv;
    this.dr = this.tlbs[ctx(dataPriv)][READ];
    this.dw = this.tlbs[ctx(dataPriv)][WRITE];
    this.codeTag = -1;
  }

  // Virtual to physical address (a number), or throw the fault.
  translate(lo, hi, type) {
    const priv = type === EXEC ? this.priv : this.dataPriv;
    const satp = this.csr.satp;
    if (priv === 3 || (satp[1] >>> 28) !== 8) return (hi >>> 0) * TWO32 + (lo >>> 0);
    const fault = () => new Trap(type === EXEC ? 12 : type === READ ? 13 : 15, lo, hi);
    const top = hi >> 6;                   // bits 63..38 must all be equal
    if (top !== 0 && top !== -1) throw fault();
    let table = ((satp[0] >>> 0) + (satp[1] & 0xFFF) * TWO32) * 4096;
    const vpn = [lo >>> 12 & 511, lo >>> 21 & 511, (lo >>> 30 | hi << 2) & 511];
    for (let level = 2; level >= 0; level--) {
      const off = table + vpn[level] * 8 - RAM_BASE;
      if (off < 0 || off >= this.ram8.length) throw fault();
      const pte = this.ram32[off >> 2], pteHi = this.ram32[(off >> 2) + 1];
      if (!(pte & 1) || (!(pte & 2) && pte & 4) || pteHi >>> 22) throw fault();
      const ppn = (pte >>> 10) + (pteHi & 0x3FFFFF) * 4194304;
      if (!(pte & 0xA)) {                  // pointer to the next level
        if (level === 0 || pte & 0xD0) throw fault();
        table = ppn * 4096;
        continue;
      }
      const span = level === 2 ? 0x40000 : level === 1 ? 0x200 : 1;
      if (ppn % span) throw fault();
      const user = pte & 16, sum = this.mstatus >>> 18 & 1, mxr = this.mstatus >>> 19 & 1;
      if (priv === 0 ? !user : user && (!sum || type === EXEC)) throw fault();
      if (!(pte & 64)) throw fault();      // accessed
      if (type === EXEC && !(pte & 8)) throw fault();
      if (type === WRITE && !(pte & 4 && pte & 128)) throw fault();
      if (type === READ && !(pte & 2 || (mxr && pte & 8))) throw fault();
      return (ppn - (ppn % span)) * 4096 + (lo >>> 0) % (span * 4096);
    }
    throw fault();
  }

  // Fill one TLB slot; returns the RAM offset, or -1 - physical for devices.
  lookup(tlb, lo, hi, type) {
    const pa = this.translate(lo, hi, type);
    const off = pa - RAM_BASE;
    if (off < 0 || off >= this.ram8.length) return -1 - pa;
    const i = lo >>> 12 & TLB_MASK;
    tlb.tag[i] = lo >>> 12; tlb.hi[i] = hi; tlb.page[i] = off - (lo & 0xFFF);
    return off;
  }

  // -------------------------------------------------------- memory access
  // size is 1, 2 or 4 bytes; 8-byte accesses are two of 4.
  loadValue(lo, hi, size) {
    if (lo & (size - 1)) throw new Trap(4, lo, hi);
    const t = this.dr, i = lo >>> 12 & TLB_MASK;
    let off;
    if (t.tag[i] === lo >>> 12 && t.hi[i] === hi) off = t.page[i] | (lo & 0xFFF);
    else off = this.lookup(t, lo, hi, READ);
    if (off < 0) return this.ioRead(-1 - off, size);
    return size === 4 ? this.ram32[off >> 2] : size === 2 ? this.ram16[off >> 1] : this.ram8[off];
  }
  storeValue(lo, hi, size, v) {
    if (lo & (size - 1)) throw new Trap(6, lo, hi);
    const t = this.dw, i = lo >>> 12 & TLB_MASK;
    let off;
    if (t.tag[i] === lo >>> 12 && t.hi[i] === hi) off = t.page[i] | (lo & 0xFFF);
    else off = this.lookup(t, lo, hi, WRITE);
    if (off < 0) this.ioWrite(-1 - off, size, v);
    else if (size === 4) this.ram32[off >> 2] = v;
    else if (size === 2) this.ram16[off >> 1] = v;
    else this.ram8[off] = v;
    if (off >= 0 && this.codeFlags[off >>> 12]) this.written(off, size);
  }

  ioRead(pa, size) {
    let v = 0;
    if (pa >= 0x10000000 && pa < 0x10010000) v = this.uart.read(pa & 7);
    else if (pa >= 0x0C000000 && pa < 0x10000000) v = this.plic.read(pa - 0x0C000000);
    else if (pa >= 0x02000000 && pa < 0x02010000) {
      const a = pa & 0xFFFF;
      const word = a === 0 ? this.msip
        : (a & ~7) === 0x4000 ? this.mtimecmp[a >> 2 & 1]
        : (a & ~7) === 0xBFF8 ? (a & 4 ? Math.floor(this.mtime / TWO32) : this.mtime % TWO32) | 0 : 0;
      v = word >> (8 * (a & 3));
    } else if (pa >= 0x40001000 && pa < 0x40003000) {
      const dev = pa < 0x40002000 ? this.keyboard : this.pointer;
      v = dev.read(pa & 0xFFF, size);
    } else if (pa >= 0x30000000 && pa < 0x31000000) v = this.gpu.read(pa & 0xFFFF);
    else if (pa >= 0x50000000 && pa < 0x51000000) v = this.npu.read(pa & 0xFFFF);
    else if (pa >= 0x60000000 && pa < 0x61000000) v = this.tpu.read(pa & 0xFFFF);
    else if (pa >= 0x70000000 && pa < 0x71000000) v = this.qpu.read(pa & 0xFFFF);
    else if (pa >= 0x40000000 && pa < 0x40001000) {
      const a = pa & 0xFFF;
      v = a >= 0x100 ? this.disk.read(a & ~3) >> (8 * (a & 3)) : this.disk.read(a);
    } else if (pa >= 0x40003000 && pa < 0x40004000) {
      const a = pa & 0xFFF;
      v = a >= 0x100 ? this.hdd.read(a & ~3) >> (8 * (a & 3)) : this.hdd.read(a);
    }
    this.updateLines();
    return size === 1 ? v & 0xFF : size === 2 ? v & 0xFFFF : v | 0;
  }
  ioWrite(pa, size, v) {
    if (pa >= 0x10000000 && pa < 0x10010000) this.uart.write(pa & 7, v & 0xFF);
    else if (pa >= 0x0C000000 && pa < 0x10000000) this.plic.write(pa - 0x0C000000, v >>> 0);
    else if (pa >= 0x02000000 && pa < 0x02010000) {
      const a = pa & 0xFFFF;
      if (a === 0) this.msip = v & 1;
      else if ((a & ~7) === 0x4000) this.mtimecmp[a >> 2 & 1] = v | 0;
      else if ((a & ~7) === 0xBFF8) {
        const lo = a & 4 ? this.mtime % TWO32 : v >>> 0;
        const hi = a & 4 ? v >>> 0 : Math.floor(this.mtime / TWO32);
        this.mtime = hi * TWO32 + lo;
      }
    } else if (pa >= 0x30000000 && pa < 0x31000000) this.gpu.write(pa & 0xFFFF, v >>> 0);
    else if (pa >= 0x50000000 && pa < 0x51000000) this.npu.write(pa & 0xFFFF, v >>> 0);
    else if (pa >= 0x60000000 && pa < 0x61000000) this.tpu.write(pa & 0xFFFF, v >>> 0);
    else if (pa >= 0x70000000 && pa < 0x71000000) this.qpu.write(pa & 0xFFFF, v >>> 0);
    else if (pa >= 0x40000000 && pa < 0x40001000) this.disk.write(pa & 0xFFF, v >>> 0);
    else if (pa >= 0x40001000 && pa < 0x40003000)
      (pa < 0x40002000 ? this.keyboard : this.pointer).write(pa & 0xFFF, v >>> 0);
    else if (pa >= 0x40003000 && pa < 0x40004000) this.hdd.write(pa & 0xFFF, v >>> 0);
    else if (pa === 0x00100004) { this.halted = true; this.onExit(v | 0); }
    else if (pa === 0x00100008) this.onTestInput();
    this.updateLines();
  }

  // Bring the interrupt lines up to date and end the current batch so that a
  // newly pending interrupt is taken at once.
  updateLines() {
    const p = this.plic;
    p.set(1, this.gpu.done);
    p.set(2, this.npu.done);
    p.set(3, this.tpu.done);
    p.set(4, this.disk.isr !== 0);
    p.set(5, this.keyboard.isr !== 0);
    p.set(6, this.pointer.isr !== 0);
    p.set(7, this.hdd.isr !== 0);
    p.set(10, this.uart.irq());
    this.stop = 1;
  }

  input(bytes) { this.uart.push(bytes); this.waiting = false; this.updateLines(); }

  // Keyboard and pointer of the graphical screen. `code` is a Linux key code;
  // x and y run from 0 to 1 across the screen.
  key(code, down) { this.keyboard.send([[EV_KEY, code, down ? 1 : 0]]); this.wake(); }
  pointerMove(x, y) {
    const axis = (v) => Math.round(Math.min(1, Math.max(0, v)) * ABS_MAX);
    this.pointer.send([[EV_ABS, 0, axis(x)], [EV_ABS, 1, axis(y)]]); this.wake();
  }
  button(n, down) { this.pointer.send([[EV_KEY, 0x110 + n, down ? 1 : 0]]); this.wake(); }
  wheel(clicks) { this.pointer.send([[EV_REL, 8, clicks]]); this.wake(); }
  wake() { this.waiting = false; this.updateLines(); }

  // -------------------------------------------------------- CSRs
  get timerDue() {
    return (this.mtimecmp[1] >>> 0) * TWO32 + (this.mtimecmp[0] >>> 0);
  }
  mip() {
    let v = this.mipSoft;                                   // SSIP, STIP, SEIP
    if (this.msip) v |= 1 << 3;
    if (this.mtime >= this.timerDue) v |= 1 << 7;
    if (this.plic.irq(0)) v |= 1 << 11;
    if (this.plic.irq(1)) v |= 1 << 9;
    return v;
  }
  readCsr(n) {                             // -> [lo, hi] or null if absent
    const c = this.csr, m = this.mstatus;
    switch (n) {
      case 0x001: case 0x002: case 0x003:
        if (!(m & 0x6000)) return null;
        return [n === 1 ? this.fcsr & 31 : n === 2 ? this.fcsr >> 5 : this.fcsr, 0];
      case 0x100: return [m & 0x000C6122, 2 | ((m & 0x6000) === 0x6000 ? 0x80000000 : 0)];
      case 0x104: return [this.mie & this.mideleg, 0];
      case 0x105: return c.stvec;
      case 0x106: return [this.scounteren, 0];
      case 0x140: return c.sscratch;
      case 0x141: return c.sepc;
      case 0x142: return c.scause;
      case 0x143: return c.stval;
      case 0x144: return [this.mip() & this.mideleg, 0];
      case 0x180: return c.satp;
      case 0x300: return [m, 0xA | ((m & 0x6000) === 0x6000 ? 0x80000000 : 0)];
      case 0x301: return [0x00141105 | (this.fpu ? 0x28 : 0), 0x80000000 | 0];
      case 0x302: return [this.medeleg, 0];
      case 0x303: return [this.mideleg, 0];
      case 0x304: return [this.mie, 0];
      case 0x305: return c.mtvec;
      case 0x306: return [this.mcounteren, 0];
      case 0x340: return c.mscratch;
      case 0x341: return c.mepc;
      case 0x342: return c.mcause;
      case 0x343: return c.mtval;
      case 0x344: return [this.mip(), 0];
      case 0xB00: case 0xB02: case 0xC00: case 0xC02:
        return [this.instret % TWO32 | 0, Math.floor(this.instret / TWO32)];
      case 0xC01: return [this.mtime % TWO32 | 0, Math.floor(this.mtime / TWO32)];
      case 0xF11: case 0xF12: case 0xF13: case 0xF14: return [0, 0];
      default: return null;
    }
  }
  writeCsr(n, lo, hi) {
    const c = this.csr;
    const status = (mask) => {
      const old = this.mstatus;
      let v = (old & ~mask) | (lo & mask);
      if ((v >>> 11 & 3) === 2) v &= ~0x1800;
      this.mstatus = v;
      if ((old ^ v) & (1 << 19)) this.flushTlb();                       // MXR
      else if ((old ^ v) & (1 << 18)) {                                 // SUM
        this.tlbs[1][READ].tag.fill(-1); this.tlbs[1][WRITE].tag.fill(-1);
      }
      if ((old ^ v) & 0x21800) this.tlbs[2].forEach((t) => t.tag.fill(-1));
      this.updateContext();
    };
    const fs = this.fpu ? 0x6000 : 0;
    switch (n) {
      case 0x001: this.fcsr = (this.fcsr & ~31) | (lo & 31); this.mstatus |= 0x6000; break;
      case 0x002: this.fcsr = (this.fcsr & 31) | ((lo & 7) << 5); this.mstatus |= 0x6000; break;
      case 0x003: this.fcsr = lo & 255; this.mstatus |= 0x6000; break;
      case 0x100: status(0x000C0122 | fs); break;
      case 0x104: this.mie = (this.mie & ~this.mideleg) | (lo & this.mideleg); break;
      case 0x105: c.stvec = [lo & ~2, hi]; break;
      case 0x106: this.scounteren = lo & 7; break;
      case 0x140: c.sscratch = [lo, hi]; break;
      case 0x141: c.sepc = [lo & ~1, hi]; break;
      case 0x142: c.scause = [lo, hi]; break;
      case 0x143: c.stval = [lo, hi]; break;
      case 0x144: if (this.mideleg & 2) this.mipSoft = (this.mipSoft & ~2) | (lo & 2); break;
      case 0x180: {
        const mode = hi >>> 28;
        if (mode === 0 || mode === 8) {
          c.satp = [lo, hi & 0xF0000FFF]; this.flushTlb();
          this.tick = mode === 8 ? this.pagedTick : 1;
        }
        break;
      }
      case 0x300: status(0x007E19AA | fs); break;
      case 0x302: this.medeleg = lo & 0xB3FF; break;
      case 0x303: this.mideleg = lo & 0x222; break;
      case 0x304: this.mie = lo & 0xAAA; break;
      case 0x305: c.mtvec = [lo & ~2, hi]; break;
      case 0x306: this.mcounteren = lo & 7; break;
      case 0x340: c.mscratch = [lo, hi]; break;
      case 0x341: c.mepc = [lo & ~1, hi]; break;
      case 0x342: c.mcause = [lo, hi]; break;
      case 0x343: c.mtval = [lo, hi]; break;
      case 0x344: this.mipSoft = lo & 0x222; break;
      case 0xB02: this.instret = (hi >>> 0) * TWO32 + (lo >>> 0) - 1; break;
    }
    this.stop = 1;
  }

  // -------------------------------------------------------- traps
  trap(cause, interrupt, tvalLo, tvalHi) {
    const s = this.priv !== 3 && ((interrupt ? this.mideleg : this.medeleg) >>> cause & 1);
    const c = this.csr, m = this.mstatus;
    const tvec = s ? c.stvec : c.mtvec;
    const causeLo = cause, causeHi = interrupt ? 0x80000000 | 0 : 0;
    if (s) {
      c.sepc = [this.pcLo, this.pcHi];
      c.scause = [causeLo, causeHi];
      c.stval = [tvalLo, tvalHi];
      this.mstatus = (m & ~0x122) | ((m & 2) << 4) | (this.priv << 8 & 0x100);
      this.priv = 1;
    } else {
      c.mepc = [this.pcLo, this.pcHi];
      c.mcause = [causeLo, causeHi];
      c.mtval = [tvalLo, tvalHi];
      this.mstatus = (m & ~0x1888) | ((m & 8) << 4) | (this.priv << 11);
      this.priv = 3;
    }
    let target = tvec[0] & ~3;
    if (tvec[0] & 1 && interrupt) target = (target + 4 * cause) | 0;
    this.pcLo = target; this.pcHi = tvec[1];
    this.resValid = false;
    this.updateContext();
  }
  takeInterrupt() {
    const pending = this.mip() & this.mie;
    if (!pending) return;
    let take = this.priv !== 3 || this.mstatus & 8 ? pending & ~this.mideleg : 0;
    if (!take && (this.priv === 0 || (this.priv === 1 && this.mstatus & 2))) take = pending & this.mideleg;
    if (!take) return;
    for (const n of [11, 3, 7, 9, 1, 5])
      if (take >>> n & 1) { this.trap(n, true, 0, 0); return; }
  }

  // -------------------------------------------------------- execution
  // Run about `budget` instructions. Returns early in wfi with nothing to do.
  run(budget) {
    this.waiting = false;
    while (budget > 0 && !this.halted) {
      this.takeInterrupt();
      let n = Math.min(budget, 4096);
      const due = this.timerDue - this.mtime;
      if (due > 0 && due < n * this.tick) n = Math.ceil(due / this.tick);
      const done = this.execute(n);
      budget -= done || 1;
      if (this.waiting) {
        if (this.mip() & this.mie) this.waiting = false; else break;
      }
    }
  }
  // Let time pass while the processor sleeps (at most up to the next timer).
  sleep(ticks) {
    const due = this.timerDue - this.mtime;
    this.mtime += due > 0 ? Math.min(due, ticks) : ticks;
    if (this.mip() & this.mie) this.waiting = false;
  }

  execute(count) {
    const x = this.x, ram8 = this.ram8, ram16 = this.ram16;
    let done = 0, ins = 0, size = 4, raw = 0, entry = this.jit, inBlock = false;
    this.stop = 0;
    try {
      while (done < count) {
        const pcLo = this.pcLo, pcHi = this.pcHi;
        // Fetch, through a one-page cache of the current code page.
        if (pcLo >>> 12 !== this.codeTag || pcHi !== this.codeHi) {
          const off = this.translate(pcLo, pcHi, EXEC) - RAM_BASE;
          if (off < 0 || off >= ram8.length) throw new Trap(1, pcLo, pcHi);
          this.codeTag = pcLo >>> 12; this.codeHi = pcHi; this.codePage = off - (pcLo & 0xFFF);
        }
        const at = this.codePage + (pcLo & 0xFFF);
        if (entry) {
          const block = this.blockAt(at);
          if (block !== null && block.count <= count - done) {
            this.jitDone = 0; inBlock = true;
            const n = block(this, x, pcLo, pcHi, count - done);
            inBlock = false;
            done += n; this.instret += n; this.mtime += n * this.tick;
            if (this.stop) break;
            continue;
          }
          entry = false;
        }
        const half = ram16[at >> 1];
        if ((half & 3) === 3) {
          size = 4;
          if ((pcLo & 0xFFF) !== 0xFFE) ins = half | (ram16[(at >> 1) + 1] << 16);
          else {
            const next = (pcLo + 2) | 0, nextHi = next === 0 ? (pcHi + 1) | 0 : pcHi;
            const off = this.translate(next, nextHi, EXEC) - RAM_BASE;
            if (off < 0 || off >= ram8.length) throw new Trap(1, next, nextHi);
            ins = half | (ram16[off >> 1] << 16);
          }
        } else {
          size = 2; raw = half;
          if (!this.expanded[half]) { this.decompressed[half] = expand(half); this.expanded[half] = 1; }
          ins = this.decompressed[half];
        }

        const rd = ins >>> 7 & 31, f3 = ins >>> 12 & 7;
        const rs1 = ins >>> 15 & 31, rs2 = ins >>> 20 & 31, f7 = ins >>> 25;
        const aLo = x[2 * rs1], aHi = x[2 * rs1 + 1];
        let lo = 0, hi = 0, write = true;
        let nextLo = (pcLo + size) | 0;
        let nextHi = (nextLo >>> 0) < (pcLo >>> 0) ? (pcHi + 1) | 0 : pcHi;

        switch (ins & 0x7F) {
          case 0x37:                                            // lui
            lo = ins & 0xFFFFF000; hi = lo >> 31;
            break;
          case 0x17: {                                          // auipc
            const imm = ins & 0xFFFFF000;
            lo = (pcLo + imm) | 0;
            hi = (pcHi + (imm >> 31) + ((lo >>> 0) < (pcLo >>> 0) ? 1 : 0)) | 0;
            break;
          }
          case 0x6F: {                                          // jal
            const imm = ((ins >> 31) << 20) | (ins & 0xFF000) | ((ins >>> 9) & 0x800) | ((ins >>> 20) & 0x7FE);
            lo = nextLo; hi = nextHi;
            nextLo = (pcLo + imm) | 0;
            nextHi = (pcHi + (imm >> 31) + ((nextLo >>> 0) < (pcLo >>> 0) ? 1 : 0)) | 0;
            break;
          }
          case 0x67: {                                          // jalr
            if (f3 !== 0) throw this.illegal(ins, size, raw);
            const imm = ins >> 20;
            const t = (aLo + imm) | 0;
            lo = nextLo; hi = nextHi;
            nextHi = (aHi + (imm >> 31) + ((t >>> 0) < (aLo >>> 0) ? 1 : 0)) | 0;
            nextLo = t & ~1;
            break;
          }
          case 0x63: {                                          // branches
            const bLo = x[2 * rs2], bHi = x[2 * rs2 + 1];
            let taken;
            switch (f3) {
              case 0: taken = aLo === bLo && aHi === bHi; break;
              case 1: taken = aLo !== bLo || aHi !== bHi; break;
              case 4: taken = aHi < bHi || (aHi === bHi && (aLo >>> 0) < (bLo >>> 0)); break;
              case 5: taken = !(aHi < bHi || (aHi === bHi && (aLo >>> 0) < (bLo >>> 0))); break;
              case 6: taken = (aHi >>> 0) < (bHi >>> 0) || (aHi === bHi && (aLo >>> 0) < (bLo >>> 0)); break;
              case 7: taken = !((aHi >>> 0) < (bHi >>> 0) || (aHi === bHi && (aLo >>> 0) < (bLo >>> 0))); break;
              default: throw this.illegal(ins, size, raw);
            }
            write = false;
            if (taken) {
              const imm = ((ins >> 31) << 12) | ((ins << 4) & 0x800) | ((ins >>> 20) & 0x7E0) | ((ins >>> 7) & 0x1E);
              nextLo = (pcLo + imm) | 0;
              nextHi = (pcHi + (imm >> 31) + ((nextLo >>> 0) < (pcLo >>> 0) ? 1 : 0)) | 0;
            }
            break;
          }
          case 0x03: {                                          // loads
            const imm = ins >> 20;
            const va = (aLo + imm) | 0;
            const vh = (aHi + (imm >> 31) + ((va >>> 0) < (aLo >>> 0) ? 1 : 0)) | 0;
            switch (f3) {
              case 0: lo = this.loadValue(va, vh, 1) << 24 >> 24; hi = lo >> 31; break;
              case 1: lo = this.loadValue(va, vh, 2) << 16 >> 16; hi = lo >> 31; break;
              case 2: lo = this.loadValue(va, vh, 4); hi = lo >> 31; break;
              case 3:
                if (va & 7) throw new Trap(4, va, vh);
                lo = this.loadValue(va, vh, 4); hi = this.loadValue((va + 4) | 0, vh, 4);
                break;
              case 4: lo = this.loadValue(va, vh, 1); break;
              case 5: lo = this.loadValue(va, vh, 2); break;
              case 6: lo = this.loadValue(va, vh, 4); break;
              default: throw this.illegal(ins, size, raw);
            }
            break;
          }
          case 0x07: case 0x27: {                               // FP load, store
            if (!(this.mstatus & 0x6000) || (f3 !== 2 && f3 !== 3)) throw this.illegal(ins, size, raw);
            const store = (ins & 0x7F) === 0x27;
            const imm = store ? ((ins >> 25) << 5) | rd : ins >> 20;
            const va = (aLo + imm) | 0;
            const vh = (aHi + (imm >> 31) + ((va >>> 0) < (aLo >>> 0) ? 1 : 0)) | 0;
            if (va & (f3 === 3 ? 7 : 3)) throw new Trap(store ? 6 : 4, va, vh);
            write = false;
            if (store) {
              this.storeValue(va, vh, 4, this.fw[2 * rs2]);
              if (f3 === 3) this.storeValue((va + 4) | 0, vh, 4, this.fw[2 * rs2 + 1]);
            } else {
              const low = this.loadValue(va, vh, 4);
              const high = f3 === 3 ? this.loadValue((va + 4) | 0, vh, 4) : -1;  // NaN box
              this.fw[2 * rd] = low; this.fw[2 * rd + 1] = high;
              this.mstatus |= 0x6000;
            }
            break;
          }
          case 0x43: case 0x47: case 0x4B: case 0x4F: case 0x53: {
            if (!(this.mstatus & 0x6000)) throw this.illegal(ins, size, raw);
            const int = (BigInt(aHi >>> 0) << 32n) | BigInt(aLo >>> 0);
            const r = Fpu.operate(ins, this.f, int, this.fcsr >> 5);
            if (!r) throw this.illegal(ins, size, raw);
            this.fcsr |= r.flags;
            if (r.toInt) {
              lo = Number(r.value & 0xFFFFFFFFn) | 0; hi = Number(r.value >> 32n) | 0;
              if (r.flags) this.mstatus |= 0x6000;
            } else {
              write = false;
              this.f[rd] = r.value;
              this.mstatus |= 0x6000;
            }
            break;
          }
          case 0x23: {                                          // stores
            const imm = ((ins >> 25) << 5) | rd;
            const va = (aLo + imm) | 0;
            const vh = (aHi + (imm >> 31) + ((va >>> 0) < (aLo >>> 0) ? 1 : 0)) | 0;
            const v = x[2 * rs2];
            write = false;
            if (f3 === 3) {
              if (va & 7) throw new Trap(6, va, vh);
              this.storeValue(va, vh, 4, v);
              this.storeValue((va + 4) | 0, vh, 4, x[2 * rs2 + 1]);
            } else if (f3 < 3) this.storeValue(va, vh, 1 << f3, v);
            else throw this.illegal(ins, size, raw);
            break;
          }
          case 0x13: {                                          // op-imm
            const imm = ins >> 20;
            switch (f3) {
              case 0:
                lo = (aLo + imm) | 0;
                hi = (aHi + (imm >> 31) + ((lo >>> 0) < (aLo >>> 0) ? 1 : 0)) | 0;
                break;
              case 1: {
                if (ins >>> 26) throw this.illegal(ins, size, raw);
                const s = imm & 63;
                if (s === 0) { lo = aLo; hi = aHi; }
                else if (s < 32) { lo = aLo << s; hi = (aHi << s) | (aLo >>> (32 - s)); }
                else { hi = aLo << (s - 32); }
                break;
              }
              case 2: lo = aHi < (imm >> 31) || (aHi === (imm >> 31) && (aLo >>> 0) < (imm >>> 0)) ? 1 : 0; break;
              case 3: lo = (aHi >>> 0) < ((imm >> 31) >>> 0) || (aHi === (imm >> 31) && (aLo >>> 0) < (imm >>> 0)) ? 1 : 0; break;
              case 4: lo = aLo ^ imm; hi = aHi ^ (imm >> 31); break;
              case 5: {
                const kind = ins >>> 26, s = imm & 63;
                if (kind !== 0 && kind !== 16) throw this.illegal(ins, size, raw);
                const fill = kind ? aHi >> 31 : 0;
                if (s === 0) { lo = aLo; hi = aHi; }
                else if (s < 32) { lo = (aLo >>> s) | (aHi << (32 - s)); hi = kind ? aHi >> s : aHi >>> s; }
                else { lo = kind ? aHi >> (s - 32) : aHi >>> (s - 32); hi = fill; }
                break;
              }
              case 6: lo = aLo | imm; hi = aHi | (imm >> 31); break;
              default: lo = aLo & imm; hi = aHi & (imm >> 31);
            }
            break;
          }
          case 0x1B: {                                          // op-imm-32
            if (f3 === 0) lo = (aLo + (ins >> 20)) | 0;
            else if (f3 === 1 && f7 === 0) lo = aLo << rs2;
            else if (f3 === 5 && f7 === 0) lo = (aLo >>> rs2) | 0;
            else if (f3 === 5 && f7 === 32) lo = aLo >> rs2;
            else throw this.illegal(ins, size, raw);
            hi = lo >> 31;
            break;
          }
          case 0x33: {                                          // op
            const bLo = x[2 * rs2], bHi = x[2 * rs2 + 1];
            if (f7 === 1) {
              if (f3 === 0) {                                   // mul
                const a0 = aLo & 0xFFFF, a1 = aLo >>> 16, b0 = bLo & 0xFFFF, b1 = bLo >>> 16;
                const p00 = a0 * b0, p01 = a0 * b1, p10 = a1 * b0;
                const mid = (p00 >>> 16) + (p01 & 0xFFFF) + (p10 & 0xFFFF);
                lo = ((mid << 16) | (p00 & 0xFFFF)) | 0;
                const carry = a1 * b1 + (p01 >>> 16) + (p10 >>> 16) + (mid >>> 16);
                hi = (carry + Math.imul(aLo, bHi) + Math.imul(aHi, bLo)) | 0;
              } else {
                [lo, hi] = wide(f3, aLo, aHi, bLo, bHi);
              }
              break;
            }
            if (f7 === 0) {
              switch (f3) {
                case 0:
                  lo = (aLo + bLo) | 0;
                  hi = (aHi + bHi + ((lo >>> 0) < (aLo >>> 0) ? 1 : 0)) | 0;
                  break;
                case 1: {
                  const s = bLo & 63;
                  if (s === 0) { lo = aLo; hi = aHi; }
                  else if (s < 32) { lo = aLo << s; hi = (aHi << s) | (aLo >>> (32 - s)); }
                  else { hi = aLo << (s - 32); }
                  break;
                }
                case 2: lo = aHi < bHi || (aHi === bHi && (aLo >>> 0) < (bLo >>> 0)) ? 1 : 0; break;
                case 3: lo = (aHi >>> 0) < (bHi >>> 0) || (aHi === bHi && (aLo >>> 0) < (bLo >>> 0)) ? 1 : 0; break;
                case 4: lo = aLo ^ bLo; hi = aHi ^ bHi; break;
                case 5: {
                  const s = bLo & 63;
                  if (s === 0) { lo = aLo; hi = aHi; }
                  else if (s < 32) { lo = (aLo >>> s) | (aHi << (32 - s)); hi = aHi >>> s; }
                  else { lo = aHi >>> (s - 32); }
                  break;
                }
                case 6: lo = aLo | bLo; hi = aHi | bHi; break;
                default: lo = aLo & bLo; hi = aHi & bHi;
              }
            } else if (f7 === 32 && f3 === 0) {
              lo = (aLo - bLo) | 0;
              hi = (aHi - bHi - ((aLo >>> 0) < (bLo >>> 0) ? 1 : 0)) | 0;
            } else if (f7 === 32 && f3 === 5) {
              const s = bLo & 63;
              if (s === 0) { lo = aLo; hi = aHi; }
              else if (s < 32) { lo = (aLo >>> s) | (aHi << (32 - s)); hi = aHi >> s; }
              else { lo = aHi >> (s - 32); hi = aHi >> 31; }
            } else throw this.illegal(ins, size, raw);
            break;
          }
          case 0x3B: {                                          // op-32
            const bLo = x[2 * rs2];
            if (f7 === 0 && f3 === 0) lo = (aLo + bLo) | 0;
            else if (f7 === 32 && f3 === 0) lo = (aLo - bLo) | 0;
            else if (f7 === 0 && f3 === 1) lo = aLo << (bLo & 31);
            else if (f7 === 0 && f3 === 5) lo = (aLo >>> (bLo & 31)) | 0;
            else if (f7 === 32 && f3 === 5) lo = aLo >> (bLo & 31);
            else if (f7 === 1 && f3 === 0) lo = Math.imul(aLo, bLo);
            else if (f7 === 1 && f3 === 4) lo = bLo === 0 ? -1 : (aLo / bLo) | 0;
            else if (f7 === 1 && f3 === 5) lo = bLo === 0 ? -1 : ((aLo >>> 0) / (bLo >>> 0)) | 0;
            else if (f7 === 1 && f3 === 6) lo = bLo === 0 ? aLo : (aLo % bLo) | 0;
            else if (f7 === 1 && f3 === 7) lo = bLo === 0 ? aLo : ((aLo >>> 0) % (bLo >>> 0)) | 0;
            else throw this.illegal(ins, size, raw);
            hi = lo >> 31;
            break;
          }
          case 0x0F:                                            // fence, fence.i
            if (f3 > 1) throw this.illegal(ins, size, raw);
            write = false;
            break;
          case 0x2F:                                            // atomics
            [lo, hi] = this.atomic(ins, size, raw, f3, rs2, aLo, aHi);
            break;
          case 0x73: {                                          // system
            if (f3 === 0) {
              write = false;
              if (ins === 0x73) throw new Trap(8 + this.priv, 0, 0);
              if (ins === 0x00100073) throw new Trap(3, pcLo, pcHi);
              if (ins === 0x30200073 && this.priv === 3) {      // mret
                const m = this.mstatus, pp = m >>> 11 & 3;
                this.mstatus = (m & ~0x1808) | (m >>> 4 & 8) | 0x80;
                if (pp !== 3) this.mstatus &= ~0x20000;
                this.priv = pp;
                [nextLo, nextHi] = this.csr.mepc;
                this.updateContext(); this.stop = 1;
              } else if (ins === 0x10200073 && (this.priv === 3 || (this.priv === 1 && !(this.mstatus >>> 22 & 1)))) {
                const m = this.mstatus;                         // sret
                this.mstatus = ((m & ~0x20102) | (m >>> 4 & 2) | 0x20);
                this.priv = m >>> 8 & 1;
                [nextLo, nextHi] = this.csr.sepc;
                this.updateContext(); this.stop = 1;
              } else if (ins === 0x10500073 && (this.priv === 3 || (this.priv === 1 && !(this.mstatus >>> 21 & 1)))) {
                this.waiting = true; this.stop = 1;             // wfi
              } else if (f7 === 9 && rd === 0 &&
                         (this.priv === 3 || (this.priv === 1 && !(this.mstatus >>> 20 & 1)))) {
                this.flushTlb();                                // sfence.vma
              } else throw this.illegal(ins, size, raw);
              break;
            }
            if (f3 === 4) throw this.illegal(ins, size, raw);
            const n = ins >>> 20;
            const writes = (f3 & 3) === 1 || rs1 !== 0;
            const counter = n >= 0xC00 && n <= 0xC02;
            if (this.priv < (n >> 8 & 3) || (writes && n >> 10 === 3) ||
                (n === 0x180 && this.priv === 1 && this.mstatus >>> 20 & 1) ||
                (counter && this.priv !== 3 && !(this.mcounteren >> (n & 3) & 1 &&
                  (this.priv === 1 || this.scounteren >> (n & 3) & 1))))
              throw this.illegal(ins, size, raw);
            const old = this.readCsr(n);
            if (!old) throw this.illegal(ins, size, raw);
            lo = old[0]; hi = old[1];
            if (writes) {
              const sLo = f3 & 4 ? rs1 : aLo, sHi = f3 & 4 ? 0 : aHi;
              let vLo = sLo, vHi = sHi;
              if ((f3 & 3) === 2) { vLo = lo | sLo; vHi = hi | sHi; }
              else if ((f3 & 3) === 3) { vLo = lo & ~sLo; vHi = hi & ~sHi; }
              // Set and clear act on the software SEIP bit, not the PLIC's.
              if (n === 0x344 && (f3 & 3) !== 1)
                vLo = (vLo & ~0x200) | (((f3 & 3) === 2 ? this.mipSoft | sLo : this.mipSoft & ~sLo) & 0x200);
              this.writeCsr(n, vLo, vHi);
            }
            break;
          }
          default: throw this.illegal(ins, size, raw);
        }

        if (write && rd !== 0) { x[2 * rd] = lo; x[2 * rd + 1] = hi; }
        this.pcLo = nextLo; this.pcHi = nextHi;
        done++; this.instret++; this.mtime += this.tick;
        if (this.stop) break;
        // A block may begin after a jump, a branch or an instruction that
        // translated code leaves to the interpreter.
        if (this.jit) {
          const op = ins & 0x7F;
          entry = op === 0x63 || op === 0x6F || op === 0x67 || op === 0x73 || op === 0x53 || op === 0x0F ||
                  op === 0x07 || op === 0x27 || (op & 0x73) === 0x43 || (nextLo & 0xFFF) < 4;
        }
      }
    } catch (e) {
      if (!(e instanceof Trap)) throw e;
      if (inBlock) {               // count what the block finished first
        done += this.jitDone; this.instret += this.jitDone; this.mtime += this.jitDone * this.tick;
      }
      this.mtime += this.tick; done++;
      this.trap(e.cause, false, e.lo, e.hi);
    }
    return done;
  }

  illegal(ins, size, raw) { return new Trap(2, size === 2 ? raw : ins, 0); }

  atomic(ins, size, raw, f3, rs2, lo, hi) {
    const f5 = ins >>> 27, x = this.x;
    const lr = f5 === 2, sc = f5 === 3;
    if ((f3 !== 2 && f3 !== 3) || !((lr && rs2 === 0) || sc || f5 === 1 || (f5 & 3) === 0))
      throw this.illegal(ins, size, raw);
    if (lo & (f3 === 3 ? 7 : 3)) throw new Trap(lr ? 4 : 6, lo, hi);
    const wide64 = f3 === 3, hiAddr = (lo + 4) | 0;
    if (sc) {
      if (!(this.resValid && this.resLo === lo && this.resHi === hi)) { this.resValid = false; return [1, 0]; }
      this.storeValue(lo, hi, 4, x[2 * rs2]);
      if (wide64) this.storeValue(hiAddr, hi, 4, x[2 * rs2 + 1]);
      this.resValid = false;
      return [0, 0];
    }
    if (!lr) {                             // needs write permission up front
      const t = this.dw;
      const i = lo >>> 12 & TLB_MASK;
      if (!(t.tag[i] === lo >>> 12 && t.hi[i] === hi)) this.lookup(t, lo, hi, WRITE);
    }
    const oLo = this.loadValue(lo, hi, 4);
    const oHi = wide64 ? this.loadValue(hiAddr, hi, 4) : oLo >> 31;
    if (lr) { this.resValid = true; this.resLo = lo; this.resHi = hi; return [oLo, oHi]; }
    const sLo = x[2 * rs2], sHi = wide64 ? x[2 * rs2 + 1] : sLo >> 31;
    const less = oHi < sHi || (oHi === sHi && (oLo >>> 0) < (sLo >>> 0));
    const lessU = (oHi >>> 0) < (sHi >>> 0) || (oHi === sHi && (oLo >>> 0) < (sLo >>> 0));
    let nLo = sLo, nHi = sHi;
    switch (f5) {
      case 0: nLo = (oLo + sLo) | 0; nHi = (oHi + sHi + ((nLo >>> 0) < (oLo >>> 0) ? 1 : 0)) | 0; break;
      case 4: nLo = oLo ^ sLo; nHi = oHi ^ sHi; break;
      case 12: nLo = oLo & sLo; nHi = oHi & sHi; break;
      case 8: nLo = oLo | sLo; nHi = oHi | sHi; break;
      case 16: if (less) { nLo = oLo; nHi = oHi; } break;
      case 20: if (!less) { nLo = oLo; nHi = oHi; } break;
      case 24: if (lessU) { nLo = oLo; nHi = oHi; } break;
      case 28: if (!lessU) { nLo = oLo; nHi = oHi; } break;
    }
    this.storeValue(lo, hi, 4, nLo);
    if (wide64) this.storeValue(hiAddr, hi, 4, nHi);
    return [oLo, oHi];
  }
}

// mulh, mulhsu, mulhu, div, divu, rem, remu on 64-bit values.
function wide(f3, aLo, aHi, bLo, bHi) {
  const big = (lo, hi) => (BigInt(hi >>> 0) << 32n) | BigInt(lo >>> 0);
  let a = big(aLo, aHi), b = big(bLo, bHi), r;
  const sa = BigInt.asIntN(64, a), sb = BigInt.asIntN(64, b);
  switch (f3) {
    case 1: r = (sa * sb) >> 64n; break;
    case 2: r = (sa * b) >> 64n; break;
    case 3: r = (a * b) >> 64n; break;
    case 4: r = b === 0n ? -1n : sa / sb; break;
    case 5: r = b === 0n ? -1n : a / b; break;
    case 6: r = b === 0n ? sa : sa % sb; break;
    default: r = b === 0n ? a : a % b;
  }
  r = BigInt.asUintN(64, r);
  return [Number(r & 0xFFFFFFFFn) | 0, Number(r >> 32n) | 0];
}

const api = { Machine, Gpu, Qpu, expand, RAM_BASE, OverlayDisk, CHUNK };
if (typeof module !== 'undefined' && module.exports) module.exports = api;
else root.Wattstone = api;
})(typeof self !== 'undefined' ? self : this);
