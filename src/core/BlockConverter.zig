//! Conversions of fenced code blocks that UIs requested with the `convert`
//! action. Only the loop accesses the queue. Conversions run on the pool and
//! share the cache of `SurfaceConverter`.

const std = @import("std");
const assert = std.debug.assert;
const ArenaAllocator = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;

const actions = @import("../protocol/actions.zig");
const content = @import("../protocol/content.zig");
const registry = @import("../tools/registry.zig");
const Registry = registry.Registry;
const Core = @import("core.zig").Core;
const Loop = @import("Loop.zig");
const SurfaceConverter = @import("SurfaceConverter.zig");

const BlockConverter = @This();

/// How many conversions run at once.
pub const max_running: u32 = 8;
/// How many requests can wait for a response at once.
pub const max_waiting: u32 = 128;
/// Maximum size of a block's text.
pub const max_data_bytes: usize = 256 * 1024;
/// Maximum size of the JSON options of a request.
pub const max_options_bytes: usize = 16 * 1024;

/// One conversion and the requests that wait for it. While it runs, the worker
/// owns it and the loop changes only `waiters`.
pub const Job = struct {
    arena: ArenaAllocator,
    request: registry.Converter.Request,
    accept: []const []const u8,
    agent_id: []const u8,
    digest: SurfaceConverter.Digest,
    generation: u32 = 0,
    running: bool = false,
    waiters: std.ArrayList(Loop.Reply) = .empty,
    /// JSON `ConvertResult` once the worker ended, or null without a render.
    result: ?[]const u8 = null,

    pub fn destroy(self: *Job, gpa: Allocator) void {
        self.waiters.deinit(gpa);
        self.arena.deinit();
        gpa.destroy(self);
    }
};

pub const Asked = struct {
    agent_id: []const u8,
    ui: []const u8,
    /// MIME types that the UI accepts.
    accept: []const []const u8,
    args: actions.ConvertArgs,
};

pub const Outcome = union(enum) {
    /// The reply arrives when the conversion ends.
    pending,
    /// JSON `ConvertResult`. The caller owns it.
    ready: []const u8,
    busy,
    /// The arguments are too large, or no converter accepts the language.
    invalid,
};

jobs: std.ArrayList(*Job) = .empty,
running: u32 = 0,
waiting: u32 = 0,
/// Changes on each reload, so results from replaced converters are not cached.
generation: u32 = 0,
/// The `convert` action with the languages of the current registry.
listed: ?Listed = null,

const Listed = struct { arena: ArenaAllocator, action: actions.Available };

pub fn deinit(self: *BlockConverter, gpa: Allocator) void {
    assert(self.waiting == 0);
    for (self.jobs.items) |job| if (!job.running) job.destroy(gpa);
    self.jobs.deinit(gpa);
    if (self.listed) |*listed| listed.arena.deinit();
    self.* = undefined;
}

/// The `convert` action, or null when no converter accepts a language.
pub fn available(self: *const BlockConverter) ?actions.Available {
    return if (self.listed) |listed| listed.action else null;
}

/// Uses the converters of `reg` for new requests.
pub fn reload(self: *BlockConverter, gpa: Allocator, reg: *const Registry) Allocator.Error!void {
    self.generation += 1;
    const next = try list(gpa, reg);
    if (self.listed) |*listed| listed.arena.deinit();
    self.listed = next;
}

fn list(gpa: Allocator, reg: *const Registry) Allocator.Error!?Listed {
    var arena_state: ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    var langs: std.ArrayList(actions.ParamOption) = .empty;
    for (reg.converters) |entry| next: for (entry.from.lang) |lang| {
        for (langs.items) |known| if (std.mem.eql(u8, known.label, lang)) continue :next;
        try langs.append(arena, .{ .label = try arena.dupe(u8, lang) });
    };
    if (langs.items.len == 0) {
        arena_state.deinit();
        return null;
    }
    const params = try arena.dupe(actions.Param, &actions.convert_params);
    params[0].options = langs.items;
    var action = actions.convert;
    action.params = params;
    return .{ .arena = arena_state, .action = action };
}

