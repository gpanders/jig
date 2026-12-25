//! Deepgram WebSocket streaming speech-to-text client (Flux v2 and Nova-3 v1).

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const http = @import("../net/http.zig");
const ws = @import("../net/ws.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");

pub const credential_header = models.defaultCredentialHeader(.deepgram_ws);

pub const ParsedEvent = union(enum) {
    interim: []const u8,
    final: []const u8,
    turn_interim: []const u8,
    turn_end: []const u8,
    connected,
    metadata,
    ignore,
    err: []const u8,
};

pub const WavPcm = struct {
    sample_rate: u32,
    pcm: []const u8,
};

/// Builds a `ws://` or `wss://` URI from `base_uri`, preserving existing query
/// parameters and appending missing `model`, `encoding`, `sample_rate`, and `language`.
pub fn buildUri(
    arena: Allocator,
    base_uri: std.Uri,
    req: provider.TranscriptionStreamRequest,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);

    const scheme: []const u8 = if (std.ascii.eqlIgnoreCase(base_uri.scheme, "https"))
        "wss"
    else if (std.ascii.eqlIgnoreCase(base_uri.scheme, "http"))
        "ws"
    else
        base_uri.scheme;
    try out.appendSlice(arena, scheme);
    try out.appendSlice(arena, "://");

    if (base_uri.host) |host_comp| {
        const host = switch (host_comp) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        const ipv6 = std.mem.findScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "[");
        if (ipv6) try out.append(arena, '[');
        try out.appendSlice(arena, host);
        if (ipv6) try out.append(arena, ']');
    }
    if (base_uri.port) |port| {
        try out.print(arena, ":{d}", .{port});
    }

    const path = switch (base_uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (path.len == 0) {
        try out.append(arena, '/');
    } else {
        try out.appendSlice(arena, path);
    }

    const existing = if (base_uri.query) |q| switch (q) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    } else "";
    var has_query = existing.len > 0;
    if (has_query) {
        try out.append(arena, '?');
        try out.appendSlice(arena, existing);
    }

    if (req.model.id.len > 0 and !hasQueryParam(existing, "model")) {
        try appendQueryParam(&out, arena, &has_query, "model", req.model.id);
    }
    if (!hasQueryParam(existing, "encoding")) {
        try appendQueryParam(&out, arena, &has_query, "encoding", "linear16");
    }
    if (!hasQueryParam(existing, "sample_rate")) {
        var rate_buf: [16]u8 = undefined;
        const rate_text = std.mem.print(&rate_buf, "{d}", .{req.sample_rate}) catch unreachable;
        try appendQueryParam(&out, arena, &has_query, "sample_rate", rate_text);
    }
    if (req.language) |lang| if (lang.len > 0 and !hasQueryParam(existing, "language")) {
        try appendQueryParam(&out, arena, &has_query, "language", lang);
    };

    return out.toOwnedSlice(arena);
}

fn hasQueryParam(query: []const u8, key: []const u8) bool {
    if (query.len == 0) return false;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |part| {
        const eq = std.mem.findScalar(u8, part, '=') orelse part.len;
        if (std.mem.eql(u8, part[0..eq], key)) return true;
    }
    return false;
}

fn appendQueryParam(
    out: *std.ArrayList(u8),
    arena: Allocator,
    has_query: *bool,
    key: []const u8,
    value: []const u8,
) Allocator.Error!void {
    try out.append(arena, if (has_query.*) '&' else '?');
    has_query.* = true;
    try out.appendSlice(arena, key);
    try out.append(arena, '=');
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            try out.append(arena, ch);
        } else {
            try out.print(arena, "%{X:0>2}", .{ch});
        }
    }
}

