//! Model requests over a simulated network that drops, delays and holds packets.

const std = @import("std");
const testing = std.testing;

const mar = @import("marionette");

const Latch = @import("../base/Latch.zig");
const http = @import("http.zig");
const provider = @import("provider.zig");
const Diagnostics = provider.Diagnostics;

const server_node = 0;
const client_node = 1;
const port = 8080;
const events = 30;
const pause_ms = 100;
const head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n";
const event = "data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\n";
const end = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";

fn readRequest(reader: *std.Io.Reader) !void {
    var length: usize = 0;
    while (true) {
        const line = try reader.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        const name = "content-length:";
        if (std.ascii.startsWithIgnoreCase(line, name)) {
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \r\n"), 10);
        }
    }
    _ = try reader.take(length);
}

/// Accepts one connection, reads the request, and streams `events` events
/// with a pause before each.
fn serve(io: std.Io, server: *std.Io.net.Server) !void {
    const connection = try server.accept(io);
    defer connection.close(io);
    var read_buffer: [4096]u8 = undefined;
    var reader = connection.reader(io, &read_buffer);
    try readRequest(&reader.interface);

    var write_buffer: [256]u8 = undefined;
    var writer = connection.writer(io, &write_buffer);
    try writer.interface.writeAll(head);
    try writer.interface.flush();
    for (0..events) |_| {
        try io.sleep(.fromMilliseconds(pause_ms), .awake);
        try writer.interface.writeAll(event);
        try writer.interface.flush();
    }
    try writer.interface.writeAll(end);
    try writer.interface.flush();
}

const kept_events =
    \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
    \\
    \\data: [DONE]
    \\
    \\
;
const kept_reply = std.fmt.comptimePrint(
    "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncontent-length: {d}\r\n\r\n",
    .{kept_events.len},
) ++ kept_events;

/// How a test server ends each connection.
const Close = enum {
    /// Closes the connection after the last reply.
    after_reply,
    /// Reads one more request and closes the connection without a reply.
    after_request,
};

/// Accepts connections, answers `replies` requests on each and then closes
/// it as `close` specifies. Counts connections and requests.
fn serveKept(io: std.Io, server: *std.Io.net.Server, replies: usize, close: Close, counts: *Counts) !void {
    while (true) {
        const connection = try server.accept(io);
        defer connection.close(io);
        counts.connections += 1;
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(io, &read_buffer);
        var write_buffer: [256]u8 = undefined;
        var writer = connection.writer(io, &write_buffer);
        const reads = switch (close) {
            .after_reply => replies,
            .after_request => replies + 1,
        };
        for (0..reads) |i| {
            readRequest(&reader.interface) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            counts.requests += 1;
            if (i == replies) break;
            try writer.interface.writeAll(kept_reply);
            try writer.interface.flush();
        }
    }
}

const Counts = struct { connections: usize = 0, requests: usize = 0 };

const Faults = struct {
    drop: mar.BuggifyRate = .never(),
    latency_ms: u64 = 0,
    jitter_ms: u64 = 0,
    /// Cuts the path between client and server for `ms` milliseconds, starting at `at_ms`.
    partition: ?struct { at_ms: u64, ms: u64 } = null,
};

const idle_timeout_ms = 2000;

fn partitionLater(io: std.Io, network: mar.AnyNetworkControl, at_ms: u64, ms: u64) anyerror!void {
    try io.sleep(.fromMilliseconds(@intCast(at_ms)), .awake);
    _ = try network.partition(&.{server_node}, &.{client_node}, .{ .duration_ns = ms * std.time.ns_per_ms });
}

