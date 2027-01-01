// What runs before the first instruction: identify the files, build the device
// tree and place everything in memory. Used by the page and by the tests.
// Copyright the Wattstone authors. Apache License 2.0.
(function (root) {
'use strict';

const RAM_BASE = 0x80000000;
const KERNEL_AT = 0x80200000;            // where OpenSBI jumps

const ascii = (b, at, n) => String.fromCharCode(...b.subarray(at, at + n));
const u16 = (b, o) => b[o] | b[o + 1] << 8;
const u32 = (b, o) => (b[o] | b[o + 1] << 8 | b[o + 2] << 16 | b[o + 3] << 24) >>> 0;

// What is this file? Looks only at its first bytes.
function identify(b) {
  if (b.length < 64) return { kind: 'unknown', arch: null };
  if (b[0] === 0x1F && b[1] === 0x8B) return { kind: 'gzip', arch: null };
  if (b[0] === 0x28 && b[1] === 0xB5 && b[2] === 0x2F && b[3] === 0xFD) return { kind: 'zstd', arch: null };
  if (b[0] === 0xFD && ascii(b, 1, 4) === '7zXZ') return { kind: 'xz', arch: null };
  if (ascii(b, 0, 2) === 'MZ' && ascii(b, 4, 4) === 'zimg') return { kind: 'zboot', arch: null };
  if (ascii(b, 0x38, 4) === 'RSC\u0005') return { kind: 'kernel', arch: 'riscv64' };
  if (ascii(b, 0x38, 4) === 'ARM\u0064') return { kind: 'kernel', arch: 'arm64' };
  if (b.length > 0x206 && ascii(b, 0x202, 4) === 'HdrS') return { kind: 'kernel', arch: 'x86' };
  const machines = { 243: 'riscv', 62: 'x86-64', 183: 'arm64', 3: 'x86' };
  if (ascii(b, 0, 4) === '\u007fELF') return { kind: 'elf', arch: machines[u16(b, 18)] || 'unknown' };
  if (ascii(b, 0, 2) === 'MZ' && u32(b, 0x3C) + 6 < b.length) {
    const pe = { 0x8664: 'x86-64', 0xAA64: 'arm64', 0x5064: 'riscv64', 0x14C: 'x86' };
    return { kind: 'efi', arch: pe[u16(b, u32(b, 0x3C) + 4)] || 'unknown' };
  }
  return { kind: 'unknown', arch: null };
}

async function gunzip(bytes) {
  const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('gzip'));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

// Undo the compression some distributions put around the kernel.
async function unwrapKernel(bytes) {
  const id = identify(bytes);
  if (id.kind === 'gzip') return unwrapKernel(await gunzip(bytes));
  if (id.kind === 'zboot') {
    const type = ascii(bytes, 24, 4).replace(/\0.*$/, '');
    if (type !== 'gzip') throw new Error(`The kernel is compressed with ${type}, which this page cannot unpack. Unpack it first and load the plain Image.`);
    return unwrapKernel(await gunzip(bytes.subarray(u32(bytes, 8), u32(bytes, 8) + u32(bytes, 12))));
  }
  if (id.kind === 'zstd' || id.kind === 'xz')
    throw new Error(`The kernel is ${id.kind}-compressed, which this page cannot unpack. Unpack it first and load the plain Image.`);
  return bytes;
}

// ----------------------------------------------------------------- device tree
function makeDtb({ ramSize, cmdline, initrd, disk, hdd = false, fpu = true, screen = null, ai = null }) {
  const struct = [], strings = [], names = new Map();
  const be = (v) => struct.push(v >>> 24 & 255, v >>> 16 & 255, v >>> 8 & 255, v & 255);
  const text = (s) => { for (const c of s) struct.push(c.charCodeAt(0)); struct.push(0); };
  const pad = () => { while (struct.length % 4) struct.push(0); };
  const begin = (name) => { be(1); text(name); pad(); };
  const end = () => be(2);
  const raw = (name, length, write) => {
    if (!names.has(name)) {
      names.set(name, strings.length);
      for (const c of name) strings.push(c.charCodeAt(0));
      strings.push(0);
    }
    be(3); be(length); be(names.get(name)); write(); pad();
  };
  const cells = (name, ...v) => raw(name, 4 * v.length, () => v.forEach(be));
  const str = (name, ...v) =>
    raw(name, v.reduce((n, s) => n + s.length + 1, 0), () => v.forEach(text));
  const reg = (base, size) => cells('reg', 0, base, 0, size);
  const flag = (name) => raw(name, 0, () => {});

  begin('');
  cells('#address-cells', 2); cells('#size-cells', 2);
  str('compatible', 'wattstone,soc'); str('model', 'Wattstone SoC (JavaScript)');
  begin('chosen');
  str('bootargs', cmdline);
  str('stdout-path', '/soc/serial@10000000');
  if (screen) {
    cells('#address-cells', 2); cells('#size-cells', 2); flag('ranges');
  }
  if (initrd) {
    cells('linux,initrd-start', 0, initrd[0]);
    cells('linux,initrd-end', 0, initrd[1]);
  }
  if (screen) {
    begin(`framebuffer@${screen.address.toString(16)}`);
    str('compatible', 'simple-framebuffer'); reg(screen.address, screen.width * screen.height * 4);
    cells('width', screen.width); cells('height', screen.height); cells('stride', screen.width * 4);
    str('format', 'x8r8g8b8'); str('status', 'okay');
    end();
  }
  end();
  begin('cpus');
  cells('#address-cells', 1); cells('#size-cells', 0); cells('timebase-frequency', 50000000);
  begin('cpu@0');
  str('device_type', 'cpu'); str('compatible', 'riscv'); cells('reg', 0); str('status', 'okay');
  str('riscv,isa', fpu ? 'rv64imafdc_zicsr_zifencei' : 'rv64imac_zicsr_zifencei');
  str('riscv,isa-base', 'rv64i');
  str('riscv,isa-extensions', 'i', 'm', 'a', ...(fpu ? ['f', 'd'] : []), 'c', 'zicsr', 'zifencei', 'zicntr');
  str('mmu-type', 'riscv,sv39');
  begin('interrupt-controller');
  cells('#interrupt-cells', 1); str('compatible', 'riscv,cpu-intc');
  flag('interrupt-controller'); cells('phandle', 1);
  end(); end(); end();
  begin('memory@80000000');
  str('device_type', 'memory'); reg(RAM_BASE, ramSize);
  end();
  begin('soc');
  cells('#address-cells', 2); cells('#size-cells', 2);
  str('compatible', 'simple-bus'); cells('interrupt-parent', 2); flag('ranges');
  begin('clint@2000000');
  str('compatible', 'sifive,clint0', 'riscv,clint0'); reg(0x02000000, 0x10000);
  cells('interrupts-extended', 1, 3, 1, 7);
  end();
  begin('interrupt-controller@c000000');
  str('compatible', 'sifive,plic-1.0.0', 'riscv,plic0'); reg(0x0C000000, 0x4000000);
  cells('#address-cells', 0); cells('#interrupt-cells', 1); flag('interrupt-controller');
  cells('interrupts-extended', 1, 11, 1, 9); cells('riscv,ndev', 10); cells('phandle', 2);
  end();
  begin('serial@10000000');
  str('compatible', 'ns16550a'); reg(0x10000000, 0x100); cells('interrupts', 10);
  cells('clock-frequency', 1843200);
  end();
  for (const [name, base, size, irq] of
       [['gpu', 0x30000000, 0x10000, 1], ['npu', 0x50000000, 0x1000, 2], ['tpu', 0x60000000, 0x1000, 3]]) {
    begin(`${name}@${base.toString(16)}`);
    str('compatible', `wattstone,${name}`); reg(base, size); cells('interrupts', irq);
    end();
  }
  begin('qpu@70000000');
  str('compatible', 'wattstone,qpu'); reg(0x70000000, 0x1000);
  end();
  if (screen) {
    for (const [base, irq] of [[0x40001000, 5], [0x40002000, 6]]) {
      begin(`virtio_mmio@${base.toString(16)}`);
      str('compatible', 'virtio,mmio'); reg(base, 0x1000); cells('interrupts', irq);
      end();
    }
  }
  if (disk) {
    begin('virtio_mmio@40000000');
    str('compatible', 'virtio,mmio'); reg(0x40000000, 0x1000); cells('interrupts', 4);
    end();
  }
  if (hdd) {
    begin('virtio_mmio@40003000');
    str('compatible', 'virtio,mmio'); reg(0x40003000, 0x1000); cells('interrupts', 7);
    end();
  }
  if (ai) {                                // buffers for the NPU and TPU (sw/ai)
    begin(`ai-memory@${ai[0].toString(16)}`);
    str('compatible', 'wattstone,ai-memory'); reg(ai[0], ai[1]);
    end();
  }
  end(); end(); be(9);

  const header = 40, reserve = 16;
  const structAt = header + reserve, stringsAt = structAt + struct.length;
  const out = new Uint8Array(stringsAt + strings.length);
  const view = new DataView(out.buffer);
  [0xD00DFEED, out.length, structAt, stringsAt, header, 17, 16, 0, strings.length, struct.length]
    .forEach((v, i) => view.setUint32(4 * i, v));
  out.set(struct, structAt);
  out.set(strings, stringsAt);
  return out;
}

// ---------------------------------------------------------------- loading
// Linux (or a test payload) under OpenSBI.
function loadSystem(machine, { opensbi, kernel, initrd = null, cmdline = '', disk = false, hdd = false, screen = null }) {
  const ramSize = machine.ram8.length;
  const align = (v) => Math.ceil(v / 0x200000) * 0x200000;
  // A RISC-V Image says how much memory it needs, including its zeroed data.
  const declared = kernel.length > 24 && identify(kernel).arch === 'riscv64'
    ? u32(kernel, 16) + u32(kernel, 20) * 4294967296 : 0;
  const kernelEnd = KERNEL_AT + Math.max(declared, kernel.length);
  // The top of RAM is kept from Linux: a screen's framebuffer and, below it,
  // the buffers that programs hand to the NPU and TPU.
  const top = ramSize - (screen ? align(screen.width * screen.height * 4) : 0);
  const aiSize = ramSize >= 192 << 20 ? 16 << 20 : 0;
  const memSize = top - aiSize;
  machine.framebuffer = screen && { address: RAM_BASE + top, width: screen.width, height: screen.height };
  if (screen) cmdline = `console=tty0 ${cmdline}`;
  const dtbAt = RAM_BASE + memSize - 0x200000;
  const initrdAt = align(kernelEnd) + 0x400000;
  const initrdEnd = initrd ? initrdAt + initrd.length : kernelEnd;
  if (Math.max(kernelEnd, initrdEnd) > dtbAt)
    throw new Error(`This needs more than ${ramSize >> 20} MB of memory. Choose a larger size.`);
  machine.load(opensbi, RAM_BASE);
  machine.load(kernel, KERNEL_AT);
  if (initrd) machine.load(initrd, initrdAt);
  machine.load(makeDtb({ ramSize: memSize, cmdline, disk, hdd, fpu: machine.fpu, screen: machine.framebuffer,
                         ai: aiSize ? [RAM_BASE + memSize, aiSize] : null,
                         initrd: initrd && [initrdAt, initrdEnd] }), dtbAt);
  machine.setRegister(10, 0);              // a0: hart ID
  machine.setRegister(11, dtbAt);          // a1: device tree
}

const api = { identify, unwrapKernel, gunzip, makeDtb, loadSystem };
if (typeof module !== 'undefined' && module.exports) module.exports = api;
else root.WattstoneBoot = api;
})(typeof self !== 'undefined' ? self : this);
