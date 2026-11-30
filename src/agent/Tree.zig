//! One agent tree: a root session and the state its agents share.

const std = @import("std");

const Journal = @import("../Journal.zig");
const models = @import("../models.zig");
const protocol = @import("../protocol.zig");
const provider = @import("../provider.zig");
const tools = @import("../tools.zig");
const ui_status = @import("../ui/status.zig");
const Core = @import("core.zig").Core;
const Session = @import("Session.zig");

const Tree = @This();

core: *Core,
/// The root session.
root: Session,
/// The root agent's id, owned by `gpa`. A session file has this name
/// when the session is recorded.
id: []const u8,
/// Where the files of subagents go. Null when the session is not recorded.
session_dir: ?std.Io.Dir,
/// The directory opened on a session switch, which the tree closes.
own_session_dir: ?std.Io.Dir = null,
spill: ?tools.Context.Spill,
/// Spill paths owned by `gpa` after an in-process session switch.
own_spill: ?tools.Context.Spill = null,
/// The id that the next subagent gets, unless a file holds it.
next_agent: std.atomic.Value(u32) = .init(1),
/// Per-model usage for this session. Guarded by `usage_lock` along with `last`.
used: models.Used = .{},
/// The last request that reported usage. Null until one did.
last: ?Last = null,
usage_lock: std.Io.Mutex = .init,
/// The directories, with those below them, that the user let agents cd to
/// for this session. Guarded by the core's `status_lock`.
enterable: std.ArrayList([]const u8) = .empty,

pub fn deinit(self: *Tree) void {
    const gpa = self.core.gpa;
    self.root.deinit();
    self.releaseOwnSession();
    gpa.free(self.id);
    models.freeUsed(gpa, &self.used);
    if (self.last) |last| gpa.free(last.model);
    self.forgetEnterable();
    self.enterable.deinit(gpa);
    self.* = undefined;
}

/// Whether the user let agents cd to `cwd` for this session.
pub fn mayEnter(self: *Tree, cwd: []const u8) bool {
    self.core.status_lock.lockUncancelable(self.core.io);
    defer self.core.status_lock.unlock(self.core.io);
    for (self.enterable.items) |dir| if (within(cwd, dir)) return true;
    return false;
}

/// Lets agents cd to `cwd` and below it for this session.
pub fn allowEntering(self: *Tree, cwd: []const u8) std.mem.Allocator.Error!void {
    const gpa = self.core.gpa;
    const owned = try gpa.dupe(u8, cwd);
    errdefer gpa.free(owned);
    self.core.status_lock.lockUncancelable(self.core.io);
    defer self.core.status_lock.unlock(self.core.io);
    try self.enterable.append(gpa, owned);
}

/// The caller holds the core's `status_lock`, or no other task runs.
pub fn forgetEnterable(self: *Tree) void {
    for (self.enterable.items) |dir| self.core.gpa.free(dir);
    self.enterable.clearRetainingCapacity();
}

/// Whether `path` is `dir` or below it.
pub fn within(path: []const u8, dir: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    if (!std.mem.startsWith(u8, path, trimmed)) return false;
    return path.len == trimmed.len or path[trimmed.len] == '/';
}

pub const Last = struct {
    /// `provider/name`, which the core owns.
    model: []const u8,
    request: provider.Usage,
    /// Context size of the root session and its model window.
    context_tokens: u64,
    context_window: u32,
};

/// Releases the directory and spill paths owned by the core from a switch.
pub fn releaseOwnSession(self: *Tree) void {
    if (self.own_session_dir) |dir| {
        dir.close(self.core.io);
        self.own_session_dir = null;
    }
    if (self.own_spill) |spill| {
        self.core.gpa.free(spill.sub_path);
        self.core.gpa.free(spill.path);
        self.own_spill = null;
    }
}

/// Whether the session is written to disk.
pub fn recorded(self: *const Tree) bool {
    return self.session_dir != null;
}

/// Replaces cumulative usage and last-request state under `usage_lock`.
pub fn resetUsage(self: *Tree, used: models.Used, last_request: ?Journal.Request) void {
    const window: u32 = if (last_request) |last| blk: {
        self.core.status_lock.lockUncancelable(self.core.io);
        defer self.core.status_lock.unlock(self.core.io);
        const index = models.indexOf(self.core.models, last.model);
        break :blk if (index) |at| self.core.models[at].context_window else 0;
    } else 0;
    self.usage_lock.lockUncancelable(self.core.io);
    defer self.usage_lock.unlock(self.core.io);
    models.freeUsed(self.core.gpa, &self.used);
    self.used = used;
    if (self.last) |old| {
        self.core.gpa.free(old.model);
        self.last = null;
    }
    if (last_request) |last| {
        self.keepLast(last.model, last.usage, .{ .tokens = last.usage.total(), .window = window });
    }
}

