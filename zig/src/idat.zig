//! PNG scanline reconstruction and expansion to RGBA.
//! Filter arithmetic follows the JavaScript decoder, including its use of the
//! fractional bytes-per-pixel value inside the reconstruction functions.

const std = @import("std");

pub const Header = struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8,
    interlace: u8,
};

pub const Trns = union(enum) {
    none,
    gray: u16,
    rgb: [3]u16,
    indexed: []const u8,
};

pub const Error = error{
    OutOfMemory,
    BadFilter,
    BadPalette,
};

pub const Failure = struct {
    filter: u8 = 0,
    palette_index: i32 = 0,
};

fn channels(color_type: u8) u32 {
    return switch (color_type) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => 0,
    };
}

fn bytesPerLine(color_type: u8, bit_depth: u8, width: u32) u32 {
    const bits = channels(color_type) * @as(u32, bit_depth) * width;
    return (bits + 7) / 8;
}

fn bppFloat(color_type: u8, bit_depth: u8) f64 {
    return @as(f64, @floatFromInt(channels(color_type) * @as(u32, bit_depth))) / 8.0;
}

fn bppCeil(color_type: u8, bit_depth: u8) u32 {
    return @intFromFloat(@ceil(bppFloat(color_type, bit_depth)));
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

fn toU8(value: f64) u8 {
    if (!std.math.isFinite(value)) return 0;
    const truncated: i64 = @intFromFloat(std.math.trunc(value));
    return @intCast(@mod(truncated, 256));
}

fn at(bytes: []const u8, index: i32) ?u8 {
    if (index < 0 or index >= bytes.len) return null;
    return bytes[@intCast(index)];
}

fn floorIndex(value: f64) i32 {
    return @intFromFloat(@floor(value));
}

/// Reconstruct one filtered byte. A missing input becomes 0, matching a
/// JavaScript `NaN` stored into a `Uint8Array`.
fn reconstruct(
    filter: u8,
    filt: []const u8,
    filt_x: usize,
    recon: []u8,
    recon_x: usize,
    bpp_f: f64,
    row_bytes: u32,
    width: u32,
) u8 {
    const raw = at(filt, @intCast(filt_x)) orelse return 0;
    const x: f64 = @floatFromInt(recon_x);
    switch (filter) {
        0 => return raw,
        1 => {
            const left = at(recon, floorIndex(x - bpp_f)) orelse return 0;
            return @intCast(@mod(@as(i32, raw) + left, 256));
        },
        2 => {
            const up_i = floorIndex(x - @as(f64, @floatFromInt(width)) * bpp_f);
            if (up_i < 0) return raw;
            const up = at(recon, up_i) orelse return 0;
            return @intCast(@mod(@as(i32, raw) + up, 256));
        },
        3 => {
            const left_i = floorIndex(x - bpp_f);
            const up_i = floorIndex(x - @as(f64, @floatFromInt(width)) * bpp_f);
            const left: i32 = if (left_i < 0) 0 else (at(recon, left_i) orelse return 0);
            const up: i32 = if (up_i < 0) 0 else (at(recon, up_i) orelse return 0);
            return toU8(@as(f64, @floatFromInt(raw)) + @floor(@as(f64, @floatFromInt(left + up))) / 2.0);
        },
        4 => {
            const ceil_bpp = @ceil(bpp_f);
            const left_i = floorIndex(x - ceil_bpp);
            const up_i = floorIndex(x - @as(f64, @floatFromInt(row_bytes)));
            const diag_i = floorIndex(x - @as(f64, @floatFromInt(row_bytes)) - ceil_bpp);
            const left: i32 = if (left_i < 0) 0 else (at(recon, left_i) orelse return 0);
            const up: i32 = if (up_i < 0) 0 else (at(recon, up_i) orelse return 0);
            const diag: i32 = if (diag_i < 0) 0 else (at(recon, diag_i) orelse return 0);
            return @intCast(@mod(@as(i32, raw) + paeth(left, up, diag), 256));
        },
        else => return 0,
    }
}

fn defilter(
    allocator: std.mem.Allocator,
    header: Header,
    data: []const u8,
    start: usize,
    width: u32,
    height: u32,
    fail: *Failure,
) Error![]u8 {
    const bpp_f = bppFloat(header.color_type, header.bit_depth);
    const bpp = bppCeil(header.color_type, header.bit_depth);
    const row_bytes = bytesPerLine(header.color_type, header.bit_depth, width);
    const out = allocator.alloc(u8, @as(usize, row_bytes) * height) catch return error.OutOfMemory;
    @memset(out, 0);
    var i: usize = 0;
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        var line = start + @as(usize, y) * (@as(usize, row_bytes) + 1);
        if (line >= data.len) break;
        const filter = data[line];
        line += 1;
        var pixel: u32 = 1;
        var x: u32 = 0;
        switch (filter) {
            0, 1 => {
                while (x < bpp) : (x += 1) {
                    if (i < out.len) out[i] = at(data, @intCast(line + x)) orelse 0;
                    i += 1;
                }
            },
            3 => {
                while (x < bpp) : (x += 1) {
                    const bi = @as(i32, @intCast(i)) - @as(i32, @intCast(width * bpp));
                    const up: i32 = if (bi < 0) 0 else (at(out, bi) orelse 0);
                    const raw = at(data, @intCast(line + x)) orelse 0;
                    if (i < out.len) out[i] = toU8(@as(f64, @floatFromInt(raw)) + @floor(@as(f64, @floatFromInt(up))) / 2.0);
                    i += 1;
                }
            },
            2 => pixel = 0,
            4 => {
                while (x < bpp) : (x += 1) {
                    const bi = @as(i32, @intCast(i)) - @as(i32, @intCast(row_bytes));
                    const up: i32 = if (bi < 0) 0 else (at(out, bi) orelse 0);
                    const raw = at(data, @intCast(line + x)) orelse 0;
                    if (i < out.len) out[i] = @intCast(@mod(@as(i32, raw) + paeth(0, up, 0), 256));
                    i += 1;
                }
            },
            else => {},
        }
        if (header.bit_depth >= 8) {
            if (filter > 4 and pixel < width) {
                fail.filter = filter;
                return error.BadFilter;
            }
            while (pixel < width) : (pixel += 1) {
                var byte: u32 = 0;
                while (byte < bpp) : (byte += 1) {
                    if (i < out.len) {
                        out[i] = reconstruct(filter, data, line + @as(usize, pixel) * bpp + byte, out, i, bpp_f, row_bytes, width);
                    }
                    i += 1;
                }
            }
        } else {
            if (filter > 4 and pixel < row_bytes) {
                fail.filter = filter;
                return error.BadFilter;
            }
            if (pixel != 0 and i >= pixel) i -= pixel;
            const row_start = i;
            x = pixel;
            while (x < row_bytes) : (x += 1) {
                const dest = row_start + x;
                if (dest < out.len) {
                    out[dest] = reconstruct(filter, data, line + x, out, dest, bpp_f, row_bytes, width);
                }
            }
            i = row_start + row_bytes;
        }
    }
    return out;
}

