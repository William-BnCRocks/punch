//! Bounded JSON encoding and decoding derived from a type.
//!
//! Supported types: `bool`, integers, `f32`, `f64`, exhaustive enums (as
//! strings), `[]const u8` (as a UTF-8 string), slices `[]const T`, fixed
//! arrays, structs, tagged unions, and optionals of all of the above. A fixed
//! array, which includes `[N]u8`, is a JSON array of exactly N items. A tagged
//! union is an object with one field, `{"rename":{"to":"b"}}`, and a member
//! without a payload has an empty object. Structs may be packed and fields may
//! have any alignment.
//!
//! The code follows the nesting of the type, which `MAX_DEPTH` bounds at
//! compile time, so input cannot make it recurse any deeper.

const std = @import("std");
const Storage = @import("storage.zig").Storage;
const Writer = std.Io.Writer;

/// Fields in one struct or union.
pub const MAX_FIELDS = 128;
/// Bytes in one string value, after escapes are decoded.
pub const MAX_STRING_BYTES = 4096;
/// Bytes in one object key or enum tag, after escapes are decoded.
pub const MAX_NAME_BYTES = 128;
/// Nested objects and arrays, including the outermost one.
pub const MAX_DEPTH = 16;
/// Items in one fixed array. A slice is bounded by the buffer it goes to.
pub const MAX_ARRAY_ITEMS = 1024;
pub const MAX_INPUT_BYTES = 1024 * 1024;

pub const StringifyError = error{
    NoSpaceLeft,
    StringTooLong,
    InvalidUtf8,
    NonFiniteNumber,
};

pub const WriteError = Writer.Error || error{ StringTooLong, InvalidUtf8, NonFiniteNumber };

pub const ParseError = error{
    InputTooLong,
    UnexpectedEnd,
    UnexpectedToken,
    TrailingData,
    TypeMismatch,
    UnknownField,
    DuplicateField,
    MissingField,
    InvalidString,
    InvalidUtf8,
    StringTooLong,
    InvalidNumber,
    Overflow,
    InvalidEnumTag,
    ArrayLengthMismatch,
    NoSpaceLeft,
};

/// Encodes `value` into `out` and returns the written part.
pub fn stringify(comptime T: type, value: T, out: []u8) StringifyError![]const u8 {
    var writer: Writer = .fixed(out);
    write(T, value, &writer) catch |err| return switch (err) {
        error.WriteFailed => error.NoSpaceLeft,
        else => |other| other,
    };
    return writer.buffered();
}

/// Encodes `value` into a writer.
pub fn write(comptime T: type, value: T, writer: *Writer) WriteError!void {
    comptime requireValue(T, 0);
    return writeValue(T, value, writer);
}

/// Decodes one JSON document. Strings and slices are stored in `buffer`, so
/// the result does not refer to `input`. A field may be absent only when it
/// has a default or is optional.
pub fn parse(comptime T: type, input: []const u8, buffer: []u8) ParseError!T {
    var storage: Storage = .{ .buffer = buffer };
    return parseStored(T, input, &storage);
}

/// `parse` for the other modules, which store more in the same buffer.
pub fn parseStored(comptime T: type, input: []const u8, storage: *Storage) ParseError!T {
    comptime requireValue(T, 0);
    if (input.len > MAX_INPUT_BYTES) return error.InputTooLong;
    var cursor: Cursor = .{ .input = input };
    const result = try readValue(T, &cursor, storage);
    cursor.skipWhitespace();
    if (cursor.index != input.len) return error.TrailingData;
    return result;
}

fn requireValue(comptime T: type, comptime depth: usize) void {
    @setEvalBranchQuota(1_000_000);
    if (depth > MAX_DEPTH) @compileError("JSON nesting exceeds MAX_DEPTH; is a type recursive? " ++ @typeName(T));
    switch (@typeInfo(T)) {
        .bool, .int => {},
        .float => if (T != f32 and T != f64) unsupported(T),
        .@"enum" => |info| {
            if (info.mode != .exhaustive) unsupported(T);
            for (info.field_names) |name| requireName(name);
        },
        .optional => |optional| {
            if (@typeInfo(optional.child) == .optional) unsupported(T);
            requireValue(optional.child, depth);
        },
        .array => |array| {
            if (array.len > MAX_ARRAY_ITEMS) @compileError("JSON array exceeds MAX_ARRAY_ITEMS: " ++ @typeName(T));
            requireValue(array.child, depth + 1);
        },
        .pointer => |pointer| if (T != []const u8) {
            if (pointer.size != .slice or T != []const pointer.child) unsupported(T);
            requireValue(pointer.child, depth + 1);
        },
        .@"struct" => |info| {
            if (info.is_tuple) unsupported(T);
            requireFields(T, info.field_names);
            for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ name);
                requireValue(Field, depth + 1);
            }
        },
        .@"union" => |info| {
            if (info.tag_type == null) unsupported(T);
            requireFields(T, info.field_names);
            for (info.field_types) |Member| if (Member != void) requireValue(Member, depth + 1);
        },
        else => unsupported(T),
    }
}

fn unsupported(comptime T: type) noreturn {
    @compileError("unsupported JSON type: " ++ @typeName(T));
}

fn requireFields(comptime T: type, comptime names: []const [:0]const u8) void {
    if (names.len > MAX_FIELDS) @compileError("JSON fields exceed MAX_FIELDS: " ++ @typeName(T));
    for (names) |name| requireName(name);
}

fn requireName(comptime name: []const u8) void {
    if (name.len > MAX_NAME_BYTES) @compileError("JSON name exceeds MAX_NAME_BYTES: " ++ name);
    for (name) |byte| {
        if (byte == '"' or byte == '\\' or !std.ascii.isPrint(byte)) {
            @compileError("JSON name has an unsupported character: " ++ name);
        }
    }
}

