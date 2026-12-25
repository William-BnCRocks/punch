//! Typed structs from named texts, which is what command line flags, URL
//! queries, and form fields have in common.
//!
//! Text stands for itself, and `bool`, integers, `f32`, `f64`, and exhaustive
//! enums are parsed from it. A slice collects every value of a repeated name.
//! In flags and queries a nested struct contributes its own fields, as
//! `outer.inner`. All else has no plain text form and is given as JSON.

const std = @import("std");
const docs = @import("docs.zig");
const json = @import("json.zig");
const percent = @import("percent.zig");
const Storage = @import("storage.zig").Storage;
const Writer = std.Io.Writer;

/// Fields in one definition, including the fields of nested structs.
pub const MAX_FIELDS = 128;
/// Values in one input, including the repeated ones.
pub const MAX_VALUES = 128;
/// Bytes in the full name of one field.
pub const MAX_NAME_BYTES = 256;
/// Bits in one integer, whose digits then fit in `MAX_SCALAR_BYTES`.
pub const MAX_INT_BITS = 512;
const MAX_SCALAR_BYTES = 256;

pub const Style = enum { flag, query, form };

/// A file in a form. `filename` and `content_type` are as the sender chose
/// them, so do not trust them.
pub const File = struct {
    filename: []const u8,
    /// Empty when the sender gave none.
    content_type: []const u8 = "",
    data: []const u8,
};

/// One named value of the definition.
pub const Leaf = struct {
    name: []const u8,
    Field: type,
    attrs: std.lang.Type.Struct.FieldAttributes,
    description: ?[]const u8,
    /// The optional struct that this field belongs to. It is null unless one
    /// of its fields is given.
    group: ?[]const u8,
};

pub fn leavesOf(comptime T: type, comptime style: Style) []const Leaf {
    comptime {
        @setEvalBranchQuota(10_000_000);
        const leaves = collect(T, null, style, "", null);
        if (leaves.len > MAX_FIELDS) @compileError("fields exceed MAX_FIELDS: " ++ @typeName(T));
        for (leaves, 0..) |leaf, i| {
            requireName(leaf.name);
            for (leaves[0..i]) |other| {
                if (std.mem.eql(u8, leaf.name, other.name)) @compileError("field names collide: " ++ leaf.name);
            }
        }
        return leaves;
    }
}

fn collect(
    comptime Object: type,
    comptime defaults: ?Object,
    comptime style: Style,
    comptime prefix: []const u8,
    comptime group: ?[]const u8,
) []const Leaf {
    if (@typeInfo(Object) != .@"struct" or @typeInfo(Object).@"struct".is_tuple) {
        @compileError("must be a struct with named fields: " ++ @typeName(Object));
    }
    const info = @typeInfo(Object).@"struct";
    docs.checkDescriptions(Object, info.field_names);
    var leaves: []const Leaf = &.{};
    for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attrs, i| {
        if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ name);
        const path = prefix ++ nameOf(name, style);
        const default = defaultOf(Object, defaults, i);
        if (isGroup(Field, style)) {
            const inner = groupDefault(Field, default);
            const starts_null = isOptional(Field) and inner == null;
            leaves = leaves ++ collect(Payload(Field), inner, style, path ++ ".", if (starts_null) path else group);
            continue;
        }
        var leaf: Leaf = .{
            .name = path,
            .Field = Field,
            .attrs = .{},
            .description = docs.descriptionOf(Object, name),
            .group = group,
        };
        if (default) |value| {
            const held: Field = value;
            leaf.attrs.default_value_ptr = @ptrCast(&held);
        }
        leaves = leaves ++ .{leaf};
    }
    return leaves;
}

/// The default of a field, which a default of the whole struct overrides.
fn defaultOf(
    comptime Object: type,
    comptime defaults: ?Object,
    comptime index: usize,
) ?@typeInfo(Object).@"struct".field_types[index] {
    const info = @typeInfo(Object).@"struct";
    if (defaults) |values| return @as(info.field_types[index], @field(values, info.field_names[index]));
    return info.field_attrs[index].defaultValue(info.field_types[index]);
}

