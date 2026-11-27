/**
 * Typed bindings for the Zig PNG codec compiled to wasm32-freestanding.
 * The public functions match `typings/api.d.ts`.
 */

import { readFileSync } from 'fs';
import { join } from 'path';
import type {
  IDecodedPng,
  IDecodePngOptions,
  IEncodedPng,
  IImage32,
  IImage64,
  IPngChunk,
  IPngDetails,
  IPngPalette,
  PngMetadata,
} from '../typings/api';
import type { IEncodePngOptions } from '../typings/api';

export class DecodeError extends Error {
  partiallyDecodedImage: Partial<IDecodedPng<IImage32 | IImage64>> = {};
  constructor(message: string, public offset: number) {
    super(message);
    this.name = 'DecodeError';
  }
}

export class DecodeWarning extends Error {
  constructor(message: string, public offset: number) {
    super(message);
    this.name = 'DecodeWarning';
  }
}

export class EncodeError extends Error {
  constructor(message: string, public offset: number) {
    super(message);
    this.name = 'EncodeError';
  }
}

export class EncodeWarning extends Error {
  constructor(message: string, public offset: number) {
    super(message);
    this.name = 'EncodeWarning';
  }
}

export enum ColorType {
  Grayscale = 0,
  Truecolor = 2,
  Indexed = 3,
  GrayscaleAndAlpha = 4,
  TruecolorAndAlpha = 6,
}

export enum InterlaceMethod {
  None = 0,
  Adam7 = 1,
}

export const KnownChunkTypes = {
  IHDR: 'IHDR',
  PLTE: 'PLTE',
  IDAT: 'IDAT',
  IEND: 'IEND',
  bKGD: 'bKGD',
  cHRM: 'cHRM',
  eXIf: 'eXIf',
  gAMA: 'gAMA',
  hIST: 'hIST',
  iCCP: 'iCCP',
  iTXt: 'iTXt',
  oFFs: 'oFFs',
  pCAL: 'pCAL',
  pHYs: 'pHYs',
  sBIT: 'sBIT',
  sCAL: 'sCAL',
  sPLT: 'sPLT',
  sRGB: 'sRGB',
  sTER: 'sTER',
  tEXt: 'tEXt',
  tIME: 'tIME',
  tRNS: 'tRNS',
  zTXt: 'zTXt',
} as const;

export enum RenderingIntent {
  Perceptual = 0,
  RelativeColorimetric = 1,
  Saturation = 2,
  AbsoluteColorimetric = 3,
}

export interface IEncodePngOptionsInternal extends IEncodePngOptions {
  filterPattern?: number[];
}

const CHUNK_BITS: Record<string, number> = {
  bKGD: 1 << 0,
  cHRM: 1 << 1,
  eXIf: 1 << 2,
  gAMA: 1 << 3,
  hIST: 1 << 4,
  iCCP: 1 << 5,
  iTXt: 1 << 6,
  tIME: 1 << 7,
  oFFs: 1 << 8,
  pCAL: 1 << 9,
  pHYs: 1 << 10,
  sBIT: 1 << 11,
  sCAL: 1 << 12,
  sPLT: 1 << 13,
  sRGB: 1 << 14,
  sTER: 1 << 15,
  tEXt: 1 << 16,
  zTXt: 1 << 17,
};

interface PngExports {
  memory: WebAssembly.Memory;
  alloc(len: number): number;
  dealloc(ptr: number, len: number): void;
  result_ptr(): number;
  result_len(): number;
  crc32(ptr: number, len: number): number;
  crc_table_ptr(): number;
  check_signature(ptr: number, len: number): void;
  decode_png(ptr: number, len: number, force32: number, strict: number, mask: number): void;
  encode_png(optPtr: number, optLen: number, pixPtr: number, pixLen: number): void;
}

class Palette implements IPngPalette {
  readonly size: number;
  private readonly rgb: Uint8Array;

  constructor(rgb: Uint8Array) {
    this.rgb = rgb;
    this.size = rgb.length / 3;
  }

  getRgb(colorIndex: number): Uint8Array {
    if (colorIndex < 0 || colorIndex >= this.size) {
      throw new Error(`Palette does not contain color index "${colorIndex}"`);
    }
    return this.rgb.subarray(colorIndex * 3, colorIndex * 3 + 3);
  }
}

