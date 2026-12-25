//! Comptime MCP tool definitions derived from typed operation unions.
//!
//! A tool takes one struct. Its operations are a `union(enum)` with one field
//! per operation, whose payload is `void` or a struct of arguments, so a call
//! looks like `{"ops":[{"rename":{"from":"a","to":"b"}}]}`. That is also the
//! form `punch.json` and `std.json` read and write for such a union.
//!
//! In `.full` mode the schema spells out the arguments of every operation. In
//! `.compact` mode it lists only the names, with `propertyNames`, and the caller
//! serves `describe` on demand for the arguments of one operation. Decoding is
//! the same in both modes, so the shorter schema does not accept less strictly.
//!
//! A struct or union may declare `pub const descriptions = .{ .field = "..." }`,
//! or take them from its doc comments, see `docs.zig`.
//! Supported types: `bool`, integers, floats, exhaustive enums, `[]const u8` as
//! a string, slices, arrays, nested structs, unions, and optionals of these. As
//! in `std.json`, only a field with a default may be left out, and an optional
//! accepts `null`. `punch.json` takes all that a schema allows, and also lets an
//! optional without a default be left out.
//!
//! Everything is a string constant at run time. Types are expanded from an
//! explicit stack, so nesting needs no recursion.

const std = @import("std");
const docs = @import("docs.zig");

pub const MAX_TOOLS = 64;
/// Operations in one union, and fields in one struct.
pub const MAX_MEMBERS = 256;
/// Pending parts while one schema is expanded, which bounds nesting.
pub const MAX_PENDING = 4096;
/// Parts of one schema. Exceeding it, as a recursive type does, is a compile
/// error.
pub const MAX_PARTS = 64 * 1024;

pub const Mode = enum { full, compact };

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// A struct with named fields.
    Input: type,
};

/// The `result` object of a `tools/list` response.
pub fn toolList(comptime tools: []const Tool, comptime mode: Mode) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        if (tools.len > MAX_TOOLS) @compileError("more than MAX_TOOLS tools");
        var out: Parts = .{};
        out.add("{\"tools\":[");
        for (tools, 0..) |tool, i| {
            for (tools[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.name, tool.name)) @compileError("duplicate tool: " ++ tool.name);
            }
            requireToolName(tool.name);
            if (@typeInfo(tool.Input) != .@"struct") @compileError("tool input must be a struct: " ++ @typeName(tool.Input));
            out.add((if (i == 0) "" else ",") ++ "{\"name\":" ++ quote(tool.name) ++
                ",\"description\":" ++ quote(tool.description) ++ ",\"inputSchema\":");
            expand(&out, tool.Input, mode);
            out.add("}");
        }
        out.add("]}");
        return out.join();
    }
}

/// The JSON schema of one type.
pub fn schema(comptime T: type, comptime mode: Mode) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        var out: Parts = .{};
        expand(&out, T, mode);
        return out.join();
    }
}

/// The full definition of the operation `name` of the union `Op`, or null when
/// there is none. This is the detail that the compact mode leaves out.
pub fn describe(comptime Op: type, name: []const u8) ?[]const u8 {
    inline for (comptime unionInfo(Op).field_names) |field_name| {
        if (std.mem.eql(u8, name, field_name)) return comptime describeField(Op, field_name);
    }
    return null;
}

fn describeField(comptime Op: type, comptime name: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        var out: Parts = .{};
        out.add("{\"name\":" ++ quote(name));
        if (docs.descriptionOf(Op, name)) |text| out.add(",\"description\":" ++ quote(text));
        out.add(",\"schema\":");
        expand(&out, @FieldType(Op, name), .full);
        out.add("}");
        return out.join();
    }
}

const Parts = struct {
    items: [MAX_PARTS][]const u8 = undefined,
    len: usize = 0,

    fn add(comptime parts: *Parts, comptime text: []const u8) void {
        if (parts.len == MAX_PARTS) @compileError("schema exceeds MAX_PARTS; is a type recursive?");
        parts.items[parts.len] = text;
        parts.len += 1;
    }

    fn join(comptime parts: *const Parts) []const u8 {
        var size: usize = 0;
        for (parts.items[0..parts.len]) |part| size += part.len;
        var buffer: [size]u8 = undefined;
        var end: usize = 0;
        for (parts.items[0..parts.len]) |part| {
            @memcpy(buffer[end..][0..part.len], part);
            end += part.len;
        }
        const final = buffer;
        return &final;
    }
};

