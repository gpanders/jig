//! Content that clients requested with `content_read` or the `convert` action.
//! Only the loop accesses the queue. Requests run on the pool and share the
//! cache of `ConverterPool`.

const std = @import("std");
const assert = std.debug.assert;
const ArenaAllocator = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;

const deep = @import("../base/owned.zig");
const actions = @import("../protocol/actions.zig");
const content = @import("../protocol/content.zig");
const registry = @import("../tools/registry.zig");
const Registry = registry.Registry;
const ConverterPool = @import("ConverterPool.zig");
const Core = @import("core.zig").Core;
const DeferredContent = @import("DeferredContent.zig");
const Loop = @import("Loop.zig");

const ContentQueue = @This();

/// Requests that need no converter do not wait for conversions.
pub const Lane = enum { read, convert };
/// How many requests of each lane run at once.
pub const limits: std.EnumArray(Lane, u32) = .init(.{ .read = 4, .convert = 8 });
/// How many requests can wait for a response at once.
pub const max_waiting: u32 = 128;
/// Maximum size of a block's text.
pub const max_data_bytes: usize = 256 * 1024;
/// Maximum size of the JSON options of a request.
pub const max_options_bytes: usize = 16 * 1024;

/// Equal requests that wait for one result. While it runs, the worker
/// changes only `arena`, `request`, and `result`. The loop changes the other
/// fields and does not read these three.
pub const Job = struct {
    arena: ArenaAllocator,
    request: registry.Converter.Request,
    accept: []const []const u8,
    agent_id: []const u8,
    digest: ConverterPool.Digest,
    generation: u32 = 0,
    running: bool = false,
    waiters: std.ArrayList(Loop.Reply) = .empty,
    lane: Lane = .convert,
    task: Task,
    result: Result = .none,

    pub const Task = union(enum) {
        block,
        content: DeferredContent.Source.Body,
    };

    pub const Result = union(enum) {
        /// The worker has not ended, or it produced nothing.
        none,
        /// JSON `ConvertResult`.
        block: []const u8,
        content: struct {
            value: content.ContentResult,
            /// Cached output when a converter produced `value`.
            cached: ?ConverterPool.Cached = null,
        },
    };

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

pub const Read = struct {
    id: []const u8,
    ui: []const u8,
    /// MIME types that the client accepts.
    accept: []const []const u8,
    options: []const u8,
};

pub const ReadOutcome = union(enum) {
    /// The reply arrives when the content is ready.
    pending,
    /// The caller owns it.
    ready: ?content.ContentResult,
    busy,
    /// The options are too large, or no content has the ID.
    invalid,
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
running: std.EnumArray(Lane, u32) = .initFill(0),
waiting: u32 = 0,
/// Changes on each reload, so results from replaced converters are not cached.
generation: u32 = 0,
/// The `convert` action with the languages of the current registry.
listed: ?Listed = null,

const Listed = struct { arena: ArenaAllocator, action: actions.Available };

pub fn deinit(self: *ContentQueue, gpa: Allocator) void {
    assert(self.waiting == 0);
    for (self.jobs.items) |job| if (!job.running) job.destroy(gpa);
    self.jobs.deinit(gpa);
    if (self.listed) |*listed| listed.arena.deinit();
    self.* = undefined;
}

/// The `convert` action, or null when no converter accepts a language.
pub fn available(self: *const ContentQueue) ?actions.Available {
    return if (self.listed) |listed| listed.action else null;
}

/// Uses the converters of `reg` for new requests.
pub fn reload(self: *ContentQueue, gpa: Allocator, reg: *const Registry) Allocator.Error!void {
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
pub fn request(self: *ContentQueue, core: *Core, reply: Loop.Reply, asked: Asked) Allocator.Error!Outcome {
    const gpa = core.gpa;
    const args = asked.args;
    if (args.data.len > max_data_bytes or args.options.text.len > max_options_bytes) return .invalid;
    if (!core.currentRegistry().hasConverter(.{ .lang = args.lang }, &.{})) return .invalid;

    const digest = digestOf(asked);
    if (try core.converter_pool.lookup(gpa, cache_source, digest)) |hit| {
        gpa.free(hit.mime);
        return .{ .ready = hit.value };
    }
    if (self.waiting >= max_waiting) return .busy;
    if (try self.join(gpa, reply, digest)) return .pending;
    try self.add(gpa, reply, try create(gpa, asked, digest));
    return .pending;
}

/// Answers from the cache, joins an equal request, or adds a new one.
pub fn read(self: *ContentQueue, core: *Core, reply: Loop.Reply, asked: Read) Allocator.Error!ReadOutcome {
    const gpa = core.gpa;
    if (asked.options.len > max_options_bytes) return .invalid;
    var arena_state: ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const source = try core.deferred.find(arena_state.allocator(), asked.id) orelse
        try core.surfaces.findContent(arena_state.allocator(), asked.id) orelse
        return .invalid;
    const lane: Lane = switch (ConverterPool.plan(core.currentRegistry(), source.mime, asked.accept)) {
        .source => .read,
        .convert => .convert,
        .none => return .{ .ready = null },
    };
    const digest = digestOfRead(asked, source);
    if (lane == .convert) if (try core.converter_pool.lookup(gpa, cache_content, digest)) |hit| {
        const bytes = ConverterPool.sizeOf(hit.mime, hit.value);
        if (std.mem.eql(u8, hit.mime, content.mime_segments)) {
            defer gpa.free(hit.value);
            errdefer gpa.free(hit.mime);
            return .{ .ready = .{
                .mime = hit.mime,
                .value = try ConverterPool.contentValue(gpa, hit.mime, hit.value),
                .bytes = bytes,
            } };
        }
        return .{ .ready = .{
            .mime = hit.mime,
            .value = .{ .text = hit.value },
            .bytes = bytes,
        } };
    };
    if (self.waiting >= max_waiting) return .busy;
    if (try self.join(gpa, reply, digest)) return .pending;
    const job = try createRead(gpa, &arena_state, asked, source, lane, digest);
    try self.add(gpa, reply, job);
    return .pending;
}

/// Adds `reply` to an equal request. Returns false when none waits or runs.
fn join(self: *ContentQueue, gpa: Allocator, reply: Loop.Reply, digest: ConverterPool.Digest) Allocator.Error!bool {
    for (self.jobs.items) |job| {
        if (job.running and job.generation != self.generation) continue;
        if (!std.mem.eql(u8, &job.digest, &digest)) continue;
        try job.waiters.append(gpa, reply);
        self.waiting += 1;
        return true;
    }
    return false;
}

/// Takes ownership of `job`.
fn add(self: *ContentQueue, gpa: Allocator, reply: Loop.Reply, job: *Job) Allocator.Error!void {
    errdefer job.destroy(gpa);
    try job.waiters.append(gpa, reply);
    try self.jobs.append(gpa, job);
    self.waiting += 1;
}

/// Starts the oldest queued requests up to each lane's concurrency limit.
/// Returns false when requests remain queued and none could start.
pub fn start(self: *ContentQueue, core: *Core) bool {
    for (self.jobs.items) |job| {
        const running = self.running.getPtr(job.lane);
        if (job.running or running.* >= limits.get(job.lane)) continue;
        job.running = true;
        job.generation = self.generation;
        core.converter_pool.start(core, job) catch {
            job.running = false;
            return self.anyRunning();
        };
        running.* += 1;
    }
    return true;
}

fn anyRunning(self: *const ContentQueue) bool {
    for (self.running.values) |count| if (count > 0) return true;
    return false;
}

/// Removes `job` after its worker ended and caches its result. The caller
/// answers its waiters and destroys it.
pub fn finish(self: *ContentQueue, core: *Core, job: *Job) void {
    assert(job.running);
    self.running.getPtr(job.lane).* -= 1;
    self.remove(job);
    if (job.generation != self.generation) return;
    switch (job.result) {
        .none => {},
        .block => |json| core.converter_pool.store(cache_source, job.digest, .{ .mime = "", .value = json }),
        .content => |done| if (done.cached) |cached| {
            core.converter_pool.store(cache_content, job.digest, cached);
        },
    }
}

/// Removes the oldest request that does not run. The caller answers its
/// waiters and destroys it.
pub fn takeQueued(self: *ContentQueue) ?*Job {
    for (self.jobs.items) |job| {
        if (job.running) continue;
        self.remove(job);
        return job;
    }
    return null;
}

/// Removes one request of connection `serial`, or any request when null.
/// Drops a queued job when its last waiter is removed.
pub fn takeWaiter(self: *ContentQueue, gpa: Allocator, serial: ?u32) ?Waiter {
    for (self.jobs.items) |job| for (job.waiters.items, 0..) |waiter, index| {
        if (serial) |wanted| if (waiter.to.serial != wanted) continue;
        _ = job.waiters.orderedRemove(index);
        self.waiting -= 1;
        const taken: Waiter = .{ .reply = waiter, .task = job.task };
        if (job.waiters.items.len == 0 and !job.running) {
            self.remove(job);
            job.destroy(gpa);
        }
        return taken;
    };
    return null;
}

pub const Waiter = struct { reply: Loop.Reply, task: std.meta.Tag(Job.Task) };

fn remove(self: *ContentQueue, job: *Job) void {
    const index = std.mem.findScalar(*Job, self.jobs.items, job) orelse unreachable;
    _ = self.jobs.orderedRemove(index);
    self.waiting -= @intCast(job.waiters.items.len);
}

/// Cache source of block results. Has no `/`, so no MIME type equals it.
const cache_source = "block";
/// Cache source of `content_read` results.
const cache_content = "content";

fn create(gpa: Allocator, asked: Asked, digest: ConverterPool.Digest) Allocator.Error!*Job {
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    var arena_state: ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const accept = try deep.dupe(arena, asked.accept);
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
        .task = .block,
    };
    return job;
}

fn createRead(
    gpa: Allocator,
    arena_state: *ArenaAllocator,
    asked: Read,
    source: DeferredContent.Source,
    lane: Lane,
    digest: ConverterPool.Digest,
) Allocator.Error!*Job {
    const arena = arena_state.allocator();
    const accept = try deep.dupe(arena, asked.accept);
    const converting: registry.Converter.Request = .{
        .source = .{ .mime = source.mime },
        .data = "",
        .options = if (asked.options.len > 0) try arena.dupe(u8, asked.options) else null,
        .ui = if (asked.ui.len > 0) try arena.dupe(u8, asked.ui) else null,
    };
    const job = try gpa.create(Job);
    job.* = .{
        .arena = arena_state.*,
        .request = converting,
        .accept = accept,
        .agent_id = source.agent,
        .digest = digest,
        .lane = lane,
        .task = .{ .content = source.body },
    };
    arena_state.* = .init(gpa);
    return job;
}

fn digestOf(asked: Asked) ConverterPool.Digest {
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
    var digest: ConverterPool.Digest = undefined;
    hasher.final(&digest);
    return digest;
}

fn digestOfRead(asked: Read, source: DeferredContent.Source) ConverterPool.Digest {
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    hasher.update(cache_content);
    for ([_][]const u8{ asked.id, source.mime, asked.options, asked.ui, source.agent }) |field| {
        addLength(&hasher, field.len);
        hasher.update(field);
    }
    for (asked.accept) |mime| {
        addLength(&hasher, mime.len);
        hasher.update(mime);
    }
    var digest: ConverterPool.Digest = undefined;
    hasher.final(&digest);
    return digest;
}

fn addLength(hasher: *std.crypto.hash.sha2.Sha256, len: usize) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, len, .little);
    hasher.update(&bytes);
}

const testing = std.testing;

test "a request can be removed while its worker stores the result" {
    const gpa = testing.allocator;
    const io = testing.io;
    var queue: ContentQueue = .{};
    defer queue.deinit(gpa);
    var arena_state: ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const asked: Read = .{ .id = "id", .ui = "", .accept = &.{}, .options = "" };
    const source: DeferredContent.Source = .{ .agent = "s", .mime = content.mime_plain, .body = .{ .bytes = "text" } };
    const job = try createRead(gpa, &arena_state, asked, source, .read, digestOfRead(asked, source));
    try queue.add(gpa, .{ .id = 1, .to = .{ .serial = 1, .outbox = undefined } }, job);
    job.running = true;

    var worker = try io.concurrent(storeResult, .{job});
    const waiter = queue.takeWaiter(gpa, null);
    worker.await(io);
    try testing.expectEqual(.content, waiter.?.task);
    try testing.expectEqualStrings("done", job.result.content.value.value.text);
    job.running = false;
}

fn storeResult(job: *Job) void {
    job.result = .{ .content = .{
        .value = .{ .mime = content.mime_plain, .value = .{ .text = "done" }, .bytes = 4 },
    } };
}
