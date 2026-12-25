//! Command line flags, JSON, HTTP routes, and MCP tool schemas, derived at
//! compile time from plain Zig types.
//!
//! Nothing here allocates or does I/O. Every limit is a public `MAX_*`
//! constant, and results are written only to storage supplied by the caller.

pub const cli = @import("cli.zig");
pub const http = @import("http.zig");
pub const json = @import("json.zig");
pub const mcp = @import("mcp.zig");

test {
    _ = cli;
    _ = http;
    _ = json;
    _ = mcp;
}