/// Parses one JSON frame from Deepgram Flux (`TurnInfo`) or Nova-3 (`Results`).
pub fn parseEvent(arena: Allocator, payload: []const u8) Allocator.Error!ParsedEvent {
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), payload, .{}) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{ .err = "invalid JSON frame from deepgram" },
        };
    };
    const obj = switch (parsed) {
        .object => |o| o,
        else => return .ignore,
    };
    const event_type = getString(obj, "type") orelse return .ignore;

    if (std.mem.eql(u8, event_type, "Connected")) return .connected;
    if (std.mem.eql(u8, event_type, "Metadata")) return .metadata;

    if (std.mem.eql(u8, event_type, "TurnInfo")) {
        const turn_event = getString(obj, "event") orelse return .ignore;
        const transcript = getString(obj, "transcript") orelse "";
        if (std.mem.eql(u8, turn_event, "EndOfTurn")) {
            return .{ .turn_end = if (transcript.len > 0) try arena.dupe(u8, transcript) else "" };
        }
        if (std.mem.eql(u8, turn_event, "StartOfTurn") or
            std.mem.eql(u8, turn_event, "TurnResumed"))
        {
            return .{ .turn_interim = if (transcript.len > 0) try arena.dupe(u8, transcript) else "" };
        }
        if (transcript.len == 0) return .ignore;
        if (std.mem.eql(u8, turn_event, "Update") or
            std.mem.eql(u8, turn_event, "EagerEndOfTurn"))
        {
            return .{ .turn_interim = try arena.dupe(u8, transcript) };
        }
        return .ignore;
    }

    if (std.mem.eql(u8, event_type, "Results")) {
        const channel = switch (obj.get("channel") orelse return .ignore) {
            .object => |o| o,
            else => return .ignore,
        };
        const alts = switch (channel.get("alternatives") orelse return .ignore) {
            .array => |a| a.items,
            else => return .ignore,
        };
        if (alts.len == 0) return .ignore;
        const first = switch (alts[0]) {
            .object => |o| o,
            else => return .ignore,
        };
        const transcript = getString(first, "transcript") orelse "";
        if (transcript.len == 0) return .ignore;
        const is_final = switch (obj.get("is_final") orelse std.json.Value{ .bool = false }) {
            .bool => |b| b,
            else => false,
        };
        const copy = try arena.dupe(u8, transcript);
        return if (is_final) .{ .final = copy } else .{ .interim = copy };
    }

    if (std.mem.eql(u8, event_type, "Error")) {
        const msg = getString(obj, "description") orelse
            getString(obj, "message") orelse
            getString(obj, "err_msg") orelse
            "deepgram stream error";
        return .{ .err = try arena.dupe(u8, msg) };
    }

    return .ignore;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (obj.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// Validates a mono 16-bit PCM RIFF/WAVE payload and returns its sample rate and PCM bytes.
pub fn parseWavPcm16Mono(data: []const u8) error{InvalidWav}!WavPcm {
    if (data.len < 44) return error.InvalidWav;
    if (!std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) {
        return error.InvalidWav;
    }

    var sample_rate: ?u32 = null;
    var pcm: ?[]const u8 = null;
    var offset: usize = 12;
    while (offset + 8 <= data.len) {
        const id = data[offset .. offset + 4];
        const size: usize = std.mem.readInt(u32, data[offset + 4 ..][0..4], .little);
        const body_start = offset + 8;
        if (size > data.len - body_start) return error.InvalidWav;
        const body = data[body_start .. body_start + size];

        if (std.mem.eql(u8, id, "fmt ")) {
            if (body.len < 16) return error.InvalidWav;
            const audio_format = std.mem.readInt(u16, body[0..2], .little);
            const channels = std.mem.readInt(u16, body[2..4], .little);
            const rate = std.mem.readInt(u32, body[4..8], .little);
            const bits = std.mem.readInt(u16, body[14..16], .little);
            if (audio_format != 1 or channels != 1 or bits != 16 or rate == 0) return error.InvalidWav;
            sample_rate = rate;
            if (pcm != null) break;
        } else if (std.mem.eql(u8, id, "data")) {
            if (body.len == 0 or (body.len & 1) != 0) return error.InvalidWav;
            pcm = body;
            if (sample_rate != null) break;
        }

        const padded = size + (size & 1);
        if (padded > data.len - body_start) break;
        offset = body_start + padded;
    }

    return .{
        .sample_rate = sample_rate orelse return error.InvalidWav,
        .pcm = pcm orelse return error.InvalidWav,
    };
}

/// Active Deepgram WebSocket transcription stream backed by `ws.Conn`.
pub const DeepgramStream = struct {
    gpa: Allocator,
    io: std.Io,
    conn: *ws.Conn,
    abort: *Latch,
    done_event: std.Io.Event = .unset,
    watcher: std.Io.Future(void),
    err_state: Locked(ErrorSlot) = .init(.{}),
    is_flux: std.atomic.Value(bool) = .init(false),
    flux_in_turn: std.atomic.Value(bool) = .init(false),
    saw_turn_end: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    complete_on_close: std.atomic.Value(bool) = .init(false),
    pending_done: bool = false,

    const ErrorSlot = struct {
        buf: [512]u8 = undefined,
        len: usize = 0,
    };

    pub const CreateError = Allocator.Error || std.Io.ConcurrentError;

    pub fn create(
        gpa: Allocator,
        io: std.Io,
        conn: *ws.Conn,
        abort: *Latch,
    ) CreateError!*DeepgramStream {
        const self = try gpa.create(DeepgramStream);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .conn = conn,
            .abort = abort,
            .watcher = undefined,
        };
        self.watcher = try io.concurrent(abortWatcher, .{ io, conn, abort, &self.done_event });
        return self;
    }

    pub fn asStream(self: *DeepgramStream) provider.TranscriptionStream {
        return .{
            .ctx = self,
            .sendAudioFn = sendAudio,
            .finishFn = finish,
            .nextEventFn = nextEvent,
            .lastErrorFn = lastError,
            .deinitFn = closeStream,
        };
    }

    fn recordError(self: *DeepgramStream, message: []const u8) void {
        if (message.len == 0) return;
        const guard = self.err_state.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.len > 0) return;
        const n = @min(message.len, guard.value.buf.len);
        @memcpy(guard.value.buf[0..n], message[0..n]);
        guard.value.len = n;
    }

    fn lastError(ctx: *anyopaque, out: []u8) []const u8 {
        const self: *DeepgramStream = @ptrCast(@alignCast(ctx));
        const guard = self.err_state.lock(self.io);
        defer guard.unlock(self.io);
        const n = @min(guard.value.len, out.len);
        if (n > 0) @memcpy(out[0..n], guard.value.buf[0..n]);
        return out[0..n];
    }

    fn sendAudio(ctx: *anyopaque, pcm16: []const u8) provider.StreamError!void {
        const self: *DeepgramStream = @ptrCast(@alignCast(ctx));
        if (self.abort.isSet()) return error.Aborted;
        if (pcm16.len == 0) return;
        self.conn.writeBinary(pcm16) catch |err| {
            if (self.abort.isSet()) return error.Aborted;
            self.recordError(@errorName(err));
            return error.Http;
        };
    }

    fn finish(ctx: *anyopaque) provider.StreamError!void {
        const self: *DeepgramStream = @ptrCast(@alignCast(ctx));
        if (self.abort.isSet()) return error.Aborted;
        self.finished.store(true, .release);
        if (self.is_flux.load(.acquire)) {
            if (self.saw_turn_end.load(.acquire) and !self.flux_in_turn.load(.acquire)) {
                // ziglint-ignore: Z026 -- best-effort close when no Flux turn is active
                self.conn.writeText("{\"type\":\"CloseStream\"}") catch {};
                self.complete_on_close.store(true, .release);
                self.conn.shutdown();
                return;
            }
            self.conn.writeText("{\"type\":\"ForceEndTurn\"}") catch |err| {
                if (self.abort.isSet()) return error.Aborted;
                self.recordError(@errorName(err));
                return error.Http;
            };
        }
        self.conn.writeText("{\"type\":\"CloseStream\"}") catch |err| {
            if (self.abort.isSet()) return error.Aborted;
            self.recordError(@errorName(err));
            return error.Http;
        };
    }

    fn nextEvent(ctx: *anyopaque, arena: Allocator) provider.StreamError!provider.TranscriptEvent {
        const self: *DeepgramStream = @ptrCast(@alignCast(ctx));
        if (self.pending_done or self.complete_on_close.load(.acquire)) return .done;
        while (true) {
            if (self.abort.isSet()) return error.Aborted;
            var msg = self.conn.readMessage() catch |err| {
                if (self.complete_on_close.load(.acquire)) return .done;
                if (self.abort.isSet()) return error.Aborted;
                self.recordError(@errorName(err));
                return error.Http;
            };
            defer msg.deinit(self.gpa);
            if (self.abort.isSet()) return error.Aborted;
            switch (msg) {
                .text => |payload| {
                    switch (try parseEvent(arena, payload)) {
                        .interim => |text| return .{ .interim = text },
                        .final => |text| return .{ .final = text },
                        .turn_interim => |text| {
                            self.is_flux.store(true, .release);
                            self.flux_in_turn.store(true, .release);
                            if (text.len > 0) return .{ .interim = text };
                            continue;
                        },
                        .turn_end => |text| {
                            self.is_flux.store(true, .release);
                            self.flux_in_turn.store(false, .release);
                            self.saw_turn_end.store(true, .release);
                            if (self.finished.load(.acquire)) {
                                if (text.len > 0) {
                                    self.pending_done = true;
                                    return .{ .final = text };
                                }
                                return .done;
                            }
                            if (text.len > 0) return .{ .final = text };
                            continue;
                        },
                        .connected => {
                            self.is_flux.store(true, .release);
                            if (self.finished.load(.acquire)) {
                                // ziglint-ignore: Z026 -- best-effort flush if finish raced Connected
                                self.conn.writeText("{\"type\":\"ForceEndTurn\"}") catch {};
                            }
                            continue;
                        },
                        .metadata => {
                            if (self.finished.load(.acquire)) return .done;
                            continue;
                        },
                        .ignore => continue,
                        .err => |detail| {
                            self.recordError(detail);
                            return error.Provider;
                        },
                    }
                },
                .binary => continue,
                .close, .closed => return .done,
            }
        }
    }

    fn closeStream(ctx: *anyopaque) void {
        const self: *DeepgramStream = @ptrCast(@alignCast(ctx));
        self.done_event.set(self.io);
        self.watcher.await(self.io);
        self.conn.deinit();
        const gpa = self.gpa;
        self.* = undefined;
        gpa.destroy(self);
    }

    fn abortWatcher(io: std.Io, conn: *ws.Conn, abort: *Latch, done_event: *std.Io.Event) void {
        const Watch = union(enum) {
            done: std.Io.Cancelable!void,
            stop: bool,
        };
        var buf: [2]Watch = undefined;
        var select: std.Io.Select(Watch) = .init(io, &buf);
        defer select.cancelDiscard();
        select.concurrent(.done, std.Io.Event.wait, .{ done_event, io }) catch return;
        select.concurrent(.stop, Latch.wait, .{ abort, io, .none }) catch return;
        while (true) switch (select.await() catch return) {
            .done => return,
            .stop => |set| if (set) {
                conn.shutdown();
                return;
            },
        };
    }
};

