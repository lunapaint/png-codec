//! PNG encoder. Color-type selection and adaptive filters follow the TypeScript encoder.

const std = @import("std");
const crc = @import("crc.zig");
const wire = @import("wire.zig");
const zlib = @import("zlib.zig");

const Kind = enum { none, encode_error, encode_warning, generic };

const TextChunk = struct { keyword: []const u8, text: []const u8 };

pub fn run(parent: std.mem.Allocator, options: []const u8, pixels: []const u8) []u8 {
    var arena_impl = std.heap.ArenaAllocator.init(parent);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    var ctx = Ctx.init(parent, arena, options, pixels);
    ctx.execute() catch |err| {
        if (err != error.Thrown) {
            ctx.kind = .generic;
            ctx.throw_offset = 0;
            ctx.throw_message = if (err == error.OutOfMemory) "Out of memory" else "Encode failed";
        }
    };
    return ctx.serialize() catch unreachable;
}

const Ctx = struct {
    parent: std.mem.Allocator,
    arena: std.mem.Allocator,
    options: []const u8,
    pixels: []const u8,
    kind: Kind = .none,
    throw_offset: i32 = 0,
    throw_message: []const u8 = "",
    warnings: std.ArrayList(struct { offset: i32, message: []const u8 }) = .empty,
    info: std.ArrayList([]const u8) = .empty,
    png: []const u8 = &.{},
    strict: bool = false,

    fn init(parent: std.mem.Allocator, arena: std.mem.Allocator, options: []const u8, pixels: []const u8) Ctx {
        return .{ .parent = parent, .arena = arena, .options = options, .pixels = pixels };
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
        if (self.strict) return self.fail(.encode_warning, offset, message);
        try self.warnings.append(self.arena, .{ .offset = offset, .message = message });
    }

    fn execute(self: *Ctx) !void {
        var cursor: usize = 0;
        const color_option = readI32(self.options, &cursor);
        self.strict = readU8(self.options, &cursor) != 0;
        const is16 = readU8(self.options, &cursor) != 0;
        const width: u32 = @intCast(readI32(self.options, &cursor));
        const height: u32 = @intCast(readI32(self.options, &cursor));
        const text_count = readI32(self.options, &cursor);
        var texts: std.ArrayList(TextChunk) = .empty;
        if (text_count >= 0) {
            var remaining = text_count;
            while (remaining > 0) : (remaining -= 1) {
                const keyword = readBytes(self.options, &cursor);
                const text = readBytes(self.options, &cursor);
                try texts.append(self.arena, .{ .keyword = keyword, .text = text });
            }
        }
        const use_filter = readU8(self.options, &cursor) != 0;
        const filter_len: usize = @intCast(readI32(self.options, &cursor));
        const filters = if (cursor + filter_len <= self.options.len) self.options[cursor..][0..filter_len] else &[_]u8{};
        if (use_filter and filters.len == 0) return self.fail(.generic, 0, "Filter pattern with 0 entries");

        const element: usize = if (is16) 2 else 1;
        const expected = @as(usize, width) * height * 4;
        const actual = self.pixels.len / element;
        if (actual != expected or self.pixels.len % element != 0) {
            const offset: i32 = @intCast(@min(actual, expected) -| 1);
            const message = try self.fmt("Provided image data length ({d}) is not expected length ({d})", .{ actual, expected });
            return self.fail(.encode_error, if (expected == 0 and actual == 0) -1 else offset, message);
        }
        if (width == 0 or height == 0) {
            const message = try self.fmt("Invalid dimensions {d}x{d}", .{ width, height });
            return self.fail(.generic, 0, message);
        }

        const depth: u8 = if (is16) 16 else 8;
        var color_type: u8 = if (color_option < 0) 0 else @intCast(color_option);
        const auto = color_option < 0;
        var colors: std.ArrayList(u64) = .empty;
        var present = std.AutoHashMap(u64, void).init(self.arena);
        var transparent: usize = 0;
        var first_r: u32 = 0;
        var first_g: u32 = 0;
        var first_b: u32 = 0;
        var have_transparent = false;
        const max_alpha: u32 = if (is16) 65535 else 255;
        var pixel: usize = 0;
        while (pixel < expected) : (pixel += 4) {
            const r = sample(self.pixels, pixel, is16);
            const g = sample(self.pixels, pixel + 1, is16);
            const b = sample(self.pixels, pixel + 2, is16);
            const a = sample(self.pixels, pixel + 3, is16);
            const key = (@as(u64, r) << 48) | (@as(u64, g) << 32) | (@as(u64, b) << 16) | a;
            if (present.get(key) == null) {
                try present.put(key, {});
                try colors.append(self.arena, key);
                if (a < max_alpha) {
                    if (!have_transparent) {
                        first_r = r;
                        first_g = g;
                        first_b = b;
                        have_transparent = true;
                    }
                    transparent += 1;
                }
            }
        }

        if (auto) {
            color_type = if (colors.items.len > 256 or is16) 2 else 3;
        }
        if (color_type == 3 and (is16 or depth == 16)) return self.fail(.generic, 0, "Cannot encode 16 bit images using indexed color type");
        if (color_type == 3 and colors.items.len > (@as(u32, 1) << @intCast(depth))) {
            const limit = @as(u32, 1) << @intCast(depth);
            const message = try self.fmt("Too many colors {d} to encode into indexed image (2^{d} = {d})", .{ colors.items.len, depth, limit });
            return self.fail(.generic, 0, message);
        }

        var use_trns = false;
        switch (color_type) {
            0, 2 => {
                use_trns = transparent == 1;
                if (!use_trns and transparent > 1) {
                    const requested = color_type;
                    color_type = if (requested == 2) 6 else 4;
                    if (color_option == 2) {
                        const message = try self.fmt("Cannot encode image as color type Truecolor as it contains {d} transparent colors", .{transparent});
                        try self.handleWarning(0, message);
                    }
                }
            },
            3 => use_trns = transparent > 0,
            else => use_trns = false,
        }
        if (auto) {
            const message = try self.fmt("Using color type {d}", .{color_type});
            try self.info.append(self.arena, message);
        }

        var sections: std.ArrayList([]const u8) = .empty;
        try sections.append(self.arena, &[_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A });
        try sections.append(self.arena, try ihdrChunk(self.arena, width, height, depth, color_type));
        var palette = std.AutoHashMap(u64, u8).init(self.arena);
        if (color_type == 3) {
            try sections.append(self.arena, try plteChunk(self.arena, colors.items));
            for (colors.items, 0..) |color, index| try palette.put(color, @intCast(index));
        }
        if (use_trns) try sections.append(self.arena, try trnsChunk(self.arena, color_type, is16, colors.items, first_r, first_g, first_b));
        const raw = try filterImage(self.arena, self.pixels, width, height, is16, color_type, &palette, if (use_filter) filters else null);
        const compressed = zlib.deflate(self.arena, raw) catch return self.fail(.generic, 0, "Deflate failed");
        try sections.append(self.arena, try chunk(self.arena, "IDAT", compressed));
        if (text_count < 0) {
            try sections.append(self.arena, try textChunk(self, "Software", "@lunapaint/png-codec"));
        } else {
            for (texts.items) |item| try sections.append(self.arena, try textChunk(self, item.keyword, item.text));
        }
        try sections.append(self.arena, try chunk(self.arena, "IEND", &.{}));
        var total: usize = 0;
        for (sections.items) |section| total += section.len;
        const png = try self.arena.alloc(u8, total);
        var at: usize = 0;
        for (sections.items) |section| {
            @memcpy(png[at..][0..section.len], section);
            at += section.len;
        }
        self.png = png;
    }

    fn serialize(self: *Ctx) ![]u8 {
        var out = wire.List.init(self.parent);
        const status: u32 = switch (self.kind) {
            .none => 0,
            .encode_error => 3,
            .encode_warning => 4,
            .generic => 5,
        };
        try out.putU32(status);
        try out.putI32(self.throw_offset);
        try out.text(if (self.kind == .none) "" else self.throw_message);
        try out.text(self.png);
        try out.putU32(@intCast(self.warnings.items.len));
        for (self.warnings.items) |warning| {
            try out.putI32(warning.offset);
            try out.text(warning.message);
        }
        try out.putU32(@intCast(self.info.items.len));
        for (self.info.items) |message| try out.text(message);
        return out.finish();
    }
};

