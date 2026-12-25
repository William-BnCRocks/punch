//! Uses every module without an operating system. Build it with
//! `zig build check-wasm`.

const punch = @import("punch");

const Item = struct { id: u32, title: []const u8, score: f64 = 0, tags: [2]bool = .{ false, true } };

const PutItem = punch.http.Route(.{
    .method = .PUT,
    .path = "/items/:id",
    .Params = struct { id: u32 },
    .Request = Item,
    .Response = Item,
});

const Operation = union(enum) { put: Item, clear };

const tools = [_]punch.mcp.Tool{.{ .name = "items", .description = "Items", .Input = struct { ops: []const Operation } }};

var input: [4096]u8 = undefined;
var output: [4096]u8 = undefined;
var strings: [4096]u8 = undefined;

export fn inputPointer() [*]u8 {
    return &input;
}

/// Decodes and encodes an `Item`. Returns the output size, or 0 on failure.
export fn roundTrip(len: usize) usize {
    if (len > input.len) return 0;
    const item = PutItem.decodeRequest(input[0..len], &strings) catch return 0;
    return (PutItem.encodeResponse(item, &output) catch return 0).len;
}

/// Returns the id in the path, or 0 when the path does not match.
export fn matchPath(len: usize) u32 {
    if (len > input.len) return 0;
    const params = PutItem.match(.PUT, input[0..len], &strings) catch return 0;
    const id = (params orelse return 0).id;
    _ = PutItem.formatPath(.{ .id = id }, &output) catch return 0;
    return id;
}

export fn parseFlag(len: usize) u32 {
    if (len > input.len) return 0;
    const Options = struct { id: u32 = 1 };
    _ = punch.cli.formatUsage(Options, "items", &output) catch return 0;
    return (punch.cli.parse(Options, &.{input[0..len]}) catch return 0).id;
}

export fn schemaSize(len: usize) usize {
    if (len > input.len) return 0;
    const detail = punch.mcp.describe(Operation, input[0..len]) orelse "";
    return detail.len + (comptime punch.mcp.toolList(&tools, .full)).len;
}