/// Streams one reply over a simulated network with `faults` and returns how
/// it ended. The client allocates with `gpa`.
fn streamOver(
    gpa: std.mem.Allocator,
    seed: u64,
    faults: Faults,
    recorder: *http.Recorder,
    diagnostics: *Diagnostics,
) !provider.StreamError!provider.Finish {
    var world: mar.World = try .init(std.heap.smp_allocator, .{ .seed = seed, .tick_ns = std.time.ns_per_ms });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 }, .step_budget = 1_000_000 });
    const server_io = (try sim.envForNode(server_node)).io();
    const client_io = (try sim.envForNode(client_node)).io();

    const address = mar.AnyNetworkControl.hostIp4(server_node, port);
    var server = try address.listen(server_io, .{});
    defer server.deinit(server_io);
    var task = try server_io.concurrent(serve, .{ server_io, &server });
    defer task.cancel(server_io) catch {};

    try sim.control.network.setLossiness(.{ .drop_rate = faults.drop });
    try sim.control.network.setLatency(.{
        .min_latency_ns = faults.latency_ms * std.time.ns_per_ms,
        .latency_jitter_ns = faults.jitter_ms * std.time.ns_per_ms,
    });
    var cut: ?std.Io.Future(anyerror!void) = null;
    if (faults.partition) |p| cut = try client_io.concurrent(
        partitionLater,
        .{ client_io, sim.control.network, p.at_ms, p.ms },
    );
    defer if (cut) |*future| future.cancel(client_io) catch {};

    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://{f}/chat", .{address});
    var chat: http.Http = try .init(gpa, client_io, .{
        .url = url,
        .token = "secret",
        .idle_timeout = .fromMilliseconds(idle_timeout_ms),
    });
    defer chat.deinit();
    chat.client.tune_socket = null;
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    var abort: Latch = .{};
    return chat.asProvider().stream(
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &http.test_model },
        recorder.sink(),
        &abort,
        diagnostics,
    );
}

/// Streams a reply and checks that it arrived whole or failed with an HTTP
/// error after a prefix of the text. Returns whether it arrived whole.
fn expectWholeOrHttpError(seed: u64, faults: Faults) !bool {
    var recorder: http.Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};
    const result = try streamOver(testing.allocator, seed, faults, &recorder, &diagnostics);
    const text = recorder.text.items;
    try testing.expect(text.len <= events);
    for (text) |c| try testing.expectEqual('a', c);
    const finish = result catch |err| {
        try testing.expectEqual(error.Http, err);
        return false;
    };
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqual(events, text.len);
    return true;
}

test "a reply that keeps sending runs longer than the idle timeout" {
    comptime std.debug.assert(events * pause_ms > idle_timeout_ms);
    try testing.expect(try expectWholeOrHttpError(0, .{}));
}

test "a reply over a lossy, slow network arrives whole or fails with an HTTP error" {
    var whole: usize = 0;
    var runs: usize = 0;
    for ([_]u8{ 1, 5, 20, 50 }) |drop| {
        for (0..8) |seed| {
            const faults: Faults = .{ .drop = .percent(drop), .latency_ms = 20, .jitter_ms = 80 };
            if (try expectWholeOrHttpError(seed, faults)) whole += 1;
            runs += 1;
        }
    }
    try testing.expect(whole > 0);
    try testing.expect(whole < runs);
}

test "a reply survives a partition shorter than the idle timeout" {
    for (0..8) |seed| {
        const faults: Faults = .{ .partition = .{ .at_ms = 550, .ms = idle_timeout_ms / 2 } };
        try testing.expect(try expectWholeOrHttpError(seed, faults));
    }
}

test "a partition longer than the idle timeout ends the reply with a retryable HTTP error" {
    for (0..8) |seed| {
        var recorder: http.Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var diagnostics: Diagnostics = .{};
        const faults: Faults = .{ .partition = .{ .at_ms = 550, .ms = idle_timeout_ms * 3 } };
        try testing.expectError(error.Http, try streamOver(testing.allocator, seed, faults, &recorder, &diagnostics));
        try testing.expect(diagnostics.retryable);
        try testing.expectEqualStrings("the server sent nothing for 2s", diagnostics.message());
    }
}

