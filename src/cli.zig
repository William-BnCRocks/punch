//! Typed command line flags and subcommands derived from a type.
//!
//! A field `max_jobs: u16` of a struct becomes `--max-jobs`. Values are given
//! as `--max-jobs 4` or `--max-jobs=4`. A `bool` field is a switch: `--verbose`,
//! `--verbose=true` or `--verbose=false`. A separate value that starts with
//! `--` must use the `=` form.
//!
//! A slice collects the values of a flag that is repeated. The fields of a
//! nested struct are flags like `--server.port`. Values of other types, such as
//! slices of structs, are given as JSON.
//!
//! A tagged union is a choice of subcommands. Each payload is the struct of
//! flags of that command, `void`, or another union.
//!
//! A flag may be left out when its field has a default, is optional (null), a
//! slice (empty), or a plain `bool` (false). Parsed strings are slices of the
//! arguments. Usage texts include `pub const descriptions`, see `docs.zig`.

const std = @import("std");
const docs = @import("docs.zig");
const fields = @import("fields.zig");
const json = @import("json.zig");
const Storage = @import("storage.zig").Storage;
const Writer = std.Io.Writer;

pub const MAX_ARGS = 64;
pub const MAX_ARG_BYTES = 4096;
/// Flags of one command, including those of nested structs.
pub const MAX_FLAGS = 32;
/// Subcommands in one union.
pub const MAX_COMMANDS = 64;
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
    UnknownCommand,
    MissingCommand,
    /// `--help` or `-h` was given.
    HelpRequested,
    NoSpaceLeft,
};

pub const UsageError = error{NoSpaceLeft};

pub fn Outcome(comptime T: type) type {
    return union(enum) {
        run: T,
        exit: Exit,
    };
}

pub const Exit = struct {
    /// 0 when help was asked for, whose text belongs on the standard output,
    /// and 2 for a mistake in the arguments.
    code: u8,
    text: []const u8,
};

/// Parses the arguments of a process, without the program name. When there is
/// nothing to run, the result is the text to print before exiting: the usage,
/// after the mistake if there was one. Slices and that text are stored in
/// `buffer`, and the text is cut if it does not fit. `MAX_USAGE_BYTES` is
/// enough for it.
pub fn start(comptime T: type, program: []const u8, args: []const [:0]const u8, buffer: []u8) Outcome(T) {
    var copies: [MAX_ARGS][]const u8 = undefined;
    const used = args[0..@min(args.len, MAX_ARGS)];
    for (used, copies[0..used.len]) |arg, *copy| copy.* = arg;

    var storage: Storage = .{ .buffer = buffer };
    var subject: []const u8 = "";
    const err = if (args.len > MAX_ARGS)
        error.TooManyArgs
    else if (parseCommand(T, copies[0..used.len], &storage, &subject)) |value|
        return .{ .run = value }
    else |err|
        err;

    var writer: Writer = .fixed(buffer);
    writeExit(T, program, copies[0..used.len], err, subject, &writer) catch {};
    return .{ .exit = .{ .code = if (err == error.HelpRequested) 0 else 2, .text = writer.buffered() } };
}

/// Parses `args`, which must not include the program name. A type with slices
/// needs `parseInto`.
pub fn parse(comptime T: type, args: []const []const u8) ParseError!T {
    comptime if (needsStorage(T)) @compileError("a flag needs a buffer, use parseInto: " ++ @typeName(T));
    return parseInto(T, args, &.{});
}

/// Same as `parse`, but stores slices and JSON values in `buffer`.
pub fn parseInto(comptime T: type, args: []const []const u8, buffer: []u8) ParseError!T {
    if (args.len > MAX_ARGS) return error.TooManyArgs;
    var storage: Storage = .{ .buffer = buffer };
    var subject: []const u8 = "";
    return parseCommand(T, args, &storage, &subject);
}

/// Same as `parse`, for the zero-terminated arguments a process receives.
pub fn parseSentinel(comptime T: type, args: []const [:0]const u8) ParseError!T {
    if (args.len > MAX_ARGS) return error.TooManyArgs;
    var slices: [MAX_ARGS][]const u8 = undefined;
    for (args, slices[0..args.len]) |arg, *slice| slice.* = arg;
    return parse(T, slices[0..args.len]);
}

