//! Bounded JSON encoding and decoding derived from a struct definition.
//!
//! Supported fields: `bool`, integers, `f32`, `f64`, exhaustive enums (as
//! strings), `[]const u8` (as UTF-8 strings), fixed arrays of those types,
//! nested structs, and optionals of all of the above. A fixed array, which
//! includes `[N]u8`, is a JSON array of exactly N items. Structs may be packed
//! and fields may have any alignment.
//!
//! The struct is flattened at compile time into a preorder list of fields.
//! Encoding is one pass over that list, and decoding keeps an explicit stack
//! of open objects, so nested structs need no recursion.

const std = @import("std");
const Writer = std.Io.Writer;

/// Fields in one definition, including the fields of nested structs.
pub const MAX_FIELDS = 128;
/// Bytes in one string value, after escapes are decoded.
pub const MAX_STRING_BYTES = 4096;
/// Bytes in one object key or enum tag, after escapes are decoded.
pub const MAX_NAME_BYTES = 128;
/// Nested objects, including the outermost one.
pub const MAX_DEPTH = 8;
pub const MAX_ARRAY_ITEMS = 1024;
pub const MAX_INPUT_BYTES = 1024 * 1024;

pub const StringifyError = error{
    NoSpaceLeft,
    StringTooLong,
    InvalidUtf8,
    NonFiniteNumber,
};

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
    writeObject(T, &value, &writer) catch |err| return switch (err) {
        error.WriteFailed => error.NoSpaceLeft,
        else => |other| other,
    };
    return writer.buffered();
}

/// Decodes one JSON object. Decoded strings are stored in `string_buffer`, so
/// the result does not refer to `input`. A field may be absent only when it
/// has a default or is optional.
pub fn parse(comptime T: type, input: []const u8, string_buffer: []u8) ParseError!T {
    const schema = Schema(T);
    if (input.len > MAX_INPUT_BYTES) return error.InputTooLong;

    var result: T = undefined;
    var seen: [MAX_FIELDS]bool = @splat(false);
    var objects: [MAX_DEPTH]usize = undefined;
    objects[0] = ROOT;
    var depth: usize = 1;
    var strings: StringStore = .{ .buffer = string_buffer };
    var cursor: Cursor = .{ .input = input };
    var state: enum { first_key, key, separator } = .first_key;

    try cursor.expect('{');
    while (depth > 0) {
        const object = objects[depth - 1];
        const token = try cursor.peekToken();
        if (token == '}' and state != .key) {
            cursor.index += 1;
            try fillAbsentFields(T, &result, object, &seen);
            depth -= 1;
            state = .separator;
            continue;
        }
        if (state == .separator) {
            try cursor.expect(',');
            state = .key;
            continue;
        }

        var name_buffer: [MAX_NAME_BYTES]u8 = undefined;
        if (token != '"') return error.UnexpectedToken;
        const name = cursor.string(&name_buffer, MAX_NAME_BYTES) catch |err| return switch (err) {
            error.StringTooLong => error.UnknownField,
            else => |other| other,
        };
        const field_index = schema.find(object, name) orelse return error.UnknownField;
        if (seen[field_index]) return error.DuplicateField;
        seen[field_index] = true;
        try cursor.expect(':');

        state = .separator;
        inline for (0..schema.nodes.len) |i| {
            if (i == field_index) {
                const opened = try readField(T, i, &result, &cursor, &strings);
                if (opened) {
                    objects[depth] = i;
                    depth += 1;
                    state = .first_key;
                }
            }
        }
    }
    cursor.skipWhitespace();
    if (cursor.index != input.len) return error.TrailingData;
    return result;
}

const ROOT = std.math.maxInt(usize);

const Kind = enum { scalar, array, object };

const Node = struct {
    name: [:0]const u8,
    Field: type,
    /// `Field` without its optional wrapper.
    Value: type,
    kind: Kind,
    attrs: std.lang.Type.Struct.FieldAttributes,
    /// Index of the enclosing object, or `ROOT`.
    parent: usize,
    /// Number of objects that enclose this field.
    depth: usize,
    /// Index after the last field nested in this one.
    end: usize,
};

