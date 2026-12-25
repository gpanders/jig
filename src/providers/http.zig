//! Streams replies over HTTP and server-sent events, in the API shape of each model.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const logging = @import("../base/log.zig");
const trace = @import("../base/trace.zig");
const http_client = @import("../net/http.zig");
const sse = @import("../net/sse.zig");
const tls = @import("../net/tls.zig");
const ws = @import("../net/ws.zig");
const content = @import("../protocol/content.zig");
const helpers = @import("../testing.zig");
const anthropic_messages = @import("anthropic_messages.zig");
const auth = @import("auth.zig");
const chaining = @import("chain.zig");
const chat_completions = @import("chat_completions.zig");
const deepgram_listen = @import("deepgram_listen.zig");
const deepgram_ws = @import("deepgram_ws.zig");
const gemini = @import("gemini.zig");
const models = @import("models.zig");
const openai_responses = @import("openai_responses.zig");
const openai_transcriptions = @import("openai_transcriptions.zig");
const provider = @import("provider.zig");
const Diagnostics = provider.Diagnostics;
const strict = @import("strict.zig");

const log = logging.Scoped(.http);

/// How much of an error body is kept.
const max_error_bytes = 16 * 1024;
const max_idle_ws: usize = 4;
const max_ws_idle_age: std.Io.Duration = .fromSeconds(50 * 60);
const max_ws_attempts: u8 = 4;

pub const Options = struct {
    /// The endpoint of a model that sets no url.
    url: []const u8,
    /// Null for a server that takes none.
    token: ?[]const u8,
    /// Deferred credential resolved on first use when `token` is null.
    pending_token: ?*auth.Pending = null,
    /// Where the token goes. Null for the default of each shape.
    credential_header: ?models.CredentialHeader = null,
    /// Sent with every request, after the headers the client sets itself.
    headers: []const std.http.Header = &.{},
    /// Optional header name populated per request with `request.session_id`.
    session_header: ?[]const u8 = null,
    /// How long the server may send nothing before the request fails.
    idle_timeout: std.Io.Duration = .fromSeconds(5 * 60),
    /// Optional PEM certificate bundle path (typically from `SSL_CERT_FILE`).
    ssl_cert_file: ?[]const u8 = null,
};