fn readI32(bytes: []const u8, cursor: *usize) i32 {
    if (cursor.* + 4 > bytes.len) return 0;
    const value = std.mem.readInt(i32, bytes[cursor.*..][0..4], .little);
    cursor.* += 4;
    return value;
}

fn readU8(bytes: []const u8, cursor: *usize) u8 {
    if (cursor.* >= bytes.len) return 0;
    const value = bytes[cursor.*];
    cursor.* += 1;
    return value;
}

fn readBytes(bytes: []const u8, cursor: *usize) []const u8 {
    const len: usize = @intCast(@max(readI32(bytes, cursor), 0));
    if (cursor.* + len > bytes.len) return &.{};
    const value = bytes[cursor.*..][0..len];
    cursor.* += len;
    return value;
}

fn sample(pixels: []const u8, index: usize, is16: bool) u32 {
    if (is16) {
        const at = index * 2;
        if (at + 1 >= pixels.len) return 0;
        return std.mem.readInt(u16, pixels[at..][0..2], .little);
    }
    if (index >= pixels.len) return 0;
    return pixels[index];
}

fn chunk(allocator: std.mem.Allocator, kind: []const u8, data: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, 12 + data.len);
    std.mem.writeInt(u32, out[0..4], @intCast(data.len), .big);
    @memcpy(out[4..8], kind[0..4]);
    @memcpy(out[8..][0..data.len], data);
    const sum = crc.hashParts(&.{ kind[0..4], data });
    std.mem.writeInt(u32, out[8 + data.len ..][0..4], sum, .big);
    return out;
}

