//! PNG decoder. Chunk order, warnings, and messages match the TypeScript decoder.

const std = @import("std");
const crc = @import("crc.zig");
const idat = @import("idat.zig");
const wire = @import("wire.zig");
const zlib = @import("zlib.zig");

pub const bKGD: u32 = 1 << 0;
pub const cHRM: u32 = 1 << 1;
pub const eXIf: u32 = 1 << 2;
pub const gAMA: u32 = 1 << 3;
pub const hIST: u32 = 1 << 4;
pub const iCCP: u32 = 1 << 5;
pub const iTXt: u32 = 1 << 6;
pub const tIME: u32 = 1 << 7;
pub const oFFs: u32 = 1 << 8;
pub const pCAL: u32 = 1 << 9;
pub const pHYs: u32 = 1 << 10;
pub const sBIT: u32 = 1 << 11;
pub const sCAL: u32 = 1 << 12;
pub const sPLT: u32 = 1 << 13;
pub const sRGB: u32 = 1 << 14;
pub const sTER: u32 = 1 << 15;
pub const tEXt: u32 = 1 << 16;
pub const zTXt: u32 = 1 << 17;

const ihdr = chunkId("IHDR");
const plte = chunkId("PLTE");
const idat_id = chunkId("IDAT");
const iend = chunkId("IEND");
const trns = chunkId("tRNS");

fn chunkId(comptime name: []const u8) u32 {
    return std.mem.readInt(u32, name[0..4], .big);
}

const Kind = enum { none, decode_error, decode_warning, generic };

const Chunk = struct {
    offset: u32,
    data_len: u32,
    type_id: u32,
    type_bytes: [4]u8,

    fn typeName(self: Chunk) [4]u8 {
        return self.type_bytes;
    }

    fn dataOffset(self: Chunk) usize {
        return @as(usize, self.offset) + 8;
    }
};

const Warning = struct { offset: i32, message: []const u8 };

const SpltEntry = struct { channels: [4]u16, frequency: u16 };

const Meta = union(enum) {
    bkgd_gray: u16,
    bkgd_rgb: [3]u16,
    bkgd_index: u8,
    chrm: [8]f64,
    ztxt: struct { keyword: []const u8, text: []const u8 },
    iccp: struct { name: []const u8, data: []const u8 },
    exif: []const u8,
    gama: f64,
    hist: []const u16,
    ster: struct { mode: u8, subimage_width: u32, padding: u32 },
    itxt: struct { keyword: []const u8, language: []const u8, translated: []const u8, text: []const u8 },
    time: [6]u16,
    offs: struct { x: i32, y: i32, unit: u8 },
    phys: struct { x: u32, y: u32, unit: u8 },
    scal: struct { x: f64, y: f64, x_nan: bool, y_nan: bool, unit: u8 },
    sbit: []const u8,
    srgb: u8,
    splt: struct { name: []const u8, depth: u8, entries: []const SpltEntry },
    text: struct { keyword: []const u8, text: []const u8 },
    trns_gray: u16,
    trns_rgb: [3]u16,
    trns_indexed: []const u8,
    pcal: struct {
        name: []const u8,
        x0: i32,
        x1: i32,
        equation: u8,
        unit: []const u8,
        params: []const f64,
        nans: []const bool,
    },
};

