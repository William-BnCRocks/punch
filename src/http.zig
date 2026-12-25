//! HTTP routes described once and shared by servers and clients.
//!
//! A route binds a method, a path template, and the types of its path
//! parameters and JSON bodies:
//!
//!     const GetUser = Route(.{
//!         .method = .GET,
//!         .path = "/users/:id",
//!         .Params = struct { id: u64 },
//!         .Response = User,
//!     });
//!
//! Each `:name` segment must have a field of the same name in `Params`, and
//! each field a segment. Parameters may be integers, exhaustive enums, or
//! `[]const u8`. A body type of `void` means that the body is empty.

const std = @import("std");
const json = @import("json.zig");
const Writer = std.Io.Writer;

pub const MAX_PATH_BYTES = 2048;
pub const MAX_SEGMENTS = 16;
/// Bytes in one path parameter, after percent-decoding. This includes the
/// digits and sign of an integer.
pub const MAX_PARAM_BYTES = 256;

pub const Method = std.http.Method;

pub const Definition = struct {
    method: Method,
    path: []const u8,
    Params: type = struct {},
    Request: type = void,
    Response: type = void,
};

pub const MatchError = error{
    PathTooLong,
    ParamTooLong,
    InvalidParam,
    Overflow,
    NoSpaceLeft,
};

pub const FormatError = error{
    PathTooLong,
    ParamTooLong,
    InvalidParam,
    NoSpaceLeft,
};

pub const DecodeError = json.ParseError || error{UnexpectedBody};

pub fn Route(comptime definition: Definition) type {
    const parsed_segments = parseTemplate(definition);

    return struct {
        pub const method = definition.method;
        pub const path = definition.path;
        pub const Params = definition.Params;
        pub const Request = definition.Request;
        pub const Response = definition.Response;

        const segments = parsed_segments;

        /// Matches a request target, ignoring any query string. Returns null
        /// when the route does not apply, and an error when it does but a
        /// parameter is not valid. Decoded string parameters are stored in
        /// `param_buffer`.
        pub fn match(
            request_method: Method,
            target: []const u8,
            param_buffer: []u8,
        ) MatchError!?Params {
            if (request_method != method) return null;
            const path_len = std.mem.findScalar(u8, target, '?') orelse target.len;
            if (path_len > MAX_PATH_BYTES) return error.PathTooLong;
            if (path_len == 0 or target[0] != '/') return null;

            // The whole shape is checked first, so that a bad parameter is
            // reported only for a path that belongs to this route.
            var parts: [segments.len][]const u8 = undefined;
            var iterator = std.mem.splitScalar(u8, target[1..path_len], '/');
            for (segments, &parts) |segment, *part| {
                part.* = iterator.next() orelse return null;
                if (segment.is_param) {
                    if (part.len == 0) return null;
                } else if (!std.mem.eql(u8, segment.text, part.*)) return null;
            }
            if (iterator.next() != null) return null;

            var params: Params = undefined;
            var used: usize = 0;
            inline for (segments, 0..) |segment, i| {
                if (segment.is_param) {
                    const Param = @FieldType(Params, segment.text);
                    var decoded: [MAX_PARAM_BYTES]u8 = undefined;
                    const text = try percentDecode(parts[i], &decoded);
                    if (Param == []const u8) {
                        if (isDotSegment(text)) return error.InvalidParam;
                        if (text.len > param_buffer.len - used) return error.NoSpaceLeft;
                        const stored = param_buffer[used..][0..text.len];
                        @memcpy(stored, text);
                        used += text.len;
                        @field(params, segment.text) = stored;
                    } else {
                        @field(params, segment.text) = try parseParam(Param, text);
                    }
                }
            }
            return params;
        }

        /// Writes the path for `params` into `out`, percent-encoding values.
        pub fn formatPath(params: Params, out: []u8) FormatError![]const u8 {
            var writer: Writer = .fixed(out[0..@min(out.len, MAX_PATH_BYTES)]);
            writePath(params, &writer) catch |err| return switch (err) {
                error.WriteFailed => if (out.len > MAX_PATH_BYTES)
                    error.PathTooLong
                else
                    error.NoSpaceLeft,
                else => |other| other,
            };
            return writer.buffered();
        }

        fn writePath(
            params: Params,
            writer: *Writer,
        ) (Writer.Error || error{ ParamTooLong, InvalidParam })!void {
            inline for (segments) |segment| {
                try writer.writeByte('/');
                if (segment.is_param) {
                    const value = @field(params, segment.text);
                    switch (@typeInfo(@TypeOf(value))) {
                        .int => {
                            // `match` accepts at most this many digits.
                            var buffer: [MAX_PARAM_BYTES]u8 = undefined;
                            const text = std.fmt.bufPrint(&buffer, "{d}", .{value}) catch {
                                return error.ParamTooLong;
                            };
                            try writer.writeAll(text);
                        },
                        .@"enum" => try percentEncode(@tagName(value), writer),
                        else => {
                            if (value.len == 0 or isDotSegment(value)) return error.InvalidParam;
                            if (value.len > MAX_PARAM_BYTES) return error.ParamTooLong;
                            try percentEncode(value, writer);
                        },
                    }
                } else {
                    try writer.writeAll(segment.text);
                }
            }
        }

        pub fn encodeRequest(value: Request, out: []u8) json.StringifyError![]const u8 {
            return encodeBody(Request, value, out);
        }

        pub fn decodeRequest(body: []const u8, string_buffer: []u8) DecodeError!Request {
            return decodeBody(Request, body, string_buffer);
        }

        pub fn encodeResponse(value: Response, out: []u8) json.StringifyError![]const u8 {
            return encodeBody(Response, value, out);
        }

        pub fn decodeResponse(body: []const u8, string_buffer: []u8) DecodeError!Response {
            return decodeBody(Response, body, string_buffer);
        }
    };
}