class Reader {
  private offset = 0;

  constructor(private readonly source: Uint8Array) {}

  private view(): DataView {
    return new DataView(this.source.buffer, this.source.byteOffset, this.source.byteLength);
  }

  u8(): number {
    const value = this.source[this.offset];
    this.offset += 1;
    return value;
  }

  u16(): number {
    const value = this.view().getUint16(this.offset, true);
    this.offset += 2;
    return value;
  }

  u32(): number {
    const value = this.view().getUint32(this.offset, true);
    this.offset += 4;
    return value;
  }

  i32(): number {
    const value = this.view().getInt32(this.offset, true);
    this.offset += 4;
    return value;
  }

  f64(): number {
    const nan = this.u8();
    const value = this.view().getFloat64(this.offset, true);
    this.offset += 8;
    return nan ? Number.NaN : value;
  }

  text(): string {
    const len = this.u32();
    const bytes = this.source.subarray(this.offset, this.offset + len);
    this.offset += len;
    return new TextDecoder().decode(bytes);
  }

  bytes(len: number): Uint8Array {
    const value = this.source.slice(this.offset, this.offset + len);
    this.offset += len;
    return value;
  }
}

class Writer {
  private readonly parts: Uint8Array[] = [];

  u8(value: number): void {
    this.parts.push(Uint8Array.of(value & 0xff));
  }

  i32(value: number): void {
    const bytes = new Uint8Array(4);
    new DataView(bytes.buffer).setInt32(0, value, true);
    this.parts.push(bytes);
  }

  bytes(value: Uint8Array): void {
    this.i32(value.length);
    this.parts.push(value);
  }

  finish(): Uint8Array {
    const len = this.parts.reduce((sum, part) => sum + part.length, 0);
    const out = new Uint8Array(len);
    let offset = 0;
    for (const part of this.parts) {
      out.set(part, offset);
      offset += part.length;
    }
    return out;
  }
}

let wasmPromise: Promise<PngExports> | undefined;

function loadWasm(): Promise<PngExports> {
  if (!wasmPromise) {
    const bytes = readFileSync(join(__dirname, '../../zig-out/png.wasm'));
    wasmPromise = WebAssembly.instantiate(bytes, {}).then(({ instance }) => instance.exports as unknown as PngExports);
  }
  return wasmPromise;
}

function memoryBytes(wasm: PngExports, ptr: number, len: number): Uint8Array {
  return new Uint8Array(wasm.memory.buffer, ptr, len);
}

function copyIn(wasm: PngExports, bytes: Uint8Array): number {
  if (bytes.length === 0) return 0;
  const ptr = wasm.alloc(bytes.length);
  if (bytes.length > 0 && ptr === 0) throw new Error('Out of memory');
  memoryBytes(wasm, ptr, bytes.length).set(bytes);
  return ptr;
}

function takeResult(wasm: PngExports): Uint8Array {
  const ptr = wasm.result_ptr() >>> 0;
  const len = wasm.result_len() >>> 0;
  return new Uint8Array(memoryBytes(wasm, ptr, len));
}

function callWith(wasm: PngExports, bytes: Uint8Array, invoke: (ptr: number) => void): Uint8Array {
  const ptr = copyIn(wasm, bytes);
  try {
    invoke(ptr);
    return takeResult(wasm).slice();
  } finally {
    if (bytes.length > 0) wasm.dealloc(ptr, bytes.length);
  }
}

function chunkMask(options: { parseChunkTypes?: readonly string[] | '*' } | undefined): number {
  const requested = options?.parseChunkTypes;
  if (!requested) return 0;
  if (requested === '*') return 0xffffffff;
  let mask = 0;
  for (const type of requested) mask |= CHUNK_BITS[type] ?? 0;
  return mask >>> 0;
}

function readDetails(reader: Reader): IPngDetails | undefined {
  if (reader.u8() === 0) return undefined;
  return {
    width: reader.u32(),
    height: reader.u32(),
    bitDepth: reader.u8() as IPngDetails['bitDepth'],
    colorType: reader.u8() as IPngDetails['colorType'],
    interlaceMethod: reader.u8(),
  };
}

