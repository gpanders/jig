//! The root of the WebAssembly modules in `wasm/`. The build selects one.

const std = @import("std");

const options = @import("wasm_options");

const agent = @import("wasm/agent.zig");
const journal = @import("wasm/journal.zig");
const markdown = @import("wasm/markdown.zig");
const mermaid = @import("wasm/mermaid.zig");
const outbox = @import("wasm/outbox.zig");
const tree = @import("wasm/tree.zig");

pub const panic = std.debug.no_panic;

comptime {
    switch (options.module) {
        .agent => _ = agent,
        .journal => _ = journal,
        .markdown => _ = markdown,
        .mermaid => _ = mermaid,
        .outbox => _ = outbox,
        .tree => _ = tree,
    }
}