fn encodeBody(comptime Body: type, value: Body, out: []u8) json.StringifyError![]const u8 {
    if (Body == void) return out[0..0];
    return json.stringify(Body, value, out);
}

fn decodeBody(comptime Body: type, body: []const u8, string_buffer: []u8) DecodeError!Body {
    if (Body == void) return if (body.len == 0) {} else error.UnexpectedBody;
    return json.parse(Body, body, string_buffer);
}

const Segment = struct { text: []const u8, is_param: bool };

fn segmentCount(comptime path: []const u8) usize {
    @setEvalBranchQuota(100_000);
    if (path.len == 0 or path[0] != '/') @compileError("route path must start with '/': " ++ path);
    if (path.len > MAX_PATH_BYTES) @compileError("route path exceeds MAX_PATH_BYTES: " ++ path);
    const count = std.mem.countScalar(u8, path, '/');
    if (count > MAX_SEGMENTS) @compileError("route path exceeds MAX_SEGMENTS: " ++ path);
    return count;
}

fn parseTemplate(comptime definition: Definition) [segmentCount(definition.path)]Segment {
    @setEvalBranchQuota(1_000_000);
    const path = definition.path;
    const Params = definition.Params;
    if (@typeInfo(Params) != .@"struct") @compileError("route Params must be a struct: " ++ path);

    var segments: [segmentCount(path)]Segment = undefined;
    var iterator = std.mem.splitScalar(u8, path[1..], '/');
    var param_count: usize = 0;
    for (&segments, 0..) |*segment, i| {
        const text = iterator.next().?;
        const is_param = text.len > 0 and text[0] == ':';
        segment.* = .{ .text = if (is_param) text[1..] else text, .is_param = is_param };
        if (!is_param) {
            if (text.len == 0 and path.len > 1) @compileError("route path has an empty segment: " ++ path);
            if (isDotSegment(text)) @compileError("route path has a dot segment: " ++ path);
            for (text) |byte| {
                if (!isUnreserved(byte)) @compileError("route path has an unsupported character: " ++ path);
            }
            continue;
        }
        if (!@hasField(Params, segment.text)) {
            @compileError("route parameter has no field in Params: " ++ text);
        }
        for (segments[0..i]) |other| {
            if (other.is_param and std.mem.eql(u8, other.text, segment.text)) {
                @compileError("route parameter is repeated: " ++ text);
            }
        }
        requireParam(@FieldType(Params, segment.text));
        param_count += 1;
    }
    if (param_count != @typeInfo(Params).@"struct".field_names.len) {
        @compileError("route Params has a field that is not in the path: " ++ path);
    }
    return segments;
}