function readImage(reader: Reader): IImage32 | IImage64 | undefined {
  if (reader.u8() === 0) return undefined;
  const sample = reader.u8();
  const width = reader.u32();
  const height = reader.u32();
  const bytes = reader.bytes(reader.u32());
  if (sample === 2) {
    const data = new Uint16Array(bytes.buffer, bytes.byteOffset, bytes.byteLength / 2);
    return { data: new Uint16Array(data), width, height };
  }
  return { data: bytes, width, height };
}

function readChunks(reader: Reader): IPngChunk[] | undefined {
  if (reader.u8() === 0) return undefined;
  const count = reader.u32();
  const chunks: IPngChunk[] = [];
  for (let i = 0; i < count; i++) {
    chunks.push({
      offset: reader.u32(),
      dataLength: reader.u32(),
      type: new TextDecoder().decode(reader.bytes(4)),
      isAncillary: reader.u8() !== 0,
      isPrivate: reader.u8() !== 0,
      isSafeToCopy: reader.u8() !== 0,
    });
  }
  return chunks;
}

function readWarnings(reader: Reader, ctor: typeof DecodeWarning | typeof EncodeWarning): DecodeWarning[] | EncodeWarning[] {
  const count = reader.u32();
  const warnings = [];
  for (let i = 0; i < count; i++) {
    const offset = reader.i32();
    const message = reader.text();
    warnings.push(new ctor(message, offset));
  }
  return warnings;
}

function readStrings(reader: Reader): string[] {
  const count = reader.u32();
  const values: string[] = [];
  for (let i = 0; i < count; i++) values.push(reader.text());
  return values;
}

const EQUATIONS = ['linear-mapping', 'base-e exponential mapping', 'arbitrary-base exponential mapping', 'hyperbolic mapping'] as const;
const STEREO = ['cross-fuse', 'diverging-fuse'] as const;

function readMetadata(reader: Reader): PngMetadata[] {
  const count = reader.u32();
  const metadata: PngMetadata[] = [];
  for (let i = 0; i < count; i++) {
    switch (reader.u8()) {
      case 1:
        metadata.push({ type: 'bKGD', color: reader.u16() });
        break;
      case 2:
        metadata.push({ type: 'bKGD', color: [reader.u16(), reader.u16(), reader.u16()] });
        break;
      case 3:
        metadata.push({ type: 'bKGD', color: reader.u8() });
        break;
      case 4: {
        const values = [reader.f64(), reader.f64(), reader.f64(), reader.f64(), reader.f64(), reader.f64(), reader.f64(), reader.f64()];
        metadata.push({
          type: 'cHRM',
          whitePoint: { x: values[0], y: values[1] },
          red: { x: values[2], y: values[3] },
          green: { x: values[4], y: values[5] },
          blue: { x: values[6], y: values[7] },
        });
        break;
      }
      case 5:
        metadata.push({ type: 'zTXt', keyword: reader.text(), text: reader.text() });
        break;
      case 6:
        metadata.push({ type: 'iCCP', name: reader.text(), data: reader.bytes(reader.u32()) });
        break;
      case 7: {
        const bytes = reader.bytes(reader.u32());
        metadata.push({ type: 'eXIf', value: bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) });
        break;
      }
      case 8:
        metadata.push({ type: 'gAMA', value: reader.f64() });
        break;
      case 9: {
        const frequency = [];
        const n = reader.u32();
        for (let j = 0; j < n; j++) frequency.push(reader.u16());
        metadata.push({ type: 'hIST', frequency });
        break;
      }
      case 10:
        metadata.push({
          type: 'sTER',
          layoutMode: STEREO[reader.u8()] ?? 'cross-fuse',
          subimageWidth: reader.u32(),
          padding: reader.u32(),
        });
        break;
      case 11:
        metadata.push({
          type: 'iTXt',
          keyword: reader.text(),
          languageTag: reader.text(),
          translatedKeyword: reader.text(),
          text: reader.text(),
        });
        break;
      case 12: {
        const year = reader.u16();
        metadata.push({
          type: 'tIME',
          value: new Date(Date.UTC(year, reader.u8() - 1, reader.u8(), reader.u8(), reader.u8(), reader.u8())),
        });
        break;
      }
      case 13:
        metadata.push({
          type: 'oFFs',
          offset: { x: reader.i32(), y: reader.i32() },
          unitType: reader.u8() === 1 ? 'micrometer' : 'pixel',
        });
        break;
      case 14:
        metadata.push({
          type: 'pHYs',
          pixelsPerUnit: { x: reader.u32(), y: reader.u32() },
          unitType: reader.u8() === 1 ? 'meter' : 'unknown',
        });
        break;
      case 15:
        metadata.push({
          type: 'sCAL',
          pixelsPerUnit: { x: reader.f64(), y: reader.f64() },
          unitType: reader.u8() === 1 ? 'radian' : 'meter',
        });
        break;
      case 16: {
        const n = reader.u8();
        const values = Array.from(reader.bytes(n));
        metadata.push({ type: 'sBIT', value: n === 1 ? values[0] : values });
        break;
      }
      case 17:
        metadata.push({ type: 'sRGB', renderingIntent: reader.u8() });
        break;
      case 18: {
        const name = reader.text();
        const sampleDepth = reader.u8();
        const entries = [];
        const n = reader.u32();
        for (let j = 0; j < n; j++) {
          entries.push({
            red: reader.u16(),
            green: reader.u16(),
            blue: reader.u16(),
            alpha: reader.u16(),
            frequency: reader.u16(),
          });
        }
        metadata.push({ type: 'sPLT', name, sampleDepth, entries });
        break;
      }
      case 19:
        metadata.push({ type: 'tEXt', keyword: reader.text(), text: reader.text() });
        break;
      case 20:
        metadata.push({ type: 'tRNS', transparency: reader.u16() });
        break;
      case 21:
        metadata.push({ type: 'tRNS', transparency: [reader.u16(), reader.u16(), reader.u16()] });
        break;
      case 22:
        metadata.push({ type: 'tRNS', transparency: Array.from(reader.bytes(reader.u32())) });
        break;
      case 23:
        metadata.push({
          type: 'pCAL',
          calibrationName: reader.text(),
          x0: reader.i32(),
          x1: reader.i32(),
          equationType: EQUATIONS[reader.u8()] ?? 'linear-mapping',
          unitName: reader.text(),
          params: Array.from({ length: reader.u32() }, () => reader.f64()),
        });
        break;
      default:
        throw new Error('Unknown metadata tag');
    }
  }
  return metadata;
}