const Ctx = struct {
    parent: std.mem.Allocator,
    arena_impl: std.heap.ArenaAllocator,
    arena: std.mem.Allocator,
    data: []const u8,
    force32: bool,
    strict: bool,
    mask: u32,
    kind: Kind = .none,
    throw_offset: i32 = 0,
    throw_message: []const u8 = "",
    header: ?idat.Header = null,
    chunks: []Chunk = &.{},
    chunks_ready: bool = false,
    seen_items: std.ArrayList(u32) = .empty,
    warnings: std.ArrayList(Warning) = .empty,
    info: std.ArrayList([]const u8) = .empty,
    metadata: std.ArrayList(Meta) = .empty,
    palette: ?[]const u8 = null,
    trns_value: idat.Trns = .none,
    image: ?[]u8 = null,
    image16: bool = false,

    fn init(parent: std.mem.Allocator, data: []const u8, force32_flag: bool, strict_flag: bool, mask_bits: u32) Ctx {
        return .{
            .parent = parent,
            .arena_impl = .init(parent),
            .arena = undefined,
            .data = data,
            .force32 = force32_flag,
            .strict = strict_flag,
            .mask = mask_bits,
        };
    }

    fn bind(self: *Ctx) void {
        self.arena = self.arena_impl.allocator();
    }

    fn deinit(self: *Ctx) void {
        self.arena_impl.deinit();
    }

    fn fmt(self: *Ctx, comptime spec: []const u8, args: anytype) ![]u8 {
        return std.fmt.allocPrint(self.arena, spec, args);
    }

    fn fail(self: *Ctx, kind: Kind, offset: i32, message: []const u8) error{Thrown} {
        self.kind = kind;
        self.throw_offset = offset;
        self.throw_message = message;
        return error.Thrown;
    }

    fn handleWarning(self: *Ctx, offset: i32, message: []const u8) !void {
        if (self.strict) return self.fail(.decode_warning, offset, message);
        try self.warnings.append(self.arena, .{ .offset = offset, .message = message });
    }

    fn seen(self: *Ctx, type_id: u32) bool {
        for (self.seen_items.items) |item| if (item == type_id) return true;
        return false;
    }

    fn mark(self: *Ctx, type_id: u32) !void {
        try self.seen_items.append(self.arena, type_id);
    }

    fn want(self: *Ctx, bit: u32) bool {
        return self.mask & bit != 0;
    }

    fn readU32(self: *Ctx, offset: usize) u32 {
        return std.mem.readInt(u32, self.data[offset..][0..4], .big);
    }

    fn readU16(self: *Ctx, offset: usize) u16 {
        return std.mem.readInt(u16, self.data[offset..][0..2], .big);
    }

    fn readI32(self: *Ctx, offset: usize) i32 {
        return std.mem.readInt(i32, self.data[offset..][0..4], .big);
    }

    fn execute(self: *Ctx) !void {
    try self.verifySignature();
    try self.readChunks();
    self.chunks_ready = true;
    const header = try self.parseIhdr(self.chunks[0]);
    self.header = header;
    var index: usize = 1;
    while (index < self.chunks.len) : (index += 1) {
        const chunk = self.chunks[index];
        if (chunk.type_id == ihdr) {
            const message = try self.fmt("{s}: Multiple IHDR chunks not allowed", .{&chunk.typeName()});
            try self.handleWarning(@intCast(chunk.offset + 4), message);
        } else if (chunk.type_id == idat_id) {
            var group: std.ArrayList(Chunk) = .empty;
            try group.append(self.arena, chunk);
            while (index + 1 < self.chunks.len and self.chunks[index + 1].type_id == idat_id) {
                index += 1;
                try group.append(self.arena, self.chunks[index]);
            }
            try self.parseIdat(group.items);
        } else if (chunk.type_id == plte) {
            try self.parsePlte(chunk);
        } else if (chunk.type_id == iend) {
            try self.parseIend(chunk);
        } else if (self.shouldParse(chunk)) {
            self.parseLazy(chunk) catch |err| switch (err) {
                error.Thrown => {
                    if (self.kind == .decode_warning) {
                        const message = self.throw_message;
                        const offset = self.throw_offset;
                        self.kind = .none;
                        try self.handleWarning(offset, message);
                    } else return err;
                },
                else => |other| return other,
            };
        } else if (!self.knownOptional(chunk.type_id)) {
            if (chunk.type_bytes[0] & 32 == 0) {
                const message = try self.fmt("Unrecognized critical chunk type \"{s}\"", .{&chunk.typeName()});
                return self.fail(.decode_error, @intCast(chunk.offset + 4), message);
            }
            const message = try self.fmt("Unrecognized chunk type \"{s}\"", .{&chunk.typeName()});
            try self.info.append(self.arena, message);
        }
        try self.mark(chunk.type_id);
    }
    if (self.image == null) return self.fail(.decode_error, 0, "Failed to decode, no IDAT chunk");
    if (self.force32 and self.image16) try self.convertTo8();
}

fn verifySignature(self: *Ctx) !void {
    if (self.data.len < 7) {
        const message = try self.fmt("Not enough bytes in file for png signature ({d})", .{self.data.len});
        return self.fail(.decode_error, 0, message);
    }
    if (self.data.len < 8) {
        const message = try self.fmt("Not enough bytes in file for png signature ({d})", .{self.data.len});
        return self.fail(.decode_error, 0, message);
    }
    const expected = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };
    if (!std.mem.eql(u8, self.data[0..8], &expected)) {
        var actual: [16]u8 = undefined;
        for (self.data[0..8], 0..) |byte, i| {
            const hex = "0123456789abcdef";
            actual[i * 2] = hex[byte >> 4];
            actual[i * 2 + 1] = hex[byte & 0xF];
        }
        const message = try self.fmt("Png signature is not correct (0x{s} != 0x89504e470d0a1a0a)", .{actual[0..]});
        return self.fail(.decode_error, 0, message);
    }
}

fn readChunks(self: *Ctx) !void {
    var list: std.ArrayList(Chunk) = .empty;
    var offset: usize = 8;
    var has_end = false;
    var has_data = false;
    var last: ?Chunk = null;
    while (offset < self.data.len) {
        const parsed = self.readChunk(offset) catch |err| {
            if (!has_end or err != error.Thrown or self.kind != .decode_error) return err;
            const wrapped = try self.fmt("Could not parse chunk after IEND: {s}", .{self.throw_message});
            const at: i32 = @intCast(offset);
            self.kind = .none;
            try self.handleWarning(at, wrapped);
            if (last) |prev| {
                const step = @as(usize, prev.data_len) + 12;
                if (offset + step <= offset) break;
                offset += step;
                try list.append(self.arena, prev);
                continue;
            }
            break;
        };
        const step = @as(usize, parsed.data_len) + 12;
        if (offset + step <= offset) break;
        offset += step;
        try list.append(self.arena, parsed);
        last = parsed;
        if (parsed.type_id == idat_id) has_data = true;
        if (parsed.type_id == iend) has_end = true;
    }
    if (list.items.len == 0) return self.fail(.decode_error, 8, "EOF while reading chunk length");
    if (list.items[0].type_id != ihdr) {
        return self.fail(.decode_error, @intCast(list.items[0].offset + 4), "First chunk is not IHDR");
    }
    if (list.items[list.items.len - 1].type_id != iend) {
        try self.handleWarning(@intCast(list.items[list.items.len - 1].offset + 4), "Last chunk is not IEND");
    }
    if (!has_data) return self.fail(.decode_error, 0, "No IDAT chunk");
    self.chunks = list.items;
}

fn readChunk(self: *Ctx, offset: usize) !Chunk {
    if (self.data.len < offset + 4) return self.fail(.decode_error, @intCast(offset), "EOF while reading chunk length");
    const data_len = self.readU32(offset);
    if (self.data.len < offset + 8) return self.fail(.decode_error, @intCast(offset), "EOF while reading chunk type");
    var type_bytes: [4]u8 = undefined;
    @memcpy(&type_bytes, self.data[offset + 4 ..][0..4]);
    const total = @as(usize, data_len) + 12;
    if (offset + total > self.data.len or offset + total < offset) {
        const message = try self.fmt("EOF while reading chunk \"{s}\"", .{type_bytes[0..]});
        return self.fail(.decode_error, @intCast(offset), message);
    }
    const actual = self.readU32(offset + 8 + data_len);
    const expected = crc.hash(self.data[offset + 4 .. offset + 8 + data_len]);
    if (actual != expected) {
        const message = try self.fmt(
            "CRC for chunk \"{s}\" at offset 0x{x} doesn't match (0x{x} !== 0x{x})",
            .{ type_bytes[0..], offset, actual, expected },
        );
        try self.handleWarning(@intCast(offset), message);
    }
    return .{
        .offset = @intCast(offset),
        .data_len = data_len,
        .type_id = std.mem.readInt(u32, &type_bytes, .big),
        .type_bytes = type_bytes,
    };
}

