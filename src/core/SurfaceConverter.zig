//! Content-hash cached asynchronous MIME converter for session surface parts.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const actions = @import("../protocol/actions.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const Journal = @import("../session/Journal.zig");
const registry = @import("../tools/registry.zig");
const Registry = registry.Registry;
const tools = @import("../tools/tools.zig");
const ContentQueue = @import("ContentQueue.zig");
const Core = @import("core.zig").Core;

const SurfaceConverter = @This();

const log = std.log.scoped(.core);

/// Target MIME types produced by automatic surface converters.
pub const display_targets = [_][]const u8{ "image/png", content.mime_markdown };

/// SHA-256 digest of a convertible part's raw payload bytes.
pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

/// Maximum concurrent background surface conversion tasks.
pub const max_in_flight: u32 = 16;

const max_cache_entries: u32 = 64;
const max_cache_bytes: usize = 32 * 1024 * 1024;

/// Wire-ready converted MIME entry stored in the cache.
pub const Cached = struct {
    mime: []const u8,
    value: []const u8,
};

/// Uncached convertible payload discovered in a surface body.
pub const Pending = struct {
    source_mime: []const u8,
    digest: Digest,
    raw_bytes: []const u8,
};

/// Result of preparing a surface body against the conversion cache.
pub const Prepared = struct {
    parts: protocol.Body,
    missing: []const Pending = &.{},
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

const InFlight = struct {
    source_mime: []const u8,
    digest: Digest,
    waiting_surfaces: std.ArrayList([]const u8) = .empty,

    fn addSurface(self: *InFlight, gpa: Allocator, surface_id: []const u8) Allocator.Error!void {
        for (self.waiting_surfaces.items) |existing| {
            if (std.mem.eql(u8, existing, surface_id)) return;
        }
        const copy = try gpa.dupe(u8, surface_id);
        errdefer gpa.free(copy);
        try self.waiting_surfaces.append(gpa, copy);
    }

    fn deinit(self: *InFlight, gpa: Allocator) void {
        gpa.free(self.source_mime);
        freeStringList(gpa, &self.waiting_surfaces);
        self.* = undefined;
    }
};

const Job = struct {
    source_mime: []const u8,
    digest: Digest,
    raw_bytes: []const u8,
    agent_id: []const u8,

    fn create(
        gpa: Allocator,
        source_mime: []const u8,
        digest: Digest,
        raw_bytes: []const u8,
        agent_id: []const u8,
    ) Allocator.Error!*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        const mime_copy = try gpa.dupe(u8, source_mime);
        errdefer gpa.free(mime_copy);
        const raw_copy = try gpa.dupe(u8, raw_bytes);
        errdefer gpa.free(raw_copy);
        const agent_copy: []const u8 = if (agent_id.len > 0) try gpa.dupe(u8, agent_id) else "";
        job.* = .{
            .source_mime = mime_copy,
            .digest = digest,
            .raw_bytes = raw_copy,
            .agent_id = agent_copy,
        };
        return job;
    }

    fn deinit(self: *Job, gpa: Allocator) void {
        gpa.free(self.source_mime);
        gpa.free(self.raw_bytes);
        if (self.agent_id.len > 0) gpa.free(self.agent_id);
        gpa.destroy(self);
    }
};

