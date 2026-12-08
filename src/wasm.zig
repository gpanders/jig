//! The root of the WebAssembly modules in `wasm/`.

const std = @import("std");

const agent = @import("wasm/agent.zig");

pub const panic = std.debug.no_panic;

comptime {
    _ = agent;
}