const x_start = [_]u32{ 0, 4, 0, 2, 0, 1, 0 };
const y_start = [_]u32{ 0, 0, 4, 0, 2, 0, 1 };
const x_gap = [_]u32{ 8, 8, 4, 4, 2, 2, 1 };
const y_gap = [_]u32{ 8, 8, 8, 4, 4, 2, 2 };

fn deinterlace(allocator: std.mem.Allocator, header: Header, data: []const u8, fail: *Failure) Error![]u8 {
    const bpp_f = bppFloat(header.color_type, header.bit_depth);
    const bpp = bppCeil(header.color_type, header.bit_depth);
    const stride = bytesPerLine(header.color_type, header.bit_depth, header.width);
    const out = allocator.alloc(u8, @as(usize, stride) * header.height) catch return error.OutOfMemory;
    @memset(out, 0);
    const pixels_per_byte: u32 = if (header.bit_depth == 0) 1 else 8 / header.bit_depth;
    const max_value: u32 = (@as(u32, 1) << @intCast(header.bit_depth)) - 1;
    var data_pointer: usize = 0;
    for (0..7) |pass| {
        const pass_w = if (header.width <= x_start[pass]) 0 else (header.width - x_start[pass] + x_gap[pass] - 1) / x_gap[pass];
        const pass_h = if (header.height <= y_start[pass]) 0 else (header.height - y_start[pass] + y_gap[pass] - 1) / y_gap[pass];
        if (pass_w == 0 or pass_h == 0) continue;
        const pass_stride = bytesPerLine(header.color_type, header.bit_depth, pass_w);
        const rows_row = try defilter(allocator, header, data, data_pointer, pass_w, pass_h, fail);
        var y: u32 = 0;
        while (y < pass_h) : (y += 1) {
            var cursor = @as(f64, @floatFromInt((y_start[pass] + y * y_gap[pass]) * stride)) + @as(f64, @floatFromInt(x_start[pass])) * bpp_f;
            var x: u32 = 0;
            while (x < pass_w) : (x += 1) {
                if (header.bit_depth < 8) {
                    const rows_index = @as(usize, y) * pass_stride + @as(usize, @intFromFloat(@floor(@as(f64, @floatFromInt(x)) * bpp_f)));
                    var value: u32 = if (rows_index < rows_row.len) rows_row[rows_index] else 0;
                    const shift = ((pixels_per_byte - (x % pixels_per_byte)) - 1) * header.bit_depth;
                    value >>= @intCast(shift);
                    value &= max_value;
                    const frac = cursor - @floor(cursor);
                    const result_shift = (@as(f64, @floatFromInt(pixels_per_byte - 1)) - frac * @as(f64, @floatFromInt(pixels_per_byte))) * @as(f64, @floatFromInt(header.bit_depth));
                    value <<= @intCast(@as(u32, @intFromFloat(result_shift)));
                    const dest = @as(usize, @intFromFloat(@floor(cursor)));
                    if (dest < out.len) out[dest] |= @intCast(value);
                } else {
                    const src = (@as(usize, y) * pass_w + x) * bpp;
                    const dest = @as(usize, @intFromFloat(cursor));
                    var j: u32 = 0;
                    while (j < bpp) : (j += 1) {
                        if (dest + j < out.len and src + j < rows_row.len) out[dest + j] = rows_row[src + j];
                    }
                }
                cursor += @as(f64, @floatFromInt(x_gap[pass])) * bpp_f;
                x += 0;
            }
        }
        data_pointer += @as(usize, pass_h) * (@as(usize, pass_stride) + 1);
    }
    return out;
}

