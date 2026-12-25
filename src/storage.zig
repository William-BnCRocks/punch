//! Hands out parts of a buffer that the caller supplied, from front to back.

const std = @import("std");

pub const Storage = struct {
    buffer: []u8,
    used: usize = 0,

    /// The part that is still free. Add what you keep of it to `used`.
    pub fn free(self: *const Storage) []u8 {
        return self.buffer[self.used..];
    }

    pub fn items(self: *Storage, comptime Item: type, count: usize) error{NoSpaceLeft}![]Item {
        if (count == 0) return &.{};
        const rest = self.free();
        const padding = std.mem.alignPointerOffset(rest.ptr, @alignOf(Item)) orelse return error.NoSpaceLeft;
        const size = std.math.mul(usize, count, @sizeOf(Item)) catch return error.NoSpaceLeft;
        if (padding > rest.len or size > rest.len - padding) return error.NoSpaceLeft;
        self.used += padding + size;
        const first: [*]Item = @ptrCast(@alignCast(rest.ptr + padding));
        return first[0..count];
    }
};

const testing = std.testing;

test "storage: items are aligned and bounded" {
    var buffer: [64]u8 align(8) = undefined;
    for (0..8) |offset| {
        var storage: Storage = .{ .buffer = buffer[offset..] };
        const words = try storage.items(u64, 3);
        try testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), 8));
        @memset(words, 1);
        try testing.expectEqual(24 + (8 - offset) % 8, storage.used);
        try testing.expectError(error.NoSpaceLeft, storage.items(u64, 8));
        try testing.expectError(error.NoSpaceLeft, storage.items(u64, std.math.maxInt(usize)));
        try testing.expectEqual(0, (try storage.items(u64, 0)).len);
    }
    var empty: Storage = .{ .buffer = &.{} };
    try testing.expectEqual(3, (try empty.items(struct {}, 3)).len);
    try testing.expectError(error.NoSpaceLeft, empty.items(u8, 1));
}