const State = struct {
    cache: std.ArrayList(CacheEntry) = .empty,
    cache_bytes: usize = 0,
    tick: u64 = 0,
    in_flight: std.ArrayList(InFlight) = .empty,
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

    fn findInFlight(self: *const State, source_mime: []const u8, digest: Digest) ?usize {
        for (self.in_flight.items, 0..) |entry, idx| {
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

pub fn init(gpa: Allocator, io: Io) SurfaceConverter {
    return .{ .gpa = gpa, .io = io };
}

pub fn deinit(self: *SurfaceConverter) void {
    assert(self.state.inner.active == 0);
    assert(self.state.inner.in_flight.items.len == 0);
    for (self.state.inner.cache.items) |entry| entry.deinit(self.gpa);
    self.state.inner.cache.deinit(self.gpa);
    self.state.inner.in_flight.deinit(self.gpa);
    self.* = undefined;
}

/// Reports whether no background conversion tasks are currently running.
pub fn idle(self: *SurfaceConverter) bool {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.active == 0;
}

/// Drops all cached conversions, for example after reloading extension converters.
pub fn clearCache(self: *SurfaceConverter) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    for (state.cache.items) |entry| entry.deinit(self.gpa);
    state.cache.clearRetainingCapacity();
    state.cache_bytes = 0;
}

/// Prevents new background conversion tasks from starting.
pub fn beginStop(self: *SurfaceConverter) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.stopped = true;
}

/// Stops accepting new conversions, cancels in-flight tasks, and waits for them to exit.
pub fn cancelAndJoin(self: *SurfaceConverter) void {
    self.beginStop();
    self.group.cancel(self.io);
    assert(self.idle());
}

/// Reports whether `mime` is rendered natively without conversion.
pub fn isNativeMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or
        std.mem.eql(u8, mime, content.mime_markdown) or
        std.mem.eql(u8, mime, content.mime_mermaid) or
        std.mem.eql(u8, mime, content.mime_plain) or
        std.mem.eql(u8, mime, content.mime_diff) or
        std.mem.startsWith(u8, mime, "application/vnd.jig.");
}

/// Reports whether `bundle` already contains a target MIME representation.
pub fn hasTargetSibling(bundle: content.Bundle) bool {
    for (bundle.entries) |entry| {
        for (display_targets) |target| {
            if (std.mem.eql(u8, entry.mime, target)) return true;
        }
    }
    return false;
}

/// Decodes `entry` into raw bytes for hashing and converter input, or null when unsupported or empty.
pub fn extractRawBytes(arena: Allocator, entry: content.Bundle.Entry) Allocator.Error!?[]const u8 {
    const raw_text = switch (entry.value) {
        .text => |t| t,
        .json => |j| j,
        .segments => return null,
    };
    if (raw_text.len == 0) return null;
    if (!Journal.isBinaryArtifactMime(entry.mime)) return raw_text;
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(raw_text) catch return null;
    if (dec_len == 0) return null;
    const buf = try arena.alloc(u8, dec_len);
    std.base64.standard.Decoder.decode(buf, raw_text) catch return null;
    return buf;
}

