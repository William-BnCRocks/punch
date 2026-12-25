//! Percent-encoding, for the paths and queries of URLs.

const std = @import("std");
const Writer = std.Io.Writer;

pub fn isUnreserved(byte: u8) bool {
    return switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

pub fn encode(text: []const u8, writer: *Writer) Writer.Error!void {
    for (text) |byte| {
        if (isUnreserved(byte)) {
            try writer.writeByte(byte);
        } else {
            try writer.print("%{X:0>2}", .{byte});
        }
    }
}

/// Encodes what is written to `interface` and passes it on to `out`.
pub const Encoder = struct {
    out: *Writer,
    interface: Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(interface: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Encoder = @alignCast(@fieldParentPtr("interface", interface));
        var written: usize = 0;
        for (data, 1..) |text, position| {
            for (0..if (position == data.len) splat else 1) |_| {
                try encode(text, self.out);
                written += text.len;
            }
        }
        return written;
    }
};

pub const DecodeError = error{ InvalidEncoding, NoSpaceLeft };

/// In a query a plus sign stands for a space, and in a path for itself.
pub fn decode(text: []const u8, out: []u8, plus: enum { literal, space }) DecodeError![]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (len += 1) {
        if (len == out.len) return error.NoSpaceLeft;
        if (text[index] != '%') {
            out[len] = if (text[index] == '+' and plus == .space) ' ' else text[index];
            index += 1;
            continue;
        }
        if (text.len - index < 3) return error.InvalidEncoding;
        const high = std.fmt.charToDigit(text[index + 1], 16) catch return error.InvalidEncoding;
        const low = std.fmt.charToDigit(text[index + 2], 16) catch return error.InvalidEncoding;
        out[len] = high << 4 | low;
        index += 3;
    }
    return out[0..len];
}

const testing = std.testing;

test "percent: every byte survives a round trip" {
    var all: [256]u8 = undefined;
    for (&all, 0..) |*byte, i| byte.* = @intCast(i);
    var buffer: [3 * 256]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    var encoder: Encoder = .{ .out = &writer };
    try encoder.interface.writeAll(&all);
    var decoded: [256]u8 = undefined;
    try testing.expectEqualStrings(&all, try decode(writer.buffered(), &decoded, .literal));
    try testing.expectEqualStrings(&all, try decode(writer.buffered(), &decoded, .space));
    try testing.expectError(error.NoSpaceLeft, decode(writer.buffered(), decoded[0..255], .space));
}

test "percent: malformed escapes" {
    var out: [8]u8 = undefined;
    for ([_][]const u8{ "%", "a%4", "%g0", "%0g", "%%41" }) |text| {
        try testing.expectError(error.InvalidEncoding, decode(text, &out, .space));
    }
    try testing.expectEqualStrings("a b", try decode("a+b", &out, .space));
    try testing.expectEqualStrings("a+b", try decode("a+b", &out, .literal));
}
