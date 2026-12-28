//! Runs converters in background tasks and caches their recent results.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const deep = @import("../base/owned.zig");
const actions = @import("../protocol/actions.zig");
const content = @import("../protocol/content.zig");
const Journal = @import("../session/Journal.zig");
const registry = @import("../tools/registry.zig");
const Registry = registry.Registry;
const tools = @import("../tools/tools.zig");
const ContentQueue = @import("ContentQueue.zig");
const Core = @import("core.zig").Core;
const DeferredContent = @import("DeferredContent.zig");

const ConverterPool = @This();

const log = std.log.scoped(.core);

/// SHA-256 digest that identifies a conversion.
pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

const max_cache_entries: u32 = 64;
const max_cache_bytes: usize = 32 * 1024 * 1024;

/// Wire-ready converted MIME entry stored in the cache.
pub const Cached = struct {
    mime: []const u8,
    value: []const u8,
};

const CacheEntry = struct {
    source_mime: []const u8,
    digest: Digest,
    target_mime: []const u8,
    value: []const u8,
    last_used: u64,

    fn byteSize(self: CacheEntry) usize {
        return self.source_mime.len + self.target_mime.len + self.value.len;
    }

    fn deinit(self: CacheEntry, gpa: Allocator) void {
        gpa.free(self.source_mime);
        gpa.free(self.target_mime);
        gpa.free(self.value);
    }
};

const State = struct {
    cache: std.ArrayList(CacheEntry) = .empty,
    cache_bytes: usize = 0,
    tick: u64 = 0,
    active: u32 = 0,
    stopped: bool = false,

    fn findCache(self: *const State, source_mime: []const u8, digest: Digest) ?usize {
        for (self.cache.items, 0..) |entry, idx| {
            if (std.mem.eql(u8, entry.source_mime, source_mime) and std.mem.eql(u8, &entry.digest, &digest)) {
                return idx;
            }
        }
        return null;
    }

    fn lookupCopy(
        self: *State,
        arena: Allocator,
        source_mime: []const u8,
        digest: Digest,
    ) Allocator.Error!?Cached {
        const idx = self.findCache(source_mime, digest) orelse return null;
        self.tick += 1;
        self.cache.items[idx].last_used = self.tick;
        const entry = self.cache.items[idx];
        return .{
            .mime = try arena.dupe(u8, entry.target_mime),
            .value = try arena.dupe(u8, entry.value),
        };
    }

    fn putCache(
        self: *State,
        gpa: Allocator,
        source_mime: []const u8,
        digest: Digest,
        target_mime: []const u8,
        value: []const u8,
    ) Allocator.Error!void {
        return self.putCacheBounded(gpa, source_mime, digest, target_mime, value, max_cache_entries, max_cache_bytes);
    }

    fn putCacheBounded(
        self: *State,
        gpa: Allocator,
        source_mime: []const u8,
        digest: Digest,
        target_mime: []const u8,
        value: []const u8,
        entry_limit: u32,
        byte_limit: usize,
    ) Allocator.Error!void {
        const entry_bytes = source_mime.len + target_mime.len + value.len;
        if (entry_bytes > byte_limit) return;
        const src_copy = try gpa.dupe(u8, source_mime);
        errdefer gpa.free(src_copy);
        const dst_copy = try gpa.dupe(u8, target_mime);
        errdefer gpa.free(dst_copy);
        const val_copy = try gpa.dupe(u8, value);
        errdefer gpa.free(val_copy);

        self.tick += 1;
        const next: CacheEntry = .{
            .source_mime = src_copy,
            .digest = digest,
            .target_mime = dst_copy,
            .value = val_copy,
            .last_used = self.tick,
        };
        if (self.findCache(source_mime, digest)) |idx| {
            self.cache_bytes -= self.cache.items[idx].byteSize();
            self.cache.items[idx].deinit(gpa);
            self.cache.items[idx] = next;
            self.cache_bytes += next.byteSize();
            return;
        }
        while (self.cache.items.len >= entry_limit or
            (self.cache.items.len > 0 and self.cache_bytes + entry_bytes > byte_limit))
        {
            const victim = self.oldestCacheIndex();
            self.cache_bytes -= self.cache.items[victim].byteSize();
            self.cache.items[victim].deinit(gpa);
            _ = self.cache.orderedRemove(victim);
        }
        try self.cache.append(gpa, next);
        self.cache_bytes += next.byteSize();
    }

    fn oldestCacheIndex(self: *const State) usize {
        assert(self.cache.items.len > 0);
        var best: usize = 0;
        for (self.cache.items[1..], 1..) |entry, idx| {
            if (entry.last_used < self.cache.items[best].last_used) best = idx;
        }
        return best;
    }
};