/// Streams replies over HTTP. The options must outlive the provider.
pub const Http = struct {
    gpa: Allocator,
    io: std.Io,
    options: Options,
    uri: std.Uri,
    client: http_client.Client,
    ws_pool: Locked(WsPool) = .init(.{}),

    const PooledWs = struct {
        conn: *ws.Conn,
        key_hash: [Sha256.digest_length]u8,
        last_response_id: std.ArrayList(u8) = .empty,
        last_history_digest: [Sha256.digest_length]u8 = @splat(0),
        last_msg_count: usize = 0,
        idle_since: std.Io.Timestamp = .zero,

        fn deinit(self: *PooledWs, gpa: Allocator) void {
            self.conn.deinit();
            self.last_response_id.deinit(gpa);
            self.* = undefined;
        }
    };

    const WsPool = struct {
        entries: std.ArrayList(PooledWs) = .empty,

        fn deinit(self: *WsPool, gpa: Allocator) void {
            for (self.entries.items) |*entry| entry.deinit(gpa);
            self.entries.deinit(gpa);
            self.* = undefined;
        }

        fn evictExpired(self: *WsPool, gpa: Allocator, now: std.Io.Timestamp) void {
            var idx: usize = 0;
            while (idx < self.entries.items.len) {
                if (self.entries.items[idx].idle_since.durationTo(now).nanoseconds >= max_ws_idle_age.nanoseconds) {
                    var expired = self.entries.orderedRemove(idx);
                    expired.deinit(gpa);
                } else {
                    idx += 1;
                }
            }
        }
    };

    pub fn init(gpa: Allocator, io: std.Io, options: Options) std.Uri.ParseError!Http {
        return .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .uri = try .parse(options.url),
            .client = .{ .allocator = gpa, .io = io, .ssl_cert_file = options.ssl_cert_file },
        };
    }

    pub fn deinit(self: *Http) void {
        self.ws_pool.inner.deinit(self.gpa);
        self.client.deinit();
        self.* = undefined;
    }

    pub fn asProvider(self: *Http) provider.Provider {
        return .{
            .ctx = self,
            .streamFn = stream,
            .transcribeFn = transcribe,
            .openTranscriptionStreamFn = openTranscriptionStream,
        };
    }

    fn openTranscriptionStream(
        ctx: *anyopaque,
        request: provider.TranscriptionStreamRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) provider.StreamError!provider.TranscriptionStream {
        const self: *Http = @ptrCast(@alignCast(ctx));
        if (request.model.shape != .deepgram_ws) {
            return diagnostics.fail("the model {s} does not support streaming transcription", .{request.model.name});
        }
        var prep = try self.prepareRequest(
            request.model,
            "",
            null,
            &.{},
            deepgram_ws.credential_header,
            abort,
            diagnostics,
        );
        defer prep.deinit(self.gpa);

        var uri_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer uri_arena.deinit();
        const url_text = try deepgram_ws.buildUri(uri_arena.allocator(), prep.uri, request);
        const ws_uri = std.Uri.parse(url_text) catch
            return diagnostics.fail("the url of {s} is not valid", .{request.model.name});

        const conn = try self.connectWsWithRefresh(&prep, ws_uri, request.model.name, abort, diagnostics, null);
        errdefer conn.deinit();
        const dg = deepgram_ws.DeepgramStream.create(self.gpa, self.io, conn, abort) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ConcurrencyUnavailable => return diagnostics.fail("cannot start transcription watcher", .{}),
        };
        return dg.asStream();
    }

    fn transcribe(
        ctx: *anyopaque,
        arena: Allocator,
        request: provider.TranscribeApiRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) provider.StreamError![]const u8 {
        const self: *Http = @ptrCast(@alignCast(ctx));
        const Done = union(enum) {
            reply: provider.StreamError![]const u8,
            stop: bool,
            idle: std.Io.Cancelable!void,
        };
        var progress: Progress = .init(self.io);
        var done_buffer: [3]Done = undefined;
        var select: std.Io.Select(Done) = .init(self.io, &done_buffer);
        defer select.cancelDiscard();
        select.concurrent(
            .stop,
            Latch.wait,
            .{ abort, self.io, .none },
        ) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        select.concurrent(
            .idle,
            Progress.waitIdle,
            .{ &progress, self.io, self.options.idle_timeout },
        ) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        select.concurrent(
            .reply,
            transcribeOnce,
            .{ self, arena, request, abort, diagnostics, &progress },
        ) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        while (true) switch (select.await() catch return error.Aborted) {
            .reply => |result| return result,
            .stop => |set| if (set) return error.Aborted,
            .idle => |res| {
                res catch return error.Aborted;
                select.cancelDiscard();
                diagnostics.retryable = true;
                diagnostics.print("the server sent nothing for {f}", .{self.options.idle_timeout});
                return error.Http;
            },
        };
    }

    fn transcribeOnce(
        self: *Http,
        arena: Allocator,
        request: provider.TranscribeApiRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
    ) provider.StreamError![]const u8 {
        if (request.model.shape == .deepgram_ws) {
            return self.transcribeDeepgramWav(arena, request, abort, diagnostics, progress);
        }
        const placement = switch (request.model.shape) {
            .openai_transcriptions => openai_transcriptions.credential_header,
            .deepgram_listen => deepgram_listen.credential_header,
            else => return diagnostics.fail(
                "the model {s} does not support transcription",
                .{request.model.name},
            ),
        };
        var prep = try self.prepareRequest(
            request.model,
            "",
            "application/json",
            &.{},
            placement,
            abort,
            diagnostics,
        );
        defer prep.deinit(self.gpa);
        const built = try self.transcriptionBody(arena, &prep.uri, request, diagnostics);
        defer built.deinit(self.gpa);

        var req: http_client.Request = undefined;
        var response: http_client.Response = undefined;
        const meta = try self.sendWithRefresh(
            &req,
            &response,
            &prep,
            request.model.name,
            built.body,
            built.content_type,
            abort,
            diagnostics,
            progress,
        );
        defer req.deinit();
        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        if (meta.status.class() != .success) {
            return self.handleErrorResponse(
                &req,
                &response,
                reader,
                request.model.name,
                meta,
                diagnostics,
                null,
                null,
                null,
            );
        }
        const text = try self.readTranscriptionBody(
            arena,
            &req,
            &response,
            reader,
            request.model,
            meta,
            abort,
            diagnostics,
            progress,
        );
        log.info(
            "transcribe_done model={s} status={d} total_ms={d} body_bytes={d} reused={}",
            .{
                request.model.name,
                @backingInt(meta.status),
                meta.started.untilNow(self.io, .awake).toMilliseconds(),
                built.body.len,
                meta.reused,
            },
        );
        return text;
    }

    /// Builds the request body, which the caller frees with `gpa`, and adds
    /// the parameters that belong in `uri`.
    fn transcriptionBody(
        self: *Http,
        arena: Allocator,
        uri: *std.Uri,
        request: provider.TranscribeApiRequest,
        diagnostics: *Diagnostics,
    ) provider.StreamError!openai_transcriptions.BuiltBody {
        const format = content.audioFormat(request.media_type) orelse
            return diagnostics.fail("unsupported audio media type: {s}", .{request.media_type});
        if (request.model.shape == .deepgram_listen) {
            uri.* = try deepgram_listen.requestUri(arena, uri.*, request);
            const content_type = try self.gpa.dupe(u8, format.mime);
            errdefer self.gpa.free(content_type);
            return .{ .content_type = content_type, .body = try self.gpa.dupe(u8, request.data) };
        }
        return openai_transcriptions.buildBody(self.gpa, self.io, request) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidMediaType => diagnostics.fail(
                "unsupported audio media type: {s}",
                .{request.media_type},
            ),
            error.InvalidField => diagnostics.fail("invalid transcription request parameter", .{}),
        };
    }

    fn transcribeDeepgramWav(
        self: *Http,
        arena: Allocator,
        request: provider.TranscribeApiRequest,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
    ) provider.StreamError![]const u8 {
        const semi = std.mem.findScalar(u8, request.media_type, ';') orelse request.media_type.len;
        const mime = std.mem.trim(u8, request.media_type[0..semi], " \t");
        if (!std.ascii.eqlIgnoreCase(mime, "audio/wav") and !std.ascii.eqlIgnoreCase(mime, "audio/wave")) {
            return diagnostics.fail(
                "deepgram_ws one-shot transcription requires audio/wav, got {s}",
                .{request.media_type},
            );
        }
        const wav = deepgram_ws.parseWavPcm16Mono(request.data) catch {
            return diagnostics.fail("invalid PCM16 mono WAV audio", .{});
        };

        var stream_abort: Latch = .{};
        var watch_done: std.Io.Event = .unset;
        const Relay = struct {
            fn run(io: std.Io, parent: *Latch, child: *Latch, done: *std.Io.Event) void {
                const Watch = union(enum) {
                    done: std.Io.Cancelable!void,
                    stop: bool,
                };
                var buf: [2]Watch = undefined;
                var select: std.Io.Select(Watch) = .init(io, &buf);
                defer select.cancelDiscard();
                select.concurrent(.done, std.Io.Event.wait, .{ done, io }) catch return;
                select.concurrent(.stop, Latch.wait, .{ parent, io, .none }) catch return;
                while (true) switch (select.await() catch return) {
                    .done => return,
                    .stop => |set| if (set) {
                        child.set(io);
                        return;
                    },
                };
            }
        };
        var abort_relay = self.io.concurrent(Relay.run, .{ self.io, abort, &stream_abort, &watch_done }) catch |err|
            return diagnostics.fail("{s}", .{@errorName(err)});
        defer {
            watch_done.set(self.io);
            abort_relay.await(self.io);
        }

        const stream_handle = try openTranscriptionStream(self, .{
            .model = request.model,
            .language = request.language,
            .prompt = request.prompt,
            .sample_rate = wav.sample_rate,
        }, &stream_abort, diagnostics);
        defer stream_handle.deinit();

        const Sender = struct {
            fn run(
                io: std.Io,
                s: provider.TranscriptionStream,
                pcm: []const u8,
                local_abort: *Latch,
            ) provider.StreamError!void {
                const chunk_size: usize = 8192;
                var offset: usize = 0;
                while (offset < pcm.len) {
                    const end = @min(offset + chunk_size, pcm.len);
                    s.sendAudio(pcm[offset..end]) catch |err| {
                        local_abort.set(io);
                        return err;
                    };
                    offset = end;
                }
                s.finish() catch |err| {
                    local_abort.set(io);
                    return err;
                };
            }
        };

        var send_task = self.io.concurrent(Sender.run, .{ self.io, stream_handle, wav.pcm, &stream_abort }) catch |err|
            return diagnostics.fail("{s}", .{@errorName(err)});
        var send_awaited = false;
        defer if (!send_awaited) {
            stream_abort.set(self.io);
            _ = send_task.await(self.io) catch {};
        };

        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(self.gpa);
        var event_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer event_arena.deinit();
        while (true) {
            _ = event_arena.reset(.retain_capacity);
            const ev = stream_handle.nextEvent(event_arena.allocator()) catch |err| {
                stream_abort.set(self.io);
                const send_res = send_task.await(self.io);
                send_awaited = true;
                if (abort.isSet()) return error.Aborted;
                var err_buf: [512]u8 = undefined;
                const detail = stream_handle.lastError(&err_buf);
                if (detail.len > 0) diagnostics.print("{s}", .{detail});
                if (err == error.Aborted) {
                    try send_res;
                }
                return err;
            };
            progress.mark(self.io);
            switch (ev) {
                .interim => {},
                .final => |segment| {
                    const trimmed = std.mem.trim(u8, segment, " \t\r\n");
                    if (trimmed.len > 0) {
                        if (joined.items.len > 0) try joined.append(self.gpa, ' ');
                        try joined.appendSlice(self.gpa, trimmed);
                    }
                },
                .done => break,
            }
        }
        send_awaited = true;
        send_task.await(self.io) catch |err| {
            if (abort.isSet()) return error.Aborted;
            var err_buf: [512]u8 = undefined;
            const detail = stream_handle.lastError(&err_buf);
            if (detail.len > 0) diagnostics.print("{s}", .{detail});
            return err;
        };
        return arena.dupe(u8, joined.items);
    }

    fn readTranscriptionBody(
        self: *Http,
        arena: Allocator,
        req: *http_client.Request,
        response: *http_client.Response,
        reader: *std.Io.Reader,
        model: *const models.Entry,
        meta: SendMeta,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
    ) provider.StreamError![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        var limited_buf: [8192]u8 = undefined;
        while (out.written().len <= openai_transcriptions.max_response_bytes) {
            const read = reader.readSliceShort(&limited_buf) catch
                return logSendError(model.name, bodyError(req, response), diagnostics, self.io, meta.started);
            if (read == 0) break;
            out.writer.writeAll(limited_buf[0..read]) catch return error.OutOfMemory;
            progress.mark(self.io);
        }
        if (out.written().len > openai_transcriptions.max_response_bytes) {
            return diagnostics.fail("transcription response exceeded size limit", .{});
        }
        if (abort.isSet()) return error.Aborted;
        const parsed = switch (model.shape) {
            .deepgram_listen => deepgram_listen.parseResponse(arena, out.written()),
            else => openai_transcriptions.parseResponse(arena, out.written()),
        };
        return parsed catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResponse => return diagnostics.fail(
                "transcription response was not valid JSON with text",
                .{},
            ),
        };
    }

    fn stream(
        ctx: *anyopaque,
        request: provider.Request,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) provider.StreamError!provider.Finish {
        const self: *Http = @ptrCast(@alignCast(ctx));

        // A blocked socket read ignores both the abort and the idle timeout, so
        // the reply runs in its own task and either one cancels it.
        const Done = union(enum) {
            reply: provider.StreamError!provider.Finish,
            stop: bool,
            idle: std.Io.Cancelable!void,
        };
        var progress: Progress = .init(self.io);
        var done_buffer: [3]Done = undefined;
        var select: std.Io.Select(Done) = .init(self.io, &done_buffer);
        defer select.cancelDiscard();
        select.concurrent(
            .stop,
            Latch.wait,
            .{ abort, self.io, .none },
        ) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        select.concurrent(
            .idle,
            Progress.waitIdle,
            .{ &progress, self.io, self.options.idle_timeout },
        ) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        select.concurrent(
            .reply,
            receive,
            .{ self, request, out, abort, diagnostics, &progress },
        ) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        while (true) switch (select.await() catch return error.Aborted) {
            .reply => |result| return result,
            .stop => |set| if (set) {
                return error.Aborted;
            },
            .idle => {
                // The reply task may also write the diagnostics until it ends.
                select.cancelDiscard();
                diagnostics.retryable = true;
                diagnostics.print("the server sent nothing for {f}", .{self.options.idle_timeout});
                log.warn("idle_timeout model={s} timeout_ms={d}", .{
                    request.model.name,
                    @divTrunc(self.options.idle_timeout.nanoseconds, std.time.ns_per_ms),
                });
                return error.Http;
            },
        };
    }

    fn receive(
        self: *Http,
        request: provider.Request,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
    ) provider.StreamError!provider.Finish {
        return switch (request.model.shape) {
            .openai_transcriptions, .deepgram_listen, .deepgram_ws => diagnostics.fail(
                "the model {s} is a transcription model, not a chat model",
                .{request.model.name},
            ),
            inline .chat_completions, .anthropic_messages, .openai_responses, .gemini => |shape| {
                if (shape == .openai_responses and self.useWebSocket(request.model)) {
                    return self.receiveResponsesWs(request, out, abort, diagnostics, progress);
                }
                const api = Api(shape);
                if (comptime !chains(
                    api,
                )) return self.receiveAs(api, request, out, abort, diagnostics, progress, {}) else {
                    var chain: chaining.Chain = .{};
                    while (true) {
                        return self.receiveAs(api, request, out, abort, diagnostics, progress, &chain) catch |err| {
                            if (err == error.Provider and chain.rejected and chain.allowed) {
                                chain.allowed = false;
                                chain.rejected = false;
                                diagnostics.* = .{};
                                continue;
                            }
                            if (err == error.Provider) if (chain.thinking_rejected) |from| {
                                const next = if (chain.drop_thinking_from) |prev| @min(prev, from) else from;
                                const narrowed = if (chain.drop_thinking_from) |prev| next < prev else true;
                                if (narrowed) {
                                    chain.drop_thinking_from = next;
                                    chain.thinking_rejected = null;
                                    chain.allowed = false;
                                    diagnostics.* = .{};
                                    continue;
                                }
                            };
                            return err;
                        };
                    }
                }
            },
        };
    }

    const PreparedRequest = struct {
        uri: std.Uri,
        placement: models.CredentialHeader,
        owned_token: ?auth.Pending.OwnedResult = null,
        credential: ?[]const u8 = null,
        cred_index: ?usize = null,
        headers: std.ArrayList(std.http.Header) = .empty,

        fn deinit(self: *PreparedRequest, gpa: Allocator) void {
            self.headers.deinit(gpa);
            if (self.credential) |value| gpa.free(value);
            if (self.owned_token) |t| t.deinit(gpa);
            self.* = undefined;
        }
    };

    const SendMeta = struct {
        started: std.Io.Timestamp,
        ttfb_ms: i64,
        reused: bool,
        retry_after: ?u64,
        status: std.http.Status,
    };

    const EventHandler = struct {
        ctx: *anyopaque,
        applyFn: *const fn (ctx: *anyopaque, data: []const u8, out: provider.StreamSink) provider.StreamError!bool,
    };

    fn prepareRequest(
        self: *Http,
        model: *const models.Entry,
        session_id: []const u8,
        accept: ?[]const u8,
        api_headers: []const std.http.Header,
        default_placement: models.CredentialHeader,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) provider.StreamError!PreparedRequest {
        const uri: std.Uri = if (model.url.len > 0)
            std.Uri.parse(
                model.url,
            ) catch return diagnostics.fail("the url of {s} is not valid", .{model.name})
        else
            self.uri;
        var prep: PreparedRequest = .{
            .uri = uri,
            .placement = self.options.credential_header orelse default_placement,
        };
        errdefer prep.deinit(self.gpa);
        if (accept) |value| {
            try prep.headers.append(self.gpa, .{ .name = "accept", .value = value });
        }
        for (api_headers) |header| {
            if (!self.given(header.name)) try prep.headers.append(self.gpa, header);
        }
        const resolved_token: ?[]const u8 = if (self.options.pending_token) |pending| blk: {
            const owned_tok = try pending.resolveOrAbort(self.gpa, self.io, abort);
            prep.owned_token = owned_tok;
            switch (owned_tok.result) {
                .token => |tok| break :blk tok,
                .problem => |reason| {
                    diagnostics.retryable = false;
                    return diagnostics.fail(
                        "the provider {s} is not available: {s}",
                        .{ pending.provider, reason },
                    );
                },
            }
        } else self.options.token;
        if (resolved_token) |token| if (token.len > 0) {
            if (!self.given(prep.placement.name)) {
                const cred = try formatCredential(self.gpa, prep.placement, token);
                prep.credential = cred;
                prep.cred_index = prep.headers.items.len;
                try prep.headers.append(self.gpa, .{ .name = prep.placement.name, .value = cred });
            }
        };
        try prep.headers.appendSlice(self.gpa, self.options.headers);
        if (self.options.session_header) |header| if (session_id.len > 0 and !self.given(header)) {
            try prep.headers.append(self.gpa, .{ .name = header, .value = session_id });
        };
        return prep;
    }

    fn sendWithRefresh(
        self: *Http,
        req: *http_client.Request,
        response: *http_client.Response,
        prep: *PreparedRequest,
        model_name: []const u8,
        body: []u8,
        content_type: []const u8,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
    ) provider.StreamError!SendMeta {
        var started = std.Io.Clock.awake.now(self.io);
        var refreshed = false;
        while (true) {
            started = std.Io.Clock.awake.now(self.io);
            {
                const span = trace.begin("http.wait");
                defer span.end();
                if (abort.isSet()) return error.Aborted;
                progress.mark(self.io);
                log.debug("request_start model={s} body_bytes={d}", .{ model_name, body.len });
                self.send(
                    req,
                    response,
                    prep.uri,
                    body,
                    content_type,
                    prep.headers.items,
                ) catch |err| return logSendError(model_name, err, diagnostics, self.io, started);
                progress.mark(self.io);
            }
            if (response.head.status != .unauthorized or refreshed) break;
            const pending = self.options.pending_token orelse break;
            if (!pending.canRefresh(self.io)) break;
            refreshed = true;
            req.deinit();
            const failed_gen = if (prep.owned_token) |t| t.generation else 0;
            const next = try pending.refreshOrAbort(self.gpa, self.io, failed_gen, abort);
            if (prep.owned_token) |prev| prev.deinit(self.gpa);
            prep.owned_token = next;
            switch (next.result) {
                .problem => |reason| {
                    diagnostics.retryable = false;
                    return diagnostics.fail(
                        "the provider {s} is not available: {s}",
                        .{ pending.provider, reason },
                    );
                },
                .token => |tok| if (tok.len > 0 and !self.given(prep.placement.name)) {
                    const next_cred = try formatCredential(self.gpa, prep.placement, tok);
                    if (prep.credential) |old| self.gpa.free(old);
                    prep.credential = next_cred;
                    if (prep.cred_index) |idx| {
                        prep.headers.items[idx].value = next_cred;
                    } else {
                        prep.cred_index = prep.headers.items.len;
                        try prep.headers.append(self.gpa, .{ .name = prep.placement.name, .value = next_cred });
                    }
                },
            }
        }
        return .{
            .started = started,
            .ttfb_ms = started.untilNow(self.io, .awake).toMilliseconds(),
            .reused = req.reused,
            .retry_after = retryAfter(response.head),
            .status = response.head.status,
        };
    }

    fn handleErrorResponse(
        self: *Http,
        req: *http_client.Request,
        response: *http_client.Response,
        reader: *std.Io.Reader,
        model_name: []const u8,
        meta: SendMeta,
        diagnostics: *Diagnostics,
        chain: ?*chaining.Chain,
        rejects_previous: ?*const fn (std.http.Status, std.json.Value) bool,
        rejects_thinking: ?*const fn (std.http.Status, std.json.Value) ?usize,
    ) provider.StreamError {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var error_buffer: [max_error_bytes]u8 = undefined;
        const raw = error_buffer[0 .. reader.readSliceShort(
            &error_buffer,
        ) catch return logSendError(model_name, bodyError(req, response), diagnostics, self.io, meta.started)];
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch null;
        if (chain) |c| if (value) |parsed| {
            if (rejects_previous) |rejects| {
                c.rejected = c.previous.len > 0 and rejects(meta.status, parsed);
            }
            if (!c.rejected) if (rejects_thinking) |rejects| {
                c.thinking_rejected = rejects(meta.status, parsed);
            };
        };
        const message = if (value) |parsed|
            errorMessage(arena, parsed) catch return error.OutOfMemory
        else
            cleanErrorBody(arena, meta.status, raw) catch return error.OutOfMemory;
        const overflow = contextOverflow(meta.status, raw);
        diagnostics.retryable = !overflow and isRetryableStatus(meta.status);
        const retry_after_ms: ?u64 = if (meta.retry_after) |seconds|
            seconds *| std.time.ms_per_s
        else
            retryAfterFromBody(meta.status, value, message);
        diagnostics.retry_after_ms = retry_after_ms;
        log.warn(
            "request_http_error model={s} status={d} retryable={} overflow={} retry_after_ms={?d}" ++
                " ttfb_ms={d} reused={}",
            .{
                model_name,
                @backingInt(meta.status),
                diagnostics.retryable,
                overflow,
                retry_after_ms,
                meta.ttfb_ms,
                meta.reused,
            },
        );
        if (meta.retry_after) |seconds| {
            return diagnostics.fail(
                "HTTP {d} (retry after {d}s): {s}",
                .{ @backingInt(meta.status), seconds, message },
            );
        }
        const failure = diagnostics.fail("HTTP {d}: {s}", .{ @backingInt(meta.status), message });
        return if (overflow) error.ContextOverflow else failure;
    }

    fn readEventStream(
        self: *Http,
        req: *http_client.Request,
        response: *http_client.Response,
        reader: *std.Io.Reader,
        model_name: []const u8,
        meta: SendMeta,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
        handler: EventHandler,
        out: provider.StreamSink,
    ) provider.StreamError!void {
        var events: sse.Events = .{};
        defer events.deinit(self.gpa);
        while (true) {
            const text = (events.readLine(
                self.gpa,
                reader,
            ) catch |err| return logStreamError(
                model_name,
                err,
                req,
                response,
                diagnostics,
                self.io,
                meta.started,
                meta.reused,
            )) orelse break;
            progress.mark(self.io);
            const data = (events.apply(
                self.gpa,
                text,
            ) catch |err| return logStreamError(
                model_name,
                err,
                req,
                response,
                diagnostics,
                self.io,
                meta.started,
                meta.reused,
            )) orelse continue;
            if (data.len == 0) continue;
            if (abort.isSet()) return error.Aborted;
            if (try handler.applyFn(handler.ctx, data, out)) {
                response.drainBuffered(reader);
                break;
            }
        }
        if (abort.isSet()) return error.Aborted;
    }

    fn receiveAs(
        self: *Http,
        comptime api: type,
        request: provider.Request,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
        chain: ChainOf(api),
    ) provider.StreamError!provider.Finish {
        var prep = try self.prepareRequest(
            request.model,
            request.session_id,
            "text/event-stream",
            api.headers,
            api.credential_header,
            abort,
            diagnostics,
        );
        defer prep.deinit(self.gpa);
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        {
            const span = trace.begin("http.body");
            defer span.end();
            var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch_state.deinit();
            const scratch = scratch_state.allocator();
            if (comptime chains(api)) {
                chain.identify(
                    if (request.model.url.len > 0) request.model.url else self.options.url,
                    prep.headers.items,
                );
                api.writeChainedBody(scratch, &body.writer, request, chain) catch return error.OutOfMemory;
                if (chain.store) for (api.chain_headers) |header| {
                    if (!self.given(header.name)) try prep.headers.append(self.gpa, header);
                };
            } else {
                api.writeBody(scratch, &body.writer, request) catch return error.OutOfMemory;
            }
        }
        trace.count("http.body_bytes", body.written().len);

        var req: http_client.Request = undefined;
        var response: http_client.Response = undefined;
        const meta = try self.sendWithRefresh(
            &req,
            &response,
            &prep,
            request.model.name,
            body.written(),
            "application/json",
            abort,
            diagnostics,
            progress,
        );
        defer req.deinit();
        var transfer_buffer: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        if (meta.status.class() != .success) {
            return self.handleErrorResponse(
                &req,
                &response,
                reader,
                request.model.name,
                meta,
                diagnostics,
                if (comptime chains(api)) chain else null,
                if (comptime chains(api)) api.rejectsPrevious else null,
                if (comptime chains(api) and @hasDecl(api, "rejectsThinking")) api.rejectsThinking else null,
            );
        }

        const stream_span = trace.begin("http.stream");
        defer stream_span.end();
        var parser: api.Parser = .init(self.gpa, diagnostics);
        defer parser.deinit();
        if (comptime chains(api)) parser.chain = chain;
        if (comptime @hasField(api.Parser, "strict_tools")) {
            if (api.stripsStrictNulls(request.model)) parser.strict_tools = request.tools;
        }
        defer parser.usage.report(out);
        const Apply = struct {
            fn call(ctx: *anyopaque, data: []const u8, sink: provider.StreamSink) provider.StreamError!bool {
                const p: *api.Parser = @ptrCast(@alignCast(ctx));
                return p.apply(data, sink);
            }
        };
        errdefer if (comptime chains(api)) {
            chain.rejected = false;
        };
        try self.readEventStream(
            &req,
            &response,
            reader,
            request.model.name,
            meta,
            abort,
            diagnostics,
            progress,
            .{ .ctx = &parser, .applyFn = Apply.call },
            out,
        );
        const finish = try parser.end(out);
        log.info(
            "request_done model={s} status={d} finish={t} ttfb_ms={d} total_ms={d} body_bytes={d} reused={}",
            .{
                request.model.name,
                @backingInt(meta.status),
                finish,
                meta.ttfb_ms,
                meta.started.untilNow(self.io, .awake).toMilliseconds(),
                body.written().len,
                meta.reused,
            },
        );
        return finish;
    }

    fn useWebSocket(self: *const Http, model: *const models.Entry) bool {
        if (model.responses.websocket == true) return true;
        const url = if (model.url.len > 0) model.url else self.options.url;
        return std.ascii.startsWithIgnoreCase(url, "ws://") or
            std.ascii.startsWithIgnoreCase(url, "wss://");
    }

    fn acquireWs(self: *Http, key_hash: [Sha256.digest_length]u8) std.Io.Cancelable!?PooledWs {
        const guard = try self.ws_pool.lockCancelable(self.io);
        defer guard.unlock(self.io);
        guard.value.evictExpired(self.gpa, std.Io.Clock.awake.now(self.io));
        var idx = guard.value.entries.items.len;
        while (idx > 0) {
            idx -= 1;
            if (std.mem.eql(u8, &guard.value.entries.items[idx].key_hash, &key_hash)) {
                return guard.value.entries.orderedRemove(idx);
            }
        }
        return null;
    }

    fn releaseWs(self: *Http, entry: PooledWs) void {
        var owned = entry;
        const guard = self.ws_pool.lock(self.io);
        defer guard.unlock(self.io);
        const now = std.Io.Clock.awake.now(self.io);
        guard.value.evictExpired(self.gpa, now);
        if (guard.value.entries.items.len >= max_idle_ws) {
            var oldest = guard.value.entries.orderedRemove(0);
            oldest.deinit(self.gpa);
        }
        owned.idle_since = now;
        guard.value.entries.append(self.gpa, owned) catch {
            owned.deinit(self.gpa);
        };
    }

    fn refreshPrepToken(
        self: *Http,
        prep: *PreparedRequest,
        pending: *auth.Pending,
        abort: *Latch,
        diagnostics: *Diagnostics,
    ) provider.StreamError!void {
        const failed_gen = if (prep.owned_token) |t| t.generation else 0;
        const next = try pending.refreshOrAbort(self.gpa, self.io, failed_gen, abort);
        if (prep.owned_token) |prev| prev.deinit(self.gpa);
        prep.owned_token = next;
        switch (next.result) {
            .problem => |reason| {
                diagnostics.retryable = false;
                return diagnostics.fail(
                    "the provider {s} is not available: {s}",
                    .{ pending.provider, reason },
                );
            },
            .token => |tok| if (tok.len > 0 and !self.given(prep.placement.name)) {
                const next_cred = try formatCredential(self.gpa, prep.placement, tok);
                if (prep.credential) |old| self.gpa.free(old);
                prep.credential = next_cred;
                if (prep.cred_index) |idx| {
                    prep.headers.items[idx].value = next_cred;
                } else {
                    prep.cred_index = prep.headers.items.len;
                    try prep.headers.append(self.gpa, .{ .name = prep.placement.name, .value = next_cred });
                }
            },
        }
    }

    fn connectWsWithRefresh(
        self: *Http,
        prep: *PreparedRequest,
        ws_uri: std.Uri,
        model_name: []const u8,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: ?*Progress,
    ) provider.StreamError!*ws.Conn {
        var refreshed = false;
        while (true) {
            const started = std.Io.Clock.awake.now(self.io);
            if (abort.isSet()) return error.Aborted;
            if (progress) |p| p.mark(self.io);
            var failure: ws.HandshakeFailure = .{};
            defer failure.deinit(self.gpa);
            const conn = ws.Conn.connect(
                self.gpa,
                &self.client,
                ws_uri,
                .{ .extra_headers = prep.headers.items },
                &failure,
            ) catch |err| {
                if (err == error.HandshakeRejected) {
                    if (failure.status == .unauthorized and !refreshed) {
                        if (self.options.pending_token) |pending| {
                            if (pending.canRefresh(self.io)) {
                                refreshed = true;
                                try self.refreshPrepToken(prep, pending, abort, diagnostics);
                                continue;
                            }
                        }
                    }
                    return self.handleWsHandshakeFailure(model_name, &failure, started, diagnostics);
                }
                return logSendError(model_name, err, diagnostics, self.io, started);
            };
            if (progress) |p| p.mark(self.io);
            return conn;
        }
    }

    fn handleWsHandshakeFailure(
        self: *Http,
        model_name: []const u8,
        failure: *const ws.HandshakeFailure,
        started: std.Io.Timestamp,
        diagnostics: *Diagnostics,
    ) provider.StreamError {
        const status = failure.status orelse .bad_gateway;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const raw = failure.body;
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch null;
        const message = if (value) |parsed|
            errorMessage(arena, parsed) catch return error.OutOfMemory
        else
            cleanErrorBody(arena, status, raw) catch return error.OutOfMemory;
        const overflow = contextOverflow(status, raw);
        diagnostics.retryable = !overflow and isRetryableStatus(status);
        const header_retry = parseRetryAfterHeader(status, failure.retry_after);
        const retry_after_ms: ?u64 = if (header_retry) |seconds|
            seconds *| std.time.ms_per_s
        else
            retryAfterFromBody(status, value, message);
        diagnostics.retry_after_ms = retry_after_ms;
        log.warn(
            "ws_handshake_error model={s} status={d} retryable={} overflow={} elapsed_ms={d}",
            .{
                model_name,
                @backingInt(status),
                diagnostics.retryable,
                overflow,
                started.untilNow(self.io, .awake).toMilliseconds(),
            },
        );
        if (header_retry) |seconds| {
            return diagnostics.fail(
                "HTTP {d} (retry after {d}s): {s}",
                .{ @backingInt(status), seconds, message },
            );
        }
        const fail_err = diagnostics.fail("HTTP {d}: {s}", .{ @backingInt(status), message });
        return if (overflow) error.ContextOverflow else fail_err;
    }

    fn receiveResponsesWs(
        self: *Http,
        request: provider.Request,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
    ) provider.StreamError!provider.Finish {
        var prep = try self.prepareRequest(
            request.model,
            request.session_id,
            null,
            openai_responses.headers,
            openai_responses.credential_header,
            abort,
            diagnostics,
        );
        defer prep.deinit(self.gpa);

        const ws_uri = toWebSocketUri(prep.uri);
        const url_str = if (request.model.url.len > 0) request.model.url else self.options.url;
        const store = !request.warm and (request.model.responses.store orelse false);
        var chain: chaining.Chain = .{};
        var allow_ws_chain = !request.warm;
        var allow_reuse = true;
        var current: ?PooledWs = null;
        defer if (current) |*c| c.deinit(self.gpa);

        for (0..max_ws_attempts) |_| {
            const key_hash = wsKeyHash(url_str, prep.headers.items);
            var reused = false;
            if (current == null) {
                if (allow_reuse) {
                    if (self.acquireWs(key_hash) catch return error.Aborted) |pooled| {
                        current = pooled;
                        reused = true;
                    }
                }
                if (current == null) {
                    const conn = try self.connectWsWithRefresh(
                        &prep,
                        ws_uri,
                        request.model.name,
                        abort,
                        diagnostics,
                        progress,
                    );
                    current = .{ .conn = conn, .key_hash = wsKeyHash(url_str, prep.headers.items) };
                }
            }
            const pooled = &(current orelse unreachable);
            const outcome = try self.runWsResponsesTurn(
                pooled,
                url_str,
                prep.headers.items,
                request,
                store,
                &chain,
                allow_ws_chain,
                reused,
                out,
                abort,
                diagnostics,
                progress,
            );
            switch (outcome) {
                .finished => |finish| {
                    const to_pool = current orelse unreachable;
                    current = null;
                    self.releaseWs(to_pool);
                    return finish;
                },
                .retry_redial => {
                    pooled.deinit(self.gpa);
                    current = null;
                    allow_reuse = false;
                    allow_ws_chain = false;
                    diagnostics.* = .{};
                },
                .retry_full_history => {
                    pooled.last_response_id.clearRetainingCapacity();
                    pooled.last_msg_count = 0;
                    if (store) chain.allowed = false;
                    chain.rejected = false;
                    allow_ws_chain = false;
                    diagnostics.* = .{};
                },
            }
        }
        return diagnostics.failRetryable("websocket responses retries exhausted", .{});
    }

    const WsTurnOutcome = union(enum) {
        finished: provider.Finish,
        retry_redial,
        retry_full_history,
    };

    fn runWsResponsesTurn(
        self: *Http,
        pooled: *PooledWs,
        url_str: []const u8,
        headers: []const std.http.Header,
        request: provider.Request,
        store: bool,
        chain: *chaining.Chain,
        allow_ws_chain: bool,
        reused: bool,
        out: provider.StreamSink,
        abort: *Latch,
        diagnostics: *Diagnostics,
        progress: *Progress,
    ) provider.StreamError!WsTurnOutcome {
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        var turn_input_hash: ?Sha256 = null;
        var used_ws_previous = false;
        {
            const span = trace.begin("http.body");
            defer span.end();
            var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch_state.deinit();
            const scratch = scratch_state.allocator();
            chain.identify(url_str, headers);
            var body_opts: openai_responses.BodyOptions = .{ .websocket = true };
            if (!store and allow_ws_chain and pooled.last_response_id.items.len > 0) {
                const matched = openai_responses.matchesWsPrefix(
                    scratch,
                    request.model,
                    request.messages,
                    pooled.last_msg_count,
                    pooled.last_history_digest,
                ) catch return error.OutOfMemory;
                if (matched) {
                    body_opts.ws_previous = pooled.last_response_id.items;
                    body_opts.ws_start = pooled.last_msg_count;
                    used_ws_previous = true;
                }
            }
            if (!store and !request.warm) {
                turn_input_hash = openai_responses.wsMessagesHash(
                    scratch,
                    request.model,
                    request.messages,
                ) catch return error.OutOfMemory;
            }
            openai_responses.writeChainedBodyWithOptions(
                scratch,
                &body.writer,
                request,
                chain,
                body_opts,
            ) catch return error.OutOfMemory;
        }
        trace.count("http.body_bytes", body.written().len);

        const started = std.Io.Clock.awake.now(self.io);
        if (abort.isSet()) return error.Aborted;
        progress.mark(self.io);
        pooled.conn.writeText(body.written()) catch |err| {
            if (abort.isSet()) return error.Aborted;
            if (reused) return .retry_redial;
            return logSendError(request.model.name, err, diagnostics, self.io, started);
        };

        var turn_done: std.Io.Event = .unset;
        var idle_timed_out: std.atomic.Value(bool) = .init(false);
        var watcher = self.io.concurrent(
            wsShutdownWatcher,
            .{ self.io, pooled.conn, abort, progress, self.options.idle_timeout, &turn_done, &idle_timed_out },
        ) catch |err| return diagnostics.fail("{s}", .{@errorName(err)});
        defer {
            turn_done.set(self.io);
            watcher.await(self.io);
        }

        const stream_span = trace.begin("http.stream");
        defer stream_span.end();
        var parser: openai_responses.Parser = .init(self.gpa, diagnostics);
        defer parser.deinit();
        parser.chain = chain;
        if (openai_responses.stripsStrictNulls(request.model)) parser.strict_tools = request.tools;
        defer parser.usage.report(out);

        var received_any = false;
        while (true) {
            var msg = pooled.conn.readMessage() catch |err| {
                if (abort.isSet()) return error.Aborted;
                if (idle_timed_out.load(.acquire)) {
                    diagnostics.retryable = true;
                    diagnostics.print("the server sent nothing for {f}", .{self.options.idle_timeout});
                    return error.Http;
                }
                if (reused and !received_any) return .retry_redial;
                return logSendError(request.model.name, err, diagnostics, self.io, started);
            };
            defer msg.deinit(self.gpa);
            if (abort.isSet()) return error.Aborted;
            progress.mark(self.io);
            switch (msg) {
                .text => |payload| {
                    received_any = true;
                    if (payload.len == 0) continue;
                    const done = parser.apply(payload, out) catch |err| {
                        if (err == error.Provider and chain.rejected and
                            ((store and chain.allowed) or used_ws_previous))
                        {
                            return .retry_full_history;
                        }
                        return err;
                    };
                    if (done) break;
                },
                .binary => {
                    received_any = true;
                },
                .close, .closed => {
                    if (reused and !received_any) return .retry_redial;
                    break;
                },
            }
        }

        if (abort.isSet()) return error.Aborted;
        const finish = try parser.end(out);
        if (!store and !request.warm and parser.completed_response_id.items.len > 0) {
            if (turn_input_hash) |input_hash| {
                pooled.last_response_id.clearRetainingCapacity();
                try pooled.last_response_id.appendSlice(self.gpa, parser.completed_response_id.items);
                pooled.last_history_digest = parser.wsHistoryDigest(input_hash);
                pooled.last_msg_count = request.messages.len + 1;
            }
        } else {
            pooled.last_response_id.clearRetainingCapacity();
            pooled.last_msg_count = 0;
        }
        log.info(
            "ws_request_done model={s} finish={t} total_ms={d} body_bytes={d} reused={}",
            .{
                request.model.name,
                finish,
                started.untilNow(self.io, .awake).toMilliseconds(),
                body.written().len,
                reused,
            },
        );
        return .{ .finished = finish };
    }

    /// Whether the provider sets a header with this name, which replaces the one of the shape.
    fn formatCredential(
        gpa: Allocator,
        placement: models.CredentialHeader,
        token: []const u8,
    ) Allocator.Error![]u8 {
        return if (placement.scheme) |scheme|
            try gpa.print("{s} {s}", .{ scheme, token })
        else
            try gpa.dupe(u8, token);
    }

    fn given(self: *const Http, name: []const u8) bool {
        for (self.options.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
        }
        return false;
    }

    /// Sends the request and reads the response head. On failure, `req` is
    /// freed and its connection is not reused.
    fn send(
        self: *Http,
        req: *http_client.Request,
        response: *http_client.Response,
        uri: std.Uri,
        body: []u8,
        content_type: []const u8,
        headers: []const std.http.Header,
    ) anyerror!void {
        req.* = try self.client.request(.POST, uri, .{
            .content_type = content_type,
            .extra_headers = headers,
        });
        req.sendBodyComplete(body) catch |err| return drop(req, err);
        response.* = req.receiveHead() catch |err| return drop(req, err);
    }

    fn drop(req: *http_client.Request, err: anyerror) anyerror {
        const cause = http_client.Connection.unwrapError(req.connection, err);
        req.deinit();
        return cause;
    }
};

