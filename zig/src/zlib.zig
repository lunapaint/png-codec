//! zlib (RFC 1950) inflate and deflate used by PNG IDAT and compressed text.

const std = @import("std");

pub const Error = error{
    BadZlibHeader,
    WrongZlibChecksum,
    InvalidMatch,
    InvalidCode,
    WrongStoredBlockNlen,
    InvalidBlockType,
    InvalidDynamicBlockHeader,
    OversubscribedHuffmanTree,
    IncompleteHuffmanTree,
    MissingEndOfBlockCode,
    EndOfStream,
    ReadFailed,
    OutOfMemory,
    WriteFailed,
};

pub fn message(err: Error) []const u8 {
    return switch (err) {
        error.WrongZlibChecksum => "incorrect data check",
        error.InvalidMatch => "invalid distance too far back",
        error.BadZlibHeader => "incorrect header check",
        error.InvalidBlockType => "invalid block type",
        error.WrongStoredBlockNlen => "invalid stored block lengths",
        error.EndOfStream, error.ReadFailed => "unexpected end of file",
        error.InvalidCode => "invalid literal/length code",
        error.InvalidDynamicBlockHeader => "invalid code lengths set",
        error.OversubscribedHuffmanTree => "oversubscribed dynamic bit lengths tree",
        error.IncompleteHuffmanTree => "incomplete dynamic bit lengths tree",
        error.MissingEndOfBlockCode => "invalid code -- missing end-of-block",
        error.OutOfMemory => "out of memory",
        error.WriteFailed => "write failed",
    };
}

fn mapDecompress(err: std.compress.flate.Decompress.Error) Error {
    return switch (err) {
        error.BadGzipHeader, error.WrongGzipChecksum, error.WrongGzipSize => error.BadZlibHeader,
        error.BadZlibHeader => error.BadZlibHeader,
        error.WrongZlibChecksum => error.WrongZlibChecksum,
        error.InvalidCode => error.InvalidCode,
        error.InvalidMatch => error.InvalidMatch,
        error.WrongStoredBlockNlen => error.WrongStoredBlockNlen,
        error.InvalidBlockType => error.InvalidBlockType,
        error.InvalidDynamicBlockHeader => error.InvalidDynamicBlockHeader,
        error.ReadFailed => error.ReadFailed,
        error.OversubscribedHuffmanTree => error.OversubscribedHuffmanTree,
        error.IncompleteHuffmanTree => error.IncompleteHuffmanTree,
        error.MissingEndOfBlockCode => error.MissingEndOfBlockCode,
        error.EndOfStream => error.EndOfStream,
    };
}

pub fn inflate(allocator: std.mem.Allocator, src: []const u8) Error![]u8 {
    var input: std.Io.Reader = .fixed(src);
    const window = allocator.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory;
    defer allocator.free(window);
    var decompress: std.compress.flate.Decompress = .init(&input, .zlib, window);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    _ = decompress.reader.streamRemaining(&out.writer) catch |err| switch (err) {
        error.ReadFailed => return mapDecompress(decompress.err orelse error.ReadFailed),
        error.WriteFailed => return error.WriteFailed,
    };
    const plain = out.toOwnedSlice() catch return error.OutOfMemory;
    errdefer allocator.free(plain);
    const expected = switch (decompress.container_metadata) {
        .zlib => |zlib| zlib.adler,
        else => return plain,
    };
    if (std.hash.Adler32.hash(plain) != expected) {
        allocator.free(plain);
        return error.WrongZlibChecksum;
    }
    return plain;
}

pub fn deflate(allocator: std.mem.Allocator, src: []const u8) Error![]u8 {
    const capacity = @max(src.len + 64, 64);
    var out = std.Io.Writer.Allocating.initCapacity(allocator, capacity) catch return error.OutOfMemory;
    errdefer out.deinit();
    const window = allocator.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory;
    defer allocator.free(window);
    var comp = std.compress.flate.Compress.init(&out.writer, window, .zlib, .default) catch return error.WriteFailed;
    comp.writer.writeAll(src) catch return error.WriteFailed;
    comp.finish() catch return error.WriteFailed;
    return out.toOwnedSlice() catch error.OutOfMemory;
}