fn knownOptional(self: *Ctx, type_id: u32) bool {
    _ = self;
    return switch (type_id) {
        chunkId("bKGD"), chunkId("cHRM"), chunkId("eXIf"), chunkId("gAMA"), chunkId("hIST"), chunkId("iCCP"), chunkId("iTXt"), chunkId("tIME"), chunkId("oFFs"), chunkId("pCAL"), chunkId("pHYs"), chunkId("sBIT"), chunkId("sCAL"), chunkId("sPLT"), chunkId("sRGB"), chunkId("sTER"), chunkId("tEXt"), trns, chunkId("zTXt") => true,
        else => false,
    };
}

fn shouldParse(self: *Ctx, chunk: Chunk) bool {
    if (chunk.type_id == trns) return true;
    const bit: ?u32 = switch (chunk.type_id) {
        chunkId("bKGD") => bKGD,
        chunkId("cHRM") => cHRM,
        chunkId("eXIf") => eXIf,
        chunkId("gAMA") => gAMA,
        chunkId("hIST") => hIST,
        chunkId("iCCP") => iCCP,
        chunkId("iTXt") => iTXt,
        chunkId("tIME") => tIME,
        chunkId("oFFs") => oFFs,
        chunkId("pCAL") => pCAL,
        chunkId("pHYs") => pHYs,
        chunkId("sBIT") => sBIT,
        chunkId("sCAL") => sCAL,
        chunkId("sPLT") => sPLT,
        chunkId("sRGB") => sRGB,
        chunkId("sTER") => sTER,
        chunkId("tEXt") => tEXt,
        chunkId("zTXt") => zTXt,
        else => null,
    };
    return if (bit) |value| self.want(value) else false;
}

fn parseLazy(self: *Ctx, chunk: Chunk) !void {
    switch (chunk.type_id) {
        chunkId("bKGD") => try self.parseBkgd(chunk),
        chunkId("cHRM") => try self.parseChrm(chunk),
        chunkId("eXIf") => try self.parseExif(chunk),
        chunkId("gAMA") => try self.parseGama(chunk),
        chunkId("hIST") => try self.parseHist(chunk),
        chunkId("iCCP") => try self.parseIccp(chunk),
        chunkId("iTXt") => try self.parseItxt(chunk),
        chunkId("tIME") => try self.parseTime(chunk),
        chunkId("oFFs") => try self.parseOffs(chunk),
        chunkId("pCAL") => try self.parsePcal(chunk),
        chunkId("pHYs") => try self.parsePhys(chunk),
        chunkId("sBIT") => try self.parseSbit(chunk),
        chunkId("sCAL") => try self.parseScal(chunk),
        chunkId("sPLT") => try self.parseSplt(chunk),
        chunkId("sRGB") => try self.parseSrgb(chunk),
        chunkId("sTER") => try self.parseSter(chunk),
        chunkId("tEXt") => try self.parseText(chunk),
        trns => try self.parseTrns(chunk),
        chunkId("zTXt") => try self.parseZtxt(chunk),
        else => {},
    }
}

fn lengthEquals(self: *Ctx, chunk: Chunk, expected: u32) !void {
    if (chunk.data_len == expected) return;
    const message = try self.fmt("{s}: Invalid data length: {d} !== {d}", .{ &chunk.typeName(), chunk.data_len, expected });
    if (chunk.data_len > expected) {
        try self.handleWarning(@intCast(chunk.offset), message);
    } else return self.fail(.decode_warning, @intCast(chunk.offset), message);
}

fn lengthGte(self: *Ctx, chunk: Chunk, expected: u32) !void {
    if (chunk.data_len >= expected) return;
    const message = try self.fmt("{s}: Invalid data length: {d} < {d}", .{ &chunk.typeName(), chunk.data_len, expected });
    return self.fail(.decode_error, @intCast(chunk.offset), message);
}

fn precedes(self: *Ctx, chunk: Chunk, other: u32, other_name: []const u8) !void {
    if (!self.seen(other)) return;
    const message = try self.fmt("{s}: Must precede {s}", .{ &chunk.typeName(), other_name });
    try self.handleWarning(@intCast(chunk.offset + 4), message);
}

fn follows(self: *Ctx, chunk: Chunk, other: u32, other_name: []const u8) !void {
    if (self.seen(other)) return;
    const message = try self.fmt("{s}: Must follow {s}", .{ &chunk.typeName(), other_name });
    return self.fail(.decode_error, @intCast(chunk.offset + 4), message);
}

fn singular(self: *Ctx, chunk: Chunk) !void {
    if (!self.seen(chunk.type_id)) return;
    const message = try self.fmt("{s}: Multiple {s} chunks not allowed", .{ &chunk.typeName(), &chunk.typeName() });
    try self.handleWarning(@intCast(chunk.offset + 4), message);
}

fn mutual(self: *Ctx, chunk: Chunk, other: u32, other_name: []const u8) !void {
    if (!self.seen(other)) return;
    const message = try self.fmt("{s}: Should not be present alongside {s}", .{ &chunk.typeName(), other_name });
    try self.handleWarning(@intCast(chunk.offset + 4), message);
}

fn compressionMethod(self: *Ctx, chunk: Chunk, method: u8, offset: usize) !void {
    if (method == 0) return;
    const message = try self.fmt("{s}: Unknown compression method \"{d}\"", .{ &chunk.typeName(), method });
    try self.handleWarning(@intCast(offset), message);
}

fn validBitDepth(depth: u8) bool {
    return depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16;
}

