import { readFileSync, writeFileSync } from 'fs';
import { performance } from 'node:perf_hooks';
import { join } from 'path';

const repo = join(import.meta.dirname, '../..');
const zig = await import(join(repo, 'zig/out/web/png.js'));
const { instance } = await WebAssembly.instantiate(readFileSync(join(repo, 'zig/zig-out/png.wasm')));
const wasm = instance.exports;
let sink = 0;

function measure(fn) {
  fn();
  let iterations = 1;
  let elapsed = 0;
  while (elapsed < 12 && iterations < 32) {
    const started = performance.now();
    for (let i = 0; i < iterations; i++) fn();
    elapsed = performance.now() - started;
    if (elapsed < 12) iterations *= 2;
  }
  const samples = [];
  const sampleCount = elapsed > 200 ? 3 : 5;
  for (let sample = 0; sample < sampleCount; sample++) {
    const started = performance.now();
    for (let i = 0; i < iterations; i++) fn();
    samples.push((performance.now() - started) / iterations);
  }
  samples.sort((a, b) => a - b);
  return samples[Math.floor(samples.length / 2)];
}

function mem(ptr, len) {
  return new Uint8Array(wasm.memory.buffer, ptr >>> 0, len >>> 0);
}

function place(bytes) {
  const ptr = wasm.alloc(bytes.length) >>> 0;
  if (ptr === 0) throw new Error('alloc failed');
  mem(ptr, bytes.length).set(bytes);
  return ptr;
}

function touch(view) {
  sink += view.length + (view.length ? view[0] + view[view.length - 1] : 0);
}

function encodeOptions(width, height) {
  const bytes = new Uint8Array(4 + 1 + 1 + 4 + 4 + 4 + 1 + 4);
  const view = new DataView(bytes.buffer);
  let offset = 0;
  view.setInt32(offset, -1, true); offset += 4;
  bytes[offset++] = 0;
  bytes[offset++] = 0;
  view.setInt32(offset, width, true); offset += 4;
  view.setInt32(offset, height, true); offset += 4;
  view.setInt32(offset, -1, true); offset += 4;
  bytes[offset++] = 0;
  view.setInt32(offset, 0, true);
  return bytes;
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

function makePixels(size, pattern) {
  const data = new Uint8Array(size * size * 4);
  const rand = mulberry32(size + pattern.length);
  for (let i = 0; i < data.length; i += 4) {
    if (pattern === 'flat') {
      data[i] = 255;
      data[i + 3] = 255;
    } else {
      data[i] = rand() & 255;
      data[i + 1] = rand() & 255;
      data[i + 2] = rand() & 255;
      data[i + 3] = 255;
    }
  }
  return data;
}

const rows = [];

function record(op, name, bytes, copyMs, viewMs) {
  rows.push({
    op,
    name,
    bytes,
    copyMs,
    viewMs,
    copyOverheadMs: copyMs - viewMs,
  });
  console.log(`${op} ${name}: copy ${copyMs.toFixed(3)} ms, view ${viewMs.toFixed(3)} ms, overhead ${(copyMs - viewMs).toFixed(3)} ms`);
}

for (const size of [128, 512, 1024]) {
  for (const pattern of ['flat', 'noise']) {
    const pixels = makePixels(size, pattern);
    const options = encodeOptions(size, size);
    const optPtr = place(options);
    const png = (await zig.encodePng({ data: pixels, width: size, height: size })).data;

    const pngPtr = place(png);
    record('decode', `${size} ${pattern}`, png.length,
      measure(() => {
        const ptr = place(png);
        wasm.decode_png(ptr, png.length, 0, 0, 0);
        const out = mem(wasm.result_ptr(), wasm.result_len()).slice();
        touch(out);
        wasm.dealloc(ptr, png.length);
      }),
      measure(() => {
        wasm.decode_png(pngPtr, png.length, 0, 0, 0);
        touch(mem(wasm.result_ptr(), wasm.result_len()));
      }),
    );

    const pixPtr = place(pixels);
    record('encode', `${size} ${pattern}`, pixels.length,
      measure(() => {
        const ptr = place(pixels);
        wasm.encode_png(optPtr, options.length, ptr, pixels.length);
        const out = mem(wasm.result_ptr(), wasm.result_len()).slice();
        touch(out);
        wasm.dealloc(ptr, pixels.length);
      }),
      measure(() => {
        wasm.encode_png(optPtr, options.length, pixPtr, pixels.length);
        touch(mem(wasm.result_ptr(), wasm.result_len()));
      }),
    );
  }
}

writeFileSync(join(import.meta.dirname, '../bench-copy.json'), JSON.stringify({ sink, rows }, null, 2));
