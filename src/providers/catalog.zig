//! Remote model catalogs fetched from providers and cached locally on disk.

const std = @import("std");
const config = @import("config.zig");
const http_client = @import("../net/http.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The largest body that jig takes.
pub const max_bytes = 16 * 1024 * 1024;

/// The most models that jig takes from one catalog.
pub const max_models = 4096;

/// Where the copy of the catalog of `provider` is kept.
pub fn cachePath(
    arena: Allocator,
    env: *const std.process.Environ.Map,
    provider: []const u8,
) error{ OutOfMemory, NoHome }![]const u8 {
    const name = try arena.print("{s}.json", .{provider});
    if (env.get("XDG_CACHE_HOME")) |home| if (home.len > 0) {
        return Io.Dir.path.join(arena, &.{ home, "jig", "catalogs", name });
    };
    const home = env.get("HOME") orelse return error.NoHome;
    return Io.Dir.path.join(arena, &.{ home, ".cache", "jig", "catalogs", name });
}

pub const Cached = struct {
    body: []const u8,
    /// ETag returned by the server for this catalog response.
    etag: ?[]const u8 = null,
};

/// The copy at `path`. Null when there is none or it cannot be read.
pub fn load(arena: Allocator, io: Io, path: []const u8) error{OutOfMemory}!?Cached {
    const cwd = Io.Dir.cwd();
    const body = cwd.readFileAlloc(io, path, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const etag_path = try etagPath(arena, path);
    const etag = cwd.readFileAlloc(io, etag_path, arena, .limited(1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return .{ .body = body, .etag = etag };
}

/// Keeps `cached` at `path`. A reader gets the old copy or the new one.
pub fn save(arena: Allocator, io: Io, path: []const u8, cached: Cached) !void {
    const cwd = Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, Io.Dir.path.dirname(path) orelse ".", .default_dir);
    try writeAtomic(io, path, cached.body);
    // An old tag with a new body only costs one more download.
    const etag_path = try etagPath(arena, path);
    if (cached.etag) |etag| try writeAtomic(
        io,
        etag_path,
        etag,
    ) else cwd.deleteFile(io, etag_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn writeAtomic(io: Io, path: []const u8, bytes: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn etagPath(arena: Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    const stem = path[0 .. path.len - Io.Dir.path.extension(path).len];
    return arena.print("{s}.etag", .{stem});
}

/// Receives how much of the body arrived, in whole percents, each time that
/// number grows. Only for a body whose length the server sent.
pub const Progress = struct {
    ctx: *anyopaque,
    report: *const fn (ctx: *anyopaque, percent: u8) void,
};

pub const Fetched = union(enum) {
    /// The copy with the tag that was sent is current.
    not_modified,
    new: Cached,
};

pub const FetchError = error{ Failed, OutOfMemory, Canceled };

/// Asks for the catalog, with `etag` as the tag of the copy that jig has.
/// The body lives in `arena`. With `error.Failed`, `reason` describes the failure.
pub fn fetch(
    client: *http_client.Client,
    arena: Allocator,
    io: Io,
    request: config.Provider.CatalogRequest,
    etag: ?[]const u8,
    progress: ?Progress,
    timeout: Io.Duration,
    reason: *[]const u8,
) FetchError!Fetched {
    const Done = union(enum) {
        reply: FetchError!Fetched,
        timeout: Io.Cancelable!void,
    };
    var buffer: [2]Done = undefined;
    var select: Io.Select(Done) = .init(io, &buffer);
    defer select.cancelDiscard();
    select.concurrent(
        .timeout,
        Io.sleep,
        .{ io, timeout, .awake },
    ) catch |err| return fail(arena, reason, "{t}", .{err});
    select.concurrent(
        .reply,
        receive,
        .{ client, arena, request, etag, progress, reason },
    ) catch |err| return fail(arena, reason, "{t}", .{err});
    return switch (try select.await()) {
        .reply => |result| result,
        .timeout => {
            select.cancelDiscard();
            return fail(arena, reason, "no answer within {f}", .{timeout});
        },
    };
}

fn fail(
    arena: Allocator,
    reason: *[]const u8,
    comptime format: []const u8, // ziglint-ignore: Z023
    args: anytype,
) FetchError {
    reason.* = try arena.print(format, args);
    return error.Failed;
}

fn receive(
    client: *http_client.Client,
    arena: Allocator,
    request: config.Provider.CatalogRequest,
    etag: ?[]const u8,
    progress: ?Progress,
    reason: *[]const u8,
) FetchError!Fetched {
    const uri = std.Uri.parse(request.url) catch return fail(arena, reason, "its url is not valid", .{});
    var headers: std.ArrayList(std.http.Header) = .empty;
    for (request.headers) |header| try headers.append(arena, .{ .name = header.name, .value = header.value });
    if (request.credential) |header| try headers.append(arena, .{ .name = header.name, .value = header.value });
    if (etag) |tag| try headers.append(arena, .{ .name = "if-none-match", .value = tag });

    var req = client.request(.GET, uri, .{
        .extra_headers = headers.items,
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return fail(arena, reason, "{t}", .{err}),
    };
    defer req.deinit();
    req.sendBodiless() catch |err| {
        const cause = req.connection.?.cause(err);
        if (cause == error.Canceled) return error.Canceled;
        return fail(arena, reason, "{t}", .{cause});
    };
    var response = req.receiveHead() catch |err| {
        const cause = req.connection.?.cause(err);
        if (cause == error.Canceled) return error.Canceled;
        return fail(arena, reason, "{t}", .{cause});
    };
    const status = response.head.status;
    if (status == .not_modified) {
        if (etag == null) return fail(arena, reason, "HTTP 304 without a copy", .{});
        return .not_modified;
    }
    if (status.class() != .success) return fail(arena, reason, "HTTP {d}", .{@backingInt(status)});

    var new_etag: ?[]const u8 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "etag")) new_etag = try arena.dupe(u8, header.value);
    }
    const length = response.head.content_length;
    if (length) |known| if (known > max_bytes) return fail(arena, reason, "it is larger than {d} bytes", .{max_bytes});

    var transfer: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer);
    var body: std.ArrayList(u8) = .empty;
    var shown: u8 = 0;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const got = reader.readSliceShort(&chunk) catch {
            const cause: anyerror = response.bodyErr() orelse req.connection.?.cause(error.ReadFailed);
            if (cause == error.Canceled) return error.Canceled;
            return fail(arena, reason, "{t}", .{cause});
        };
        if (got == 0) break;
        if (body.items.len + got > max_bytes) return fail(arena, reason, "it is larger than {d} bytes", .{max_bytes});
        try body.appendSlice(arena, chunk[0..got]);
        if (progress) |listener| if (length) |total| if (total > 0) {
            const percent: u8 = @intCast(@min(100, body.items.len * 100 / total));
            if (percent > shown) {
                shown = percent;
                listener.report(listener.ctx, percent);
            }
        };
        if (got < chunk.len) break;
    }
    return .{ .new = .{ .body = body.items, .etag = new_etag } };
}

/// The models of a body in the OpenAI form, `{"data":[{"id":...}]}`, each
/// with its id as its name. With `error.Invalid`, `reason` describes the problem.
pub fn parseOpenAi(
    arena: Allocator,
    body: []const u8,
    reason: *[]const u8,
) error{ Invalid, OutOfMemory }![]const config.Model {
    const Form = struct { data: []const struct { id: []const u8 } };
    const form = std.json.parseFromSliceLeaky(
        Form,
        arena,
        body,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            reason.* = "it is not a list of models in the OpenAI form";
            return error.Invalid;
        },
    };
    const list = try arena.alloc(config.Model, form.data.len);
    for (list, form.data) |*model, entry| model.* = .{ .name = entry.id, .id = entry.id };
    return list;
}

/// `static` and the models of `remote` whose names are not in `static`.
pub fn merge(
    arena: Allocator,
    static: []const config.Model,
    remote: []const config.Model,
) error{OutOfMemory}![]const config.Model {
    var list: std.ArrayList(config.Model) = .empty;
    try list.appendSlice(arena, static);
    outer: for (remote) |model| {
        for (static) |known| if (std.mem.eql(u8, known.name, model.name)) continue :outer;
        var marked = model;
        marked.remote = true;
        try list.append(arena, marked);
    }
    return list.items;
}

const testing = std.testing;

test "the copy of a catalog is in the XDG cache directory, or below the home directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoHome, cachePath(arena, &env, "p"));
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.cache/jig/catalogs/p.json", try cachePath(arena, &env, "p"));
    try env.put("XDG_CACHE_HOME", "/cache");
    try testing.expectEqualStrings("/cache/jig/catalogs/p.json", try cachePath(arena, &env, "p"));
}