fn validColor(color: u8, depth: u8) bool {
    return switch (color) {
        0 => depth >= 1 and depth <= 16 and validBitDepth(depth),
        2 => depth == 8 or depth == 16,
        3 => depth == 1 or depth == 2 or depth == 4 or depth == 8,
        4, 6 => depth == 8 or depth == 16,
        else => false,
    };
}

fn parseIhdr(self: *Ctx, chunk: Chunk) !idat.Header {
    try self.lengthEquals(chunk, 13);
    var offset = chunk.dataOffset();
    const width = self.readU32(offset);
    offset += 4;
    const height = self.readU32(offset);
    offset += 4;
    const depth = self.data[offset];
    if (!validBitDepth(depth)) {
        const message = try self.fmt("IHDR: Bit depth \"{d}\" is not valid", .{depth});
        return self.fail(.decode_error, @intCast(offset), message);
    }
    offset += 1;
    const color = self.data[offset];
    if (!validColor(color, depth)) {
        const message = try self.fmt("IHDR: Color type \"{d}\" is not valid with bit depth \"{d}\"", .{ color, depth });
        return self.fail(.decode_error, @intCast(offset), message);
    }
    offset += 1;
    try self.compressionMethod(chunk, self.data[offset], offset);
    offset += 1;
    var filter = self.data[offset];
    if (filter != 0) {
        const message = try self.fmt("IHDR: Filter method \"{d}\" is not valid", .{filter});
        try self.handleWarning(@intCast(offset), message);
        filter = 0;
    }
    offset += 1;
    var interlace = self.data[offset];
    if (interlace != 0 and interlace != 1) {
        const message = try self.fmt("IHDR: Interlace method \"{d}\" is not valid", .{interlace});
        try self.handleWarning(@intCast(offset), message);
        interlace = 0;
    }
    return .{
        .width = width,
        .height = height,
        .bit_depth = depth,
        .color_type = color,
        .interlace = interlace,
    };
}

fn parseIend(self: *Ctx, chunk: Chunk) !void {
    try self.follows(chunk, idat_id, "IDAT");
    try self.lengthEquals(chunk, 0);
}

fn parsePlte(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, chunkId("bKGD"), "bKGD");
    try self.precedes(chunk, chunkId("hIST"), "hIST");
    try self.precedes(chunk, trns, "tRNS");
    try self.precedes(chunk, idat_id, "IDAT");
    const header = self.header.?;
    var offset: usize = chunk.offset + 4;
    if (header.color_type == 0 or header.color_type == 4) {
        const message = try self.fmt("PLTE: Color type \"{d}\" cannot have a palette", .{header.color_type});
        return self.fail(.decode_warning, @intCast(offset), message);
    }
    offset += 4;
    if (chunk.data_len == 0) return self.fail(.decode_warning, @intCast(offset), "PLTE: Cannot have 0 entries");
    if (chunk.data_len % 3 != 0) {
        const message = try self.fmt("PLTE: Chunk length must be divisible by 3 (actual \"{d}\")", .{chunk.data_len});
        return self.fail(.decode_warning, @intCast(offset), message);
    }
    const count = chunk.data_len / 3;
    if (count > 256) {
        const message = try self.fmt("PLTE: Too many entries ({d} > 256)", .{count});
        try self.handleWarning(@intCast(offset), message);
    }
    const limit = @as(u32, 1) << @intCast(header.bit_depth);
    if (count > limit) {
        const message = try self.fmt("PLTE: Too many entries for bit depth ({d} > 2^{d})", .{ count, header.bit_depth });
        try self.handleWarning(@intCast(offset), message);
    }
    self.palette = self.data[chunk.dataOffset()..][0..chunk.data_len];
}

fn parseIdat(self: *Ctx, group: []const Chunk) !void {
    var raw: std.ArrayList(u8) = .empty;
    for (group) |chunk| {
        const start = chunk.dataOffset();
        try raw.appendSlice(self.arena, self.data[start..][0..chunk.data_len]);
    }
    const inflated = zlib.inflate(self.arena, raw.items) catch |err| {
        if (err == error.EndOfStream) return self.fail(.decode_error, 0, "IDAT: Failed to decompress data chunks");
        const message = try self.fmt("IDAT: Inflate error: {s}", .{zlib.message(err)});
        return self.fail(.decode_error, @intCast(group[0].offset), message);
    };
    var failure: idat.Failure = .{};
    const image = idat.expand(self.arena, self.header.?, inflated, self.palette, self.trns_value, &failure) catch |err| switch (err) {
        error.BadFilter => {
            const message = try self.fmt("IDAT: Invalid filter type {d}", .{failure.filter});
            return self.fail(.decode_error, 0, message);
        },
        error.BadPalette => {
            if (failure.palette_index < 0) return self.fail(.decode_error, 0, "IDAT: Cannot decode indexed color type without a palette");
            const message = try self.fmt("Palette does not contain color index \"{d}\"", .{failure.palette_index});
            return self.fail(.generic, 0, message);
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    self.image = image;
    self.image16 = self.header.?.bit_depth == 16;
}

fn convertTo8(self: *Ctx) !void {
    const source = self.image orelse return;
    const count = source.len / 2;
    const out = try self.arena.alloc(u8, count);
    var index: usize = 0;
    while (index < count) : (index += 1) {
        out[index] = source[index * 2 + 1];
    }
    self.image = out;
    self.image16 = false;
}

fn parseBkgd(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, idat_id, "IDAT");
    const offset = chunk.dataOffset();
    const color = self.header.?.color_type;
    switch (color) {
        0, 4 => {
            try self.lengthEquals(chunk, 2);
            try self.metadata.append(self.arena, .{ .bkgd_gray = self.readU16(offset) });
        },
        2, 6 => {
            try self.lengthEquals(chunk, 6);
            try self.metadata.append(self.arena, .{ .bkgd_rgb = .{ self.readU16(offset), self.readU16(offset + 2), self.readU16(offset + 4) } });
        },
        3 => {
            try self.lengthEquals(chunk, 1);
            try self.metadata.append(self.arena, .{ .bkgd_index = self.data[offset] });
        },
        else => {
            const message = try self.fmt("bKGD: Unrecognized color type \"{d}\"", .{color});
            return self.fail(.decode_warning, @intCast(offset), message);
        },
    }
}

fn xy(self: *Ctx, offset: usize) f64 {
    return @as(f64, @floatFromInt(self.readU32(offset))) / 100000.0;
}

fn parseChrm(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, plte, "PLTE");
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthEquals(chunk, 32);
    var offset = chunk.dataOffset();
    const points = [_][]const u8{ "white point", "red", "green", "blue" };
    var values: [8]f64 = undefined;
    for (0..4) |part| {
        values[part * 2] = self.xy(offset);
        values[part * 2 + 1] = self.xy(offset + 4);
        if (values[part * 2] > 1 or values[part * 2 + 1] > 1) {
            const message = try self.fmt("cHRM: Invalid {s} ({d},{d})", .{ points[part], values[part * 2], values[part * 2 + 1] });
            return self.fail(.decode_warning, @intCast(offset), message);
        }
        offset += 8;
    }
    try self.metadata.append(self.arena, .{ .chrm = values });
}