fn logSendError(
    model: []const u8,
    err: anyerror,
    diagnostics: *Diagnostics,
    io: std.Io,
    started: std.Io.Timestamp,
) provider.StreamError {
    const stream_err = diagnostics.httpError(err);
    if (stream_err != error.Aborted) {
        log.warn("request_error model={s} phase=send err={s} retryable={} elapsed_ms={d}", .{
            model,
            @errorName(err),
            diagnostics.retryable,
            started.untilNow(io, .awake).toMilliseconds(),
        });
    }
    return stream_err;
}

fn logStreamError(
    model: []const u8,
    err: sse.Error,
    req: *http_client.Request,
    response: *http_client.Response,
    diagnostics: *Diagnostics,
    io: std.Io,
    started: std.Io.Timestamp,
    reused: bool,
) provider.StreamError {
    const stream_err = eventError(err, req, response, diagnostics);
    if (stream_err != error.Aborted) {
        log.warn("request_error model={s} phase=stream err={s} retryable={} elapsed_ms={d} reused={}", .{
            model,
            diagnostics.message(),
            diagnostics.retryable,
            started.untilNow(io, .awake).toMilliseconds(),
            reused,
        });
    }
    return stream_err;
}

fn eventError(
    err: sse.Error,
    req: *http_client.Request,
    response: *http_client.Response,
    diagnostics: *Diagnostics,
) provider.StreamError {
    return switch (err) {
        error.ReadFailed => diagnostics.httpError(bodyError(req, response)),
        error.OutOfMemory => error.OutOfMemory,
        error.EventTooLong => diagnostics.fail("an event is longer than {d} bytes", .{sse.max_event_bytes}),
    };
}

fn contextOverflow(status: std.http.Status, body: []const u8) bool {
    if (status != .bad_request and status != .payload_too_large) return false;
    const phrases = [_][]const u8{
        "context_length_exceeded",
        "prompt is too long",
        "maximum context length",
        "context window",
        "input is too long",
        "exceeds the context",
        "exceeds the maximum number of tokens",
    };
    for (phrases) |phrase| {
        if (std.ascii.findIgnoreCase(body, phrase) != null) return true;
    }
    return false;
}

fn isRetryableStatus(status: std.http.Status) bool {
    return isRetryableCode(@backingInt(status));
}

fn isRetryableCode(code: i64) bool {
    return switch (code) {
        408, 429, 500, 502, 503, 504, 520...524, 529 => true,
        else => false,
    };
}

fn isRetryAfterStatus(status: std.http.Status) bool {
    return status == .too_many_requests or status == .service_unavailable;
}

fn parseRetryAfterHeader(status: std.http.Status, value: ?[]const u8) ?u64 {
    if (!isRetryAfterStatus(status)) return null;
    const raw = value orelse return null;
    if (raw.len == 0) return null;
    for (raw) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseUnsigned(u64, raw, 10) catch null;
}

fn toWebSocketUri(uri: std.Uri) std.Uri {
    var out = uri;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        out.scheme = "wss";
    } else if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        out.scheme = "ws";
    }
    return out;
}

fn wsKeyHash(url: []const u8, headers: []const std.http.Header) [Sha256.digest_length]u8 {
    var chain: chaining.Chain = .{};
    chain.identify(url, headers);
    return chain.account;
}

fn wsShutdownWatcher(
    io: std.Io,
    conn: *ws.Conn,
    abort: *Latch,
    progress: *Progress,
    idle_timeout: std.Io.Duration,
    turn_done: *std.Io.Event,
    idle_timed_out: *std.atomic.Value(bool),
) void {
    const Watch = union(enum) {
        done: std.Io.Cancelable!void,
        stop: bool,
        idle: std.Io.Cancelable!void,
    };
    var buf: [3]Watch = undefined;
    var select: std.Io.Select(Watch) = .init(io, &buf);
    defer select.cancelDiscard();
    select.concurrent(.done, std.Io.Event.wait, .{ turn_done, io }) catch return;
    select.concurrent(.stop, Latch.wait, .{ abort, io, .none }) catch return;
    select.concurrent(.idle, Progress.waitIdle, .{ progress, io, idle_timeout }) catch return;
    while (true) switch (select.await() catch return) {
        .done => return,
        .stop => |set| if (set) {
            conn.shutdown();
            return;
        },
        .idle => |res| {
            res catch return;
            idle_timed_out.store(true, .release);
            conn.shutdown();
            return;
        },
    };
}

fn retryAfter(head: http_client.ResponseHead) ?u64 {
    if (!isRetryAfterStatus(head.status)) return null;
    var seconds: ?u64 = null;
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "Retry-After")) continue;
        if (seconds != null or header.value.len == 0) return null;
        for (header.value) |c| if (!std.ascii.isDigit(c)) return null;
        seconds = std.fmt.parseUnsigned(u64, header.value, 10) catch return null;
    }
    return seconds;
}

fn retryAfterFromBody(status: std.http.Status, value: ?std.json.Value, message: []const u8) ?u64 {
    if (!isRetryAfterStatus(status)) return null;
    if (value) |parsed| {
        if (retryAfterFromJson(parsed)) |ms| return ms;
    }
    return retryAfterFromMessage(message);
}

fn retryAfterFromJson(value: std.json.Value) ?u64 {
    var current = value;
    for (0..32) |_| {
        switch (current) {
            .array => |array| if (array.items.len > 0) {
                current = array.items[0];
                continue;
            },
            .object => |object| {
                if (object.get("details")) |details| {
                    if (retryDelayFromDetails(details)) |ms| return ms;
                }
                if (object.get("error") orelse object.get("errors")) |inner| {
                    current = inner;
                    continue;
                }
            },
            else => {},
        }
        break;
    }
    return null;
}

fn retryDelayFromDetails(details: std.json.Value) ?u64 {
    if (details != .array) return null;
    for (details.array.items) |item| {
        if (item != .object) continue;
        const delay = item.object.get("retryDelay") orelse continue;
        if (delay != .string) continue;
        if (parseDurationMs(delay.string)) |ms| return ms;
    }
    return null;
}

fn retryAfterFromMessage(message: []const u8) ?u64 {
    const marker = "please retry in ";
    var rest = message;
    while (std.ascii.findIgnoreCase(rest, marker)) |pos| {
        const after = rest[pos + marker.len ..];
        if (parseLeadingDurationMs(after)) |ms| return ms;
        rest = after;
    }
    return null;
}

