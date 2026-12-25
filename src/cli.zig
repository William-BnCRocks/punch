//! Typed command line flags derived from a struct definition.
//!
//! A field `max_jobs: u16` becomes `--max-jobs`. Values are given as
//! `--max-jobs 4` or `--max-jobs=4`. A `bool` field is a switch: `--verbose`,
//! `--verbose=true` or `--verbose=false`. A separate value that starts with
//! `--` must use the `=` form.
//!
//! A flag may be left out when its field has a default, is optional (null),
//! or is a plain `bool` (false). Parsed strings are slices of the arguments.

const std = @import("std");
const Writer = std.Io.Writer;

pub const MAX_ARGS = 64;
pub const MAX_ARG_BYTES = 4096;
pub const MAX_FLAGS = 32;
pub const MAX_USAGE_BYTES = 16 * 1024;

pub const ParseError = error{
    TooManyArgs,
    ArgTooLong,
    UnexpectedPositional,
    UnknownFlag,
    DuplicateFlag,
    MissingFlag,
    MissingValue,
    InvalidValue,
    Overflow,
};

pub const UsageError = error{NoSpaceLeft};

/// Parses `args`, which must not include the program name.
pub fn parse(comptime T: type, args: []const []const u8) ParseError!T {
    comptime validate(T);
    const info = @typeInfo(T).@"struct";
    if (args.len > MAX_ARGS) return error.TooManyArgs;

    var result: T = undefined;
    var seen: [MAX_FLAGS]bool = @splat(false);
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (arg.len > MAX_ARG_BYTES) return error.ArgTooLong;
        if (arg.len == 2 or !std.mem.startsWith(u8, arg, "--")) return error.UnexpectedPositional;

        const body = arg[2..];
        const name_len = std.mem.findScalar(u8, body, '=') orelse body.len;
        const field_index = findFlag(T, body[0..name_len]) orelse return error.UnknownFlag;
        if (seen[field_index]) return error.DuplicateFlag;
        seen[field_index] = true;

        var value: ?[]const u8 = if (name_len < body.len) body[name_len + 1 ..] else null;
        inline for (info.field_names, info.field_types, 0..) |name, Field, i| {
            if (i == field_index) {
                if (value == null) {
                    if (Payload(Field) == bool) {
                        value = "true";
                    } else {
                        index += 1;
                        if (index == args.len) return error.MissingValue;
                        if (args[index].len > MAX_ARG_BYTES) return error.ArgTooLong;
                        if (std.mem.startsWith(u8, args[index], "--")) return error.MissingValue;
                        value = args[index];
                    }
                }
                @field(result, name) = try parseValue(Payload(Field), value.?);
            }
        }
    }

    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attrs, i| {
        if (!seen[i]) {
            if (comptime attrs.defaultValue(Field)) |default| {
                @field(result, name) = default;
            } else if (@typeInfo(Field) == .optional) {
                @field(result, name) = null;
            } else if (Field == bool) {
                @field(result, name) = false;
            } else {
                return error.MissingFlag;
            }
        }
    }
    return result;
}

/// Same as `parse`, for the zero-terminated arguments a process receives.
pub fn parseSentinel(comptime T: type, args: []const [:0]const u8) ParseError!T {
    if (args.len > MAX_ARGS) return error.TooManyArgs;
    var slices: [MAX_ARGS][]const u8 = undefined;
    for (args, slices[0..args.len]) |arg, *slice| slice.* = arg;
    return parse(T, slices[0..args.len]);
}

/// Writes a usage text for `T` into `out` and returns the written part.
pub fn formatUsage(comptime T: type, program: []const u8, out: []u8) UsageError![]const u8 {
    comptime validate(T);
    var writer: Writer = .fixed(out[0..@min(out.len, MAX_USAGE_BYTES)]);
    writeUsage(T, program, &writer) catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn writeUsage(comptime T: type, program: []const u8, writer: *Writer) Writer.Error!void {
    const info = @typeInfo(T).@"struct";
    try writer.print("Usage: {s} [options]\n", .{program});
    if (info.field_names.len > 0) try writer.writeAll("\nOptions:\n");

    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        const Value = Payload(Field);
        try writer.writeAll("  --" ++ comptime flagName(name));
        switch (@typeInfo(Value)) {
            .bool => {},
            .int => try writer.writeAll(" <" ++ @typeName(Value) ++ ">"),
            .@"enum" => |tags| {
                try writer.writeAll(" <");
                inline for (tags.field_names, 0..) |tag, i| {
                    try writer.writeAll((if (i == 0) "" else "|") ++ tag);
                }
                try writer.writeByte('>');
            },
            else => try writer.writeAll(" <string>"),
        }
        if (comptime attrs.defaultValue(Field)) |default| {
            try writeDefault(Field, default, writer);
        } else if (@typeInfo(Field) == .optional or Field == bool) {
            try writer.writeAll(" (optional)\n");
        } else {
            try writer.writeAll(" (required)\n");
        }
    }
}

