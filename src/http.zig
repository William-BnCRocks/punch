//! HTTP routes described once and shared by servers and clients.
//!
//! A route binds a method, a path template, and the types of its path
//! parameters, query, and bodies:
//!
//!     const GetUser = Route(.{
//!         .method = .GET,
//!         .path = "/users/:id",
//!         .Params = struct { id: u64 },
//!         .Query = struct { fields: []const []const u8 = &.{} },
//!         .Response = User,
//!     });
//!
//! Each `:name` segment must have a field of the same name in `Params`, and
//! each field a segment. Parameters may be integers, exhaustive enums, or
//! `[]const u8`. A body type of `void` means that the body is empty.
//!
//! In a query and in a form, a slice is a name that is repeated. Unknown names
//! are errors, and so are missing and repeated ones, except that an absent
//! slice is empty. A nested struct has names like `outer.inner` in a query and
//! is a JSON part in a form. Other types, such as slices of structs, have JSON
//! values. `QueryOptions` relaxes some of this for queries.
//!
//! This module describes requests and does not open connections.

const std = @import("std");
const fields = @import("fields.zig");
const json = @import("json.zig");
const multipart = @import("multipart.zig");
const percent = @import("percent.zig");
const Storage = @import("storage.zig").Storage;
const Writer = std.Io.Writer;
const http = @This();

pub const MAX_PATH_BYTES = 2048;
pub const MAX_SEGMENTS = 16;
/// Bytes in one path parameter, after percent-decoding. This includes the
/// digits and sign of an integer.
pub const MAX_PARAM_BYTES = 256;
pub const MAX_QUERY_BYTES = 8 * 1024;
/// Fields in one query or form type, including those of nested structs.
pub const MAX_FIELDS = fields.MAX_FIELDS;
/// Values in one query or form, including the repeated ones.
pub const MAX_VALUES = fields.MAX_VALUES;
pub const MAX_BOUNDARY_BYTES = multipart.MAX_BOUNDARY_BYTES;
pub const MAX_PART_HEADER_BYTES = multipart.MAX_PART_HEADER_BYTES;

pub const Method = enum {
    GET,
    HEAD,
    POST,
    PUT,
    PATCH,
    DELETE,
    OPTIONS,

    /// Names of methods are case-sensitive. Null for a method not listed here.
    pub fn fromString(text: []const u8) ?Method {
        return std.meta.stringToEnum(Method, text);
    }

    pub fn name(method: Method) []const u8 {
        return @tagName(method);
    }
};

pub const Definition = struct {
    method: Method,
    path: []const u8,
    Params: type = struct {},
    Query: type = struct {},
    /// A JSON body.
    Request: type = void,
    /// A `multipart/form-data` body, in place of `Request`.
    Form: type = void,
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

pub const ValuesError = error{
    UnknownField,
    DuplicateField,
    TooManyValues,
} || fields.FinishError;

pub const QueryError = ValuesError || error{QueryTooLong};

/// `NotRepresentable` stands for a value that a reader would not get back: a
/// null or an empty slice where the default is something else, and in a form a
/// file name or data that would break the syntax.
const UnwritableError = json.StringifyError || error{NotRepresentable};

pub const FormatQueryError = UnwritableError || error{QueryTooLong};

/// What `parseQueryWith` accepts beyond the strict rules of `parseQuery`.
pub const QueryOptions = struct {
    /// Skips every name that is not a field, including one that is too long or
    /// badly encoded to be a field. The value of a skipped name is not checked
    /// and does not count towards `MAX_VALUES`.
    ignore_unknown: bool = false,
    /// Reads an empty value, as in `kind=` or just `kind`, as null when the
    /// field is optional, even if its default is something else. An optional
    /// slice is null when its only value is empty.
    ///
    /// Fields that are not optional are read as before: `[]const u8` is the
    /// empty string, and a number, bool, or enum is `error.InvalidValue`, with
    /// or without a default. A field of a nested struct goes by its own type,
    /// and an optional struct is still present when only empty values are given.
    empty_is_null: bool = false,
};

/// Decodes a URL query, without the question mark. An
/// `application/x-www-form-urlencoded` body has the same syntax. Strings and
/// slices are stored in `buffer`.
///
/// An empty value is the empty string for `[]const u8` and `?[]const u8`, and
/// `error.InvalidValue` for a number, bool, or enum, optional or not.
pub fn parseQuery(comptime T: type, query: []const u8, buffer: []u8) QueryError!T {
    return parseQueryWith(T, query, buffer, .{});
}

/// Like `parseQuery`, for a query that others add names to, or that a browser
/// makes from a form with empty inputs.
pub fn parseQueryWith(
    comptime T: type,
    query: []const u8,
    buffer: []u8,
    options: QueryOptions,
) QueryError!T {
    if (query.len > MAX_QUERY_BYTES) return error.QueryTooLong;
    const Values = fields.Values(T, .query);
    var values: Values = .{ .empty_is_null = options.empty_is_null };
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        if (pair.len == 0) continue;
        const name_len = std.mem.findScalar(u8, pair, '=') orelse pair.len;
        var name_buffer: [fields.MAX_NAME_BYTES]u8 = undefined;
        const name = percent.decode(pair[0..name_len], &name_buffer, .space) catch |err| {
            if (options.ignore_unknown) continue;
            return switch (err) {
                error.InvalidEncoding => error.InvalidValue,
                error.NoSpaceLeft => error.UnknownField,
            };
        };
        const leaf = Values.find(name) orelse {
            if (options.ignore_unknown) continue;
            return error.UnknownField;
        };
        try values.add(leaf, .{ .text = pair[@min(name_len + 1, pair.len)..] });
    }
    var storage: Storage = .{ .buffer = buffer };
    return values.finish(&storage);
}