fn parseLeadingDurationMs(text: []const u8) ?u64 {
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
    if (i == 0) return null;
    if (i < text.len and text[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {}
        if (i == frac_start) return null;
    }
    const end: usize = if (std.mem.startsWith(u8, text[i..], "ms"))
        i + 2
    else if (std.mem.startsWith(u8, text[i..], "s"))
        i + 1
    else
        return null;
    if (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) return null;
    return parseDurationMs(text[0..end]);
}

fn parseDurationMs(text: []const u8) ?u64 {
    const Unit = enum { ms, s };
    const unit: Unit, const number: []const u8 = if (std.mem.endsWith(u8, text, "ms"))
        .{ .ms, text[0 .. text.len - 2] }
    else if (std.mem.endsWith(u8, text, "s"))
        .{ .s, text[0 .. text.len - 1] }
    else
        return null;

    const dot = std.mem.findScalar(u8, number, '.');
    const whole_str = if (dot) |pos| number[0..pos] else number;
    const frac_str = if (dot) |pos| number[pos + 1 ..] else "";
    if (whole_str.len == 0) return null;
    if (dot != null and frac_str.len == 0) return null;

    var whole: u64 = 0;
    for (whole_str) |c| {
        if (!std.ascii.isDigit(c)) return null;
        whole = whole *| 10 +| (c - '0');
    }

    if (unit == .ms) {
        var has_frac = false;
        for (frac_str) |c| {
            if (!std.ascii.isDigit(c)) return null;
            if (c != '0') has_frac = true;
        }
        return whole +| @as(u64, @intFromBool(has_frac));
    }

    var frac_ms: u64 = 0;
    var scale: u64 = 100;
    var has_sub_ms = false;
    for (frac_str, 0..) |c, i| {
        if (!std.ascii.isDigit(c)) return null;
        const digit: u64 = c - '0';
        if (i < 3) {
            frac_ms += digit * scale;
            scale /= 10;
        } else if (digit != 0) {
            has_sub_ms = true;
        }
    }
    return (whole *| std.time.ms_per_s) +| frac_ms +| @as(u64, @intFromBool(has_sub_ms));
}

/// Shortens HTML error pages (such as Cloudflare 524/502 pages) to their
/// `<title>` text or status phrase. Non-HTML bodies pass through unchanged.
fn cleanErrorBody(arena: Allocator, status: std.http.Status, raw: []const u8) Allocator.Error![]const u8 {
    const trimmed = std.mem.trimStart(u8, raw, " \t\r\n");
    const is_html = std.ascii.startsWithIgnoreCase(trimmed, "<!doctype html") or
        std.ascii.startsWithIgnoreCase(trimmed, "<html");
    if (!is_html) return raw;
    if (std.ascii.findIgnoreCase(trimmed, "<title")) |start_tag| {
        if (std.mem.findScalarPos(u8, trimmed, start_tag, '>')) |gt| {
            const inner_start = gt + 1;
            if (std.ascii.findIgnoreCase(trimmed[inner_start..], "</title>")) |rel_end| {
                const title = std.mem.trim(u8, trimmed[inner_start .. inner_start + rel_end], " \t\r\n");
                if (title.len > 0) {
                    var out: std.ArrayList(u8) = .empty;
                    var prev_space = false;
                    for (title) |ch| {
                        if (std.ascii.isWhitespace(ch)) {
                            if (!prev_space) try out.append(arena, ' ');
                            prev_space = true;
                        } else {
                            try out.append(arena, ch);
                            prev_space = false;
                        }
                    }
                    return out.items;
                }
            }
        }
    }
    return status.phrase() orelse "HTML error page";
}

/// Whether a parsed JSON SSE error payload describes a transient server,
/// overload, or rate-limit condition safe to retry.
pub fn isRetryableErrorValue(value: std.json.Value) bool {
    return isRetryableErrorValueBounded(value, 16);
}

fn isRetryableErrorValueBounded(value: std.json.Value, depth: u8) bool {
    if (depth == 0) return false;
    switch (value) {
        .array => |array| {
            for (array.items) |item| if (isRetryableErrorValueBounded(item, depth - 1)) return true;
            return false;
        },
        .object => |object| {
            if (object.get("error")) |inner| if (isRetryableErrorValueBounded(inner, depth - 1)) return true;
            if (object.get("errors")) |inner| if (isRetryableErrorValueBounded(inner, depth - 1)) return true;
            if (object.get("code")) |code| if (isRetryableErrorCode(code)) return true;
            if (object.get("type")) |kind| if (kind == .string and isRetryableErrorName(kind.string)) return true;
            if (object.get("status")) |st| if (st == .string and isRetryableErrorName(st.string)) return true;
            if (object.get("message")) |msg| if (msg == .string and isRetryableErrorMessage(msg.string)) return true;
            return false;
        },
        .string => |text| return isRetryableErrorMessage(text),
        else => return false,
    }
}

pub fn isRetryableErrorCode(code: std.json.Value) bool {
    return switch (code) {
        .integer => |n| isRetryableCode(n),
        .string => |s| isRetryableErrorName(s),
        else => false,
    };
}

fn isRetryableErrorName(name: []const u8) bool {
    const names = [_][]const u8{
        "overloaded_error",
        "api_error",
        "rate_limit_error",
        "server_error",
        "internal_error",
        "rate_limit_exceeded",
        "too_many_requests",
        "overloaded",
        "UNAVAILABLE",
        "RESOURCE_EXHAUSTED",
        "INTERNAL",
        "DEADLINE_EXCEEDED",
    };
    for (names) |known| if (std.ascii.eqlIgnoreCase(name, known)) return true;
    return false;
}

fn isRetryableErrorMessage(message: []const u8) bool {
    const phrases = [_][]const u8{
        "overloaded",
        "rate limit",
        "too many requests",
        "try again",
        "service unavailable",
        "temporarily unavailable",
        "bad gateway",
        "gateway timeout",
        "internal server error",
    };
    for (phrases) |phrase| if (std.ascii.findIgnoreCase(message, phrase) != null) return true;
    return false;
}

/// Whether the shape `api` can continue a stored reply.
fn chains(comptime api: type) bool {
    return @hasDecl(api, "writeChainedBody");
}

fn ChainOf(comptime api: type) type {
    return if (chains(api)) *chaining.Chain else void;
}

/// The request body, the stream parser and the credential header of a shape.
fn Api(comptime shape: models.Shape) type {
    return switch (shape) {
        .chat_completions => chat_completions,
        .anthropic_messages => anthropic_messages,
        .openai_responses => openai_responses,
        .gemini => gemini,
        .openai_transcriptions, .deepgram_listen, .deepgram_ws => comptime unreachable,
    };
}

/// When the reply last made progress, shared between the reply and the idle watch.
const Progress = struct {
    /// Nanoseconds on the awake clock.
    last: std.atomic.Value(i64),

    fn init(io: std.Io) Progress {
        return .{ .last = .init(now(io)) };
    }

    fn mark(self: *Progress, io: std.Io) void {
        self.last.store(now(io), .monotonic);
    }

    /// Returns once no progress was made for `timeout`.
    fn waitIdle(self: *Progress, io: std.Io, timeout: std.Io.Duration) std.Io.Cancelable!void {
        while (true) {
            const idle = now(io) - self.last.load(.monotonic);
            if (idle >= timeout.nanoseconds) {
                return;
            }
            try io.sleep(.fromNanoseconds(timeout.nanoseconds - idle), .awake);
        }
    }

    fn now(io: std.Io) i64 {
        return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    }
};

/// A failed body read keeps its cause on the response or the connection.
fn bodyError(req: *http_client.Request, response: *http_client.Response) anyerror {
    return response.bodyErr() orelse req.connection.?.cause(error.ReadFailed);
}

/// The items of the state array of `assistant`, without its brackets, when
/// `model` produced the state; else empty.
pub fn stateItems(assistant: provider.Assistant, model: *const models.Entry) []const u8 {
    const state = assistant.state orelse return "";
    if (state.shape != model.shape or !model.isNamed(state.model)) return "";
    const array = std.mem.trim(u8, state.json, " \n");
    if (array.len < 2) return "";
    return std.mem.trim(u8, array[1 .. array.len - 1], " \n");
}

/// Writes the parts joined as one JSON string.
pub fn writeString(json: *std.json.Stringify, parts: []const []const u8) std.Io.Writer.Error!void {
    try json.beginWriteRaw();
    try json.writer.writeByte('"');
    for (parts) |part| try std.json.Stringify.encodeJsonStringChars(part, .{}, json.writer);
    try json.writer.writeByte('"');
    json.endWriteRaw();
}

/// Writes `image` as a `data:<media_type>;base64,<data>` JSON string.
pub fn writeDataUrl(json: *std.json.Stringify, image: anytype) std.Io.Writer.Error!void {
    return writeString(json, &.{ "data:", image.media_type, ";base64,", image.data });
}

/// `args_json` when it is one JSON object, else `{}`.
pub fn argsObject(args_json: []const u8) []const u8 {
    return if (isObject(args_json)) args_json else "{}";
}

/// Resets `arena` and parses one SSE JSON payload into `T`.
pub fn parseEvent(
    comptime T: type,
    arena: *std.heap.ArenaAllocator,
    payload: []const u8,
    diagnostics: *Diagnostics,
) provider.StreamError!T {
    _ = arena.reset(.{ .retain_with_limit = 64 * 1024 });
    return std.json.parseFromSliceLeaky(
        T,
        arena.allocator(),
        payload,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => diagnostics.fail("bad event from the server: {s}", .{payload[0..@min(payload.len, 200)]}),
    };
}

/// Records retryability and fails with the message from a JSON SSE error payload.
pub fn failStreamError(
    arena: Allocator,
    diagnostics: *Diagnostics,
    value: std.json.Value,
) provider.StreamError {
    diagnostics.retryable = isRetryableErrorValue(value);
    return diagnostics.fail("{s}", .{try errorMessage(arena, value)});
}

/// The usage of one reply, which the sink gets once.
pub const UsageReport = struct {
    counts: provider.Usage = .{},
    reported: bool = false,

    /// Hands the counts to the sink, the first time it is called and only
    /// when the server reported some.
    pub fn report(self: *UsageReport, out: provider.StreamSink) void {
        if (self.reported or self.counts.total() == 0) {
            return;
        }
        self.reported = true;
        out.reportUsage(self.counts);
    }
};

/// Whether `text` is one JSON object. History from another API or a hook may hold any text.
pub fn isObject(text: []const u8) bool {
    var buffer: [512]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var scanner: std.json.Scanner = .initCompleteInput(fixed.allocator(), text);
    defer scanner.deinit();
    if ((scanner.next() catch return false) != .object_begin) return false;
    while (true) {
        if ((scanner.next() catch return false) == .end_of_document) return true;
    }
}

/// The message of an Anthropic or OpenAI `{"error":{"message":...}}`, a Cloudflare
/// `{"errors":[{"message":...}]}` error, or the error as JSON text.
pub fn errorMessage(arena: Allocator, value: std.json.Value) Allocator.Error![]const u8 {
    var current = value;
    for (0..32) |_| {
        switch (current) {
            .string => |text| return text,
            .array => |array| if (array.items.len > 0) {
                current = array.items[0];
                continue;
            },
            .object => |object| if (object.get("error") orelse object.get("errors") orelse object.get("message")) |in| {
                current = in;
                continue;
            },
            else => {},
        }
        break;
    }
    return std.json.Stringify.valueAlloc(arena, current, .{});
}

const testing = std.testing;

pub const test_model: models.Entry = .{
    .name = "model",
    .id = "org/model",
    .provider = "fake",
    .levels = .init(.{ .off = "none", .low = "low", .medium = null, .high = "high", .max = "max" }),
    .max_output = 4096,
};

/// Feeds the event stream `events` to a new parser and returns how the reply ended.
pub fn replay(comptime Parser: type, recorder: *Recorder, events: []const u8) provider.StreamError!provider.Finish {
    var diagnostics: Diagnostics = .{};
    var parser: Parser = .init(testing.allocator, &diagnostics);
    defer parser.deinit();
    const out = recorder.sink();
    try feed(testing.allocator, &parser, out, events);
    return parser.end(out);
}

/// Feeds the events of the event stream `events` to `parser` until one ends the reply.
pub fn feed(gpa: Allocator, parser: anytype, out: provider.StreamSink, events: []const u8) provider.StreamError!void {
    var reader: std.Io.Reader = .fixed(events);
    var framing: sse.Events = .{};
    defer framing.deinit(gpa);
    while (framing.next(
        gpa,
        &reader,
    ) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Provider) |data| {
        if (data.len > 0 and try parser.apply(data, out)) return;
    }
}

/// The body that the shape `api` writes for `request`, parsed.
pub fn bodyOf(comptime api: type, arena: Allocator, request: provider.Request) !std.json.ObjectMap {
    var body: std.Io.Writer.Allocating = .init(arena);
    try api.writeBody(arena, &body.writer, request);
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, body.written(), .{})).object;
}

pub fn expectJson(expected: []const u8, actual: std.json.Value) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(actual, .{}, &writer);
    try testing.expectEqualStrings(expected, writer.buffered());
}

/// Records stream callbacks sent to a sink for test assertions.
pub const Recorder = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(provider.ToolCall) = .empty,
    call_starts: std.ArrayList(CallStart) = .empty,
    call_deltas: std.ArrayList(CallDelta) = .empty,
    usage: ?provider.Usage = null,
    usage_reports: usize = 0,
    state: ?provider.State = null,
    /// Set when the first text arrives.
    abort: ?Abort = null,

    pub const CallStart = struct {
        id: []u8,
        name: []u8,

        fn deinit(self: CallStart, gpa: Allocator) void {
            gpa.free(self.id);
            gpa.free(self.name);
        }
    };

    pub const CallDelta = struct {
        id: []u8,
        delta: []u8,

        fn deinit(self: CallDelta, gpa: Allocator) void {
            gpa.free(self.id);
            gpa.free(self.delta);
        }
    };

    pub const Abort = struct {
        latch: *Latch,
        io: std.Io,
    };

    pub fn deinit(self: *Recorder) void {
        self.text.deinit(self.gpa);
        self.thinking.deinit(self.gpa);
        for (self.calls.items) |call| call.deinit(self.gpa);
        self.calls.deinit(self.gpa);
        for (self.call_starts.items) |start| start.deinit(self.gpa);
        self.call_starts.deinit(self.gpa);
        for (self.call_deltas.items) |delta| delta.deinit(self.gpa);
        self.call_deltas.deinit(self.gpa);
        if (self.state) |state| state.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn sink(self: *Recorder) provider.StreamSink {
        return .{
            .ctx = self,
            .text_delta = onText,
            .thinking_delta = onThinking,
            .tool_call_start = onCallStart,
            .tool_call_delta = onCallDelta,
            .tool_call = onCall,
            .usage = onUsage,
            .state = onState,
        };
    }

    fn onState(ctx: *anyopaque, state: provider.State) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        if (self.state) |prev| prev.deinit(self.gpa);
        self.state = state.dupe(self.gpa) catch unreachable;
    }

    fn onUsage(ctx: *anyopaque, usage: provider.Usage) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.usage = usage;
        self.usage_reports += 1;
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.gpa, delta) catch unreachable;
        if (self.abort) |abort| abort.latch.set(abort.io);
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.thinking.appendSlice(self.gpa, delta) catch unreachable;
    }

    fn onCallStart(ctx: *anyopaque, id: []const u8, name: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.call_starts.append(self.gpa, .{
            .id = self.gpa.dupe(u8, id) catch unreachable,
            .name = self.gpa.dupe(u8, name) catch unreachable,
        }) catch unreachable;
    }

    fn onCallDelta(ctx: *anyopaque, id: []const u8, delta: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.call_deltas.append(self.gpa, .{
            .id = self.gpa.dupe(u8, id) catch unreachable,
            .delta = self.gpa.dupe(u8, delta) catch unreachable,
        }) catch unreachable;
    }

    fn onCall(ctx: *anyopaque, call: provider.ToolCall) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls.append(self.gpa, call.dupe(self.gpa) catch unreachable) catch unreachable;
    }
};

/// A server on a free loopback port. Skips the test in sandboxes that deny binding to a port.
fn listen(io: std.Io) !std.Io.net.Server {
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    return address.listen(io, .{}) catch |err| switch (err) {
        error.Unexpected => error.SkipZigTest,
        else => |e| e,
    };
}

/// Serves one canned HTTP response on a local port and records the request.
const TestServer = struct {
    io: std.Io,
    server: std.Io.net.Server,
    response: []const u8,
    /// Keeps the connection open after the response until `deinit`, or for 10 s at most.
    stall: bool,
    /// Set once the request arrives.
    abort: ?*Latch = null,
    request: std.ArrayList(u8) = .empty,
    task: std.Io.Future(anyerror!void),
    url_buffer: [64]u8 = undefined,

    fn start(self: *TestServer, io: std.Io, response: []const u8, stall: bool) !void {
        self.* = .{ .io = io, .server = try listen(io), .response = response, .stall = stall, .task = undefined };
        self.task = try io.concurrent(respond, .{self});
    }

    fn deinit(self: *TestServer) void {
        // ziglint-ignore: Z026
        self.task.cancel(self.io) catch {};
        self.server.deinit(self.io);
        self.request.deinit(testing.allocator);
        self.* = undefined;
    }

    /// Waits for the response to be sent and returns the request.
    fn received(self: *TestServer) ![]const u8 {
        try self.task.await(self.io);
        return self.request.items;
    }

    fn url(self: *TestServer) []const u8 {
        return std.mem.print(
            &self.url_buffer,
            "http://127.0.0.1:{d}/chat",
            .{self.server.socket.address.getPort()},
        ) catch unreachable;
    }

    fn respond(self: *TestServer) anyerror!void {
        const connection = try self.server.accept(self.io);
        defer connection.close(self.io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(self.io, &read_buffer);
        try readRequest(&reader.interface, &self.request);
        if (self.abort) |abort| abort.set(self.io);
        try reply(self.io, connection, self.response);
        if (self.stall) {
            try self.io.sleep(.fromSeconds(10), .awake);
        }
    }
};

/// Appends one HTTP request with a content-length body to `out`.
fn readRequest(reader: *std.Io.Reader, out: *std.ArrayList(u8)) !void {
    var length: usize = 0;
    while (true) {
        const line = try reader.takeDelimiterInclusive('\n');
        try out.appendSlice(testing.allocator, line);
        if (std.mem.eql(u8, line, "\r\n")) {
            break;
        }
        const name = "content-length:";
        if (std.ascii.startsWithIgnoreCase(line, name)) {
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \r\n"), 10);
        }
    }
    try out.appendSlice(testing.allocator, try reader.take(length));
}

fn reply(io: std.Io, connection: std.Io.net.Stream, response: []const u8) !void {
    var write_buffer: [4096]u8 = undefined;
    var writer = connection.writer(io, &write_buffer);
    try writer.interface.writeAll(response);
    try writer.interface.flush();
}

fn dropSecondReply(io: std.Io, server: *std.Io.net.Server, response: []const u8, requests: *usize) !void {
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(testing.allocator);
    {
        const connection = try server.accept(io);
        defer connection.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(io, &read_buffer);
        try readRequest(&reader.interface, &request);
        requests.* += 1;
        try reply(io, connection, response);
        try readRequest(&reader.interface, &request);
        requests.* += 1;
    }
    try serveResponses(io, server, &.{}, requests);
}

const stream_head = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n";

/// Streams one request with a user prompt to `url`.
fn streamPrompt(
    io: std.Io,
    recorder: *Recorder,
    url: []const u8,
    abort: *Latch,
    diagnostics: *Diagnostics,
) provider.StreamError!provider.Finish {
    return streamPromptWithin(io, recorder, .{ .url = url, .token = "secret" }, abort, diagnostics);
}

fn streamPromptWithin(
    io: std.Io,
    recorder: *Recorder,
    options: Options,
    abort: *Latch,
    diagnostics: *Diagnostics,
) provider.StreamError!provider.Finish {
    var chat = Http.init(testing.allocator, io, options) catch unreachable;
    defer chat.deinit();
    const client = chat.asProvider();
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    return client.stream(
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
        recorder.sink(),
        abort,
        diagnostics,
    );
}

test "a streamed reply reaches the sink and the request carries the token and the body" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"}}]}
        \\
        \\data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call-a","function":{"name":"bash",
        \\data: "arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: [DONE]
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectEqual(
        provider.Finish.tool_calls,
        try streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics),
    );
    try testing.expectEqualStrings("hi", recorder.text.items);
    try testing.expectEqualStrings("bash", recorder.calls.items[0].name);

    const request = try server.received();
    try testing.expectStringStartsWith(request, "POST /chat HTTP/1.1\r\n");
    try testing.expect(std.mem.find(u8, request, "\r\nauthorization: Bearer secret\r\n") != null);
    try testing.expectStringEndsWith(
        request,
        "\"reasoning_effort\":\"none\",\"max_completion_tokens\":4096,\"messages\":[{\"role\":\"system\"," ++
            "\"content\":\"\"},{\"role\":\"user\",\"content\":\"hi\"}]}",
    );
}

test "a redirect of a generation request is not followed, so the credential stays with the server" {
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        "HTTP/1.1 307 Temporary Redirect\r\nlocation: http://127.0.0.1:1/elsewhere\r\ncontent-length: 0\r\n\r\n",
        false,
    );
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Provider, streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics));
    try testing.expectEqualStrings("HTTP 307: ", diagnostics.message());
    try testing.expectEqual(1, std.mem.count(u8, try server.received(), "POST "));
}

test "a model that sets a url is asked there" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    var chat: Http = try .init(testing.allocator, testing.io, .{ .url = "http://127.0.0.1:1/unused", .token = null });
    defer chat.deinit();
    var model = test_model;
    model.url = server.url();
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    _ = try chat.asProvider().stream(
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &model },
        recorder.sink(),
        &abort,
        &diagnostics,
    );
    try testing.expectEqualStrings("hi", recorder.text.items);
    try testing.expectStringStartsWith(try server.received(), "POST /chat HTTP/1.1\r\n");
}

test "a request without a token carries no authorization header" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    _ = try streamPromptWithin(testing.io, &recorder, .{ .url = server.url(), .token = null }, &abort, &diagnostics);
    try testing.expectEqualStrings("hi", recorder.text.items);
    try testing.expectEqual(null, std.mem.find(u8, try server.received(), "uthorization"));
}

test "a model of the Anthropic shape is asked with its API version and the token in x-api-key" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\event: message_delta
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}
        \\
        \\event: message_stop
        \\data: {"type":"message_stop"}
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    var client: Http = try .init(testing.allocator, testing.io, .{ .url = server.url(), .token = "secret" });
    defer client.deinit();
    var model = test_model;
    model.shape = .anthropic_messages;
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &model },
            recorder.sink(),
            &abort,
            &diagnostics,
        ),
    );
    const request = try server.received();
    try testing.expect(std.mem.find(u8, request, "\r\nx-api-key: secret\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\nanthropic-version: ") != null);
    try testing.expectEqual(null, std.mem.find(u8, request, "uthorization"));
    try testing.expect(std.mem.find(u8, request, "\"max_tokens\":4096") != null);
}

test "a provider header replaces the header of the shape with the same name" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}
        \\
        \\data: {"type":"message_stop"}
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    const options: Options = .{
        .url = server.url(),
        .token = "secret",
        .headers = &.{
            .{ .name = "Anthropic-Version", .value = "2099-01-01" },
            .{ .name = "X-API-Key", .value = "other" },
        },
    };
    var client: Http = try .init(testing.allocator, testing.io, options);
    defer client.deinit();
    var model = test_model;
    model.shape = .anthropic_messages;
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    _ = try client.asProvider().stream(
        .{ .system = "", .messages = &messages, .tools = .empty, .model = &model },
        recorder.sink(),
        &abort,
        &diagnostics,
    );
    const request = try server.received();
    try testing.expect(std.mem.find(u8, request, "\r\nAnthropic-Version: 2099-01-01\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\nX-API-Key: other\r\n") != null);
    try testing.expectEqual(null, std.mem.find(u8, request, ": 2026-"));
    try testing.expectEqual(null, std.mem.find(u8, request, "secret"));
}