fn writeDefault(comptime Field: type, default: Field, writer: *Writer) Writer.Error!void {
    const payload: ?Payload(Field) = default;
    const value = payload orelse return writer.writeAll(" (optional)\n");
    try writer.writeAll(" (default: ");
    switch (@typeInfo(Payload(Field))) {
        .bool => try writer.writeAll(if (value) "true" else "false"),
        .int => try writer.print("{d}", .{value}),
        .@"enum" => try writer.writeAll(@tagName(value)),
        else => try writer.print("\"{s}\"", .{value}),
    }
    try writer.writeAll(")\n");
}

fn parseValue(comptime Value: type, text: []const u8) ParseError!Value {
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
        .@"enum" => return std.meta.stringToEnum(Value, text) orelse error.InvalidValue,
        else => return text,
    }
}

fn findFlag(comptime T: type, name: []const u8) ?usize {
    inline for (@typeInfo(T).@"struct".field_names, 0..) |field_name, i| {
        if (std.mem.eql(u8, name, comptime flagName(field_name))) return i;
    }
    return null;
}

fn flagName(comptime field_name: []const u8) []const u8 {
    comptime {
        var name: [field_name.len]u8 = undefined;
        for (field_name, &name) |byte, *out| out.* = if (byte == '_') '-' else byte;
        const final = name;
        return &final;
    }
}

fn Payload(comptime Field: type) type {
    return switch (@typeInfo(Field)) {
        .optional => |optional| optional.child,
        else => Field,
    };
}

fn validate(comptime T: type) void {
    @setEvalBranchQuota(1_000_000);
    if (@typeInfo(T) != .@"struct" or @typeInfo(T).@"struct".is_tuple) {
        @compileError("CLI options must be a struct with named fields: " ++ @typeName(T));
    }
    const info = @typeInfo(T).@"struct";
    if (info.field_names.len > MAX_FLAGS) {
        @compileError("CLI options exceed MAX_FLAGS: " ++ @typeName(T));
    }
    for (info.field_names, info.field_types, info.field_attrs, 0..) |name, Field, attrs, i| {
        if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ name);
        if (name.len == 0) @compileError("CLI flag names must not be empty");
        for (name) |byte| {
            if (byte == '=' or byte == ' ' or !std.ascii.isPrint(byte)) {
                @compileError("CLI flag name has an unsupported character: " ++ name);
            }
        }
        for (info.field_names[0..i]) |other| {
            if (std.mem.eql(u8, flagName(name), flagName(other))) {
                @compileError("CLI flag names collide: " ++ name);
            }
        }
        const Value = Payload(Field);
        const supported = switch (@typeInfo(Value)) {
            .bool, .int => true,
            .@"enum" => |tags| tags.mode == .exhaustive,
            else => Value == []const u8,
        };
        if (!supported) @compileError("unsupported CLI flag type: " ++ @typeName(Field));
    }
}

const testing = std.testing;

const Level = enum { debug, info };

const Options = struct {
    name: []const u8,
    max_jobs: u8 = 4,
    offset: ?i16,
    level: Level = .info,
    verbose: bool,
    color: ?bool = null,
};

test "cli: parses every supported type in both value forms" {
    const options = try parse(Options, &.{
        "--name",  "demo",  "--max-jobs=9", "--offset",      "-12",
        "--level", "debug", "--verbose",    "--color=false",
    });
    try testing.expectEqualStrings("demo", options.name);
    try testing.expectEqual(9, options.max_jobs);
    try testing.expectEqual(-12, options.offset);
    try testing.expectEqual(.debug, options.level);
    try testing.expect(options.verbose);
    try testing.expectEqual(false, options.color);
}

test "cli: absent flags use defaults, null, or false" {
    const options = try parse(Options, &.{"--name="});
    try testing.expectEqualStrings("", options.name);
    try testing.expectEqual(4, options.max_jobs);
    try testing.expectEqual(null, options.offset);
    try testing.expectEqual(.info, options.level);
    try testing.expect(!options.verbose);
    try testing.expectEqual(null, options.color);
}