fn parseGama(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, plte, "PLTE");
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthEquals(chunk, 4);
    const offset = chunk.dataOffset();
    const value = self.xy(offset);
    if (value == 0) try self.handleWarning(@intCast(offset), "gAMA: A value of 0 is meaningless");
    try self.metadata.append(self.arena, .{ .gama = value });
}

fn parseHist(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.follows(chunk, plte, "PLTE");
    try self.precedes(chunk, idat_id, "IDAT");
    const colors = self.palette orelse "";
    const size: u32 = @intCast(colors.len / 3);
    try self.lengthEquals(chunk, size * 2);
    const freq = try self.arena.alloc(u16, size);
    const offset = chunk.dataOffset();
    for (freq, 0..) |*item, index| item.* = self.readU16(offset + index * 2);
    try self.metadata.append(self.arena, .{ .hist = freq });
}

fn parseSbit(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, plte, "PLTE");
    try self.precedes(chunk, idat_id, "IDAT");
    const offset = chunk.dataOffset();
    const count: u32 = switch (self.header.?.color_type) {
        0 => 1,
        2, 3 => 3,
        4 => 2,
        6 => 4,
        else => {
            const message = try self.fmt("sBIT: Unrecognized color type \"{d}\"", .{self.header.?.color_type});
            return self.fail(.decode_warning, @intCast(offset), message);
        },
    };
    try self.lengthEquals(chunk, count);
    try self.metadata.append(self.arena, .{ .sbit = self.data[offset..][0..count] });
}

fn parseSrgb(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.mutual(chunk, chunkId("iCCP"), "iCCP");
    try self.precedes(chunk, plte, "PLTE");
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthEquals(chunk, 1);
    const offset = chunk.dataOffset();
    const intent = self.data[offset];
    if (intent > 3) {
        const message = try self.fmt("sRGB: Invalid rendering intent \"{d}\"", .{intent});
        return self.fail(.decode_warning, @intCast(offset), message);
    }
    try self.metadata.append(self.arena, .{ .srgb = intent });
}

fn parsePhys(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthEquals(chunk, 9);
    const offset = chunk.dataOffset();
    const unit: u8 = if (self.data[offset + 8] == 1) 1 else 0;
    try self.metadata.append(self.arena, .{ .phys = .{ .x = self.readU32(offset), .y = self.readU32(offset + 4), .unit = unit } });
}

fn parseExif(self: *Ctx, chunk: Chunk) !void {
    try self.metadata.append(self.arena, .{ .exif = self.data[chunk.dataOffset()..][0..chunk.data_len] });
}

fn parseTime(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.lengthEquals(chunk, 7);
    const offset = chunk.dataOffset();
    try self.metadata.append(self.arena, .{ .time = .{
        self.readU16(offset),
        self.data[offset + 2],
        self.data[offset + 3],
        self.data[offset + 4],
        self.data[offset + 5],
        self.data[offset + 6],
    } });
}

fn parseOffs(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthEquals(chunk, 9);
    const offset = chunk.dataOffset();
    const unit = self.data[offset + 8];
    if (unit > 1) {
        const message = try self.fmt("oFFs: Invalid oFFs unit type (\"{d}\")", .{unit});
        return self.fail(.decode_warning, @intCast(offset + 8), message);
    }
    try self.metadata.append(self.arena, .{ .offs = .{ .x = self.readI32(offset), .y = self.readI32(offset + 4), .unit = unit } });
}

fn parseSter(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthEquals(chunk, 1);
    const offset = chunk.dataOffset();
    const mode = self.data[offset];
    if (mode > 1) {
        const message = try self.fmt("sTER: Invalid layout mode \"{d}\"", .{mode});
        return self.fail(.decode_warning, @intCast(offset), message);
    }
    const width = self.header.?.width;
    const padding = 15 - ((width - 1) % 16);
    if (padding > 7) {
        const message = try self.fmt("sTER: Invalid padding value \"{d}\" for image width {d}", .{ padding, width });
        return self.fail(.decode_warning, @intCast(offset), message);
    }
    const subimage = (width - padding) / 2;
    try self.metadata.append(self.arena, .{ .ster = .{ .mode = mode, .subimage_width = subimage, .padding = padding } });
}

const TextRead = struct { text: []const u8, next: usize };

