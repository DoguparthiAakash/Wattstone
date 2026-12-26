// Boot software on the JavaScript model and check what it prints.
//   node boot.js selftest                 the chip's own test program
//   node boot.js sbi                      OpenSBI and the supervisor payload
//   node boot.js linux <Image> [text]     Linux, until `text` is printed
//   node boot.js iso <file.iso> [text]    the first RISC-V kernel on an ISO
// Needs the files from web/build.sh.
'use strict';
const fs = require('fs');
const path = require('path');
const { Machine } = require('../wattstone.js');
const Boot = require('../boot.js');
const Iso = require('../iso.js');

const dist = (name) => fs.readFileSync(path.join(__dirname, '..', 'dist', name));
const LIMIT = 3e9;                       // timer ticks, traps included

async function main() {
  const [mode, file, marker = 'wattstone-init: done'] = process.argv.slice(2);
  let text = '', exit = null;
  let source = null;
  if (mode === 'iso') {
    const fd = fs.openSync(file, 'r');
    const read = (offset, length) => {
      const b = Buffer.alloc(length);
      return new Uint8Array(b.buffer, b.byteOffset, fs.readSync(fd, b, 0, length, offset));
    };
    source = { size: fs.fstatSync(fd).size, read };
  }
  const m = new Machine({
    ramSize: 256 << 20,
    disk: source,
    output: (c) => { text += String.fromCharCode(c); process.stdout.write(Buffer.from([c])); },
    onExit: (code) => { exit = code; },
    onTestInput: () => m.input([0x6F, 0x6B, 0x0A]),
  });

  if (mode === 'selftest') m.load(dist('firmware.bin'), 0x80000000);
  else if (mode === 'sbi') Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel: dist('payload.bin') });
  else if (mode === 'linux') {
    const kernel = await Boot.unwrapKernel(fs.readFileSync(file));
    Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel, cmdline: 'console=ttyS0,115200 earlycon' });
  } else if (mode === 'iso') {
    const found = await Iso.inspectIso({ size: source.size, read: async (o, n) => source.read(o, n) });
    if (!found) throw new Error('not an ISO 9660 image');
    const k = found.kernels.find((k) => k.arch === 'riscv64');
    console.log(`ISO: ${found.files.length} files, architectures: ${found.arches}, kernel: ${k?.file.path}`);
    if (!k) throw new Error('no RISC-V kernel on this ISO');
    Boot.loadSystem(m, {
      opensbi: dist('opensbi.bin'),
      kernel: await Boot.unwrapKernel(await found.read(k.file)),
      initrd: k.initrd && await found.read(k.initrd),
      cmdline: `console=ttyS0,115200 earlycon ${k.cmdline}`,
      disk: true,
    });
  } else throw new Error('unknown mode');

  const start = Date.now();
  const booting = mode === 'linux' || mode === 'iso';
  while (exit === null && m.mtime < LIMIT && !(booting && (text.includes(marker) || text.includes('Kernel panic')))) {
    m.run(1e6);
    if (m.waiting) m.sleep(500000);
    if (Date.now() - start > (booting ? 10 : 1) * 60000) break;
  }
  const seconds = (Date.now() - start) / 1000;
  console.log(`\n[${mode}] ${(m.instret / 1e6).toFixed(1)} million instructions in ${seconds.toFixed(1)} s`);
  const ok = booting ? text.includes(marker)
    : exit === 0 && text.includes(mode === 'sbi' ? 'payload: all checks passed' : 'interrupts and serial port verified');
  console.log(ok ? 'PASS' : `FAIL (exit ${exit}, pc ${(m.pcHi >>> 0).toString(16)}:${(m.pcLo >>> 0).toString(16)}, priv ${m.priv})`);
  process.exit(ok ? 0 : 1);
}
main().catch((e) => { console.error(e.message); process.exit(1); });