fn groupDefault(comptime Field: type, comptime default: ?Field) ?Payload(Field) {
    return if (default) |value| value else null;
}

pub fn nameOf(comptime name: []const u8, comptime style: Style) []const u8 {
    if (style != .flag) return name;
    var dashed: [name.len]u8 = undefined;
    for (name, &dashed) |byte, *out| out.* = if (byte == '_') '-' else byte;
    const final = dashed;
    return &final;
}

fn requireName(comptime name: []const u8) void {
    if (name.len == 0) @compileError("field names must not be empty");
    if (name.len > MAX_NAME_BYTES) @compileError("field name exceeds MAX_NAME_BYTES: " ++ name);
    for (name) |byte| switch (byte) {
        '=', '"', '\\', ' ' => @compileError("field name has an unsupported character: " ++ name),
        else => if (!std.ascii.isPrint(byte)) @compileError("field name has an unsupported character: " ++ name),
    };
}

pub fn Payload(comptime Field: type) type {
    return switch (@typeInfo(Field)) {
        .optional => |optional| optional.child,
        else => Field,
    };
}

pub fn isOptional(comptime Field: type) bool {
    return @typeInfo(Field) == .optional;
}

pub fn isList(comptime Value: type) bool {
    return switch (@typeInfo(Value)) {
        .pointer => |pointer| pointer.size == .slice and Value != []const u8,
        else => false,
    };
}

pub fn isScalar(comptime Value: type) bool {
    return switch (@typeInfo(Value)) {
        .bool => true,
        .int => |int| if (int.bits > MAX_INT_BITS) @compileError("integer exceeds MAX_INT_BITS: " ++ @typeName(Value)) else true,
        .float => Value == f32 or Value == f64,
        .@"enum" => |info| info.mode == .exhaustive,
        else => false,
    };
}

fn isGroup(comptime Field: type, comptime style: Style) bool {
    return style != .form and @typeInfo(Payload(Field)) == .@"struct";
}

pub const FinishError = error{ MissingField, InvalidValue, Overflow, NoSpaceLeft };