fn readText(self: *Ctx, chunk: Chunk, offset: usize, max_offset: usize, max_len: ?usize, trailing_null: bool, compressed: bool, utf8: bool) !TextRead {
    var at = offset;
    var count: usize = 0;
    var bytes: std.ArrayList(u8) = .empty;
    while (true) {
        if (max_len) |limit| if (count >= limit) break;
        if (!trailing_null and at == max_offset) break;
        if (at >= self.data.len) {
            const message = try self.fmt("{s}: EOF while reading text", .{&chunk.typeName()});
            return self.fail(.decode_warning, @intCast(at), message);
        }
        const current = self.data[at];
        if (!compressed and current == 0) break;
        at += 1;
        try bytes.append(self.arena, current);
        count += 1;
    }
    if (trailing_null and (at >= self.data.len or self.data[at] != 0)) {
        const message = try self.fmt("{s}: No null character after text", .{&chunk.typeName()});
        return self.fail(.decode_warning, @intCast(at), message);
    }
    var decoded = bytes.items;
    if (compressed) {
        decoded = zlib.inflate(self.arena, bytes.items) catch |err| {
            const message = try self.fmt("{s}: Inflate error: {s}", .{ &chunk.typeName(), zlib.message(err) });
            return self.fail(.decode_warning, @intCast(at), message);
        };
    }
    const text = if (utf8) try decodeUtf8(self.arena, decoded) else try latin1(self.arena, decoded);
    return .{ .text = text, .next = offset + count + 1 };
}

fn parseText(self: *Ctx, chunk: Chunk) !void {
    try self.lengthGte(chunk, 6);
    const start = chunk.dataOffset();
    const end = start + chunk.data_len;
    const keyword = try self.readText(chunk, start, end, 79, true, false, false);
    const text = try self.readText(chunk, keyword.next, end, null, false, false, false);
    try self.metadata.append(self.arena, .{ .text = .{ .keyword = keyword.text, .text = text.text } });
}

fn parseZtxt(self: *Ctx, chunk: Chunk) !void {
    try self.lengthGte(chunk, 6);
    const start = chunk.dataOffset();
    const end = start + chunk.data_len;
    const keyword = try self.readText(chunk, start, end, 79, true, false, false);
    var offset = keyword.next;
    const method = if (offset < self.data.len) self.data[offset] else 0;
    try self.compressionMethod(chunk, method, offset);
    offset += 1;
    const text = try self.readText(chunk, offset, end, null, false, true, false);
    try self.metadata.append(self.arena, .{ .ztxt = .{ .keyword = keyword.text, .text = text.text } });
}

fn parseItxt(self: *Ctx, chunk: Chunk) !void {
    try self.lengthGte(chunk, 6);
    const end = chunk.dataOffset() + chunk.data_len;
    var offset = chunk.dataOffset();
    const keyword = try self.readText(chunk, offset, end, 79, true, false, true);
    offset = keyword.next;
    const compressed = offset < self.data.len and self.data[offset] == 1;
    offset += 1;
    const method = if (offset < self.data.len) self.data[offset] else 0;
    if (compressed) try self.compressionMethod(chunk, method, offset);
    offset += 1;
    const language = try self.readText(chunk, offset, end, null, true, false, true);
    offset = language.next;
    const translated = try self.readText(chunk, offset, end, null, true, false, true);
    offset = translated.next;
    const text = try self.readText(chunk, offset, end, null, false, compressed, true);
    try self.metadata.append(self.arena, .{ .itxt = .{
        .keyword = keyword.text,
        .language = language.text,
        .translated = translated.text,
        .text = text.text,
    } });
}

fn parseIccp(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.mutual(chunk, chunkId("sRGB"), "sRGB");
    try self.precedes(chunk, plte, "PLTE");
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthGte(chunk, 3);
    const start = chunk.dataOffset();
    const end = start + chunk.data_len;
    const name = try self.readText(chunk, start, end, 79, true, false, false);
    const method = if (name.next < self.data.len) self.data[name.next] else 0;
    try self.compressionMethod(chunk, method, name.next);
    const data_at = name.next + 1;
    const data = if (data_at <= end) self.data[data_at..end] else &[_]u8{};
    try self.metadata.append(self.arena, .{ .iccp = .{ .name = name.text, .data = data } });
}

fn readFloat(self: *Ctx, chunk: Chunk, offset: usize, max_offset: usize, trailing_null: bool) !struct { value: f64, nan: bool, next: usize } {
    const read = try self.readText(chunk, offset, max_offset, null, trailing_null, false, false);
    if (!validFloat(read.text)) {
        const message = try self.fmt("{s}: Invalid character in floating point number (\"{s}\")", .{ &chunk.typeName(), read.text });
        try self.handleWarning(@intCast(read.next), message);
    }
    const parsed = std.fmt.parseFloat(f64, read.text);
    return .{
        .value = parsed catch std.math.nan(f64),
        .nan = if (parsed) |_| false else |_| true,
        .next = read.next,
    };
}

fn parseScal(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthGte(chunk, 4);
    const start = chunk.dataOffset();
    const end = start + chunk.data_len;
    const unit = self.data[start];
    if (unit > 1) {
        const message = try self.fmt("sCAL: Invalid sCAL unit type (\"{d}\")", .{unit});
        return self.fail(.decode_warning, @intCast(start), message);
    }
    const x = try self.readFloat(chunk, start + 1, end, true);
    const y = try self.readFloat(chunk, x.next, end, false);
    if ((!x.nan and x.value < 0) or (!y.nan and y.value < 0)) {
        const message = try self.fmt("sCAL: Values cannot be negative ({d}, {d})", .{ x.value, y.value });
        return self.fail(.decode_warning, @intCast(y.next), message);
    }
    try self.metadata.append(self.arena, .{ .scal = .{ .x = x.value, .y = y.value, .x_nan = x.nan, .y_nan = y.nan, .unit = unit } });
}

