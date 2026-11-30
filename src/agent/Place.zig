//! The state of one working directory, which every agent in it shares.

const std = @import("std");

const models = @import("../models.zig");
const Sandbox = @import("../sandbox.zig").Sandbox;
const system_prompt = @import("../prompt.zig");
const tools = @import("../tools.zig");
const Core = @import("core.zig").Core;

const Place = @This();

cwd: []const u8,
prompt: ?*const system_prompt.Source = null,
agents: ?*const tools.agent.Agents = null,
/// The sources read for the place, whose problems are in `problems`.
read: std.EnumSet(Core.Problem.Source) = .empty,
problems: []const Core.Problem = &.{},
/// The default agent's model and level, for a session that has no
/// selection.
model: ?[]const u8 = null,
level: ?models.Level = null,
/// The limits of the tools of the agents in the place. Null when there
/// are none.
sandbox: ?*const Sandbox = null,
/// How many sessions use the place. Guarded by `Core.places_lock`.
users: u32 = 0,

/// Makes and frees the places of directories. A place keeps its own copy
/// of the `cwd` that `build` gets.
pub const Builder = struct {
    ctx: *anyopaque,
    build: *const fn (ctx: *anyopaque, cwd: []const u8) anyerror!*Place,
    free: *const fn (ctx: *anyopaque, place: *Place) void,
};
