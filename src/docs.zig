//! Descriptions of struct fields and union members, for usage texts and
//! schemas.
//!
//! A type describes its members with `pub const descriptions`, which has a
//! string for each member that needs one. The compiler does not expose doc
//! comments to a program, so `docs` reads them from the source text:
//!
//!     const Options = struct {
//!         /// Port to listen on
//!         port: u16 = 8080,
//!
//!         pub const descriptions = punch.docs(@embedFile("main.zig"), "Options");
//!     };
//!
//! Without doc comments, write `pub const descriptions = .{ .port = "..." }`.

const std = @import("std");

/// The doc comments of the members of one container in `source`, which is the
/// text of a Zig file. `path` leads to the container through the names of
/// constants or fields, such as `"Command.serve"`, from the top level of the
/// file, so types inside functions are out of reach. This runs at compile time
/// and leaves nothing of `source` in the program.
pub fn docs(comptime source: [:0]const u8, comptime path: []const u8) Docs(source, path) {
    return .{};
}

fn Docs(comptime source: [:0]const u8, comptime path: []const u8) type {
    @setEvalBranchQuota(100_000_000);
    var tokens: std.zig.Tokenizer = .init(source);
    var steps = std.mem.splitScalar(u8, path, '.');
    while (steps.next()) |step| enter(&tokens, step, path);

    var names: []const []const u8 = &.{};
    var texts: []const []const u8 = &.{};
    var pending: []const u8 = "";
    var depth: usize = 0;
    while (true) {
        const token = tokens.next();
        const text = source[token.loc.start..token.loc.end];
        switch (token.tag) {
            .doc_comment => {
                const line = std.mem.trim(u8, text[3..], " \t\r");
                pending = pending ++ (if (pending.len == 0 or line.len == 0) "" else " ") ++ line;
                continue;
            },
            // Declarations start with a keyword, and only fields with a name.
            .identifier => if (depth == 0 and pending.len > 0) {
                names = names ++ .{unquoted(text)};
                texts = texts ++ .{pending};
            },
            .l_brace, .l_paren, .l_bracket => depth += 1,
            .r_brace, .r_paren, .r_bracket => {
                if (depth == 0) break;
                depth -= 1;
            },
            .eof, .invalid => @compileError("unexpected end of the source of " ++ path),
            else => {},
        }
        pending = "";
    }

    var attrs: [names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    const final = texts;
    for (&attrs, final) |*attr, *text| attr.* = .{ .default_value_ptr = @ptrCast(text) };
    return @Struct(.auto, null, names, &@splat([]const u8), &attrs);
}

/// Moves into the braces of the constant or field `name`.
fn enter(comptime tokens: *std.zig.Tokenizer, comptime name: []const u8, comptime path: []const u8) void {
    var depth: usize = 0;
    var is_named = false;
    while (true) {
        const token = tokens.next();
        switch (token.tag) {
            .equal, .colon => if (is_named) break,
            .l_brace, .l_paren, .l_bracket => depth += 1,
            .r_brace, .r_paren, .r_bracket => {
                if (depth == 0) @compileError("no container in the source: " ++ path);
                depth -= 1;
            },
            .eof, .invalid => @compileError("no container in the source: " ++ path),
            else => {},
        }
        const text = tokens.buffer[token.loc.start..token.loc.end];
        is_named = depth == 0 and token.tag == .identifier and std.mem.eql(u8, unquoted(text), name);
    }
    while (true) switch (tokens.next().tag) {
        .l_brace => return,
        .semicolon, .eof, .invalid => @compileError("not a container in the source: " ++ path),
        else => {},
    };
}

fn unquoted(comptime identifier: []const u8) []const u8 {
    return if (identifier[0] == '@') identifier[2 .. identifier.len - 1] else identifier;
}

pub fn descriptionOf(comptime T: type, comptime name: []const u8) ?[]const u8 {
    if (!@hasDecl(T, "descriptions")) return null;
    return if (@hasField(@TypeOf(T.descriptions), name)) @field(T.descriptions, name) else null;
}

/// A description of a member that was renamed or removed must not go unnoticed.
pub fn checkDescriptions(comptime T: type, comptime names: []const [:0]const u8) void {
    if (!@hasDecl(T, "descriptions")) return;
    outer: for (@typeInfo(@TypeOf(T.descriptions)).@"struct".field_names) |described| {
        for (names) |name| if (std.mem.eql(u8, name, described)) continue :outer;
        @compileError(@typeName(T) ++ " describes a missing member: " ++ described);
    }
}

const testing = std.testing;

const Outer = struct {
    /// A constant is not a member.
    const limit = 3;

    /// First line
    /// and second line.
    first: u8 = fallback(.{ 1, 2 }),
    plain: u8,
    /// Quoted
    @"error": struct {
        /// Inside
        code: u8,

        pub const descriptions = docs(@embedFile("docs.zig"), "Outer.error");
    },

    /// A function is not a member either.
    fn fallback(pair: [2]u8) u8 {
        return pair[0] + limit;
    }

    pub const descriptions = docs(@embedFile("docs.zig"), "Outer");
};

test "docs: reads the doc comments of members" {
    try testing.expectEqualStrings("First line and second line.", comptime descriptionOf(Outer, "first").?);
    try testing.expectEqualStrings("Quoted", comptime descriptionOf(Outer, "error").?);
    try testing.expectEqual(null, comptime descriptionOf(Outer, "plain"));
    try testing.expectEqual(2, @typeInfo(@TypeOf(Outer.descriptions)).@"struct".field_names.len);
    const Inner = @FieldType(Outer, "error");
    try testing.expectEqualStrings("Inside", comptime descriptionOf(Inner, "code").?);
    comptime checkDescriptions(Outer, @typeInfo(Outer).@"struct".field_names);
}