test "cli: rejects malformed argument lists" {
    const Case = struct { args: []const []const u8, expected: ParseError };
    const cases = [_]Case{
        .{ .args = &.{}, .expected = error.MissingFlag },
        .{ .args = &.{ "--name", "a", "--nope" }, .expected = error.UnknownFlag },
        .{ .args = &.{ "--name", "a", "--max_jobs=1" }, .expected = error.UnknownFlag },
        .{ .args = &.{ "--name", "a", "--name=b" }, .expected = error.DuplicateFlag },
        .{ .args = &.{ "--verbose", "--verbose" }, .expected = error.DuplicateFlag },
        .{ .args = &.{"--name"}, .expected = error.MissingValue },
        .{ .args = &.{ "--name", "--verbose" }, .expected = error.MissingValue },
        .{ .args = &.{"--max-jobs=256"}, .expected = error.Overflow },
        .{ .args = &.{"--max-jobs=-1"}, .expected = error.Overflow },
        .{ .args = &.{"--offset=32768"}, .expected = error.Overflow },
        .{ .args = &.{"--max-jobs="}, .expected = error.InvalidValue },
        .{ .args = &.{"--max-jobs=1_0"}, .expected = error.InvalidValue },
        .{ .args = &.{"--max-jobs=ten"}, .expected = error.InvalidValue },
        .{ .args = &.{"--level=loud"}, .expected = error.InvalidValue },
        .{ .args = &.{"--verbose=yes"}, .expected = error.InvalidValue },
        .{ .args = &.{"stray"}, .expected = error.UnexpectedPositional },
        .{ .args = &.{"--"}, .expected = error.UnexpectedPositional },
        .{ .args = &.{""}, .expected = error.UnexpectedPositional },
        .{ .args = &.{ "--verbose", "false" }, .expected = error.UnexpectedPositional },
    };
    for (cases) |case| try testing.expectError(case.expected, parse(Options, case.args));
}

test "cli: enforces argument count and size limits" {
    const Name = struct { name: []const u8 };
    const many: [MAX_ARGS + 1][]const u8 = @splat("--name=a");
    try testing.expectError(error.TooManyArgs, parse(Name, &many));
    try testing.expectError(error.DuplicateFlag, parse(Name, many[0..MAX_ARGS]));

    const long = try testing.allocator.alloc(u8, MAX_ARG_BYTES + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try testing.expectError(error.ArgTooLong, parse(Name, &.{long}));
    try testing.expectError(error.ArgTooLong, parse(Name, &.{ "--name", long }));
    const options = try parse(Name, &.{ "--name", long[0..MAX_ARG_BYTES] });
    try testing.expectEqual(MAX_ARG_BYTES, options.name.len);
}

test "cli: accepts zero-terminated arguments" {
    const args = [_][:0]const u8{ "--name", "demo", "--verbose" };
    const options = try parseSentinel(Options, &args);
    try testing.expectEqualStrings("demo", options.name);
    try testing.expect(options.verbose);
    const many: [MAX_ARGS + 1][:0]const u8 = @splat("--verbose");
    try testing.expectError(error.TooManyArgs, parseSentinel(Options, &many));
}

test "cli: empty options accept no flags" {
    const Empty = struct {};
    _ = try parse(Empty, &.{});
    try testing.expectError(error.UnknownFlag, parse(Empty, &.{"--any"}));
}

test "cli: usage text lists every flag and respects the buffer size" {
    const expected =
        \\Usage: demo [options]
        \\
        \\Options:
        \\  --name <string> (required)
        \\  --max-jobs <u8> (default: 4)
        \\  --offset <i16> (optional)
        \\  --level <debug|info> (default: info)
        \\  --verbose (optional)
        \\  --color (optional)
        \\
    ;
    const exact = try testing.allocator.alloc(u8, expected.len);
    defer testing.allocator.free(exact);
    try testing.expectEqualStrings(expected, try formatUsage(Options, "demo", exact));
    for (0..expected.len) |size| {
        try testing.expectError(error.NoSpaceLeft, formatUsage(Options, "demo", exact[0..size]));
    }
}

test "cli: usage text shows string and bool defaults" {
    const Defaults = struct { host: []const u8 = "localhost", retry: bool = true, port: ?u16 = 80 };
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        \\Usage: demo [options]
        \\
        \\Options:
        \\  --host <string> (default: "localhost")
        \\  --retry (default: true)
        \\  --port <u16> (default: 80)
        \\
    , try formatUsage(Defaults, "demo", &buffer));
}
