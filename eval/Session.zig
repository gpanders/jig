const std = @import("std");
const testing = std.testing;

const Journal = @import("../src/session/Journal.zig");

const Session = @This();

test "load snapshots an exclusively locked live journal without blocking" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.Io.Dir.path.join(arena, &.{ dir_path, "live.jsonl" });

    var writer = try std.Io.Dir.cwd().createFile(testing.io, path, .{
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    defer writer.close(testing.io);
    try testing.expectError(
        error.WouldBlock,
        std.Io.Dir.cwd().openFile(testing.io, path, .{ .lock = .shared, .lock_nonblocking = true }),
    );
    try writer.writeStreamingAll(
        testing.io,
        "{\"type\":\"session\",\"version\":1,\"id\":\"live\",\"cwd\":\"/tmp\",\"time\":1}\n" ++
            "{\"type\":\"assistant\",\"id\":0,\"parent\":null,\"time\":2," ++
            "\"model\":\"m\",\"text\":\"ok\",\"calls\":[]}\n" ++
            "{\"type\":\"user\",\"id\":1",
    );

    const session = try load(arena, testing.io, path);
    try testing.expectEqualStrings("live", session.id);
    try testing.expectEqual(1, session.steps.len);
    try testing.expect(session.partial);
}

test "normalize distinguishes missing usage, zero tokens and background launches" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(arena, testing.io, "/tmp");
    defer journal.close();
    _ = try journal.assistant("a", .{ .text = "hi", .tool_calls = &.{} }, &.{}, 1);
    try journal.writeUsage("p/a", .{}, true, 0);
    _ = try journal.assistant("a", .{ .text = "", .tool_calls = &.{
        .{ .id = "c", .name = "bash", .args_json = "{}" },
    } }, &.{null}, 2);
    try journal.usage("aux", .{ .input = 42 });
    _ = try journal.toolCallRecord(&.{
        .call_id = "n",
        .parent_call_id = "c",
        .name = "api__get",
        .args = "{}",
        .shown = .nothing,
        .time = 2,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "n",
        .parent_call_id = "c",
        .is_error = true,
        .time = 2,
    });
    _ = try journal.toolResultWithArtifacts("c", false, .{}, &.{}, &.{}, 3, 12, "{\"job\":7}");
    const ended = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 5,
        .name = "job_end",
        .text = "job 7 (bash) completed after 1.0s",
        .visibility = .agent,
        .origin = .jig,
    }, 5);
    const session = try normalize(arena, try Journal.read(arena, try journal.snapshot(arena)));
    try testing.expectEqual(ended, session.calls[0].completion.?);
    try testing.expect(session.steps[0].tokens == null);
    try testing.expectEqual(0, session.steps[1].tokens.?);
    try testing.expectEqualStrings("c", session.calls[1].parent.?);
    try testing.expect(session.calls[0].facts.recorded);
    try testing.expectEqual(7, session.calls[0].facts.job.?);
    try testing.expectEqual(false, session.calls[0].failed.?);
}

const Allocator = std.mem.Allocator;
pub const Str = []const u8;
const eql = std.mem.eql;

id: Str = "",
project: Str = "",
meta: Journal.AgentMeta = .{},
revision: Str = "",
config: Str = "",
steps: []const Step = &.{},
calls: []const Call = &.{},
compactions: []const u32 = &.{},
partial: bool = false,
usage: []const Journal.Usage = &.{},
posts: []const Journal.Post = &.{},

pub const Step = struct {
    id: u32,
    model: Str,
    time: i64,
    tokens: ?u64 = null,
    cost_usd: ?f64 = null,
    count: u32 = 0,
    text: Str = "",
    thinking: Str = "",
};

pub const Facts = struct {
    recorded: bool = false,
    id: Str = "",
    job: ?u64 = null,
    code: ?i32 = null,
    last: ?u64 = null,
    truncated: ?bool = null,
    killed: ?enum { timed_out, aborted, stopped } = null,
    signal: ?u32 = null,
};

