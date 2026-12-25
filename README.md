# punch

Command line flags, JSON, HTTP routes, and MCP tool schemas for Zig, derived at
compile time from plain types. One type is the parser, the encoder, the usage
text, and the schema.

- No allocation and no I/O: results go into buffers that you pass in.
- No dependencies and no operating system: all of it compiles for
  `wasm32-freestanding`.
- Bounded: every limit is a public `MAX_*` constant, and exceeding one is an
  error, or a compile error when the type itself is too large.

Needs Zig 0.17.1 or newer.

## Install

    zig fetch --save https://github.com/William-BnCRocks/punch/archive/refs/tags/v0.2.0.tar.gz

```zig
// build.zig
exe.root_module.addImport("punch", b.dependency("punch", .{
    .target = target,
    .optimize = optimize,
}).module("punch"));
```

The examples below are from [`examples/quickstart.zig`](examples/quickstart.zig),
which `zig build test` runs.

## Command line

```zig
const Command = union(enum) {
    /// Serve a directory
    serve: struct {
        /// Directories to serve
        root: []const []const u8,
        listen: struct { host: []const u8 = "localhost", port: u16 = 8080 } = .{},
        verbose: bool,

        pub const descriptions = punch.docs(@embedFile("quickstart.zig"), "Command.serve");
    },
    /// Print the version
    version,

    pub const descriptions = punch.docs(@embedFile("quickstart.zig"), "Command");
};

test "cli" {
    var buffer: [punch.cli.MAX_USAGE_BYTES]u8 = undefined;
    const args = [_][:0]const u8{ "serve", "--root", "a", "--root", "b", "--listen.port=80" };
    // `.exit` has the text to print and the exit code, for `--help` or a mistake.
    const serve = switch (punch.cli.start(Command, "demo", &args, &buffer)) {
        .run => |command| command.serve,
        .exit => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(2, serve.root.len);
    try testing.expectEqual(80, serve.listen.port);

    const help = punch.cli.start(Command, "demo", &.{ "serve", "--help" }, &buffer).exit;
    try testing.expectEqual(0, help.code);
    try testing.expectEqualStrings(
        \\Usage: demo serve [options]
        \\
        \\Serve a directory
        \\
        \\Options:
        \\  --root <string> (repeatable)
        \\      Directories to serve
        \\  --listen.host <string> (default: "localhost")
        \\  --listen.port <u16> (default: 8080)
        \\  --verbose (optional)
        \\  --help
        \\      Show this text
        \\
    , help.text);
}
```

- A union is a choice of subcommands. For a program without them, use a struct.
- Slices are repeated flags, nested structs are `--outer.inner`, and other types
  are given as JSON.
- `punch.docs` reads the doc comments of a type at compile time, for usage texts
  and MCP schemas. `pub const descriptions = .{ .port = "..." }` works as well.
- `parse` and `parseInto` return an error instead of a text.

## JSON

```zig
const User = struct { id: u64, name: []const u8, tags: []const []const u8 = &.{} };

test "json" {
    var out: [128]u8 = undefined;
    const users: []const User = &.{ .{ .id = 7, .name = "Ann", .tags = &.{"admin"} }, .{ .id = 8, .name = "Bo" } };
    const text = try punch.json.stringify([]const User, users, &out);
    try testing.expectEqualStrings(
        \\[{"id":7,"name":"Ann","tags":["admin"]},{"id":8,"name":"Bo","tags":[]}]
    , text);

    // Strings and slices of the result are stored here.
    var buffer: [256]u8 = undefined;
    try testing.expectEqualDeep(users, try punch.json.parse([]const User, text, &buffer));
}
```

Parsing is strict: unknown, repeated, and missing fields are errors, and a field
may be left out only when it has a default or is optional. Structs, slices,
arrays, tagged unions, enums, and optionals nest up to `MAX_DEPTH`.

## HTTP