const Pending = union(enum) {
    text: []const u8,
    value: struct { T: type, description: ?[]const u8 = null },
};

/// Pushed in reverse, so parts are written in reading order.
const Stack = struct {
    items: [MAX_PENDING]Pending = undefined,
    len: usize = 0,

    fn push(comptime stack: *Stack, comptime item: Pending) void {
        if (stack.len == MAX_PENDING) @compileError("schema exceeds MAX_PENDING; is a type recursive?");
        stack.items[stack.len] = item;
        stack.len += 1;
    }
};

fn expand(comptime out: *Parts, comptime Root: type, comptime mode: Mode) void {
    var stack: Stack = .{};
    stack.push(.{ .value = .{ .T = Root } });
    while (stack.len > 0) {
        stack.len -= 1;
        const item = switch (stack.items[stack.len]) {
            .text => |text| {
                out.add(text);
                continue;
            },
            .value => |value| value,
        };
        const T = Payload(item.T);
        const is_nullable = T != item.T;
        const note = if (item.description) |text| ",\"description\":" ++ quote(text) else "";
        switch (@typeInfo(T)) {
            .bool => out.add(typeName("boolean", is_nullable) ++ note ++ "}"),
            .int => |int| out.add(typeName("integer", is_nullable) ++ bounds(T, int.bits) ++ note ++ "}"),
            .float => out.add(typeName("number", is_nullable) ++ note ++ "}"),
            .@"enum" => |info| {
                if (info.mode != .exhaustive) @compileError("enum must be exhaustive: " ++ @typeName(T));
                const names = nameList(info.field_names);
                const nullable = names[0 .. names.len - 1] ++ (if (names.len > 2) "," else "") ++ "null]";
                out.add("{\"enum\":" ++ (if (is_nullable) nullable else names) ++ note ++ "}");
            },
            .void => out.add(typeName("object", is_nullable) ++ ",\"additionalProperties\":false" ++ note ++ "}"),
            .array => |array| {
                out.add(std.fmt.comptimePrint("{s},\"minItems\":{d},\"maxItems\":{d}{s},\"items\":", .{ typeName("array", is_nullable), array.len, array.len, note }));
                stack.push(.{ .text = "}" });
                stack.push(.{ .value = .{ .T = array.child } });
            },
            .pointer => |pointer| {
                if (pointer.size != .slice) @compileError("unsupported MCP type: " ++ @typeName(T));
                if (T == []const u8) {
                    out.add(typeName("string", is_nullable) ++ note ++ "}");
                    continue;
                }
                out.add(typeName("array", is_nullable) ++ note ++ ",\"items\":");
                stack.push(.{ .text = "}" });
                stack.push(.{ .value = .{ .T = pointer.child } });
            },
            .@"struct" => |info| {
                if (info.is_tuple) @compileError("tuples are not supported: " ++ @typeName(T));
                docs.checkDescriptions(T, info.field_names);
                var required: []const [:0]const u8 = &.{};
                for (info.field_names, info.field_attrs) |name, attrs| {
                    if (attrs.@"comptime") @compileError("comptime fields are not supported: " ++ name);
                    if (attrs.default_value_ptr == null) required = required ++ .{name};
                }
                out.add(typeName("object", is_nullable) ++ note);
                stack.push(.{ .text = (if (required.len == 0) "" else ",\"required\":" ++ nameList(required)) ++ ",\"additionalProperties\":false}" });
                pushProperties(&stack, T, info.field_names, info.field_types);
            },
            .@"union" => {
                const info = unionInfo(T);
                docs.checkDescriptions(T, info.field_names);
                out.add(typeName("object", is_nullable) ++ ",\"minProperties\":1,\"maxProperties\":1" ++ note);
                switch (mode) {
                    .compact => out.add(",\"propertyNames\":{\"enum\":" ++ nameList(info.field_names) ++ "}}"),
                    .full => {
                        stack.push(.{ .text = ",\"additionalProperties\":false}" });
                        pushProperties(&stack, T, info.field_names, info.field_types);
                    },
                }
            },
            else => @compileError("unsupported MCP type: " ++ @typeName(T)),
        }
    }
}

