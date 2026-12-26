// Read an ISO 9660 image (with Rock Ridge or Joliet names) and find what can
// be booted from it. `source` is { size, read(offset, length) -> Promise }.
// Copyright the Wattstone authors. Apache License 2.0.
(function (root) {
'use strict';
const Boot = typeof module !== 'undefined' && module.exports ? require('./boot.js') : root.WattstoneBoot;

const SECTOR = 2048;
const le32 = (b, o) => (b[o] | b[o + 1] << 8 | b[o + 2] << 16 | b[o + 3] << 24) >>> 0;
const latin = (b) => String.fromCharCode(...b);
const ucs2 = (b) => { let s = ''; for (let i = 0; i + 1 < b.length; i += 2) s += String.fromCharCode(b[i] << 8 | b[i + 1]); return s; };

// Rock Ridge long name from a directory record's system-use area.
function rockRidgeName(use) {
  let name = '';
  for (let p = 0; p + 4 <= use.length && use[p + 2] >= 4; p += use[p + 2])
    if (use[p] === 0x4E && use[p + 1] === 0x4D) name += latin(use.subarray(p + 5, p + use[p + 2]));
  return name;
}

async function listIso(source) {
  let primary = null, joliet = null;
  for (let n = 16; n < 32; n++) {
    const d = await source.read(n * SECTOR, SECTOR);
    if (d.length < SECTOR || latin(d.subarray(1, 6)) !== 'CD001') break;
    if (d[0] === 1) primary = d;
    if (d[0] === 2 && d[88] === 0x25 && d[89] === 0x2F) joliet = d;
    if (d[0] === 255) break;
  }
  if (!primary) return null;                // not an ISO

  const walk = async (volume, unicode) => {
    const files = [], seen = new Set();
    let rockRidge = false;
    const queue = [{ path: '', lba: le32(volume, 158), size: le32(volume, 166), depth: 0 }];
    while (queue.length && files.length < 50000) {
      const dir = queue.shift();
      if (seen.has(dir.lba) || dir.depth > 12) continue;
      seen.add(dir.lba);
      const data = await source.read(dir.lba * SECTOR, Math.min(dir.size, 4 << 20));
      for (let p = 0; p < data.length;) {
        const len = data[p];
        if (!len) { p = (Math.floor(p / SECTOR) + 1) * SECTOR; continue; }
        const nameLength = data[p + 32], id = data.subarray(p + 33, p + 33 + nameLength);
        const isDir = !!(data[p + 25] & 2);
        if (!(nameLength === 1 && id[0] <= 1)) {
          const long = rockRidgeName(data.subarray(p + 33 + nameLength + (nameLength % 2 ? 0 : 1), p + len));
          if (long) rockRidge = true;
          const name = long || (unicode ? ucs2(id) : latin(id)).replace(/;\d+$/, '').replace(/\.$/, '');
          const entry = { path: `${dir.path}/${name}`, lba: le32(data, p + 2), size: le32(data, p + 10) };
          if (isDir) queue.push({ ...entry, depth: dir.depth + 1 });
          else files.push(entry);
        }
        p += len;
      }
    }
    return { files, rockRidge };
  };

  const plain = await walk(primary, false);
  if (plain.rockRidge || !joliet) return plain.files;
  return (await walk(joliet, true)).files;
}

// Look through an ISO for kernels, initial RAM disks and boot command lines.
async function inspectIso(source) {
  const files = await listIso(source);
  if (!files) return null;
  const read = (f, length = f.size) => source.read(f.lba * SECTOR, Math.min(length, f.size));
  const find = (path) => files.find((f) => f.path.toLowerCase() === path.toLowerCase());
  const arches = new Set();
  const efiNames = { bootx64: 'x86-64', bootia32: 'x86', bootaa64: 'arm64', bootriscv64: 'riscv64' };
  for (const f of files) {
    const m = f.path.match(/\/efi\/boot\/(boot\w+)\.efi$/i);
    if (m && efiNames[m[1].toLowerCase()]) arches.add(efiNames[m[1].toLowerCase()]);
  }

  // Boot menu entries first: they say which initrd and options go together.
  const entries = [];
  for (const f of files.filter((f) => /\/(grub|extlinux|syslinux|isolinux)[^/]*\.(cfg|conf)$/i.test(f.path)).slice(0, 8)) {
    const text = new TextDecoder().decode(await read(f, 1 << 20));
    let entry = null;
    for (const line of text.split('\n')) {
      const m = line.trim().match(/^(linux|linuxefi|kernel|initrd|initrdefi|append)\s+(.*)$/i);
      if (!m) continue;
      const key = m[1].toLowerCase(), words = m[2].trim().split(/\s+/);
      if (key.startsWith('initrd')) { if (entry) entry.initrd = words[0]; }
      else if (key === 'append') { if (entry) entry.cmdline = words.filter((w) => !w.startsWith('initrd=')).join(' '); }
      else entries.push(entry = { kernel: words[0], initrd: null, cmdline: words.slice(1).join(' ') });
    }
  }
  // Then anything that looks like a kernel by name.
  const initrds = files.filter((f) => /\/(initrd|initramfs)[^/]*$/i.test(f.path));
  for (const f of files.filter((f) => /\/(vmlinu[xz]|linux|image)([-.][^/]*)?$/i.test(f.path)))
    if (!entries.some((e) => find(e.kernel) === f)) entries.push({ kernel: f.path, initrd: initrds[0]?.path || null, cmdline: '' });

  const kernels = [];
  for (const e of entries) {
    const file = find(e.kernel);
    if (!file || kernels.some((k) => k.file === file && k.cmdline === e.cmdline)) continue;
    let head = await read(file, 4096), id = Boot.identify(head);
    if ((id.kind === 'gzip' || id.kind === 'zboot') && file.size < 128 << 20) {
      try { id = Boot.identify(await Boot.unwrapKernel(await read(file))); } catch { /* reported at boot */ }
    }
    if (id.arch) arches.add(id.arch);
    kernels.push({ file, arch: id.arch, initrd: e.initrd ? find(e.initrd) || null : null, cmdline: e.cmdline });
    if (kernels.length >= 12) break;
  }
  return { files, arches: [...arches], kernels, read };
}

const api = { listIso, inspectIso };
if (typeof module !== 'undefined' && module.exports) module.exports = api;
else root.WattstoneIso = api;
})(typeof self !== 'undefined' ? self : this);