fn sample(out: []u8, is16: bool, index: usize, value: u32) void {
    if (is16) {
        const at_byte = index * 2;
        if (at_byte + 1 < out.len) std.mem.writeInt(u16, out[at_byte..][0..2], @intCast(value), .little);
    } else if (index < out.len) {
        out[index] = @intCast(value);
    }
}

fn putPalette(palette: []const u8, out: []u8, is16: bool, index: usize, color: u32, fail: *Failure) Error!void {
    if (color >= palette.len / 3) {
        fail.palette_index = @intCast(color);
        return error.BadPalette;
    }
    const base = color * 3;
    sample(out, is16, index, palette[base]);
    sample(out, is16, index + 1, palette[base + 1]);
    sample(out, is16, index + 2, palette[base + 2]);
    sample(out, is16, index + 3, 255);
}

pub fn expand(
    allocator: std.mem.Allocator,
    header: Header,
    data: []const u8,
    palette: ?[]const u8,
    trns: Trns,
    fail: *Failure,
) Error![]u8 {
    const rows = if (header.interlace == 1)
        try deinterlace(allocator, header, data, fail)
    else
        try defilter(allocator, header, data, 0, header.width, header.height, fail);
    const is16 = header.bit_depth == 16;
    const sample_bytes: usize = if (is16) 2 else 1;
    const out = allocator.alloc(u8, @as(usize, header.width) * header.height * 4 * sample_bytes) catch return error.OutOfMemory;
    @memset(out, 0);
    const bpp = bppCeil(header.color_type, header.bit_depth);
    const stride = bytesPerLine(header.color_type, header.bit_depth, header.width);
    const max_encoded = (@as(u32, 1) << @intCast(header.bit_depth)) - 1;
    const max_data: u32 = if (is16) 65535 else 255;
    const opaque_value: u32 = max_data;

    var y: u32 = 0;
    while (y < header.height) : (y += 1) {
        var x: u32 = 0;
        while (x < header.width) : (x += 1) {
            const dest = (@as(usize, y) * header.width + x) * 4;
            switch (header.color_type) {
                0 => {
                    var gray: u32 = 0;
                    if (header.bit_depth < 8) {
                        const ppb = 8 / header.bit_depth;
                        const rows_index = @as(usize, y) * stride + (x * header.bit_depth) / 8;
                        gray = if (rows_index < rows.len) rows[rows_index] else 0;
                        const shift = ((ppb - (x % ppb)) - 1) * header.bit_depth;
                        gray >>= @intCast(shift);
                        gray &= max_encoded;
                        gray *= max_data / max_encoded;
                    } else if (is16) {
                        const p = (@as(usize, y) * header.width + x) * bpp;
                        const hi: u32 = if (p < rows.len) rows[p] else 0;
                        const lo: u32 = if (p + 1 < rows.len) rows[p + 1] else 0;
                        gray = (hi << 8) | lo;
                    } else {
                        const p = (@as(usize, y) * header.width + x) * bpp;
                        gray = if (p < rows.len) rows[p] else 0;
                    }
                    sample(out, is16, dest, gray);
                    sample(out, is16, dest + 1, gray);
                    sample(out, is16, dest + 2, gray);
                    sample(out, is16, dest + 3, opaque_value);
                },
                4 => {
                    const p = (@as(usize, y) * header.width + x) * bpp;
                    var gray: u32 = 0;
                    var alpha: u32 = 0;
                    if (is16) {
                        gray = word(rows, p);
                        alpha = word(rows, p + 2);
                    } else {
                        gray = if (p < rows.len) rows[p] else 0;
                        alpha = if (p + 1 < rows.len) rows[p + 1] else 0;
                    }
                    sample(out, is16, dest, gray);
                    sample(out, is16, dest + 1, gray);
                    sample(out, is16, dest + 2, gray);
                    sample(out, is16, dest + 3, alpha);
                },
                3 => {
                    const colors = palette orelse {
                        fail.palette_index = -1;
                        return error.BadPalette;
                    };
                    var color: u32 = 0;
                    if (header.bit_depth < 8) {
                        const ppb = 8 / header.bit_depth;
                        const rows_index = @as(usize, y) * stride + (x * header.bit_depth) / 8;
                        color = if (rows_index < rows.len) rows[rows_index] else 0;
                        const shift = ((ppb - (x % ppb)) - 1) * header.bit_depth;
                        color >>= @intCast(shift);
                        color &= max_encoded;
                    } else {
                        const p = @as(usize, y) * header.width + x;
                        color = if (p < rows.len) rows[p] else 0;
                    }
                    try putPalette(colors, out, is16, dest, color, fail);
                    if (trns == .indexed and color < trns.indexed.len) {
                        sample(out, is16, dest + 3, trns.indexed[color]);
                    }
                },
                2 => {
                    const p = (@as(usize, y) * header.width + x) * bpp;
                    if (is16) {
                        sample(out, true, dest, word(rows, p));
                        sample(out, true, dest + 1, word(rows, p + 2));
                        sample(out, true, dest + 2, word(rows, p + 4));
                    } else {
                        sample(out, false, dest, if (p < rows.len) rows[p] else 0);
                        sample(out, false, dest + 1, if (p + 1 < rows.len) rows[p + 1] else 0);
                        sample(out, false, dest + 2, if (p + 2 < rows.len) rows[p + 2] else 0);
                    }
                    sample(out, is16, dest + 3, opaque_value);
                },
                6 => {
                    const p = (@as(usize, y) * header.width + x) * bpp;
                    if (is16) {
                        sample(out, true, dest, word(rows, p));
                        sample(out, true, dest + 1, word(rows, p + 2));
                        sample(out, true, dest + 2, word(rows, p + 4));
                        sample(out, true, dest + 3, word(rows, p + 6));
                    } else {
                        sample(out, false, dest, if (p < rows.len) rows[p] else 0);
                        sample(out, false, dest + 1, if (p + 1 < rows.len) rows[p + 1] else 0);
                        sample(out, false, dest + 2, if (p + 2 < rows.len) rows[p + 2] else 0);
                        sample(out, false, dest + 3, if (p + 3 < rows.len) rows[p + 3] else 0);
                    }
                },
                else => {},
            }
        }
    }

    switch (trns) {
        .gray => |shade| if (header.color_type == 0) {
            const scaled = (max_data / max_encoded) * @as(u32, shade);
            var i: usize = 0;
            while (i < header.width * header.height) : (i += 1) {
                if (getSample(out, is16, i * 4) == scaled) sample(out, is16, i * 4 + 3, 0);
            }
        },
        .rgb => |rgb| if (header.color_type == 2) {
            const scaled = [_]u32{
                (max_data / max_encoded) * rgb[0],
                (max_data / max_encoded) * rgb[1],
                (max_data / max_encoded) * rgb[2],
            };
            var i: usize = 0;
            while (i < header.width * header.height) : (i += 1) {
                if (getSample(out, is16, i * 4) == scaled[0] and
                    getSample(out, is16, i * 4 + 1) == scaled[1] and
                    getSample(out, is16, i * 4 + 2) == scaled[2])
                {
                    sample(out, is16, i * 4 + 3, 0);
                }
            }
        },
        else => {},
    }
    return out;
}

fn word(bytes: []const u8, index: usize) u32 {
    const hi: u32 = if (index < bytes.len) bytes[index] else 0;
    const lo: u32 = if (index + 1 < bytes.len) bytes[index + 1] else 0;
    return (hi << 8) | lo;
}

fn getSample(bytes: []u8, is16: bool, index: usize) u32 {
    if (is16) {
        const at_byte = index * 2;
        if (at_byte + 1 >= bytes.len) return 0;
        return std.mem.readInt(u16, bytes[at_byte..][0..2], .little);
    }
    if (index >= bytes.len) return 0;
    return bytes[index];
}
