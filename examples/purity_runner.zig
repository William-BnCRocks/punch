//! Test runner for `purity.zig`. The runner of the standard library needs an
//! operating system. This one keeps the tests referenced so that they compile.

const builtin = @import("builtin");

export fn runPurityTests() usize {
    var failed: usize = 0;
    for (builtin.test_functions) |case| case.func() catch {
        failed += 1;
    };
    return failed;
}