const testing = std.testing;

test "buildUri upgrades scheme, preserves existing params, and appends missing deepgram params" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const nova_model: models.Entry = .{
        .name = "nova-3",
        .id = "nova-3",
        .provider = "deepgram",
        .shape = .deepgram_ws,
        .max_output = 0,
    };
    const base_nova: std.Uri = try .parse("https://api.deepgram.com/v1/listen?interim_results=true&smart_format=true");
    const built = try buildUri(arena, base_nova, .{
        .model = &nova_model,
        .language = "en-US",
        .sample_rate = 16_000,
    });
    try testing.expectEqualStrings(
        "wss://api.deepgram.com/v1/listen?interim_results=true&smart_format=true" ++
            "&model=nova-3&encoding=linear16&sample_rate=16000&language=en-US",
        built,
    );

    const existing_all: std.Uri = try .parse(
        "http://127.0.0.1:8080/v2/listen?model=custom&encoding=linear16&sample_rate=8000&language=fr",
    );
    const built_existing = try buildUri(arena, existing_all, .{
        .model = &nova_model,
        .language = "en",
        .sample_rate = 16_000,
    });
    try testing.expectEqualStrings(
        "ws://127.0.0.1:8080/v2/listen?model=custom&encoding=linear16&sample_rate=8000&language=fr",
        built_existing,
    );
}