/// Sets `subject` to the command or flag that an error is about.
fn parseCommand(comptime T: type, args: []const []const u8, storage: *Storage, subject: *[]const u8) ParseError!T {
    if (@typeInfo(T) != .@"union") return parseFlags(T, args, storage, subject);
    const info = comptime commandsOf(T);
    if (args.len == 0) return error.MissingCommand;
    subject.* = args[0];
    if (isHelp(args[0])) return error.HelpRequested;
    inline for (info.field_names, info.field_types) |name, Payload| {
        if (std.mem.eql(u8, args[0], comptime fields.nameOf(name, .flag))) {
            const payload = try parseCommand(FlagsOf(Payload), args[1..], storage, subject);
            return @unionInit(T, name, if (Payload == void) {} else payload);
        }
    }
    return error.UnknownCommand;
}

fn parseFlags(comptime T: type, args: []const []const u8, storage: *Storage, subject: *[]const u8) ParseError!T {
    const Flags = fields.Values(T, .flag);
    if (Flags.leaves.len > MAX_FLAGS) @compileError("CLI options exceed MAX_FLAGS: " ++ @typeName(T));
    var flags: Flags = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        subject.* = arg;
        if (arg.len > MAX_ARG_BYTES) return error.ArgTooLong;
        if (comptime !hasHelpFlag(T)) if (isHelp(arg)) return error.HelpRequested;
        if (arg.len == 2 or !std.mem.startsWith(u8, arg, "--")) return error.UnexpectedPositional;

        const name_end = std.mem.findScalar(u8, arg, '=') orelse arg.len;
        subject.* = arg[0..name_end];
        const leaf = Flags.find(arg[2..name_end]) orelse return error.UnknownFlag;
        const text = if (name_end < arg.len) arg[name_end + 1 ..] else if (isSwitch(Flags.leaves, leaf)) "true" else text: {
            index += 1;
            if (index == args.len) return error.MissingValue;
            if (args[index].len > MAX_ARG_BYTES) return error.ArgTooLong;
            if (std.mem.startsWith(u8, args[index], "--")) return error.MissingValue;
            break :text args[index];
        };
        flags.add(leaf, .{ .text = text }) catch |err| return switch (err) {
            error.DuplicateField => error.DuplicateFlag,
            error.TooManyValues => error.TooManyArgs,
        };
    }
    return flags.finish(storage) catch |err| {
        inline for (Flags.leaves, 0..) |leaf, i| {
            if (i == flags.failed) subject.* = "--" ++ leaf.name;
        }
        return switch (err) {
            error.MissingField => error.MissingFlag,
            else => |other| other,
        };
    };
}

