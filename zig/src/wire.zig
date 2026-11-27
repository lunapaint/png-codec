//! Little-endian result buffers read by the JavaScript wrapper.

const std = @import("std");

pub const List = struct {
    bytes: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) List {
        return .{ .allocator = allocator };
    }

    pub fn putU8(self: *List, value: u8) !void {
        try self.bytes.append(self.allocator, value);
    }

    pub fn bytesRaw(self: *List, value: []const u8) !void {
        try self.bytes.appendSlice(self.allocator, value);
    }

    pub fn putU32(self: *List, value: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.bytesRaw(&buf);
    }

    pub fn putI32(self: *List, value: i32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(i32, &buf, value, .little);
        try self.bytesRaw(&buf);
    }

    pub fn putU16(self: *List, value: u16) !void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, value, .little);
        try self.bytesRaw(&buf);
    }

    pub fn putF64(self: *List, value: f64) !void {
        try self.putU8(0);
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, @bitCast(value), .little);
        try self.bytesRaw(&buf);
    }

    pub fn nan(self: *List) !void {
        try self.putU8(1);
        try self.putU32(0);
        try self.putU32(0);
    }

    pub fn text(self: *List, value: []const u8) !void {
        try self.putU32(@intCast(value.len));
        try self.bytesRaw(value);
    }

    pub fn finish(self: *List) ![]u8 {
        return self.bytes.toOwnedSlice(self.allocator);
    }
};