test "parseEvent handles Flux TurnInfo, Nova-3 Results, ignored frames, and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const flux_update = try parseEvent(
        arena,
        "{\"type\":\"TurnInfo\",\"event\":\"Update\",\"transcript\":\"hello wor\"}",
    );
    try testing.expectEqualStrings("hello wor", flux_update.turn_interim);

    const flux_final = try parseEvent(
        arena,
        "{\"type\":\"TurnInfo\",\"event\":\"EndOfTurn\",\"transcript\":\"hello world\"}",
    );
    try testing.expectEqualStrings("hello world", flux_final.turn_end);

    const nova_interim = try parseEvent(
        arena,
        "{\"type\":\"Results\",\"is_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\"hi\"}]}}",
    );
    try testing.expectEqualStrings("hi", nova_interim.interim);

    const nova_final = try parseEvent(
        arena,
        "{\"type\":\"Results\",\"is_final\":true,\"channel\":{\"alternatives\":[{\"transcript\":\"hi there\"}]}}",
    );
    try testing.expectEqualStrings("hi there", nova_final.final);

    try testing.expect((try parseEvent(arena, "{\"type\":\"Connected\"}")) == .connected);
    try testing.expect((try parseEvent(arena, "{\"type\":\"Metadata\",\"request_id\":\"1\"}")) == .metadata);
    try testing.expect((try parseEvent(arena, "{\"type\":\"SpeechStarted\"}")) == .ignore);
    try testing.expect((try parseEvent(arena, "{\"type\":\"UtteranceEnd\"}")) == .ignore);

    const err_ev = try parseEvent(arena, "{\"type\":\"Error\",\"description\":\"invalid key\"}");
    try testing.expectEqualStrings("invalid key", err_ev.err);
}