fn isSwitch(comptime leaves: []const fields.Leaf, index: usize) bool {
    inline for (leaves, 0..) |leaf, i| {
        if (i == index) return fields.Payload(leaf.Field) == bool;
    }
    unreachable;
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

/// A field `help` takes the place of the built-in flag.
fn hasHelpFlag(comptime T: type) bool {
    for (fields.leavesOf(T, .flag)) |leaf| if (std.mem.eql(u8, leaf.name, "help")) return true;
    return false;
}

fn needsStorage(comptime T: type) bool {
    if (@typeInfo(T) == .@"union") {
        for (commandsOf(T).field_types) |Payload| if (needsStorage(FlagsOf(Payload))) return true;
        return false;
    }
    for (fields.leavesOf(T, .flag)) |leaf| {
        const Value = fields.Payload(leaf.Field);
        if (Value != []const u8 and !fields.isScalar(Value)) return true;
    }
    return false;
}

/// A command without a payload takes no flags.
fn FlagsOf(comptime Payload: type) type {
    return if (Payload == void) struct {} else Payload;
}

fn commandsOf(comptime T: type) std.lang.Type.Union {
    const info = @typeInfo(T).@"union";
    if (info.tag_type == null) @compileError("commands must be a tagged union: " ++ @typeName(T));
    if (info.field_names.len > MAX_COMMANDS) @compileError("more than MAX_COMMANDS commands: " ++ @typeName(T));
    docs.checkDescriptions(T, info.field_names);
    return info;
}

/// Writes a usage text for `T` into `out` and returns the written part.
pub fn formatUsage(comptime T: type, program: []const u8, out: []u8) UsageError![]const u8 {
    var writer: Writer = .fixed(out[0..@min(out.len, MAX_USAGE_BYTES)]);
    writeUsage(T, "", null, program, &.{}, &writer) catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn writeExit(
    comptime T: type,
    program: []const u8,
    args: []const []const u8,
    err: ParseError,
    subject: []const u8,
    writer: *Writer,
) Writer.Error!void {
    if (err != error.HelpRequested) {
        try writer.print("{s}: ", .{program});
        try switch (err) {
            error.HelpRequested => unreachable,
            error.TooManyArgs => writer.print("more than {d} arguments", .{MAX_ARGS}),
            error.ArgTooLong => writer.print("an argument is longer than {d} bytes", .{MAX_ARG_BYTES}),
            error.UnexpectedPositional => writer.print("unexpected argument: {s}", .{subject}),
            error.UnknownFlag => writer.print("unknown flag: {s}", .{subject}),
            error.DuplicateFlag => writer.print("{s} is given twice", .{subject}),
            error.MissingFlag => writer.print("{s} is required", .{subject}),
            error.MissingValue => writer.print("{s} needs a value", .{subject}),
            error.InvalidValue => writer.print("{s} has an invalid value", .{subject}),
            error.Overflow => writer.print("the value of {s} is out of range", .{subject}),
            error.UnknownCommand => writer.print("unknown command: {s}", .{subject}),
            error.MissingCommand => writer.writeAll("a command is required"),
            error.NoSpaceLeft => writer.print("the value of {s} is too long", .{subject}),
        };
        try writer.writeAll("\n\n");
    }
    return writeUsage(T, "", null, program, args, writer);
}

/// Describes the command that `args` selects. `path` has the commands above it.
fn writeUsage(
    comptime T: type,
    comptime path: []const u8,
    comptime description: ?[]const u8,
    program: []const u8,
    args: []const []const u8,
    writer: *Writer,
) Writer.Error!void {
    const is_union = @typeInfo(T) == .@"union";
    if (is_union and args.len > 0) {
        const info = comptime commandsOf(T);
        inline for (info.field_names, info.field_types) |name, Payload| {
            const command = comptime fields.nameOf(name, .flag);
            if (std.mem.eql(u8, args[0], command)) {
                const text = comptime docs.descriptionOf(T, name);
                return writeUsage(FlagsOf(Payload), path ++ " " ++ command, text, program, args[1..], writer);
            }
        }
    }
    try writer.print("Usage: {s}", .{program});
    try writer.writeAll(path ++ (if (is_union) " <command>" else "") ++ " [options]\n");
    if (description) |text| try writer.writeAll("\n" ++ text ++ "\n");
    if (is_union) {
        try writer.writeAll(comptime commandList(T));
        return writer.print("\nRun '{s}" ++ path ++ " <command> --help' for the options of a command.\n", .{program});
    }
    try writer.writeAll("\nOptions:\n");
    inline for (comptime fields.leavesOf(T, .flag)) |leaf| try writeFlag(leaf, writer);
    if (comptime !hasHelpFlag(T)) try writer.writeAll("  --help\n      Show this text\n");
}

fn commandList(comptime T: type) []const u8 {
    @setEvalBranchQuota(1_000_000);
    const info = commandsOf(T);
    var width: usize = 0;
    for (info.field_names) |name| width = @max(width, name.len);
    var text: []const u8 = "\nCommands:\n";
    for (info.field_names) |name| {
        text = text ++ "  " ++ fields.nameOf(name, .flag);
        if (docs.descriptionOf(T, name)) |description| {
            const spaces: [width - name.len + 2]u8 = @splat(' ');
            text = text ++ spaces ++ description;
        }
        text = text ++ "\n";
    }
    return text;
}

fn writeFlag(comptime leaf: fields.Leaf, writer: *Writer) Writer.Error!void {
    const Value = fields.Payload(leaf.Field);
    const is_list = comptime fields.isList(Value);
    const default: ?Value = comptime if (leaf.attrs.defaultValue(leaf.Field)) |value| value else null;
    try writer.writeAll("  --" ++ leaf.name ++ comptime label(if (is_list) @typeInfo(Value).pointer.child else Value, is_list));

    const shown = comptime if (default) |value| !is_list or value.len > 0 else false;
    if (shown) {
        try writer.writeAll(if (is_list) " (repeatable, default: " else " (default: ");
        try writeDefault(Value, default.?, writer);
        try writer.writeByte(')');
    } else if (is_list) {
        try writer.writeAll(" (repeatable)");
    } else if (comptime leaf.attrs.default_value_ptr != null or fields.isOptional(leaf.Field) or Value == bool) {
        try writer.writeAll(" (optional)");
    } else if (leaf.group) |group| {
        try writer.writeAll(" (required with --" ++ group ++ ".*)");
    } else {
        try writer.writeAll(" (required)");
    }
    try writer.writeByte('\n');
    if (leaf.description) |text| try writer.writeAll("      " ++ text ++ "\n");
}

fn label(comptime Value: type, comptime is_list: bool) []const u8 {
    if (Value == bool) return if (is_list) " <true|false>" else "";
    if (Value == []const u8) return " <string>";
    if (!fields.isScalar(Value)) return " <json>";
    if (@typeInfo(Value) != .@"enum") return " <" ++ @typeName(Value) ++ ">";
    var text: []const u8 = " <";
    for (@typeInfo(Value).@"enum".field_names, 0..) |tag, i| text = text ++ (if (i == 0) "" else "|") ++ tag;
    return text ++ ">";
}

fn writeDefault(comptime Value: type, value: Value, writer: *Writer) Writer.Error!void {
    switch (@typeInfo(Value)) {
        .bool => return writer.writeAll(if (value) "true" else "false"),
        .int, .float => return writer.print("{d}", .{value}),
        .@"enum" => return writer.writeAll(@tagName(value)),
        else => {},
    }
    if (Value == []const u8) return writer.print("\"{s}\"", .{value});
    json.write(Value, value, writer) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        // The value itself is still correct, only JSON cannot show it.
        else => try writer.writeAll("?"),
    };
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
        \\  --help
        \\      Show this text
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
        \\  --help
        \\      Show this text
        \\
    , try formatUsage(Defaults, "demo", &buffer));
}