/// Collects the values of one input and then makes a `T` from them.
pub fn Values(comptime T: type, comptime style: Style) type {
    return struct {
        const Self = @This();
        pub const leaves = leavesOf(T, style);

        given: [MAX_VALUES]Given = undefined,
        len: usize = 0,
        /// Makes an optional field null, whatever its default, when its only
        /// value is empty.
        empty_is_null: bool = false,
        missing: ?usize = null,
        /// The field that an error of `finish` is about.
        failed: usize = 0,

        const Given = struct { leaf: usize, value: Value };

        pub const Value = struct {
            text: []const u8,
            filename: []const u8 = "",
            content_type: []const u8 = "",
        };

        pub fn find(name: []const u8) ?usize {
            inline for (leaves, 0..) |leaf, i| {
                if (std.mem.eql(u8, leaf.name, name)) return i;
            }
            return null;
        }

        pub fn add(self: *Self, leaf: usize, value: Value) error{ DuplicateField, TooManyValues }!void {
            if (!repeats(leaf) and self.count(leaf, leaf + 1) > 0) return error.DuplicateField;
            if (self.len == MAX_VALUES) return error.TooManyValues;
            self.given[self.len] = .{ .leaf = leaf, .value = value };
            self.len += 1;
        }

        fn repeats(index: usize) bool {
            inline for (leaves, 0..) |leaf, i| {
                if (i == index) return comptime isList(Payload(leaf.Field));
            }
            unreachable;
        }

        /// Lists, and strings that have to be decoded, go to `storage`. Other
        /// strings are parts of the given texts.
        pub fn finish(self: *Self, storage: *Storage) FinishError!T {
            const result = try self.build(T, null, 0, storage);
            self.failed = self.missing orelse return result;
            return error.MissingField;
        }

        fn count(self: *const Self, first: usize, end: usize) usize {
            var total: usize = 0;
            for (self.given[0..self.len]) |given| total += @intFromBool(given.leaf >= first and given.leaf < end);
            return total;
        }

        fn build(
            self: *Self,
            comptime Object: type,
            comptime defaults: ?Object,
            comptime first: usize,
            storage: *Storage,
        ) FinishError!Object {
            const info = @typeInfo(Object).@"struct";
            var result: Object = undefined;
            comptime var leaf = first;
            inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
                const default = comptime defaultOf(Object, defaults, i);
                if (comptime isGroup(Field, style)) {
                    const Group = Payload(Field);
                    const end = leaf + comptime leavesOf(Group, style).len;
                    const inner = comptime groupDefault(Field, default);
                    if (comptime isOptional(Field) and inner == null) {
                        @field(result, name) = if (self.count(leaf, end) == 0)
                            null
                        else
                            try self.build(Group, null, leaf, storage);
                    } else {
                        @field(result, name) = try self.build(Group, inner, leaf, storage);
                    }
                    leaf = end;
                } else {
                    @field(result, name) = try self.read(Field, default, leaf, storage);
                    leaf += 1;
                }
            }
            return result;
        }

        fn read(
            self: *Self,
            comptime Field: type,
            comptime default: ?Field,
            leaf: usize,
            storage: *Storage,
        ) FinishError!Field {
            const Wanted = Payload(Field);
            self.failed = leaf;
            const total = self.count(leaf, leaf + 1);
            if (total == 0) {
                if (default) |value| return value;
                if (comptime isOptional(Field)) return null;
                if (comptime isList(Wanted)) return &.{};
                if (style == .flag and Wanted == bool) return false;
                // An invalid value elsewhere is reported before this one.
                if (self.missing == null) self.missing = leaf;
                var blank: Field = undefined;
                _ = &blank;
                return blank;
            }
            const given = self.given[0..self.len];
            if (comptime isOptional(Field)) {
                if (self.empty_is_null and total == 1) {
                    for (given) |entry| if (entry.leaf == leaf and entry.value.text.len == 0) return null;
                }
            }
            if (comptime isList(Wanted)) {
                const Item = @typeInfo(Wanted).pointer.child;
                const items = try storage.items(Item, total);
                var filled: usize = 0;
                for (given) |entry| if (entry.leaf == leaf) {
                    items[filled] = try readValue(Item, entry.value, storage);
                    filled += 1;
                };
                return items;
            }
            for (given) |entry| {
                if (entry.leaf == leaf) return try readValue(Wanted, entry.value, storage);
            }
            unreachable;
        }

        fn readValue(comptime Wanted: type, value: Value, storage: *Storage) FinishError!Wanted {
            if (Wanted == File) {
                return .{ .filename = value.filename, .content_type = value.content_type, .data = value.text };
            }
            if (comptime isScalar(Wanted)) {
                var buffer: [MAX_SCALAR_BYTES]u8 = undefined;
                const text = if (style == .query)
                    percent.decode(value.text, &buffer, .space) catch return error.InvalidValue
                else
                    value.text;
                return parseScalar(Wanted, text);
            }
            const text = if (style == .query) try decodeStored(value.text, storage) else value.text;
            if (Wanted == []const u8) return text;
            return json.parseStored(Wanted, text, storage) catch |err| switch (err) {
                error.NoSpaceLeft => error.NoSpaceLeft,
                else => error.InvalidValue,
            };
        }
    };
}

fn decodeStored(text: []const u8, storage: *Storage) error{ InvalidValue, NoSpaceLeft }![]const u8 {
    const decoded = percent.decode(text, storage.free(), .space) catch |err| return switch (err) {
        error.InvalidEncoding => error.InvalidValue,
        error.NoSpaceLeft => error.NoSpaceLeft,
    };
    storage.used += decoded.len;
    return decoded;
}