/// Keeps the last request. The caller holds `usage_lock`.
pub fn keepLast(self: *Tree, model: []const u8, request: provider.Usage, context: ?Core.ContextSize) void {
    const name = self.core.gpa.dupe(u8, model) catch return;
    const kept: Core.ContextSize = context orelse if (self.last) |old|
        .{ .tokens = old.context_tokens, .window = old.context_window }
    else
        .{ .tokens = 0, .window = 0 };
    if (self.last) |old| self.core.gpa.free(old.model);
    self.last = .{
        .model = name,
        .request = request,
        .context_tokens = kept.tokens,
        .context_window = kept.window,
    };
}

/// Populates `status` with session usage priced at current model rates.
/// Callable from any task.
pub fn fillUsage(self: *Tree, arena: std.mem.Allocator, status: *ui_status.Status) std.mem.Allocator.Error!void {
    const entries = entries: {
        self.core.status_lock.lockUncancelable(self.core.io);
        defer self.core.status_lock.unlock(self.core.io);
        break :entries self.core.models;
    };
    self.usage_lock.lockUncancelable(self.core.io);
    defer self.usage_lock.unlock(self.core.io);
    status.usage = models.totalOf(self.used);
    status.cost = .of(entries, self.used);
    const list = try arena.alloc(ui_status.ModelUse, self.used.map.count());
    for (list, self.used.map.keys(), self.used.map.values()) |*item, name, usage| {
        const prices = if (models.indexOf(entries, name)) |index| entries[index].cost else null;
        item.* = .{
            .name = try arena.dupe(u8, name),
            .usage = usage,
            .cost = if (prices) |known| models.cost(known, usage) else null,
        };
    }
    status.models = list;
    const last = self.last orelse return;
    if (last.context_window > 0) status.context = .{ .tokens = last.context_tokens, .window = last.context_window };
}

/// A report of the last request and of the session so far, from any
/// task. Null before the first request, or when memory runs out.
pub fn usageReport(self: *Tree) ?protocol.UsageReport {
    const entries = entries: {
        self.core.status_lock.lockUncancelable(self.core.io);
        defer self.core.status_lock.unlock(self.core.io);
        break :entries self.core.models;
    };
    self.usage_lock.lockUncancelable(self.core.io);
    defer self.usage_lock.unlock(self.core.io);
    const last = self.last orelse return null;
    var report: protocol.UsageReport = .{
        .model = self.core.gpa.dupe(u8, last.model) catch return null,
        .request = last.request,
        .session = models.cloneUsed(self.core.gpa, self.used) catch .{},
        .cost = .of(entries, self.used),
        .context_tokens = last.context_tokens,
        .context_window = last.context_window,
    };
    if (report.session.map.count() != self.used.map.count()) {
        (protocol.Message{ .usage = report }).deinit(self.core.gpa);
        return null;
    }
    for (self.used.map.keys(), self.used.map.values()) |name, usage| {
        const index = models.indexOf(entries, name) orelse continue;
        const prices = entries[index].cost orelse continue;
        const key = self.core.gpa.dupe(u8, name) catch break;
        report.costs.map.put(self.core.gpa, key, models.cost(prices, usage)) catch {
            self.core.gpa.free(key);
            break;
        };
    } else return report;
    (protocol.Message{ .usage = report }).deinit(self.core.gpa);
    return null;
}

/// Adds request usage to the session's totals. Returns the report for
/// the UI. A null `context` keeps the last request's context size.
/// Callable from any task.
pub fn addUsage(
    self: *Tree,
    name: []const u8,
    usage: provider.Usage,
    context: ?Core.ContextSize,
) ?protocol.UsageReport {
    {
        self.usage_lock.lockUncancelable(self.core.io);
        defer self.usage_lock.unlock(self.core.io);
        // ziglint-ignore: Z026
        models.addUsed(self.core.gpa, &self.used, name, usage) catch {};
        self.keepLast(name, usage, context);
    }
    return self.usageReport();
}