fn pushProperties(
    comptime stack: *Stack,
    comptime T: type,
    comptime names: []const [:0]const u8,
    comptime types: []const type,
) void {
    if (names.len > MAX_MEMBERS) @compileError("more than MAX_MEMBERS members: " ++ @typeName(T));
    if (names.len == 0) return;
    stack.push(.{ .text = "}" });
    var i = names.len;
    while (i > 0) {
        i -= 1;
        stack.push(.{ .value = .{ .T = types[i], .description = docs.descriptionOf(T, names[i]) } });
        stack.push(.{ .text = (if (i == 0) ",\"properties\":{" else ",") ++ quote(names[i]) ++ ":" });
    }
}

fn unionInfo(comptime Op: type) std.lang.Type.Union {
    const info = switch (@typeInfo(Op)) {
        .@"union" => |info| info,
        else => @compileError("operations must be a tagged union: " ++ @typeName(Op)),
    };
    if (info.tag_type == null) @compileError("operations must be a tagged union: " ++ @typeName(Op));
    return info;
}

fn Payload(comptime T: type) type {
    var Child = T;
    while (@typeInfo(Child) == .optional) Child = @typeInfo(Child).optional.child;
    return Child;
}

/// The start of a schema. The other keywords apply only to values of their own
/// type, so they do not constrain `null`.
fn typeName(comptime name: []const u8, comptime is_nullable: bool) []const u8 {
    return "{\"type\":" ++ if (is_nullable) "[\"" ++ name ++ "\",\"null\"]" else "\"" ++ name ++ "\"";
}

/// Integers past the exact range of a double get no bound, which a JSON reader
/// could not represent.
fn bounds(comptime T: type, comptime bits: u16) []const u8 {
    if (bits > 53) return if (std.math.minInt(T) == 0) ",\"minimum\":0" else "";
    return std.fmt.comptimePrint(",\"minimum\":{d},\"maximum\":{d}", .{ std.math.minInt(T), std.math.maxInt(T) });
}

fn nameList(comptime names: []const [:0]const u8) []const u8 {
    var text: []const u8 = "[";
    for (names, 0..) |name, i| text = text ++ (if (i == 0) "" else ",") ++ quote(name);
    return text ++ "]";
}

fn requireToolName(comptime name: []const u8) void {
    if (name.len == 0 or name.len > 128) @compileError("tool name must have 1 to 128 characters: " ++ name);
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => @compileError("tool name has an unsupported character: " ++ name),
    };
}

fn quote(comptime text: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) @compileError("text is not UTF-8");
    var out: []const u8 = "\"";
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        const escaped = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            0...9, 11...31 => std.fmt.comptimePrint("\\u{x:0>4}", .{byte}),
            else => continue,
        };
        out = out ++ text[start..i] ++ escaped;
        start = i + 1;
    }
    return out ++ text[start..] ++ "\"";
}

const testing = std.testing;
const json = @import("json.zig");