fn parsePcal(self: *Ctx, chunk: Chunk) !void {
    try self.singular(chunk);
    try self.precedes(chunk, idat_id, "IDAT");
    try self.lengthGte(chunk, 4);
    const start = chunk.dataOffset();
    const end = start + chunk.data_len;
    const name = try self.readText(chunk, start, end, 79, true, false, false);
    var offset = name.next;
    const x0 = self.readI32(offset);
    offset += 4;
    const x1 = self.readI32(offset);
    offset += 4;
    const equation = self.data[offset];
    offset += 1;
    if (equation > 3) {
        const message = try self.fmt("pCAL: Invalid equation type \"{d}\"", .{equation});
        return self.fail(.decode_warning, @intCast(offset), message);
    }
    const count = self.data[offset];
    offset += 1;
    const unit = try self.readText(chunk, offset, end, 79, true, false, false);
    offset = unit.next;
    const params = try self.arena.alloc(f64, count);
    const nans = try self.arena.alloc(bool, count);
    for (params, nans, 0..) |*param, *is_nan, index| {
        const read = try self.readFloat(chunk, offset, end, index + 1 < count);
        param.* = read.value;
        is_nan.* = read.nan;
        offset = read.next;
    }
    try self.metadata.append(self.arena, .{ .pcal = .{
        .name = name.text,
        .x0 = x0,
        .x1 = x1,
        .equation = equation,
        .unit = unit.text,
        .params = params,
        .nans = nans,
    } });
}

fn parseSplt(self: *Ctx, chunk: Chunk) !void {
    try self.precedes(chunk, idat_id, "IDAT");
    const start = chunk.dataOffset();
    const end = start + chunk.data_len;
    const name = try self.readText(chunk, start, end, null, true, false, false);
    var offset = name.next;
    const depth = if (offset < self.data.len) self.data[offset] else 0;
    offset += 1;
    const sample_bytes: usize = if (depth == 16) 2 else 1;
    const entry_size = sample_bytes * 4 + 2;
    const remaining = end - offset;
    if (entry_size == 0 or remaining % entry_size != 0) {
        const message = try self.fmt("sPLT: Invalid data length: {d} should be divisible by entry size {d}", .{ remaining, entry_size });
        return self.fail(.decode_warning, @intCast(offset), message);
    }
    const entries = try self.arena.alloc(SpltEntry, remaining / entry_size);
    for (entries) |*entry| {
        for (&entry.channels) |*channel| {
            channel.* = if (sample_bytes == 2) self.readU16(offset) else self.data[offset];
            offset += sample_bytes;
        }
        entry.frequency = self.readU16(offset);
        offset += 2;
    }
    try self.metadata.append(self.arena, .{ .splt = .{ .name = name.text, .depth = depth, .entries = entries } });
}

fn parseTrns(self: *Ctx, chunk: Chunk) !void {
    try self.precedes(chunk, idat_id, "IDAT");
    const color = self.header.?.color_type;
    switch (color) {
        0 => try self.lengthEquals(chunk, 2),
        2 => try self.lengthEquals(chunk, 6),
        3 => {
            try self.follows(chunk, plte, "PLTE");
            const colors: []const u8 = if (self.palette) |value| value else &.{};
            const size: u32 = @intCast(colors.len / 3);
            if (chunk.data_len > size) {
                const message = try self.fmt("tRNS: Invalid data length for color type {d}: {d} > {d}", .{ color, chunk.data_len, size });
                return self.fail(.decode_warning, @intCast(chunk.dataOffset()), message);
            }
        },
        else => {
            const message = try self.fmt("tRNS: Chunk invalid when color type has alpha ({d})", .{color});
            return self.fail(.decode_warning, @intCast(chunk.dataOffset()), message);
        },
    }
    const offset = chunk.dataOffset();
    switch (color) {
        0 => {
            const value = self.readU16(offset);
            if (self.trns_value == .none) self.trns_value = .{ .gray = value };
            try self.metadata.append(self.arena, .{ .trns_gray = value });
        },
        2 => {
            const value = [3]u16{ self.readU16(offset), self.readU16(offset + 2), self.readU16(offset + 4) };
            if (self.trns_value == .none) self.trns_value = .{ .rgb = value };
            try self.metadata.append(self.arena, .{ .trns_rgb = value });
        },
        3 => {
            const value = self.data[offset..][0..chunk.data_len];
            if (self.trns_value == .none) self.trns_value = .{ .indexed = value };
            try self.metadata.append(self.arena, .{ .trns_indexed = value });
        },
        else => {},
    }
}

fn validFloat(text: []const u8) bool {
    var i: usize = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    const after_sign = i;
    var saw_digit = false;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) saw_digit = true;
    var dotted = false;
    if (i < text.len and text[i] == '.') {
        dotted = true;
        i += 1;
        var frac = false;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) frac = true;
        if (!saw_digit and !frac) return false;
        if (!saw_digit and frac) {}
    } else if (!saw_digit) return false;
    _ = after_sign;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        var exp = false;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) exp = true;
        if (!exp) return false;
    }
    return i == text.len and (saw_digit or dotted);
}

fn latin1(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |byte| {
        if (byte < 0x80) {
            try out.append(allocator, byte);
        } else {
            try out.append(allocator, 0xC0 | (byte >> 6));
            try out.append(allocator, 0x80 | (byte & 0x3F));
        }
    }
    return out.toOwnedSlice(allocator);
}

fn decodeUtf8(allocator: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return try allocator.dupe(u8, bytes);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + len > bytes.len) {
            try out.appendSlice(allocator, "\u{FFFD}");
            break;
        }
        _ = std.unicode.utf8Decode(bytes[i..][0..len]) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        };
        try out.appendSlice(allocator, bytes[i..][0..len]);
        i += len;
    }
    return out.toOwnedSlice(allocator);
}

