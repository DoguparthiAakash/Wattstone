// SPDX-License-Identifier: Apache-2.0
// Random GPU kernels and what they should leave in memory, worked out by the
// JavaScript model. One job per line, all numbers in hex:
//   threads base length program[length] initial[256] expected[256] error
'use strict';
const { Gpu, RAM_BASE } = require('../../web/wattstone.js');

let seed = 0x5eed;
const rand = n => {
  seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0;
  return seed % n;
};
const ins = (op, d = 0, s = 0, t = 0) => (op << 12 | d << 8 | s << 4 | t) & 0xffff;
const constant = (d, v) => ins(9, d, v >> 4 & 15, v & 15);

// ALU, constant, memory and unknown instructions; registers 0 to 8 are free.
function body(prog, n) {
  for (let i = 0; i < n; i++) {
    const d = rand(8) ? rand(9) : 9 + rand(7), s = rand(16), t = rand(16), kind = rand(12);
    if (kind < 5) prog.push(ins(3 + rand(4), d > 8 && d < 13 ? 0 : d, s, t));
    else if (kind < 7) prog.push(constant(rand(9), rand(256)));
    else if (kind < 9) prog.push(ins(7, rand(9), s, 0));
    else if (kind < 11) prog.push(ins(8, 0, s, t));
    else prog.push(ins(rand(2) ? 0 : 10 + rand(5), d, s, t));
  }
}

function kernel() {
  const prog = [];
  body(prog, 2 + rand(10));
  for (let parts = rand(4); parts > 0; parts--) {
    if (rand(2)) {                       // a branch forward, taken or not
      prog.push(ins(2, 0, rand(16), rand(16)));
      const at = prog.length;
      prog.push(0);
      body(prog, 1 + rand(5));
      prog[at] = 1 << 12 | rand(8) << 9 | prog.length;
    } else {                             // a counted loop (r10 counts down)
      prog.push(constant(10, 1 + rand(4)), constant(11, 1), constant(12, 0));
      const top = prog.length;
      body(prog, 1 + rand(5));
      prog.push(ins(4, 10, 10, 11), ins(2, 0, 10, 12), 1 << 12 | 4 << 9 | top);
    }
    body(prog, rand(4));
  }
  prog.push(ins(15));
  return prog;
}

const hex = v => v.toString(16);
for (let job = 0; job < Number(process.argv[2] || 300); job++) {
  const threads = rand(8) ? 1 + rand(24) : [0, 1, 4, 5, 255][rand(5)];
  const base = rand(4) ? 0 : rand(96);   // beyond 0 some accesses fail
  const prog = kernel();
  const ram = new Uint8Array(256).map(() => rand(256));
  const initial = Array.from(ram);
  const gpu = new Gpu({ ram8: ram, written() {} });
  prog.forEach((w, i) => gpu.write(0x1000 + 4 * i, w));
  gpu.write(8, threads);
  gpu.write(12, (RAM_BASE + base) >>> 0);
  gpu.write(0, 1);
  console.log([threads, base, prog.length, ...prog, ...initial, ...ram, gpu.error ? 1 : 0].map(hex).join(' '));
}
