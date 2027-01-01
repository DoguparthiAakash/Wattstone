// Save the whole machine to a file and carry on from it later.
// Layout: "WSSTATE1", header length (4 bytes, little endian), header (JSON),
// then the non-empty 64 KB pieces of RAM and the written pieces of the hard
// disk. Compressing the file is the caller's job. The CD is not included.
// Copyright the Wattstone authors. Apache License 2.0.
(function (root) {
'use strict';

const CHUNK = 65536;
const MAGIC = 'WSSTATE1';
const SCALARS = ['fcsr', 'pcLo', 'pcHi', 'priv', 'mstatus', 'mie', 'mipSoft', 'mideleg', 'medeleg', 'csr',
  'mcounteren', 'scounteren', 'msip', 'mtime', 'mtimecmp', 'instret', 'resValid', 'resLo', 'resHi',
  'waiting', 'halted', 'tick', 'framebuffer', 'x', 'fw'];
const DEVICES = ['plic', 'uart', 'gpu', 'npu', 'tpu', 'disk', 'hdd', 'keyboard', 'pointer'];
const LINKS = ['m', 'disk', 'output'];     // what a device is attached to, not its state
const TYPES = { Int32Array, Uint8Array, Uint16Array };

const pack = (key, v) => ArrayBuffer.isView(v) ? { typed: v.constructor.name, values: Array.from(v) } : v;
const unpack = (key, v) => v && v.typed ? TYPES[v.typed].from(v.values) : v;
const isZero = (words) => { for (let i = 0; i < words.length; i++) if (words[i]) return false; return true; };

// Returns the file as a list of byte arrays. They point into the machine, so
// use them before it runs again.
function save(machine) {
  const pieces = [], ram = [], disk = [];
  for (let n = 0; n * CHUNK < machine.ram8.length; n++) {
    const at = n * CHUNK, length = Math.min(CHUNK, machine.ram8.length - at);
    if (isZero(machine.ram32.subarray(at >> 2, (at + length) >> 2))) continue;
    ram.push(n);
    pieces.push(machine.ram8.subarray(at, at + length));
  }
  const hdd = machine.hdd.disk;
  if (hdd) for (const [n, chunk] of hdd.chunks) { disk.push(n); pieces.push(chunk); }
  const state = {};
  for (const name of SCALARS) state[name] = machine[name];
  const devices = {};
  for (const name of DEVICES)
    devices[name] = Object.fromEntries(Object.entries(machine[name]).filter(([k]) => !LINKS.includes(k)));
  devices.qpu = { state: machine.qpu.state };
  const header = new TextEncoder().encode(JSON.stringify({
    ramSize: machine.ram8.length, pagedTick: machine.pagedTick,
    cdSize: machine.disk.disk ? machine.disk.disk.size : 0,
    hddSize: hdd ? hdd.size : 0, hddBaseSize: hdd && hdd.base ? hdd.base.size : 0,
    ram, disk, state, devices }, pack));
  const start = new Uint8Array(12);
  start.set(new TextEncoder().encode(MAGIC));
  new DataView(start.buffer).setUint32(8, header.length, true);
  return [start, header, ...pieces];
}

// `read(n)` resolves to the next n bytes of the file. `create(header)` returns
// a new machine with the header's memory size and disks attached.
async function load(read, create) {
  const start = await read(12);
  if (String.fromCharCode(...start.subarray(0, 8)) !== MAGIC) throw new Error('This is not a saved Wattstone state.');
  const length = new DataView(start.buffer, start.byteOffset).getUint32(8, true);
  const header = JSON.parse(new TextDecoder().decode(await read(length)), unpack);
  const machine = create(header);
  for (const n of header.ram) {
    const at = n * CHUNK;
    machine.ram8.set(await read(Math.min(CHUNK, header.ramSize - at)), at);
  }
  for (const n of header.disk) machine.hdd.disk.chunks.set(n, (await read(CHUNK)).slice());
  for (const name of SCALARS) {
    if (name === 'x' || name === 'fw') machine[name].set(header.state[name]);
    else machine[name] = header.state[name];
  }
  for (const name of DEVICES) Object.assign(machine[name], header.devices[name]);
  if (header.devices.qpu) Object.assign(machine.qpu, header.devices.qpu);    // older states have none
  machine.flushCode();
  machine.flushTlb();
  machine.updateContext();
  return machine;
}

// A read(n) function over a ReadableStream of byte arrays.
function streamReader(stream) {
  const reader = stream.getReader();
  let held = new Uint8Array(0);
  return async (n) => {
    const out = new Uint8Array(n);
    for (let done = 0; done < n;) {
      if (!held.length) {
        const { value, done: ended } = await reader.read();
        if (ended) throw new Error('The saved state is cut short.');
        held = value;
      }
      const step = Math.min(held.length, n - done);
      out.set(held.subarray(0, step), done);
      held = held.subarray(step);
      done += step;
    }
    return out;
  };
}

// A hard disk on its own: "WSDISK01", the disk size (8 bytes), then for each
// non-empty 64 KB piece its number (4 bytes) and its bytes.
const DISK = 'WSDISK01';
function* saveDisk(disk) {
  const start = new Uint8Array(16), view = new DataView(start.buffer);
  start.set(new TextEncoder().encode(DISK));
  view.setUint32(8, disk.size % 4294967296, true); view.setUint32(12, disk.size / 4294967296, true);
  yield start;
  const last = Math.ceil(disk.size / CHUNK);
  for (let n = 0; n < last; n++) {
    if (!disk.chunks.has(n) && !(disk.base && n * CHUNK < disk.base.size)) continue;
    const chunk = disk.chunks.get(n) || disk.original(n);
    if (isZero(new Int32Array(chunk.buffer, chunk.byteOffset, CHUNK >> 2))) continue;
    const number = new Uint8Array(4);
    new DataView(number.buffer).setUint32(0, n, true);
    yield number;
    yield chunk;
  }
  yield new Uint8Array([255, 255, 255, 255]);
}

// `create(size)` returns an empty OverlayDisk to fill.
async function loadDisk(read, create) {
  const start = await read(16), view = new DataView(start.buffer, start.byteOffset);
  if (String.fromCharCode(...start.subarray(0, 8)) !== DISK) throw new Error('This is not a saved Wattstone disk.');
  const disk = create(view.getUint32(8, true) + view.getUint32(12, true) * 4294967296);
  for (;;) {
    const number = await read(4);
    const n = new DataView(number.buffer, number.byteOffset).getUint32(0, true);
    if (n === 0xFFFFFFFF) return disk;
    disk.chunks.set(n, (await read(CHUNK)).slice());
  }
}

const api = { save, load, saveDisk, loadDisk, streamReader };
if (typeof module !== 'undefined' && module.exports) module.exports = api;
else root.WattstoneSnapshot = api;
})(typeof self !== 'undefined' ? self : this);
