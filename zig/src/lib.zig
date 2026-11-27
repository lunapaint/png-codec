//! wasm32-freestanding exports. JavaScript owns the input bytes and copies
//! results out before the next call.

const std = @import("std");
const crc = @import("crc.zig");
const decode = @import("decode.zig");
const encode = @import("encode.zig");

const allocator = std.heap.wasm_allocator;

var result: []u8 = &.{};

export fn alloc(len: u32) u32 {
    const slice = allocator.alloc(u8, len) catch return 0;
    return @intFromPtr(slice.ptr);
}

export fn dealloc(ptr: u32, len: u32) void {
    if (ptr == 0 or len == 0) return;
    allocator.free(@as([*]u8, @ptrFromInt(ptr))[0..len]);
}

export fn result_ptr() u32 {
    if (result.len == 0) return 0;
    return @intFromPtr(result.ptr);
}

export fn result_len() u32 {
    return @intCast(result.len);
}

export fn crc32(ptr: u32, len: u32) u32 {
    if (len == 0) return crc.hash("");
    return crc.hash(@as([*]const u8, @ptrFromInt(ptr))[0..len]);
}

export fn crc_table_ptr() u32 {
    return @intFromPtr(&crc.table);
}

fn replaceResult(bytes: []u8) void {
    if (result.len != 0) allocator.free(result);
    result = bytes;
}

export fn check_signature(ptr: u32, len: u32) void {
    const input = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    replaceResult(decode.checkSignature(allocator, input));
}

export fn decode_png(ptr: u32, len: u32, force32: u32, strict: u32, mask: u32) void {
    const input = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    replaceResult(decode.run(allocator, input, force32 != 0, strict != 0, mask));
}

export fn encode_png(opt_ptr: u32, opt_len: u32, pix_ptr: u32, pix_len: u32) void {
    const options = @as([*]const u8, @ptrFromInt(opt_ptr))[0..opt_len];
    const pixels = @as([*]const u8, @ptrFromInt(pix_ptr))[0..pix_len];
    replaceResult(encode.run(allocator, options, pixels));
}