const Point = struct { x: i8, y: i8 = 0 };

const Build = struct {
    /// Files to compile
    source: []const []const u8,
    jobs: []const u8 = "all",
    level: []const Level = &.{ .info, .debug },
    ratio: f32 = 0.5,
    /// Corners of the crop
    corner: []const Point,
    /// Where to publish
    server: struct { host: []const u8 = "localhost", max_conns: u16 } = .{ .max_conns = 10 },
    proxy: ?struct { port: u16, secure: bool } = null,

    pub const descriptions = docs.docs(@embedFile("cli.zig"), "Build");
};

test "cli: slices, nested structs, and JSON values" {
    var buffer: [256]u8 = undefined;
    const build = try parseInto(Build, &.{
        "--source",           "a",  "--corner", "{\"x\":1}", "--source=b", "--ratio",           "-2.5",
        "--server.max-conns", "20", "--level",  "debug",     "--corner",   "{\"x\":2,\"y\":3}", "--proxy.port=80",
        "--jobs=\xff=x",
    }, &buffer);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b" }), build.source);
    try testing.expectEqualDeep(@as([]const Point, &.{ .{ .x = 1 }, .{ .x = 2, .y = 3 } }), build.corner);
    try testing.expectEqualDeep(@as([]const Level, &.{.debug}), build.level);
    try testing.expectEqualStrings("\xff=x", build.jobs);
    try testing.expectEqual(-2.5, build.ratio);
    try testing.expectEqualStrings("localhost", build.server.host);
    try testing.expectEqual(20, build.server.max_conns);
    try testing.expectEqual(80, build.proxy.?.port);
    try testing.expect(!build.proxy.?.secure);

    const empty = try parseInto(Build, &.{}, &.{});
    try testing.expectEqual(0, empty.source.len);
    try testing.expectEqual(2, empty.level.len);
    try testing.expectEqual(10, empty.server.max_conns);
    try testing.expectEqual(null, empty.proxy);
    // The rest of a default struct stays when one of its fields is given.
    const host = try parseInto(Build, &.{"--server.host=h"}, &.{});
    try testing.expectEqual(10, host.server.max_conns);

    const Case = struct { args: []const []const u8, expected: ParseError };
    for ([_]Case{
        .{ .args = &.{"--proxy.secure"}, .expected = error.MissingFlag },
        .{ .args = &.{"--proxy"}, .expected = error.UnknownFlag },
        .{ .args = &.{"--server.max_conns=1"}, .expected = error.UnknownFlag },
        .{ .args = &.{ "--server.host=a", "--server.host=b" }, .expected = error.DuplicateFlag },
        .{ .args = &.{"--corner={\"x\":1"}, .expected = error.InvalidValue },
        .{ .args = &.{"--corner=1"}, .expected = error.InvalidValue },
        .{ .args = &.{"--ratio=nan"}, .expected = error.InvalidValue },
        .{ .args = &.{"--ratio=0x1p3"}, .expected = error.InvalidValue },
        .{ .args = &.{"--ratio=1e99"}, .expected = error.Overflow },
        .{ .args = &.{"--ratio="}, .expected = error.InvalidValue },
        .{ .args = &.{ "--source", "--ratio=1" }, .expected = error.MissingValue },
    }) |case| try testing.expectError(case.expected, parseInto(Build, case.args, &buffer));
    try testing.expectError(error.NoSpaceLeft, parseInto(Build, &.{"--source=a"}, buffer[0..8]));
}