/// Two tools of a code workspace server: one tries operations on a scratch
/// copy, the other commits them.
const workspace = struct {
    const Position = struct { line: u32, column: u32 = 1 };
    const Range = struct { start: Position, end: Position };
    const Severity = enum { @"error", warning, note };
    const Optimize = enum { debug, safe, fast, small };
    const Symbol = struct {
        path: []const u8,
        name: []const u8,
        pub const descriptions = .{ .path = "File relative to the workspace root", .name = "Qualified symbol name" };
    };
    const Page = struct { path: []const u8, offset: u32 = 0, limit: u16 = 200 };

    const Try = union(enum) {
        read_file: Page,
        list_directory: struct { path: []const u8, recursive: bool = false, max_entries: u16 = 500 },
        search_text: struct { pattern: []const u8, glob: ?[]const u8 = null, regex: bool = false, max_results: u16 = 100 },
        search_symbol: struct { query: []const u8, kinds: []const enum { function, type, constant, field, @"test" } = &.{}, max_results: u16 = 50 },
        find_definition: struct { path: []const u8, position: Position },
        find_references: struct { path: []const u8, position: Position, include_tests: bool = true },
        document_symbols: struct { path: []const u8 },
        call_hierarchy: struct { symbol: Symbol, direction: enum { callers, callees }, depth: u8 = 2 },
        type_of: struct { path: []const u8, position: Position },
        import_graph: struct { root: []const u8, depth: u8 = 4 },
        diagnostics: struct { paths: []const []const u8 = &.{}, minimum: Severity = .warning },
        explain_error: struct { id: []const u8 },
        check: struct { step: []const u8 = "check", target: ?[]const u8 = null },
        build: struct { step: []const u8 = "install", optimize: Optimize = .debug, target: ?[]const u8 = null, timeout_ms: u32 = 120_000 },
        run_tests: struct { filter: ?[]const u8 = null, seed: ?u32 = null, timeout_ms: u32 = 60_000 },
        run_one_test: struct { name: []const u8, seed: ?u32 = null, timeout_ms: u32 = 60_000 },
        affected_tests: struct { since: []const u8 = "HEAD" },
        mutate_lines: struct { path: []const u8, first: u32, last: u32, max_mutants: u16 = 64 },
        benchmark: struct { name: []const u8, iterations: u32 = 1000, baseline: ?[]const u8 = null },
        coverage: struct { paths: []const []const u8 = &.{}, minimum_percent: f32 = 0 },
        preview_edit: struct { path: []const u8, range: Range, text: []const u8 },
        preview_patch: struct { diff: []const u8, strip: u8 = 1 },
        preview_rename: struct { symbol: Symbol, to: []const u8 },
        preview_format: struct { paths: []const []const u8 },
        preview_extract: struct { path: []const u8, range: Range, name: []const u8 },
        preview_inline: struct { symbol: Symbol },
        diff_status: void,
        diff_file: struct { path: []const u8, against: []const u8 = "HEAD", context_lines: u8 = 3 },
        file_history: struct { path: []const u8, limit: u16 = 20 },
        show_commit: struct { revision: []const u8, stat_only: bool = false },
        audit_dependencies: struct { policy: ?[]const u8 = null },
        static_check: struct { paths: []const []const u8 = &.{}, exempt: []const []const u8 = &.{} },

        pub const descriptions = .{
            .read_file = "Read a page of lines from a file",
            .list_directory = "List files and directories",
            .search_text = "Search file contents",
            .search_symbol = "Find declarations by name",
            .find_definition = "Find what the name at a position refers to",
            .find_references = "Find uses of the name at a position",
            .document_symbols = "Outline the declarations of a file",
            .call_hierarchy = "List callers or callees of a function",
            .type_of = "Resolve the type of an expression",
            .import_graph = "Show which files a root reaches",
            .diagnostics = "List current compiler diagnostics",
            .explain_error = "Show the full notes behind a diagnostic",
            .check = "Type-check without emitting binaries",
            .build = "Run a build step in the sandbox",
            .run_tests = "Run tests that match a filter",
            .run_one_test = "Run a single test and return its failure record",
            .affected_tests = "List test targets affected by changes",
            .mutate_lines = "Report mutants of these lines that tests miss",
            .benchmark = "Measure a benchmark and compare it with a baseline",
            .coverage = "Report line coverage",
            .preview_edit = "Show the result of replacing a range",
            .preview_patch = "Check whether a unified diff applies",
            .preview_rename = "Show every edit a rename would make",
            .preview_format = "Show formatting changes",
            .preview_extract = "Show extracting a range into a function",
            .preview_inline = "Show inlining a function into its callers",
            .diff_status = "Summarize uncommitted changes",
            .diff_file = "Diff one file against a revision",
            .file_history = "List commits that touched a file",
            .show_commit = "Show one commit",
            .audit_dependencies = "Check dependency sources against the policy",
            .static_check = "Run static analysis rules",
        };
    };

    const Apply = union(enum) {
        write_file: struct { path: []const u8, text: []const u8, overwrite: bool = false },
        edit_range: struct { path: []const u8, range: Range, text: []const u8, expected_hash: ?[]const u8 = null },
        replace_text: struct { path: []const u8, old: []const u8, new: []const u8, all: bool = false },
        apply_patch: struct { diff: []const u8, strip: u8 = 1 },
        rename_symbol: struct { symbol: Symbol, to: []const u8 },
        extract_function: struct { path: []const u8, range: Range, name: []const u8 },
        inline_function: struct { symbol: Symbol },
        format: struct { paths: []const []const u8 },
        move_file: struct { from: []const u8, to: []const u8, update_imports: bool = true },
        copy_file: struct { from: []const u8, to: []const u8 },
        delete_file: struct { path: []const u8, expected_hash: ?[]const u8 = null },
        create_directory: struct { path: []const u8 },
        add_dependency: struct { url: []const u8, name: ?[]const u8 = null, lazy: bool = false },
        remove_dependency: struct { name: []const u8 },
        update_dependency: struct { name: []const u8, revision: ?[]const u8 = null },
        stage: struct { paths: []const []const u8 },
        unstage: struct { paths: []const []const u8 },
        commit: struct { message: []const u8, amend: bool = false },
        create_branch: struct { name: []const u8, from: []const u8 = "HEAD" },
        switch_branch: struct { name: []const u8 },
        restore: struct { paths: []const []const u8, revision: []const u8 = "HEAD" },
        save_checkpoint: struct { label: []const u8 },
        restore_checkpoint: struct { label: []const u8 },
        update_golden: struct { @"test": []const u8, reason: []const u8 },

        pub const descriptions = .{
            .write_file = "Create or replace a file",
            .edit_range = "Replace a range of a file",
            .replace_text = "Replace exact text in a file",
            .apply_patch = "Apply a unified diff",
            .rename_symbol = "Rename a declaration and its uses",
            .extract_function = "Move a range into a new function",
            .inline_function = "Inline a function into its callers",
            .format = "Format files",
            .move_file = "Move a file and update its imports",
            .copy_file = "Copy a file",
            .delete_file = "Delete a file",
            .create_directory = "Create a directory and its parents",
            .add_dependency = "Fetch and pin a dependency",
            .remove_dependency = "Remove a dependency",
            .update_dependency = "Move a dependency to another revision",
            .stage = "Stage changes",
            .unstage = "Unstage changes",
            .commit = "Commit staged changes",
            .create_branch = "Create a branch",
            .switch_branch = "Switch to a branch",
            .restore = "Discard changes to files",
            .save_checkpoint = "Save the workspace state",
            .restore_checkpoint = "Return to a saved state",
            .update_golden = "Accept new output of a golden test",
        };
    };

    fn Input(comptime Op: type) type {
        return struct {
            ops: []const Op = &.{},
            describe: ?[]const u8 = null,
            pub const descriptions = .{
                .ops = "Operations to run in order, each as {name: arguments}",
                .describe = "Return the argument schema of this operation instead",
            };
        };
    }

    const tools = [_]Tool{
        .{ .name = "workspace_try", .description = "Inspect the workspace and try changes on a scratch copy", .Input = Input(Try) },
        .{ .name = "workspace_apply", .description = "Change the workspace", .Input = Input(Apply) },
    };
};