pub const Call = struct {
    id: Str,
    name: Str,
    step: u32,
    time: ?i64 = null,
    parent: ?Str = null,
    result: ?u32 = null,
    args: Str = "",
    input: Args = .{},
    parsed: bool = false,
    text: Str = "",
    failed: ?bool = null,
    elapsed_ms: ?u64 = null,
    facts: Facts = .{},
    completion: ?u32 = null,

    pub fn is(self: Call, name: Str) bool {
        return eql(u8, self.name, name);
    }

    pub fn isUi(self: Call) bool {
        return self.is("status") or self.is("notify");
    }
};

pub fn isJournal(path: Str) bool {
    return std.mem.endsWith(u8, path, ".jsonl") or std.mem.endsWith(u8, path, ".jsonl.gz");
}

pub fn load(arena: Allocator, io: std.Io, path: Str) !Session {
    if (!isJournal(path)) return error.NotJournal;
    const gz = std.mem.endsWith(u8, path, ".jsonl.gz");
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const raw = if (gz)
        try Journal.readGzipFile(arena, io, file)
    else
        try Journal.readFileSnapshot(arena, io, file, 1 << 30);
    const journal = try Journal.read(arena, raw);
    var session = try normalize(arena, journal);
    session.partial = journal.valid_len != raw.len;
    return session;
}

/// Loads the journal of the session `id` from somewhere below `root`.
pub fn find(arena: Allocator, io: std.Io, root: Str, id: Str) !Session {
    return load(arena, io, try findPath(arena, io, root, id));
}

pub fn findPath(arena: Allocator, io: std.Io, root: Str, id: Str) !Str {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !isJournal(entry.path) or !std.mem.startsWith(u8, entry.basename, id)) continue;
        return std.Io.Dir.path.join(arena, &.{ root, entry.path });
    }
    return error.NoJournal;
}

pub fn normalize(arena: Allocator, file: Journal.File) !Session {
    var out: Session = .{ .id = file.id, .project = file.header_cwd, .meta = file.meta };
    var steps: std.ArrayList(Step) = .empty;
    var calls: std.ArrayList(Call) = .empty;
    var compactions: std.ArrayList(u32) = .empty;
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    const IdQueue = struct { head: u32, tail: u32 };
    var pending: std.StringHashMapUnmanaged(IdQueue) = .empty;
    var next_pending: std.ArrayList(?u32) = .empty;
    var usages: std.ArrayList(Journal.Usage) = .empty;
    var posts: std.ArrayList(Journal.Post) = .empty;
    var request: ?Journal.Usage = null;
    for (file.path) |entry| switch (entry) {
        .usage => |usage| {
            try usages.append(arena, usage);
            if (usage.source == .step) {
                if (request) |*pending_req| addUsage(pending_req, usage) else request = usage;
            }
        },
        .compaction => {
            request = null;
            try compactions.append(arena, @intCast(steps.items.len));
        },
        .user, .restart => request = null,
        .post => |entry_post| try posts.append(arena, entry_post),
        .assistant => |reply| {
            const index: u32 = @intCast(steps.items.len);
            try steps.append(arena, .{
                .id = reply.id,
                .time = reply.time,
                .model = if (request) |u| u.model else reply.model,
                .cost_usd = if (request) |u| u.cost_usd else null,
                .tokens = if (request) |u| Journal.tokens(u).total() else null,
                .count = @intCast(reply.calls.len),
                .text = reply.text,
                .thinking = reply.thinking,
            });
            request = null;
            for (reply.calls) |call| {
                const idx: u32 = @intCast(calls.items.len);
                try ids.put(arena, call.id, idx);
                try next_pending.append(arena, null);
                const q = try pending.getOrPut(arena, call.id);
                if (q.found_existing) {
                    next_pending.items[q.value_ptr.tail] = idx;
                    q.value_ptr.tail = idx;
                } else {
                    q.value_ptr.* = .{ .head = idx, .tail = idx };
                }
                try calls.append(arena, .{
                    .step = index,
                    .time = reply.time,
                    .id = call.id,
                    .name = call.name,
                    .args = call.args,
                });
            }
        },
        .tool_call => |c| {
            const step = if (c.parent_call_id) |parent_id|
                calls.items[ids.get(parent_id) orelse continue].step
            else if (steps.items.len > 0)
                @as(u32, @intCast(steps.items.len - 1))
            else
                continue;
            const idx: u32 = @intCast(calls.items.len);
            try ids.put(arena, c.call_id, idx);
            try next_pending.append(arena, null);
            const q = try pending.getOrPut(arena, c.call_id);
            if (q.found_existing) {
                next_pending.items[q.value_ptr.tail] = idx;
                q.value_ptr.tail = idx;
            } else {
                q.value_ptr.* = .{ .head = idx, .tail = idx };
            }
            try calls.append(arena, .{
                .step = step,
                .time = c.time,
                .id = c.call_id,
                .name = c.name,
                .args = c.args,
                .parent = c.parent_call_id,
            });
        },
        .tool_result => |r| {
            const idx = blk: {
                if (pending.getPtr(r.call_id)) |q| {
                    const head = q.head;
                    if (next_pending.items[head]) |nxt| {
                        q.head = nxt;
                    } else {
                        _ = pending.remove(r.call_id);
                    }
                    break :blk head;
                }
                break :blk ids.get(r.call_id) orelse continue;
            };
            const call = &calls.items[idx];
            call.failed = r.is_error;
            call.result = r.id;
            call.elapsed_ms = r.elapsed_ms;
            call.text = if (r.result == null)
                try bodyText(arena, r.parts)
            else
                (try Journal.projectToolResultForModel(arena, null, &r)).text;
            const details = r.detailsText();
            if (details.len > 0) call.facts = parseFacts(arena, details);
        },
        else => {},
    };
    for (calls.items) |*call| {
        if (call.args.len == 0) continue;
        call.input = std.json.parseFromSliceLeaky(Args, arena, call.args, .{
            .ignore_unknown_fields = true,
        }) catch continue;
        call.parsed = true;
    }
    out.steps = steps.items;
    out.calls = calls.items;
    out.compactions = compactions.items;
    out.usage = usages.items;
    out.posts = posts.items;
    try supplement(arena, &out, file.path, calls.items, ids);
    return out;
}

