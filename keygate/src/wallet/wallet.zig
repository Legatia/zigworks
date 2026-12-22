//! keygate's wallet module: the Solana decoder, the checks a transaction
//! must pass before it is signed, the RPC and HTTP clients they use, and
//! `txcheck`, which runs them in order. keygate runs it before it signs;
//! yieldmcp imports this module (a path dependency on ../keygate) and runs
//! the same code before it asks keygate for a signature.
pub const solana = @import("solana.zig");
pub const verify = @import("verify.zig");
pub const rpc = @import("rpc.zig");
pub const http = @import("http.zig");
/// What the servers and clients here read HTTP through.
pub const httpguard = @import("httpguard.zig");
pub const jv = @import("jv.zig");
pub const sock = @import("sock.zig");
pub const txcheck = @import("txcheck.zig");
/// What `keygate wallet sign` reads and writes.
pub const signreq = @import("signreq.zig");
/// A stand-in Solana RPC and the transactions it understands, for tests.
pub const standin = @import("standin.zig");

test {
    _ = solana;
    _ = verify;
    _ = rpc;
    _ = http;
    _ = httpguard;
    _ = jv;
    _ = sock;
    _ = txcheck;
    _ = signreq;
    _ = standin;
}
