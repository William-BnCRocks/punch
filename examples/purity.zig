//! References every public declaration without an operating system. Run it
//! with `zig build audit`, which compiles it for `x86_64-freestanding-none`.

const std = @import("std");
const punch = @import("punch");

test "every public declaration compiles without an operating system" {
    const builtin = @import("builtin");
    comptime std.debug.assert(builtin.os.tag == .freestanding and builtin.abi == .none);

    std.testing.refAllDecls(punch);
    std.testing.refAllDecls(punch.cli);
    std.testing.refAllDecls(punch.http);
    std.testing.refAllDecls(punch.http.Method);
    std.testing.refAllDecls(punch.http.Part);
    std.testing.refAllDecls(punch.json);
    std.testing.refAllDecls(punch.mcp);
}

// `refAllDecls` does not instantiate generic functions. This file does.
test "the generic functions compile without an operating system" {
    std.testing.refAllDecls(@import("freestanding.zig"));
}