fn addUsage(total: *Journal.Usage, usage: Journal.Usage) void {
    total.input +|= usage.input;
    total.output +|= usage.output;
    total.cache_read +|= usage.cache_read;
    total.cache_write +|= usage.cache_write;
    total.model = usage.model;
    if (usage.cost_usd) |cost| {
        total.cost_usd = (total.cost_usd orelse 0) + cost;
    }
}

fn stripPrefix(raw: Str, prefix: Str) ?Str {
    if (prefix.len == 0 or raw.len <= prefix.len) return null;
    if (!std.mem.startsWith(u8, raw, prefix) or raw[prefix.len] != '/') return null;
    return raw[prefix.len + 1 ..];
}

fn bodyText(arena: Allocator, parts: anytype) !Str {
    var text: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        try text.appendSlice(arena, part.bundle.plainText());
    }
    return text.items;
}

fn parseFacts(arena: Allocator, raw: Str) Facts {
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    var facts = std.json.parseFromSliceLeaky(Facts, arena, raw, opts) catch return .{};
    facts.recorded = true;
    return facts;
}

fn supplement(
    arena: Allocator,
    out: *Session,
    path: []const Journal.Record,
    calls: []Call,
    ids: std.StringHashMapUnmanaged(u32),
) !void {
    var jobs: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    for (calls, 0..) |call, i| {
        if (call.facts.job) |job| {
            if (!std.mem.startsWith(u8, call.name, "job__")) try jobs.put(arena, job, @intCast(i));
        }
    }
    for (path) |entry| {
        const name: Str, const data: Str = switch (entry) {
            .post => |post| .{
                post.name,
                if (post.result) |result|
                    if (result.details) |details| details.written() else continue
                else
                    post.data orelse continue,
            },
            else => continue,
        };
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        if (eql(u8, name, "eval.context")) {
            const Context = struct { revision: Str = "", config: Str = "" };
            const ctx = std.json.parseFromSliceLeaky(Context, arena, data, opts) catch continue;
            out.revision = ctx.revision;
            out.config = ctx.config;
        }
        if (!eql(u8, name, "eval.result")) continue;
        var facts = std.json.parseFromSliceLeaky(Facts, arena, data, opts) catch continue;
        facts.recorded = true;
        const index = ids.get(facts.id) orelse blk: {
            if (out.meta.parent) |parent| {
                const agent_id = try arena.print("{s}/{s}", .{ parent, out.id });
                if (stripPrefix(facts.id, agent_id)) |rest| {
                    if (ids.get(rest)) |found| break :blk found;
                }
                if (stripPrefix(facts.id, parent)) |rest| {
                    if (ids.get(rest)) |found| break :blk found;
                }
            }
            if (stripPrefix(facts.id, out.id)) |rest| {
                if (ids.get(rest)) |found| break :blk found;
            }
            continue;
        };
        if (!calls[index].facts.recorded) calls[index].facts = facts;
        if (calls[index].facts.job) |job| {
            if (!std.mem.startsWith(u8, calls[index].name, "job__")) try jobs.put(arena, job, index);
        }
    }
    for (path) |entry| {
        const end: JobEnd = switch (entry) {
            .event => |event| .{ .id = event.id, .text = event.text, .tool = event.source },
            .post => |post| if (post.origin == .jig and eql(u8, post.name, "job_end"))
                .{ .id = post.id, .text = post.text }
            else
                continue,
            else => continue,
        };
        if (!std.mem.startsWith(u8, end.text, "job ")) continue;
        var words = std.mem.tokenizeScalar(u8, end.text[4..], ' ');
        const job = std.fmt.parseInt(u64, words.next() orelse continue, 10) catch continue;
        if (jobs.get(job)) |index| {
            const call = &calls[index];
            if (end.tool) |tool| if (!call.is(tool)) continue;
            if (end.id > (call.result orelse continue)) call.completion = end.id;
        }
    }
}

