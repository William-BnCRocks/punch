//! The syntax of `multipart/form-data` bodies (RFC 7578).
//!
//! Anything ambiguous is an error, so that two readers of one body cannot take
//! it for different forms.

const std = @import("std");
const mem = std.mem;

pub const MAX_BOUNDARY_BYTES = 70;
/// Bytes in the headers of one part.
pub const MAX_PART_HEADER_BYTES = 8 * 1024;

pub const Error = error{InvalidForm};

/// The boundary in a `Content-Type` header.
pub fn boundaryOf(content_type: []const u8) Error![]const u8 {
    const media, const rest = mem.cutScalar(u8, content_type, ';') orelse return error.InvalidForm;
    if (!std.ascii.eqlIgnoreCase(mem.trim(u8, media, " \t"), "multipart/form-data")) return error.InvalidForm;
    var boundary: ?[]const u8 = null;
    var parameters: Parameters = .{ .rest = rest };
    while (try parameters.next()) |parameter| {
        if (!std.ascii.eqlIgnoreCase(parameter.name, "boundary")) continue;
        if (boundary != null) return error.InvalidForm;
        boundary = parameter.value;
    }
    const found = boundary orelse return error.InvalidForm;
    return if (isBoundary(found)) found else error.InvalidForm;
}

pub fn isBoundary(text: []const u8) bool {
    if (text.len == 0 or text.len > MAX_BOUNDARY_BYTES or text[text.len - 1] == ' ') return false;
    for (text) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '\'', '(', ')', '+', '_', ',', '-', '.', '/', ':', '=', '?', ' ' => {},
        else => return false,
    };
    return true;
}

pub const Part = struct {
    name: []const u8,
    /// As the sender wrote it, without removing escapes. Null when the part is
    /// not a file, and empty when no file was chosen.
    filename: ?[]const u8 = null,
    /// Empty when the sender gave none.
    content_type: []const u8 = "",
    /// Empty when only the headers were parsed.
    data: []const u8 = "",

    /// Parses the header lines of one part, without the blank line after them.
    /// This is enough to read a large body piece by piece.
    pub fn parseHeaders(headers: []const u8) Error!Part {
        if (headers.len > MAX_PART_HEADER_BYTES) return error.InvalidForm;
        var name: ?[]const u8 = null;
        var filename: ?[]const u8 = null;
        var content_type: ?[]const u8 = null;
        var lines = mem.splitSequence(u8, headers, "\r\n");
        while (lines.next()) |line| {
            for (line) |byte| if (std.ascii.isControl(byte) and byte != '\t') return error.InvalidForm;
            const header, const raw = mem.cutScalar(u8, line, ':') orelse return error.InvalidForm;
            if (header.len == 0 or mem.findAny(u8, header, " \t") != null) return error.InvalidForm;
            const value = mem.trim(u8, raw, " \t");
            if (std.ascii.eqlIgnoreCase(header, "Content-Type")) {
                if (content_type != null) return error.InvalidForm;
                content_type = value;
            } else if (std.ascii.eqlIgnoreCase(header, "Content-Transfer-Encoding")) {
                // The data would have to be decoded.
                for ([_][]const u8{ "7bit", "8bit", "binary" }) |plain| {
                    if (std.ascii.eqlIgnoreCase(value, plain)) break;
                } else return error.InvalidForm;
            } else if (std.ascii.eqlIgnoreCase(header, "Content-Disposition")) {
                if (name != null) return error.InvalidForm;
                const kind, const rest = mem.cutScalar(u8, value, ';') orelse return error.InvalidForm;
                if (!std.ascii.eqlIgnoreCase(mem.trim(u8, kind, " \t"), "form-data")) return error.InvalidForm;
                var parameters: Parameters = .{ .rest = rest };
                while (try parameters.next()) |parameter| {
                    const target = if (std.ascii.eqlIgnoreCase(parameter.name, "name"))
                        &name
                    else if (std.ascii.eqlIgnoreCase(parameter.name, "filename"))
                        &filename
                    else
                        continue;
                    if (target.* != null) return error.InvalidForm;
                    target.* = parameter.value;
                }
                if (name == null) return error.InvalidForm;
            }
        }
        return .{
            .name = name orelse return error.InvalidForm,
            .filename = filename,
            .content_type = content_type orelse "",
        };
    }
};