/// Writes the query for `value` into `out`, without a question mark.
pub fn formatQuery(comptime T: type, value: T, out: []u8) FormatQueryError![]const u8 {
    var writer: Writer = .fixed(out[0..@min(out.len, MAX_QUERY_BYTES)]);
    var sink: QuerySink = .{ .writer = &writer };
    fields.write(T, value, .query, &sink) catch |err| return switch (err) {
        error.WriteFailed => if (out.len > MAX_QUERY_BYTES) error.QueryTooLong else error.NoSpaceLeft,
        else => |other| other,
    };
    return writer.buffered();
}

const QuerySink = struct {
    writer: *Writer,
    count: usize = 0,

    pub fn put(self: *QuerySink, comptime name: []const u8, comptime Value: type, value: Value) fields.WriteError!void {
        if (self.count > 0) try self.writer.writeByte('&');
        self.count += 1;
        try percent.encode(name, self.writer);
        try self.writer.writeByte('=');
        var encoder: percent.Encoder = .{ .out = self.writer };
        try fields.writeText(Value, value, &encoder.interface);
    }
};

/// A file in a form.
pub const File = fields.File;
/// One part of a form, for code that reads a body piece by piece.
pub const Part = multipart.Part;
/// The parts of a form that is in memory, without a type for the whole form.
pub const Parts = multipart.Parts;
pub const boundaryOf = multipart.boundaryOf;

pub const FormError = ValuesError || multipart.Error;

pub const FormatFormError = UnwritableError || error{InvalidBoundary};

/// Decodes a `multipart/form-data` body, given its `Content-Type`. Text and the
/// data of a `File` are parts of `body`; slices and JSON values are stored in
/// `buffer`. A file input that was left empty counts as absent.
pub fn parseForm(comptime T: type, content_type: []const u8, body: []const u8, buffer: []u8) FormError!T {
    const Values = fields.Values(T, .form);
    var values: Values = .{};
    var parts: Parts = try .init(body, try boundaryOf(content_type));
    while (try parts.next()) |part| {
        const leaf = Values.find(part.name) orelse return error.UnknownField;
        if (part.filename) |filename| if (filename.len == 0 and part.data.len == 0) continue;
        try values.add(leaf, .{
            .text = part.data,
            .filename = part.filename orelse "",
            .content_type = part.content_type,
        });
    }
    var storage: Storage = .{ .buffer = buffer };
    return values.finish(&storage);
}

/// Writes a `multipart/form-data` body into `out`. The `Content-Type` is
/// `multipart/form-data; boundary=` and then the boundary, in quotes if it has
/// other characters than letters, digits, and hyphens. Choose it at random.
pub fn formatForm(comptime T: type, value: T, boundary: []const u8, out: []u8) FormatFormError![]const u8 {
    if (!multipart.isBoundary(boundary)) return error.InvalidBoundary;
    var writer: Writer = .fixed(out);
    var sink: FormSink = .{ .writer = &writer, .boundary = boundary };
    sink.writeAll(T, value) catch |err| return switch (err) {
        error.WriteFailed => error.NoSpaceLeft,
        else => |other| other,
    };
    return writer.buffered();
}