test "saved catalog copy loads its etag and drops old tag when missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try Io.Dir.path.join(arena, &.{ dir, "catalogs", "p.json" });

    try testing.expectEqual(null, try load(arena, testing.io, path));
    try save(arena, testing.io, path, .{ .body = "{\"data\":[]}", .etag = "\"v1\"" });
    const first = (try load(arena, testing.io, path)).?;
    try testing.expectEqualStrings("{\"data\":[]}", first.body);
    try testing.expectEqualStrings("\"v1\"", first.etag.?);

    try save(arena, testing.io, path, .{ .body = "{}" });
    const second = (try load(arena, testing.io, path)).?;
    try testing.expectEqualStrings("{}", second.body);
    try testing.expectEqual(null, second.etag);
}

test "OpenAI catalog parser extracts models by id and rejects invalid shapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    var body = ("{\"object\":\"list\",\"data\":[{\"id\":\"org/a\",\"object\":\"model\",\"max_model_len\":8192}," ++
        "{\"id\":\"b\"}]}").*;
    const list = try parseOpenAi(arena, &body, &reason);
    @memset(&body, ' ');
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("org/a", list[0].name);
    try testing.expectEqualStrings("org/a", list[0].id);
    try testing.expectEqual(0, list[0].context_window);
    try testing.expectEqualStrings("b", list[1].name);
    try testing.expectError(error.Invalid, parseOpenAi(arena, "{\"models\":[]}", &reason));
    try testing.expectEqualStrings("it is not a list of models in the OpenAI form", reason);
}