test "compact tool list of 32 and 24 operations is under half of the full one" {
    const full = comptime toolList(&workspace.tools, .full);
    const compact = comptime toolList(&workspace.tools, .compact);
    errdefer std.debug.print("full {d} bytes, compact {d} bytes\n", .{ full.len, compact.len });
    try testing.expect(compact.len * 2 <= full.len);
    try testing.expect(compact.len <= 4 * 1024);

    for ([_][]const u8{ full, compact }, [_]Mode{ .full, .compact }) |text, mode| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
        defer parsed.deinit();
        const tools = parsed.value.object.get("tools").?.array.items;
        try testing.expectEqual(2, tools.len);
        inline for (.{ workspace.Try, workspace.Apply }, .{ 32, 24 }, 0..) |Op, count, i| {
            const names = @typeInfo(Op).@"union".field_names;
            try testing.expectEqual(count, names.len);
            const input = tools[i].object.get("inputSchema").?.object;
            const op = input.get("properties").?.object.get("ops").?.object.get("items").?.object;
            switch (mode) {
                .full => {
                    const properties = op.get("properties").?.object;
                    try testing.expectEqual(names.len, properties.count());
                    for (names) |name| try testing.expect(properties.contains(name));
                },
                .compact => {
                    const listed = op.get("propertyNames").?.object.get("enum").?.array.items;
                    try testing.expectEqual(names.len, listed.len);
                    for (names, listed) |name, item| try testing.expectEqualStrings(name, item.string);
                },
            }
        }
    }
}

test "describe returns what the compact mode leaves out" {
    const full = comptime schema(workspace.Try, .full);
    inline for (comptime @typeInfo(workspace.Try).@"union".field_names) |name| {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, describe(workspace.Try, name).?, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(name, parsed.value.object.get("name").?.string);
        try testing.expectEqualStrings(@field(workspace.Try.descriptions, name), parsed.value.object.get("description").?.string);
    }
    // The detail is the same text as in the full list, apart from the note.
    const rename = comptime schema(@FieldType(workspace.Try, "preview_rename"), .full);
    try testing.expect(std.mem.find(u8, describe(workspace.Try, "preview_rename").?, rename) != null);
    try testing.expect(std.mem.find(u8, full, rename["{\"type\":\"object\"".len..]) != null);
    try testing.expectEqual(null, describe(workspace.Try, "write_file"));
}