const FormSink = struct {
    writer: *Writer,
    boundary: []const u8,
    count: usize = 0,

    fn writeAll(self: *FormSink, comptime T: type, value: T) fields.WriteError!void {
        try fields.write(T, value, .form, self);
        try self.writer.print("--{s}--\r\n", .{self.boundary});
    }

    pub fn put(self: *FormSink, comptime name: []const u8, comptime Value: type, value: Value) fields.WriteError!void {
        const writer = self.writer;
        self.count += 1;
        try writer.print("--{s}\r\nContent-Disposition: form-data; name=\"{s}\"", .{ self.boundary, name });
        if (Value == File) {
            for (value.filename) |byte| {
                if (byte == '"' or byte == '\\' or std.ascii.isControl(byte)) return error.NotRepresentable;
            }
            for (value.content_type) |byte| if (std.ascii.isControl(byte)) return error.NotRepresentable;
            if (std.mem.trim(u8, value.content_type, " ").len != value.content_type.len) return error.NotRepresentable;
            // This is how a browser sends a file input that was left empty.
            if (value.filename.len == 0 and value.data.len == 0) return error.NotRepresentable;
            if (value.filename.len + value.content_type.len + name.len > MAX_PART_HEADER_BYTES - 256) return error.NotRepresentable;
            try writer.print("; filename=\"{s}\"", .{value.filename});
            if (value.content_type.len > 0) try writer.print("\r\nContent-Type: {s}", .{value.content_type});
        }
        try writer.writeAll("\r\n\r\n");
        const start = writer.end;
        if (Value == File) try writer.writeAll(value.data) else try fields.writeText(Value, value, writer);
        try writer.writeAll("\r\n");
        // Includes the line end before the data, which some readers count as
        // part of a delimiter.
        var rest: []const u8 = writer.buffered()[start - 2 ..];
        while (std.mem.cut(u8, rest, "\r\n--")) |found| : (rest = found[1]) {
            if (std.mem.startsWith(u8, found[1], self.boundary)) return error.NotRepresentable;
        }
    }
};

pub fn Route(comptime definition: Definition) type {
    const parsed_segments = parseTemplate(definition);
    if (definition.Form != void and definition.Request != void) {
        @compileError("a route has either a Request or a Form: " ++ definition.path);
    }

    return struct {
        pub const method = definition.method;
        pub const path = definition.path;
        pub const Params = definition.Params;
        pub const Request = definition.Request;
        pub const Query = definition.Query;
        pub const Form = definition.Form;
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
                    const text = percent.decode(parts[i], &decoded, .literal) catch |err| return switch (err) {
                        error.InvalidEncoding => error.InvalidParam,
                        error.NoSpaceLeft => error.ParamTooLong,
                    };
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
                        .@"enum" => try percent.encode(@tagName(value), writer),
                        else => {
                            if (value.len == 0 or isDotSegment(value)) return error.InvalidParam;
                            if (value.len > MAX_PARAM_BYTES) return error.ParamTooLong;
                            try percent.encode(value, writer);
                        },
                    }
                } else {
                    try writer.writeAll(segment.text);
                }
            }
        }

        /// Decodes the query of a request target. A target without one has no
        /// values, which is an error when `Query` has a required field.
        pub fn parseQuery(target: []const u8, buffer: []u8) QueryError!Query {
            return @This().parseQueryWith(target, buffer, .{});
        }

        /// Like `parseQuery`, but accepts what `options` allows.
        pub fn parseQueryWith(target: []const u8, buffer: []u8, options: QueryOptions) QueryError!Query {
            const start = std.mem.findScalar(u8, target, '?') orelse return http.parseQueryWith(Query, "", buffer, options);
            return http.parseQueryWith(Query, target[start + 1 ..], buffer, options);
        }

        /// Writes the path and the query, if it is not empty.
        pub fn formatTarget(params: Params, query: Query, out: []u8) (FormatError || FormatQueryError)![]const u8 {
            const path_len = (try formatPath(params, out)).len;
            const written = try formatQuery(Query, query, out[@min(path_len + 1, out.len)..]);
            if (written.len == 0) return out[0..path_len];
            out[path_len] = '?';
            return out[0 .. path_len + 1 + written.len];
        }

        pub fn encodeForm(value: Form, boundary: []const u8, out: []u8) FormatFormError![]const u8 {
            return formatForm(Form, value, boundary, out);
        }

        pub fn decodeForm(content_type: []const u8, body: []const u8, buffer: []u8) FormError!Form {
            return parseForm(Form, content_type, body, buffer);
        }

        pub fn encodeRequest(value: Request, out: []u8) json.StringifyError![]const u8 {
            return encodeBody(Request, value, out);
        }

        pub fn decodeRequest(body: []const u8, buffer: []u8) DecodeError!Request {
            return decodeBody(Request, body, buffer);
        }

        pub fn encodeResponse(value: Response, out: []u8) json.StringifyError![]const u8 {
            return encodeBody(Response, value, out);
        }

        pub fn decodeResponse(body: []const u8, buffer: []u8) DecodeError!Response {
            return decodeBody(Response, body, buffer);
        }
    };
}