fn Schema(comptime T: type) type {
    return struct {
        const flat = flatten(T);
        const nodes: [flat.count]Node = flat.nodes[0..flat.count].*;

        fn find(object: usize, name: []const u8) ?usize {
            inline for (nodes, 0..) |node, i| {
                if (node.parent == object and std.mem.eql(u8, node.name, name)) return i;
            }
            return null;
        }

        /// Points to a field of `root`, a pointer to `T`. The result keeps the
        /// constness, alignment, and bit offset that the field really has.
        /// Every optional object that encloses the field must be non-null.
        fn fieldPointer(
            comptime index: usize,
            root: anytype,
        ) FieldPointer(index, @TypeOf(root)) {
            const path = comptime pathTo(index);
            const Steps = StepPointers(index, @TypeOf(root));
            // Each step has its own pointer type, so no cast is needed.
            var steps: @Tuple(&Steps) = undefined;
            steps[0] = root;
            inline for (path, 0..) |step, i| {
                steps[i + 1] = memberPointer(presentPointer(steps[i]), nodes[step].name);
            }
            return steps[path.len];
        }

        fn FieldPointer(comptime index: usize, comptime Root: type) type {
            return StepPointers(index, Root)[nodes[index].depth];
        }

        /// Pointer types from `Root` down to the field, both included.
        fn StepPointers(comptime index: usize, comptime Root: type) [nodes[index].depth + 1]type {
            var types: [nodes[index].depth + 1]type = undefined;
            types[0] = Root;
            for (pathTo(index), 0..) |step, i| {
                const Parent = PresentPointer(types[i]);
                types[i + 1] = @TypeOf(memberPointer(@as(Parent, undefined), nodes[step].name));
            }
            return types;
        }

        fn pathTo(comptime index: usize) [nodes[index].depth]usize {
            var path: [nodes[index].depth]usize = undefined;
            var current = index;
            var remaining = path.len;
            while (remaining > 0) {
                remaining -= 1;
                path[remaining] = current;
                current = nodes[current].parent;
            }
            return path;
        }
    };
}

fn memberPointer(object: anytype, comptime name: []const u8) @TypeOf(&@field(object, name)) {
    return &@field(object, name);
}

fn payloadPointer(optional: anytype) @TypeOf(&optional.*.?) {
    return &optional.*.?;
}

/// Removes the optional wrapper from a pointer to a non-null value.
fn presentPointer(pointer: anytype) PresentPointer(@TypeOf(pointer)) {
    const is_optional = comptime isOptional(@typeInfo(@TypeOf(pointer)).pointer.child);
    return if (is_optional) payloadPointer(pointer) else pointer;
}

fn PresentPointer(comptime Pointer: type) type {
    if (!isOptional(@typeInfo(Pointer).pointer.child)) return Pointer;
    return @TypeOf(payloadPointer(@as(Pointer, undefined)));
}

fn isOptional(comptime Value: type) bool {
    return @typeInfo(Value) == .optional;
}

const Flat = struct { nodes: [MAX_FIELDS]Node, count: usize };

fn flatten(comptime T: type) Flat {
    @setEvalBranchQuota(1_000_000);
    const Frame = struct { Object: type, node: usize, next: usize };
    var flat: Flat = .{ .nodes = undefined, .count = 0 };
    var frames: [MAX_DEPTH]Frame = undefined;
    requireObject(T);
    frames[0] = .{ .Object = T, .node = ROOT, .next = 0 };
    var depth: usize = 1;
    while (depth > 0) {
        const frame = frames[depth - 1];
        const info = @typeInfo(frame.Object).@"struct";
        if (frame.next == info.field_names.len) {
            if (frame.node != ROOT) flat.nodes[frame.node].end = flat.count;
            depth -= 1;
            continue;
        }
        frames[depth - 1].next += 1;

        if (flat.count == MAX_FIELDS) @compileError("JSON fields exceed MAX_FIELDS: " ++ @typeName(T));
        const name = info.field_names[frame.next];
        const Field = info.field_types[frame.next];
        const attrs = info.field_attrs[frame.next];
        const Value = switch (@typeInfo(Field)) {
            .optional => |optional| optional.child,
            else => Field,
        };
        requireName(name);
        if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ name);
        const kind = kindOf(Value);
        flat.nodes[flat.count] = .{
            .name = name,
            .Field = Field,
            .Value = Value,
            .kind = kind,
            .attrs = attrs,
            .parent = frame.node,
            .depth = depth,
            .end = flat.count + 1,
        };
        if (kind == .object) {
            if (depth == MAX_DEPTH) @compileError("JSON nesting exceeds MAX_DEPTH: " ++ @typeName(T));
            requireObject(Value);
            frames[depth] = .{ .Object = Value, .node = flat.count, .next = 0 };
            depth += 1;
        }
        flat.count += 1;
    }
    return flat;
}