test "credential header uses provider override, shape default or winning extra header" {
    const Case = struct { shape: models.Shape, options: Options, sent: []const u8, unsent: []const []const u8 };
    const custom: models.CredentialHeader = .{ .name = "x-gateway-key" };
    const bearer: models.CredentialHeader = .{ .name = "authorization", .scheme = "Bearer" };
    const cases = [_]Case{
        .{
            .shape = .anthropic_messages,
            .options = .{ .url = "", .token = "secret", .credential_header = bearer },
            .sent = "\r\nauthorization: Bearer secret\r\n",
            .unsent = &.{"x-api-key"},
        },
        .{
            .shape = .openai_responses,
            .options = .{ .url = "", .token = "secret", .credential_header = bearer },
            .sent = "\r\nauthorization: Bearer secret\r\n",
            .unsent = &.{},
        },
        .{
            .shape = .openai_responses,
            .options = .{ .url = "", .token = "secret" },
            .sent = "\r\nauthorization: Bearer secret\r\n",
            .unsent = &.{},
        },
        .{
            .shape = .chat_completions,
            .options = .{ .url = "", .token = "secret", .credential_header = custom },
            .sent = "\r\nx-gateway-key: secret\r\n",
            .unsent = &.{"uthorization"},
        },
        .{
            .shape = .anthropic_messages,
            .options = .{ .url = "", .token = "secret", .credential_header = custom },
            .sent = "\r\nx-gateway-key: secret\r\n",
            .unsent = &.{"x-api-key"},
        },
        .{
            .shape = .chat_completions,
            .options = .{
                .url = "",
                .token = "secret",
                .headers = &.{.{ .name = "Authorization", .value = "Basic abc" }},
            },
            .sent = "\r\nAuthorization: Basic abc\r\n",
            .unsent = &.{"secret"},
        },
        .{
            .shape = .chat_completions,
            .options = .{
                .url = "",
                .token = "secret",
                .credential_header = custom,
                .headers = &.{.{ .name = "X-Gateway-Key", .value = "mine" }},
            },
            .sent = "\r\nX-Gateway-Key: mine\r\n",
            .unsent = &.{"secret"},
        },
        .{
            .shape = .anthropic_messages,
            .options = .{ .url = "", .token = "" },
            .sent = "\r\naccept: text/event-stream\r\n",
            .unsent = &.{"x-api-key"},
        },
        .{
            .shape = .gemini,
            .options = .{ .url = "", .token = "secret" },
            .sent = "\r\nx-goog-api-key: secret\r\n",
            .unsent = &.{"uthorization"},
        },
        .{
            .shape = .gemini,
            .options = .{ .url = "", .token = "secret", .credential_header = custom },
            .sent = "\r\nx-gateway-key: secret\r\n",
            .unsent = &.{"x-goog-api-key"},
        },
    };
    inline for (cases) |case| {
        var server: TestServer = undefined;
        try server.start(testing.io, stream_head ++ switch (case.shape) {
            .chat_completions => "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
            .anthropic_messages => "data: {\"type\":\"message_delta\"," ++
                "\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n",
            .openai_responses => "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
            .gemini => "data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n",
            .openai_transcriptions, .deepgram_listen, .deepgram_ws => unreachable,
        }, false);
        defer server.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        var options = case.options;
        options.url = server.url();
        var client: Http = try .init(testing.allocator, testing.io, options);
        defer client.deinit();
        var model = test_model;
        model.shape = case.shape;
        const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
        try testing.expectEqual(
            provider.Finish.stop,
            try client.asProvider().stream(
                .{ .system = "", .messages = &messages, .tools = .empty, .model = &model },
                recorder.sink(),
                &abort,
                &diagnostics,
            ),
        );
        const request = try server.received();
        try testing.expect(std.mem.find(u8, request, case.sent) != null);
        for (case.unsent) |text| try testing.expectEqual(null, std.ascii.findIgnoreCase(request, text));
        try testing.expectEqual(1, std.mem.count(u8, request, case.sent));
    }
}

test "pending token waits for resolution, fails on error, and aborts on cancel" {
    const custom: models.CredentialHeader = .{ .name = "x-gateway-key" };
    {
        var server: TestServer = undefined;
        try server.start(
            testing.io,
            stream_head ++ "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
            false,
        );
        defer server.deinit();
        var pending: auth.Pending = .{
            .provider = "mock",
            .argv = &.{},
            .state = .init(.{ .arena = .init(testing.allocator) }),
        };
        defer pending.state.inner.arena.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        var client: Http = try .init(testing.allocator, testing.io, .{
            .url = server.url(),
            .token = null,
            .pending_token = &pending,
            .credential_header = custom,
        });
        defer client.deinit();
        const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
        const Runner = struct {
            fn go(
                p: provider.Provider,
                req: provider.Request,
                out: provider.StreamSink,
                a: *Latch,
                d: *Diagnostics,
            ) provider.StreamError!provider.Finish {
                return p.stream(req, out, a, d);
            }
        };
        var task = try testing.io.concurrent(Runner.go, .{
            client.asProvider(),
            provider.Request{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
            recorder.sink(),
            &abort,
            &diagnostics,
        });
        pending.resolveNow(testing.io, .{ .token = "late-secret" });
        try testing.expectEqual(provider.Finish.stop, try task.await(testing.io));
        const received = try server.received();
        try testing.expect(std.mem.find(u8, received, "\r\nx-gateway-key: late-secret\r\n") != null);
    }
    {
        var pending: auth.Pending = .{
            .provider = "mock",
            .argv = &.{},
            .state = .init(.{ .arena = .init(testing.allocator) }),
        };
        defer pending.state.inner.arena.deinit();
        pending.resolveNow(testing.io, .{ .problem = "its auth command failed" });
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        var client: Http = try .init(testing.allocator, testing.io, .{
            .url = "http://127.0.0.1:1/unused",
            .token = null,
            .pending_token = &pending,
        });
        defer client.deinit();
        const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
        try testing.expectError(
            error.Provider,
            client.asProvider().stream(
                .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
                recorder.sink(),
                &abort,
                &diagnostics,
            ),
        );
        try testing.expect(!diagnostics.retryable);
        try testing.expectEqualStrings(
            "the provider mock is not available: its auth command failed",
            diagnostics.message(),
        );
    }
    {
        var pending: auth.Pending = .{
            .provider = "mock",
            .argv = &.{},
            .state = .init(.{ .arena = .init(testing.allocator) }),
        };
        defer pending.state.inner.arena.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        var client: Http = try .init(testing.allocator, testing.io, .{
            .url = "http://127.0.0.1:1/unused",
            .token = null,
            .pending_token = &pending,
        });
        defer client.deinit();
        const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
        const Runner = struct {
            fn go(
                p: provider.Provider,
                req: provider.Request,
                out: provider.StreamSink,
                a: *Latch,
                d: *Diagnostics,
            ) provider.StreamError!provider.Finish {
                return p.stream(req, out, a, d);
            }
        };
        var task = try testing.io.concurrent(Runner.go, .{
            client.asProvider(),
            provider.Request{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
            recorder.sink(),
            &abort,
            &diagnostics,
        });
        abort.set(testing.io);
        try testing.expectError(error.Aborted, task.await(testing.io));
    }
}

test "HTTP 401 refreshes a command-backed token and retries once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    const token_file = try std.Io.Dir.path.join(arena, &.{ root, "token" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "stale-token\n" });

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var commands: auth.Commands = try .init(testing.allocator, testing.io, &env, &.{
        .{ .provider = "mock", .command = &.{ "/bin/sh", "-c", try arena.print("cat \"{s}\"", .{token_file}) } },
    }, null, .fromSeconds(5));
    defer commands.deinit();
    commands.start(null);
    defer commands.stop();

    const pending = commands.find("mock").?;
    const initial = try pending.wait(testing.allocator, testing.io);
    defer initial.deinit(testing.allocator);
    try testing.expectEqualStrings("stale-token", initial.result.token);

    const TwoStepServer = struct {
        const Self = @This();
        io: std.Io,
        dir: std.Io.Dir,
        listener: std.Io.net.Server,
        task: std.Io.Future(void),
        url_buf: [64]u8 = undefined,
        url_len: usize = 0,
        saw_fresh: bool = false,

        fn start(self: *Self, io: std.Io, dir: std.Io.Dir) !void {
            self.io = io;
            self.dir = dir;
            self.saw_fresh = false;
            const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
            self.listener = try addr.listen(io, .{ .reuse_address = true });
            const text = std.mem.print(
                &self.url_buf,
                "http://127.0.0.1:{d}/v1/chat/completions",
                .{self.listener.socket.address.getPort()},
            ) catch unreachable;
            self.url_len = text.len;
            self.task = try io.concurrent(serve, .{self});
        }

        fn deinit(self: *Self) void {
            self.task.cancel(self.io);
            self.listener.deinit(self.io);
            self.* = undefined;
        }

        fn serve(self: *Self) void {
            for (0..2) |attempt| {
                const stream = self.listener.accept(self.io) catch return;
                defer stream.close(self.io);
                var rbuf: [4096]u8 = undefined;
                var reader = stream.reader(self.io, &rbuf);
                var raw: std.ArrayList(u8) = .empty;
                defer raw.deinit(testing.allocator);
                readRequest(&reader.interface, &raw) catch return;
                if (attempt == 0) {
                    self.dir.writeFile(self.io, .{ .sub_path = "token", .data = "fresh-token\n" }) catch return;
                    const resp = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\n" ++
                        "Connection: close\r\nContent-Length: 25\r\n\r\n{\"error\":\"invalid_token\"}";
                    reply(self.io, stream, resp) catch return;
                } else {
                    self.saw_fresh = std.mem.find(u8, raw.items, "authorization: Bearer fresh-token\r\n") != null;
                    const resp = stream_head ++ "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n";
                    reply(self.io, stream, resp) catch return;
                }
            }
        }
    };

    var server: TwoStepServer = undefined;
    try server.start(testing.io, tmp.dir);
    defer server.deinit();

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};
    var client: Http = try .init(testing.allocator, testing.io, .{
        .url = server.url_buf[0..server.url_len],
        .token = null,
        .pending_token = pending,
    });
    defer client.deinit();
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model },
            recorder.sink(),
            &abort,
            &diagnostics,
        ),
    );
    server.task.await(testing.io);
    try testing.expect(server.saw_fresh);
}

test "every shape parses SSE framing, skips empty events and rejects truncated streams" {
    const Case = struct { shape: models.Shape, events: []const u8, finish: ?provider.Finish };
    const cases = [_]Case{
        .{
            .shape = .chat_completions,
            .events = ": ping\r\n\r\nevent: message\r\ndata: {\"choices\":[{\"delta\":\r\ndata: " ++
                "{\"content\":\"hi\"}}]}\r\n\r\ndata: {\"choices\":[{\"delta\":{}," ++
                "\"finish_reason\":\"stop\"}]}\r\rdata: [DONE]\r\r",
            .finish = .stop,
        },
        .{
            .shape = .anthropic_messages,
            .events = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\n: " ++
                "keep-alive\ndata: \"content_block\":{\"type\":\"text\",\"text\":\"hi\"}}\n\ndata:\n\ndata: " ++
                "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: " ++
                "{\"type\":\"message_stop\"}\n\n",
            .finish = .stop,
        },
        .{
            .shape = .openai_responses,
            .events = "\xEF\xBB\xBFdata: {\"type\":\"response.output_text.delta\",\r\ndata: \"output_index\":0," ++
                "\"delta\":\"hi\"}\r\n\r\ndata: {\"type\":\"response.completed\"," ++
                "\"response\":{\"status\":\"completed\"}}\n\n",
            .finish = .stop,
        },
        .{
            .shape = .chat_completions,
            .events = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: {\"choices\":[{\"delta\":{}," ++
                "\"finish_reason\":\"stop\"}]}\n",
            .finish = null,
        },
        .{
            .shape = .anthropic_messages,
            .events = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\"," ++
                "\"text\":\"hi\"}}\n\ndata: {\"type\":\"message_delta\"," ++
                "\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: {\"type\":\"message_stop\"}",
            .finish = null,
        },
        .{
            .shape = .openai_responses,
            .events = "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hi\"}\n\ndata: " ++
                "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n",
            .finish = null,
        },
        .{
            .shape = .gemini,
            .events = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"h\"}]}}]}\r\n\r\n" ++
                ": ping\n\ndata: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"i\"}]}," ++
                "\"finishReason\":\"STOP\"}]}\n\n",
            .finish = .stop,
        },
        .{
            .shape = .gemini,
            .events = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]}}]}\n\n",
            .finish = null,
        },
    };
    inline for (cases) |case| {
        var server: TestServer = undefined;
        try server.start(testing.io, stream_head ++ case.events, false);
        defer server.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        var client: Http = try .init(testing.allocator, testing.io, .{ .url = server.url(), .token = null });
        defer client.deinit();
        var model = test_model;
        model.shape = case.shape;
        const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
        const result = client.asProvider().stream(
            .{ .system = "", .messages = &messages, .tools = .empty, .model = &model },
            recorder.sink(),
            &abort,
            &diagnostics,
        );
        try testing.expectEqualStrings("hi", recorder.text.items);
        if (case.finish) |finish| {
            try testing.expectEqual(finish, try result);
        } else {
            try testing.expectError(error.Provider, result);
            try testing.expectEqualStrings("the stream ended before the reply finished", diagnostics.message());
        }
    }
}

test "the request carries the extra headers" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\data: [DONE]
        \\
        \\
    , false);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};
    const options: Options = .{
        .url = server.url(),
        .token = "secret",
        .headers = &.{ .{ .name = "x-one", .value = "1" }, .{ .name = "x-two", .value = "2" } },
    };

    _ = try streamPromptWithin(testing.io, &recorder, options, &abort, &diagnostics);

    const request = try server.received();
    try testing.expect(std.mem.find(u8, request, "\r\nx-one: 1\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\nx-two: 2\r\n") != null);
    try testing.expect(std.mem.find(u8, request, "\r\naccept: text/event-stream\r\n") != null);
}

test "an error status gives the message from the error body" {
    const body = @embedFile("testdata/error_list.json");
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\ncontent-length: {d}\r\n\r\n", .{body.len}) ++ body,
        false,
    );
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Provider, streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics));
    try testing.expectStringStartsWith(diagnostics.message(), "HTTP 400: AiError: No such model: No such model nope");
}

test "a refusal of a context that is too long is a context overflow, with the message of the server" {
    const bodies = [_][]const u8{
        "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 210000 " ++
            "tokens > 200000 maximum\"}}",
        "{\"error\":{\"message\":\"Your input exceeds the context window of this model.\"," ++
            "\"code\":\"context_length_exceeded\"}}",
        "{\"error\":{\"code\":400,\"message\":" ++
            "\"The input token count exceeds the maximum number of tokens allowed (1048576).\"," ++
            "\"status\":\"INVALID_ARGUMENT\"}}",
    };
    inline for (bodies) |body| {
        var server: TestServer = undefined;
        try server.start(
            testing.io,
            std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\ncontent-length: {d}\r\n\r\n", .{body.len}) ++ body,
            false,
        );
        defer server.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        try testing.expectError(
            error.ContextOverflow,
            streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics),
        );
        try testing.expectStringStartsWith(diagnostics.message(), "HTTP 400: ");
    }
}

test "an abort ends a stream that the server keeps open" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"a"}}]}
        \\
        \\
    , true);
    defer server.deinit();
    var abort: Latch = .{};
    var recorder: Recorder = .{ .gpa = testing.allocator, .abort = .{ .latch = &abort, .io = testing.io } };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};

    const started = std.Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Aborted, streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics));
    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 2);
    try testing.expectEqualStrings("a", recorder.text.items);
}

test "an abort stops the events that are already buffered and the calls at the end of the reply" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"a","tool_calls":[{"index":0,"id":"c","function":{"name":"bash",
        \\data: "arguments":"{}"}}]}}]}
        \\
        \\data: {"choices":[{"delta":{"content":"b"},"finish_reason":"tool_calls"}]}
        \\
        \\
    , false);
    defer server.deinit();
    var abort: Latch = .{};
    var recorder: Recorder = .{ .gpa = testing.allocator, .abort = .{ .latch = &abort, .io = testing.io } };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Aborted, streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics));
    try testing.expectEqualStrings("a", recorder.text.items);
    try testing.expectEqual(0, recorder.calls.items.len);
}

test "a reply that is complete does not wait for the rest of a body that stays open" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"a"},"finish_reason":"stop"}]}
        \\
        \\data: [DONE]
        \\
        \\
    , true);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectEqual(
        provider.Finish.stop,
        try streamPromptWithin(
            testing.io,
            &recorder,
            .{ .url = server.url(), .token = null, .idle_timeout = .fromMilliseconds(300) },
            &abort,
            &diagnostics,
        ),
    );
    try testing.expectEqualStrings("a", recorder.text.items);
}

test "complete reply returns without waiting for an incomplete trailing chunk" {
    const events = "data: {\"choices\":[{\"delta\":{\"content\":\"a\"},\"finish_reason\":\"stop\"}]}\n\ndata: " ++
        "[DONE]\n\n";
    const cases = [_][]const u8{
        std.fmt.comptimePrint("{x}\r\n", .{events.len}) ++ events ++ "\r\n100\r\nab0\r\n\r\n",
        std.fmt.comptimePrint("{x}\r\n", .{events.len + 0x100}) ++ events ++ "ab0\r\n\r\n",
    };
    inline for (cases) |body| {
        var server: TestServer = undefined;
        try server.start(
            testing.io,
            "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n" ++ body,
            true,
        );
        defer server.deinit();
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        try testing.expectEqual(
            provider.Finish.stop,
            try streamPromptWithin(
                testing.io,
                &recorder,
                .{ .url = server.url(), .token = null, .idle_timeout = .fromMilliseconds(300) },
                &abort,
                &diagnostics,
            ),
        );
        try testing.expectEqualStrings("a", recorder.text.items);
    }
}

test "an aborted stream reports the usage it received" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"a"}}],"usage":{"prompt_tokens":12,"completion_tokens":1}}
        \\
        \\
    , true);
    defer server.deinit();
    var abort: Latch = .{};
    var recorder: Recorder = .{ .gpa = testing.allocator, .abort = .{ .latch = &abort, .io = testing.io } };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Aborted, streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics));
    try testing.expectEqual(@as(usize, 1), recorder.usage_reports);
    try testing.expectEqual(provider.Usage{ .input = 12, .output = 1 }, recorder.usage.?);
}

test "a stream that sends nothing for the idle timeout fails with an HTTP error" {
    var server: TestServer = undefined;
    try server.start(testing.io, stream_head ++
        \\data: {"choices":[{"delta":{"content":"a"}}]}
        \\
        \\
    , true);
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    const options: Options = .{ .url = server.url(), .token = "secret", .idle_timeout = .fromMilliseconds(100) };
    try testing.expectError(error.Http, streamPromptWithin(testing.io, &recorder, options, &abort, &diagnostics));
    try testing.expectEqualStrings("the server sent nothing for 100ms", diagnostics.message());
}

test "an abort before the response head ends the request without a retry" {
    var server: TestServer = undefined;
    var abort: Latch = .{};
    try server.start(testing.io, "", true);
    server.abort = &abort;
    defer server.deinit();
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};

    const started = std.Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Aborted, streamPrompt(testing.io, &recorder, server.url(), &abort, &diagnostics));
    try testing.expect(started.untilNow(testing.io, .awake).toSeconds() < 2);
}