fn requireParam(comptime Param: type) void {
    const supported = switch (@typeInfo(Param)) {
        .int => true,
        .@"enum" => |info| info.mode == .exhaustive,
        else => Param == []const u8,
    };
    if (!supported) @compileError("unsupported route parameter type: " ++ @typeName(Param));
    if (@typeInfo(Param) == .@"enum") {
        for (@typeInfo(Param).@"enum".field_names) |name| {
            if (name.len == 0 or name.len > MAX_PARAM_BYTES or isDotSegment(name)) {
                @compileError("unsupported route parameter tag: " ++ name);
            }
        }
    }
}

fn parseParam(comptime Param: type, text: []const u8) error{ InvalidParam, Overflow }!Param {
    if (@typeInfo(Param) == .@"enum") {
        return std.meta.stringToEnum(Param, text) orelse error.InvalidParam;
    }
    if (std.mem.findAny(u8, text, "_+") != null) return error.InvalidParam;
    return std.fmt.parseInt(Param, text, 10) catch |err| switch (err) {
        error.Overflow => error.Overflow,
        error.InvalidCharacter => error.InvalidParam,
    };
}

/// Clients and proxies rewrite these segments, even when percent-encoded.
fn isDotSegment(text: []const u8) bool {
    return std.mem.eql(u8, text, ".") or std.mem.eql(u8, text, "..");
}

fn isUnreserved(byte: u8) bool {
    return switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

fn percentEncode(text: []const u8, writer: *Writer) Writer.Error!void {
    for (text) |byte| {
        if (isUnreserved(byte)) {
            try writer.writeByte(byte);
        } else {
            try writer.print("%{X:0>2}", .{byte});
        }
    }
}

fn percentDecode(
    text: []const u8,
    out: *[MAX_PARAM_BYTES]u8,
) error{ InvalidParam, ParamTooLong }![]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (len += 1) {
        if (len == out.len) return error.ParamTooLong;
        if (text[index] != '%') {
            out[len] = text[index];
            index += 1;
            continue;
        }
        if (text.len - index < 3) return error.InvalidParam;
        const high = std.fmt.charToDigit(text[index + 1], 16) catch return error.InvalidParam;
        const low = std.fmt.charToDigit(text[index + 2], 16) catch return error.InvalidParam;
        out[len] = high << 4 | low;
        index += 3;
    }
    return out[0..len];
}

const testing = std.testing;

const Section = enum { posts, @"liked posts" };

const NewItem = struct { title: []const u8, count: u8 = 1 };
const Item = struct { id: u64, title: []const u8 };

const CreateItem = Route(.{
    .method = .POST,
    .path = "/users/:user/:section/items/:index",
    .Params = struct { user: []const u8, section: Section, index: i32 },
    .Request = NewItem,
    .Response = Item,
});

const Health = Route(.{ .method = .GET, .path = "/health" });
const Home = Route(.{ .method = .GET, .path = "/" });

test "http: match extracts typed parameters" {
    var buffer: [32]u8 = undefined;
    const params = (try CreateItem.match(.POST, "/users/ann/posts/items/-3?page=/2", &buffer)).?;
    try testing.expectEqualStrings("ann", params.user);
    try testing.expectEqual(.posts, params.section);
    try testing.expectEqual(-3, params.index);
}