const JobEnd = struct {
    id: u32,
    text: Str,
    tool: ?Str = null,
};

test "normalize reads text and details from both result formats" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(arena, testing.io, "/tmp");
    defer journal.close();
    _ = try journal.assistant("a", .{ .text = "", .tool_calls = &.{
        .{ .id = "old", .name = "bash", .args_json = "{}" },
        .{ .id = "new", .name = "bash", .args_json = "{}" },
    } }, &.{}, 1);
    _ = try journal.toolResultRecord(&.{
        .call_id = "old",
        .is_error = false,
        .parts = &.{.{ .bundle = .{ .entries = &.{.{ .mime = "text/plain", .value = .{ .text = "out" } }} } }},
        .details = "{\"code\":3}",
        .time = 2,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "new",
        .is_error = false,
        .result = .{ .content = .{ .text = "out" }, .details = .{ .text = "{\"code\":3}" } },
        .time = 2,
    });
    const session = try normalize(arena, try Journal.read(arena, try journal.snapshot(arena)));
    for (session.calls) |call| {
        try testing.expectEqualStrings("out", call.text);
        try testing.expectEqual(3, call.facts.code.?);
    }
}

test "load reads active and compressed journals of both versions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const id = "20261231T205726-ab574653";
    const compressed = "test/fixtures/journal-v1/" ++ id ++ ".jsonl.gz";
    const active = try std.Io.Dir.path.join(arena, &.{ root, id ++ ".jsonl" });
    {
        const file = try std.Io.Dir.cwd().openFile(io, compressed, .{});
        defer file.close(io);
        const text = try Journal.readGzipFile(arena, io, file);
        try tmp.dir.writeFile(io, .{ .sub_path = id ++ ".jsonl", .data = text });
    }
    const expected = try load(arena, io, compressed);
    try testing.expect(expected.steps.len > 0);
    try testing.expectEqualDeep(expected, try load(arena, io, active));
    {
        var journal: Journal = undefined;
        const loaded = try journal.open(testing.allocator, io, tmp.dir, id, null);
        defer loaded.deinit(testing.allocator);
        defer journal.close();
        _ = try journal.assistant("m", .{ .text = "", .tool_calls = &.{
            .{ .id = "new", .name = "read", .args_json = "{}" },
        } }, &.{null}, 1);
        _ = try journal.toolResultRecord(&.{
            .call_id = "new",
            .is_error = false,
            .result = .{ .content = .{ .text = "new" } },
            .time = 1,
        });
    }
    const upgraded = try load(arena, io, active);
    try testing.expectEqual(expected.steps.len + 1, upgraded.steps.len);
    try Journal.compressSession(testing.allocator, io, tmp.dir, id);
    const upgraded_gz = try std.Io.Dir.path.join(arena, &.{ root, id ++ ".jsonl.gz" });
    try testing.expectEqualDeep(upgraded, try load(arena, io, upgraded_gz));
}