fn encodeBody(comptime Body: type, value: Body, out: []u8) json.StringifyError![]const u8 {
    if (Body == void) return out[0..0];
    return json.stringify(Body, value, out);
}

fn decodeBody(comptime Body: type, body: []const u8, buffer: []u8) DecodeError!Body {
    if (Body == void) return if (body.len == 0) {} else error.UnexpectedBody;
    return json.parse(Body, body, buffer);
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
                if (!percent.isUnreserved(byte)) @compileError("route path has an unsupported character: " ++ path);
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

test "http: methods" {
    for (std.enums.values(Method)) |method| {
        try testing.expectEqual(method, Method.fromString(method.name()).?);
    }
    try testing.expectEqualStrings("PATCH", Method.PATCH.name());
    for ([_][]const u8{ "", "get", "GET ", "TRACE", "CONNECT", "BREW" }) |text| {
        try testing.expectEqual(null, Method.fromString(text));
    }
}

const Order = enum { newest, @"most liked" };
const Search = struct {
    q: []const u8,
    page: u32 = 1,
    order: ?Order = null,
    tag: []const []const u8 = &.{},
    exact: bool = false,
    near: ?struct { lat: f64, lon: f64, radius: u16 = 5 } = null,
    filter: struct { min: ?i16 = null, ids: []const u8 = "", days: []const u5 = &.{} } = .{},
    range: []const struct { from: u8, to: u8 } = &.{},
};

test "http: queries survive a round trip" {
    const search: Search = .{
        .q = "a&b=c d+%\u{e9}",
        .page = 2,
        .order = .@"most liked",
        .tag = &.{ "x", "", "y z" },
        .exact = true,
        .near = .{ .lat = -0.5, .lon = 1e10 },
        .filter = .{ .min = -3, .days = &.{ 1, 31 } },
        .range = &.{.{ .from = 1, .to = 2 }},
    };
    const expected = "q=a%26b%3Dc%20d%2B%25%C3%A9&page=2&order=most%20liked&tag=x&tag=&tag=y%20z&exact=true" ++
        "&near.lat=-5e-1&near.lon=1e10&near.radius=5&filter.min=-3&filter.ids=&filter.days=1&filter.days=31" ++
        "&range=%7B%22from%22%3A1%2C%22to%22%3A2%7D";
    var out: [MAX_QUERY_BYTES + 1]u8 = undefined;
    const query = try formatQuery(Search, search, &out);
    try testing.expectEqualStrings(expected, query);
    var buffer: [256]u8 = undefined;
    try testing.expectEqualDeep(search, try parseQuery(Search, query, &buffer));
    for (0..expected.len) |size| {
        var short: [expected.len]u8 = undefined;
        try testing.expectError(error.NoSpaceLeft, formatQuery(Search, search, short[0..size]));
    }
    const long: [MAX_QUERY_BYTES]u8 = @splat('a');
    try testing.expectError(error.QueryTooLong, formatQuery(Search, .{ .q = &long }, &out));
    try testing.expectError(error.QueryTooLong, parseQuery(Search, "q" ++ long, &buffer));
}

test "http: parseQuery takes forms, defaults, and bad input" {
    var buffer: [64]u8 = undefined;
    const minimal = try parseQuery(Search, "&&q=a+b%2B&", &buffer);
    try testing.expectEqualDeep(Search{ .q = "a b+" }, minimal);
    try testing.expectEqualStrings("", (try parseQuery(Search, "%71", &buffer)).q);

    const many_bytes: [buffer.len + 1]u8 = @splat(0x61);
    const many_tags: [MAX_VALUES][5]u8 = @splat("&tag=".*);
    const Case = struct { query: []const u8, expected: QueryError };
    for ([_]Case{
        .{ .query = "", .expected = error.MissingField },
        .{ .query = "q=a&q=b", .expected = error.DuplicateField },
        .{ .query = "q=a&%71=b", .expected = error.DuplicateField },
        .{ .query = "q=a&other=1", .expected = error.UnknownField },
        .{ .query = "q=a&=1", .expected = error.UnknownField },
        .{ .query = "q=a&Q=1", .expected = error.UnknownField },
        .{ .query = "q=a&near=1", .expected = error.UnknownField },
        .{ .query = "q=%", .expected = error.InvalidValue },
        .{ .query = "q=%4", .expected = error.InvalidValue },
        .{ .query = "q=%zz", .expected = error.InvalidValue },
        .{ .query = "%zz=a", .expected = error.InvalidValue },
        .{ .query = "q=a&page=", .expected = error.InvalidValue },
        .{ .query = "q=a&page", .expected = error.InvalidValue },
        .{ .query = "q=a&page=1_0", .expected = error.InvalidValue },
        .{ .query = "q=a&page=4294967296", .expected = error.Overflow },
        .{ .query = "q=a&page=%", .expected = error.InvalidValue },
        .{ .query = "q=a&exact", .expected = error.InvalidValue },
        .{ .query = "q=a&order=oldest", .expected = error.InvalidValue },
        .{ .query = "q=a&near.lat=1", .expected = error.MissingField },
        .{ .query = "q=a&near.lat=inf&near.lon=1", .expected = error.InvalidValue },
        .{ .query = "q=a&range={}", .expected = error.InvalidValue },
        .{ .query = "q=" ++ many_bytes, .expected = error.NoSpaceLeft },
        .{ .query = "q=a" ++ comptime std.mem.asBytes(&many_tags), .expected = error.TooManyValues },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.query});
        try testing.expectError(case.expected, parseQuery(Search, case.query, &buffer));
    }
    const long_name: [fields.MAX_NAME_BYTES + 1]u8 = @splat('n');
    try testing.expectError(error.UnknownField, parseQuery(Search, &long_name, &buffer));
}