test "http: match returns null for other routes" {
    var buffer: [32]u8 = undefined;
    const targets = [_][]const u8{
        "",
        "?",
        "/",
        "users/ann/posts/items/1",
        "/users/ann/posts/items",
        "/users/ann/posts/items/",
        "/users//posts/items/1",
        "/users/ann/posts/items/1/",
        "/users/ann/posts/items/1/more",
        "/Users/ann/posts/items/1",
        "/users/%zz/posts/other/1",
    };
    for (targets) |target| {
        try testing.expectEqual(null, try CreateItem.match(.POST, target, &buffer));
    }
    const target = "/users/ann/posts/items/1";
    try testing.expectEqual(null, try CreateItem.match(.GET, target, &buffer));
}

test "http: match reports invalid parameters" {
    const Case = struct { target: []const u8, expected: MatchError };
    const long_param: [MAX_PARAM_BYTES + 1]u8 = @splat('a');
    const long_path: [MAX_PATH_BYTES]u8 = @splat('a');
    const cases = [_]Case{
        .{ .target = "/users/ann/posts/items/x", .expected = error.InvalidParam },
        .{ .target = "/users/ann/posts/items/1_0", .expected = error.InvalidParam },
        .{ .target = "/users/ann/posts/items/+1", .expected = error.InvalidParam },
        .{ .target = "/users/ann/posts/items/2147483648", .expected = error.Overflow },
        .{ .target = "/users/ann/nope/items/1", .expected = error.InvalidParam },
        .{ .target = "/users/%/posts/items/1", .expected = error.InvalidParam },
        .{ .target = "/users/%4/posts/items/1", .expected = error.InvalidParam },
        .{ .target = "/users/%g0/posts/items/1", .expected = error.InvalidParam },
        .{ .target = "/users/%2e%2E/posts/items/1", .expected = error.InvalidParam },
        .{ .target = "/users/" ++ long_param ++ "/posts/items/1", .expected = error.ParamTooLong },
        .{ .target = "/" ++ long_path, .expected = error.PathTooLong },
    };
    var buffer: [MAX_PARAM_BYTES + 1]u8 = undefined;
    for (cases) |case| {
        try testing.expectError(case.expected, CreateItem.match(.POST, case.target, &buffer));
    }
    const target = "/users/ann/posts/items/1";
    try testing.expectError(error.NoSpaceLeft, CreateItem.match(.POST, target, buffer[0..2]));
}

test "http: formatted paths match again" {
    const expected = "/users/a%2Fb%20%C3%A9%25/liked%20posts/items/-2147483648";
    const params: CreateItem.Params = .{
        .user = "a/b \u{e9}%",
        .section = .@"liked posts",
        .index = std.math.minInt(i32),
    };
    const out = try testing.allocator.alloc(u8, expected.len);
    defer testing.allocator.free(out);
    const path = try CreateItem.formatPath(params, out);
    try testing.expectEqualStrings(expected, path);

    const strings = try testing.allocator.alloc(u8, params.user.len);
    defer testing.allocator.free(strings);
    try testing.expectEqualDeep(params, (try CreateItem.match(.POST, path, strings)).?);

    for (0..expected.len) |size| {
        try testing.expectError(error.NoSpaceLeft, CreateItem.formatPath(params, out[0..size]));
    }
}

test "http: formatPath rejects parameters that cannot match" {
    var out: [MAX_PATH_BYTES + 1]u8 = undefined;
    for ([_][]const u8{ "", ".", ".." }) |user| {
        const params: CreateItem.Params = .{ .user = user, .section = .posts, .index = 0 };
        try testing.expectError(error.InvalidParam, CreateItem.formatPath(params, &out));
    }
    const long: [MAX_PARAM_BYTES + 1]u8 = @splat('a');
    const params: CreateItem.Params = .{ .user = &long, .section = .posts, .index = 0 };
    try testing.expectError(error.ParamTooLong, CreateItem.formatPath(params, &out));
}

test "http: formatPath enforces MAX_PATH_BYTES" {
    const Text = []const u8;
    const Wide = Route(.{
        .method = .GET,
        .path = "/:a/:b/:c",
        .Params = struct { a: Text, b: Text, c: Text },
    });
    const text: [MAX_PARAM_BYTES]u8 = @splat(' ');
    var out: [MAX_PATH_BYTES + 1]u8 = undefined;
    const params: Wide.Params = .{ .a = &text, .b = &text, .c = &text };
    try testing.expectError(error.PathTooLong, Wide.formatPath(params, &out));
    try testing.expectError(error.NoSpaceLeft, Wide.formatPath(params, out[0..MAX_PATH_BYTES]));
}