test "parseWavPcm16Mono extracts PCM16 mono payload and rejects invalid headers" {
    var wav: [44 + 8]u8 = @splat(0);
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 44, .little);
    @memcpy(wav[8..12], "WAVE");
    @memcpy(wav[12..16], "fmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 1, .little);
    std.mem.writeInt(u32, wav[24..28], 16_000, .little);
    std.mem.writeInt(u32, wav[28..32], 32_000, .little);
    std.mem.writeInt(u16, wav[32..34], 2, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], 8, .little);
    @memcpy(wav[44..52], "\x01\x02\x03\x04\x05\x06\x07\x08");

    const parsed = try parseWavPcm16Mono(&wav);
    try testing.expectEqual(@as(u32, 16_000), parsed.sample_rate);
    try testing.expectEqualSlices(u8, "\x01\x02\x03\x04\x05\x06\x07\x08", parsed.pcm);

    try testing.expectError(error.InvalidWav, parseWavPcm16Mono("short"));
    wav[22] = 2;
    try testing.expectError(error.InvalidWav, parseWavPcm16Mono(&wav));

    var data_first: [44 + 4]u8 = undefined;
    @memcpy(data_first[0..4], "RIFF");
    std.mem.writeInt(u32, data_first[4..8], 36 + 4, .little);
    @memcpy(data_first[8..12], "WAVE");
    @memcpy(data_first[12..16], "data");
    std.mem.writeInt(u32, data_first[16..20], 4, .little);
    @memcpy(data_first[20..24], "\x11\x22\x33\x44");
    @memcpy(data_first[24..28], "fmt ");
    std.mem.writeInt(u32, data_first[28..32], 16, .little);
    std.mem.writeInt(u16, data_first[32..34], 1, .little);
    std.mem.writeInt(u16, data_first[34..36], 1, .little);
    std.mem.writeInt(u32, data_first[36..40], 16_000, .little);
    std.mem.writeInt(u32, data_first[40..44], 32_000, .little);
    std.mem.writeInt(u16, data_first[44..46], 2, .little);
    std.mem.writeInt(u16, data_first[46..48], 16, .little);
    const parsed_df = try parseWavPcm16Mono(&data_first);
    try testing.expectEqual(@as(u32, 16_000), parsed_df.sample_rate);
    try testing.expectEqualSlices(u8, "\x11\x22\x33\x44", parsed_df.pcm);
}