gpa: Allocator,
io: Io,
group: Io.Group = .init,
state: Locked(State) = .init(.{}),

pub fn init(gpa: Allocator, io: Io) ConverterPool {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(self: *ConverterPool) void {
    assert(self.state.inner.active == 0);
    for (self.state.inner.cache.items) |entry| entry.deinit(self.gpa);
    self.state.inner.cache.deinit(self.gpa);
    self.* = undefined;
}

/// Reports whether no background conversion tasks are currently running.
pub fn idle(self: *ConverterPool) bool {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.active == 0;
}

/// Drops all cached conversions, for example after reloading extension converters.
pub fn clearCache(self: *ConverterPool) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    for (state.cache.items) |entry| entry.deinit(self.gpa);
    state.cache.clearRetainingCapacity();
    state.cache_bytes = 0;
}

/// Prevents new background conversion tasks from starting.
pub fn beginStop(self: *ConverterPool) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.stopped = true;
}

/// Stops accepting new conversions, cancels in-flight tasks, and waits for them to exit.
pub fn cancelAndJoin(self: *ConverterPool) void {
    self.beginStop();
    self.group.cancel(self.io);
    assert(self.idle());
}

/// Returns a copy of a cached conversion.
pub fn lookup(
    self: *ConverterPool,
    arena: Allocator,
    source_mime: []const u8,
    digest: Digest,
) Allocator.Error!?Cached {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.lookupCopy(arena, source_mime, digest);
}

/// Caches `value` as the conversion of `digest`.
pub fn store(self: *ConverterPool, source: []const u8, digest: Digest, value: Cached) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    if (guard.value.stopped) return;
    guard.value.putCache(self.gpa, source, digest, value.mime, value.value) catch |err| {
        log.warn("cannot cache a conversion: {t}", .{err});
    };
}

/// Starts the work of a queued request. Posts `content_ready` to the loop when
/// it ends.
pub fn start(self: *ConverterPool, core: *Core, job: *ContentQueue.Job) error{Unavailable}!void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    if (guard.value.stopped) return error.Unavailable;
    self.group.concurrent(self.io, runQueued, .{ self, core, job }) catch return error.Unavailable;
    guard.value.active += 1;
}

fn runQueued(self: *ConverterPool, core: *Core, job: *ContentQueue.Job) void {
    if (!core.stopping.isSet()) {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const failed = switch (job.task) {
            .block => self.runBlock(arena, core, job),
            .content => |source| self.runContent(arena, core, job, source),
        };
        failed catch |err| log.warn("cannot read or convert content: {t}", .{err});
    }
    {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        assert(guard.value.active > 0);
        guard.value.active -= 1;
    }
    core.contentReady(job);
}

fn runBlock(
    self: *ConverterPool,
    arena: Allocator,
    core: *Core,
    job: *ContentQueue.Job,
) Allocator.Error!void {
    switch (self.chooseFor(arena, core, job)) {
        .converted => |converted| {
            const made: actions.ConvertResult = .{ .mime = converted.mime, .data = converted.value };
            job.result = .{ .block = try std.json.Stringify.valueAlloc(job.arena.allocator(), made, .{}) };
        },
        .source, .none => {},
    }
}

fn runContent(
    self: *ConverterPool,
    arena: Allocator,
    core: *Core,
    job: *ContentQueue.Job,
    source: DeferredContent.Source.Body,
) !void {
    job.request.data = switch (source) {
        .bytes, .json => |data| data,
        .artifact => |name| artifact: {
            const dir = core.session_dir orelse return error.FileNotFound;
            job.request.path = try core.artifactPath(job.arena.allocator(), name);
            break :artifact try Journal.readArtifact(arena, self.io, dir, core.id, name, content.max_image_bytes);
        },
    };
    defer job.request.data = "";
    const out = job.arena.allocator();
    switch (self.chooseFor(arena, core, job)) {
        .none => {},
        .converted => |converted| {
            const mime = try out.dupe(u8, converted.mime);
            const value = try out.dupe(u8, converted.value);
            job.result = .{ .content = .{
                .value = .{
                    .mime = mime,
                    .value = if (std.mem.eql(u8, mime, content.mime_segments))
                        .{ .segments = (try parseSegments(out, value)) orelse unreachable }
                    else
                        .{ .text = value },
                    .bytes = sizeOf(mime, value),
                },
                .cached = .{ .mime = mime, .value = value },
            } };
        },
        .source => {
            const data = job.request.data;
            const mime = job.request.source.mime;
            const binary = Journal.isBinaryArtifactMime(mime);
            job.result = .{ .content = .{ .value = .{
                .mime = if (job.accept.len > 0) mime else content.mime_plain,
                .value = if (source == .json and job.accept.len > 0)
                    .{ .json = try out.dupe(u8, data) }
                else
                    .{ .text = if (binary) try encodeBase64(out, data) else try out.dupe(u8, data) },
                .bytes = data.len,
            } } };
        },
    }
}