test "an abort ends a request during a stalled TLS handshake" {
    const io = testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var abort: Latch = .{};
    var done: std.Io.Event = .unset;
    const StallServer = struct {
        fn run(l: *std.Io.net.Server, io_arg: std.Io, latch: *Latch, stop: *std.Io.Event) void {
            var conn = l.accept(io_arg) catch return;
            defer conn.close(io_arg);
            latch.set(io_arg);
            stop.wait(io_arg) catch {}; // ziglint-ignore: Z026
        }
    };
    var server_task = try io.concurrent(StallServer.run, .{ &listener, io, &abort, &done });
    defer {
        done.set(io);
        server_task.cancel(io);
    }

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "https://127.0.0.1:{d}/", .{port});
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var diagnostics: Diagnostics = .{};

    const started = std.Io.Clock.awake.now(io);
    try testing.expectError(error.Aborted, streamPrompt(io, &recorder, url, &abort, &diagnostics));
    const elapsed_ms = @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 1000);
}

test "a generation request reuses the connection without resending after a lost reply" {
    const events =
        \\data: {"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}
        \\
        \\data: [DONE]
        \\
        \\
    ;
    const response = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n{x}\r\n",
        .{events.len},
    ) ++ events ++ "\r\n0\r\n\r\n";
    var server = try listen(testing.io);
    defer server.deinit(testing.io);
    var requests: usize = 0;
    var task = try testing.io.concurrent(dropSecondReply, .{ testing.io, &server, response, &requests });
    defer task.cancel(testing.io) catch {};
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});

    var chat: Http = try .init(
        testing.allocator,
        testing.io,
        .{ .url = url, .token = "secret", .idle_timeout = .fromSeconds(2) },
    );
    defer chat.deinit();
    const client = chat.asProvider();
    const messages = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    const request: provider.Request = .{ .system = "", .messages = &messages, .tools = .empty, .model = &test_model };
    try testing.expectEqual(provider.Finish.stop, try client.stream(request, recorder.sink(), &abort, &diagnostics));
    try testing.expectError(error.Http, client.stream(request, recorder.sink(), &abort, &diagnostics));
    task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    try testing.expectEqual(2, requests);
    try testing.expectEqualStrings("hi", recorder.text.items);
}

fn serveResponses(io: std.Io, server: *std.Io.net.Server, responses: []const []const u8, requests: *usize) !void {
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(testing.allocator);
    while (true) {
        const connection = try server.accept(io);
        defer connection.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(io, &read_buffer);
        request.clearRetainingCapacity();
        try readRequest(&reader.interface, &request);
        const response = if (requests.* < responses.len) responses[requests.*] else "unexpected request\r\n\r\n";
        requests.* += 1;
        try reply(io, connection, response);
    }
}

test "an invalid response head fails without a retry" {
    var server = try listen(testing.io);
    defer server.deinit(testing.io);
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    var requests: usize = 0;
    var task = try testing.io.concurrent(serveResponses, .{ testing.io, &server, &.{"nonsense\r\n\r\n"}, &requests });
    defer task.cancel(testing.io) catch {};

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Http, streamPrompt(testing.io, &recorder, url, &abort, &diagnostics));
    task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    try testing.expectEqual(@as(usize, 1), requests);
}

test "retryAfter parses numeric Retry-After only on 429 and 503" {
    inline for (.{
        "400 Bad Request\r\nRetry-After: 0",
        "502 Bad Gateway\r\nRetry-After: 60",
        "504 Gateway Timeout\r\nRetry-After: 60",
        "429 Limited",
        "429 Limited\r\nRetry-After: 1_0",
        "429 Limited\r\nRetry-After: -1",
        "429 Limited\r\nRetry-After: 0\r\nretry-after: 0",
        "429 Limited\r\nRetry-After: Sun, 06 Nov 1994 08:49:37 GMT",
        "429 Limited\r\nRetry-After: 18446744073709551616",
    }) |head| {
        try testing.expectEqual(null, retryAfter(try .parse("HTTP/1.1 " ++ head ++ "\r\n\r\n")));
    }
    try testing.expectEqual(@as(?u64, 5), retryAfter(try .parse("HTTP/1.1 503 Busy\r\nRetry-After: 5\r\n\r\n")));
    try testing.expectEqual(@as(?u64, 10), retryAfter(try .parse("HTTP/1.1 429 Limited\r\nRetry-After: 10\r\n\r\n")));
}

test "parseDurationMs parses seconds and milliseconds, rounds up, saturates, and rejects invalid input" {
    const valid = [_]struct { input: []const u8, expected: u64 }{
        .{ .input = "0s", .expected = 0 },
        .{ .input = "0.000s", .expected = 0 },
        .{ .input = "0.000000001s", .expected = 1 },
        .{ .input = "0.001s", .expected = 1 },
        .{ .input = "0.0011s", .expected = 2 },
        .{ .input = "0.9991s", .expected = 1_000 },
        .{ .input = "11s", .expected = 11_000 },
        .{ .input = "11.5s", .expected = 11_500 },
        .{ .input = "11.146000000s", .expected = 11_146 },
        .{ .input = "11.146354381s", .expected = 11_147 },
        .{ .input = "0ms", .expected = 0 },
        .{ .input = "0.0ms", .expected = 0 },
        .{ .input = "0.1ms", .expected = 1 },
        .{ .input = "500ms", .expected = 500 },
        .{ .input = "500.0ms", .expected = 500 },
        .{ .input = "500.1ms", .expected = 501 },
        .{ .input = "99999999999999999s", .expected = std.math.maxInt(u64) },
        .{ .input = "99999999999999999999999s", .expected = std.math.maxInt(u64) },
        .{ .input = "18446744073709551.615s", .expected = std.math.maxInt(u64) },
        .{ .input = "18446744073709551.616s", .expected = std.math.maxInt(u64) },
    };
    for (valid) |case| {
        try testing.expectEqual(@as(?u64, case.expected), parseDurationMs(case.input));
    }
    const invalid = [_][]const u8{
        "",
        "s",
        "ms",
        ".5s",
        "11.s",
        "-1s",
        "-500ms",
        "1_0s",
        "11",
        "11m",
        "11s ",
        "11.5.2s",
    };
    for (invalid) |input| {
        try testing.expectEqual(@as(?u64, null), parseDurationMs(input));
    }
}

test "HTTP 429 reports retryable diagnostics and numeric Retry-After without sleeping" {
    const limited = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 5\r\nconnection: close\r\ncontent-length: " ++
        "4\r\n\r\nwait";
    var server = try listen(testing.io);
    defer server.deinit(testing.io);
    var requests: usize = 0;
    var task = try testing.io.concurrent(serveResponses, .{ testing.io, &server, &.{limited}, &requests });
    defer task.cancel(testing.io) catch {};
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};
    try testing.expectError(error.Provider, streamPrompt(testing.io, &recorder, url, &abort, &diagnostics));
    try testing.expect(diagnostics.retryable);
    try testing.expectEqual(@as(?u64, 5000), diagnostics.retry_after_ms);
    try testing.expectEqualStrings("HTTP 429 (retry after 5s): wait", diagnostics.message());
    task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    try testing.expectEqual(@as(usize, 1), requests);
}

test "HTTP 429 and 503 extract retry delay from JSON error body and message fallback" {
    const rpc_retry_info = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"Quota exceeded\",\"status\":\"RESOURCE_EXHAUSTED\"," ++
            "\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.Help\",\"links\":[]}," ++
            "{\"@type\":\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"11s\"}]}}",
    );
    const gemini_array_wrapped = rejection(
        "429 Too Many Requests",
        "[{\"error\":{\"code\":429,\"message\":\"Quota exceeded. Please retry in 11.146354381s.\"," ++
            "\"status\":\"RESOURCE_EXHAUSTED\",\"details\":[{\"@type\":" ++
            "\"type.googleapis.com/google.rpc.RetryInfo\",\"retryDelay\":\"11.146354381s\"}]}}]",
    );
    const retry_delay_ms = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"Rate limited\",\"details\":[{\"retryDelay\":\"500ms\"}]}}",
    );
    const retry_delay_fractional = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"Rate limited\",\"details\":[{\"retryDelay\":\"11.5s\"}]}}",
    );
    const message_fallback_s = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"You exceeded your current quota. Please retry in 11.146354381s.\"}}",
    );
    const message_fallback_503_ms = rejection(
        "503 Service Unavailable",
        "{\"error\":{\"code\":503,\"message\":\"Backend overloaded. Please retry in 500ms.\"}}",
    );
    const header_body =
        "{\"error\":{\"code\":429,\"message\":\"Rate limited\",\"details\":[{\"retryDelay\":\"30s\"}]}}";
    const header_precedence = std.fmt.comptimePrint(
        "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 5\r\ncontent-type: application/json\r\n" ++
            "connection: close\r\ncontent-length: {d}\r\n\r\n{s}",
        .{ header_body.len, header_body },
    );
    const structured_precedence = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"Please retry in 25s.\"," ++
            "\"details\":[{\"retryDelay\":\"11s\"}]}}",
    );
    const invalid_delay_fallback = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"Quota exceeded. Please retry in 2.5s.\"," ++
            "\"details\":[{\"retryDelay\":\"soon\"}]}}",
    );
    const overflow_delay = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"Slow down\",\"details\":[{\"retryDelay\":\"99999999999999999s\"}]}}",
    );
    const non_retry_after_500 = rejection(
        "500 Internal Server Error",
        "{\"error\":{\"code\":500,\"message\":\"Please retry in 11s.\"," ++
            "\"details\":[{\"retryDelay\":\"11s\"}]}}",
    );
    const non_retryable_400 = rejection(
        "400 Bad Request",
        "{\"error\":{\"code\":400,\"message\":\"Please retry in 11s.\"," ++
            "\"details\":[{\"retryDelay\":\"11s\"}]}}",
    );
    const non_matching_message = rejection(
        "429 Too Many Requests",
        "{\"error\":{\"code\":429,\"message\":\"Please retry in 5seconds or -5s.\"}}",
    );

    const Case = struct {
        response: []const u8,
        retryable: bool,
        retry_after_ms: ?u64,
    };
    const cases = [_]Case{
        .{ .response = rpc_retry_info, .retryable = true, .retry_after_ms = 11_000 },
        .{ .response = gemini_array_wrapped, .retryable = true, .retry_after_ms = 11_147 },
        .{ .response = retry_delay_ms, .retryable = true, .retry_after_ms = 500 },
        .{ .response = retry_delay_fractional, .retryable = true, .retry_after_ms = 11_500 },
        .{ .response = message_fallback_s, .retryable = true, .retry_after_ms = 11_147 },
        .{ .response = message_fallback_503_ms, .retryable = true, .retry_after_ms = 500 },
        .{ .response = header_precedence, .retryable = true, .retry_after_ms = 5_000 },
        .{ .response = structured_precedence, .retryable = true, .retry_after_ms = 11_000 },
        .{ .response = invalid_delay_fallback, .retryable = true, .retry_after_ms = 2_500 },
        .{ .response = overflow_delay, .retryable = true, .retry_after_ms = std.math.maxInt(u64) },
        .{ .response = non_retry_after_500, .retryable = true, .retry_after_ms = null },
        .{ .response = non_retryable_400, .retryable = false, .retry_after_ms = null },
        .{ .response = non_matching_message, .retryable = true, .retry_after_ms = null },
    };
    for (cases) |case| {
        var server = try listen(testing.io);
        defer server.deinit(testing.io);
        var requests: usize = 0;
        var task = try testing.io.concurrent(serveResponses, .{ testing.io, &server, &.{case.response}, &requests });
        defer task.cancel(testing.io) catch {};
        var url_buffer: [64]u8 = undefined;
        const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        try testing.expectError(error.Provider, streamPrompt(testing.io, &recorder, url, &abort, &diagnostics));
        try testing.expectEqual(case.retryable, diagnostics.retryable);
        try testing.expectEqual(case.retry_after_ms, diagnostics.retry_after_ms);
        task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    }
}

/// Serves `responses` sequentially (one per connection) while recording each
/// incoming request.
fn serveKept(
    io: std.Io,
    server: *std.Io.net.Server,
    responses: []const []const u8,
    requests: *std.ArrayList([]u8),
) !void {
    while (true) {
        const connection = try server.accept(io);
        defer connection.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = connection.reader(io, &read_buffer);
        var request: std.ArrayList(u8) = .empty;
        defer request.deinit(testing.allocator);
        try readRequest(&reader.interface, &request);
        try requests.append(testing.allocator, try request.toOwnedSlice(testing.allocator));
        const at = requests.items.len - 1;
        try reply(io, connection, if (at < responses.len) responses[at] else "unexpected request\r\n\r\n");
    }
}

fn rejection(comptime status: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "HTTP/1.1 {s}\r\ncontent-type: application/json\r\nconnection: close\r\ncontent-length: {d}\r\n\r\n{s}",
        .{ status, body.len, body },
    );
}

test "a thread that the server cannot continue is created again, with the beta header on each request" {
    const created = stream_head ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\"," ++
        "\"text\":\"hi\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    const gone = rejection(
        "404 Not Found",
        "{\"type\":\"error\",\"error\":{\"type\":\"not_found_error\",\"message\":\"gone\"," ++
            "\"details\":{\"error_code\":\"thread_not_found\"}}}",
    );
    const success = stream_head ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\"," ++
        "\"text\":\"ok\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var server = try listen(testing.io);
    defer server.deinit(testing.io);
    var requests: std.ArrayList([]u8) = .empty;
    defer {
        for (requests.items) |request| testing.allocator.free(request);
        requests.deinit(testing.allocator);
    }
    var task = try testing.io.concurrent(
        serveKept,
        .{ testing.io, &server, &.{ created, gone, success, created }, &requests },
    );
    defer task.cancel(testing.io) catch {};
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/messages", .{server.socket.address.getPort()});
    var client: Http = try .init(testing.allocator, testing.io, .{ .url = url, .token = "secret" });
    defer client.deinit();
    var model = test_model;
    model.shape = .anthropic_messages;
    model.anthropic = .{ .threads = true };
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    var first: Recorder = .{ .gpa = testing.allocator };
    defer first.deinit();
    const prompt = [_]provider.Message{.{ .user = .{ .text = "hello" } }};
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "", .messages = &prompt, .tools = .empty, .model = &model },
            first.sink(),
            &abort,
            &diagnostics,
        ),
    );
    var state = first.state.?;
    state.model = "fake/model";

    var second: Recorder = .{ .gpa = testing.allocator };
    defer second.deinit();
    const history = [_]provider.Message{
        prompt[0],
        .{ .assistant = .{ .text = "hi", .tool_calls = &.{}, .state = state } },
        .{ .user = .{ .text = "next" } },
    };
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "", .messages = &history, .tools = .empty, .model = &model },
            second.sink(),
            &abort,
            &diagnostics,
        ),
    );
    try testing.expectEqualStrings("ok", second.text.items);

    var plain = model;
    plain.anthropic = .{};
    var third: Recorder = .{ .gpa = testing.allocator };
    defer third.deinit();
    _ = try client.asProvider().stream(
        .{ .system = "", .messages = &prompt, .tools = .empty, .model = &plain },
        third.sink(),
        &abort,
        &diagnostics,
    );

    task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    try testing.expectEqual(4, requests.items.len);
    for (requests.items[0..3]) |request| try testing.expect(
        std.mem.find(u8, request, "\r\nanthropic-beta: message-threads-2026-08-12\r\n") != null,
    );
    try testing.expectEqual(null, std.mem.find(u8, requests.items[3], "anthropic-beta"));
    try testing.expect(
        std.mem.find(
            u8,
            requests.items[1],
            "\"thread\":{\"type\":\"continue\",\"previous_message_id\":\"msg_1\"}",
        ) != null,
    );
    try testing.expectEqual(null, std.mem.find(u8, requests.items[1], "hello"));
    try testing.expect(std.mem.find(u8, requests.items[2], "\"thread\":{\"type\":\"create\"}") != null);
    try testing.expect(std.mem.find(u8, requests.items[2], "hello") != null);
    try testing.expectEqual(null, std.mem.find(u8, requests.items[3], "\"thread\""));
}

test "rejected Anthropic thinking signature retries without invalid thinking and remembers on later turns" {
    const mismatch = rejection(
        "400 Bad Request",
        "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\"," ++
            "\"message\":\"messages.3.content.0: Invalid `signature` in `thinking` block. " ++
            "The block is bound to a different conversation.\"}}",
    );
    const reply_ok = stream_head ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_3\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0," ++
        "\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"sig3\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1," ++
        "\"content_block\":{\"type\":\"text\",\"text\":\"recovered\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    const follow_ok = stream_head ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_4\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0," ++
        "\"content_block\":{\"type\":\"text\",\"text\":\"next\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var server = try listen(testing.io);
    defer server.deinit(testing.io);
    var requests: std.ArrayList([]u8) = .empty;
    defer {
        for (requests.items) |request| testing.allocator.free(request);
        requests.deinit(testing.allocator);
    }
    var task = try testing.io.concurrent(
        serveKept,
        .{ testing.io, &server, &.{ mismatch, reply_ok, follow_ok }, &requests },
    );
    defer task.cancel(testing.io) catch {};
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/messages", .{server.socket.address.getPort()});
    var client: Http = try .init(testing.allocator, testing.io, .{ .url = url, .token = "secret" });
    defer client.deinit();
    var model = test_model;
    model.shape = .anthropic_messages;
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    const legacy_1: provider.State = .{
        .shape = .anthropic_messages,
        .model = "fake/model",
        .json = "[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"sig1\"}]",
    };
    const legacy_2: provider.State = .{
        .shape = .anthropic_messages,
        .model = "fake/model",
        .json = "[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"sig2\"}]",
    };
    const history = [_]provider.Message{
        .{ .user = .{ .text = "one" } },
        .{ .assistant = .{ .text = "a1", .tool_calls = &.{}, .state = legacy_1 } },
        .{ .user = .{ .text = "two" } },
        .{ .assistant = .{ .text = "a2", .tool_calls = &.{}, .state = legacy_2 } },
        .{ .user = .{ .text = "three" } },
    };

    var first: Recorder = .{ .gpa = testing.allocator };
    defer first.deinit();
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "sys", .messages = &history, .tools = .empty, .model = &model },
            first.sink(),
            &abort,
            &diagnostics,
        ),
    );
    try testing.expectEqualStrings("recovered", first.text.items);

    var state3 = first.state.?;
    state3.model = "fake/model";
    const next_history = history ++ [_]provider.Message{
        .{ .assistant = .{ .text = "recovered", .tool_calls = &.{}, .state = state3 } },
        .{ .user = .{ .text = "four" } },
    };
    var second: Recorder = .{ .gpa = testing.allocator };
    defer second.deinit();
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "sys", .messages = &next_history, .tools = .empty, .model = &model },
            second.sink(),
            &abort,
            &diagnostics,
        ),
    );
    try testing.expectEqualStrings("next", second.text.items);

    task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    try testing.expectEqual(@as(usize, 3), requests.items.len);
    try testing.expect(std.mem.find(u8, requests.items[0], "\"signature\":\"sig1\"") != null);
    try testing.expect(std.mem.find(u8, requests.items[0], "\"signature\":\"sig2\"") != null);
    try testing.expect(std.mem.find(u8, requests.items[1], "\"signature\":\"sig1\"") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, requests.items[1], "\"signature\":\"sig2\""));
    try testing.expect(std.mem.find(u8, requests.items[2], "\"signature\":\"sig1\"") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, requests.items[2], "\"signature\":\"sig2\""));
    try testing.expect(std.mem.find(u8, requests.items[2], "\"signature\":\"sig3\"") != null);
}