test "a model that is given wins over a remote one with the same name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const merged = try merge(
        arena_state.allocator(),
        &.{.{ .name = "a", .id = "mine", .context_window = 10 }},
        &.{ .{ .name = "a", .id = "a" }, .{ .name = "b", .id = "b" } },
    );
    try testing.expectEqual(2, merged.len);
    try testing.expectEqualStrings("mine", merged[0].id);
    try testing.expect(!merged[0].remote);
    try testing.expectEqualStrings("b", merged[1].name);
    try testing.expect(merged[1].remote);
}

/// Serves one canned HTTP response on a local port and records the request.
/// For tests.
pub const TestServer = struct {
    io: Io,
    server: Io.net.Server,
    response: []const u8,
    request: std.ArrayList(u8) = .empty,
    task: Io.Future(anyerror!void),
    url_buffer: [64]u8 = undefined,

    pub fn start(self: *TestServer, io: Io, response: []const u8) !void {
        const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        const server = address.listen(io, .{}) catch |err| switch (err) {
            error.Unexpected => return error.SkipZigTest,
            else => |e| return e,
        };
        self.* = .{ .io = io, .server = server, .response = response, .task = undefined };
        self.task = try io.concurrent(respond, .{self});
    }

    pub fn deinit(self: *TestServer) void {
        // ziglint-ignore: Z026
        self.task.cancel(self.io) catch {};
        self.server.deinit(self.io);
        self.request.deinit(testing.allocator);
        self.* = undefined;
    }

    pub fn received(self: *TestServer) ![]const u8 {
        try self.task.await(self.io);
        return self.request.items;
    }

    pub fn url(self: *TestServer) []const u8 {
        return std.mem.print(
            &self.url_buffer,
            "http://127.0.0.1:{d}/v1/models",
            .{self.server.socket.address.getPort()},
        ) catch unreachable;
    }

    fn respond(self: *TestServer) anyerror!void {
        const connection = try self.server.accept(self.io);
        defer connection.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(self.io, &read_buffer);
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try self.request.appendSlice(testing.allocator, line);
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        var write_buffer: [4096]u8 = undefined;
        var writer = connection.writer(self.io, &write_buffer);
        try writer.interface.writeAll(self.response);
        try writer.interface.flush();
    }
};

const Percents = struct {
    seen: std.ArrayList(u8) = .empty,

    fn report(ctx: *anyopaque, percent: u8) void {
        const self: *Percents = @ptrCast(@alignCast(ctx));
        // ziglint-ignore: Z026
        self.seen.append(testing.allocator, percent) catch {};
    }
};

fn fetchFrom(
    arena: Allocator,
    server: *TestServer,
    etag: ?[]const u8,
    progress: ?Progress,
    reason: *[]const u8,
) FetchError!Fetched {
    const request: config.Provider.CatalogRequest = .{
        .url = server.url(),
        .credential = .{ .name = "authorization", .value = "Bearer secret" },
        .headers = &.{.{ .name = "x-list", .value = "all" }},
        .parse = null,
    };
    var client: http_client.Client = .{ .allocator = testing.allocator, .io = server.io };
    defer client.deinit();
    return fetch(&client, arena, server.io, request, etag, progress, .fromSeconds(5), reason);
}

