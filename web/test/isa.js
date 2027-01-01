// Run official riscv-tests ELF files on the JavaScript model.
// Usage: node isa.js <file.elf>...
'use strict';
const fs = require('fs');
const { Machine, RAM_BASE } = require('../wattstone.js');

let pass = 0, fail = 0;
for (const file of process.argv.slice(2)) {
  const elf = fs.readFileSync(file);
  const m = new Machine({ ramSize: 4 * 1024 * 1024 });
  // Load segments and find the tohost symbol (ELF64).
  const u64 = (o) => Number(elf.readBigUInt64LE(o));
  for (let i = 0; i < elf.readUInt16LE(56); i++) {
    const p = u64(32) + i * elf.readUInt16LE(54);
    if (elf.readUInt32LE(p) !== 1) continue;
    m.load(elf.subarray(u64(p + 8), u64(p + 8) + u64(p + 32)), u64(p + 24));
  }
  let tohost = 0;
  const shoff = u64(40), shsize = elf.readUInt16LE(58);
  for (let i = 0; i < elf.readUInt16LE(60); i++) {
    const s = shoff + i * shsize;
    if (elf.readUInt32LE(s + 4) !== 2) continue;            // symbol table
    const strings = u64(shoff + elf.readUInt32LE(s + 40) * shsize + 24);
    for (let y = u64(s + 24); y < u64(s + 24) + u64(s + 32); y += 24) {
      const name = strings + elf.readUInt32LE(y);
      if (elf.toString('latin1', name, name + 7) === 'tohost\0') tohost = u64(y + 8);
    }
  }
  const at = (RAM_BASE + (tohost % 0x100000) - RAM_BASE) >> 2;
  let steps = 0;
  while (!m.ram32[at] && steps < 20e6) { m.run(2000); steps += 2000; if (m.waiting) m.sleep(1000); }
  if (m.ram32[at] === 1) pass++;
  else { fail++; console.log('FAIL', file.split('/').pop(), m.ram32[at] >> 1, 'pc', (m.pcHi >>> 0).toString(16), (m.pcLo >>> 0).toString(16)); }
}
console.log(`ISA tests: ${pass} passed, ${fail} failed`);
process.exit(fail || !pass ? 1 : 0);
