// Runs the chip off the page's main thread.
// Copyright the Wattstone authors. Apache License 2.0.
'use strict';
importScripts('fpu.js', 'wattstone.js', 'boot.js', 'iso.js', 'dist/blobs.js');

let machine = null, iso = null, generation = 0, out = [];
let schedule;
{
  const channel = new MessageChannel();
  let next = null;
  channel.port1.onmessage = () => next && next();
  schedule = (fn, ms) => { if (ms) setTimeout(fn, ms); else { next = fn; channel.port2.postMessage(0); } };
}

const blob = (name) => Uint8Array.from(atob(self.WattstoneBlobs[name]), (c) => c.charCodeAt(0));
const fileBytes = (file) => new Uint8Array(new FileReaderSync().readAsArrayBuffer(file));
const reader = (file) => ({ size: file.size, read: (o, n) => fileBytes(file.slice(o, o + n)) });

let setup = 0, seen = '';
// "Firmware setup": stop U-Boot's countdown, then open its UEFI menu.
function watch() {
  if (!setup) return;
  seen = (seen + String.fromCharCode(...out)).slice(-400);
  if (setup === 1 && seen.includes('Hit any key')) { machine.input([0x20]); setup = 2; seen = ''; }
  else if (setup === 2 && seen.includes('=> ')) { machine.input(new TextEncoder().encode('eficonfig\r')); setup = 0; }
}

function flush() {
  watch();
  if (out.length) postMessage({ type: 'out', bytes: Uint8Array.from(out) });
  out = [];
}

const SCREEN = { width: 1024, height: 768 };
let frameSum = null, frameAt = 0;
// Send the screen to the page when it has changed (XRGB8888 to RGBA).
function frame(m) {
  const fb = m.framebuffer;
  if (!fb) return;
  const src = new Uint32Array(m.ram8.buffer, fb.address - Wattstone.RAM_BASE, fb.width * fb.height);
  let sum = 0;
  for (let i = 0; i < src.length; i++) sum = (Math.imul(sum, 31) + src[i]) | 0;
  if (sum === frameSum) return;
  frameSum = sum;
  const out = new Uint32Array(src.length);
  for (let i = 0; i < src.length; i++) {
    const v = src[i];
    out[i] = 0xFF000000 | (v & 0xFF) << 16 | v & 0xFF00 | v >>> 16 & 0xFF;
  }
  postMessage({ type: 'frame', width: fb.width, height: fb.height, pixels: out.buffer }, [out.buffer]);
}

function create(ramMB, disk) {
  machine = null;                          // let the old memory be freed
  machine = new Wattstone.Machine({
    ramSize: ramMB * 1048576,
    disk,
    pagedTick: 1 / 8,
    output: (c) => out.push(c),
    onExit: (code) => { flush(); postMessage({ type: 'exit', code }); },
    onTestInput: () => machine.input([0x6F, 0x6B, 0x0A]),
  });
  return machine;
}

function start() {
  const mine = ++generation, m = machine;
  frameSum = null;
  let last = performance.now(), report = last, lastCount = 0;
  const began = last;
  const tick = () => {
    if (mine !== generation || m.halted) return;
    let now = performance.now();
    if (m.waiting) m.sleep(Math.round((now - last) * 50000));   // 50 MHz timer
    last = now;
    try {
      const stop = now + 25;
      do m.run(100000); while (!m.waiting && !m.halted && performance.now() < stop);
    } catch (e) {
      flush();
      postMessage({ type: 'error', message: `The simulator stopped: ${e.message}` });
      return;
    }
    flush();
    now = performance.now();
    if (now - frameAt > 100) { frame(m); frameAt = now; }
    if (!m.halted && now - report > 500) {
      postMessage({ type: 'status', instret: m.instret, mips: (m.instret - lastCount) / (now - report) / 1000,
                    idle: m.waiting, seconds: (now - began) / 1000 });
      report = now; lastCount = m.instret;
    }
    if (!m.halted) schedule(tick, m.waiting ? 10 : 0);
  };
  tick();
}

