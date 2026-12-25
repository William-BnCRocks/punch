# punch

Command line flags, JSON, HTTP routes, and MCP tool schemas for Zig, derived at
compile time from plain types. One struct is the parser, the encoder, the usage
text, and the schema.

- No allocation and no I/O: results go into buffers that you pass in.
- No dependencies and no operating system: all of it compiles for
  `wasm32-freestanding`.
- Bounded: every limit is a public `MAX_*` constant, and exceeding one is an
  error, or a compile error when the type itself is too large.

Needs Zig 0.17.1 or newer.

## Install

    zig fetch --save <url or path of punch>

```zig
// build.zig
exe.root_module.addImport("punch", b.dependency("punch", .{
    .target = target,
    .optimize = optimize,
}).module("punch"));
```

## Quickstart

This is [`examples/quickstart.zig`](examples/quickstart.zig), which
`zig build test` runs.

```zig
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
```

## Modules

| Module | Main functions |
|---|---|
| `punch.cli` | `parse`, `parseSentinel`, `formatUsage` |
| `punch.json` | `parse`, `stringify` |
| `punch.http` | `Route`, which has `match`, `formatPath`, and typed request and response bodies |
| `punch.mcp` | `toolList`, `schema`, `describe` |

`punch.http` describes routes and does not open connections. `punch.json` is
strict: unknown, repeated, and missing fields are errors, and a field may be left
out only when it has a default or is optional. The supported types are listed at
the top of each file in `src/`.

## Development

- `zig build test` - unit tests and the quickstart
- `zig build check-wasm` - compile every module for `wasm32-freestanding`

## License

MIT, see [LICENSE](LICENSE).