const Kind = enum { photo, video };
const Filter = struct {
    q: []const u8 = "none",
    kind: ?Kind = null,
    page: ?u32 = null,
    name: ?[]const u8 = null,
};

test "http: queries are strict by default" {
    var buffer: [64]u8 = undefined;
    const Case = struct { query: []const u8, expected: QueryError };
    for ([_]Case{
        .{ .query = "kind=photo&utm_source=mail", .expected = error.UnknownField },
        .{ .query = "utm_source", .expected = error.UnknownField },
        .{ .query = "%zz=a", .expected = error.InvalidValue },
        .{ .query = "kind=", .expected = error.InvalidValue },
        .{ .query = "kind=&page=2", .expected = error.InvalidValue },
        .{ .query = "page=", .expected = error.InvalidValue },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.query});
        try testing.expectError(case.expected, parseQuery(Filter, case.query, &buffer));
        try testing.expectError(case.expected, parseQueryWith(Filter, case.query, &buffer, .{}));
    }
    const empty: Filter = .{ .q = "", .name = "" };
    try testing.expectEqualDeep(empty, try parseQuery(Filter, "q=&name=", &buffer));
    try testing.expectEqualDeep(empty, try parseQueryWith(Filter, "q=&name=", &buffer, .{}));
}

test "http: ignore_unknown skips other names and checks the known ones" {
    const options: QueryOptions = .{ .ignore_unknown = true };
    var buffer: [64]u8 = undefined;
    const long_name: [fields.MAX_NAME_BYTES + 1]u8 = @splat('n');
    for ([_][]const u8{
        "kind=photo&page=2",
        "utm_source=mail&kind=photo&utm_source=web&page=2&utm_medium",
        "%6bind=photo&page=2&Kind=video&kind.x=1",
        "kind=photo&page=2&=1&other=%zz&%zz=a&%",
        "kind=photo&page=2&" ++ long_name ++ "=1",
    }) |query| {
        errdefer std.debug.print("{s}\n", .{query});
        try testing.expectEqualDeep(Filter{ .kind = .photo, .page = 2 }, try parseQueryWith(Filter, query, &buffer, options));
    }
    try testing.expectEqualDeep(Filter{}, try parseQueryWith(Filter, "a=1&b=2", &.{}, options));

    // Skipped values take no room.
    const many: [MAX_VALUES + 1][3]u8 = @splat("&x=".*);
    const crowded = "page=2" ++ comptime std.mem.asBytes(&many);
    try testing.expectEqualDeep(Filter{ .page = 2 }, try parseQueryWith(Filter, crowded, &.{}, options));

    const long: [MAX_QUERY_BYTES + 1]u8 = @splat('a');
    const Case = struct { query: []const u8, expected: QueryError };
    for ([_]Case{
        .{ .query = "a=1&kind=other", .expected = error.InvalidValue },
        .{ .query = "a=1&kind=", .expected = error.InvalidValue },
        .{ .query = "a=1&q=%zz", .expected = error.InvalidValue },
        .{ .query = "a=1&page=4294967296", .expected = error.Overflow },
        .{ .query = "page=1&a=1&page=2", .expected = error.DuplicateField },
        .{ .query = &long, .expected = error.QueryTooLong },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.query});
        try testing.expectError(case.expected, parseQueryWith(Filter, case.query, &buffer, options));
    }
    try testing.expectError(error.MissingField, parseQueryWith(Search, "a=1", &buffer, options));
}