test "rejected thread continuation followed by rejected thinking signature retries full history without invalid block" {
    const created = stream_head ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0," ++
        "\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"sig1\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1," ++
        "\"content_block\":{\"type\":\"text\",\"text\":\"hi\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    const already_continued = rejection(
        "400 Bad Request",
        "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"continued\"," ++
            "\"details\":{\"error_code\":\"thread_already_continued\"}}}",
    );
    const bad_sig = rejection(
        "400 Bad Request",
        "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\"," ++
            "\"message\":\"messages.3.content.0: Invalid `signature` in `thinking` block. " ++
            "The block is bound to a different conversation.\"}}",
    );
    const recovered = stream_head ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_3\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0," ++
        "\"content_block\":{\"type\":\"text\",\"text\":\"ok\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    var server = try listen(testing.io);
    defer server.deinit(testing.io);
    var requests: std.ArrayList([]u8) = .empty;
    defer {
        for (requests.items) |request| testing.allocator.free(request);
        requests.deinit(testing.allocator);
    }
    var task = try testing.io.concurrent(
        serveKept,
        .{ testing.io, &server, &.{ created, already_continued, bad_sig, recovered }, &requests },
    );
    defer task.cancel(testing.io) catch {};
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/messages", .{server.socket.address.getPort()});
    var client: Http = try .init(testing.allocator, testing.io, .{ .url = url, .token = "secret" });
    defer client.deinit();
    var model = test_model;
    model.shape = .anthropic_messages;
    model.anthropic = .{ .threads = true };
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    var r1: Recorder = .{ .gpa = testing.allocator };
    defer r1.deinit();
    const first_prompt = [_]provider.Message{.{ .user = .{ .text = "one" } }};
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "", .messages = &first_prompt, .tools = .empty, .model = &model },
            r1.sink(),
            &abort,
            &diagnostics,
        ),
    );
    var state1 = r1.state.?;
    state1.model = "fake/model";
    const legacy_2: provider.State = .{
        .shape = .anthropic_messages,
        .model = "fake/model",
        .json = "[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"sig2\"}]",
    };
    const history = [_]provider.Message{
        first_prompt[0],
        .{ .assistant = .{ .text = "hi", .tool_calls = &.{}, .state = state1 } },
        .{ .user = .{ .text = "two" } },
        .{ .assistant = .{ .text = "mid", .tool_calls = &.{}, .state = legacy_2 } },
        .{ .user = .{ .text = "three" } },
    };
    var r2: Recorder = .{ .gpa = testing.allocator };
    defer r2.deinit();
    try testing.expectEqual(
        provider.Finish.stop,
        try client.asProvider().stream(
            .{ .system = "", .messages = &history, .tools = .empty, .model = &model },
            r2.sink(),
            &abort,
            &diagnostics,
        ),
    );
    try testing.expectEqualStrings("ok", r2.text.items);

    task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    try testing.expectEqual(@as(usize, 4), requests.items.len);
    try testing.expect(std.mem.find(u8, requests.items[1], "\"type\":\"continue\"") != null);
    try testing.expect(std.mem.find(u8, requests.items[2], "\"type\":\"create\"") != null);
    try testing.expect(std.mem.find(u8, requests.items[2], "\"signature\":\"sig2\"") != null);
    try testing.expect(std.mem.find(u8, requests.items[3], "\"type\":\"create\"") != null);
    try testing.expect(std.mem.find(u8, requests.items[3], "\"signature\":\"sig1\"") != null);
    try testing.expectEqual(@as(?usize, null), std.mem.find(u8, requests.items[3], "\"signature\":\"sig2\""));
}

test "rejected continuation retries full history once" {
    const stored = stream_head ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hi\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\"," ++
        "\"store\":true,\"previous_response_id\":null}}\n\n";
    const success = stream_head ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"ok\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    const gone = "{\"error\":{\"message\":\"gone\",\"type\":\"invalid_request_error\"," ++
        "\"param\":\"previous_response_id\",\"code\":\"previous_response_not_found\"}}";
    const unknown = rejection("400 Bad Request", gone);
    // `full` is the request that carries the full history, if any.
    const cases = [_]struct {
        second: []const u8,
        third: []const u8 = "",
        requests: usize,
        full: ?usize = null,
        err: ?[]const u8 = null,
    }{
        .{ .second = unknown, .third = success, .requests = 3, .full = 2 },
        .{ .second = rejection("404 Not Found", gone), .third = success, .requests = 3, .full = 2 },
        .{ .second = unknown, .third = unknown, .requests = 3, .full = 2, .err = "HTTP 400: gone" },
        .{ .second = rejection("429 Too Many Requests", gone), .requests = 2, .err = "HTTP 429: gone" },
        .{ .second = rejection("500 Internal Server Error", gone), .requests = 2, .err = "HTTP 500: gone" },
        .{
            .second = rejection("400 Bad Request", "{\"error\":{\"message\":\"Bad input\",\"param\":\"input\"}}"),
            .requests = 2,
            .err = "HTTP 400: Bad input",
        },
        .{
            .second = stream_head ++ "data: {\"type\":\"error\",\"code\":\"previous_response_not_found\"," ++
                "\"message\":\"gone\",\"param\":\"previous_response_id\"}\n\n",
            .requests = 2,
            .err = "gone",
        },
    };
    for (cases) |case| {
        var server = try listen(testing.io);
        defer server.deinit(testing.io);
        var requests: std.ArrayList([]u8) = .empty;
        defer {
            for (requests.items) |request| testing.allocator.free(request);
            requests.deinit(testing.allocator);
        }
        var task = try testing.io.concurrent(
            serveKept,
            .{ testing.io, &server, &.{ stored, case.second, case.third }, &requests },
        );
        defer task.cancel(testing.io) catch {};
        var url_buffer: [64]u8 = undefined;
        const url = try std.mem.print(
            &url_buffer,
            "http://127.0.0.1:{d}/responses",
            .{server.socket.address.getPort()},
        );
        var client: Http = try .init(testing.allocator, testing.io, .{ .url = url, .token = "secret" });
        defer client.deinit();
        var model = test_model;
        model.shape = .openai_responses;
        model.responses = .{ .store = true };
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};

        var first: Recorder = .{ .gpa = testing.allocator };
        defer first.deinit();
        const prompt = [_]provider.Message{.{ .user = .{ .text = "hello" } }};
        try testing.expectEqual(
            provider.Finish.stop,
            try client.asProvider().stream(
                .{ .system = "", .messages = &prompt, .tools = .empty, .model = &model },
                first.sink(),
                &abort,
                &diagnostics,
            ),
        );
        var state = first.state.?;
        try testing.expectEqual(null, std.mem.find(u8, state.json, "secret"));
        state.model = "fake/model";

        var second: Recorder = .{ .gpa = testing.allocator };
        defer second.deinit();
        const history = [_]provider.Message{
            prompt[0],
            .{ .assistant = .{ .text = "hi", .tool_calls = &.{}, .state = state } },
            .{ .user = .{ .text = "next" } },
        };
        const result = client.asProvider().stream(
            .{ .system = "", .messages = &history, .tools = .empty, .model = &model },
            second.sink(),
            &abort,
            &diagnostics,
        );
        if (case.err) |detail| {
            try testing.expectError(error.Provider, result);
            try testing.expectEqualStrings(detail, diagnostics.message());
        } else {
            try testing.expectEqual(provider.Finish.stop, try result);
            try testing.expectEqualStrings("ok", second.text.items);
        }
        task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
        try testing.expectEqual(case.requests, requests.items.len);
        try testing.expectEqual(null, std.mem.find(u8, requests.items[1], "\"content\":\"hello\""));
        for (requests.items[1..], 1..) |request, at| {
            const full = if (case.full) |first_full| at >= first_full else false;
            try testing.expectEqual(!full, std.mem.find(u8, request, "\"previous_response_id\":\"resp_1\",") != null);
        }
        if (case.full) |at| {
            try testing.expect(
                std.mem.find(
                    u8,
                    requests.items[at],
                    "\"input\":[{\"role\":\"user\",\"content\":\"hello\"},{\"role\":\"assistant\"," ++
                        "\"content\":\"hi\"},{\"role\":\"user\",\"content\":\"next\"}]",
                ) != null,
            );
        }
        try testing.expectEqual(null, std.mem.find(u8, diagnostics.message(), "secret"));
    }
}

test "a refused connection is an HTTP error with a detail" {
    var closed = try listen(testing.io);
    var url_buffer: [64]u8 = undefined;
    const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/chat", .{closed.socket.address.getPort()});
    closed.deinit(testing.io);

    var recorder: Recorder = .{ .gpa = testing.allocator };
    defer recorder.deinit();
    var abort: Latch = .{};
    var diagnostics: Diagnostics = .{};

    try testing.expectError(error.Http, streamPrompt(testing.io, &recorder, url, &abort, &diagnostics));
    try testing.expect(diagnostics.message().len > 0);
    try testing.expect(diagnostics.retryable);
}

test "retryable HTTP statuses, HTML error body cleanup, and transient SSE errors set diagnostics" {
    const html_524 = "<!DOCTYPE html><html><head><title>gateway.example | 524: A timeout " ++
        "occurred</title></head><body><h1>Timeout</h1></body>";
    const timeout_524 = std.fmt.comptimePrint(
        "HTTP/1.1 524 Origin Time-out\r\ncontent-type: text/html\r\nconnection: close\r\ncontent-length: " ++
            "{d}\r\n\r\n{s}",
        .{ html_524.len, html_524 },
    );
    const busy_503 =
        "HTTP/1.1 503 Service Unavailable\r\nRetry-After: 7\r\nconnection: close\r\ncontent-length: 4\r\n\r\nbusy";
    const huge_retry_after =
        "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 99999999999999999\r\nconnection: close\r\ncontent-length: " ++
        "4\r\n\r\nslow";
    const bad_400 =
        "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 9\r\n\r\nbad input";
    const truncated =
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\nconnection: " ++
        "close\r\n\r\n" ++
        "20\r\ndata: {\"choices\":";
    const premature_body = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n";
    const premature = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\ncontent-length: {d}\r\n\r\n{s}",
        .{ premature_body.len, premature_body },
    );
    const overloaded_body = "data: {\"error\":{\"code\":503,\"message\":\"model overloaded\"}}\n\n";
    const overloaded = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\ncontent-length: {d}\r\n\r\n{s}",
        .{ overloaded_body.len, overloaded_body },
    );

    const Case = struct {
        response: []const u8,
        err: provider.StreamError,
        retryable: bool,
        retry_after_ms: ?u64 = null,
        contains: []const u8,
    };
    const cases = [_]Case{
        .{
            .response = timeout_524,
            .err = error.Provider,
            .retryable = true,
            .contains = "HTTP 524: gateway.example | 524: A timeout occurred",
        },
        .{
            .response = busy_503,
            .err = error.Provider,
            .retryable = true,
            .retry_after_ms = 7000,
            .contains = "HTTP 503 (retry after 7s): busy",
        },
        .{
            .response = huge_retry_after,
            .err = error.Provider,
            .retryable = true,
            .retry_after_ms = std.math.maxInt(u64),
            .contains = "HTTP 429 (retry after 99999999999999999s): slow",
        },
        .{ .response = bad_400, .err = error.Provider, .retryable = false, .contains = "HTTP 400: bad input" },
        .{ .response = truncated, .err = error.Http, .retryable = true, .contains = "HttpChunkTruncated" },
        .{
            .response = premature,
            .err = error.Provider,
            .retryable = true,
            .contains = "the stream ended before the reply finished",
        },
        .{ .response = overloaded, .err = error.Provider, .retryable = true, .contains = "model overloaded" },
    };
    for (cases) |case| {
        var server = try listen(testing.io);
        defer server.deinit(testing.io);
        var requests: usize = 0;
        var task = try testing.io.concurrent(serveResponses, .{ testing.io, &server, &.{case.response}, &requests });
        defer task.cancel(testing.io) catch {};
        var url_buffer: [64]u8 = undefined;
        const url = try std.mem.print(&url_buffer, "http://127.0.0.1:{d}/chat", .{server.socket.address.getPort()});
        var recorder: Recorder = .{ .gpa = testing.allocator };
        defer recorder.deinit();
        var abort: Latch = .{};
        var diagnostics: Diagnostics = .{};
        try testing.expectError(case.err, streamPrompt(testing.io, &recorder, url, &abort, &diagnostics));
        try testing.expectEqual(case.retryable, diagnostics.retryable);
        try testing.expectEqual(case.retry_after_ms, diagnostics.retry_after_ms);
        try testing.expect(std.mem.find(u8, diagnostics.message(), case.contains) != null);
        task.cancel(testing.io) catch |err| if (err != error.Canceled) return err;
    }
}

test "http transcribe posts multipart audio with auth and parses JSON text" {
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n" ++
            "{\"text\":\"hello from whisper\"}",
        false,
    );
    defer server.deinit();

    var client: Http = try .init(testing.allocator, testing.io, .{
        .url = server.url(),
        .token = "secret-key",
    });
    defer client.deinit();

    const model: models.Entry = .{
        .name = "gpt-4o-transcribe",
        .id = "gpt-4o-transcribe",
        .provider = "openai",
        .shape = .openai_transcriptions,
        .max_output = 0,
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    var diag: Diagnostics = .{};
    const text = try client.asProvider().transcribe(
        arena_state.allocator(),
        .{
            .model = &model,
            .data = "RIFF\x00\x01WAVE",
            .media_type = "audio/wav",
            .language = "en",
            .prompt = "jig",
        },
        &abort,
        &diag,
    );
    try testing.expectEqualStrings("hello from whisper", text);
    const sent = try server.received();
    try testing.expect(std.mem.find(u8, sent, "authorization: Bearer secret-key\r\n") != null);
    try testing.expect(std.mem.find(u8, sent, "accept: application/json\r\n") != null);
    try testing.expect(std.mem.find(u8, sent, "content-type: multipart/form-data; boundary=----jig-") != null);
    try testing.expect(std.mem.find(u8, sent, "filename=\"audio.wav\"") != null);
    try testing.expect(std.mem.find(u8, sent, "RIFF\x00\x01WAVE") != null);
}

test "http transcribe posts raw audio to Deepgram and returns the transcript" {
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n" ++
            "{\"results\":{\"channels\":[{\"alternatives\":[{\"transcript\":\"hello from nova\"}]}]}}",
        false,
    );
    defer server.deinit();

    var client: Http = try .init(testing.allocator, testing.io, .{
        .url = server.url(),
        .token = "secret-key",
    });
    defer client.deinit();

    const model: models.Entry = .{
        .name = "nova-3",
        .id = "nova-3",
        .provider = "deepgram",
        .shape = .deepgram_listen,
        .max_output = 0,
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    var diag: Diagnostics = .{};
    const text = try client.asProvider().transcribe(
        arena_state.allocator(),
        .{
            .model = &model,
            .data = "\x1a\x45\xdf\xa3audio",
            .media_type = "audio/webm;codecs=opus",
            .language = "en",
        },
        &abort,
        &diag,
    );
    try testing.expectEqualStrings("hello from nova", text);
    const sent = try server.received();
    const line = sent[0..std.mem.find(u8, sent, "\r\n").?];
    try testing.expectStringEndsWith(line, "?model=nova-3&language=en HTTP/1.1");
    try testing.expect(std.mem.find(u8, sent, "authorization: Token secret-key\r\n") != null);
    try testing.expect(std.mem.find(u8, sent, "content-type: audio/webm\r\n") != null);
    try testing.expectStringEndsWith(sent, "\r\n\r\n\x1a\x45\xdf\xa3audio");
}