/// Goes through the parts of a body that is in memory.
pub const Parts = struct {
    rest: []const u8,
    delimiter: [4 + MAX_BOUNDARY_BYTES]u8,
    delimiter_len: usize,

    pub fn init(body: []const u8, boundary: []const u8) Error!Parts {
        if (!isBoundary(boundary)) return error.InvalidForm;
        var parts: Parts = .{ .rest = body, .delimiter = undefined, .delimiter_len = 4 + boundary.len };
        parts.delimiter[0..4].* = "\r\n--".*;
        @memcpy(parts.delimiter[4..][0..boundary.len], boundary);
        const delimiter = parts.delimiter[0..parts.delimiter_len];
        // Text before the first delimiter is allowed and means nothing.
        parts.rest = mem.cutPrefix(u8, body, delimiter[2..]) orelse
            (mem.cut(u8, body, delimiter) orelse return error.InvalidForm)[1];
        return parts;
    }

    pub fn next(self: *Parts) Error!?Part {
        if (mem.cutPrefix(u8, self.rest, "--")) |after| {
            const tail = mem.trimStart(u8, after, " \t");
            return if (tail.len == 0 or mem.startsWith(u8, tail, "\r\n")) null else error.InvalidForm;
        }
        const line = mem.trimStart(u8, self.rest, " \t");
        const part_text = mem.cutPrefix(u8, line, "\r\n") orelse return error.InvalidForm;
        const headers_end = mem.find(
            u8,
            part_text[0..@min(part_text.len, MAX_PART_HEADER_BYTES + 4)],
            "\r\n\r\n",
        ) orelse return error.InvalidForm;
        var part = try Part.parseHeaders(part_text[0..headers_end]);
        const delimiter = self.delimiter[0..self.delimiter_len];
        part.data, self.rest = mem.cut(u8, part_text[headers_end + 4 ..], delimiter) orelse return error.InvalidForm;
        return part;
    }
};

/// Parameters of a header value, `a=b; c="d"`.
const Parameters = struct {
    rest: []const u8,

    fn next(self: *Parameters) Error!?struct { name: []const u8, value: []const u8 } {
        const text = mem.trimStart(u8, self.rest, " \t");
        if (text.len == 0) return null;
        const name, const after = mem.cutScalar(u8, text, '=') orelse return error.InvalidForm;
        if (name.len == 0 or mem.findAny(u8, name, " \t;\"") != null) return error.InvalidForm;
        if (after.len == 0 or after[0] != '"') {
            const end = mem.findScalar(u8, after, ';') orelse after.len;
            const value = mem.trimEnd(u8, after[0..end], " \t");
            if (value.len == 0 or mem.findAny(u8, value, " \t\"") != null) return error.InvalidForm;
            self.rest = after[@min(end + 1, after.len)..];
            return .{ .name = name, .value = value };
        }
        var end: usize = 1;
        while (true) : (end += 1) {
            if (end == after.len) return error.InvalidForm;
            if (after[end] == '"') break;
            // Browsers leave a backslash in a name alone, so only a quote can
            // be escaped.
            if (after[end] == '\\' and end + 1 < after.len and after[end + 1] == '"') end += 1;
        }
        const tail = mem.trimStart(u8, after[end + 1 ..], " \t");
        if (tail.len > 0 and tail[0] != ';') return error.InvalidForm;
        self.rest = tail[@min(1, tail.len)..];
        return .{ .name = name, .value = after[1..end] };
    }
};

const testing = std.testing;

