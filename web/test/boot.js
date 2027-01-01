// Boot software on the JavaScript model and check what it prints.
//   node boot.js selftest                 the chip's own test program
//   node boot.js sbi                      OpenSBI and the supervisor payload
//   node boot.js linux <Image> [text]     Linux, until `text` is printed
//   node boot.js iso <file.iso> [text]    the first RISC-V kernel on an ISO
//   node boot.js desktop <Image>          screen, keyboard and pointer
//   node boot.js uefi <u-boot.bin> <iso>  the desktop test, started by UEFI
//   node boot.js setup <u-boot.bin>       the firmware's UEFI setup menu
//   node boot.js state                    save mid-boot, restore, finish
// Needs the files from web/build.sh.
'use strict';
const fs = require('fs');
const path = require('path');
const { Machine, OverlayDisk } = require('../wattstone.js');
const Boot = require('../boot.js');
const Iso = require('../iso.js');

const Snapshot = require('../snapshot.js');
const Zip = require('../zip.js');

// Run the firmware test part of the way, save, and finish in a restored copy
// with a fresh machine. The output must be the same as an uninterrupted run.
async function stateTest() {
  const make = (out, extra = {}) => new Machine({ ramSize: 64 << 20, output: (c) => out.push(c), ...extra });
  const boot = (m) => Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel: dist('payload.bin') });
  const finish = (m) => { let code = null; m.onExit = (c) => { code = c; };
    while (code === null && m.mtime < LIMIT) { m.run(1e5); if (m.waiting) m.sleep(500000); } return code; };
  const straight = [], first = [], disk = new OverlayDisk(1 << 20);
  const whole = make(straight); boot(whole); finish(whole);
  const m = make(first, { hdd: disk }); boot(m); m.run(3.8e6);
  disk.write(100000, Uint8Array.from([1, 2, 3]));
  const file = Buffer.concat(Snapshot.save(m).map((p) => Buffer.from(p)));
  const second = [];
  const copy = await Snapshot.load(Snapshot.streamReader(new Blob([file]).stream()),
    (h) => make(second, { ramSize: h.ramSize, hdd: new OverlayDisk(h.hddSize) }));
  const code = finish(copy);
  // A hard disk goes out as a .zip and comes back the same.
  const packed = await Zip.zip('disk.wsdisk', Snapshot.saveDisk(disk));
  const back = await Snapshot.loadDisk(Snapshot.streamReader(await Zip.unzip(packed)), (size) => new OverlayDisk(size));
  const text = (bytes) => Buffer.from(bytes).toString();
  const ok = code === 0 && first.length > 0 && second.length > 0 && text(first) + text(second) === text(straight) &&
    String(copy.hdd.disk.read(100000, 3)) === '1,2,3' &&
    back.size === 1 << 20 && String(back.read(100000, 3)) === '1,2,3';
  console.log(`saved state ${(file.length / 1048576).toFixed(1)} MB after ${first.length} characters, ` +
    `${second.length} more after restore\n${ok ? 'PASS' : 'FAIL'}`);
  process.exit(ok ? 0 : 1);
}

const dist = (name) => fs.readFileSync(path.join(__dirname, '..', 'dist', name));
const LIMIT = 3e9;                       // timer ticks, traps included