test "normalize retains legacy counts without attributing a request" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const text =
        \\{"type":"session","version":1,"id":"x","cwd":"x","time":0}
        \\{"type":"usage","id":0,"parent":null,"time":2,"model":"m","input":1,"output":2,"cache_read":0,"cache_write":0}
        \\{"type":"assistant","id":1,"parent":0,"time":1,"model":"m","text":"hi"}
        \\
    ;
    const file = try Journal.read(arena, text);
    try testing.expectEqual(1, file.last_request.?.input);
    const session = try normalize(arena, file);
    try testing.expect(session.steps[0].tokens == null);
}

pub const Args = struct {
    background: bool = false,
    path: Str = "",
    command: Str = "",
    cwd: ?Str = null,
    offset: u64 = 1,
    limit: ?u64 = null,
    script: Str = "",
    edits: []const std.json.Value = &.{},
    job: ?u64 = null,
    id: ?u64 = null,
    timeout: ?u64 = null,
};

test "normalize reads eval.context from both post formats" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const data = "{\"revision\":\"A\",\"config\":\"small\"}";
    for ([_]bool{ false, true }) |shared| {
        var session: Session = .{ .id = "s" };
        try supplement(memory.allocator(), &session, &.{.{ .post = .{
            .id = 1,
            .parent = null,
            .time = 1,
            .name = "eval.context",
            .data = if (shared) null else data,
            .result = if (shared) .{ .details = .{ .text = data } } else null,
        } }}, &.{}, .empty);
        try testing.expectEqualStrings("A", session.revision);
        try testing.expectEqualStrings("small", session.config);
    }
}

test "normalize matches child script projections with scoped IDs" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var calls = [_]Call{.{ .name = "read", .id = "c/1", .parent = "c", .step = 0 }};
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    try ids.put(a, "c/1", 0);
    var session: Session = .{ .id = "s/1", .meta = .{ .parent = "s" } };
    try supplement(a, &session, &.{.{ .post = .{
        .id = 4,
        .parent = 3,
        .time = 10,
        .name = "eval.result",
        .result = .{ .details = .{ .text = "{\"id\":\"s/1/c/1\",\"last\":5}" } },
    } }}, &calls, ids);
    try testing.expectEqual(5, calls[0].facts.last);
}

test "normalize matches reused nested call_ids FIFO and tracks compactions and call times" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const text =
        "{\"type\":\"session\",\"version\":1,\"id\":\"s\",\"cwd\":\"/tmp\",\"time\":0}\n" ++
        "{\"type\":\"assistant\",\"id\":0,\"parent\":null,\"time\":100,\"model\":\"m\"," ++
        "\"text\":\"\",\"calls\":[{\"id\":\"p1\",\"name\":\"lua\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"tool_call\",\"id\":1,\"parent\":0,\"time\":110,\"call_id\":\"p1/1\"," ++
        "\"parent_call_id\":\"p1\",\"name\":\"svc__fetch\",\"args\":\"{}\"}\n" ++
        "{\"type\":\"tool_call\",\"id\":2,\"parent\":1,\"time\":120,\"call_id\":\"p1/1\"," ++
        "\"parent_call_id\":\"p1\",\"name\":\"svc__fetch\",\"args\":\"{}\"}\n" ++
        "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":130,\"call_id\":\"p1/1\"," ++
        "\"parent_call_id\":\"p1\",\"is_error\":true,\"parts\":[{\"bundle\":{\"text/plain\":\"first err\"}}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":140,\"call_id\":\"p1/1\"," ++
        "\"parent_call_id\":\"p1\",\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"second ok\"}}]}\n" ++
        "{\"type\":\"compaction\",\"id\":5,\"parent\":4,\"time\":150,\"summary\":\"compacted\"," ++
        "\"kept\":1,\"tokens_before\":100,\"tokens_after\":20,\"model\":\"m\"}\n" ++
        "{\"type\":\"assistant\",\"id\":6,\"parent\":5,\"time\":200,\"model\":\"m\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"j1\",\"name\":\"job__output\",\"args\":\"{\\\"id\\\":7,\\\"timeout\\\":5}\"}]}\n";
    const session = try normalize(a, try Journal.read(a, text));
    try testing.expectEqual(4, session.calls.len);
    try testing.expectEqual(true, session.calls[1].failed.?);
    try testing.expectEqualStrings("first err", session.calls[1].text);
    try testing.expectEqual(110, session.calls[1].time.?);
    try testing.expectEqual(false, session.calls[2].failed.?);
    try testing.expectEqualStrings("second ok", session.calls[2].text);
    try testing.expectEqual(120, session.calls[2].time.?);
    try testing.expectEqual(1, session.compactions.len);
    try testing.expectEqual(1, session.compactions[0]);
    try testing.expectEqual(7, session.calls[3].input.id.?);
    try testing.expectEqual(5, session.calls[3].input.timeout.?);
}