test "multipart: boundaries" {
    const longest: [MAX_BOUNDARY_BYTES]u8 = @splat('b');
    const valid = [_][2][]const u8{
        .{ "multipart/form-data; boundary=abc", "abc" },
        .{ "Multipart/Form-Data ;charset=utf-8; BOUNDARY=\"a b:c\" ;", "a b:c" },
        .{ "multipart/form-data;boundary=------formBoundaryX", "------formBoundaryX" },
        .{ "multipart/form-data; boundary=" ++ longest, &longest },
    };
    for (valid) |case| try testing.expectEqualStrings(case[1], try boundaryOf(case[0]));
    const invalid = [_][]const u8{
        "",
        "multipart/form-data",
        "multipart/form-data;",
        "multipart/mixed; boundary=a",
        "application/json; boundary=a",
        "multipart/form-data; boundary=",
        "multipart/form-data; boundary=\"\"",
        "multipart/form-data; boundary=\"a",
        "multipart/form-data; boundary=\"a \"",
        "multipart/form-data; boundary=\"a\"b",
        "multipart/form-data; boundary=a b",
        "multipart/form-data; boundary=a; boundary=b",
        "multipart/form-data; boundary=a\r\nX: y",
        "multipart/form-data; boundary=" ++ longest ++ "b",
    };
    for (invalid) |text| try testing.expectError(error.InvalidForm, boundaryOf(text));
}

test "multipart: part headers" {
    const part = try Part.parseHeaders("content-disposition: form-data; filename=\"a\\\"b;c.zip\"; name=file\r\n" ++
        "X-Other: 1\r\nContent-Type:application/zip \r\nContent-Transfer-Encoding: binary");
    try testing.expectEqualStrings("file", part.name);
    try testing.expectEqualStrings("a\\\"b;c.zip", part.filename.?);
    try testing.expectEqualStrings("application/zip", part.content_type);
    try testing.expectEqual(null, (try Part.parseHeaders("Content-Disposition: form-data; name=\"\"")).filename);

    const disposition = "Content-Disposition: form-data; name=\"a\"";
    for ([_][]const u8{
        "",
        "Content-Type: text/plain",
        "Content-Disposition: form-data",
        "Content-Disposition: form-data; filename=\"a\"",
        "Content-Disposition: attachment; name=\"a\"",
        "Content-Disposition : form-data; name=\"a\"",
        "Content-Disposition: form-data; name=\"a",
        "Content-Disposition: form-data; name",
        disposition ++ "; name=\"b\"",
        disposition ++ "\r\n" ++ disposition,
        disposition ++ "\r\n",
        disposition ++ "\r\n folded",
        disposition ++ "\nX: y",
        disposition ++ "\r\nnothing",
        disposition ++ "\r\nContent-Transfer-Encoding: base64",
        disposition ++ "\r\nContent-Type: a\r\nContent-Type: b",
    }) |headers| try testing.expectError(error.InvalidForm, Part.parseHeaders(headers));
}

test "multipart: delimiters" {
    const head = "Content-Disposition: form-data; name=\"a\"\r\n\r\n";
    // Data may hold anything that is not the delimiter itself.
    const data = "\r\n--\r\n--X\r\n-x\n--x --x\r\n\r";
    var parts: Parts = try .init("before\r\n--x \t\r\n" ++ head ++ data ++ "\r\n--x\r\n" ++ head ++ "\r\n--x--  \r\nafter", "x");
    try testing.expectEqualStrings(data, (try parts.next()).?.data);
    try testing.expectEqualStrings("", (try parts.next()).?.data);
    try testing.expectEqual(null, try parts.next());
    try testing.expectEqual(null, try parts.next());

    var none: Parts = try .init("--x--", "x");
    try testing.expectEqual(null, try none.next());

    for ([_][]const u8{ "", "--", "x--x\r\n", "\n--x--" }) |body| {
        try testing.expectError(error.InvalidForm, Parts.init(body, "x"));
    }
    for ([_][]const u8{
        "--x",
        "--x-",
        "--x--y",
        "--xy\r\n" ++ head ++ "\r\n--x--",
        "--x\n" ++ head ++ "\r\n--x--",
        "--x\r\n" ++ head,
        "--x\r\n" ++ head ++ "data--x--",
        "--x\r\n\r\n\r\n--x--",
    }) |body| {
        var bad: Parts = try .init(body, "x");
        try testing.expectError(error.InvalidForm, bad.next());
    }
    const long: [MAX_PART_HEADER_BYTES]u8 = @splat('h');
    var big: Parts = try .init("--x\r\n" ++ long ++ ":\r\n" ++ head ++ "\r\n--x--", "x");
    try testing.expectError(error.InvalidForm, big.next());
}