test "cli: usage text of slices, nested structs, and descriptions" {
    var buffer: [2048]u8 = undefined;
    try testing.expectEqualStrings(
        \\Usage: demo [options]
        \\
        \\Options:
        \\  --source <string> (repeatable)
        \\      Files to compile
        \\  --jobs <string> (default: "all")
        \\  --level <debug|info> (repeatable, default: ["info","debug"])
        \\  --ratio <f32> (default: 0.5)
        \\  --corner <json> (repeatable)
        \\      Corners of the crop
        \\  --server.host <string> (default: "localhost")
        \\  --server.max-conns <u16> (default: 10)
        \\  --proxy.port <u16> (required with --proxy.*)
        \\  --proxy.secure (optional)
        \\  --help
        \\      Show this text
        \\
    , try formatUsage(Build, "demo", &buffer));
}

const Command = union(enum) {
    /// Serve the files
    serve: struct {
        /// Port to listen on
        port: u16,

        pub const descriptions = docs.docs(@embedFile("cli.zig"), "Command.serve");
    },
    /// Manage remotes
    remote_list: union(enum) { add: struct { name: []const u8 }, prune },
    version,

    pub const descriptions = docs.docs(@embedFile("cli.zig"), "Command");
};

test "cli: subcommands" {
    try testing.expectEqual(80, (try parse(Command, &.{ "serve", "--port", "80" })).serve.port);
    try testing.expectEqual(.version, std.meta.activeTag(try parse(Command, &.{"version"})));
    const add = try parse(Command, &.{ "remote-list", "add", "--name=x" });
    try testing.expectEqualStrings("x", add.remote_list.add.name);
    try testing.expect(try parseSentinel(Command, &.{ "remote-list", "prune" }) == .remote_list);

    const Case = struct { args: []const []const u8, expected: ParseError };
    for ([_]Case{
        .{ .args = &.{}, .expected = error.MissingCommand },
        .{ .args = &.{"remote-list"}, .expected = error.MissingCommand },
        .{ .args = &.{"remote_list"}, .expected = error.UnknownCommand },
        .{ .args = &.{"SERVE"}, .expected = error.UnknownCommand },
        .{ .args = &.{""}, .expected = error.UnknownCommand },
        .{ .args = &.{ "--port=1", "serve" }, .expected = error.UnknownCommand },
        .{ .args = &.{"serve"}, .expected = error.MissingFlag },
        .{ .args = &.{ "version", "--port=1" }, .expected = error.UnknownFlag },
        .{ .args = &.{ "version", "serve" }, .expected = error.UnexpectedPositional },
        .{ .args = &.{"--help"}, .expected = error.HelpRequested },
        .{ .args = &.{ "serve", "-h" }, .expected = error.HelpRequested },
        .{ .args = &.{ "serve", "--port=x", "--help" }, .expected = error.HelpRequested },
    }) |case| try testing.expectError(case.expected, parse(Command, case.args));
}