test "normalize matches scoped projections in a child journal with a numeric header id" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var calls = [_]Call{.{ .name = "read", .id = "c/1", .parent = "c", .step = 0 }};
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    try ids.put(a, "c/1", 0);
    var session: Session = .{ .id = "1", .meta = .{ .parent = "s" } };
    try supplement(a, &session, &.{.{ .post = .{
        .type = "post",
        .id = 4,
        .parent = 3,
        .time = 10,
        .name = "eval.result",
        .data = "{\"id\":\"s/1/c/1\",\"last\":6}",
    } }}, &calls, ids);
    try testing.expectEqual(6, calls[0].facts.last);
}

test "normalize sums step usage across retries and keeps auxiliary usage out of steps" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(arena, testing.io, "/tmp");
    defer journal.close();
    try journal.writeUsage("p/m", .{ .input = 10, .output = 2 }, true, 0.25);
    try journal.writeUsage("p/m", .{ .input = 20, .output = 3 }, true, 0.5);
    try journal.usage("aux", .{ .input = 7 });
    _ = try journal.assistant("a", .{ .text = "hi", .tool_calls = &.{} }, &.{}, 1);
    const session = try normalize(arena, try Journal.read(arena, try journal.snapshot(arena)));
    try testing.expectEqual(3, session.usage.len);
    try testing.expectEqual(@as(?u64, 35), session.steps[0].tokens);
    try testing.expectEqual(@as(?f64, 0.75), session.steps[0].cost_usd);
}

test "normalize reads native args and details from child tool_call and tool_result records" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(arena, testing.io, "/tmp");
    defer journal.close();
    _ = try journal.assistant("m", .{
        .text = "",
        .tool_calls = &.{.{ .id = "c1", .name = "lua", .args_json = "{}" }},
    }, &.{.nothing}, 1);
    _ = try journal.toolCallRecord(&.{
        .call_id = "c1/1",
        .parent_call_id = "c1",
        .name = "read",
        .args = "{\"path\":\"a.zig\",\"offset\":1}",
        .shown = .nothing,
        .time = 2,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1/1",
        .parent_call_id = "c1",
        .is_error = false,
        .time = 2,
        .elapsed_ms = 5,
        .details = "{\"offset\":1,\"last\":10,\"truncated\":true}",
    });
    _ = try journal.toolResultWithArtifacts("c1", false, .{}, &.{}, &.{}, 3, 9, "");
    const session = try normalize(arena, try Journal.read(arena, try journal.snapshot(arena)));
    try testing.expectEqual(2, session.calls.len);
    try testing.expectEqualStrings("c1", session.calls[1].parent.?);
    try testing.expect(session.calls[1].parsed);
    try testing.expectEqualStrings("a.zig", session.calls[1].input.path);
    try testing.expect(session.calls[1].facts.recorded);
    try testing.expectEqual(@as(?u64, 10), session.calls[1].facts.last);
    try testing.expectEqual(@as(?bool, true), session.calls[1].facts.truncated);
}