test "http: empty_is_null reads empty values of optional fields as null" {
    const options: QueryOptions = .{ .empty_is_null = true };
    var buffer: [64]u8 = undefined;
    const Case = struct { query: []const u8, expected: Filter };
    for ([_]Case{
        .{ .query = "kind=", .expected = .{} },
        .{ .query = "kind", .expected = .{} },
        .{ .query = "kind=&page=2", .expected = .{ .page = 2 } },
        .{ .query = "page=&kind=video", .expected = .{ .kind = .video } },
        .{ .query = "kind=&page=&name=", .expected = .{} },
        .{ .query = "name=a&kind=", .expected = .{ .name = "a" } },
        // A string that is not optional is empty, and not its default.
        .{ .query = "q=", .expected = .{ .q = "" } },
        .{ .query = "q=&name=", .expected = .{ .q = "" } },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.query});
        try testing.expectEqualDeep(case.expected, try parseQueryWith(Filter, case.query, &buffer, options));
    }
    for ([_]struct { []const u8, QueryError }{
        .{ "kind=&other=", error.UnknownField },
        .{ "kind=&kind=", error.DuplicateField },
        .{ "kind=&kind=photo", error.DuplicateField },
        .{ "kind=+", error.InvalidValue },
        .{ "page=x", error.InvalidValue },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectError(case[1], parseQueryWith(Filter, case[0], &buffer, options));
    }
}

test "http: empty_is_null goes by the type of the field" {
    const options: QueryOptions = .{ .empty_is_null = true };
    const Mixed = struct {
        port: ?u16 = 80,
        page: u32 = 1,
        exact: bool = false,
        tag: []const []const u8 = &.{},
        days: ?[]const u5 = null,
        point: ?struct { x: i8 = 0, y: ?i8 = 3 } = null,
        json: ?[2]u8 = null,
    };
    var buffer: [64]u8 = undefined;
    const Case = struct { query: []const u8, expected: Mixed };
    for ([_]Case{
        .{ .query = "", .expected = .{} },
        .{ .query = "port=", .expected = .{ .port = null } },
        .{ .query = "tag=", .expected = .{ .tag = &.{""} } },
        .{ .query = "days=&json=", .expected = .{} },
        .{ .query = "days=1&days=2", .expected = .{ .days = &.{ 1, 2 } } },
        .{ .query = "point.y=", .expected = .{ .point = .{ .y = null } } },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.query});
        try testing.expectEqualDeep(case.expected, try parseQueryWith(Mixed, case.query, &buffer, options));
    }
    for ([_][]const u8{ "page=", "exact=", "point.x=", "days=&days=1", "days=1&days=" }) |query| {
        errdefer std.debug.print("{s}\n", .{query});
        try testing.expectError(error.InvalidValue, parseQueryWith(Mixed, query, &buffer, options));
    }
}

test "http: a route takes query options" {
    const Callback = Route(.{
        .method = .GET,
        .path = "/callback",
        .Query = struct { code: []const u8, kind: ?Kind = null },
    });
    var buffer: [64]u8 = undefined;
    const options: QueryOptions = .{ .ignore_unknown = true, .empty_is_null = true };
    const target = "/callback?code=a%20b&scope=x&kind=&iss=y";
    const query = try Callback.parseQueryWith(target, &buffer, options);
    try testing.expectEqualDeep(Callback.Query{ .code = "a b" }, query);
    try testing.expectError(error.UnknownField, Callback.parseQuery(target, &buffer));
    try testing.expectError(error.UnknownField, Callback.parseQueryWith(target, &buffer, .{ .empty_is_null = true }));
    try testing.expectError(error.InvalidValue, Callback.parseQueryWith(target, &buffer, .{ .ignore_unknown = true }));
    for ([_][]const u8{ "/callback", "/callback?", "/callback?scope=x" }) |bare| {
        try testing.expectError(error.MissingField, Callback.parseQueryWith(bare, &buffer, options));
    }
}

test "http: values that a query cannot express are errors" {
    const Odd = struct {
        port: ?u16 = 80,
        list: []const u8 = "",
        days: []const u16 = &.{1},
        maybe: ?[]const u16 = null,
        group: ?struct { a: ?u8 = null } = null,
    };
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("port=80&list=&days=1", try formatQuery(Odd, .{}, &out));
    try testing.expectError(error.NotRepresentable, formatQuery(Odd, .{ .port = null }, &out));
    try testing.expectError(error.NotRepresentable, formatQuery(Odd, .{ .days = &.{} }, &out));
    try testing.expectError(error.NotRepresentable, formatQuery(Odd, .{ .maybe = &.{} }, &out));
    try testing.expectError(error.NotRepresentable, formatQuery(Odd, .{ .group = .{} }, &out));
    const Ratio = struct { ratio: f32 };
    try testing.expectError(error.NonFiniteNumber, formatQuery(Ratio, .{ .ratio = std.math.nan(f32) }, &out));
}