test "cli: start gives the value, or the text and code to exit with" {
    var buffer: [MAX_USAGE_BYTES]u8 = undefined;
    try testing.expectEqual(1, start(Command, "demo", &.{ "serve", "--port=1" }, &buffer).run.serve.port);

    const top =
        \\Usage: demo <command> [options]
        \\
        \\Commands:
        \\  serve        Serve the files
        \\  remote-list  Manage remotes
        \\  version
        \\
        \\Run 'demo <command> --help' for the options of a command.
        \\
    ;
    const serve =
        \\Usage: demo serve [options]
        \\
        \\Serve the files
        \\
        \\Options:
        \\  --port <u16> (required)
        \\      Port to listen on
        \\  --help
        \\      Show this text
        \\
    ;
    const Case = struct { args: []const [:0]const u8, code: u8 = 2, text: []const u8 };
    for ([_]Case{
        .{ .args = &.{"--help"}, .code = 0, .text = top },
        .{ .args = &.{ "serve", "--help" }, .code = 0, .text = serve },
        .{ .args = &.{}, .text = "demo: a command is required\n\n" ++ top },
        .{ .args = &.{"nope"}, .text = "demo: unknown command: nope\n\n" ++ top },
        .{ .args = &.{"serve"}, .text = "demo: --port is required\n\n" ++ serve },
        .{ .args = &.{ "serve", "--nope=secret" }, .text = "demo: unknown flag: --nope\n\n" ++ serve },
        .{ .args = &.{ "serve", "--port" }, .text = "demo: --port needs a value\n\n" ++ serve },
        .{ .args = &.{ "serve", "--port=x" }, .text = "demo: --port has an invalid value\n\n" ++ serve },
        .{ .args = &.{ "serve", "--port=65536" }, .text = "demo: the value of --port is out of range\n\n" ++ serve },
        .{ .args = &.{ "serve", "--port=1", "--port=1" }, .text = "demo: --port is given twice\n\n" ++ serve },
        .{ .args = &.{ "serve", "x" }, .text = "demo: unexpected argument: x\n\n" ++ serve },
    }) |case| {
        const exit = start(Command, "demo", case.args, &buffer).exit;
        try testing.expectEqualStrings(case.text, exit.text);
        try testing.expectEqual(case.code, exit.code);
        for (0..case.text.len) |size| {
            const cut = start(Command, "demo", case.args, buffer[0..size]).exit;
            try testing.expectEqualStrings(case.text[0..size], cut.text);
        }
    }
    const nested = start(Command, "demo", &.{ "remote-list", "add", "--help" }, &buffer).exit;
    try testing.expect(std.mem.startsWith(u8, nested.text, "Usage: demo remote-list add [options]\n"));
    const many: [MAX_ARGS + 1][:0]const u8 = @splat("serve");
    try testing.expectEqual(2, start(Command, "demo", &many, &buffer).exit.code);
}

test "cli: a field named help replaces the built-in flag" {
    const Own = struct { help: bool };
    try testing.expect((try parse(Own, &.{"--help"})).help);
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("Usage: demo [options]\n\nOptions:\n  --help (optional)\n", try formatUsage(Own, "demo", &buffer));
}

test "cli: random arguments never crash" {
    const words = [_][]const u8{
        "--source", "--source=a", "--corner",       "{\"x\":1}",    "--corner={}", "--server.host", "--proxy.port", "80",
        "--ratio",  "1e5",        "--proxy.secure", "--level=info", "--",          "",              "-",            "\xff",
    };
    var random: std.Random.DefaultPrng = .init(2);
    const r = random.random();
    var accepted: usize = 0;
    for (0..20_000) |_| {
        var args: [6][]const u8 = undefined;
        for (&args) |*arg| arg.* = words[r.uintLessThan(usize, words.len)];
        var buffer: [128]u8 = undefined;
        _ = parseInto(Build, args[0..r.uintAtMost(usize, args.len)], buffer[0..r.uintAtMost(usize, buffer.len)]) catch continue;
        accepted += 1;
    }
    try testing.expect(accepted > 100);
}