test "http: integers that format also match" {
    var out: [MAX_PATH_BYTES]u8 = undefined;
    inline for (.{ u0, u1, i1, i8, u64, i128, u256, i512, u848, i848, u1024, i1024, u4096 }) |Int| {
        const Number = Route(.{ .method = .GET, .path = "/:n", .Params = struct { n: Int } });
        for ([_]Int{ std.math.minInt(Int), 0, std.math.maxInt(Int) }) |n| {
            const path = Number.formatPath(.{ .n = n }, &out) catch |err| {
                try testing.expectEqual(error.ParamTooLong, err);
                try testing.expect(@bitSizeOf(Int) > 848);
                continue;
            };
            try testing.expect(n == 0 or @bitSizeOf(Int) <= 848);
            try testing.expectEqual(n, (try Number.match(.GET, path, &.{})).?.n);
        }
    }
}

test "http: integer parameters are bounded by MAX_PARAM_BYTES" {
    var out: [MAX_PATH_BYTES]u8 = undefined;
    const Wide = Route(.{ .method = .GET, .path = "/:n", .Params = struct { n: i1024 } });
    const limit = comptime blk: {
        @setEvalBranchQuota(10_000);
        var power: i1024 = 1;
        for (0..MAX_PARAM_BYTES) |_| power *= 10;
        break :blk power;
    };
    // The sign counts as one byte, so negative values have one digit less.
    const smallest = -@divExact(limit, 10) + 1;
    for ([_]i1024{ limit - 1, smallest }) |n| {
        const path = try Wide.formatPath(.{ .n = n }, &out);
        try testing.expectEqual(1 + MAX_PARAM_BYTES, path.len);
        try testing.expectEqual(n, (try Wide.match(.GET, path, &.{})).?.n);
        try testing.expectError(error.NoSpaceLeft, Wide.formatPath(.{ .n = n }, out[0..MAX_PARAM_BYTES]));
    }
    for ([_]i1024{ limit, smallest - 1 }) |n| {
        try testing.expectError(error.ParamTooLong, Wide.formatPath(.{ .n = n }, &out));
    }
}

test "http: routes without parameters" {
    var out: [16]u8 = undefined;
    try testing.expect(try Health.match(.GET, "/health", &.{}) != null);
    try testing.expect(try Health.match(.GET, "/health/", &.{}) == null);
    try testing.expectEqualStrings("/health", try Health.formatPath(.{}, &out));
    try testing.expect(try Home.match(.GET, "/?a=b", &.{}) != null);
    try testing.expect(try Home.match(.GET, "/health", &.{}) == null);
    try testing.expectEqualStrings("/", try Home.formatPath(.{}, &out));
}

test "http: bodies are bound to the route types" {
    var out: [64]u8 = undefined;
    var strings: [16]u8 = undefined;
    const request = try CreateItem.encodeRequest(.{ .title = "one" }, &out);
    try testing.expectEqualStrings("{\"title\":\"one\",\"count\":1}", request);
    const new_item = try CreateItem.decodeRequest(request, &strings);
    try testing.expectEqualDeep(NewItem{ .title = "one" }, new_item);

    const response = try CreateItem.encodeResponse(.{ .id = 7, .title = "one" }, &out);
    const item = try CreateItem.decodeResponse(response, &strings);
    try testing.expectEqualDeep(Item{ .id = 7, .title = "one" }, item);
    try testing.expectError(error.UnknownField, CreateItem.decodeRequest(response, &strings));

    try testing.expectEqualStrings("", try Health.encodeResponse({}, &out));
    try Health.decodeRequest("", &strings);
    try testing.expectError(error.UnexpectedBody, Health.decodeRequest("{}", &strings));
}