/// Computes the SHA-256 content hash of `bytes`.
pub fn sha256(bytes: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

/// Attaches cached conversions to `body` synchronously and returns any uncached items to run asynchronously.
pub fn prepare(
    self: *SurfaceConverter,
    arena: Allocator,
    reg: *const Registry,
    body: protocol.Body,
) Allocator.Error!Prepared {
    if (reg.converters.len == 0 or body.len == 0) return .{ .parts = body };
    var missing: std.ArrayList(Pending) = .empty;
    const res = try self.prepareParts(arena, reg, body, &missing, 0);
    return .{ .parts = res.parts, .missing = missing.items };
}

const PreparedSlice = struct {
    parts: protocol.Body,
    changed: bool,
};

fn prepareParts(
    self: *SurfaceConverter,
    arena: Allocator,
    reg: *const Registry,
    body: protocol.Body,
    missing: *std.ArrayList(Pending),
    depth: usize,
) Allocator.Error!PreparedSlice {
    if (body.len == 0 or depth >= content.max_depth) return .{ .parts = body, .changed = false };
    const hits = try arena.alloc(?Cached, body.len);
    @memset(hits, null);
    const child_slices = try arena.alloc(protocol.Body, body.len);
    var any_change = false;

    for (body, 0..) |part, idx| {
        if (try findConvertibleEntry(arena, reg, part.bundle)) |candidate| {
            if (try self.lookup(arena, candidate.source_mime, candidate.digest)) |cached| {
                hits[idx] = cached;
                any_change = true;
            } else if (!containsPending(missing.items, candidate.source_mime, candidate.digest)) {
                try missing.append(arena, candidate);
            }
        }
        if (part.parts.len > 0) {
            const sub = try self.prepareParts(arena, reg, part.parts, missing, depth + 1);
            child_slices[idx] = sub.parts;
            if (sub.changed) any_change = true;
        } else {
            child_slices[idx] = part.parts;
        }
    }
    if (!any_change) return .{ .parts = body, .changed = false };

    const patched = try arena.alloc(content.Part, body.len);
    for (body, hits, child_slices, patched) |part, maybe_hit, children, *dst| {
        dst.* = part;
        dst.parts = children;
        if (maybe_hit) |hit| {
            dst.bundle = try appendBundleEntry(arena, part.bundle, hit.mime, hit.value);
        }
    }
    return .{ .parts = patched, .changed = true };
}

/// Schedules background conversion tasks for `missing` after `surface_id` has been committed.
pub fn schedule(
    self: *SurfaceConverter,
    core: *Core,
    surface_id: []const u8,
    agent_id: []const u8,
    missing: []const Pending,
) Allocator.Error!void {
    if (missing.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (missing) |item| {
        const late_hit: ?Cached = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            const state = guard.value;
            if (state.stopped) return;
            if (try state.lookupCopy(arena, item.source_mime, item.digest)) |hit| {
                break :blk hit;
            }
            if (state.findInFlight(item.source_mime, item.digest)) |idx| {
                try state.in_flight.items[idx].addSurface(self.gpa, surface_id);
                break :blk null;
            }
            if (state.active >= max_in_flight) break :blk null;

            var flight: InFlight = .{
                .source_mime = try self.gpa.dupe(u8, item.source_mime),
                .digest = item.digest,
            };
            errdefer flight.deinit(self.gpa);
            try flight.addSurface(self.gpa, surface_id);

            const job = try Job.create(self.gpa, item.source_mime, item.digest, item.raw_bytes, agent_id);
            errdefer job.deinit(self.gpa);
            try state.in_flight.append(self.gpa, flight);
            self.group.concurrent(self.io, runJob, .{ self, core, job }) catch {
                var dropped = state.in_flight.pop();
                if (dropped) |*entry| entry.deinit(self.gpa);
                job.deinit(self.gpa);
                break :blk null;
            };
            state.active += 1;
            break :blk null;
        };
        if (late_hit) |hit| {
            core.patchSurfaceConverted(surface_id, item.source_mime, item.digest, hit.mime, hit.value) catch |err| {
                log.warn("cannot patch cached surface conversion for {s}: {t}", .{ surface_id, err });
            };
        }
    }
}

/// Patched body plus pre-order DFS per-part mask of parts that received the converted entry.
pub const PatchedBody = struct {
    parts: protocol.Body,
    patched: []const bool,
};

/// Returns a copy of `body` with `(target_mime, wire_value)` attached to parts matching `(source_mime, digest)`,
/// or null when no part matched.
pub fn patchBody(
    arena: Allocator,
    body: protocol.Body,
    source_mime: []const u8,
    digest: Digest,
    target_mime: []const u8,
    wire_value: []const u8,
) Allocator.Error!?PatchedBody {
    var flags: std.ArrayList(bool) = .empty;
    var matched_any = false;
    const out = try patchParts(arena, body, source_mime, digest, target_mime, wire_value, &flags, &matched_any, 0);
    return if (matched_any) .{ .parts = out, .patched = flags.items } else null;
}

fn patchParts(
    arena: Allocator,
    body: protocol.Body,
    source_mime: []const u8,
    digest: Digest,
    target_mime: []const u8,
    wire_value: []const u8,
    flags: *std.ArrayList(bool),
    matched_any: *bool,
    depth: usize,
) Allocator.Error!protocol.Body {
    if (body.len == 0 or depth >= content.max_depth) return body;
    const out = try arena.alloc(content.Part, body.len);
    for (body, out) |part, *dst| {
        dst.* = part;
        const flag_idx = flags.items.len;
        try flags.append(arena, false);
        if (!hasTargetSibling(part.bundle) and try bundleMatches(arena, part.bundle, source_mime, digest)) {
            dst.bundle = try appendBundleEntry(arena, part.bundle, target_mime, wire_value);
            flags.items[flag_idx] = true;
            matched_any.* = true;
        }
        if (part.parts.len > 0) {
            dst.parts = try patchParts(
                arena,
                part.parts,
                source_mime,
                digest,
                target_mime,
                wire_value,
                flags,
                matched_any,
                depth + 1,
            );
        }
    }
    return out;
}

/// Returns a copy of a cached conversion.
pub fn lookup(
    self: *SurfaceConverter,
    arena: Allocator,
    source_mime: []const u8,
    digest: Digest,
) Allocator.Error!?Cached {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.lookupCopy(arena, source_mime, digest);
}

/// Caches `value` as the conversion of `digest`.
pub fn store(self: *SurfaceConverter, source: []const u8, digest: Digest, value: Cached) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    if (guard.value.stopped) return;
    guard.value.putCache(self.gpa, source, digest, value.mime, value.value) catch |err| {
        log.warn("cannot cache a conversion: {t}", .{err});
    };
}

