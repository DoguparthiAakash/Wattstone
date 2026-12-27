// A .zip file holding one compressed entry: the form in which the page saves
// machine states and hard disks (the viewer only lets a few file types out).
// Sizes are limited to 4 GB.
// Copyright the Wattstone authors. Apache License 2.0.
(function (root) {
'use strict';

const TABLE = new Uint32Array(256).map((_, n) => {
  for (let k = 0; k < 8; k++) n = n & 1 ? 0xEDB88320 ^ (n >>> 1) : n >>> 1;
  return n >>> 0;
});

const record = (length, fields) => {
  const out = new Uint8Array(length), view = new DataView(out.buffer);
  for (const [at, size, value] of fields) size === 2 ? view.setUint16(at, value, true) : view.setUint32(at, value, true);
  return out;
};

// `chunks` is an iterable of byte arrays (or an async one). Resolves to a Blob.
async function zip(name, chunks) {
  let crc = 0xFFFFFFFF, size = 0;
  const source = (async function* () {
    for await (const chunk of chunks) {
      for (let i = 0; i < chunk.length; i++) crc = TABLE[(crc ^ chunk[i]) & 255] ^ (crc >>> 8);
      size += chunk.length;
      yield chunk;
    }
  })();
  const input = new ReadableStream({
    async pull(controller) {
      const { value, done } = await source.next();
      if (done) controller.close(); else controller.enqueue(value.slice());
    },
  });
  const data = await new Response(input.pipeThrough(new CompressionStream('deflate-raw'))).blob();
  if (size > 0xFFFFFFFF) throw new Error('This is too large to save (over 4 GB).');
  crc = (crc ^ 0xFFFFFFFF) >>> 0;
  const file = new TextEncoder().encode(name);
  // version 2.0, method 8 (deflate), date 1980-01-01
  const common = (at) => [[at, 2, 20], [at + 4, 2, 8], [at + 8, 2, 0x21], [at + 10, 4, crc],
    [at + 14, 4, data.size], [at + 18, 4, size], [at + 22, 2, file.length]];
  const local = record(30, [[0, 4, 0x04034B50], ...common(4)]);
  const central = record(46, [[0, 4, 0x02014B50], [4, 2, 20], ...common(6)]);
  const entries = 30 + file.length + data.size;
  const end = record(22, [[0, 4, 0x06054B50], [8, 2, 1], [10, 2, 1], [12, 4, 46 + file.length], [16, 4, entries]]);
  return new Blob([local, file, data, central, file, end]);
}

// The uncompressed bytes of a zip() file, as a stream.
async function unzip(blob) {
  const head = new DataView(await blob.slice(0, 30).arrayBuffer());
  if (head.byteLength < 30 || head.getUint32(0, true) !== 0x04034B50 || head.getUint16(8, true) !== 8)
    throw new Error('This is not a file saved by this page.');
  const from = 30 + head.getUint16(26, true) + head.getUint16(28, true);
  return blob.slice(from, from + head.getUint32(18, true)).stream().pipeThrough(new DecompressionStream('deflate-raw'));
}

const api = { zip, unzip };
if (typeof module !== 'undefined' && module.exports) module.exports = api;
else root.WattstoneZip = api;
})(typeof self !== 'undefined' ? self : this);
