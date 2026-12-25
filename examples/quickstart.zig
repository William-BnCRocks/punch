//! The code shown in the README. `zig build test` runs it.

const std = @import("std");
const punch = @import("punch");
const testing = std.testing;

const Options = struct {
    host: []const u8 = "localhost",
    max_jobs: u8 = 4,
    verbose: bool,
};

test "cli" {
    const options = try punch.cli.parse(Options, &.{ "--max-jobs", "8", "--verbose" });
    try testing.expectEqualStrings("localhost", options.host);
    try testing.expectEqual(8, options.max_jobs);
    try testing.expect(options.verbose);
}

const User = struct { id: u64, name: []const u8, email: ?[]const u8 = null };

test "json" {
    var out: [128]u8 = undefined;
    const text = try punch.json.stringify(User, .{ .id = 7, .name = "Ann" }, &out);
    try testing.expectEqualStrings(
        \\{"id":7,"name":"Ann","email":null}
    , text);

    var strings: [64]u8 = undefined;
    const user = try punch.json.parse(User, text, &strings);
    try testing.expectEqualStrings("Ann", user.name);
}

const GetUser = punch.http.Route(.{
    .method = .GET,
    .path = "/users/:id",
    .Params = struct { id: u64 },
    .Response = User,
});

test "http" {
    var buffer: [64]u8 = undefined;
    // The client builds the path, and the server matches it.
    const path = try GetUser.formatPath(.{ .id = 7 }, &buffer);
    try testing.expectEqualStrings("/users/7", path);
    const params = (try GetUser.match(.GET, path, &.{})).?;
    try testing.expectEqual(7, params.id);
}

const Operation = union(enum) {
    rename: struct { from: []const u8, to: []const u8 },
    undo,

    pub const descriptions = .{ .rename = "Rename a file", .undo = "Undo the last change" };
};

const tools = [_]punch.mcp.Tool{.{
    .name = "files",
    .description = "Change files",
    .Input = struct { ops: []const Operation },
}};

test "mcp" {
    // The result of `tools/list`, as a string constant.
    const list = comptime punch.mcp.toolList(&tools, .compact);
    try testing.expect(std.mem.find(u8, list, "\"rename\"") != null);
    // The arguments of one operation, on demand.
    const rename = punch.mcp.describe(Operation, "rename").?;
    try testing.expect(std.mem.find(u8, rename, "Rename a file") != null);
}