// Names and tags never need escaping, see `requireName`.
fn writeValue(comptime T: type, value: T, writer: *Writer) WriteError!void {
    switch (@typeInfo(T)) {
        .void => try writer.writeAll("{}"),
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int => try writer.print("{d}", .{value}),
        .float => {
            if (!std.math.isFinite(value)) return error.NonFiniteNumber;
            try writer.print("{e}", .{value});
        },
        .@"enum" => try writer.print("\"{s}\"", .{@tagName(value)}),
        .optional => |optional| {
            if (value) |payload| return writeValue(optional.child, payload, writer);
            try writer.writeAll("null");
        },
        .array => |array| try writeItems(array.child, &value, writer),
        .pointer => |pointer| {
            if (T == []const u8) return writeString(value, writer);
            try writeItems(pointer.child, value, writer);
        },
        .@"struct" => |info| {
            try writer.writeByte('{');
            inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
                try writer.writeAll(comptime (if (i == 0) "\"" else ",\"") ++ name ++ "\":");
                try writeValue(Field, @field(value, name), writer);
            }
            try writer.writeByte('}');
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                try writer.writeAll(comptime "{\"" ++ @tagName(tag) ++ "\":");
                try writeValue(@TypeOf(payload), payload, writer);
                try writer.writeByte('}');
            },
        },
        else => comptime unreachable,
    }
}

fn writeItems(comptime Item: type, items: []const Item, writer: *Writer) WriteError!void {
    try writer.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try writer.writeByte(',');
        try writeValue(Item, item, writer);
    }
    try writer.writeByte(']');
}