fn serialize(self: *Ctx) ![]u8 {
    var out = wire.List.init(self.parent);
    const status: u32 = switch (self.kind) {
        .none => 0,
        .decode_error => 1,
        .decode_warning => 2,
        .generic => 5,
    };
    try out.putU32(status);
    try out.putI32(self.throw_offset);
    try out.text(if (self.kind == .none) "" else self.throw_message);
    if (self.header) |header| {
        try out.putU8(1);
        try out.putU32(header.width);
        try out.putU32(header.height);
        try out.putU8(header.bit_depth);
        try out.putU8(header.color_type);
        try out.putU8(header.interlace);
    } else try out.putU8(0);
    if (self.kind == .none) {
        if (self.image) |image| {
            try out.putU8(1);
            try out.putU8(if (self.image16) 2 else 1);
            try out.putU32(self.header.?.width);
            try out.putU32(self.header.?.height);
            try out.putU32(@intCast(image.len));
            try out.bytesRaw(image);
        } else try out.putU8(0);
    } else try out.putU8(0);
    if (self.chunks_ready) {
        try out.putU8(1);
        try out.putU32(@intCast(self.chunks.len));
        for (self.chunks) |chunk| {
            try out.putU32(chunk.offset);
            try out.putU32(chunk.data_len);
            try out.bytesRaw(&chunk.type_bytes);
            try out.putU8(if (chunk.type_bytes[0] & 32 != 0) 1 else 0);
            try out.putU8(if (chunk.type_bytes[1] & 32 != 0) 1 else 0);
            try out.putU8(if (chunk.type_bytes[3] & 32 != 0) 1 else 0);
        }
    } else try out.putU8(0);
    try out.putU32(@intCast(self.warnings.items.len));
    for (self.warnings.items) |warning| {
        try out.putI32(warning.offset);
        try out.text(warning.message);
    }
    try out.putU32(@intCast(self.info.items.len));
    for (self.info.items) |message| try out.text(message);
    if (self.palette) |palette| {
        try out.putU8(1);
        try out.putU32(@intCast(palette.len / 3));
        try out.bytesRaw(palette);
    } else try out.putU8(0);
    try out.putU32(@intCast(self.metadata.items.len));
    for (self.metadata.items) |meta| try writeMeta(&out, meta);
    return out.finish();
    }
};

pub fn run(parent: std.mem.Allocator, data: []const u8, force32_flag: bool, strict_flag: bool, mask_bits: u32) []u8 {
    var ctx = Ctx.init(parent, data, force32_flag, strict_flag, mask_bits);
    ctx.bind();
    defer ctx.deinit();
    ctx.execute() catch |err| {
        if (err != error.Thrown) {
            ctx.kind = .generic;
            ctx.throw_offset = 0;
            ctx.throw_message = "Out of memory";
        }
    };
    return ctx.serialize() catch unreachable;
}

pub fn checkSignature(parent: std.mem.Allocator, data: []const u8) []u8 {
    var ctx = Ctx.init(parent, data, false, false, 0);
    ctx.bind();
    defer ctx.deinit();
    ctx.verifySignature() catch {};
    return ctx.serialize() catch unreachable;
}

fn writeMeta(out: *wire.List, meta: Meta) !void {
    switch (meta) {
        .bkgd_gray => |value| {
            try out.putU8(1);
            try out.putU16(value);
        },
        .bkgd_rgb => |value| {
            try out.putU8(2);
            for (value) |channel| try out.putU16(channel);
        },
        .bkgd_index => |value| {
            try out.putU8(3);
            try out.putU8(value);
        },
        .chrm => |value| {
            try out.putU8(4);
            for (value) |channel| try out.putF64(channel);
        },
        .ztxt => |value| {
            try out.putU8(5);
            try out.text(value.keyword);
            try out.text(value.text);
        },
        .iccp => |value| {
            try out.putU8(6);
            try out.text(value.name);
            try out.putU32(@intCast(value.data.len));
            try out.bytesRaw(value.data);
        },
        .exif => |value| {
            try out.putU8(7);
            try out.putU32(@intCast(value.len));
            try out.bytesRaw(value);
        },
        .gama => |value| {
            try out.putU8(8);
            try out.putF64(value);
        },
        .hist => |value| {
            try out.putU8(9);
            try out.putU32(@intCast(value.len));
            for (value) |item| try out.putU16(item);
        },
        .ster => |value| {
            try out.putU8(10);
            try out.putU8(value.mode);
            try out.putU32(value.subimage_width);
            try out.putU32(value.padding);
        },
        .itxt => |value| {
            try out.putU8(11);
            try out.text(value.keyword);
            try out.text(value.language);
            try out.text(value.translated);
            try out.text(value.text);
        },
        .time => |value| {
            try out.putU8(12);
            try out.putU16(value[0]);
            for (value[1..]) |item| try out.putU8(@intCast(item));
        },
        .offs => |value| {
            try out.putU8(13);
            try out.putI32(value.x);
            try out.putI32(value.y);
            try out.putU8(value.unit);
        },
        .phys => |value| {
            try out.putU8(14);
            try out.putU32(value.x);
            try out.putU32(value.y);
            try out.putU8(value.unit);
        },
        .scal => |value| {
            try out.putU8(15);
            if (value.x_nan) try out.nan() else try out.putF64(value.x);
            if (value.y_nan) try out.nan() else try out.putF64(value.y);
            try out.putU8(value.unit);
        },
        .sbit => |value| {
            try out.putU8(16);
            try out.putU8(@intCast(value.len));
            try out.bytesRaw(value);
        },
        .srgb => |value| {
            try out.putU8(17);
            try out.putU8(value);
        },
        .splt => |value| {
            try out.putU8(18);
            try out.text(value.name);
            try out.putU8(value.depth);
            try out.putU32(@intCast(value.entries.len));
            for (value.entries) |entry| {
                for (entry.channels) |channel| try out.putU16(channel);
                try out.putU16(entry.frequency);
            }
        },
        .text => |value| {
            try out.putU8(19);
            try out.text(value.keyword);
            try out.text(value.text);
        },
        .trns_gray => |value| {
            try out.putU8(20);
            try out.putU16(value);
        },
        .trns_rgb => |value| {
            try out.putU8(21);
            for (value) |channel| try out.putU16(channel);
        },
        .trns_indexed => |value| {
            try out.putU8(22);
            try out.putU32(@intCast(value.len));
            try out.bytesRaw(value);
        },
        .pcal => |value| {
            try out.putU8(23);
            try out.text(value.name);
            try out.putI32(value.x0);
            try out.putI32(value.x1);
            try out.putU8(value.equation);
            try out.text(value.unit);
            try out.putU32(@intCast(value.params.len));
            for (value.params, value.nans) |param, is_nan| {
                if (is_nan) try out.nan() else try out.putF64(param);
            }
        },
    }
}
