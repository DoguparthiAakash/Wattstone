// SPDX-License-Identifier: Apache-2.0
// Random operations on the quantum-like unit and what reading it should give,
// worked out by the JavaScript model. One operation per line, in hex:
//   write address value
// write is 1 to write `value`, 0 to check that reading `address` gives `value`.
'use strict';
const { Qpu } = require('../../web/wattstone.js');

let seed = 0x5eed;
const rand = (n) => {
  seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0;
  return n ? seed % n : seed;
};
const qpu = new Qpu();
const line = (write, a, v) => console.log(`${write} ${a.toString(16)} ${(v >>> 0).toString(16)}`);
const write = (a, v) => { qpu.write(a, v >>> 0); line(1, a, v); };
const check = (a) => line(0, a, qpu.read(a));
const checkState = (base) => { for (let i = 0; i < 16; i++) check(base + 0x40 + 4 * i); };

for (let core = 0; core < 4; core++) checkState(core << 8);
// A Bell pair: H on qubit 0, then X on qubit 1 controlled by qubit 0.
write(0x004, 3);
write(0x004, 0 | 1 << 8 | 0 << 12 | 1 << 14);
checkState(0);
for (let n = 0; n < Number(process.argv[2] || 1500); n++) {
  const base = rand(4) << 8, kind = rand(20);
  if (kind < 12) {
    const controlled = rand(3) === 0 ? 1 << 14 : 0;
    write(base + 4, (rand(12) ? rand(9) : 9 + rand(7)) | rand(4) << 8 | rand(4) << 12 | controlled);
  } else if (kind === 12) {
    write(base + 0x0C, 1);
    check(base + 0x14); check(base + 0x10);
  } else if (kind === 13) write(base + 0x10, rand(5) ? rand() : 0);
  else if (kind === 14) write(base + 0x20 + 4 * rand(4), rand(4) ? rand() : rand(2) ? 0x80008000 : 0x7FFF7FFF);
  else if (kind === 15) write(base, rand(4) ? 0 : 1);
  else if (kind === 16) check(base + 0x20 + 4 * rand(4));
  else if (kind === 17) write(base + 4, 3 | rand(4) << 8);        // superpositions
  else checkState(base);
  if (rand(3) === 0) checkState(base);
}
// An all-zero state (a zero matrix applied to every amplitude) measures as 0.
for (let i = 0; i < 4; i++) write(0x320 + 4 * i, 0);
write(0x304, 8);
checkState(0x300);
write(0x30C, 1);
check(0x314);
checkState(0x300);