test "catalog fetch sends credentials, headers and etag while reporting progress" {
    const body = "{\"data\":[{\"id\":\"a\"}]}";
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        std.fmt.comptimePrint(
            "HTTP/1.1 200 OK\r\netag: \"v2\"\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}",
            .{ body.len, body },
        ),
    );
    defer server.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var percents: Percents = .{};
    defer percents.seen.deinit(testing.allocator);
    var reason: []const u8 = "";

    const fetched = try fetchFrom(
        arena_state.allocator(),
        &server,
        "\"v1\"",
        .{ .ctx = &percents, .report = Percents.report },
        &reason,
    );
    try testing.expectEqualStrings(body, fetched.new.body);
    try testing.expectEqualStrings("\"v2\"", fetched.new.etag.?);
    try testing.expectEqualSlices(u8, &.{100}, percents.seen.items);

    const request = try server.received();
    try testing.expect(std.mem.startsWith(u8, request, "GET /v1/models HTTP/1.1\r\n"));
    try testing.expect(std.mem.find(u8, request, "\r\nauthorization: Bearer secret\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\nx-list: all\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\nif-none-match: \"v1\"\r\n") != null);
}

test "catalog fetch handles 304 not modified and reports failure reasons" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reason: []const u8 = "";
    {
        var server: TestServer = undefined;
        try server.start(testing.io, "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n");
        defer server.deinit();
        try testing.expectEqual(Fetched.not_modified, try fetchFrom(arena, &server, "\"v1\"", null, &reason));
    }
    {
        var server: TestServer = undefined;
        try server.start(testing.io, "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
        defer server.deinit();
        try testing.expectError(error.Failed, fetchFrom(arena, &server, null, null, &reason));
        try testing.expectEqualStrings("HTTP 404", reason);
    }
    {
        var server: TestServer = undefined;
        try server.start(testing.io, "HTTP/1.1 304 Not Modified\r\nconnection: close\r\n\r\n");
        defer server.deinit();
        try testing.expectError(error.Failed, fetchFrom(arena, &server, null, null, &reason));
        try testing.expectEqualStrings("HTTP 304 without a copy", reason);
    }
}

test "a fetch does not follow a redirect, which would take the credential to another place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1:1/elsewhere\r\ncontent-length: 0\r\nconnection: " ++
            "close\r\n\r\n",
    );
    defer server.deinit();
    var reason: []const u8 = "";
    try testing.expectError(error.Failed, fetchFrom(arena_state.allocator(), &server, null, null, &reason));
    try testing.expectEqualStrings("HTTP 302", reason);
}

test "catalog fetch cancels promptly during stalled TLS handshake and stalled body" {
    const io = testing.io;
    const StallServer = struct {
        fn run(l: *Io.net.Server, io_arg: Io, send_head: bool, accepted: *Io.Event, done: *Io.Event) void {
            var conn = l.accept(io_arg) catch return;
            defer conn.close(io_arg);
            if (send_head) {
                var rbuf: [512]u8 = undefined;
                var sr = conn.reader(io_arg, &rbuf);
                while (sr.interface.takeDelimiter('\n') catch null) |line| {
                    if (line.len <= 1) break;
                }
                var wbuf: [256]u8 = undefined;
                var sw = conn.writer(io_arg, &wbuf);
                // ziglint-ignore: Z026
                sw.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\n{\"data\":[") catch {};
                // ziglint-ignore: Z026
                sw.interface.flush() catch {};
            }
            accepted.set(io_arg);
            done.wait(io_arg) catch {}; // ziglint-ignore: Z026
        }
    };

    inline for (.{ false, true }) |send_head| {
        const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
        var listener = try addr.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        const port = listener.socket.address.getPort();

        var accepted: Io.Event = .unset;
        var done: Io.Event = .unset;
        var server_task = try io.concurrent(StallServer.run, .{ &listener, io, send_head, &accepted, &done });
        defer {
            done.set(io);
            server_task.cancel(io);
        }

        var client: http_client.Client = .{ .allocator = testing.allocator, .io = io };
        defer client.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var url_buf: [64]u8 = undefined;
        const scheme = if (send_head) "http" else "https";
        const url = try std.mem.print(&url_buf, "{s}://127.0.0.1:{d}/models", .{ scheme, port });
        var reason: []const u8 = "";

        const Runner = struct {
            fn go(c: *http_client.Client, a: Allocator, io_arg: Io, u: []const u8, r: *[]const u8) FetchError!Fetched {
                return fetch(
                    c,
                    a,
                    io_arg,
                    .{ .url = u, .credential = null, .headers = &.{}, .credential_header = null, .parse = null },
                    null,
                    null,
                    .fromSeconds(30),
                    r,
                );
            }
        };
        var task = try io.concurrent(Runner.go, .{ &client, arena_state.allocator(), io, url, &reason });
        try accepted.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        const started = Io.Clock.awake.now(io);
        const result = task.cancel(io);
        const elapsed_ms = @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
        try testing.expectError(error.Canceled, result);
        try testing.expect(elapsed_ms < 1000);
    }
}
