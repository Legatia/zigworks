//! What other programs in this repository take from harness (the module
//! "box" in build.zig). bastion ends an MCP server, and everything the
//! server started, with the code harness uses for its own.
pub const proc = @import("proc.zig");