test "http transcribe surfaces provider HTTP errors" {
    var server: TestServer = undefined;
    try server.start(
        testing.io,
        "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n" ++
            "{\"error\":{\"message\":\"audio too short\"}}",
        false,
    );
    defer server.deinit();

    var client: Http = try .init(testing.allocator, testing.io, .{
        .url = server.url(),
        .token = "secret-key",
    });
    defer client.deinit();

    const model: models.Entry = .{
        .name = "whisper-1",
        .id = "whisper-1",
        .provider = "openai",
        .shape = .openai_transcriptions,
        .max_output = 0,
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var abort: Latch = .{};
    var diag: Diagnostics = .{};
    try testing.expectError(error.Provider, client.asProvider().transcribe(
        arena_state.allocator(),
        .{ .model = &model, .data = "x", .media_type = "audio/wav" },
        &abort,
        &diag,
    ));
    try testing.expect(std.mem.find(u8, diag.message(), "audio too short") != null);
}

test "Responses WebSocket runs full turns over ws and wss with query preservation and store=false continuation" {
    const io = testing.io;
    const runMode = struct {
        fn exec(io_arg: std.Io, use_tls: bool) !void {
            const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
            var listener = try addr.listen(io_arg, .{ .reuse_address = true });
            defer listener.deinit(io_arg);
            const port = listener.socket.address.getPort();

            const Server = struct {
                fn run(l: *std.Io.net.Server, s_io: std.Io, tls_mode: bool, accepted: *u32) !void {
                    var stream = try l.accept(s_io);
                    defer stream.close(s_io);
                    accepted.* += 1;

                    var identity: tls.ServerIdentity = undefined;
                    if (tls_mode) try identity.init(tls.test_p384_leaf_pem, tls.test_p384_key_pem);
                    defer if (tls_mode) identity.deinit();

                    var target: []u8 = &.{};
                    defer if (target.len > 0) testing.allocator.free(target);

                    const conn: *ws.Conn = if (tls_mode)
                        try ws.Conn.acceptTls(testing.allocator, s_io, stream, &identity, 1024 * 1024, &target)
                    else blk: {
                        var r_buf: [4096]u8 = undefined;
                        var w_buf: [4096]u8 = undefined;
                        var sr = stream.reader(s_io, &r_buf);
                        var sw = stream.writer(s_io, &w_buf);
                        var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                        var req = try http_srv.receiveHead();
                        try testing.expectEqualStrings("/v1/responses?model=gpt-5", req.head.target);
                        break :blk try ws.Conn.accept(testing.allocator, s_io, stream, &req, 1024 * 1024);
                    };
                    defer conn.deinit();
                    if (tls_mode) try testing.expectEqualStrings("/v1/responses?model=gpt-5", target);

                    {
                        var m1 = try conn.readMessage();
                        defer m1.deinit(testing.allocator);
                        var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
                        defer arena_s.deinit();
                        const obj = (try std.json.parseFromSliceLeaky(
                            std.json.Value,
                            arena_s.allocator(),
                            m1.text,
                            .{},
                        )).object;
                        try testing.expectEqualStrings("response.create", obj.get("type").?.string);
                        try testing.expectEqual(@as(?std.json.Value, null), obj.get("stream"));
                        try testing.expectEqual(@as(?std.json.Value, null), obj.get("previous_response_id"));
                        try testing.expectEqual(@as(usize, 1), obj.get("input").?.array.items.len);

                        try conn.writeText(
                            "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hello\"}",
                        );
                        try conn.writeText(
                            "{\"type\":\"response.output_item.done\",\"output_index\":0," ++
                                "\"item\":{\"type\":\"message\"}}",
                        );
                        try conn.writeText(
                            "{\"type\":\"response.completed\"," ++
                                "\"response\":{\"id\":\"resp_1\",\"status\":\"completed\"}}",
                        );
                    }

                    {
                        var m2 = try conn.readMessage();
                        defer m2.deinit(testing.allocator);
                        var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
                        defer arena_s.deinit();
                        const obj = (try std.json.parseFromSliceLeaky(
                            std.json.Value,
                            arena_s.allocator(),
                            m2.text,
                            .{},
                        )).object;
                        try testing.expectEqualStrings("resp_1", obj.get("previous_response_id").?.string);
                        try testing.expectEqual(@as(usize, 1), obj.get("input").?.array.items.len);
                        try testing.expectEqualStrings(
                            "next",
                            obj.get("input").?.array.items[0].object.get("content").?.string,
                        );

                        try conn.writeText(
                            "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"world\"}",
                        );
                        try conn.writeText(
                            "{\"type\":\"response.output_item.done\",\"output_index\":0," ++
                                "\"item\":{\"type\":\"message\"}}",
                        );
                        try conn.writeText(
                            "{\"type\":\"response.completed\"," ++
                                "\"response\":{\"id\":\"resp_2\",\"status\":\"completed\"}}",
                        );
                    }
                }
            };

            var accepted: u32 = 0;
            var srv_task = try io_arg.concurrent(Server.run, .{ &listener, io_arg, use_tls, &accepted });
            defer srv_task.cancel(io_arg) catch {};

            var trust: tls.TrustStore = undefined;
            try trust.initPem(tls.test_p521_root_pem);
            defer trust.deinit(testing.allocator);

            var url_buf: [128]u8 = undefined;
            const url = try std.mem.print(
                &url_buf,
                "{s}://localhost:{d}/v1/responses?model=gpt-5",
                .{ if (use_tls) "https" else "http", port },
            );
            var http_prov: Http = try .init(testing.allocator, io_arg, .{ .url = url, .token = "tok" });
            defer http_prov.deinit();
            http_prov.client.custom_trust = &trust;
            const prov = http_prov.asProvider();

            const model: models.Entry = .{
                .name = "gpt-5",
                .id = "gpt-5",
                .provider = "openai",
                .shape = .openai_responses,
                .responses = .{ .store = false, .websocket = true },
                .max_output = 1024,
            };

            var abort: Latch = .{};
            var diag: Diagnostics = .{};
            var rec1: Recorder = .{ .gpa = testing.allocator };
            defer rec1.deinit();
            const msgs1 = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
            const f1 = try prov.stream(
                .{ .system = "", .messages = &msgs1, .tools = .empty, .model = &model },
                rec1.sink(),
                &abort,
                &diag,
            );
            try testing.expectEqual(provider.Finish.stop, f1);
            try testing.expectEqualStrings("hello", rec1.text.items);

            var rec2: Recorder = .{ .gpa = testing.allocator };
            defer rec2.deinit();
            const msgs2 = [_]provider.Message{
                .{ .user = .{ .text = "hi" } },
                .{ .assistant = .{ .text = "hello", .tool_calls = &.{} } },
                .{ .user = .{ .text = "next" } },
            };
            const f2 = try prov.stream(
                .{ .system = "", .messages = &msgs2, .tools = .empty, .model = &model },
                rec2.sink(),
                &abort,
                &diag,
            );
            try testing.expectEqual(provider.Finish.stop, f2);
            try testing.expectEqualStrings("world", rec2.text.items);

            try srv_task.await(io_arg);
            try testing.expectEqual(@as(u32, 1), accepted);
        }
    };

    try runMode.exec(io, false);
    try runMode.exec(io, true);
}

test "Responses WebSocket falls back to full history on previous_response_not_found" {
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

            {
                var m1 = try conn.readMessage();
                defer m1.deinit(testing.allocator);
                try conn.writeText(
                    "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"first\"}",
                );
                try conn.writeText(
                    "{\"type\":\"response.completed\"," ++
                        "\"response\":{\"id\":\"resp_1\",\"status\":\"completed\"}}",
                );
            }
            {
                var m2 = try conn.readMessage();
                defer m2.deinit(testing.allocator);
                try testing.expect(std.mem.find(u8, m2.text, "\"previous_response_id\":\"resp_1\"") != null);
                try conn.writeText(
                    "{\"type\":\"error\"," ++
                        "\"error\":{\"code\":\"previous_response_not_found\",\"message\":\"expired\"}}",
                );
            }
            {
                var m3 = try conn.readMessage();
                defer m3.deinit(testing.allocator);
                try testing.expect(std.mem.find(u8, m3.text, "previous_response_id") == null);
                try testing.expect(std.mem.find(u8, m3.text, "\"hi\"") != null);
                try testing.expect(std.mem.find(u8, m3.text, "\"second\"") != null);
                try conn.writeText(
                    "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"recovered\"}",
                );
                try conn.writeText(
                    "{\"type\":\"response.completed\"," ++
                        "\"response\":{\"id\":\"resp_2\",\"status\":\"completed\"}}",
                );
            }
        }
    };

    var srv_task = try io.concurrent(Server.run, .{ &listener, io });
    defer srv_task.cancel(io) catch {};

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "ws://127.0.0.1:{d}/v1/responses", .{port});
    var http_prov: Http = try .init(testing.allocator, io, .{ .url = url, .token = "tok" });
    defer http_prov.deinit();
    const prov = http_prov.asProvider();
    const model: models.Entry = .{
        .name = "gpt-5",
        .id = "gpt-5",
        .provider = "openai",
        .shape = .openai_responses,
        .responses = .{ .store = false },
        .max_output = 1024,
    };

    var abort: Latch = .{};
    var diag: Diagnostics = .{};
    var rec1: Recorder = .{ .gpa = testing.allocator };
    defer rec1.deinit();
    const msgs1 = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    _ = try prov.stream(
        .{ .system = "", .messages = &msgs1, .tools = .empty, .model = &model },
        rec1.sink(),
        &abort,
        &diag,
    );

    var rec2: Recorder = .{ .gpa = testing.allocator };
    defer rec2.deinit();
    const msgs2 = [_]provider.Message{
        .{ .user = .{ .text = "hi" } },
        .{ .assistant = .{ .text = "first", .tool_calls = &.{} } },
        .{ .user = .{ .text = "second" } },
    };
    const f2 = try prov.stream(
        .{ .system = "", .messages = &msgs2, .tools = .empty, .model = &model },
        rec2.sink(),
        &abort,
        &diag,
    );
    try testing.expectEqual(provider.Finish.stop, f2);
    try testing.expectEqualStrings("recovered", rec2.text.items);
    try srv_task.await(io);
}

test "Responses WebSocket refreshes command-backed token on 401 handshake" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const token_file = try std.Io.Dir.path.join(arena, &.{ root, "token" });
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "stale-ws\n" });

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");

    var commands: auth.Commands = try .init(testing.allocator, io, &env, &.{
        .{ .provider = "mock", .command = &.{ "/bin/sh", "-c", try arena.print("cat \"{s}\"", .{token_file}) } },
    }, null, .fromSeconds(5));
    defer commands.deinit();
    commands.start(null);
    defer commands.stop();

    const pending = commands.find("mock").?;
    const initial = try pending.wait(testing.allocator, io);
    defer initial.deinit(testing.allocator);
    try testing.expectEqualStrings("stale-ws", initial.result.token);

    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *std.Io.net.Server, s_io: std.Io, dir: std.Io.Dir) !void {
            {
                var stream = try l.accept(s_io);
                defer stream.close(s_io);
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = stream.reader(s_io, &r_buf);
                var sw = stream.writer(s_io, &w_buf);
                var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                var req = try http_srv.receiveHead();
                try dir.writeFile(s_io, .{ .sub_path = "token", .data = "fresh-ws\n" });
                try req.respond("{\"error\":{\"message\":\"expired\"}}", .{
                    .status = .unauthorized,
                    .keep_alive = false,
                });
            }
            {
                var stream = try l.accept(s_io);
                defer stream.close(s_io);
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = stream.reader(s_io, &r_buf);
                var sw = stream.writer(s_io, &w_buf);
                var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                var req = try http_srv.receiveHead();
                var saw_fresh = false;
                var it = req.iterateHeaders();
                while (it.next()) |hdr| {
                    if (std.ascii.eqlIgnoreCase(hdr.name, "authorization") and
                        std.mem.eql(u8, hdr.value, "Bearer fresh-ws"))
                    {
                        saw_fresh = true;
                    }
                }
                try testing.expect(saw_fresh);
                var conn = try ws.Conn.accept(testing.allocator, s_io, stream, &req, 1024 * 1024);
                defer conn.deinit();
                var m = try conn.readMessage();
                defer m.deinit(testing.allocator);
                try conn.writeText(
                    "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"authed\"}",
                );
                try conn.writeText(
                    "{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\"}}",
                );
            }
        }
    };

    var srv_task = try io.concurrent(Server.run, .{ &listener, io, tmp.dir });
    defer srv_task.cancel(io) catch {};

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "ws://127.0.0.1:{d}/v1/responses", .{port});
    var http_prov: Http = try .init(testing.allocator, io, .{
        .url = url,
        .token = null,
        .pending_token = pending,
    });
    defer http_prov.deinit();

    const model: models.Entry = .{
        .name = "gpt-5",
        .id = "gpt-5",
        .provider = "mock",
        .shape = .openai_responses,
        .max_output = 1024,
    };
    var abort: Latch = .{};
    var diag: Diagnostics = .{};
    var rec: Recorder = .{ .gpa = testing.allocator };
    defer rec.deinit();
    const msgs = [_]provider.Message{.{ .user = .{ .text = "hi" } }};
    const finish = try http_prov.asProvider().stream(
        .{ .system = "", .messages = &msgs, .tools = .empty, .model = &model },
        rec.sink(),
        &abort,
        &diag,
    );
    try testing.expectEqual(provider.Finish.stop, finish);
    try testing.expectEqualStrings("authed", rec.text.items);
    try srv_task.await(io);
}

test "Responses WebSocket mid-stream abort unblocks promptly and discards dirty socket" {
    const io = testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var delta_sent: std.Io.Event = .unset;
    var release_first: std.Io.Event = .unset;

    const Server = struct {
        fn run(
            l: *std.Io.net.Server,
            s_io: std.Io,
            sent: *std.Io.Event,
            release: *std.Io.Event,
            accepted: *u32,
        ) !void {
            {
                var stream = try l.accept(s_io);
                defer stream.close(s_io);
                accepted.* += 1;
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = stream.reader(s_io, &r_buf);
                var sw = stream.writer(s_io, &w_buf);
                var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                var req = try http_srv.receiveHead();
                var conn = try ws.Conn.accept(testing.allocator, s_io, stream, &req, 1024 * 1024);
                defer conn.deinit();
                var m = try conn.readMessage();
                defer m.deinit(testing.allocator);
                try conn.writeText("{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"part\"}");
                sent.set(s_io);
                release.waitUncancelable(s_io);
            }
            {
                var stream = try l.accept(s_io);
                defer stream.close(s_io);
                accepted.* += 1;
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = stream.reader(s_io, &r_buf);
                var sw = stream.writer(s_io, &w_buf);
                var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                var req = try http_srv.receiveHead();
                var conn = try ws.Conn.accept(testing.allocator, s_io, stream, &req, 1024 * 1024);
                defer conn.deinit();
                var m = try conn.readMessage();
                defer m.deinit(testing.allocator);
                try conn.writeText(
                    "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"clean\"}",
                );
                try conn.writeText(
                    "{\"type\":\"response.completed\",\"response\":{\"id\":\"r2\",\"status\":\"completed\"}}",
                );
            }
        }
    };

    var accepted: u32 = 0;
    var srv_task = try io.concurrent(Server.run, .{ &listener, io, &delta_sent, &release_first, &accepted });
    defer {
        release_first.set(io);
        srv_task.cancel(io) catch {};
    }

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "ws://127.0.0.1:{d}/v1/responses", .{port});
    var http_prov: Http = try .init(testing.allocator, io, .{ .url = url, .token = "tok" });
    defer http_prov.deinit();
    const prov = http_prov.asProvider();
    const model: models.Entry = .{
        .name = "gpt-5",
        .id = "gpt-5",
        .provider = "openai",
        .shape = .openai_responses,
        .max_output = 1024,
    };

    var abort1: Latch = .{};
    var diag1: Diagnostics = .{};
    var rec1: Recorder = .{ .gpa = testing.allocator };
    defer rec1.deinit();
    const msgs = [_]provider.Message{.{ .user = .{ .text = "hi" } }};

    const Run = struct {
        fn go(
            p: provider.Provider,
            m: *const models.Entry,
            ms: []const provider.Message,
            s: provider.StreamSink,
            a: *Latch,
            d: *Diagnostics,
        ) provider.StreamError!provider.Finish {
            return p.stream(.{ .system = "", .messages = ms, .tools = .empty, .model = m }, s, a, d);
        }
    };

    var t1 = try io.concurrent(Run.go, .{ prov, &model, &msgs, rec1.sink(), &abort1, &diag1 });
    try delta_sent.wait(io);
    abort1.set(io);
    try testing.expectError(error.Aborted, t1.await(io));
    release_first.set(io);

    var abort2: Latch = .{};
    var diag2: Diagnostics = .{};
    var rec2: Recorder = .{ .gpa = testing.allocator };
    defer rec2.deinit();
    const f2 = try prov.stream(
        .{ .system = "", .messages = &msgs, .tools = .empty, .model = &model },
        rec2.sink(),
        &abort2,
        &diag2,
    );
    try testing.expectEqual(provider.Finish.stop, f2);
    try testing.expectEqualStrings("clean", rec2.text.items);
    try srv_task.await(io);
    try testing.expectEqual(@as(u32, 2), accepted);
}

test {
    _ = sse;
    _ = chaining;
    _ = strict;
    _ = chat_completions;
    _ = deepgram_ws;
    _ = anthropic_messages;
    _ = openai_responses;
    _ = openai_transcriptions;
    _ = gemini;
}

fn fuzzProvider(comptime api: type, comptime corpus: []const []const u8) !void {
    const target = struct {
        fn run(events: []const u8) anyerror!void {
            var recorder: Recorder = .{ .gpa = testing.allocator };
            defer recorder.deinit();
            _ = replay(api.Parser, &recorder, events) catch |err| switch (err) {
                error.Provider, error.ContextOverflow => {},
                error.Aborted, error.Http, error.OutOfMemory => return err,
            };
        }
    }.run;
    try helpers.fuzzBytes(16 * 1024, target, corpus);
}

test "anthropic messages parser handles any event stream without crashing or leaking" {
    try fuzzProvider(anthropic_messages, &.{
        @embedFile("testdata/anthropic_tools.sse"),
        @embedFile("testdata/anthropic_thinking.sse"),
    });
}

test "chat completions parser handles any event stream without crashing or leaking" {
    try fuzzProvider(chat_completions, &.{
        @embedFile("testdata/model_a_tools.sse"),
        @embedFile("testdata/model_c_tools.sse"),
    });
}

test "openai responses parser handles any event stream without crashing or leaking" {
    try fuzzProvider(openai_responses, &.{
        @embedFile("testdata/openai_tools.sse"),
    });
}

test "gemini parser handles any event stream without crashing or leaking" {
    try fuzzProvider(gemini, &.{
        @embedFile("testdata/gemini_tools.sse"),
        @embedFile("testdata/gemini_thinking.sse"),
    });
}

test "Http.transcribe runs one-shot WAV over deepgram_ws WebSocket" {
    const io = testing.io;
    var arena_s: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_s.deinit();
    const arena = arena_s.allocator();

    const bind: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try bind.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const Server = struct {
        fn run(gpa: Allocator, run_io: std.Io, s: *std.Io.net.Server) void {
            var stream = s.accept(run_io) catch return;
            defer stream.close(run_io);
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = stream.reader(run_io, &rbuf);
            var sw = stream.writer(run_io, &wbuf);
            var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
            var req = http_srv.receiveHead() catch return;
            const conn = ws.Conn.accept(gpa, run_io, stream, &req, 1024 * 1024) catch return;
            defer conn.deinit();

            var got_pcm: usize = 0;
            while (true) {
                var msg = conn.readMessage() catch break;
                defer msg.deinit(gpa);
                switch (msg) {
                    .binary => |pcm| got_pcm += pcm.len,
                    .text => |txt| {
                        if (std.mem.find(u8, txt, "CloseStream") != null) {
                            if (got_pcm > 0) {
                                const reply_json =
                                    "{\"type\":\"Results\",\"is_final\":true," ++
                                    "\"channel\":{\"alternatives\":[{\"transcript\":\"one shot ws\"}]}}";
                                conn.writeText(reply_json) catch break;
                            }
                            conn.writeClose(.normal, "") catch break;
                            break;
                        }
                    },
                    .close, .closed => break,
                }
            }
        }
    };

    var srv_task = try io.concurrent(Server.run, .{ testing.allocator, io, &server });
    defer srv_task.await(io);

    const url = try arena.print("ws://127.0.0.1:{d}/v1/listen?interim_results=true", .{port});
    const entry: models.Entry = .{
        .name = "nova-3",
        .id = "nova-3",
        .provider = "deepgram",
        .shape = .deepgram_ws,
        .url = url,
        .max_output = 0,
    };

    var http_prov: Http = try .init(testing.allocator, io, .{ .url = url, .token = "dg-key" });
    defer http_prov.deinit();

    var wav: [44 + 8]u8 = undefined;
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 36 + 8, .little);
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
    @memcpy(wav[44..52], "\x01\x00\x02\x00\x03\x00\x04\x00");

    var abort: Latch = .{};
    var diag: Diagnostics = .{};
    const text = try http_prov.asProvider().transcribe(
        arena,
        .{ .model = &entry, .data = &wav, .media_type = "audio/wav" },
        &abort,
        &diag,
    );
    try testing.expectEqualStrings("one shot ws", text);
}
