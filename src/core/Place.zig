//! The state of one working directory, which every agent in it shares.

const std = @import("std");

const Sandbox = @import("../sandbox/sandbox.zig").Sandbox;
const system_prompt = @import("../prompt/prompt.zig");
const tools = @import("../tools/tools.zig");
const Core = @import("core.zig").Core;

const Place = @This();

cwd: []const u8,
prompt: ?*const system_prompt.Source = null,
agents: ?*const tools.agent.Agents = null,
/// The sources read for the place, whose problems are in `problems`.
read: std.EnumSet(Core.Problem.Source) = .empty,
problems: []const Core.Problem = &.{},
/// The limits of the tools of the agents in the place. Null when there
/// are none.
sandbox: ?*const Sandbox = null,
/// How many sessions use the place. Guarded by `Core.places_lock`.
users: u32 = 0,
/// Set on reload so future lookups build a fresh place while existing users
/// keep this pointer valid until they leave.
stale: std.atomic.Value(bool) = .init(false),

pub fn isStale(self: *const Place) bool {
    return self.stale.load(.acquire);
}

pub fn markStale(self: *Place) void {
    self.stale.store(true, .release);
}

/// Makes and frees the places of directories. A place keeps its own copy
/// of the `cwd` that `build` gets.
pub const Builder = struct {
    ctx: *anyopaque,
    build: *const fn (ctx: *anyopaque, cwd: []const u8) anyerror!*Place,
    free: *const fn (ctx: *anyopaque, place: *Place) void,
};