function decodeResult(bytes: Uint8Array): IDecodedPng<IImage32 | IImage64> {
  const reader = new Reader(bytes);
  const status = reader.u32();
  const offset = reader.i32();
  const message = reader.text();
  const details = readDetails(reader);
  const image = readImage(reader);
  const rawChunks = readChunks(reader);
  const warnings = readWarnings(reader, DecodeWarning) as DecodeWarning[];
  const info = readStrings(reader);
  const palette = reader.u8() === 0 ? undefined : new Palette(reader.bytes(reader.u32() * 3));
  const metadata = readMetadata(reader);
  if (status === 1) {
    const error = new DecodeError(message, offset);
    error.partiallyDecodedImage = { details, info, metadata, rawChunks, warnings };
    throw error;
  }
  if (status === 2) throw new DecodeWarning(message, offset);
  if (status !== 0 || !image || !details || !rawChunks) throw new Error(message || 'Decode failed');
  return { image, details, palette, metadata, rawChunks, warnings, info };
}

function encodeResult(bytes: Uint8Array): IEncodedPng {
  const reader = new Reader(bytes);
  const status = reader.u32();
  const offset = reader.i32();
  const message = reader.text();
  const data = reader.bytes(reader.u32());
  const warnings = readWarnings(reader, EncodeWarning) as EncodeWarning[];
  const info = readStrings(reader);
  if (status === 3) throw new EncodeError(message, offset);
  if (status === 4) throw new EncodeWarning(message, offset);
  if (status !== 0) throw new Error(message || 'Encode failed');
  return { data, warnings, info };
}

function bytesOf(data: ArrayBufferView): Uint8Array {
  return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
}

export async function decodePng(data: Readonly<Uint8Array>, options?: Omit<IDecodePngOptions, 'parseChunkTypes'> & { parseChunkTypes?: readonly string[] | '*' }): Promise<IDecodedPng<IImage32 | IImage64>> {
  const wasm = await loadWasm();
  const input = bytesOf(data);
  const result = callWith(wasm, input, (ptr) => {
    wasm.decode_png(ptr, input.length, options?.force32 ? 1 : 0, options?.strictMode ? 1 : 0, chunkMask(options));
  });
  return decodeResult(result);
}