/// Answers from the cache, joins an equal conversion, or adds a new one.
pub fn request(self: *BlockConverter, core: *Core, reply: Loop.Reply, asked: Asked) Allocator.Error!Outcome {
    const gpa = core.gpa;
    const args = asked.args;
    if (args.data.len > max_data_bytes or args.options.text.len > max_options_bytes) return .invalid;
    if (!core.currentRegistry().hasConverter(.{ .lang = args.lang }, &.{})) return .invalid;

    const digest = digestOf(asked);
    if (try core.surface_converters.lookup(gpa, cache_source, digest)) |hit| {
        gpa.free(hit.mime);
        return .{ .ready = hit.value };
    }
    if (self.waiting >= max_waiting) return .busy;
    for (self.jobs.items) |job| {
        if (job.running and job.generation != self.generation) continue;
        if (!std.mem.eql(u8, &job.digest, &digest)) continue;
        try job.waiters.append(gpa, reply);
        self.waiting += 1;
        return .pending;
    }

    const job = try create(gpa, asked, digest);
    errdefer job.destroy(gpa);
    try job.waiters.append(gpa, reply);
    try self.jobs.append(gpa, job);
    self.waiting += 1;
    return .pending;
}

/// Starts the oldest conversions that wait, up to `max_running`. Returns false
/// when conversions wait and none could start.
pub fn start(self: *BlockConverter, core: *Core) bool {
    for (self.jobs.items) |job| {
        if (self.running >= max_running) break;
        if (job.running) continue;
        job.running = true;
        job.generation = self.generation;
        core.surface_converters.startBlock(core, job) catch {
            job.running = false;
            return self.running > 0;
        };
        self.running += 1;
    }
    return true;
}

/// Removes `job` after its worker ended and caches its result. The caller
/// answers its waiters and destroys it.
pub fn finish(self: *BlockConverter, core: *Core, job: *Job) void {
    assert(job.running);
    self.running -= 1;
    self.remove(job);
    const result = job.result orelse return;
    if (job.generation == self.generation) core.surface_converters.store(cache_source, job.digest, result);
}

/// Removes the oldest conversion that does not run. The caller answers its
/// waiters and destroys it.
pub fn takeQueued(self: *BlockConverter) ?*Job {
    for (self.jobs.items) |job| {
        if (job.running) continue;
        self.remove(job);
        return job;
    }
    return null;
}

/// Removes one request of the connection `serial`, or any request when null.
/// Drops a conversion that waits and has no other request.
pub fn takeWaiter(self: *BlockConverter, gpa: Allocator, serial: ?u32) ?Loop.Reply {
    for (self.jobs.items) |job| for (job.waiters.items, 0..) |waiter, index| {
        if (serial) |wanted| if (waiter.to.serial != wanted) continue;
        _ = job.waiters.orderedRemove(index);
        self.waiting -= 1;
        if (job.waiters.items.len == 0 and !job.running) {
            self.remove(job);
            job.destroy(gpa);
        }
        return waiter;
    };
    return null;
}

fn remove(self: *BlockConverter, job: *Job) void {
    const index = std.mem.findScalar(*Job, self.jobs.items, job) orelse unreachable;
    _ = self.jobs.orderedRemove(index);
    self.waiting -= @intCast(job.waiters.items.len);
}

/// Cache source of block results. Has no `/`, so no MIME type equals it.
const cache_source = "block";

fn create(gpa: Allocator, asked: Asked, digest: SurfaceConverter.Digest) Allocator.Error!*Job {
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    var arena_state: ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const accept = try arena.alloc([]const u8, asked.accept.len);
    for (asked.accept, accept) |mime, *copy| copy.* = try arena.dupe(u8, mime);
    const args = asked.args;
    const converting: registry.Converter.Request = .{
        .source = .{ .lang = try arena.dupe(u8, args.lang) },
        .data = try arena.dupe(u8, args.data),
        .options = if (args.options.text.len > 0) try arena.dupe(u8, args.options.text) else null,
        .ui = try arena.dupe(u8, asked.ui),
    };
    const agent_id = try arena.dupe(u8, asked.agent_id);
    job.* = .{
        .arena = arena_state,
        .request = converting,
        .accept = if (accept.len > 0) accept else &.{content.mime_plain},
        .agent_id = agent_id,
        .digest = digest,
    };
    return job;
}

fn digestOf(asked: Asked) SurfaceConverter.Digest {
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    var lang = asked.args.lang;
    addLength(&hasher, lang.len);
    while (lang.len > 0) : (lang = lang[1..]) hasher.update(&.{std.ascii.toLower(lang[0])});
    for ([_][]const u8{ asked.args.data, asked.args.options.text, asked.ui, asked.agent_id }) |field| {
        addLength(&hasher, field.len);
        hasher.update(field);
    }
    for (asked.accept) |mime| {
        addLength(&hasher, mime.len);
        hasher.update(mime);
    }
    var digest: SurfaceConverter.Digest = undefined;
    hasher.final(&digest);
    return digest;
}

fn addLength(hasher: *std.crypto.hash.sha2.Sha256, len: usize) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, len, .little);
    hasher.update(&bytes);
}
