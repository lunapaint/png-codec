import { readFileSync, readdirSync, writeFileSync } from 'fs';
import { performance } from 'node:perf_hooks';
import { join } from 'path';
import { createHash } from 'crypto';

const repo = join(import.meta.dirname, '../..');
const ts = await import(join(repo, 'out-dev/public/png.js'));
const zig = await import(join(repo, 'zig/out/web/png.js'));

const sink = { n: 0 };

function hashBytes(bytes) {
  sink.n += bytes.length;
  return createHash('sha1').update(bytes).digest('hex').slice(0, 12);
}

async function measure(fn) {
  await fn();
  let iterations = 1;
  let elapsed = 0;
  while (elapsed < 12 && iterations < 64) {
    const started = performance.now();
    for (let i = 0; i < iterations; i++) await fn();
    elapsed = performance.now() - started;
    if (elapsed < 12) iterations *= 2;
  }
  const samples = [];
  const sampleCount = elapsed > 250 ? 3 : 5;
  for (let sample = 0; sample < sampleCount; sample++) {
    const started = performance.now();
    for (let i = 0; i < iterations; i++) await fn();
    samples.push((performance.now() - started) / iterations);
  }
  samples.sort((a, b) => a - b);
  return { ms: samples[Math.floor(samples.length / 2)], iterations, samples };
}

function mulberry32(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
}

function makeImage(size, pattern, bits) {
  const count = size * size * 4;
  const data = bits === 16 ? new Uint16Array(count) : new Uint8Array(count);
  const max = bits === 16 ? 65535 : 255;
  const rand = mulberry32(size * 1000 + pattern.length + bits);
  for (let y = 0; y < size; y++) {
    for (let x = 0; x < size; x++) {
      const i = (y * size + x) * 4;
      if (pattern === 'flat') {
        data[i] = max;
        data[i + 3] = max;
      } else if (pattern === 'gradient') {
        data[i] = Math.round((x / Math.max(1, size - 1)) * max);
        data[i + 1] = Math.round((y / Math.max(1, size - 1)) * max);
        data[i + 2] = Math.round(((x + y) / Math.max(1, (size - 1) * 2)) * max);
        data[i + 3] = max;
      } else if (pattern === 'palette') {
        const band = (x >> 3) & 15;
        data[i] = (band * 17) & max;
        data[i + 1] = ((15 - band) * 17) & max;
        data[i + 2] = (band * 9) & max;
        data[i + 3] = max;
      } else {
        data[i] = rand() % (max + 1);
        data[i + 1] = rand() % (max + 1);
        data[i + 2] = rand() % (max + 1);
        data[i + 3] = max;
      }
    }
  }
  return { data, width: size, height: size };
}

function pixelHash(image) {
  const bytes = image.data instanceof Uint16Array
    ? Buffer.from(image.data.buffer, image.data.byteOffset, image.data.byteLength)
    : image.data;
  return hashBytes(bytes);
}

const rows = [];

async function timeDecode(name, bytes, group) {
  const tsDecoded = await ts.decodePng(bytes, { parseChunkTypes: '*' });
  const zigDecoded = await zig.decodePng(bytes, { parseChunkTypes: '*' });
  const same = pixelHash(tsDecoded.image) === pixelHash(zigDecoded.image)
    && tsDecoded.image.width === zigDecoded.image.width
    && tsDecoded.image.height === zigDecoded.image.height;
  const tsTime = await measure(async () => { sink.n += (await ts.decodePng(bytes, { parseChunkTypes: '*' })).image.data.length; });
  const zigTime = await measure(async () => { sink.n += (await zig.decodePng(bytes, { parseChunkTypes: '*' })).image.data.length; });
  rows.push({
    op: 'decode',
    group,
    name,
    pixels: tsDecoded.image.width * tsDecoded.image.height,
    width: tsDecoded.image.width,
    height: tsDecoded.image.height,
    bitDepth: tsDecoded.details.bitDepth,
    colorType: tsDecoded.details.colorType,
    interlace: tsDecoded.details.interlaceMethod,
    inputBytes: bytes.length,
    tsMs: tsTime.ms,
    zigMs: zigTime.ms,
    ratio: tsTime.ms / zigTime.ms,
    pixelsMatch: same,
  });
  console.log(`decode ${name}: ts ${tsTime.ms.toFixed(3)} ms, zig ${zigTime.ms.toFixed(3)} ms`);
}

async function timeEncode(name, image, bits) {
  const tsEncoded = await ts.encodePng(image);
  const zigEncoded = await zig.encodePng(image);
  const tsRound = await zig.decodePng(tsEncoded.data);
  const zigRound = await zig.decodePng(zigEncoded.data);
  const original = pixelHash(image);
  const tsTime = await measure(async () => { sink.n += (await ts.encodePng(image)).data.length; });
  const zigTime = await measure(async () => { sink.n += (await zig.encodePng(image)).data.length; });
  rows.push({
    op: 'encode',
    group: 'synthetic',
    name,
    pixels: image.width * image.height,
    width: image.width,
    height: image.height,
    bitDepth: bits,
    inputBytes: image.data.byteLength,
    tsBytes: tsEncoded.data.length,
    zigBytes: zigEncoded.data.length,
    tsMs: tsTime.ms,
    zigMs: zigTime.ms,
    ratio: tsTime.ms / zigTime.ms,
    tsRoundtrip: pixelHash(tsRound.image) === original,
    zigRoundtrip: pixelHash(zigRound.image) === original,
  });
  console.log(`encode ${name}: ts ${tsTime.ms.toFixed(3)} ms (${tsEncoded.data.length} B), zig ${zigTime.ms.toFixed(3)} ms (${zigEncoded.data.length} B)`);
}

const suiteDir = join(repo, 'test/pngsuite/png');
const suiteFiles = readdirSync(suiteDir).filter((name) => /^bas[in].*\.png$/.test(name)).sort();
for (const file of suiteFiles) {
  await timeDecode(file, readFileSync(join(suiteDir, file)), 'pngsuite');
}

for (const size of [32, 128, 512]) {
  for (const pattern of ['flat', 'gradient', 'palette', 'noise']) {
    const image = makeImage(size, pattern, 8);
    await timeEncode(`${size} ${pattern} 8-bit`, image, 8);
    const encoded = (await ts.encodePng(image)).data;
    await timeDecode(`${size} ${pattern} 8-bit`, encoded, 'synthetic');
  }
}
for (const size of [64, 256]) {
  const image = makeImage(size, 'noise', 16);
  await timeEncode(`${size} noise 16-bit`, image, 16);
  const encoded = (await ts.encodePng(image)).data;
  await timeDecode(`${size} noise 16-bit`, encoded, 'synthetic');
}
const largeFlat = makeImage(1024, 'flat', 8);
await timeEncode('1024 flat 8-bit', largeFlat, 8);
await timeDecode('1024 flat 8-bit', (await ts.encodePng(largeFlat)).data, 'synthetic');
const largeNoise = makeImage(1024, 'noise', 8);
await timeEncode('1024 noise 8-bit', largeNoise, 8);
await timeDecode('1024 noise 8-bit', (await ts.encodePng(largeNoise)).data, 'synthetic');

const results = {
  note: 'Median milliseconds of the public decodePng/encodePng APIs. TypeScript uses pako; Zig uses std.compress.flate. ratio is TypeScript time divided by Zig time.',
  sink: sink.n,
  rows,
};
writeFileSync(join(import.meta.dirname, '../bench-results.json'), JSON.stringify(results, null, 2));
console.log('wrote bench-results.json', rows.length, 'rows');