export async function encodePng(data: Readonly<IImage32> | Readonly<IImage64>, options?: IEncodePngOptionsInternal): Promise<IEncodedPng> {
  const wasm = await loadWasm();
  const pixels = bytesOf(data.data);
  const is16 = data.data instanceof Uint16Array;
  const writer = new Writer();
  writer.i32(options?.colorType === undefined ? -1 : options.colorType);
  writer.u8(options?.strictMode ? 1 : 0);
  writer.u8(is16 ? 1 : 0);
  writer.i32(data.width);
  writer.i32(data.height);
  if (options?.ancillaryChunks === undefined) {
    writer.i32(-1);
  } else {
    writer.i32(options.ancillaryChunks.length);
    const encoder = new TextEncoder();
    for (const chunk of options.ancillaryChunks) {
      writer.bytes(encoder.encode(chunk.keyword));
      writer.bytes(encoder.encode(chunk.text));
    }
  }
  const pattern = options?.filterPattern;
  writer.u8(pattern ? 1 : 0);
  writer.bytes(Uint8Array.from(pattern ?? []));
  const encodedOptions = writer.finish();
  const optPtr = copyIn(wasm, encodedOptions);
  const pixPtr = copyIn(wasm, pixels);
  try {
    wasm.encode_png(optPtr, encodedOptions.length, pixPtr, pixels.length);
    return encodeResult(takeResult(wasm).slice());
  } finally {
    if (encodedOptions.length > 0) wasm.dealloc(optPtr, encodedOptions.length);
    if (pixels.length > 0) wasm.dealloc(pixPtr, pixels.length);
  }
}

export function verifyPngSignature(ctx: { view: DataView; [extra: string]: any }): void {
  const wasm = wasmSync();
  const input = new Uint8Array(ctx.view.buffer, ctx.view.byteOffset, ctx.view.byteLength);
  const result = callWith(wasm, input, (ptr) => wasm.check_signature(ptr, input.length));
  const reader = new Reader(result);
  const status = reader.u32();
  reader.i32();
  const message = reader.text();
  if (status !== 0) throw new Error(message);
}

export function crc32(view: DataView, offset: number, length: number): number {
  const wasm = wasmSync();
  const input = new Uint8Array(view.buffer, view.byteOffset + offset, length);
  const ptr = copyIn(wasm, input);
  try {
    return wasm.crc32(ptr, input.length) >>> 0;
  } finally {
    if (input.length > 0) wasm.dealloc(ptr, input.length);
  }
}

export function getCrcTable(): number[] {
  const wasm = wasmSync();
  const ptr = wasm.crc_table_ptr() >>> 0;
  return Array.from(new Uint32Array(wasm.memory.buffer, ptr, 256));
}

export function encodeChunk(): Uint8Array {
  const wasm = wasmSync();
  const writer = new Writer();
  writer.i32(2);
  writer.u8(0);
  writer.u8(0);
  writer.i32(1);
  writer.i32(1);
  writer.i32(0);
  writer.u8(0);
  writer.bytes(new Uint8Array());
  const options = writer.finish();
  const pixel = Uint8Array.of(0, 0, 0, 255);
  const optPtr = copyIn(wasm, options);
  const pixPtr = copyIn(wasm, pixel);
  try {
    wasm.encode_png(optPtr, options.length, pixPtr, pixel.length);
    const png = encodeResult(takeResult(wasm).slice()).data;
    return png.subarray(png.length - 12);
  } finally {
    wasm.dealloc(optPtr, options.length);
    wasm.dealloc(pixPtr, pixel.length);
  }
}

let wasmSyncValue: PngExports | undefined;

function wasmSync(): PngExports {
  if (!wasmSyncValue) {
    const bytes = readFileSync(join(__dirname, '../../zig-out/png.wasm'));
    wasmSyncValue = new WebAssembly.Instance(new WebAssembly.Module(bytes), {}).exports as unknown as PngExports;
    wasmPromise = Promise.resolve(wasmSyncValue);
  }
  return wasmSyncValue;
}