/// Starts the work of a queued request. Posts `content_ready` to the loop when
/// it ends.
pub fn start(self: *SurfaceConverter, core: *Core, job: *ContentQueue.Job) error{Unavailable}!void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    if (guard.value.stopped) return error.Unavailable;
    self.group.concurrent(self.io, runQueued, .{ self, core, job }) catch return error.Unavailable;
    guard.value.active += 1;
}

fn runQueued(self: *SurfaceConverter, core: *Core, job: *ContentQueue.Job) void {
    if (!core.stopping.isSet()) {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const failed = switch (job.task) {
            .block => |*result| self.runBlock(arena, core, job, result),
            .content => |*task| self.runContent(arena, core, job, task),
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
    self: *SurfaceConverter,
    arena: Allocator,
    core: *Core,
    job: *ContentQueue.Job,
    result: *?[]const u8,
) Allocator.Error!void {
    switch (self.chooseFor(arena, core, job)) {
        .converted => |converted| {
            const made: actions.ConvertResult = .{ .mime = converted.mime, .data = converted.value };
            result.* = try std.json.Stringify.valueAlloc(job.arena.allocator(), made, .{});
        },
        .source, .none => {},
    }
}

fn runContent(
    self: *SurfaceConverter,
    arena: Allocator,
    core: *Core,
    job: *ContentQueue.Job,
    task: *@FieldType(ContentQueue.Job.Task, "content"),
) !void {
    job.request.data = switch (task.source) {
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
            task.converted = true;
            task.result = .{
                .mime = try out.dupe(u8, converted.mime),
                .value = .{ .text = try out.dupe(u8, converted.value) },
                .bytes = sizeOf(converted.mime, converted.value),
            };
        },
        .source => {
            const data = job.request.data;
            const mime = job.request.source.mime;
            const binary = Journal.isBinaryArtifactMime(mime);
            task.result = .{
                .mime = if (job.accept.len > 0) mime else content.mime_plain,
                .value = if (task.source == .json and job.accept.len > 0)
                    .{ .json = try out.dupe(u8, data) }
                else
                    .{ .text = if (binary) try encodeBase64(out, data) else try out.dupe(u8, data) },
                .bytes = data.len,
            };
        },
    }
}

fn chooseFor(self: *SurfaceConverter, arena: Allocator, core: *Core, job: *const ContentQueue.Job) Choice {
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
    self: *SurfaceConverter,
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

/// What `choose` returns for a source with the type `mime`, if every converter
/// succeeds.
pub fn plan(reg: *const Registry, mime: []const u8, accept: []const []const u8) enum { source, convert, none } {
    const accepted = sourceAcceptance(mime, accept);
    if (accepted == .exact) return .source;
    if (reaches(reg.converters, mime, accept, .exact)) return .convert;
    if (accepted == .wildcard) return .source;
    return if (reaches(reg.converters, mime, accept, .wildcard)) .convert else .none;
}

fn reaches(
    converters: []const registry.Converter,
    mime: []const u8,
    accept: []const []const u8,
    level: content.Acceptance,
) bool {
    for (converters) |*entry| {
        if (entry.match(.{ .mime = mime }, &.{}) == null) continue;
        if (content.acceptance(accept, entry.to) == level or leads(converters, entry.to, accept, level)) return true;
    }
    return false;
}

/// Whether a converter accepts `mime` and returns a type that `accept` matches
/// at `level`.
fn leads(
    converters: []const registry.Converter,
    mime: []const u8,
    accept: []const []const u8,
    level: content.Acceptance,
) bool {
    for (converters) |*next| {
        if (content.acceptance(accept, next.to) != level) continue;
        if (next.match(.{ .mime = mime }, &.{}) != null) return true;
    }
    return false;
}

fn isText(mime: []const u8) bool {
    return !Journal.isBinaryArtifactMime(mime) and
        !std.mem.startsWith(u8, mime, "image/") and
        !std.mem.eql(u8, mime, content.mime_html);
}

/// Runs each converter on the source at most once.
const Search = struct {
    pool: *SurfaceConverter,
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
        for (self.converters, 0..) |*entry, index| {
            if (content.acceptance(self.accept, entry.to) == level) continue;
            if (entry.match(self.request.source, &.{}) == null) continue;
            if (!leads(self.converters, entry.to, self.accept, level)) continue;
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
        for (self.converters) |*entry| {
            if (content.acceptance(self.accept, entry.to) != level) continue;
            const output = try self.run(entry, next) orelse continue;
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

fn runJob(self: *SurfaceConverter, core: *Core, job: *Job) void {
    defer job.deinit(self.gpa);
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const converted: ?Cached = if (!core.stopping.isSet())
        self.convertPayload(arena, core, job)
    else
        null;

    var waiting: std.ArrayList([]const u8) = .empty;
    {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        const state = guard.value;
        if (state.findInFlight(job.source_mime, job.digest)) |idx| {
            const removed = state.in_flight.orderedRemove(idx);
            self.gpa.free(removed.source_mime);
            waiting = removed.waiting_surfaces;
        }
        if (converted) |res| {
            if (!state.stopped) {
                state.putCache(self.gpa, job.source_mime, job.digest, res.mime, res.value) catch |err| {
                    log.warn("cannot cache surface conversion for {s}: {t}", .{ job.source_mime, err });
                };
            }
        }
    }
    defer {
        freeStringList(self.gpa, &waiting);
        const became_idle = blk: {
            const guard = self.state.lock(self.io);
            defer guard.unlock(self.io);
            assert(guard.value.active > 0);
            guard.value.active -= 1;
            break :blk guard.value.active == 0;
        };
        if (became_idle and !core.stopping.isSet()) {
            core.notifySurfacesChanged();
        }
    }

    if (converted) |res| {
        if (!core.stopping.isSet()) {
            for (waiting.items) |sid| {
                core.patchSurfaceConverted(sid, job.source_mime, job.digest, res.mime, res.value) catch |err| {
                    log.warn("cannot patch surface conversion for {s}: {t}", .{ sid, err });
                };
            }
        }
    }
}

fn convertPayload(
    self: *SurfaceConverter,
    arena: Allocator,
    core: *Core,
    job: *const Job,
) ?Cached {
    const about = snapshotMetadata(arena, core, job.agent_id);
    const reg = core.currentRegistry();
    const res = reg.convert(
        arena,
        about,
        .{ .source = .{ .mime = job.source_mime }, .data = job.raw_bytes },
        &display_targets,
        &core.stopping,
        core.notifier(),
    ) orelse return null;
    if (std.mem.eql(u8, res.mime, job.source_mime)) return null;
    return self.encode(arena, about, res, &display_targets);
}

/// Reads the bytes of `output`, or returns null when they are not valid for its type.
fn outputBytes(
    self: *SurfaceConverter,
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
    return if (valid) bytes else null;
}

/// Encodes `output` for the wire, or returns null when `accept` has no match for it.
fn encode(
    self: *SurfaceConverter,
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

fn findConvertibleEntry(
    arena: Allocator,
    reg: *const Registry,
    bundle: content.Bundle,
) Allocator.Error!?Pending {
    if (hasTargetSibling(bundle)) return null;
    for (bundle.entries) |entry| {
        if (isNativeMime(entry.mime)) continue;
        if (!reg.hasConverter(.{ .mime = entry.mime }, &display_targets)) continue;
        const raw_bytes = (try extractRawBytes(arena, entry)) orelse continue;
        return .{
            .source_mime = entry.mime,
            .digest = sha256(raw_bytes),
            .raw_bytes = raw_bytes,
        };
    }
    return null;
}

fn bundleMatches(
    arena: Allocator,
    bundle: content.Bundle,
    source_mime: []const u8,
    digest: Digest,
) Allocator.Error!bool {
    for (bundle.entries) |entry| {
        if (!std.mem.eql(u8, entry.mime, source_mime)) continue;
        const raw_bytes = (try extractRawBytes(arena, entry)) orelse continue;
        const actual = sha256(raw_bytes);
        if (std.mem.eql(u8, &actual, &digest)) return true;
    }
    return false;
}

/// Reports whether `mime` is one of `display_targets`.
pub fn isDisplayTarget(mime: []const u8) bool {
    for (display_targets) |target| {
        if (std.mem.eql(u8, mime, target)) return true;
    }
    return false;
}

fn appendBundleEntry(
    arena: Allocator,
    bundle: content.Bundle,
    mime: []const u8,
    value: []const u8,
) Allocator.Error!content.Bundle {
    if (bundle.get(mime) != null) return bundle;
    const entries = try arena.alloc(content.Bundle.Entry, bundle.entries.len + 1);
    @memcpy(entries[0..bundle.entries.len], bundle.entries);
    entries[bundle.entries.len] = .{ .mime = mime, .value = .{ .text = value } };
    return .{ .entries = entries };
}

fn containsPending(items: []const Pending, source_mime: []const u8, digest: Digest) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.source_mime, source_mime) and std.mem.eql(u8, &item.digest, &digest)) {
            return true;
        }
    }
    return false;
}

fn freeStringList(gpa: Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |item| gpa.free(item);
    list.deinit(gpa);
}

const testing = std.testing;

test "SurfaceConverter classifies native MIME types, target siblings, and patches matching parts" {
    try testing.expect(isNativeMime("image/png"));
    try testing.expect(isNativeMime(content.mime_markdown));
    try testing.expect(isNativeMime(content.mime_mermaid));
    try testing.expect(isNativeMime(content.mime_plain));
    try testing.expect(isNativeMime(content.mime_diff));
    try testing.expect(isNativeMime(content.mime_segments));
    try testing.expect(isNativeMime("application/vnd.jig.custom+json"));
    try testing.expect(!isNativeMime(content.mime_svg));
    try testing.expect(!isNativeMime(content.mime_html));
    try testing.expect(!isNativeMime("image/webp"));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const svg_a = "<svg id=\"a\"/>";
    const svg_b = "<svg id=\"b\"/>";
    const body = [_]content.Part{
        .{ .bundle = .{ .entries = &.{
            .{ .mime = content.mime_svg, .value = .{ .text = svg_a } },
            .{ .mime = content.mime_plain, .value = .{ .text = "A" } },
        } } },
        .{ .bundle = .{ .entries = &.{
            .{ .mime = content.mime_svg, .value = .{ .text = svg_a } },
            .{ .mime = "image/png", .value = .{ .text = "already" } },
        } } },
        .{ .bundle = .{ .entries = &.{
            .{ .mime = content.mime_svg, .value = .{ .text = svg_b } },
        } } },
    };

    try testing.expect(!hasTargetSibling(body[0].bundle));
    try testing.expect(hasTargetSibling(body[1].bundle));

    const patched = (try patchBody(arena, &body, content.mime_svg, sha256(svg_a), "image/png", "NEWPNG")).?;
    try testing.expect(patched.patched[0]);
    try testing.expect(!patched.patched[1]);
    try testing.expect(!patched.patched[2]);
    try testing.expectEqualStrings("NEWPNG", patched.parts[0].bundle.get("image/png").?.text);
    try testing.expectEqualStrings("already", patched.parts[1].bundle.get("image/png").?.text);
    try testing.expectEqual(@as(?content.Bundle.Value, null), patched.parts[2].bundle.get("image/png"));
    try testing.expectEqual(
        @as(?PatchedBody, null),
        try patchBody(arena, patched.parts, content.mime_svg, sha256(svg_a), "image/png", "DUP"),
    );

    try testing.expect(isDisplayTarget("image/png"));
    try testing.expect(isDisplayTarget(content.mime_markdown));
    try testing.expect(!isDisplayTarget(content.mime_html));
    const dedup = try appendBundleEntry(arena, patched.parts[0].bundle, "image/png", "IGNORED");
    try testing.expectEqual(patched.parts[0].bundle.entries.len, dedup.entries.len);
    try testing.expectEqualStrings("NEWPNG", dedup.get("image/png").?.text);
}

test "SurfaceConverter cache evicts by byte budget, rejects oversized entries, and clears cleanly" {
    var converter: SurfaceConverter = .init(testing.allocator, testing.io);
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

test "SurfaceConverter cache evicts least-recently-used entries at max_cache_entries" {
    var converter: SurfaceConverter = .init(testing.allocator, testing.io);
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

test "SurfaceConverter prepare and patchBody traverse nested Part.parts" {
    var converter: SurfaceConverter = .init(testing.allocator, testing.io);
    defer converter.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const svg_cached = "<svg id=\"cached\"/>";
    const svg_missing = "<svg id=\"missing\"/>";
    {
        const guard = converter.state.lock(testing.io);
        defer guard.unlock(testing.io);
        try guard.value.putCache(
            testing.allocator,
            content.mime_svg,
            sha256(svg_cached),
            "image/png",
            "CACHEDPNG",
        );
    }

    const DummyConverter = struct {
        fn run(
            _: ?*anyopaque,
            _: Allocator,
            _: tools.Context.Metadata,
            _: registry.Converter.Input,
            _: ?*const Latch,
            _: *registry.Diagnostics,
        ) anyerror!?registry.Converter.Output {
            return null;
        }
    };
    var builder: Registry.Builder = try .init(arena);
    try builder.converter(.{
        .name = "svg-to-png",
        .from = .{ .mime = &.{content.mime_svg} },
        .to = "image/png",
        .convert = DummyConverter.run,
    });
    const reg = builder.registry();

    const nested_body = [_]content.Part{.{
        .title = .{ .text = "Group" },
        .parts = &.{
            .{
                .title = .{ .text = "Cached child" },
                .bundle = .{ .entries = &.{
                    .{ .mime = content.mime_svg, .value = .{ .text = svg_cached } },
                } },
            },
            .{
                .title = .{ .text = "Missing child" },
                .bundle = .{ .entries = &.{
                    .{ .mime = content.mime_svg, .value = .{ .text = svg_missing } },
                } },
            },
        },
    }};

    const prep = try converter.prepare(arena, &reg, &nested_body);
    try testing.expectEqual(@as(usize, 1), prep.missing.len);
    try testing.expectEqualStrings(svg_missing, prep.missing[0].raw_bytes);
    try testing.expectEqualStrings("CACHEDPNG", prep.parts[0].parts[0].bundle.get("image/png").?.text);
    try testing.expectEqual(@as(?content.Bundle.Value, null), prep.parts[0].parts[1].bundle.get("image/png"));

    const patched = (try patchBody(
        arena,
        prep.parts,
        content.mime_svg,
        sha256(svg_missing),
        "image/png",
        "PATCHEDPNG",
    )).?;
    try testing.expectEqualSlices(bool, &.{ false, false, true }, patched.patched);
    try testing.expectEqualStrings("PATCHEDPNG", patched.parts[0].parts[1].bundle.get("image/png").?.text);
}

const TestConverters = struct {
    arena_state: std.heap.ArenaAllocator,
    pool: SurfaceConverter,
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
    for ([_][]const u8{ "image/png", content.mime_svg, content.mime_html }) |mime| {
        try converters.expect(mime, &.{}, "none");
    }
    try testing.expectEqual(0, entries[0].runs);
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