async function inspect(file) {
  iso = null;
  const head = fileBytes(file.slice(0, 4096));
  const source = reader(file);
  const found = await WattstoneIso.inspectIso({ size: file.size, read: async (o, n) => source.read(o, n) });
  if (found) {
    iso = { file, found };
    return { type: 'iso', files: found.files.length, arches: found.arches,
             kernels: found.kernels.map((k) => ({ path: k.file.path, size: k.file.size, arch: k.arch,
                                                  initrd: k.initrd && k.initrd.path, cmdline: k.cmdline })) };
  }
  let id = WattstoneBoot.identify(head);
  if ((id.kind === 'gzip' || id.kind === 'zboot') && file.size < 256 << 20) {
    try { id = WattstoneBoot.identify(await WattstoneBoot.unwrapKernel(fileBytes(file))); } catch (e) { /* shown at boot */ }
  }
  return { type: 'file', kind: id.kind, arch: id.arch };
}

async function boot(request) {
  generation++;
  out = [];
  setup = request.setup ? 1 : 0; seen = '';
  if (request.mode === 'selftest') {
    create(16, null).load(blob('firmware'), 0x80000000);
  } else if (request.mode === 'sbi') {
    WattstoneBoot.loadSystem(create(64, null), { opensbi: blob('opensbi'), kernel: blob('payload') });
  } else if (request.mode === 'uefi') {
    const disk = request.disk && reader(request.disk);
    WattstoneBoot.loadSystem(create(request.ram, disk), { opensbi: blob('opensbi'),
      kernel: fileBytes(request.firmware), cmdline: 'console=ttyS0,115200 earlycon', disk: !!disk, screen: SCREEN });
  } else {
    let kernel, initrd = null, disk = null;
    if (request.mode === 'iso') {
      if (!iso) throw new Error('Choose the ISO again.');
      const entry = iso.found.kernels[request.index];
      const read = (f) => iso.found.read(f);
      kernel = await read(entry.file);
      if (entry.initrd) initrd = await read(entry.initrd);
      disk = reader(iso.file);
    } else {
      kernel = fileBytes(request.kernel);
      if (request.initrd) initrd = fileBytes(request.initrd);
    }
    kernel = await WattstoneBoot.unwrapKernel(kernel);
    const id = WattstoneBoot.identify(kernel);
    if (id.arch !== 'riscv64')
      throw new Error(`That is not a 64-bit RISC-V kernel${id.arch ? ` (it is for ${id.arch})` : ''}.`);
    WattstoneBoot.loadSystem(create(request.ram, disk),
      { opensbi: blob('opensbi'), kernel, initrd, cmdline: request.cmdline, disk: !!disk, screen: SCREEN });
  }
  postMessage({ type: 'running', screen: !!machine.framebuffer });
  start();
}

onmessage = async ({ data }) => {
  try {
    if (data.type === 'inspect') postMessage({ type: 'inspected', result: await inspect(data.file) });
    else if (data.type === 'boot') await boot(data);
    else if (data.type === 'input' && machine) machine.input(data.bytes);
    else if (data.type === 'key' && machine) {
      // Until a driver runs the keyboard (firmware, boot menu), type on the serial port.
      if (machine.keyboard.status & 4) machine.key(data.code, data.down);
      else if (data.down && data.text) machine.input(new TextEncoder().encode(data.text));
    }
    else if (data.type === 'pointer' && machine) machine.pointerMove(data.x, data.y);
    else if (data.type === 'button' && machine) machine.button(data.n, data.down);
    else if (data.type === 'wheel' && machine) machine.wheel(data.clicks);
    else if (data.type === 'stop') { generation++; flush(); postMessage({ type: 'stopped' }); }
  } catch (e) {
    postMessage({ type: 'error', message: e.message });
  }
};