test "http: a route binds its query" {
    const List = Route(.{
        .method = .GET,
        .path = "/users/:id/posts",
        .Params = struct { id: u8 },
        .Query = struct { tag: []const []const u8 = &.{}, page: ?u8 = null },
    });
    var out: [64]u8 = undefined;
    var buffer: [64]u8 = undefined;
    const target = try List.formatTarget(.{ .id = 7 }, .{ .tag = &.{ "a", "b" }, .page = 2 }, &out);
    try testing.expectEqualStrings("/users/7/posts?tag=a&tag=b&page=2", target);
    try testing.expectEqual(7, (try List.match(.GET, target, &.{})).?.id);
    const query = try List.parseQuery(target, &buffer);
    try testing.expectEqualDeep(List.Query{ .tag = &.{ "a", "b" }, .page = 2 }, query);
    const size = target.len;
    for (0..size) |short| {
        try testing.expectError(error.NoSpaceLeft, List.formatTarget(.{ .id = 7 }, .{ .tag = &.{ "a", "b" }, .page = 2 }, out[0..short]));
    }

    const plain = "/users/7/posts";
    try testing.expectEqualStrings(plain, try List.formatTarget(.{ .id = 7 }, .{}, out[0..plain.len]));
    for ([_][]const u8{ plain, plain ++ "?" }) |bare| {
        try testing.expectEqualDeep(List.Query{}, try List.parseQuery(bare, &.{}));
    }
    try testing.expectError(error.UnknownField, Health.parseQuery("/health?a=b", &.{}));
}

const Upload = Route(.{
    .method = .POST,
    .path = "/uploads",
    .Form = struct {
        meta: NewItem,
        count: u8 = 1,
        note: ?[]const u8 = null,
        bundle: File,
        shots: []const File = &.{},
        preview: ?File = null,
    },
    .Response = Item,
});

test "http: forms survive a round trip" {
    const form: Upload.Form = .{
        .meta = .{ .title = "a \"b\"", .count = 3 },
        .note = "line\r\n--other",
        .bundle = .{ .filename = "b.zip", .content_type = "application/zip", .data = "PK\x00\r\n--\xff" },
        .shots = &.{ .{ .filename = "1.jpg", .data = "" }, .{ .filename = "", .data = "2" } },
    };
    var out: [2048]u8 = undefined;
    const body = try Upload.encodeForm(form, "x-1", &out);
    try testing.expect(std.mem.startsWith(u8, body, "--x-1\r\nContent-Disposition: form-data; name=\"meta\"\r\n\r\n" ++
        "{\"title\":\"a \\\"b\\\"\",\"count\":3}\r\n--x-1\r\nContent-Disposition: form-data; name=\"count\"\r\n\r\n1\r\n"));
    try testing.expect(std.mem.endsWith(u8, body, "\r\n--x-1--\r\n"));
    var buffer: [256]u8 = undefined;
    const content_type = "multipart/form-data; boundary=x-1";
    try testing.expectEqualDeep(form, try Upload.decodeForm(content_type, body, &buffer));

    for (0..body.len - 2) |size| {
        try testing.expectError(error.InvalidForm, Upload.decodeForm(content_type, body[0..size], &buffer));
    }
    var short: [2048]u8 = undefined;
    for (0..body.len) |size| {
        try testing.expectError(error.NoSpaceLeft, Upload.encodeForm(form, "x-1", short[0..size]));
    }
    try testing.expectError(error.InvalidForm, Upload.decodeForm("multipart/form-data; boundary=x-2", body, &buffer));
    try testing.expectError(error.InvalidForm, Upload.decodeForm("application/json", body, &buffer));
    try testing.expectError(error.NoSpaceLeft, Upload.decodeForm(content_type, body, buffer[0..4]));
}