pub fn parseScalar(comptime Value: type, text: []const u8) error{ InvalidValue, Overflow }!Value {
    switch (@typeInfo(Value)) {
        .bool => {
            if (std.mem.eql(u8, text, "true")) return true;
            if (std.mem.eql(u8, text, "false")) return false;
            return error.InvalidValue;
        },
        .int => {
            if (std.mem.findScalar(u8, text, '_') != null) return error.InvalidValue;
            return std.fmt.parseInt(Value, text, 10) catch |err| switch (err) {
                error.Overflow => error.Overflow,
                error.InvalidCharacter => error.InvalidValue,
            };
        },
        .float => {
            // Leaves out hexadecimal, `inf`, and `nan`.
            if (std.mem.findNone(u8, text, "0123456789+-.eE") != null) return error.InvalidValue;
            const value = std.fmt.parseFloat(Value, text) catch return error.InvalidValue;
            return if (std.math.isFinite(value)) value else error.Overflow;
        },
        .@"enum" => return std.meta.stringToEnum(Value, text) orelse error.InvalidValue,
        else => comptime unreachable,
    }
}

pub const WriteError = json.WriteError || error{NotRepresentable};

/// The reverse of `Values`: calls `sink.put` for each value. An empty list or
/// a null has no value to give, so it is an error when a reader would not take
/// its absence for the same thing.
pub fn write(comptime T: type, value: T, comptime style: Style, sink: anytype) WriteError!void {
    comptime std.debug.assert(leavesOf(T, style).len <= MAX_FIELDS);
    return writeObject(T, null, "", style, value, sink);
}

fn writeObject(
    comptime Object: type,
    comptime defaults: ?Object,
    comptime prefix: []const u8,
    comptime style: Style,
    object: Object,
    sink: anytype,
) WriteError!void {
    const info = @typeInfo(Object).@"struct";
    inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
        const default = comptime defaultOf(Object, defaults, i);
        const path = comptime prefix ++ nameOf(name, style);
        const field = @field(object, name);
        if (comptime !isGroup(Field, style)) {
            try writeLeaf(Field, default, path, field, sink);
        } else {
            const Group = Payload(Field);
            const inner = comptime groupDefault(Field, default);
            const present: ?Group = field;
            if (present) |group| {
                const before = sink.count;
                try writeObject(Group, inner, path ++ ".", style, group, sink);
                if (comptime isOptional(Field) and inner == null) {
                    if (sink.count == before) return error.NotRepresentable;
                }
            } else if (comptime inner != null) return error.NotRepresentable;
        }
    }
}

fn writeLeaf(
    comptime Field: type,
    comptime default: ?Field,
    comptime path: []const u8,
    field: Field,
    sink: anytype,
) WriteError!void {
    const Value = Payload(Field);
    const when_absent: ?Value = comptime if (default) |value| value else if (isList(Value) and !isOptional(Field)) &.{} else null;
    const present: ?Value = field;
    const value = present orelse {
        return if (comptime when_absent == null) {} else error.NotRepresentable;
    };
    if (comptime isList(Value)) {
        if (value.len == 0) {
            const absent = when_absent orelse return error.NotRepresentable;
            return if (absent.len == 0) {} else error.NotRepresentable;
        }
        for (value) |item| try sink.put(path, @TypeOf(item), item);
    } else {
        try sink.put(path, Value, value);
    }
}

/// Writes what `Values` reads, except for a `File`.
pub fn writeText(comptime Value: type, value: Value, writer: *Writer) json.WriteError!void {
    if (Value == []const u8) return writer.writeAll(value);
    if (@typeInfo(Value) == .@"enum") return writer.writeAll(@tagName(value));
    return json.write(Value, value, writer);
}
