//! Uses punch the way another package does. Any wrong result is an error, so
//! the exit code is the result of the test.

const std = @import("std");
const punch = @import("punch");

const Command = union(enum) {
    serve: struct { port: u16 = 8080, root: []const []const u8 },
    version,
};

const Item = struct { id: u32, name: []const u8, tags: []const []const u8 = &.{} };

const PutItem = punch.http.Route(.{
    .method = .PUT,
    .path = "/items/:id",
    .Params = struct { id: u32 },
    .Query = struct { note: []const u8 = "" },
    .Request = Item,
    .Response = Item,
});

const Upload = punch.http.Route(.{
    .method = .POST,
    .path = "/uploads",
    .Form = struct { item: Item, file: punch.http.File },
});

const Operation = union(enum) { put: Item, clear };
const Batch = struct { ops: []const Operation };
const tools = [_]punch.mcp.Tool{.{ .name = "items", .description = "Change items", .Input = Batch }};

pub fn main() !void {
    try cli();
    try json();
    try http();
    try form();
    try mcp();
}

fn cli() !void {
    var buffer: [punch.cli.MAX_USAGE_BYTES]u8 = undefined;
    switch (punch.cli.start(Command, "smoke", &.{ "serve", "--port=80", "--root", "a", "--root", "b" }, &buffer)) {
        .run => |command| {
            try expect(command.serve.port == 80);
            try expect(command.serve.root.len == 2);
            try expectText("b", command.serve.root[1]);
        },
        .exit => return error.SmokeFailed,
    }
    switch (punch.cli.start(Command, "smoke", &.{ "serve", "--port=65536" }, &buffer)) {
        .run => return error.SmokeFailed,
        .exit => |exit| try expect(exit.code == 2 and exit.text.len > 0),
    }
    try expectError(error.UnknownCommand, punch.cli.parseInto(Command, &.{"stop"}, &buffer));
    try expectError(error.UnknownFlag, punch.cli.parseInto(Command, &.{ "serve", "--host=a" }, &buffer));
    const too_many: [punch.cli.MAX_ARGS + 1][]const u8 = @splat("version");
    try expectError(error.TooManyArgs, punch.cli.parseInto(Command, &too_many, &buffer));
}

fn json() !void {
    const text =
        \\{"id":7,"name":"Ann","tags":["a","b"]}
    ;
    var buffer: [128]u8 = undefined;
    const item = try punch.json.parse(Item, text, &buffer);
    var out: [text.len]u8 = undefined;
    try expectText(text, try punch.json.stringify(Item, item, &out));

    try expectError(error.NoSpaceLeft, punch.json.stringify(Item, item, out[0 .. out.len - 1]));
    try expectError(error.NoSpaceLeft, punch.json.parse(Item, text, buffer[0..2]));
    try expectError(error.UnexpectedEnd, punch.json.parse(Item, text[0 .. text.len - 1], &buffer));
    try expectError(error.TrailingData, punch.json.parse(Item, text ++ "1", &buffer));
    try expectError(error.UnknownField, punch.json.parse(Item, "{\"other\":1}", &buffer));
    try expectError(error.MissingField, punch.json.parse(Item, "{\"id\":7}", &buffer));
}

fn http() !void {
    var out: [128]u8 = undefined;
    var buffer: [64]u8 = undefined;
    const target = try PutItem.formatTarget(.{ .id = 7 }, .{ .note = "a b&c" }, &out);
    try expectText("/items/7?note=a%20b%26c", target);
    const params = try PutItem.match(.PUT, target, &.{}) orelse return error.SmokeFailed;
    try expect(params.id == 7);
    try expectText("a b&c", (try PutItem.parseQuery(target, &buffer)).note);

    try expect(try PutItem.match(.GET, target, &.{}) == null);
    try expect(try PutItem.match(.PUT, "/other/7", &.{}) == null);
    try expectError(error.NoSpaceLeft, PutItem.formatTarget(.{ .id = 7 }, .{}, out[0..4]));
    try expectError(error.InvalidValue, PutItem.parseQuery("/items/7?note=%zz", &buffer));
    const too_long: [punch.http.MAX_QUERY_BYTES + 1]u8 = @splat('a');
    try expectError(error.QueryTooLong, PutItem.parseQuery("/items/7?" ++ too_long, &buffer));
}

fn form() !void {
    const content_type = "multipart/form-data; boundary=smoke";
    var out: [512]u8 = undefined;
    var buffer: [128]u8 = undefined;
    const body = try Upload.encodeForm(.{
        .item = .{ .id = 7, .name = "Ann" },
        .file = .{ .filename = "a.bin", .content_type = "application/octet-stream", .data = "\x00\r\n--" },
    }, "smoke", &out);
    const value = try Upload.decodeForm(content_type, body, &buffer);
    try expectText("Ann", value.item.name);
    try expectText("\x00\r\n--", value.file.data);

    try expectError(error.InvalidForm, Upload.decodeForm(content_type, body[0 .. body.len / 2], &buffer));
    try expectError(error.InvalidForm, Upload.decodeForm("text/plain", body, &buffer));
}

fn mcp() !void {
    const list = comptime punch.mcp.toolList(&tools, .full);
    try expect(std.mem.find(u8, list, "\"items\"") != null);
    try expect(punch.mcp.describe(Operation, "put") != null);
    try expect(punch.mcp.describe(Operation, "drop") == null);

    var buffer: [256]u8 = undefined;
    const batch = try punch.json.parse(Batch, "{\"ops\":[{\"put\":{\"id\":1,\"name\":\"a\"}},{\"clear\":{}}]}", &buffer);
    try expect(batch.ops.len == 2 and batch.ops[1] == .clear);
    try expectError(error.UnknownField, punch.json.parse(Batch, "{\"ops\":[{\"drop\":{}}]}", &buffer));
}

fn expect(ok: bool) !void {
    if (!ok) return error.SmokeFailed;
}

fn expectText(expected: []const u8, actual: []const u8) !void {
    try expect(std.mem.eql(u8, expected, actual));
}

fn expectError(expected: anyerror, result: anytype) !void {
    if (result) |_| return error.SmokeFailed else |err| if (err != expected) {
        std.debug.print("expected {t}, found {t}\n", .{ expected, err });
        return error.SmokeFailed;
    }
}