test "calls in the described form decode into the operation union" {
    const call =
        \\{"ops":[{"diff_status":{}},{"preview_rename":{"symbol":{"path":"a.zig","name":"f"},"to":"g"}}]}
    ;
    const parsed = try std.json.parseFromSlice(workspace.Input(workspace.Try), testing.allocator, call, .{});
    defer parsed.deinit();
    try testing.expectEqual(2, parsed.value.ops.len);
    try testing.expectEqualStrings("g", parsed.value.ops[1].preview_rename.to);
}

test "schemas of each supported type" {
    const Sample = struct {
        flag: bool,
        small: i8,
        wide: u64,
        signed: i64 = 0,
        ratio: ?f64,
        mode: enum { a, b },
        text: []const u8,
        pair: [2]u8,
        nested: struct {},
        choice: union(enum) { none, some: struct { n: bool } },
        pub const descriptions = .{ .text = "a \"b\" \\ \n" };
    };
    const common =
        \\{"type":"object","properties":{"flag":{"type":"boolean"},"small":{"type":"integer","minimum":-128,"maximum":127},
    ++
        \\"wide":{"type":"integer","minimum":0},"signed":{"type":"integer"},"ratio":{"type":["number","null"]},"mode":{"enum":["a","b"]},
    ++
        \\"text":{"type":"string","description":"a \"b\" \\ \n"},
    ++
        \\"pair":{"type":"array","minItems":2,"maxItems":2,"items":{"type":"integer","minimum":0,"maximum":255}},
    ++
        \\"nested":{"type":"object","additionalProperties":false},"choice":{"type":"object","minProperties":1,"maxProperties":1,
    ;
    const tail =
        \\"required":["flag","small","wide","ratio","mode","text","pair","nested","choice"],"additionalProperties":false}
    ;
    try testing.expectEqualStrings(common ++
        \\"properties":{"none":{"type":"object","additionalProperties":false},
    ++
        \\"some":{"type":"object","properties":{"n":{"type":"boolean"}},"required":["n"],"additionalProperties":false}},"additionalProperties":false}},
    ++ tail, comptime schema(Sample, .full));
    try testing.expectEqualStrings(common ++
        \\"propertyNames":{"enum":["none","some"]}}},
    ++ tail, comptime schema(Sample, .compact));
}

/// Whether a flat object satisfies `required`, `additionalProperties`, and the
/// property types of its schema. Enough to compare schemas with the decoder.
fn accepts(object_schema: std.json.Value, value: std.json.Value) bool {
    const wanted = object_schema.object;
    if (wanted.get("required")) |required| for (required.array.items) |name| {
        if (!value.object.contains(name.string)) return false;
    };
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        const property = wanted.get("properties").?.object.get(field.key_ptr.*) orelse return false;
        const items = if (field.value_ptr.* == .array) field.value_ptr.array.items else &.{};
        if (!allows(property, field.value_ptr.*)) return false;
        for (items) |item| if (!allows(property.object.get("items").?, item)) return false;
    }
    return true;
}

