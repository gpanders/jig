//! Queries of a long session's history through `jig.history` in a hook.

const std = @import("std");

const Core = @import("../src/core/core.zig").Core;
const extension = @import("../src/lua/extension.zig");
const Journal = @import("../src/session/Journal.zig");
const registry = @import("../src/tools/registry.zig");
const harness = @import("harness.zig");
const Harness = harness.Harness;
const Result = harness.Result;
const session = @import("session.zig");

const fixture_dir = "zig-out/bench-history";
const session_bytes = 32 << 20;
const compact_every_turns = 400;

pub fn compactedTail(h: *Harness) !Result {
    return run(h, compact_every_turns, "jig.history({ kind = 'assistant', from = -1 })");
}

pub fn compactedFromId(h: *Harness) !Result {
    return run(h, compact_every_turns, "jig.history({ kind = 'assistant', from = id })");
}

pub fn compactedTool(h: *Harness) !Result {
    return run(h, compact_every_turns, "jig.history({ tool = 'edit', from = -1 })");
}

pub fn uncompactedTail(h: *Harness) !Result {
    return run(h, null, "jig.history({ kind = 'assistant', from = -1 })");
}

pub fn uncompactedFromId(h: *Harness) !Result {
    return run(h, null, "jig.history({ kind = 'assistant', from = id })");
}

const Context = struct {
    reg: registry.Registry,
    agent_id: []const u8,
};

/// Measures a hook that runs `query`. The first call sets `id` to the id of
/// the last assistant entry.
fn run(h: *Harness, compact_every: ?u32, comptime query: []const u8) !Result {
    const gpa = h.allocator();
    const cwd: std.Io.Dir = .cwd();
    const dir = try cwd.createDirPathOpen(h.io, fixture_dir, .{});
    defer {
        dir.close(h.io);
        cwd.deleteTree(h.io, fixture_dir) catch {};
    }
    try session.write(h.setup, h.io, dir, session_bytes, .{ .compact_every_turns = compact_every });

    var setup: std.heap.ArenaAllocator = .init(h.setup);
    defer setup.deinit();
    var builder: registry.Registry.Builder = try .init(setup.allocator());
    const host = try extension.Host.create(h.setup, h.io, &builder, .{});
    defer host.destroy();
    try host.loadSource(
        \\local id
        \\jig.on("turn_start", function(ctx)
        \\  id = id or jig.history({ kind = "assistant", from = -1 })[1].id
        \\  assert(#
    ++ query ++
        \\ == 1)
        \\end)
    , "bench.lua");
    try host.freezeRegistration();
    const reg = builder.registry();

    const core = try openCore(gpa, h.io, dir, &reg);
    defer core.deinit();
    host.core = .from(core);

    var ctx: Context = .{ .reg = reg, .agent_id = core.id };
    try runHook(&ctx);
    if (host.notices.items.len > 0) return error.HookFailed;
    return h.measure(&ctx, runHook);
}

fn openCore(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, reg: *const registry.Registry) !*Core {
    const journal = try gpa.create(Journal);
    const loaded = journal.open(gpa, io, dir, session.id, null) catch |err| {
        gpa.destroy(journal);
        return err;
    };
    var rest = loaded;
    rest.history = .empty;
    defer rest.deinit(gpa);
    return Core.init(gpa, io, .{
        .environ = .empty,
        .providers = &.{},
        .base_prompt = "",
        .registry = reg,
        .models = &.{},
        .model = null,
        .cwd = "/work",
        .session_id = session.id,
        .journal = journal,
        .history = loaded.history,
        .posts = loaded.posts,
    });
}

fn runHook(ctx: *Context) !void {
    ctx.reg.turnStart(.{ .session = ctx.agent_id, .agent_id = ctx.agent_id }, null, null);
}