fn writeString(text: []const u8, writer: *Writer) WriteError!void {
    if (text.len > MAX_STRING_BYTES) return error.StringTooLong;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    try writer.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11, 12, 14...31 => try writer.print("\\u{x:0>4}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

fn readValue(comptime T: type, cursor: *Cursor, storage: *Storage) ParseError!T {
    const token = try cursor.peekToken();
    switch (@typeInfo(T)) {
        .void => _ = try readObject(struct {}, cursor, storage),
        .bool => switch (token) {
            't' => {
                try cursor.literal("true");
                return true;
            },
            'f' => {
                try cursor.literal("false");
                return false;
            },
            else => return error.TypeMismatch,
        },
        .int => {
            if (token != '-' and !std.ascii.isDigit(token)) return error.TypeMismatch;
            const text = try cursor.number();
            if (std.mem.findAny(u8, text, ".eE") != null) return error.TypeMismatch;
            return std.fmt.parseInt(T, text, 10) catch |err| switch (err) {
                error.Overflow => error.Overflow,
                error.InvalidCharacter => error.InvalidNumber,
            };
        },
        .float => {
            if (token != '-' and !std.ascii.isDigit(token)) return error.TypeMismatch;
            const value = std.fmt.parseFloat(T, try cursor.number()) catch return error.InvalidNumber;
            return if (std.math.isFinite(value)) value else error.Overflow;
        },
        .@"enum" => {
            if (token != '"') return error.TypeMismatch;
            var buffer: [MAX_NAME_BYTES]u8 = undefined;
            const name = cursor.string(&buffer, MAX_NAME_BYTES) catch |err| return switch (err) {
                error.StringTooLong => error.InvalidEnumTag,
                else => |other| other,
            };
            return std.meta.stringToEnum(T, name) orelse error.InvalidEnumTag;
        },
        .optional => |optional| {
            if (token != 'n') return try readValue(optional.child, cursor, storage);
            try cursor.literal("null");
            return null;
        },
        .array => |array| {
            if (token != '[') return error.TypeMismatch;
            cursor.index += 1;
            var result: T = undefined;
            try readItems(array.child, &result, cursor, storage);
            return result;
        },
        .pointer => |pointer| {
            if (T == []const u8) {
                if (token != '"') return error.TypeMismatch;
                const text = try cursor.string(storage.free(), MAX_STRING_BYTES);
                storage.used += text.len;
                return text;
            }
            if (token != '[') return error.TypeMismatch;
            cursor.index += 1;
            const items = try storage.items(pointer.child, try cursor.countItems());
            try readItems(pointer.child, items, cursor, storage);
            return items;
        },
        .@"struct" => return readObject(T, cursor, storage),
        .@"union" => return readUnion(T, cursor, storage),
        else => comptime unreachable,
    }
}

/// Reads the rest of an array, which must have exactly `items.len` items.
fn readItems(comptime Item: type, items: []Item, cursor: *Cursor, storage: *Storage) ParseError!void {
    var count: usize = 0;
    while (try cursor.hasNext(']', count == 0)) : (count += 1) {
        if (count == items.len) return error.ArrayLengthMismatch;
        items[count] = try readValue(Item, cursor, storage);
    }
    if (count != items.len) return error.ArrayLengthMismatch;
}

fn readObject(comptime T: type, cursor: *Cursor, storage: *Storage) ParseError!T {
    const info = @typeInfo(T).@"struct";
    if (try cursor.peekToken() != '{') return error.TypeMismatch;
    cursor.index += 1;

    var result: T = undefined;
    var seen: [info.field_names.len]bool = @splat(false);
    var is_first = true;
    while (try cursor.hasNext('}', is_first)) : (is_first = false) {
        const index = try cursor.key(info.field_names);
        inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
            if (i == index) {
                if (seen[i]) return error.DuplicateField;
                seen[i] = true;
                try cursor.expect(':');
                @field(result, name) = try readValue(Field, cursor, storage);
            }
        }
    }
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attrs, i| {
        if (!seen[i]) {
            if (comptime attrs.defaultValue(Field)) |default| {
                @field(result, name) = default;
            } else if (@typeInfo(Field) == .optional) {
                @field(result, name) = null;
            } else {
                return error.MissingField;
            }
        }
    }
    return result;
}

fn readUnion(comptime T: type, cursor: *Cursor, storage: *Storage) ParseError!T {
    const info = @typeInfo(T).@"union";
    if (try cursor.peekToken() != '{') return error.TypeMismatch;
    cursor.index += 1;
    if (!try cursor.hasNext('}', true)) return error.MissingField;
    const index = try cursor.key(info.field_names);
    try cursor.expect(':');
    inline for (info.field_names, info.field_types, 0..) |name, Member, i| {
        if (i == index) {
            const payload = try readValue(Member, cursor, storage);
            try cursor.expect('}');
            return @unionInit(T, name, payload);
        }
    }
    unreachable;
}

const Cursor = struct {
    input: []const u8,
    index: usize = 0,

    fn next(self: *Cursor) error{UnexpectedEnd}!u8 {
        if (self.index == self.input.len) return error.UnexpectedEnd;
        defer self.index += 1;
        return self.input[self.index];
    }

    fn skipWhitespace(self: *Cursor) void {
        while (self.index < self.input.len) : (self.index += 1) {
            switch (self.input[self.index]) {
                ' ', '\t', '\r', '\n' => {},
                else => return,
            }
        }
    }

    /// Skips whitespace and returns the next byte without consuming it.
    fn peekToken(self: *Cursor) error{UnexpectedEnd}!u8 {
        self.skipWhitespace();
        if (self.index == self.input.len) return error.UnexpectedEnd;
        return self.input[self.index];
    }

    fn expect(self: *Cursor, byte: u8) error{ UnexpectedEnd, UnexpectedToken }!void {
        if (try self.peekToken() != byte) return error.UnexpectedToken;
        self.index += 1;
    }

    /// Whether another item follows in the open array or object. Consumes the
    /// comma before it, or else the closing bracket.
    fn hasNext(self: *Cursor, close: u8, is_first: bool) error{ UnexpectedEnd, UnexpectedToken }!bool {
        if (try self.peekToken() == close) {
            self.index += 1;
            return false;
        }
        if (is_first) return true;
        try self.expect(',');
        return if (try self.peekToken() == close) error.UnexpectedToken else true;
    }

    /// Reads an object key and returns its index in `names`.
    fn key(self: *Cursor, comptime names: []const [:0]const u8) ParseError!usize {
        if (try self.peekToken() != '"') return error.UnexpectedToken;
        var buffer: [MAX_NAME_BYTES]u8 = undefined;
        const text = self.string(&buffer, MAX_NAME_BYTES) catch |err| return switch (err) {
            error.StringTooLong => error.UnknownField,
            else => |other| other,
        };
        inline for (names, 0..) |name, i| {
            if (std.mem.eql(u8, name, text)) return i;
        }
        return error.UnknownField;
    }

    /// Counts the items of the array whose opening bracket was just consumed.
    /// For a malformed array the count may be wrong, and reading it fails.
    fn countItems(self: *const Cursor) error{UnexpectedEnd}!usize {
        var ahead = self.*;
        var commas: usize = 0;
        var depth: usize = 0;
        if (try ahead.peekToken() == ']') return 0;
        while (true) switch (try ahead.next()) {
            '"' => while (true) switch (try ahead.next()) {
                '"' => break,
                '\\' => _ = try ahead.next(),
                else => {},
            },
            '[', '{' => depth += 1,
            ']', '}' => {
                if (depth == 0) return commas + 1;
                depth -= 1;
            },
            ',' => commas += @intFromBool(depth == 0),
            else => {},
        };
    }

    fn literal(self: *Cursor, text: []const u8) error{ UnexpectedEnd, UnexpectedToken }!void {
        for (text) |byte| {
            if (try self.next() != byte) return error.UnexpectedToken;
        }
    }

    fn digits(self: *Cursor) error{InvalidNumber}!void {
        const start = self.index;
        while (self.peekIs("0123456789")) self.index += 1;
        if (self.index == start) return error.InvalidNumber;
    }

    fn peekIs(self: *const Cursor, bytes: []const u8) bool {
        if (self.index == self.input.len) return false;
        return std.mem.findScalar(u8, bytes, self.input[self.index]) != null;
    }

    fn number(self: *Cursor) error{InvalidNumber}![]const u8 {
        const start = self.index;
        if (self.peekIs("-")) self.index += 1;
        if (self.peekIs("0")) {
            self.index += 1;
            if (self.peekIs("0123456789")) return error.InvalidNumber;
        } else {
            try self.digits();
        }
        if (self.peekIs(".")) {
            self.index += 1;
            try self.digits();
        }
        if (self.peekIs("eE")) {
            self.index += 1;
            if (self.peekIs("+-")) self.index += 1;
            try self.digits();
        }
        return self.input[start..self.index];
    }

    /// Decodes a string into `out`. The cursor must be at the opening quote.
    fn string(self: *Cursor, out: []u8, max_bytes: usize) ParseError![]const u8 {
        std.debug.assert(self.input[self.index] == '"');
        self.index += 1;
        var len: usize = 0;
        while (true) {
            const byte = try self.next();
            var decoded: [4]u8 = undefined;
            var decoded_len: usize = 1;
            switch (byte) {
                '"' => break,
                0...0x1f => return error.InvalidString,
                '\\' => switch (try self.next()) {
                    '"', '\\', '/' => |escaped| decoded[0] = escaped,
                    'b' => decoded[0] = 0x08,
                    'f' => decoded[0] = 0x0c,
                    'n' => decoded[0] = '\n',
                    'r' => decoded[0] = '\r',
                    't' => decoded[0] = '\t',
                    'u' => decoded_len = std.unicode.utf8Encode(try self.codepoint(), &decoded) catch {
                        return error.InvalidString;
                    },
                    else => return error.InvalidString,
                },
                else => decoded[0] = byte,
            }
            if (decoded_len > max_bytes - len) return error.StringTooLong;
            if (decoded_len > out.len - len) return error.NoSpaceLeft;
            @memcpy(out[len..][0..decoded_len], decoded[0..decoded_len]);
            len += decoded_len;
        }
        if (!std.unicode.utf8ValidateSlice(out[0..len])) return error.InvalidUtf8;
        return out[0..len];
    }

    /// Reads the digits after `\u`, joining a surrogate pair. An unpaired
    /// surrogate is either rejected here or returned as is and then rejected
    /// by the UTF-8 encoder.
    fn codepoint(self: *Cursor) ParseError!u21 {
        const high = try self.hexUnit();
        if (high < 0xd800 or high > 0xdbff) return high;
        if (try self.next() != '\\') return error.InvalidString;
        if (try self.next() != 'u') return error.InvalidString;
        const low = try self.hexUnit();
        if (low < 0xdc00 or low > 0xdfff) return error.InvalidString;
        return 0x10000 + (@as(u21, high - 0xd800) << 10) + (low - 0xdc00);
    }

    fn hexUnit(self: *Cursor) ParseError!u16 {
        var unit: u16 = 0;
        for (0..4) |_| {
            const digit = std.fmt.charToDigit(try self.next(), 16) catch return error.InvalidString;
            unit = unit << 4 | digit;
        }
        return unit;
    }
};

const testing = std.testing;

const Color = enum { red, green };

const Inner = struct {
    x: i32,
    label: ?[]const u8 = null,
};

const Sample = struct {
    id: u64,
    name: []const u8,
    ratio: f64 = 0.5,
    color: Color = .red,
    enabled: bool = false,
    inner: Inner,
    maybe: ?Inner = null,
    triple: [3]u8 = .{ 1, 2, 3 },
    note: ?[]const u8,
};

const Count = struct { count: u8 };
const Text = struct { text: []const u8 };

test "json: stringify writes every supported type" {
    const value: Sample = .{
        .id = std.math.maxInt(u64),
        .name = "a\"b\\c\n\x01\u{e9}",
        .inner = .{ .x = -7, .label = "in" },
        .note = null,
    };
    const expected = "{\"id\":18446744073709551615,\"name\":\"a\\\"b\\\\c\\n\\u0001\u{e9}\"," ++
        "\"ratio\":5e-1,\"color\":\"red\",\"enabled\":false,\"inner\":{\"x\":-7,\"label\":\"in\"}," ++
        "\"maybe\":null,\"triple\":[1,2,3],\"note\":null}";
    const exact = try testing.allocator.alloc(u8, expected.len);
    defer testing.allocator.free(exact);
    try testing.expectEqualStrings(expected, try stringify(Sample, value, exact));
    for (0..expected.len) |size| {
        try testing.expectError(error.NoSpaceLeft, stringify(Sample, value, exact[0..size]));
    }
}

test "json: values survive a round trip" {
    const value: Sample = .{
        .id = 42,
        .name = "tab\t \u{1f600}",
        .ratio = -1.25e-7,
        .color = .green,
        .enabled = true,
        .inner = .{ .x = std.math.minInt(i32) },
        .maybe = .{ .x = 3, .label = "deep" },
        .triple = .{ 0, 128, 255 },
        .note = "",
    };
    const buffer = try testing.allocator.alloc(u8, 512);
    defer testing.allocator.free(buffer);
    const strings = try testing.allocator.alloc(u8, 64);
    defer testing.allocator.free(strings);
    const text = try stringify(Sample, value, buffer);
    const parsed = try parse(Sample, text, strings);
    @memset(buffer, 0);
    try testing.expectEqualDeep(value, parsed);
}

test "json: parse accepts any order, whitespace, and absent fields" {
    var strings: [16]u8 = undefined;
    const parsed = try parse(Sample,
        \\ { "inner" : { "label" : "z" , "x" : 1 } ,
        \\   "name" : "n" , "id" : 5 , "maybe" : { "x" : 2 } }
        \\
    , &strings);
    try testing.expectEqualDeep(Sample{
        .id = 5,
        .name = "n",
        .inner = .{ .x = 1, .label = "z" },
        .maybe = .{ .x = 2 },
        .note = null,
    }, parsed);
}

test "json: nesting up to MAX_DEPTH and siblings after null objects" {
    const L8 = struct { v: u8 };
    const L7 = struct { n: ?L8 };
    const L6 = struct { n: L7, after: u8 };
    const L5 = struct { n: ?L6 };
    const L4 = struct { n: L5 };
    const L3 = struct { n: L4 };
    const L2 = struct { n: L3 };
    const L1 = struct { n: L2, tail: struct {} = .{} };

    const full: L1 = .{ .n = .{ .n = .{ .n = .{ .n = .{ .n = .{ .n = .{ .n = .{ .v = 9 } }, .after = 1 } } } } } };
    var buffer: [256]u8 = undefined;
    const full_text = try stringify(L1, full, &buffer);
    try testing.expectEqualStrings(
        \\{"n":{"n":{"n":{"n":{"n":{"n":{"n":{"v":9}},"after":1}}}}},"tail":{}}
    , full_text);
    try testing.expectEqualDeep(full, try parse(L1, full_text, &.{}));

    const partial: L1 = .{ .n = .{ .n = .{ .n = .{ .n = .{ .n = .{ .n = .{ .n = null }, .after = 2 } } } } } };
    const partial_text = try stringify(L1, partial, &buffer);
    try testing.expectEqualStrings(
        \\{"n":{"n":{"n":{"n":{"n":{"n":{"n":null},"after":2}}}}},"tail":{}}
    , partial_text);
    try testing.expectEqualDeep(partial, try parse(L1, partial_text, &.{}));

    const empty: L1 = .{ .n = .{ .n = .{ .n = .{ .n = .{ .n = null } } } } };
    const empty_text = try stringify(L1, empty, &buffer);
    try testing.expectEqualStrings(
        \\{"n":{"n":{"n":{"n":{"n":null}}}},"tail":{}}
    , empty_text);
    try testing.expectEqualDeep(empty, try parse(L1, empty_text, &.{}));
}

test "json: parse rejects structural errors" {
    const Case = struct { input: []const u8, expected: ParseError };
    const long_name: [MAX_NAME_BYTES + 1]u8 = @splat('k');
    const cases = [_]Case{
        .{ .input = "", .expected = error.UnexpectedEnd },
        .{ .input = "[]", .expected = error.TypeMismatch },
        .{ .input = "{", .expected = error.UnexpectedEnd },
        .{ .input = "{}", .expected = error.MissingField },
        .{ .input = "{\"count\":1", .expected = error.UnexpectedEnd },
        .{ .input = "{\"count\"1}", .expected = error.UnexpectedToken },
        .{ .input = "{\"count\":1,}", .expected = error.UnexpectedToken },
        .{ .input = "{,\"count\":1}", .expected = error.UnexpectedToken },
        .{ .input = "{count:1}", .expected = error.UnexpectedToken },
        .{ .input = "{\"count\":1}x", .expected = error.TrailingData },
        .{ .input = "{\"count\":1}{}", .expected = error.TrailingData },
        .{ .input = "{\"count\":1,\"count\":1}", .expected = error.DuplicateField },
        .{ .input = "{\"count\":1,\"c\\u006funt\":1}", .expected = error.DuplicateField },
        .{ .input = "{\"other\":1}", .expected = error.UnknownField },
        .{ .input = "{\"" ++ long_name ++ "\":1}", .expected = error.UnknownField },
        .{ .input = "{\"count\":null}", .expected = error.TypeMismatch },
        .{ .input = "{\"count\":\"1\"}", .expected = error.TypeMismatch },
        .{ .input = "{\"count\":1.0}", .expected = error.TypeMismatch },
        .{ .input = "{\"count\":256}", .expected = error.Overflow },
        .{ .input = "{\"count\":-1}", .expected = error.Overflow },
        .{ .input = "{\"count\":01}", .expected = error.InvalidNumber },
        .{ .input = "{\"count\":-}", .expected = error.InvalidNumber },
        .{ .input = "{\"count\":1_0}", .expected = error.UnexpectedToken },
    };
    for (cases) |case| try testing.expectError(case.expected, parse(Count, case.input, &.{}));
}

test "json: parse rejects invalid nested, enum, array, bool, and float values" {
    const Mixed = struct {
        inner: ?Inner = null,
        color: Color = .red,
        pair: [2]u8 = .{ 0, 0 },
        none: [0]u8 = .{},
        flag: bool = false,
        ratio: f32 = 0,
    };
    const Case = struct { input: []const u8, expected: ParseError };
    const cases = [_]Case{
        .{ .input = "{\"inner\":{}}", .expected = error.MissingField },
        .{ .input = "{\"inner\":{\"x\":1,\"x\":2}}", .expected = error.DuplicateField },
        .{ .input = "{\"inner\":{\"color\":\"red\"}}", .expected = error.UnknownField },
        .{ .input = "{\"x\":1}", .expected = error.UnknownField },
        .{ .input = "{\"inner\":[]}", .expected = error.TypeMismatch },
        .{ .input = "{\"color\":\"blue\"}", .expected = error.InvalidEnumTag },
        .{ .input = "{\"color\":0}", .expected = error.TypeMismatch },
        .{ .input = "{\"pair\":[]}", .expected = error.ArrayLengthMismatch },
        .{ .input = "{\"pair\":[1]}", .expected = error.ArrayLengthMismatch },
        .{ .input = "{\"pair\":[1,2,3]}", .expected = error.ArrayLengthMismatch },
        .{ .input = "{\"pair\":[1 2]}", .expected = error.UnexpectedToken },
        .{ .input = "{\"pair\":[1,]}", .expected = error.UnexpectedToken },
        .{ .input = "{\"none\":[1]}", .expected = error.ArrayLengthMismatch },
        .{ .input = "{\"flag\":tru}", .expected = error.UnexpectedToken },
        .{ .input = "{\"flag\":1}", .expected = error.TypeMismatch },
        .{ .input = "{\"ratio\":1e99}", .expected = error.Overflow },
        .{ .input = "{\"ratio\":1.}", .expected = error.InvalidNumber },
        .{ .input = "{\"ratio\":1e}", .expected = error.InvalidNumber },
        .{ .input = "{\"ratio\":NaN}", .expected = error.TypeMismatch },
    };
    for (cases) |case| try testing.expectError(case.expected, parse(Mixed, case.input, &.{}));
    const valid = try parse(Mixed, "{\"pair\":[ 1 , 2 ],\"none\":[ ],\"ratio\":-2.5E+1}", &.{});
    try testing.expectEqualDeep(Mixed{ .pair = .{ 1, 2 }, .ratio = -25 }, valid);
}

test "json: string escapes are decoded and bad strings rejected" {
    var strings: [64]u8 = undefined;
    const parsed = try parse(Text,
        \\{"text":"\"\\\/\b\f\n\r\t\u0041\u00e9\u20AC\ud83d\ude00"}
    , &strings);
    try testing.expectEqualStrings("\"\\/\x08\x0c\n\r\tA\u{e9}\u{20ac}\u{1f600}", parsed.text);

    const Case = struct { input: []const u8, expected: ParseError };
    const cases = [_]Case{
        .{ .input = "{\"text\":\"a\nb\"}", .expected = error.InvalidString },
        .{ .input = "{\"text\":\"\x00\"}", .expected = error.InvalidString },
        .{ .input = "{\"text\":\"\\x\"}", .expected = error.InvalidString },
        .{ .input = "{\"text\":\"\\u12g4\"}", .expected = error.InvalidString },
        .{ .input = "{\"text\":\"\\ud83d\"}", .expected = error.InvalidString },
        .{ .input = "{\"text\":\"\\ud83d\\u0041\"}", .expected = error.InvalidString },
        .{ .input = "{\"text\":\"\\ude00\"}", .expected = error.InvalidString },
        .{ .input = "{\"text\":\"\xff\"}", .expected = error.InvalidUtf8 },
        .{ .input = "{\"text\":\"abc", .expected = error.UnexpectedEnd },
        .{ .input = "{\"text\":\"\\", .expected = error.UnexpectedEnd },
        .{ .input = "{\"te\nxt\":\"\"}", .expected = error.InvalidString },
    };
    for (cases) |case| try testing.expectError(case.expected, parse(Text, case.input, &strings));
}

test "json: every truncated document is rejected" {
    const document =
        \\{"id":1,"name":"a\u0041","ratio":1.5,"inner":{"x":2,"label":null},"triple":[1,2,3]}
    ;
    var strings: [16]u8 = undefined;
    _ = try parse(Sample, document, &strings);
    for (0..document.len) |size| {
        if (parse(Sample, document[0..size], &strings)) |_| {
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "json: string and input limits" {
    const prefix = "{\"text\":\"";
    const document = try testing.allocator.alloc(u8, prefix.len + MAX_STRING_BYTES + 3);
    defer testing.allocator.free(document);
    @memset(document, 'x');
    @memcpy(document[0..prefix.len], prefix);
    const strings = try testing.allocator.alloc(u8, MAX_STRING_BYTES + 1);
    defer testing.allocator.free(strings);

    document[document.len - 2 ..][0..2].* = "\"}".*;
    try testing.expectError(error.StringTooLong, parse(Text, document, strings));

    const longest = document[0 .. document.len - 1];
    longest[longest.len - 2 ..][0..2].* = "\"}".*;
    const parsed = try parse(Text, longest, strings[0..MAX_STRING_BYTES]);
    try testing.expectEqual(MAX_STRING_BYTES, parsed.text.len);
    const short = strings[0 .. MAX_STRING_BYTES - 1];
    try testing.expectError(error.NoSpaceLeft, parse(Text, longest, short));

    const spaces = try testing.allocator.alloc(u8, MAX_INPUT_BYTES + 1);
    defer testing.allocator.free(spaces);
    @memset(spaces, ' ');
    try testing.expectError(error.InputTooLong, parse(Text, spaces, strings));
    try testing.expectError(error.UnexpectedEnd, parse(Text, spaces[0..MAX_INPUT_BYTES], strings));
}

test "json: stringify rejects values that JSON cannot represent" {
    var buffer: [64]u8 = undefined;
    const Ratio = struct { ratio: f64 };
    const nan: Ratio = .{ .ratio = std.math.nan(f64) };
    const inf: Ratio = .{ .ratio = -std.math.inf(f64) };
    try testing.expectError(error.NonFiniteNumber, stringify(Ratio, nan, &buffer));
    try testing.expectError(error.NonFiniteNumber, stringify(Ratio, inf, &buffer));
    try testing.expectError(error.InvalidUtf8, stringify(Text, .{ .text = "\xc3" }, &buffer));
    const long: [MAX_STRING_BYTES + 1]u8 = @splat('x');
    try testing.expectError(error.StringTooLong, stringify(Text, .{ .text = &long }, &buffer));
}

test "json: empty struct" {
    const Empty = struct {};
    var buffer: [2]u8 = undefined;
    try testing.expectEqualStrings("{}", try stringify(Empty, .{}, &buffer));
    _ = try parse(Empty, " { } ", &.{});
    try testing.expectError(error.UnknownField, parse(Empty, "{\"a\":1}", &.{}));
}

fn expectRoundTrip(comptime T: type, value: T, expected: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var strings: [64]u8 = undefined;
    const text = try stringify(T, value, &buffer);
    try testing.expectEqualStrings(expected, text);
    const parsed = try parse(T, text, &strings);
    // Encoding again compares the values without needing aligned pointers.
    var again: [512]u8 = undefined;
    try testing.expectEqualStrings(expected, try stringify(T, parsed, &again));
}

test "json: fields with reduced alignment" {
    const Leaf = struct { wide: u64, label: []const u8, maybe: ?u32 = null };
    const Loose = struct {
        tag: u8,
        id: u64 align(1),
        ratio: f64 align(1),
        name: []const u8 align(1),
        list: [3]u32 align(1),
        names: ?[2][]const u8 align(1),
        note: ?u64 align(1) = 7,
        leaf: Leaf align(1),
        maybe: ?Leaf align(1),
        aligned: u8 align(32) = 1,
    };
    const value: Loose = .{
        .tag = 1,
        .id = std.math.maxInt(u64),
        .ratio = 0.5,
        .name = "n",
        .list = .{ 1, 2, 3 },
        .names = .{ "a", "b" },
        .leaf = .{ .wide = 4, .label = "x" },
        .maybe = .{ .wide = 5, .label = "y", .maybe = 6 },
    };
    try expectRoundTrip(Loose, value, "{\"tag\":1,\"id\":18446744073709551615,\"ratio\":5e-1," ++
        "\"name\":\"n\",\"list\":[1,2,3],\"names\":[\"a\",\"b\"],\"note\":7," ++
        "\"leaf\":{\"wide\":4,\"label\":\"x\",\"maybe\":null}," ++
        "\"maybe\":{\"wide\":5,\"label\":\"y\",\"maybe\":6},\"aligned\":1}");

    // The extern layout guarantees that these fields are misaligned.
    const Pair = extern struct { a: u32, b: u64 };
    const Wire = extern struct { tag: u8, id: u64 align(1), pair: Pair align(1), last: [2]u16 align(1) };
    comptime std.debug.assert(@offsetOf(Wire, "id") == 1 and @offsetOf(Wire, "pair") == 9);
    try expectRoundTrip(
        Wire,
        .{ .tag = 1, .id = 2, .pair = .{ .a = 3, .b = 4 }, .last = .{ 5, 6 } },
        "{\"tag\":1,\"id\":2,\"pair\":{\"a\":3,\"b\":4},\"last\":[5,6]}",
    );
}

test "json: packed structs" {
    const Mode = enum(u2) { off, slow, fast };
    const Low = packed struct { bit: bool, mode: Mode = .fast, delta: i5 };
    const Flags = packed struct { on: bool, count: u3, low: Low, ratio: f32, wide: u64 };
    const flags: Flags = .{
        .on = true,
        .count = 5,
        .low = .{ .bit = true, .mode = .slow, .delta = -16 },
        .ratio = 0.5,
        .wide = std.math.maxInt(u64),
    };
    const expected = "{\"on\":true,\"count\":5,\"low\":{\"bit\":true,\"mode\":\"slow\",\"delta\":-16}," ++
        "\"ratio\":5e-1,\"wide\":18446744073709551615}";
    try expectRoundTrip(Flags, flags, expected);

    const Holder = struct { tag: u8, flags: Flags align(1), maybe: ?Flags align(1), none: ?Flags = null };
    try expectRoundTrip(
        Holder,
        .{ .tag = 9, .flags = flags, .maybe = flags },
        "{\"tag\":9,\"flags\":" ++ expected ++ ",\"maybe\":" ++ expected ++ ",\"none\":null}",
    );

    // Opening the nested object last must not disturb its neighbours.
    const reordered = try parse(
        Flags,
        "{\"wide\":18446744073709551615,\"ratio\":0.5,\"count\":5,\"on\":true," ++
            "\"low\":{\"delta\":-16,\"bit\":true}}",
        &.{},
    );
    var with_default = flags;
    with_default.low.mode = .fast;
    try testing.expectEqual(with_default, reordered);
    try testing.expectError(error.Overflow, parse(Low, "{\"bit\":true,\"delta\":16}", &.{}));
    try testing.expectError(error.MissingField, parse(Low, "{\"bit\":true}", &.{}));
}

const Tag = struct { name: []const u8, weight: ?f32 = null };

const Tree = struct {
    names: []const []const u8,
    tags: []const Tag = &.{},
    sizes: ?[]const u16 = null,
    colors: []const ?Color = &.{},
    grid: []const []const i8 = &.{},
    corners: [2]Inner = @splat(.{ .x = 0 }),
    matrix: [2][2]bool = @splat(@splat(false)),
};

test "json: slices and arrays of every kind survive a round trip" {
    const value: Tree = .{
        .names = &.{ "a", "", "c\"]" },
        .tags = &.{ .{ .name = "x", .weight = 1.5 }, .{ .name = "[{,}]" } },
        .sizes = &.{ 1, 65535 },
        .colors = &.{ .green, null, .red },
        .grid = &.{ &.{}, &.{-1}, &.{ 2, 3 } },
        .corners = .{ .{ .x = 1, .label = "p" }, .{ .x = 2 } },
        .matrix = .{ .{ true, false }, .{ false, true } },
    };
    const expected = "{\"names\":[\"a\",\"\",\"c\\\"]\"],\"tags\":[{\"name\":\"x\",\"weight\":1.5e0}," ++
        "{\"name\":\"[{,}]\",\"weight\":null}],\"sizes\":[1,65535],\"colors\":[\"green\",null,\"red\"]," ++
        "\"grid\":[[],[-1],[2,3]],\"corners\":[{\"x\":1,\"label\":\"p\"},{\"x\":2,\"label\":null}]," ++
        "\"matrix\":[[true,false],[false,true]]}";
    var out: [512]u8 = undefined;
    const text = try stringify(Tree, value, &out);
    try testing.expectEqualStrings(expected, text);

    // Every buffer size either fails cleanly or is enough, at any alignment.
    var buffer: [512]u8 = undefined;
    var fits: usize = 0;
    for (0..buffer.len) |size| {
        if (parse(Tree, text, buffer[size % 8 ..][0..size -| 8])) |parsed| {
            fits += 1;
            try testing.expectEqualDeep(value, parsed);
        } else |err| try testing.expectEqual(error.NoSpaceLeft, err);
    }
    try testing.expect(fits > 0);
}

test "json: empty and absent slices" {
    var buffer: [64]u8 = undefined;
    const empty = try parse(Tree, "{\"names\":[ ],\"sizes\":[]}", &.{});
    try testing.expectEqual(0, empty.names.len);
    try testing.expectEqual(0, empty.sizes.?.len);
    try testing.expectEqual(null, (try parse(Tree, "{\"names\":[]}", &.{})).sizes);
    try testing.expectEqual(null, (try parse(Tree, "{\"names\":[],\"sizes\":null}", &.{})).sizes);

    const Case = struct { input: []const u8, expected: ParseError };
    for ([_]Case{
        .{ .input = "{}", .expected = error.MissingField },
        .{ .input = "{\"names\":null}", .expected = error.TypeMismatch },
        .{ .input = "{\"names\":\"a\"}", .expected = error.TypeMismatch },
        .{ .input = "{\"names\":{}}", .expected = error.TypeMismatch },
        .{ .input = "{\"names\":[1]}", .expected = error.TypeMismatch },
        .{ .input = "{\"names\":[\"a\",]}", .expected = error.UnexpectedToken },
        .{ .input = "{\"names\":[,\"a\"]}", .expected = error.TypeMismatch },
        .{ .input = "{\"names\":[\"a\" \"b\"]}", .expected = error.UnexpectedToken },
        .{ .input = "{\"names\":[\"a\"}", .expected = error.UnexpectedToken },
        .{ .input = "{\"names\":[\"a\"", .expected = error.UnexpectedEnd },
        .{ .input = "{\"names\":[\"a]}", .expected = error.UnexpectedEnd },
        .{ .input = "{\"names\":[\"\\", .expected = error.UnexpectedEnd },
        .{ .input = "{\"names\":[],\"tags\":[{}]}", .expected = error.MissingField },
        .{ .input = "{\"names\":[],\"tags\":[{\"name\":\"a\",\"x\":1}]}", .expected = error.UnknownField },
        .{ .input = "{\"names\":[],\"sizes\":[65536]}", .expected = error.Overflow },
        .{ .input = "{\"names\":[],\"corners\":[{\"x\":1}]}", .expected = error.ArrayLengthMismatch },
        .{ .input = "{\"names\":[],\"matrix\":[[true,true],[true]]}", .expected = error.ArrayLengthMismatch },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.input});
        try testing.expectError(case.expected, parse(Tree, case.input, &buffer));
    }
}

test "json: any supported type can be the whole document" {
    var buffer: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    const tags: []const Tag = &.{ .{ .name = "a" }, .{ .name = "b", .weight = 2 } };
    const text = try stringify([]const Tag, tags, &out);
    try testing.expectEqualStrings("[{\"name\":\"a\",\"weight\":null},{\"name\":\"b\",\"weight\":2e0}]", text);
    try testing.expectEqualDeep(tags, try parse([]const Tag, text, &buffer));
    try testing.expectEqual(null, try parse(?u8, " null ", &.{}));
    try testing.expectEqual(5, try parse(u8, "5", &.{}));
    try testing.expectError(error.TrailingData, parse([]const u16, "[1]]", &buffer));
}

test "json: tagged unions" {
    const Step = union(enum) { move: struct { x: i8, y: i8 = 0 }, label: []const u8, path: []const u8, stop };
    const steps: []const Step = &.{ .{ .move = .{ .x = 1 } }, .{ .label = "l" }, .stop };
    var out: [128]u8 = undefined;
    var buffer: [256]u8 = undefined;
    const text = try stringify([]const Step, steps, &out);
    try testing.expectEqualStrings("[{\"move\":{\"x\":1,\"y\":0}},{\"label\":\"l\"},{\"stop\":{}}]", text);
    try testing.expectEqualDeep(steps, try parse([]const Step, text, &buffer));
    // The form is the one that the standard library uses.
    const std_steps = try std.json.parseFromSlice([]const Step, testing.allocator, text, .{});
    defer std_steps.deinit();
    try testing.expectEqualDeep(steps, std_steps.value);

    const Case = struct { input: []const u8, expected: ParseError };
    for ([_]Case{
        .{ .input = "{}", .expected = error.MissingField },
        .{ .input = "\"stop\"", .expected = error.TypeMismatch },
        .{ .input = "{\"halt\":{}}", .expected = error.UnknownField },
        .{ .input = "{\"stop\":null}", .expected = error.TypeMismatch },
        .{ .input = "{\"stop\":{\"a\":1}}", .expected = error.UnknownField },
        .{ .input = "{\"stop\":{},\"label\":\"l\"}", .expected = error.UnexpectedToken },
        .{ .input = "{\"stop\":{}", .expected = error.UnexpectedEnd },
    }) |case| try testing.expectError(case.expected, parse(Step, case.input, &buffer));
}

test "json: mutated documents never crash, and accepted ones round trip" {
    const Step = union(enum) { go: Inner, stop };
    const Document = struct { tree: Tree, steps: []const Step, sample: ?Sample = null };
    const document =
        \\{"tree":{"names":["a","b\u00e9"],"tags":[{"name":"x","weight":1.5}],"sizes":[1,2],"grid":[[],[1]]},
    ++
        \\"steps":[{"go":{"x":1}},{"stop":{}}],"sample":{"id":1,"name":"n","inner":{"x":-2},"note":null}}
    ;
    const alphabet = "{}[]\",:\\0129-.eEnulltrue \xff";
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var accepted: usize = 0;
    for (0..20_000) |_| {
        var input = document.*;
        for (0..r.intRangeAtMost(usize, 0, 3)) |_| {
            input[r.uintLessThan(usize, input.len)] = alphabet[r.uintLessThan(usize, alphabet.len)];
        }
        var buffer: [1024]u8 = undefined;
        const value = parse(Document, &input, buffer[0..r.uintAtMost(usize, buffer.len)]) catch continue;
        accepted += 1;
        var first: [1024]u8 = undefined;
        var second: [1024]u8 = undefined;
        var again: [1024]u8 = undefined;
        const text = try stringify(Document, value, &first);
        const reparsed = try parse(Document, text, &again);
        try testing.expectEqualStrings(text, try stringify(Document, reparsed, &second));
    }
    try testing.expect(accepted > 100);
}