fn ihdrChunk(allocator: std.mem.Allocator, width: u32, height: u32, depth: u8, color: u8) ![]u8 {
    var data: [13]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], width, .big);
    std.mem.writeInt(u32, data[4..8], height, .big);
    data[8] = depth;
    data[9] = color;
    data[10] = 0;
    data[11] = 0;
    data[12] = 0;
    return chunk(allocator, "IHDR", &data);
}

fn plteChunk(allocator: std.mem.Allocator, colors: []const u64) ![]u8 {
    const data = try allocator.alloc(u8, colors.len * 3);
    for (colors, 0..) |color, index| {
        data[index * 3] = @truncate(color >> 48);
        data[index * 3 + 1] = @truncate(color >> 32);
        data[index * 3 + 2] = @truncate(color >> 16);
    }
    return chunk(allocator, "PLTE", data);
}

fn trnsChunk(allocator: std.mem.Allocator, color: u8, is16: bool, colors: []const u64, r: u32, g: u32, b: u32) ![]u8 {
    if (color == 0) {
        var data: [2]u8 = undefined;
        std.mem.writeInt(u16, &data, @intCast(r), .big);
        return chunk(allocator, "tRNS", &data);
    }
    if (color == 2) {
        var data: [6]u8 = undefined;
        std.mem.writeInt(u16, data[0..2], @intCast(r), .big);
        std.mem.writeInt(u16, data[2..4], @intCast(g), .big);
        std.mem.writeInt(u16, data[4..6], @intCast(b), .big);
        return chunk(allocator, "tRNS", &data);
    }
    const data = try allocator.alloc(u8, colors.len);
    for (colors, data) |item, *alpha| alpha.* = @truncate(item);
    _ = is16;
    return chunk(allocator, "tRNS", data);
}

fn textChunk(ctx: *Ctx, keyword: []const u8, text: []const u8) ![]u8 {
    if (keyword.len == 0 or keyword.len > 79) {
        const message = try ctx.fmt("tEXt: Invalid keyword length: 0 < {d} < 80", .{keyword.len});
        return ctx.fail(.encode_error, 0, message);
    }
    const data = try ctx.arena.alloc(u8, keyword.len + 1 + text.len);
    @memcpy(data[0..keyword.len], keyword);
    data[keyword.len] = 0;
    @memcpy(data[keyword.len + 1 ..], text);
    return chunk(ctx.arena, "tEXt", data);
}

