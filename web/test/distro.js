// Boot a real distribution's ISO as far as it gets and report where it stops.
// This is a diagnostic, not a pass/fail test.
//   node distro.js <file.iso>                its kernel directly, under OpenSBI
//   node distro.js <file.iso> <u-boot.bin>   through UEFI and its boot loader
// RAM_MB (1536) and MINUTES (60) set the limits. Needs web/build.sh's files.
'use strict';
const fs = require('fs');
const path = require('path');
const { Machine, OverlayDisk } = require('../wattstone.js');
const Boot = require('../boot.js');
const Iso = require('../iso.js');

const dist = (name) => fs.readFileSync(path.join(__dirname, '..', 'dist', name));

async function main() {
  const [iso, uboot] = process.argv.slice(2);
  const ramMB = +process.env.RAM_MB || 1536, minutes = +process.env.MINUTES || 60;
  const fd = fs.openSync(iso, 'r');
  const read = (offset, length) => {
    const b = Buffer.alloc(length);
    return new Uint8Array(b.buffer, b.byteOffset, fs.readSync(fd, b, 0, length, offset));
  };
  const size = fs.fstatSync(fd).size;
  let text = '';
  const m = new Machine({
    ramSize: ramMB * 1048576,
    pagedTick: 1 / 8,
    disk: { size, read },
    hdd: new OverlayDisk(16 * 1073741824),                // somewhere to install to
    output: (c) => { text = (text + String.fromCharCode(c)).slice(-4000); process.stdout.write(Buffer.from([c])); },
  });
  const found = await Iso.inspectIso({ size, read: async (o, n) => read(o, n) });
  console.log(`ISO: ${found.files.length} files, architectures: ${found.arches}`);
  for (const k of found.kernels)
    console.log(`  kernel ${k.file.path} (${k.arch}), initrd ${k.initrd?.path}, options: ${k.cmdline}`);
  const screen = { width: 1024, height: 768 };
  if (uboot) {
    Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel: fs.readFileSync(uboot), disk: true, hdd: true,
                         cmdline: 'console=ttyS0,115200 earlycon', screen });
  } else {
    const k = found.kernels.find((k) => k.arch === 'riscv64');
    if (!k) throw new Error('no RISC-V kernel found on this ISO');
    const raw = await found.read(k.file);
    console.log(`kernel file is ${Boot.identify(raw).kind}`);
    const options = k.cmdline.split(' ').filter((w) => w !== 'quiet' && w !== 'rd.live.check').join(' ');
    Boot.loadSystem(m, { opensbi: dist('opensbi.bin'), kernel: await Boot.unwrapKernel(raw),
                         initrd: k.initrd && await found.read(k.initrd), disk: true, hdd: true, screen,
                         cmdline: `${options} console=ttyS0,115200 earlycon ignore_loglevel inst.text` });
  }

  // A text summary of what is on the screen: a console has a few colours, a
  // graphical interface many.
  const screenSummary = () => {
    const fb = m.framebuffer;
    const pixels = new Uint32Array(m.ram8.buffer, fb.address - 0x80000000, fb.width * fb.height);
    const colours = new Set();
    let lit = 0;
    for (let i = 0; i < pixels.length; i += 7) {
      colours.add(pixels[i] & 0xFFFFFF);
      if (pixels[i] & 0xFFFFFF) lit++;
    }
    return `screen ${Math.round(700 * lit / pixels.length)}% lit, ${colours.size} colours`;
  };

  const start = Date.now();
  let report = start, menu = 0, end = 'time limit', failed = 0;
  while (Date.now() - start < minutes * 60000) {
    m.run(1e6);
    if (m.waiting) m.sleep(500000);
    if (uboot && menu === 0 && /GNU GRUB/.test(text)) { menu = Date.now(); }
    // Choose the first menu entry (the default also checks the whole disc).
    if (menu > 0 && Date.now() - menu > 3000) { m.input(Buffer.from('\x1b[A\x1b[A\x1b[A\r')); menu = -1; }
    // If a part of the installer dies, ask its shell (tmux window 2) why.
    if (!failed && /has failed to start|Pane is dead/.test(text)) {
      failed = Date.now();
      m.input(Buffer.from('\x022'));
    } else if (failed > 0 && Date.now() - failed > 60000) {
      failed = -1;
      // Cat in small pieces: the storage module's own lines first, then run it by hand.
      m.input(Buffer.from('journalctl -b --no-pager | grep "Modules.Storage" | cut -c 40- | tail -n 60; ' +
        'DBUS_STARTER_ADDRESS=$(cat /run/anaconda/bus.address) timeout 600 python3 -m pyanaconda.modules.storage 2>&1 | tail -n 60; ' +
        'tail -n 20 /tmp/storage.log\r'));
      for (const until = Date.now() + 15 * 60000; Date.now() < until && !/\$ $|# $/.test(text.slice(-3));) {
        m.run(1e6);
        if (m.waiting) m.sleep(500000);
      }
      end = 'part of the installer failed';
      break;
    }
    const stop = text.match(/Kernel panic|emergency mode|emergency shell|dracut:\/#| login: |Freezing execution|Please make a selection|Text mode/);
    if (stop) { end = `reached "${stop[0]}"`; for (let i = 0; i < 2000; i++) m.run(1e6); break; }
    if (m.halted) { end = 'the machine halted'; break; }
    if (Date.now() - report >= 60000) {
      report = Date.now();
      console.error(`[${Math.round((report - start) / 60000)} min] ${(m.instret / 1e9).toFixed(1)} billion instructions, ` +
        `timer ${(m.mtime / 5e7).toFixed(0)} s, pc ${(m.pcHi >>> 0).toString(16)}:${(m.pcLo >>> 0).toString(16)}, priv ${m.priv}, ${screenSummary()}`);
    }
  }
  console.log(`\n[distro] ${end} after ${((Date.now() - start) / 60000).toFixed(1)} minutes, ` +
    `${(m.instret / 1e9).toFixed(2)} billion instructions, pc ${(m.pcHi >>> 0).toString(16)}:${(m.pcLo >>> 0).toString(16)}, priv ${m.priv}, ` +
    screenSummary());
}

main().catch((e) => { console.error(e.message); process.exit(1); });