fn kindOf(comptime Value: type) Kind {
    switch (@typeInfo(Value)) {
        .@"struct" => return .object,
        .array => |array| {
            if (array.len > MAX_ARRAY_ITEMS) {
                @compileError("JSON array exceeds MAX_ARRAY_ITEMS: " ++ @typeName(Value));
            }
            requireScalar(array.child);
            return .array;
        },
        else => {
            requireScalar(Value);
            return .scalar;
        },
    }
}

fn requireObject(comptime Object: type) void {
    const supported = switch (@typeInfo(Object)) {
        .@"struct" => |info| !info.is_tuple,
        else => false,
    };
    if (!supported) {
        @compileError("JSON objects must be structs with named fields: " ++ @typeName(Object));
    }
}

fn requireScalar(comptime Value: type) void {
    const supported = switch (@typeInfo(Value)) {
        .bool, .int => true,
        .float => Value == f32 or Value == f64,
        .@"enum" => |info| info.mode == .exhaustive,
        else => Value == []const u8,
    };
    if (!supported) @compileError("unsupported JSON type: " ++ @typeName(Value));
    if (@typeInfo(Value) == .@"enum") {
        for (@typeInfo(Value).@"enum".field_names) |name| requireName(name);
    }
}

fn requireName(comptime name: []const u8) void {
    if (name.len > MAX_NAME_BYTES) @compileError("JSON name exceeds MAX_NAME_BYTES: " ++ name);
    for (name) |byte| {
        if (byte == '"' or byte == '\\' or !std.ascii.isPrint(byte)) {
            @compileError("JSON name has an unsupported character: " ++ name);
        }
    }
}

const WriteError = Writer.Error || error{ StringTooLong, InvalidUtf8, NonFiniteNumber };

fn writeObject(comptime T: type, value: *const T, writer: *Writer) WriteError!void {
    const schema = Schema(T);
    var open: usize = 1;
    var needs_comma = false;
    // Fields before this index belong to a null object and are not written.
    var skip_until: usize = 0;

    try writer.writeByte('{');
    inline for (schema.nodes, 0..) |node, i| {
        if (i >= skip_until) {
            while (open > node.depth) : (open -= 1) {
                try writer.writeByte('}');
                needs_comma = true;
            }
            if (needs_comma) try writer.writeByte(',');
            needs_comma = true;
            try writer.writeAll("\"" ++ node.name ++ "\":");

            const field = schema.fieldPointer(i, value);
            const is_present = if (comptime isOptional(node.Field)) field.* != null else true;
            if (is_present) {
                const present = presentPointer(field);
                switch (node.kind) {
                    .scalar => try writeScalar(node.Value, present.*, writer),
                    .array => {
                        try writer.writeByte('[');
                        for (present, 0..) |item, item_index| {
                            if (item_index > 0) try writer.writeByte(',');
                            try writeScalar(@TypeOf(item), item, writer);
                        }
                        try writer.writeByte(']');
                    },
                    .object => {
                        try writer.writeByte('{');
                        open += 1;
                        needs_comma = false;
                    },
                }
            } else {
                try writer.writeAll("null");
                skip_until = node.end;
            }
        }
    }
    while (open > 0) : (open -= 1) try writer.writeByte('}');
}