fn chooseFor(self: *ConverterPool, arena: Allocator, core: *Core, job: *const ContentQueue.Job) Choice {
    return self.choose(
        arena,
        core.currentRegistry(),
        snapshotMetadata(arena, core, job.agent_id),
        job.request,
        job.accept,
        &core.stopping,
        core.notifier(),
    );
}

/// Contents of the file that a converter returned, or null when it is not a
/// regular file within the size limit.
fn readOutputFile(arena: Allocator, io: Io, cwd: []const u8, raw_path: []const u8) ?[]const u8 {
    const resolved = if (Io.Dir.path.isAbsolute(raw_path))
        raw_path
    else
        Io.Dir.path.join(arena, &.{ cwd, raw_path }) catch return null;
    const dir: Io.Dir = .cwd();
    const stat = dir.statFile(io, resolved, .{}) catch return null;
    if (stat.kind != .file or stat.size == 0 or stat.size > content.max_image_bytes) return null;
    return dir.readFileAlloc(io, resolved, arena, .limited(content.max_image_bytes)) catch null;
}

fn encodeBase64(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const encoded = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    return std.base64.standard.Encoder.encode(encoded, bytes);
}

/// Decodes a validated cached value for `mime` into a `Bundle.Value` owned by `gpa`.
pub fn contentValue(
    gpa: Allocator,
    mime: []const u8,
    value: []const u8,
) Allocator.Error!content.Bundle.Value {
    if (!std.mem.eql(u8, mime, content.mime_segments)) return .{ .text = try gpa.dupe(u8, value) };
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const block = (try parseSegments(scratch.allocator(), value)) orelse return .{ .segments = .{} };
    return .{ .segments = try deep.dupe(gpa, block) };
}