async function main() {
  const [mode, file, extra] = process.argv.slice(2);
  if (mode === 'state') return stateTest();
  const marker = extra || 'wattstone-init: done';
  const image = mode === 'uefi' ? extra : mode === 'iso' ? file : null;
  let text = '', exit = null;
  let source = null;
  if (image) {
    const fd = fs.openSync(image, 'r');
    const read = (offset, length) => {
      const b = Buffer.alloc(length);
      return new Uint8Array(b.buffer, b.byteOffset, fs.readSync(fd, b, 0, length, offset));
    };
    source = { size: fs.fstatSync(fd).size, read };
  }
  // WATTSTONE_HOT: runs before code is translated; 0 interprets everything.
  const hot = process.env.WATTSTONE_HOT;
  const m = new Machine({
    ...(hot === undefined ? {} : hot === '0' ? { jit: false } : { hot: +hot }),
    ramSize: 256 << 20,
    disk: source,
    hdd: mode === 'desktop' ? new OverlayDisk(8 << 20) : null,
    output: (c) => { text += String.fromCharCode(c); process.stdout.write(Buffer.from([c])); },
    onExit: (code) => { exit = code; },
    onTestInput: () => m.input([0x6F, 0x6B, 0x0A]),
  });

  if (mode === 'selftest') m.load(dist('firmware.bin'), 0x80000000);
  else if (mode === 'sbi') Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel: dist('payload.bin') });
  else if (mode === 'linux') {
    const kernel = await Boot.unwrapKernel(fs.readFileSync(file));
    Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel, cmdline: 'console=ttyS0,115200 earlycon' });
  } else if (mode === 'desktop') {
    Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel: await Boot.unwrapKernel(fs.readFileSync(file)),
                         cmdline: 'console=ttyS0,115200 earlycon', hdd: true, screen: { width: 1024, height: 768 } });
  } else if (mode === 'uefi' || mode === 'setup') {
    Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel: fs.readFileSync(file), disk: !!source,
                         cmdline: 'console=ttyS0,115200 earlycon', screen: { width: 1024, height: 768 } });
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
  const desktop = mode === 'desktop' || mode === 'uefi';
  const booting = mode === 'linux' || mode === 'iso' || mode === 'setup' || desktop;
  const goal = desktop ? 'wattstone-desktop: done' : mode === 'setup' ? 'UEFI Maintenance Menu' : marker;
  let stopped = false, asked = false;
  let typed = false;
  while (exit === null && m.mtime < LIMIT && !(booting && (text.includes(goal) || text.includes('Kernel panic') || text.includes(': FAIL ')))) {
    m.run(1e6);
    if (mode === 'setup' && !stopped && text.includes('Hit any key')) { stopped = true; m.input([0x20]); }
    if (mode === 'setup' && stopped && !asked && text.includes('=> ')) {
      asked = true; m.input(Buffer.from('eficonfig\r'));
    }
    if (desktop && !typed && text.includes('wattstone-desktop: ready')) {
      typed = true;                      // type "a", move to the middle, click
      m.key(30, true); m.key(30, false);
      m.pointerMove(0.5, 0.5); m.button(0, true); m.button(0, false);
    }
    if (m.waiting) m.sleep(500000);
    if (Date.now() - start > (booting ? 10 : 1) * 60000) break;
  }
  const seconds = (Date.now() - start) / 1000;
  console.log(`\n[${mode}] ${(m.instret / 1e6).toFixed(1)} million instructions in ${seconds.toFixed(1)} s` +
    ` (${m.translations} blocks translated, ${m.discards} pages discarded)`);
  let ok = booting ? text.includes(goal)
    : exit === 0 && text.includes(mode === 'sbi' ? 'payload: all checks passed' : 'interrupts and serial port verified');
  if (desktop && ok && !text.includes('wsai: TPU matrix multiply ok')) { ok = false; console.log('no AI result'); }
  if (mode === 'desktop' && ok) {
    const written = m.hdd.disk.read(1 << 20, 4096);
    if (!text.includes('wattstone-desktop: disk written') || written[1] !== 8 || written[4095] !== ((4095 * 7 + 1) & 255)) {
      ok = false; console.log('the hard disk was not written');
    }
  }
  if (desktop && ok) {
    for (const event of ['1 30 1', '1 30 0', '3 0 16384', '3 1 16384', '1 272 1', '1 272 0'])
      if (!text.includes(`wattstone-input: ${event}`)) { ok = false; console.log(`missing input event ${event}`); }
    const fb = m.framebuffer;
    const pixel = (x, y) => m.ram32[(fb.address - 0x80000000 + 4 * (y * fb.width + x)) >> 2] & 0xFFFFFF;
    const bars = [pixel(10, 710), pixel(500, 710), pixel(800, 710)];
    if (String(bars) !== String([0xAA0000, 0x00AA00, 0x0000AA])) { ok = false; console.log(`wrong pixels ${bars}`); }
    let lit = 0;                          // console text above the bars
    for (let y = 0; y < 600; y++) for (let x = 0; x < 640; x++) if (pixel(x, y)) lit++;
    console.log(`console pixels lit: ${lit}`);
    if (lit < 500) ok = false;
  }
  if (mode === 'setup' && ok) {             // the firmware draws on the screen too
    const fb = m.framebuffer;
    let lit = 0;
    for (let i = 0; i < fb.width * fb.height; i++)
      if (m.ram32[((fb.address - 0x80000000) >> 2) + i] & 0xFFFFFF) lit++;
    console.log(`firmware pixels lit: ${lit}`);
    if (lit < 500) ok = false;
  }
  console.log(ok ? 'PASS' : `FAIL (exit ${exit}, pc ${(m.pcHi >>> 0).toString(16)}:${(m.pcLo >>> 0).toString(16)}, priv ${m.priv})`);
  process.exit(ok ? 0 : 1);
}
main().catch((e) => { console.error(e.message); process.exit(1); });