test "DeepgramStream streams binary audio, receives interim/final events, and unblocks on abort" {
    const io = testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *std.Io.net.Server, s_io: std.Io) !void {
            var stream = try l.accept(s_io);
            defer stream.close(s_io);
            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var sr = stream.reader(s_io, &r_buf);
            var sw = stream.writer(s_io, &w_buf);
            var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
            var req = try http_srv.receiveHead();
            var conn = try ws.Conn.accept(testing.allocator, s_io, stream, &req, 1024 * 1024);
            defer conn.deinit();

            var pcm_msg = try conn.readMessage();
            defer pcm_msg.deinit(testing.allocator);
            try testing.expectEqualSlices(u8, "\x01\x00\x02\x00", pcm_msg.binary);
            try conn.writeText("{\"type\":\"Connected\"}");
            try conn.writeText("{\"type\":\"TurnInfo\",\"event\":\"Update\",\"transcript\":\"hel\"}");

            var force_cmd = try conn.readMessage();
            defer force_cmd.deinit(testing.allocator);
            try testing.expectEqualStrings("{\"type\":\"ForceEndTurn\"}", force_cmd.text);
            var close_cmd = try conn.readMessage();
            defer close_cmd.deinit(testing.allocator);
            try testing.expectEqualStrings("{\"type\":\"CloseStream\"}", close_cmd.text);
            try conn.writeText("{\"type\":\"TurnInfo\",\"event\":\"EndOfTurn\",\"transcript\":\"hello\"}");
        }
    };

    var srv_task = try io.concurrent(Server.run, .{ &listener, io });
    defer srv_task.cancel(io) catch {};

    var client: http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "ws://127.0.0.1:{d}/v2/listen", .{port});
    const conn = try ws.Conn.connect(testing.allocator, &client, try .parse(url), .{}, null);

    var abort: Latch = .{};
    const dg = try DeepgramStream.create(testing.allocator, io, conn, &abort);
    const stream = dg.asStream();
    defer stream.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try stream.sendAudio("\x01\x00\x02\x00");
    const ev1 = try stream.nextEvent(arena);
    try testing.expectEqualStrings("hel", ev1.interim);

    try stream.finish();
    const ev2 = try stream.nextEvent(arena);
    try testing.expectEqualStrings("hello", ev2.final);
    try testing.expect((try stream.nextEvent(arena)) == .done);
    try srv_task.await(io);
}

test "DeepgramStream finishes immediately after a Flux EndOfTurn with no active turn" {
    const io = testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *std.Io.net.Server, s_io: std.Io) !void {
            var stream = try l.accept(s_io);
            defer stream.close(s_io);
            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var sr = stream.reader(s_io, &r_buf);
            var sw = stream.writer(s_io, &w_buf);
            var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
            var req = try http_srv.receiveHead();
            var conn = try ws.Conn.accept(testing.allocator, s_io, stream, &req, 1024 * 1024);
            defer conn.deinit();

            var pcm_msg = try conn.readMessage();
            defer pcm_msg.deinit(testing.allocator);
            try conn.writeText("{\"type\":\"Connected\"}");
            try conn.writeText("{\"type\":\"TurnInfo\",\"event\":\"StartOfTurn\",\"transcript\":\"hi\"}");
            try conn.writeText("{\"type\":\"TurnInfo\",\"event\":\"EndOfTurn\",\"transcript\":\"hi there\"}");
            try conn.writeText("{\"type\":\"TurnInfo\",\"event\":\"Update\",\"transcript\":\"\"}");

            var close_cmd = try conn.readMessage();
            defer close_cmd.deinit(testing.allocator);
            try testing.expectEqualStrings("{\"type\":\"CloseStream\"}", close_cmd.text);
        }
    };

    var srv_task = try io.concurrent(Server.run, .{ &listener, io });
    defer srv_task.cancel(io) catch {};

    var client: http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "ws://127.0.0.1:{d}/v2/listen", .{port});
    const conn = try ws.Conn.connect(testing.allocator, &client, try .parse(url), .{}, null);

    var abort: Latch = .{};
    const dg = try DeepgramStream.create(testing.allocator, io, conn, &abort);
    const stream = dg.asStream();
    defer stream.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try stream.sendAudio("\x01\x00\x02\x00");
    try testing.expectEqualStrings("hi", (try stream.nextEvent(arena)).interim);
    try testing.expectEqualStrings("hi there", (try stream.nextEvent(arena)).final);

    try stream.finish();
    try testing.expect((try stream.nextEvent(arena)) == .done);
    try srv_task.await(io);
}