fn parseSegments(arena: Allocator, bytes: []const u8) Allocator.Error!?content.Block {
    const block = std.json.parseFromSliceLeaky(content.Block, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    for (block.runs) |run| {
        if (run.start > block.text.len or run.len > block.text.len - run.start) return null;
    }
    return block;
}

/// Size of the content that `value` encodes for the wire.
pub fn sizeOf(mime: []const u8, value: []const u8) u64 {
    if (!Journal.isBinaryArtifactMime(mime)) return value.len;
    return std.base64.standard.Decoder.calcSizeForSlice(value) catch value.len;
}

/// The content that a UI receives for a source.
pub const Choice = union(enum) {
    /// The source itself.
    source,
    converted: Cached,
    none,
};

/// Chooses the content for a UI that accepts `accept`: the source when its type
/// is listed exactly, a conversion to such a type, the source when a wildcard
/// matches it, or a conversion to a type that a wildcard matches. Every UI
/// accepts `text/plain`. A conversion takes at most two converters. Without
/// accepted types, runs no converter and chooses only text sources.
pub fn choose(
    self: *ConverterPool,
    arena: Allocator,
    reg: *const Registry,
    about: tools.Context.Metadata,
    request: registry.Converter.Request,
    accept: []const []const u8,
    abort: ?*const Latch,
    notify: ?tools.Notify,
) Choice {
    const accepted: content.Acceptance = switch (request.source) {
        .mime => |mime| sourceAcceptance(mime, accept),
        .lang => .none,
    };
    if (accepted == .exact) return .source;
    const first = arena.alloc(Search.First, reg.converters.len) catch return .none;
    @memset(first, .pending);
    var search: Search = .{
        .pool = self,
        .arena = arena,
        .converters = reg.converters,
        .about = about,
        .request = request,
        .accept = accept,
        .abort = abort,
        .notify = notify,
        .first = first,
    };
    if (search.reach(.exact) catch return .none) |converted| return .{ .converted = converted };
    if (accepted == .wildcard) return .source;
    if (search.reach(.wildcard) catch return .none) |converted| return .{ .converted = converted };
    return .none;
}

fn sourceAcceptance(mime: []const u8, accept: []const []const u8) content.Acceptance {
    if (std.mem.eql(u8, mime, content.mime_plain)) return .exact;
    if (accept.len == 0) return if (isText(mime)) .exact else .none;
    return content.acceptance(accept, mime);
}

/// Predicts whether `choose` returns the source, runs a converter, or returns
/// nothing for a source of type `mime`.
pub fn plan(reg: *const Registry, mime: []const u8, accept: []const []const u8) enum { source, convert, none } {
    const accepted = sourceAcceptance(mime, accept);
    if (accepted == .exact) return .source;
    if (reaches(reg.converters, mime, accept, .exact)) return .convert;
    if (accepted == .wildcard) return .source;
    return if (reaches(reg.converters, mime, accept, .wildcard)) .convert else .none;
}

/// Whether at most two converters turn `mime` into a type that `accept` matches
/// at `level`.
pub fn reaches(
    converters: []const registry.Converter,
    mime: []const u8,
    accept: []const []const u8,
    level: content.Acceptance,
) bool {
    for (converters) |*entry| {
        if (entry.match(.{ .mime = mime }, &.{}) == null) continue;
        if (content.acceptance(accept, entry.to) == level or leads(converters, mime, entry.to, accept, level)) {
            return true;
        }
    }
    return false;
}

/// Whether a converter accepts `mime` and returns a type that `accept` matches
/// at `level` without returning `source`.
fn leads(
    converters: []const registry.Converter,
    source: ?[]const u8,
    mime: []const u8,
    accept: []const []const u8,
    level: content.Acceptance,
) bool {
    for (converters) |*next| {
        if (source) |origin| if (std.mem.eql(u8, next.to, origin)) continue;
        if (content.acceptance(accept, next.to) != level) continue;
        if (next.match(.{ .mime = mime }, &.{}) != null) return true;
    }
    return false;
}

fn isText(mime: []const u8) bool {
    if (std.mem.eql(u8, mime, content.mime_html)) return false;
    if (std.mem.startsWith(u8, mime, "text/")) return true;
    return std.mem.startsWith(u8, mime, "application/") and (std.mem.eql(u8, mime, "application/json") or
        std.mem.endsWith(u8, mime, "+json") or
        std.mem.eql(u8, mime, "application/xml") or
        std.mem.endsWith(u8, mime, "+xml"));
}

/// Runs each converter on the source at most once.
const Search = struct {
    pool: *ConverterPool,
    arena: Allocator,
    converters: []const registry.Converter,
    about: tools.Context.Metadata,
    request: registry.Converter.Request,
    accept: []const []const u8,
    abort: ?*const Latch,
    notify: ?tools.Notify,
    /// The run of each converter on the source.
    first: []First,

    const First = union(enum) { pending, failed, output: registry.Converter.Output };

    /// Converts the source to a type that `accept` lists at `level` or better,
    /// with one converter if possible.
    fn reach(self: *Search, level: content.Acceptance) error{Interrupted}!?Cached {
        for (self.converters, 0..) |entry, index| {
            const made = self.first[index] == .output;
            if (!made and content.acceptance(self.accept, entry.to) != level) continue;
            const output = try self.runFirst(index) orelse continue;
            if (self.encode(output, level)) |encoded| return encoded;
        }
        const origin: ?[]const u8 = switch (self.request.source) {
            .mime => |mime| mime,
            .lang => null,
        };
        for (self.converters, 0..) |*entry, index| {
            if (content.acceptance(self.accept, entry.to) == level) continue;
            if (entry.match(self.request.source, &.{}) == null) continue;
            if (!leads(self.converters, origin, entry.to, self.accept, level)) continue;
            const between = try self.runFirst(index) orelse continue;
            if (self.encode(between, level)) |encoded| return encoded;
            if (try self.convertAgain(between, level)) |encoded| return encoded;
        }
        return null;
    }

    fn runFirst(self: *Search, index: usize) error{Interrupted}!?registry.Converter.Output {
        const first = &self.first[index];
        if (first.* == .pending) {
            const output = try self.run(&self.converters[index], self.request);
            first.* = if (output) |made| .{ .output = made } else .failed;
        }
        return switch (first.*) {
            .output => |output| output,
            .pending, .failed => null,
        };
    }

    fn convertAgain(
        self: *Search,
        between: registry.Converter.Output,
        level: content.Acceptance,
    ) error{Interrupted}!?Cached {
        var next = self.request;
        next.source = .{ .mime = between.mime };
        next.data = self.pool.outputBytes(self.arena, self.about, between) orelse return null;
        next.path = between.path;
        const origin: ?[]const u8 = switch (self.request.source) {
            .mime => |mime| mime,
            .lang => null,
        };
        for (self.converters) |*entry| {
            if (origin) |src| if (std.mem.eql(u8, entry.to, src)) continue;
            if (content.acceptance(self.accept, entry.to) != level) continue;
            const output = try self.run(entry, next) orelse continue;
            if (origin) |src| if (std.mem.eql(u8, output.mime, src)) continue;
            if (self.encode(output, level)) |encoded| return encoded;
        }
        return null;
    }

    fn run(
        self: *const Search,
        entry: *const registry.Converter,
        request: registry.Converter.Request,
    ) error{Interrupted}!?registry.Converter.Output {
        const output = try Registry.runConverter(
            entry,
            self.arena,
            self.about,
            request,
            &.{},
            self.abort,
            self.notify,
        ) orelse return null;
        const unchanged = switch (request.source) {
            .mime => |mime| std.mem.eql(u8, mime, output.mime),
            .lang => false,
        };
        return if (unchanged) null else output;
    }

    /// Encodes `output` if `accept` lists its type at `level` or better.
    fn encode(self: *const Search, output: registry.Converter.Output, level: content.Acceptance) ?Cached {
        if (@backingInt(content.acceptance(self.accept, output.mime)) < @backingInt(level)) return null;
        return self.pool.encode(self.arena, self.about, output, self.accept);
    }
};

/// Reads the bytes of `output`, or returns null when they are not valid for its type.
fn outputBytes(
    self: *ConverterPool,
    arena: Allocator,
    about: tools.Context.Metadata,
    output: registry.Converter.Output,
) ?[]const u8 {
    if (!tools.display.isValidMime(output.mime)) return null;
    const bytes: []const u8 = if (output.path) |raw_path|
        readOutputFile(arena, self.io, about.cwd orelse ".", raw_path) orelse return null
    else
        output.data;
    if (bytes.len == 0 or bytes.len > content.max_image_bytes) return null;
    if (Journal.isBinaryArtifactMime(output.mime)) return bytes;
    const valid = std.unicode.utf8ValidateSlice(bytes) and std.mem.findScalar(u8, bytes, 0) == null;
    if (!valid) return null;
    if (std.mem.eql(u8, output.mime, content.mime_segments)) {
        if ((parseSegments(arena, bytes) catch return null) == null) return null;
    }
    return bytes;
}

/// Encodes `output` for the wire, or returns null when `accept` has no match for it.
fn encode(
    self: *ConverterPool,
    arena: Allocator,
    about: tools.Context.Metadata,
    output: registry.Converter.Output,
    accept: []const []const u8,
) ?Cached {
    if (content.acceptance(accept, output.mime) == .none) return null;
    const bytes = self.outputBytes(arena, about, output) orelse return null;
    if (!Journal.isBinaryArtifactMime(output.mime)) return .{ .mime = output.mime, .value = bytes };
    return .{ .mime = output.mime, .value = encodeBase64(arena, bytes) catch return null };
}

fn snapshotMetadata(arena: Allocator, core: *Core, agent_id: []const u8) tools.Context.Metadata {
    if (agent_id.len > 0) {
        if (core.agentMetadata(arena, agent_id) catch null) |meta| return meta;
    }
    if (core.agentMetadata(arena, core.id) catch null) |meta| return meta;
    return .{
        .session = if (core.recorded()) core.id else null,
        .cwd = core.first_place.cwd,
    };
}

const testing = std.testing;

fn sha256(bytes: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

test "the conversion cache evicts by byte budget, rejects oversized entries, and clears cleanly" {
    var converter: ConverterPool = .init(testing.allocator, testing.io);
    defer converter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const byte_limit: usize = 64;
    {
        const guard = converter.state.lock(testing.io);
        defer guard.unlock(testing.io);
        try guard.value.putCacheBounded(
            testing.allocator,
            content.mime_svg,
            sha256("oversize"),
            "image/png",
            "01234567890123456789012345678901234567890123456789",
            16,
            byte_limit,
        );
        try testing.expectEqual(@as(usize, 0), guard.value.cache.items.len);
        try testing.expectEqual(@as(usize, 0), guard.value.cache_bytes);

        try guard.value.putCacheBounded(
            testing.allocator,
            content.mime_svg,
            sha256("a"),
            "image/png",
            "AAAA1234",
            16,
            byte_limit,
        );
        try guard.value.putCacheBounded(
            testing.allocator,
            content.mime_svg,
            sha256("b"),
            "image/png",
            "BBBB1234",
            16,
            byte_limit,
        );
        try testing.expectEqual(@as(usize, 2), guard.value.cache.items.len);
        try testing.expect(guard.value.cache_bytes <= byte_limit);
    }

    try testing.expect((try converter.lookup(arena, content.mime_svg, sha256("a"))) != null);

    {
        const guard = converter.state.lock(testing.io);
        defer guard.unlock(testing.io);
        try guard.value.putCacheBounded(
            testing.allocator,
            content.mime_svg,
            sha256("c"),
            "image/png",
            "CCCC1234",
            16,
            byte_limit,
        );
        try testing.expect(guard.value.cache_bytes <= byte_limit);
    }

    try testing.expect((try converter.lookup(arena, content.mime_svg, sha256("a"))) != null);
    try testing.expectEqual(@as(?Cached, null), try converter.lookup(arena, content.mime_svg, sha256("b")));
    try testing.expect((try converter.lookup(arena, content.mime_svg, sha256("c"))) != null);

    converter.clearCache();
    try testing.expectEqual(@as(?Cached, null), try converter.lookup(arena, content.mime_svg, sha256("a")));
    try testing.expectEqual(@as(?Cached, null), try converter.lookup(arena, content.mime_svg, sha256("c")));
}

test "the conversion cache evicts least-recently-used entries at max_cache_entries" {
    var converter: ConverterPool = .init(testing.allocator, testing.io);
    defer converter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var key_buf: [32]u8 = undefined;
    for (0..max_cache_entries) |i| {
        const payload = std.mem.print(&key_buf, "svg-{d}", .{i}) catch unreachable;
        const guard = converter.state.lock(testing.io);
        defer guard.unlock(testing.io);
        try guard.value.putCache(testing.allocator, content.mime_svg, sha256(payload), "image/png", "PNG");
    }

    const hit0 = (try converter.lookup(arena, content.mime_svg, sha256("svg-0"))).?;
    try testing.expectEqualStrings("PNG", hit0.value);

    {
        const guard = converter.state.lock(testing.io);
        defer guard.unlock(testing.io);
        try guard.value.putCache(testing.allocator, content.mime_svg, sha256("svg-extra"), "image/png", "EXTRA");
        try testing.expectEqual(@as(usize, max_cache_entries), guard.value.cache.items.len);
    }

    try testing.expect((try converter.lookup(arena, content.mime_svg, sha256("svg-0"))) != null);
    try testing.expectEqual(@as(?Cached, null), try converter.lookup(arena, content.mime_svg, sha256("svg-1")));
    const extra = (try converter.lookup(arena, content.mime_svg, sha256("svg-extra"))).?;
    try testing.expectEqualStrings("EXTRA", extra.value);
}

const TestConverters = struct {
    arena_state: std.heap.ArenaAllocator,
    pool: ConverterPool,
    reg: Registry,
    entries: []Entry,

    const Entry = struct {
        from: registry.Converter.From,
        to: []const u8,
        /// The type of the output when it is not `to`.
        returns: ?[]const u8 = null,
        fails: bool = false,
        runs: u32 = 0,

        fn run(
            ctx: ?*anyopaque,
            arena: Allocator,
            _: tools.Context.Metadata,
            input: registry.Converter.Input,
            _: ?*const Latch,
            _: *registry.Diagnostics,
        ) anyerror!?registry.Converter.Output {
            const self: *Entry = @ptrCast(@alignCast(ctx orelse return null));
            self.runs += 1;
            if (self.fails) return null;
            return .{ .mime = self.returns orelse input.to, .data = try arena.print("<{s}>", .{input.request.data}) };
        }
    };

    fn init(self: *TestConverters, io: Io, entries: []Entry) !void {
        self.* = .{
            .arena_state = .init(testing.allocator),
            .pool = .init(testing.allocator, io),
            .reg = undefined,
            .entries = entries,
        };
        errdefer self.deinit();
        var builder: Registry.Builder = try .init(self.arena_state.allocator());
        for (entries) |*entry| try builder.converter(.{
            .name = entry.to,
            .ctx = entry,
            .from = entry.from,
            .to = entry.to,
            .convert = Entry.run,
        });
        self.reg = builder.registry();
    }

    fn deinit(self: *TestConverters) void {
        self.pool.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    fn choose(self: *TestConverters, source: registry.Converter.Source, accept: []const []const u8) Choice {
        const arena = self.arena_state.allocator();
        return self.pool.choose(arena, &self.reg, .{}, .{ .source = source, .data = "a" }, accept, null, null);
    }

    fn expect(self: *TestConverters, mime: []const u8, accept: []const []const u8, wanted: []const u8) !void {
        const got = switch (self.choose(.{ .mime = mime }, accept)) {
            .source => "source",
            .converted => |converted| converted.mime,
            .none => "none",
        };
        try testing.expectEqualStrings(wanted, got);
    }
};

test "each UI receives content in the best type that it accepts" {
    var entries = [_]TestConverters.Entry{
        .{ .from = .{ .mime = &.{"text/vnd.graphviz"} }, .to = content.mime_svg },
        .{ .from = .{ .mime = &.{ content.mime_svg, "image/jpeg" } }, .to = "image/png" },
        .{ .from = .{ .mime = &.{content.mime_html} }, .to = content.mime_markdown },
        .{ .from = .{ .mime = &.{"application/x-plot"} }, .to = "image/webp" },
    };
    var converters: TestConverters = undefined;
    try converters.init(testing.io, &entries);
    defer converters.deinit();
    const web: []const []const u8 = &.{ content.mime_html, content.mime_svg, "text/*", "image/*" };
    const kitty: []const []const u8 = &.{ content.mime_markdown, "image/png", "text/*" };
    const plain_tui: []const []const u8 = &.{ content.mime_markdown, "text/*" };
    const Case = struct { mime: []const u8, web: []const u8, kitty: []const u8, plain: []const u8 };
    for ([_]Case{
        .{ .mime = "text/vnd.graphviz", .web = content.mime_svg, .kitty = "image/png", .plain = "source" },
        .{ .mime = content.mime_markdown, .web = "source", .kitty = "source", .plain = "source" },
        .{ .mime = content.mime_plain, .web = "source", .kitty = "source", .plain = "source" },
        .{ .mime = "image/jpeg", .web = "source", .kitty = "image/png", .plain = "none" },
        .{
            .mime = content.mime_html,
            .web = "source",
            .kitty = content.mime_markdown,
            .plain = content.mime_markdown,
        },
        .{ .mime = "application/x-plot", .web = "image/webp", .kitty = "none", .plain = "none" },
        .{ .mime = "application/zip", .web = "none", .kitty = "none", .plain = "none" },
    }) |case| {
        try converters.expect(case.mime, web, case.web);
        try converters.expect(case.mime, kitty, case.kitty);
        try converters.expect(case.mime, plain_tui, case.plain);
    }
}

test "an output in another type than its converter declares is chosen by its own type" {
    var entries = [_]TestConverters.Entry{
        .{ .from = .{ .lang = &.{"dot"} }, .to = content.mime_markdown, .returns = "text/csv" },
        .{ .from = .{ .lang = &.{"dot"} }, .to = "image/png" },
    };
    var converters: TestConverters = undefined;
    try converters.init(testing.io, &entries);
    defer converters.deinit();
    const accept: []const []const u8 = &.{ content.mime_markdown, "image/png", "text/*" };
    try testing.expectEqualStrings("image/png", converters.choose(.{ .lang = "dot" }, accept).converted.mime);
    entries[1].fails = true;
    entries[0].runs = 0;
    try testing.expectEqualStrings("text/csv", converters.choose(.{ .lang = "dot" }, accept).converted.mime);
    try testing.expectEqual(1, entries[0].runs);
}

test "an output that the client prefers to the declared type is used" {
    var entries = [_]TestConverters.Entry{
        .{ .from = .{ .mime = &.{"application/x-plot"} }, .to = "text/csv", .returns = "image/png" },
    };
    var converters: TestConverters = undefined;
    try converters.init(testing.io, &entries);
    defer converters.deinit();
    try converters.expect("application/x-plot", &.{ "image/png", "text/*" }, "image/png");
    try testing.expectEqual(1, entries[0].runs);
}

test "a client without accepted types receives text sources and no conversions" {
    var entries = [_]TestConverters.Entry{
        .{ .from = .{ .mime = &.{"*/*"} }, .to = content.mime_plain },
    };
    var converters: TestConverters = undefined;
    try converters.init(testing.io, &entries);
    defer converters.deinit();
    for ([_][]const u8{ "text/vnd.graphviz", content.mime_markdown, "application/json" }) |mime| {
        try converters.expect(mime, &.{}, "source");
    }
    for ([_][]const u8{
        "image/png",
        content.mime_svg,
        content.mime_html,
        "application/zip",
        "application/pdf",
        "audio/wav",
    }) |mime| {
        try converters.expect(mime, &.{}, "none");
    }
    try testing.expectEqual(0, entries[0].runs);
}

test "a two-hop converter cycle back to the source type is not planned or chosen" {
    var entries = [_]TestConverters.Entry{
        .{ .from = .{ .mime = &.{"text/x-a"} }, .to = "application/x-b" },
        .{ .from = .{ .mime = &.{"application/x-b"} }, .to = "text/x-a" },
    };
    var converters: TestConverters = undefined;
    try converters.init(testing.io, &entries);
    defer converters.deinit();

    try testing.expect(!reaches(converters.reg.converters, "text/x-a", &.{"text/*"}, .wildcard));
    try converters.expect("text/x-a", &.{"text/*"}, "source");
    try testing.expectEqual(0, entries[0].runs);
}

test "a converter returning segments validates block JSON" {
    const Fake = struct {
        const Self = @This();
        payload: []const u8,

        fn convert(
            ctx: ?*anyopaque,
            _: Allocator,
            _: tools.Context.Metadata,
            input: registry.Converter.Input,
            _: ?*const Latch,
            _: *registry.Diagnostics,
        ) anyerror!?registry.Converter.Output {
            const self: *Self = @ptrCast(@alignCast(ctx orelse return null));
            return .{ .mime = input.to, .data = self.payload };
        }
    };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok_json = "{\"text\":\"hello\",\"runs\":[{\"start\":0,\"len\":5,\"style\":{\"bold\":true}}]}";
    var fake: Fake = .{ .payload = ok_json };
    var builder: Registry.Builder = try .init(arena);
    try builder.converter(.{
        .name = "to-segments",
        .ctx = &fake,
        .from = .{ .mime = &.{"text/x-log"} },
        .to = content.mime_segments,
        .convert = Fake.convert,
    });
    const reg = builder.registry();
    var pool: ConverterPool = .init(testing.allocator, testing.io);
    defer pool.deinit();

    const accept: []const []const u8 = &.{ content.mime_segments, "text/*" };
    const req: registry.Converter.Request = .{ .source = .{ .mime = "text/x-log" }, .data = "raw" };
    const valid = pool.choose(arena, &reg, .{}, req, accept, null, null);
    try testing.expectEqualStrings(content.mime_segments, valid.converted.mime);

    fake.payload = "not json";
    const invalid_json = pool.choose(arena, &reg, .{}, req, accept, null, null);
    try testing.expect(invalid_json == .source);

    fake.payload = "{\"text\":\"hi\",\"runs\":[{\"start\":0,\"len\":9}]}";
    const bad_run = pool.choose(arena, &reg, .{}, req, accept, null, null);
    try testing.expect(bad_run == .source);
}

test "a failed conversion falls back to the next choice and does not run again" {
    var entries = [_]TestConverters.Entry{
        .{ .from = .{ .lang = &.{"dot"}, .mime = &.{"text/vnd.graphviz"} }, .to = "application/x-graph" },
        .{ .from = .{ .mime = &.{"application/x-graph"} }, .to = "image/png", .fails = true },
        .{ .from = .{ .mime = &.{"application/x-graph"} }, .to = "image/webp" },
    };
    var converters: TestConverters = undefined;
    try converters.init(testing.io, &entries);
    defer converters.deinit();

    try converters.expect("text/vnd.graphviz", &.{ "image/png", "text/*", "image/*" }, "source");
    try testing.expectEqual(1, entries[1].runs);
    try testing.expectEqual(0, entries[2].runs);

    entries[0].runs = 0;
    const choice = converters.choose(.{ .lang = "dot" }, &.{ "image/png", "text/*", "image/*" });
    try testing.expectEqualStrings("image/webp", choice.converted.mime);
    try testing.expectEqualStrings("PDxhPj4=", choice.converted.value);
    try testing.expectEqual(1, entries[0].runs);
    try testing.expectEqual(2, entries[1].runs);
}