fn allows(property: std.json.Value, value: std.json.Value) bool {
    if (property.object.get("enum")) |options| {
        for (options.array.items) |option| switch (option) {
            .null => if (value == .null) return true,
            else => if (value == .string and std.mem.eql(u8, option.string, value.string)) return true,
        };
        return false;
    }
    const name = switch (value) {
        .null => "null",
        .bool => "boolean",
        .integer => "integer",
        .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
    return switch (property.object.get("type").?) {
        .string => |only| std.mem.eql(u8, only, name),
        .array => |types| for (types.items) |item| {
            if (std.mem.eql(u8, item.string, name)) break true;
        } else false,
        else => false,
    };
}

test "the schema requires and accepts what std.json does for optional fields" {
    const Case = struct { type, []const u8, bool };
    const Bare = struct { value: ?u32 };
    const Defaulted = struct { value: ?u32 = null };
    const Plain = struct { value: u32 = 1 };
    const Items = struct { value: []const ?u32 };
    const Fixed = struct { value: [2]?bool };
    const Choice = struct { value: ?enum { a, b } };
    const Text = struct { value: ?[]const u8 };
    const Twice = struct { value: ??u32 };
    const Nested = struct { value: ?struct { n: ?u8 = null } };
    inline for ([_]Case{
        .{ Bare, "{}", false },
        .{ Bare, "{\"value\":null}", true },
        .{ Bare, "{\"value\":3}", true },
        .{ Bare, "{\"value\":true}", false },
        .{ Defaulted, "{}", true },
        .{ Defaulted, "{\"value\":null}", true },
        .{ Plain, "{}", true },
        .{ Plain, "{\"value\":null}", false },
        .{ Items, "{\"value\":[1,null]}", true },
        .{ Items, "{\"value\":null}", false },
        .{ Fixed, "{\"value\":[null,true]}", true },
        .{ Choice, "{\"value\":null}", true },
        .{ Choice, "{\"value\":\"b\"}", true },
        .{ Choice, "{\"value\":\"c\"}", false },
        .{ Choice, "{}", false },
        .{ Text, "{\"value\":null}", true },
        .{ Text, "{\"value\":\"x\"}", true },
        .{ Twice, "{\"value\":null}", true },
        .{ Twice, "{}", false },
        .{ Nested, "{\"value\":null}", true },
        .{ Nested, "{\"value\":{}}", true },
    }) |case| {
        const T, const text, const valid = case;
        errdefer std.debug.print("{s} with {s}\n", .{ comptime schema(T, .full), text });
        const decoded = std.json.parseFromSlice(T, testing.allocator, text, .{});
        if (decoded) |value| value.deinit() else |_| {}
        try testing.expectEqual(valid, if (decoded) |_| true else |_| false);
        // `punch.json` rejects nested optionals at compile time.
        if (T != Twice) {
            var buffer: [64]u8 = undefined;
            if (json.parse(T, text, &buffer)) |_| {} else |_| try testing.expect(!valid);
        }
        for ([_][]const u8{ comptime schema(T, .full), comptime schema(T, .compact) }) |described| {
            const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, described, .{});
            defer parsed.deinit();
            const value = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
            defer value.deinit();
            try testing.expectEqual(valid, accepts(parsed.value, value.value));
        }
    }
    try testing.expectEqualStrings(
        \\{"type":"object","properties":{"value":{"type":["integer","null"],"minimum":0,"maximum":4294967295}},"required":["value"],"additionalProperties":false}
    , comptime schema(Bare, .full));
    try testing.expectEqualStrings(
        \\{"type":"object","properties":{"value":{"enum":["a","b",null]}},"required":["value"],"additionalProperties":false}
    , comptime schema(Choice, .full));
}

const DocumentedInput = struct {
    /// Changes, in order
    ops: []const Edit,
    limits: ?struct { sizes: []const u16 } = null,

    const Edit = union(enum) {
        /// Rename a file
        rename: struct { from: []const u8, to: []const u8 },
        undo,

        pub const descriptions = docs.docs(@embedFile("mcp.zig"), "DocumentedInput.Edit");
    };
};

test "descriptions come from doc comments, and punch.json decodes a call" {
    try testing.expectEqualStrings(
        \\{"type":"object","properties":{"ops":{"type":"array","items":{"type":"object","minProperties":1,"maxProperties":1,
    ++
        \\"properties":{"rename":{"type":"object","description":"Rename a file","properties":{"from":{"type":"string"},"to":{"type":"string"}},
    ++
        \\"required":["from","to"],"additionalProperties":false},"undo":{"type":"object","additionalProperties":false}},"additionalProperties":false}},
    ++
        \\"limits":{"type":["object","null"],"properties":{"sizes":{"type":"array","items":{"type":"integer","minimum":0,"maximum":65535}}},
    ++
        \\"required":["sizes"],"additionalProperties":false}},"required":["ops"],"additionalProperties":false}
    , comptime schema(DocumentedInput, .full));
    var buffer: [256]u8 = undefined;
    const input = try json.parse(DocumentedInput,
        \\{"ops":[{"rename":{"from":"a","to":"b"}},{"undo":{}}],"limits":{"sizes":[1,2]}}
    , &buffer);
    try testing.expectEqualStrings("b", input.ops[0].rename.to);
    try testing.expect(input.ops[1] == .undo);
    try testing.expectEqual(2, input.limits.?.sizes[1]);
}