/// Sends `requests` requests in turn with one client to a server that
/// answers `replies` requests on each connection and then closes it.
fn requestKept(
    gpa: std.mem.Allocator,
    seed: u64,
    replies: usize,
    close: Close,
    requests: usize,
    counts: *Counts,
) ![]provider.StreamError!provider.Finish {
    var world: mar.World = try .init(std.heap.smp_allocator, .{ .seed = seed, .tick_ns = std.time.ns_per_ms });
    defer world.deinit();
    const sim = try world.simulate(.{ .network = .{ .nodes = 2 }, .step_budget = 1_000_000 });
    const server_io = (try sim.envForNode(server_node)).io();
    const client_io = (try sim.envForNode(client_node)).io();

    const address = mar.AnyNetworkControl.hostIp4(server_node, port);
    var server = try address.listen(server_io, .{});
    defer server.deinit(server_io);
    var task = try server_io.concurrent(serveKept, .{ server_io, &server, replies, close, counts });
    defer task.cancel(server_io) catch {};

    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://{f}/chat", .{address});
    var chat: http.Http = try .init(gpa, client_io, .{ .url = url, .token = "secret" });
    defer chat.deinit();
    chat.client.tune_socket = null;
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    const results = try testing.allocator.alloc(provider.StreamError!provider.Finish, requests);
    for (results) |*result| {
        var recorder: http.Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        result.* = chat.asProvider().stream(
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &http.test_model },
            recorder.sink(),
            &abort,
            &diagnostics,
        );
        try client_io.sleep(.fromMilliseconds(10), .awake);
    }
    return results;
}

test "requests in turn share one connection" {
    var counts: Counts = .{};
    const results = try requestKept(testing.allocator, 0, 3, .after_reply, 3, &counts);
    defer testing.allocator.free(results);
    for (results) |result| try testing.expectEqual(provider.Finish.stop, try result);
    try testing.expectEqual(1, counts.connections);
    try testing.expectEqual(3, counts.requests);
}

test "a pooled connection that the server closed is replaced before the next request" {
    var counts: Counts = .{};
    const results = try requestKept(testing.allocator, 0, 1, .after_reply, 3, &counts);
    defer testing.allocator.free(results);
    for (results) |result| try testing.expectEqual(provider.Finish.stop, try result);
    try testing.expectEqual(3, counts.connections);
    try testing.expectEqual(3, counts.requests);
}

test "a request that the server read and dropped fails and is not sent again" {
    var counts: Counts = .{};
    const results = try requestKept(testing.allocator, 0, 1, .after_request, 3, &counts);
    defer testing.allocator.free(results);
    try testing.expectEqual(provider.Finish.stop, try results[0]);
    try testing.expectError(error.Http, results[1]);
    try testing.expectEqual(provider.Finish.stop, try results[2]);
    try testing.expectEqual(2, counts.connections);
    try testing.expectEqual(3, counts.requests);
}

test "a failed allocation while a reply streams ends the reply with an error and leaks nothing" {
    var index: usize = 0;
    while (true) : (index += 1) {
        try testing.expect(index < 10_000);
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index });
        var recorder: http.Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var diagnostics: Diagnostics = .{};
        const result = streamOver(failing.allocator(), 0, .{}, &recorder, &diagnostics) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        const text = recorder.text.items;
        for (text) |c| try testing.expectEqual('a', c);
        if (result) |finish| {
            try testing.expectEqual(provider.Finish.stop, finish);
            try testing.expectEqual(events, text.len);
        } else |_| {}
        if (!failing.has_induced_failure) {
            try testing.expectEqual(provider.Finish.stop, try result);
            break;
        }
    }
}

test "a failed allocation while pooled requests run fails only those requests and leaks nothing" {
    var index: usize = 0;
    while (true) : (index += 1) {
        try testing.expect(index < 10_000);
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index });
        var counts: Counts = .{};
        const results = requestKept(failing.allocator(), 0, 1, .after_request, 3, &counts) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer testing.allocator.free(results);
        for (results) |result| _ = result catch |err| try testing.expect(err == error.OutOfMemory or err == error.Http);
        if (!failing.has_induced_failure) {
            try testing.expectEqual(provider.Finish.stop, try results[0]);
            try testing.expectError(error.Http, results[1]);
            try testing.expectEqual(provider.Finish.stop, try results[2]);
            break;
        }
    }
}