fn writeScalar(comptime Value: type, value: Value, writer: *Writer) WriteError!void {
    switch (@typeInfo(Value)) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int => try writer.print("{d}", .{value}),
        .float => {
            if (!std.math.isFinite(value)) return error.NonFiniteNumber;
            try writer.print("{e}", .{value});
        },
        // Tag names never need escaping, see `requireName`.
        .@"enum" => try writer.print("\"{s}\"", .{@tagName(value)}),
        else => try writeString(value, writer),
    }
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

/// Reads the value of one field. Returns true when the value is an object
/// that was only opened, so that its fields come next.
fn readField(
    comptime T: type,
    comptime index: usize,
    result: *T,
    cursor: *Cursor,
    strings: *StringStore,
) ParseError!bool {
    const node = Schema(T).nodes[index];
    const field = Schema(T).fieldPointer(index, result);
    const token = try cursor.peekToken();
    if (node.Field != node.Value) {
        if (token == 'n') {
            try cursor.literal("null");
            field.* = null;
            return false;
        }
    }
    switch (node.kind) {
        .scalar => field.* = try readScalar(node.Value, cursor, strings),
        .array => {
            const Item = @typeInfo(node.Value).array.child;
            if (token != '[') return error.TypeMismatch;
            cursor.index += 1;
            var items: node.Value = undefined;
            for (&items, 0..) |*item, item_index| {
                if (try cursor.peekToken() == ']') return error.ArrayLengthMismatch;
                if (item_index > 0) try cursor.expect(',');
                item.* = try readScalar(Item, cursor, strings);
            }
            switch (try cursor.peekToken()) {
                ']' => cursor.index += 1,
                ',' => return error.ArrayLengthMismatch,
                else => return if (items.len == 0) error.ArrayLengthMismatch else error.UnexpectedToken,
            }
            field.* = items;
        },
        .object => {
            if (token != '{') return error.TypeMismatch;
            cursor.index += 1;
            // Makes an optional object non-null before its fields are stored.
            var blank: node.Value = undefined;
            _ = &blank;
            field.* = blank;
            return true;
        },
    }
    return false;
}

fn readScalar(comptime Value: type, cursor: *Cursor, strings: *StringStore) ParseError!Value {
    const token = try cursor.peekToken();
    switch (@typeInfo(Value)) {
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
            return std.fmt.parseInt(Value, text, 10) catch |err| switch (err) {
                error.Overflow => error.Overflow,
                error.InvalidCharacter => error.InvalidNumber,
            };
        },
        .float => {
            if (token != '-' and !std.ascii.isDigit(token)) return error.TypeMismatch;
            const value = std.fmt.parseFloat(Value, try cursor.number()) catch {
                return error.InvalidNumber;
            };
            return if (std.math.isFinite(value)) value else error.Overflow;
        },
        .@"enum" => {
            if (token != '"') return error.TypeMismatch;
            var buffer: [MAX_NAME_BYTES]u8 = undefined;
            const name = cursor.string(&buffer, MAX_NAME_BYTES) catch |err| return switch (err) {
                error.StringTooLong => error.InvalidEnumTag,
                else => |other| other,
            };
            return std.meta.stringToEnum(Value, name) orelse error.InvalidEnumTag;
        },
        else => {
            if (token != '"') return error.TypeMismatch;
            const text = try cursor.string(strings.buffer[strings.used..], MAX_STRING_BYTES);
            strings.used += text.len;
            return text;
        },
    }
}

fn fillAbsentFields(
    comptime T: type,
    result: *T,
    object: usize,
    seen: *const [MAX_FIELDS]bool,
) ParseError!void {
    const schema = Schema(T);
    inline for (schema.nodes, 0..) |node, i| {
        if (node.parent == object and !seen[i]) {
            const field = schema.fieldPointer(i, result);
            if (comptime node.attrs.defaultValue(node.Field)) |default| {
                field.* = default;
            } else if (node.Field != node.Value) {
                field.* = null;
            } else {
                return error.MissingField;
            }
        }
    }
}

const StringStore = struct {
    buffer: []u8,
    used: usize = 0,
};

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
        .{ .input = "[]", .expected = error.UnexpectedToken },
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
        .{ .input = "{\"pair\":[1,]}", .expected = error.TypeMismatch },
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
