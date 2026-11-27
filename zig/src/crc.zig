//! PNG CRC-32 (ISO-3309 / ITU-T V.42), matching the library's JavaScript table.

const std = @import("std");

pub const table: [256]u32 = blk: {
    @setEvalBranchQuota(10000);
    var out: [256]u32 = undefined;
    for (0..256) |n| {
        var c: u32 = @intCast(n);
        for (0..8) |_| {
            if (c & 1 != 0) {
                c = 0xEDB88320 ^ (c >> 1);
            } else {
                c >>= 1;
            }
        }
        out[n] = c;
    }
    break :blk out;
};

pub fn update(crc: u32, data: []const u8) u32 {
    var c = crc;
    for (data) |byte| {
        c = table[(c ^ byte) & 0xFF] ^ (c >> 8);
    }
    return c;
}

pub fn hash(data: []const u8) u32 {
    return update(0xFFFFFFFF, data) ^ 0xFFFFFFFF;
}

pub fn hashParts(parts: []const []const u8) u32 {
    var c: u32 = 0xFFFFFFFF;
    for (parts) |part| c = update(c, part);
    return c ^ 0xFFFFFFFF;
}