test "http: parseForm checks the parts against the type" {
    const Small = struct { name: []const u8, tag: []const []const u8 = &.{}, count: ?u8 = null, file: ?File = null };
    const Case = struct { parts: []const [2][]const u8, expected: FormError };
    var buffer: [64]u8 = undefined;
    var body: [512]u8 = undefined;
    for ([_]Case{
        .{ .parts = &.{}, .expected = error.MissingField },
        .{ .parts = &.{ .{ "name\"", "a" }, .{ "name\"", "b" } }, .expected = error.DuplicateField },
        .{ .parts = &.{ .{ "name\"", "a" }, .{ "nope\"", "b" } }, .expected = error.UnknownField },
        .{ .parts = &.{ .{ "name\"", "a" }, .{ "count\"", "b" } }, .expected = error.InvalidValue },
        .{ .parts = &.{ .{ "name\"", "a" }, .{ "count\"", "256" } }, .expected = error.Overflow },
        .{ .parts = &.{ .{ "name\"", "a" }, .{ "count\"; name=\"x\"", "1" } }, .expected = error.InvalidForm },
    }) |case| {
        var writer: Writer = .fixed(&body);
        for (case.parts) |part| {
            try writer.print("--x\r\nContent-Disposition: form-data; name=\"{s}\r\n\r\n{s}\r\n", .{ part[0], part[1] });
        }
        try writer.writeAll("--x--");
        try testing.expectError(case.expected, parseForm(Small, "multipart/form-data; boundary=x", writer.buffered(), &buffer));
    }

    // A browser sends a part for a file input that was left empty.
    const unchosen = "--x\r\nContent-Disposition: form-data; name=\"name\"\r\n\r\na\r\n--x\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"\"\r\nContent-Type: application/octet-stream\r\n\r\n\r\n--x--\r\n";
    const small = try parseForm(Small, "multipart/form-data; boundary=x", unchosen, &.{});
    try testing.expectEqualDeep(Small{ .name = "a" }, small);
}

test "http: forms that would be misread are not written" {
    const Small = struct { name: []const u8 = "", file: ?File = null };
    var out: [256]u8 = undefined;
    for ([_][]const u8{ "", "a\"b", "a b ", "\u{e9}" }) |boundary| {
        try testing.expectError(error.InvalidBoundary, formatForm(Small, .{}, boundary, &out));
    }
    for ([_]Small{
        .{ .name = "\r\n--x" },
        .{ .name = "a\r\n--xy" },
        .{ .name = "--x" },
        .{ .file = .{ .filename = "a\"b", .data = "" } },
        .{ .file = .{ .filename = "a\r\nX: y", .data = "" } },
        .{ .file = .{ .filename = "a\\", .data = "" } },
        .{ .file = .{ .filename = "a", .content_type = "b\r\nX: y", .data = "" } },
        .{ .file = .{ .filename = "", .data = "" } },
    }) |value| try testing.expectError(error.NotRepresentable, formatForm(Small, value, "x", &out));
}

test "http: mutated queries and forms never crash, and accepted ones round trip" {
    const Fuzzed = struct {
        q: []const u8,
        n: ?i32 = null,
        tag: []const []const u8 = &.{},
        ratio: f32 = 1,
        points: []const struct { x: i8 } = &.{},
    };
    const query = "q=a%20b&n=-12&tag=x&tag=y&ratio=1.5&points=%7B%22x%22%3A1%7D";
    const content_type = "multipart/form-data; boundary=b";
    var body_buffer: [1024]u8 = undefined;
    const body = try formatForm(Fuzzed, .{ .q = "a\r\n-", .n = 3, .tag = &.{ "x", "y" }, .points = &.{.{ .x = 1 }} }, "b", &body_buffer);
    const alphabet = "&=%+-.\r\n\"; :{}b0aq\xff";

    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    var accepted: [2]usize = .{ 0, 0 };
    for (0..20_000) |i| {
        const is_form = i % 2 == 1;
        const source = if (is_form) body else query;
        var input: [1024]u8 = undefined;
        @memcpy(input[0..source.len], source);
        for (0..r.intRangeAtMost(usize, 0, 3)) |_| {
            input[r.uintLessThan(usize, source.len)] = alphabet[r.uintLessThan(usize, alphabet.len)];
        }
        const text = input[0..source.len];
        var buffer: [256]u8 = undefined;
        var again: [256]u8 = undefined;
        var out: [1024]u8 = undefined;
        if (is_form) {
            const value = parseForm(Fuzzed, content_type, text, &buffer) catch continue;
            const encoded = try formatForm(Fuzzed, value, "b", &out);
            try testing.expectEqualDeep(value, try parseForm(Fuzzed, content_type, encoded, &again));
        } else {
            const value = parseQuery(Fuzzed, text, &buffer) catch continue;
            const encoded = try formatQuery(Fuzzed, value, &out);
            try testing.expectEqualDeep(value, try parseQuery(Fuzzed, encoded, &again));
        }
        accepted[@intFromBool(is_form)] += 1;
    }
    try testing.expect(accepted[0] > 100 and accepted[1] > 100);
}