fn paeth(a: i32, b: i32, c: i32) i32 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn filteredByte(filter: u8, raw: []const u8, index: usize, bpp: usize, row_bytes: usize, first: bool) u8 {
    const value: i32 = raw[index];
    const left: i32 = if (first or index < bpp) 0 else raw[index - bpp];
    const up: i32 = if (index < row_bytes) 0 else raw[index - row_bytes];
    const diag: i32 = if (first or index < row_bytes + bpp) 0 else raw[index - row_bytes - bpp];
    const result: i32 = switch (filter) {
        1 => value - left,
        2 => value - up,
        3 => value - @divFloor(left + up, 2),
        4 => value - paeth(left, up, diag),
        else => value,
    };
    return @intCast(@mod(result + 256, 256));
}

fn filterImage(
    allocator: std.mem.Allocator,
    pixels: []const u8,
    width: u32,
    height: u32,
    is16: bool,
    color: u8,
    palette: *std.AutoHashMap(u64, u8),
    pattern: ?[]const u8,
) ![]u8 {
    const element: usize = if (is16) 2 else 1;
    const channels_out: []const u8 = switch (color) {
        0 => &[_]u8{0},
        2 => &[_]u8{ 0, 1, 2 },
        4 => &[_]u8{ 0, 3 },
        6 => &[_]u8{ 0, 1, 2, 3 },
        else => &[_]u8{0},
    };
    if (color == 3) {
        const out = try allocator.alloc(u8, @as(usize, height) * (width + 1));
        var y: u32 = 0;
        var pixel: usize = 0;
        while (y < height) : (y += 1) {
            out[@as(usize, y) * (width + 1)] = 0;
            var x: u32 = 0;
            while (x < width) : (x += 1) {
                const key = colorKey(pixels, pixel, is16);
                out[@as(usize, y) * (width + 1) + 1 + x] = palette.get(key) orelse 0;
                pixel += 4;
            }
        }
        return out;
    }
    const bytes_per_channel = channels_out.len * element;
    const row_data = @as(usize, width) * bytes_per_channel;
    const out = try allocator.alloc(u8, @as(usize, height) * (row_data + 1));
    const bpp = 4 * element;
    const source_row = bpp * @as(usize, width);
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const filter: u8 = if (pattern) |items| items[y % items.len] else pickFilter(pixels, width, is16, color, y, channels_out, bpp, source_row);
        out[@as(usize, y) * (row_data + 1)] = filter;
        var dest = @as(usize, y) * (row_data + 1) + 1;
        var x: u32 = 0;
        var pixel = @as(usize, y) * width * 4;
        while (x < width) : (x += 1) {
            for (channels_out) |channel| {
                var byte: usize = element;
                while (byte > 0) {
                    byte -= 1;
                    const index = (pixel + channel) * element + byte;
                    out[dest] = filteredByte(filter, pixels, index, bpp, source_row, x == 0);
                    dest += 1;
                }
            }
            pixel += 4;
        }
    }
    return out;
}

fn colorKey(pixels: []const u8, pixel: usize, is16: bool) u64 {
    const r = sample(pixels, pixel, is16);
    const g = sample(pixels, pixel + 1, is16);
    const b = sample(pixels, pixel + 2, is16);
    const a = sample(pixels, pixel + 3, is16);
    return (@as(u64, r) << 48) | (@as(u64, g) << 32) | (@as(u64, b) << 16) | a;
}

fn pickFilter(pixels: []const u8, width: u32, is16: bool, color: u8, y: u32, channels_out: []const u8, bpp: usize, source_row: usize) u8 {
    _ = is16;
    _ = color;
    const element = bpp / 4;
    var best: u8 = 0;
    var best_sum: u64 = std.math.maxInt(u64);
    var filter: u8 = 0;
    while (filter < 5) : (filter += 1) {
        var sum: u64 = 0;
        var x: u32 = 0;
        var pixel = @as(usize, y) * width * 4;
        const line = pixel;
        while (x < width) : (x += 1) {
            for (channels_out) |channel| {
                var byte: usize = element;
                while (byte > 0) {
                    byte -= 1;
                    const index = (pixel + channel) * element + byte;
                    sum += filteredByte(filter, pixels, index, bpp, source_row, pixel == line);
                }
            }
            pixel += 4;
        }
        if (sum < best_sum) {
            best_sum = sum;
            best = filter;
        }
    }
    return best;
}