```zig
const ListPosts = punch.http.Route(.{
    .method = .GET,
    .path = "/users/:id/posts",
    .Params = struct { id: u64 },
    .Query = struct { tag: []const []const u8 = &.{}, page: u32 = 1 },
    .Response = []const User,
});

const Upload = punch.http.Route(.{
    .method = .POST,
    .path = "/uploads",
    .Form = struct { owner: User, bundle: punch.http.File },
});

test "http" {
    var out: [512]u8 = undefined;
    var buffer: [256]u8 = undefined;
    // The client builds the target, and the server matches it.
    const target = try ListPosts.formatTarget(.{ .id = 7 }, .{ .tag = &.{ "a", "b c" } }, &out);
    try testing.expectEqualStrings("/users/7/posts?tag=a&tag=b%20c&page=1", target);
    const method = punch.http.Method.fromString("GET").?;
    const params = (try ListPosts.match(method, target, &.{})).?;
    try testing.expectEqual(7, params.id);
    const query = try ListPosts.parseQuery(target, &buffer);
    try testing.expectEqualStrings("b c", query.tag[1]);

    // A multipart form, where the struct `owner` is a JSON part.
    const body = try Upload.encodeForm(.{
        .owner = .{ .id = 7, .name = "Ann" },
        .bundle = .{ .filename = "a.zip", .content_type = "application/zip", .data = "PK" },
    }, "random", &out);
    const form = try Upload.decodeForm("multipart/form-data; boundary=random", body, &buffer);
    try testing.expectEqualStrings("Ann", form.owner.name);
    try testing.expectEqualStrings("a.zip", form.bundle.filename);
}
```

- `parseQuery`, `formatQuery`, `parseForm`, and `formatForm` do the same without
  a route. Queries and forms are as strict as JSON, but an absent slice is empty.
- `parseQueryWith` takes `QueryOptions`, which are off by default.
  `.ignore_unknown = true` skips names that are not fields, such as the ones that
  trackers and OAuth servers add. `.empty_is_null = true` reads `?kind=` as null
  when `kind` is optional. Without it that is an empty string, or an error if the
  field is not a string.
- To stream a large upload, use `boundaryOf` and `Part.parseHeaders` on the
  pieces that you read.
- Nothing here opens a connection or uses the HTTP code of the standard library.

## MCP

```zig
const Operation = union(enum) {
    /// Rename a file
    rename: struct { from: []const u8, to: []const u8 },
    /// Undo the last change
    undo,

    pub const descriptions = punch.docs(@embedFile("quickstart.zig"), "Operation");
};

const Edit = struct { ops: []const Operation };

const tools = [_]punch.mcp.Tool{.{ .name = "files", .description = "Change files", .Input = Edit }};

test "mcp" {
    // The result of `tools/list`, as a string constant.
    const list = comptime punch.mcp.toolList(&tools, .compact);
    try testing.expect(std.mem.find(u8, list, "\"rename\"") != null);
    // The arguments of one operation, on demand.
    const rename = punch.mcp.describe(Operation, "rename").?;
    try testing.expect(std.mem.find(u8, rename, "Rename a file") != null);
    // The arguments of a call.
    var buffer: [128]u8 = undefined;
    const edit = try punch.json.parse(Edit,
        \\{"ops":[{"rename":{"from":"a","to":"b"}},{"undo":{}}]}
    , &buffer);
    try testing.expectEqualStrings("b", edit.ops[0].rename.to);
}
```

## Development

- `zig build test` - all tests, the quickstart, and the check below
- `zig build check-wasm` - compile every module for `wasm32-freestanding`
- `zig build audit` - the tests in Debug and ReleaseSafe, the freestanding checks,
  and [a package that depends on punch](examples/consumer_smoke/src/main.zig)
- `git config core.hooksPath .githooks` - check commits, and run the audit
  before a push

The supported types are listed at the top of each file in `src/`.

## Security

See [SECURITY.md](SECURITY.md) to report a vulnerability.

## License

MIT, see [LICENSE](LICENSE).
