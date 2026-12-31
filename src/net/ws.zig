//! Full-duplex RFC 6455 WebSocket client and server over plain TCP and `tls.Duplex`.

const std = @import("std");
const flate = std.compress.flate;
const assert = std.debug.assert;
const Io = std.Io;
const HostName = Io.net.HostName;
const Allocator = std.mem.Allocator;
const Uri = std.Uri;

const Locked = @import("../base/locked.zig").Locked;
const workaround = @import("../base/workaround.zig");
const helpers = @import("../testing.zig");
const http = @import("http.zig");
const tls = @import("tls.zig");

const ws_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const socket_read_buf_len: usize = 16 * 1024;
const socket_write_buf_len: usize = 4 * 1024;
const rx_buf_len: usize = 16 * 1024;
const max_handshake_bytes: usize = 16 * 1024;
const max_failure_body_bytes: usize = 16 * 1024;
const max_control_payload: usize = 125;
const max_control_frames_per_message: u32 = 1024;
const mask_chunk_len: usize = 4096;
/// The RSV1 bit of a frame, which marks a compressed message.
const compressed_bit: u8 = 0x40;

pub const Role = enum {
    client,
    server,
};

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,

    fn fromRaw(raw: u4) ?Opcode {
        return switch (raw) {
            0x0 => .continuation,
            0x1 => .text,
            0x2 => .binary,
            0x8 => .close,
            0x9 => .ping,
            0xA => .pong,
            else => null,
        };
    }

    fn isControl(self: Opcode) bool {
        return @backingInt(self) >= 0x8;
    }
};

pub const CloseCode = enum(u16) {
    normal = 1000,
    going_away = 1001,
    protocol_error = 1002,
    unsupported_data = 1003,
    invalid_payload = 1007,
    policy_violation = 1008,
    message_too_big = 1009,
    mandatory_extension = 1010,
    internal_error = 1011,
    _,

    fn isValidWireCode(code: u16) bool {
        return switch (code) {
            1000...1003, 1007...1011, 3000...4999 => true,
            else => false,
        };
    }
};

pub const ConnectOptions = struct {
    extra_headers: []const http.Header = &.{},
    subprotocol: ?[]const u8 = null,
    max_message_bytes: usize = 16 * 1024 * 1024,
};

pub const AcceptOptions = struct {
    max_message_bytes: usize = 16 * 1024 * 1024,
    /// Compresses messages if the client offers `permessage-deflate`.
    deflate: bool = false,
};

pub const HandshakeFailure = struct {
    status: ?http.Status = null,
    retry_after: ?[]u8 = null,
    body: []u8 = &.{},

    pub fn deinit(self: *HandshakeFailure, gpa: Allocator) void {
        if (self.retry_after) |v| gpa.free(v);
        if (self.body.len > 0) gpa.free(self.body);
        self.* = undefined;
    }
};

pub const Message = union(enum) {
    text: []u8,
    binary: []u8,
    close: CloseInfo,
    closed,

    pub const CloseInfo = struct {
        code: ?u16 = null,
        reason: []u8 = &.{},
    };

    pub fn deinit(self: *Message, gpa: Allocator) void {
        switch (self.*) {
            .text, .binary => |buf| gpa.free(buf),
            .close => |info| if (info.reason.len > 0) gpa.free(info.reason),
            .closed => {},
        }
        self.* = undefined;
    }
};

pub const Error = error{
    UnsupportedUriScheme,
    UriMissingHost,
    InvalidHostName,
    InvalidUri,
    InvalidHeader,
    HandshakeRejected,
    InvalidHandshake,
    ProtocolError,
    MessageTooBig,
    InvalidUtf8,
    UnexpectedEof,
    ConnectionClosed,
};

pub const Conn = struct {
    gpa: Allocator,
    io: Io,
    role: Role,
    transport: Transport,
    owns_stream: bool,
    max_message_bytes: usize,
    stream: Io.net.Stream,
    socket_read_buf: [socket_read_buf_len]u8,
    socket_write_buf: [socket_write_buf_len]u8,
    stream_reader: Io.net.Stream.Reader,
    stream_writer: Io.net.Stream.Writer,
    tls_duplex: tls.Duplex,
    rx_buf: [rx_buf_len]u8,
    rx_head: usize,
    rx_tail: usize,
    extra_rx: []u8,
    extra_rx_head: usize,
    // lint-ignore: J012 -- serializes WebSocket frame writes to the stream
    writes: Locked(struct { closed: bool = false }),
    peer_closed: bool,
    shutdown_called: std.atomic.Value(bool),
    deflate: ?*Deflate,

    pub const Transport = enum { plain, tls };

    pub const ConnectError = Allocator.Error || Io.Cancelable || tls.Error || http.Client.ConnectError ||
        Io.Reader.Error || Io.Writer.Error || Io.net.Stream.Reader.Error || Io.net.Stream.Writer.Error || Error;

    pub const AcceptError = Allocator.Error || Io.Cancelable || tls.Error ||
        Io.Reader.Error || Io.Writer.Error || Error;

    pub const ReadError = Allocator.Error || Io.Cancelable || tls.Error ||
        Io.Reader.Error || Io.Writer.Error || Error;

    pub const WriteError = Allocator.Error || Io.Cancelable || tls.Error || Io.Writer.Error || Error;

    /// Connects to `uri` (`ws://` or `wss://`) and completes the HTTP/1.1 Upgrade handshake.
    /// Populates `failure` when the server responds with a non-101 HTTP status.
    pub fn connect(
        gpa: Allocator,
        client: *http.Client,
        uri: Uri,
        options: ConnectOptions,
        failure: ?*HandshakeFailure,
    ) ConnectError!*Conn {
        const transport = transportFromUri(uri) orelse return error.UnsupportedUriScheme;
        try validateConnectInputs(uri, options);

        var host_buf: [HostName.max_len]u8 = undefined;
        const host_name = http.hostOf(uri, &host_buf) catch |err| switch (err) {
            error.UriMissingHost => return error.UriMissingHost,
            error.NameTooLong, error.InvalidHostName => return error.InvalidHostName,
        };
        const port = uri.port orelse defaultPort(transport);
        const trust: ?*const tls.TrustStore = if (transport == .tls) try client.ensureTrustStore() else null;

        const stream = try client.openStream(switch (transport) {
            .plain => .plain,
            .tls => .tls,
        }, host_name, port);
        errdefer stream.close(client.io);

        const conn = try gpa.create(Conn);
        errdefer gpa.destroy(conn);
        conn.initBase(gpa, client.io, .client, transport, true, options.max_message_bytes, stream);

        if (transport == .tls) {
            const store = trust orelse unreachable;
            conn.tls_duplex.init(
                gpa,
                client.io,
                store,
                host_name.bytes,
                &conn.stream_reader.interface,
                &conn.stream_writer.interface,
            ) catch |err| return conn.unwrapTransportError(err);
        }
        errdefer if (transport == .tls) conn.tls_duplex.deinit();

        try conn.performClientHandshake(uri, host_name.bytes, port, options, failure);
        return conn;
    }

    /// Accepts a server-side WebSocket upgrade from an already parsed `std.http.Server.Request`.
    /// Borrows `stream`; `deinit` does not close it.
    pub fn accept(
        gpa: Allocator,
        io: Io,
        stream: Io.net.Stream,
        req: *std.http.Server.Request,
        options: AcceptOptions,
    ) AcceptError!*Conn {
        const client_key = validateServerUpgradeRequest(req) orelse return error.InvalidHandshake;
        var accept_buf: [28]u8 = undefined;
        const accept_key = computeAcceptKey(client_key, &accept_buf);

        const deflate: ?*Deflate = if (options.deflate and offersDeflate(req)) try .create(gpa) else null;
        errdefer if (deflate) |found| found.destroy(gpa);
        try writeServer101(req.server.out, accept_key, deflate != null);
        try req.server.out.flush();

        const conn = try gpa.create(Conn);
        errdefer gpa.destroy(conn);
        conn.initBase(gpa, io, .server, .plain, false, options.max_message_bytes, stream);
        conn.deflate = deflate;
        errdefer conn.freeExtraRx();
        try conn.seedRx(req.server.reader.in.buffered());
        return conn;
    }

    /// Accepts a TLS-wrapped server-side WebSocket upgrade over `stream`.
    /// Borrows `stream`; `deinit` does not close it. When `out_target` is non-null,
    /// writes an allocated copy of the HTTP request target.
    pub fn acceptTls(
        gpa: Allocator,
        io: Io,
        stream: Io.net.Stream,
        identity: *const tls.ServerIdentity,
        max_message_bytes: usize,
        out_target: ?*[]u8,
    ) AcceptError!*Conn {
        const conn = try gpa.create(Conn);
        errdefer gpa.destroy(conn);
        conn.initBase(gpa, io, .server, .tls, false, max_message_bytes, stream);

        try conn.tls_duplex.initServer(
            gpa,
            io,
            identity,
            &conn.stream_reader.interface,
            &conn.stream_writer.interface,
        );
        errdefer conn.tls_duplex.deinit();
        errdefer conn.freeExtraRx();

        const head_end = try conn.readHandshakeHead();
        const head_bytes = conn.rx_buf[0..head_end];
        const parsed = parseServerUpgradeHead(head_bytes) orelse return error.InvalidHandshake;
        if (out_target) |target_ptr| {
            target_ptr.* = try gpa.dupe(u8, parsed.target);
        }
        errdefer if (out_target) |target_ptr| {
            gpa.free(target_ptr.*);
            target_ptr.* = &.{};
        };

        var accept_buf: [28]u8 = undefined;
        const accept_key = computeAcceptKey(parsed.key, &accept_buf);
        var resp_buf: [256]u8 = undefined;
        var w: Io.Writer = .fixed(&resp_buf);
        try writeServer101(&w, accept_key, false);
        try conn.writeTransport(w.buffered());
        conn.rx_head = head_end;
        return conn;
    }

    pub fn deinit(self: *Conn) void {
        if (self.transport == .tls) {
            self.tls_duplex.deinit();
        }
        self.freeExtraRx();
        if (self.owns_stream) {
            self.stream.close(self.io);
        }
        const gpa = self.gpa;
        if (self.deflate) |deflate| deflate.destroy(gpa);
        self.* = undefined;
        gpa.destroy(self);
    }

    /// Shuts down both directions of the underlying socket to unblock any
    /// concurrent `readMessage` immediately.
    pub fn shutdown(self: *Conn) void {
        self.shutdown_called.store(true, .release);
        // ziglint-ignore: Z026 -- shutdown is best-effort during abort or teardown
        self.stream.shutdown(self.io, .both) catch {};
    }

    pub fn writeText(self: *Conn, data: []const u8) WriteError!void {
        try self.writeFrame(.text, data);
    }

    pub fn writeBinary(self: *Conn, data: []const u8) WriteError!void {
        try self.writeFrame(.binary, data);
    }

    pub fn writePing(self: *Conn, data: []const u8) WriteError!void {
        if (data.len > max_control_payload) return error.ProtocolError;
        try self.writeFrame(.ping, data);
    }

    pub fn writeClose(self: *Conn, code: ?CloseCode, reason: []const u8) WriteError!void {
        var payload: [max_control_payload]u8 = undefined;
        var len: usize = 0;
        if (code) |c_val| {
            if (reason.len > max_control_payload - 2) return error.ProtocolError;
            std.mem.writeInt(u16, payload[0..2], @backingInt(c_val), .big);
            @memcpy(payload[2 .. 2 + reason.len], reason);
            len = 2 + reason.len;
        } else if (reason.len > 0) {
            return error.ProtocolError;
        }
        try self.writeFrame(.close, payload[0..len]);
    }

    /// Reads the next complete data or close message, reassembling fragmented
    /// frames, replying to pings, and validating UTF-8 on text and close payloads.
    pub fn readMessage(self: *Conn) ReadError!Message {
        if (self.peer_closed) return .closed;

        var assembled: std.ArrayList(u8) = .empty;
        errdefer assembled.deinit(self.gpa);
        var active_opcode: ?Opcode = null;
        var compressed = false;
        var control_frames: u32 = 0;

        while (true) {
            const header = (try self.readFrameHeader(active_opcode == null)) orelse {
                self.peer_closed = true;
                return .closed;
            };
            if (header.opcode.isControl()) {
                control_frames += 1;
                if (control_frames > max_control_frames_per_message) return error.ProtocolError;
                if (try self.handleControlFrame(header)) |close_msg| {
                    assembled.deinit(self.gpa);
                    return close_msg;
                }
                continue;
            }

            if (active_opcode == null) {
                if (header.opcode == .continuation) return error.ProtocolError;
                if (header.fin) {
                    return self.complete(header.opcode, try self.readPayloadAlloc(header), header.compressed);
                }
                compressed = header.compressed;
                active_opcode = header.opcode;
            } else {
                if (header.opcode != .continuation) return error.ProtocolError;
            }

            if (header.payload_len > self.max_message_bytes - assembled.items.len) {
                return error.MessageTooBig;
            }
            try self.appendFramePayload(&assembled, header);

            if (header.fin) {
                const opcode = active_opcode orelse unreachable;
                return self.complete(opcode, try assembled.toOwnedSlice(self.gpa), compressed);
            }
        }
    }

    /// Takes ownership of `payload`.
    fn complete(self: *Conn, opcode: Opcode, payload: []u8, compressed: bool) ReadError!Message {
        const data = if (compressed) blk: {
            defer self.gpa.free(payload);
            break :blk try inflate(self.gpa, payload, self.max_message_bytes);
        } else payload;
        errdefer self.gpa.free(data);
        if (opcode == .text and !std.unicode.utf8ValidateSlice(data)) return error.InvalidUtf8;
        return switch (opcode) {
            .text => .{ .text = data },
            .binary => .{ .binary = data },
            else => unreachable,
        };
    }

    fn initBase(
        self: *Conn,
        gpa: Allocator,
        io: Io,
        role: Role,
        transport: Transport,
        owns_stream: bool,
        max_message_bytes: usize,
        stream: Io.net.Stream,
    ) void {
        self.gpa = gpa;
        self.io = io;
        self.role = role;
        self.transport = transport;
        self.owns_stream = owns_stream;
        self.max_message_bytes = max_message_bytes;
        self.stream = stream;
        self.stream_reader = stream.reader(io, &self.socket_read_buf);
        self.stream_writer = stream.writer(io, &self.socket_write_buf);
        self.tls_duplex = undefined;
        self.rx_head = 0;
        self.rx_tail = 0;
        self.extra_rx = &.{};
        self.extra_rx_head = 0;
        self.writes = .init(.{});
        self.peer_closed = false;
        self.shutdown_called = .init(false);
        self.deflate = null;
    }

    fn freeExtraRx(self: *Conn) void {
        if (self.extra_rx.len > 0) {
            self.gpa.free(self.extra_rx);
            self.extra_rx = &.{};
            self.extra_rx_head = 0;
        }
    }

    fn seedRx(self: *Conn, bytes: []const u8) Allocator.Error!void {
        if (bytes.len == 0) return;
        if (bytes.len <= self.rx_buf.len) {
            @memcpy(self.rx_buf[0..bytes.len], bytes);
            self.rx_head = 0;
            self.rx_tail = bytes.len;
        } else {
            self.extra_rx = try self.gpa.dupe(u8, bytes);
            self.extra_rx_head = 0;
        }
    }

    fn performClientHandshake(
        self: *Conn,
        uri: Uri,
        host: []const u8,
        port: u16,
        options: ConnectOptions,
        failure: ?*HandshakeFailure,
    ) ConnectError!void {
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        var key_buf: [24]u8 = undefined;
        const ws_key = std.base64.standard.Encoder.encode(&key_buf, &nonce);

        var req_buf: std.ArrayList(u8) = .empty;
        defer req_buf.deinit(self.gpa);
        try formatClientUpgradeRequest(&req_buf, self.gpa, uri, host, port, ws_key, options);
        self.writeTransport(req_buf.items) catch |err| return self.unwrapTransportError(err);

        const head_end = self.readHandshakeHead() catch |err| return self.unwrapTransportError(err);
        const head = http.ResponseHead.parse(self.rx_buf[0..head_end]) catch return error.InvalidHandshake;
        self.rx_head = head_end;

        if (head.status != .switching_protocols) {
            if (failure) |out| {
                try self.populateFailure(out, head);
            }
            return error.HandshakeRejected;
        }

        var expected_accept: [28]u8 = undefined;
        const accept_key = computeAcceptKey(ws_key, &expected_accept);
        if (!validateClientUpgradeResponse(head, accept_key, options.subprotocol)) {
            return error.InvalidHandshake;
        }
    }

    fn readHandshakeHead(
        self: *Conn,
    ) (Error || Io.Cancelable || tls.Error || Io.Reader.Error || Io.Writer.Error)!usize {
        while (true) {
            if (std.mem.find(u8, self.rx_buf[0..self.rx_tail], "\r\n\r\n")) |idx| {
                return idx + 4;
            }
            if (self.rx_tail >= max_handshake_bytes) return error.InvalidHandshake;
            const n = try self.readTransport(self.rx_buf[self.rx_tail..max_handshake_bytes]);
            if (n == 0) return error.UnexpectedEof;
            self.rx_tail += n;
        }
    }

    fn populateFailure(
        self: *Conn,
        out: *HandshakeFailure,
        head: http.ResponseHead,
    ) Allocator.Error!void {
        out.deinit(self.gpa);
        out.* = .{};
        out.status = head.status;
        var it = head.iterateHeaders();
        while (it.next()) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "retry-after") and out.retry_after == null) {
                out.retry_after = try self.gpa.dupe(u8, hdr.value);
            }
        }

        const want: usize = if (head.content_length) |cl|
            @intCast(@min(cl, max_failure_body_bytes))
        else
            max_failure_body_bytes;

        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(self.gpa);
        const buffered = self.rx_buf[self.rx_head..self.rx_tail];
        if (buffered.len > 0) {
            const take = @min(buffered.len, want);
            try body.appendSlice(self.gpa, buffered[0..take]);
            self.rx_head += take;
        }
        if (head.content_length != null) {
            while (body.items.len < want) {
                var chunk: [2048]u8 = undefined;
                const rem = @min(chunk.len, want - body.items.len);
                const n = self.readTransport(chunk[0..rem]) catch break;
                if (n == 0) break;
                try body.appendSlice(self.gpa, chunk[0..n]);
            }
        } else if (body.items.len == 0 and
            head.status != .no_content and
            head.status != .not_modified and
            (head.transfer_encoding == .chunked or !head.keep_alive))
        {
            var chunk: [2048]u8 = undefined;
            const n = self.readTransport(&chunk) catch 0;
            if (n > 0) try body.appendSlice(self.gpa, chunk[0..@min(n, want)]);
        }
        if (body.items.len > 0) {
            out.body = try body.toOwnedSlice(self.gpa);
        }
    }

    const FrameHeader = struct {
        fin: bool,
        opcode: Opcode,
        compressed: bool,
        masked: bool,
        mask: [4]u8,
        payload_len: usize,
    };

    fn readFrameHeader(self: *Conn, allow_eof: bool) ReadError!?FrameHeader {
        var prefix: [2]u8 = undefined;
        const first_read = try self.readFirstByte(allow_eof);
        const b0 = first_read orelse return null;
        prefix[0] = b0;
        try self.readExact(prefix[1..2]);

        const fin = (prefix[0] & 0x80) != 0;
        const opcode = Opcode.fromRaw(@truncate(prefix[0] & 0x0f)) orelse return error.ProtocolError;
        const compressed = prefix[0] & 0x70 == compressed_bit;
        const may_compress = self.deflate != null and (opcode == .text or opcode == .binary);
        if (prefix[0] & 0x70 != 0 and !(compressed and may_compress)) return error.ProtocolError;
        const masked = (prefix[1] & 0x80) != 0;
        const len7: u7 = @truncate(prefix[1] & 0x7f);

        if (self.role == .server and !masked) return error.ProtocolError;
        if (self.role == .client and masked) return error.ProtocolError;
        if (opcode.isControl() and (!fin or len7 > max_control_payload)) return error.ProtocolError;

        const payload_len_u64: u64 = switch (len7) {
            0...125 => len7,
            126 => blk: {
                var ext: [2]u8 = undefined;
                try self.readExact(&ext);
                break :blk std.mem.readInt(u16, &ext, .big);
            },
            127 => blk: {
                var ext: [8]u8 = undefined;
                try self.readExact(&ext);
                const val = std.mem.readInt(u64, &ext, .big);
                if ((val & (@as(u64, 1) << 63)) != 0) return error.ProtocolError;
                break :blk val;
            },
        };
        if (payload_len_u64 > self.max_message_bytes) return error.MessageTooBig;
        const payload_len: usize = @intCast(payload_len_u64);

        var mask: [4]u8 = .{ 0, 0, 0, 0 };
        if (masked) try self.readExact(&mask);

        return .{
            .fin = fin,
            .opcode = opcode,
            .compressed = compressed,
            .masked = masked,
            .mask = mask,
            .payload_len = payload_len,
        };
    }

    fn handleControlFrame(self: *Conn, header: FrameHeader) ReadError!?Message {
        var payload: [max_control_payload]u8 = undefined;
        const slice = payload[0..header.payload_len];
        if (slice.len > 0) {
            try self.readExact(slice);
            if (header.masked) applyMask(slice, header.mask, 0);
        }
        switch (header.opcode) {
            .ping => {
                // ziglint-ignore: Z026 -- peer disconnect during pong reply surfaces on the next read
                self.writeFrame(.pong, slice) catch {};
                return null;
            },
            .pong => return null,
            .close => {
                self.peer_closed = true;
                var info: Message.CloseInfo = .{};
                if (slice.len == 1) return error.ProtocolError;
                if (slice.len >= 2) {
                    const code = std.mem.readInt(u16, slice[0..2], .big);
                    if (!CloseCode.isValidWireCode(code)) return error.ProtocolError;
                    const reason = slice[2..];
                    if (!std.unicode.utf8ValidateSlice(reason)) return error.InvalidUtf8;
                    info.code = code;
                    if (reason.len > 0) info.reason = try self.gpa.dupe(u8, reason);
                }
                // ziglint-ignore: Z026 -- close echo is best-effort before returning peer close
                self.writeFrame(.close, if (slice.len >= 2) slice[0..2] else &.{}) catch {};
                return .{ .close = info };
            },
            else => unreachable,
        }
    }

    fn readPayloadAlloc(self: *Conn, header: FrameHeader) ReadError![]u8 {
        const buf = try self.gpa.alloc(u8, header.payload_len);
        errdefer self.gpa.free(buf);
        if (buf.len > 0) {
            try self.readExact(buf);
            if (header.masked) applyMask(buf, header.mask, 0);
        }
        return buf;
    }

    fn appendFramePayload(self: *Conn, list: *std.ArrayList(u8), header: FrameHeader) ReadError!void {
        if (header.payload_len == 0) return;
        const start = list.items.len;
        try list.resize(self.gpa, start + header.payload_len);
        const dest = list.items[start..];
        try self.readExact(dest);
        if (header.masked) applyMask(dest, header.mask, 0);
    }

    /// After a close frame, further close frames are left out and other frames
    /// return `error.ConnectionClosed`.
    fn writeFrame(self: *Conn, opcode: Opcode, data: []const u8) WriteError!void {
        const guard = try self.writes.lockCancelable(self.io);
        defer guard.unlock(self.io);
        if (guard.value.closed) return if (opcode == .close) {} else error.ConnectionClosed;
        if (opcode == .close) guard.value.closed = true;

        var header_buf: [14]u8 = undefined;
        var h_len: usize = 2;
        header_buf[0] = 0x80 | @as(u8, @backingInt(opcode));
        const payload = if (self.deflate) |deflate| blk: {
            if (opcode.isControl()) break :blk data;
            header_buf[0] |= compressed_bit;
            break :blk try deflate.compress(data);
        } else data;
        const mask_bit: u8 = if (self.role == .client) 0x80 else 0x00;

        if (payload.len <= 125) {
            header_buf[1] = mask_bit | @as(u8, @intCast(payload.len));
        } else if (payload.len <= std.math.maxInt(u16)) {
            header_buf[1] = mask_bit | 126;
            std.mem.writeInt(u16, header_buf[2..4], @intCast(payload.len), .big);
            h_len = 4;
        } else {
            header_buf[1] = mask_bit | 127;
            std.mem.writeInt(u64, header_buf[2..10], @intCast(payload.len), .big);
            h_len = 10;
        }

        if (self.role == .server) {
            try self.writeTransport(header_buf[0..h_len]);
            if (payload.len > 0) try self.writeTransport(payload);
            return;
        }

        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        @memcpy(header_buf[h_len .. h_len + 4], &mask);
        h_len += 4;

        if (payload.len == 0) {
            try self.writeTransport(header_buf[0..h_len]);
            return;
        }

        if (h_len + payload.len <= mask_chunk_len) {
            var combined: [mask_chunk_len]u8 = undefined;
            @memcpy(combined[0..h_len], header_buf[0..h_len]);
            @memcpy(combined[h_len .. h_len + payload.len], payload);
            applyMask(combined[h_len .. h_len + payload.len], mask, 0);
            try self.writeTransport(combined[0 .. h_len + payload.len]);
            return;
        }

        try self.writeTransport(header_buf[0..h_len]);
        var chunk_buf: [mask_chunk_len]u8 = undefined;
        var offset: usize = 0;
        while (offset < payload.len) {
            const take = @min(chunk_buf.len, payload.len - offset);
            @memcpy(chunk_buf[0..take], payload[offset .. offset + take]);
            applyMask(chunk_buf[0..take], mask, offset);
            try self.writeTransport(chunk_buf[0..take]);
            offset += take;
        }
    }

    fn readFirstByte(self: *Conn, allow_eof: bool) ReadError!?u8 {
        var byte: [1]u8 = undefined;
        const taken = self.drainBuffered(&byte);
        if (taken == 1) return byte[0];

        const n = self.readTransport(&self.rx_buf) catch |err| {
            if (allow_eof and self.shutdown_called.load(.acquire)) return null;
            return err;
        };
        if (n == 0) {
            if (allow_eof) return null;
            return error.UnexpectedEof;
        }
        self.rx_head = 1;
        self.rx_tail = n;
        return self.rx_buf[0];
    }

    fn readExact(self: *Conn, dest: []u8) ReadError!void {
        var offset = self.drainBuffered(dest);
        while (offset < dest.len) {
            const remaining = dest.len - offset;
            if (remaining >= 4096) {
                const n = try self.readTransport(dest[offset..]);
                if (n == 0) return error.UnexpectedEof;
                offset += n;
            } else {
                const n = try self.readTransport(&self.rx_buf);
                if (n == 0) return error.UnexpectedEof;
                self.rx_head = 0;
                self.rx_tail = n;
                offset += self.drainBuffered(dest[offset..]);
            }
        }
    }

    fn drainBuffered(self: *Conn, dest: []u8) usize {
        var offset: usize = 0;
        if (self.extra_rx_head < self.extra_rx.len) {
            const avail = self.extra_rx[self.extra_rx_head..];
            const take = @min(avail.len, dest.len);
            @memcpy(dest[0..take], avail[0..take]);
            self.extra_rx_head += take;
            offset += take;
            if (self.extra_rx_head == self.extra_rx.len) self.freeExtraRx();
        }
        if (offset < dest.len and self.rx_head < self.rx_tail) {
            const avail = self.rx_buf[self.rx_head..self.rx_tail];
            const take = @min(avail.len, dest.len - offset);
            @memcpy(dest[offset .. offset + take], avail[0..take]);
            self.rx_head += take;
            offset += take;
            if (self.rx_head == self.rx_tail) {
                self.rx_head = 0;
                self.rx_tail = 0;
            }
        }
        return offset;
    }

    fn readTransport(self: *Conn, dest: []u8) (Io.Cancelable || tls.Error || Io.Reader.Error || Io.Writer.Error)!usize {
        return switch (self.transport) {
            .plain => blk: {
                const r = &self.stream_reader.interface;
                if (r.bufferedLen() == 0) {
                    r.fillMore() catch |err| switch (err) {
                        error.EndOfStream => break :blk 0,
                        error.ReadFailed => return error.ReadFailed,
                    };
                }
                const avail = r.buffered();
                const count = @min(avail.len, dest.len);
                @memcpy(dest[0..count], avail[0..count]);
                r.toss(count);
                break :blk count;
            },
            .tls => self.tls_duplex.read(dest),
        };
    }

    fn writeTransport(self: *Conn, data: []const u8) (Io.Cancelable || tls.Error || Io.Writer.Error)!void {
        switch (self.transport) {
            .plain => {
                try self.stream_writer.interface.writeAll(data);
                try self.stream_writer.interface.flush();
            },
            .tls => try self.tls_duplex.writeAll(data),
        }
    }

    fn unwrapTransportError(self: *const Conn, err: anyerror) ConnectError {
        if (err == error.ReadFailed) {
            if (self.stream_reader.err) |e| return e;
        } else if (err == error.WriteFailed) {
            if (self.stream_writer.err) |e| return e;
        }
        return @errorCast(err);
    }
};

fn transportFromUri(uri: Uri) ?Conn.Transport {
    if (std.ascii.eqlIgnoreCase(uri.scheme, "ws")) return .plain;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "wss")) return .tls;
    return null;
}

fn defaultPort(transport: Conn.Transport) u16 {
    return switch (transport) {
        .plain => 80,
        .tls => 443,
    };
}

fn validateConnectInputs(uri: Uri, options: ConnectOptions) Error!void {
    if (!http.isValidUriComponent(uri.path)) return error.InvalidUri;
    if (uri.query) |q| {
        if (!http.isValidUriComponent(q)) return error.InvalidUri;
    }
    if (options.subprotocol) |sp| {
        if (!http.isToken(sp)) return error.InvalidHeader;
    }
    for (options.extra_headers) |hdr| {
        if (!http.isToken(hdr.name)) return error.InvalidHeader;
        if (isManagedWsHeader(hdr.name)) return error.InvalidHeader;
        if (!http.isValue(hdr.value)) return error.InvalidHeader;
    }
}

fn isManagedWsHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "host") or
        std.ascii.eqlIgnoreCase(name, "upgrade") or
        std.ascii.eqlIgnoreCase(name, "connection") or
        std.ascii.eqlIgnoreCase(name, "sec-websocket-key") or
        std.ascii.eqlIgnoreCase(name, "sec-websocket-version") or
        std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol");
}

fn formatClientUpgradeRequest(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    uri: Uri,
    host: []const u8,
    port: u16,
    ws_key: []const u8,
    options: ConnectOptions,
) Allocator.Error!void {
    try out.appendSlice(gpa, "GET ");
    const path_raw = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    if (path_raw.len == 0) {
        try out.append(gpa, '/');
    } else {
        try out.appendSlice(gpa, path_raw);
    }
    if (uri.query) |q| {
        try out.append(gpa, '?');
        try out.appendSlice(gpa, switch (q) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        });
    }
    try out.appendSlice(gpa, " HTTP/1.1\r\nHost: ");
    const ipv6 = std.mem.findScalar(u8, host, ':') != null;
    if (ipv6) try out.append(gpa, '[');
    try out.appendSlice(gpa, host);
    if (ipv6) try out.append(gpa, ']');
    if (uri.port != null) {
        var port_buf: [8]u8 = undefined;
        const port_text = std.mem.print(&port_buf, ":{d}", .{port}) catch unreachable;
        try out.appendSlice(gpa, port_text);
    }
    try out.appendSlice(gpa, "\r\n");
    if (!http.hasHeader(options.extra_headers, "user-agent")) {
        try out.appendSlice(gpa, "User-Agent: jig\r\n");
    }
    try out.appendSlice(gpa, "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ");
    try out.appendSlice(gpa, ws_key);
    try out.appendSlice(gpa, "\r\nSec-WebSocket-Version: 13\r\n");
    if (options.subprotocol) |sp| {
        try out.appendSlice(gpa, "Sec-WebSocket-Protocol: ");
        try out.appendSlice(gpa, sp);
        try out.appendSlice(gpa, "\r\n");
    }
    for (options.extra_headers) |hdr| {
        try out.appendSlice(gpa, hdr.name);
        try out.appendSlice(gpa, ": ");
        try out.appendSlice(gpa, hdr.value);
        try out.appendSlice(gpa, "\r\n");
    }
    try out.appendSlice(gpa, "\r\n");
}

fn computeAcceptKey(client_key: []const u8, out: *[28]u8) []const u8 {
    var hasher: std.crypto.hash.Sha1 = .init(.{});
    hasher.update(client_key);
    hasher.update(ws_guid);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    return std.base64.standard.Encoder.encode(out, &digest);
}

fn headerHasToken(value: []const u8, token: []const u8) bool {
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (std.ascii.eqlIgnoreCase(trimmed, token)) return true;
    }
    return false;
}

fn validateClientUpgradeResponse(
    head: http.ResponseHead,
    expected_accept: []const u8,
    expected_subprotocol: ?[]const u8,
) bool {
    var has_upgrade = false;
    var has_connection = false;
    var accept_seen = false;
    var accept_ok = false;
    var subprotocol_ok = true;

    var it = head.iterateHeaders();
    while (it.next()) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "upgrade")) {
            if (headerHasToken(hdr.value, "websocket")) has_upgrade = true;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "connection")) {
            if (headerHasToken(hdr.value, "upgrade")) has_connection = true;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-accept")) {
            if (accept_seen) return false;
            accept_seen = true;
            accept_ok = std.mem.eql(u8, std.mem.trim(u8, hdr.value, " \t"), expected_accept);
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-protocol")) {
            if (expected_subprotocol) |want| {
                if (!std.mem.eql(u8, std.mem.trim(u8, hdr.value, " \t"), want)) subprotocol_ok = false;
            } else {
                subprotocol_ok = false;
            }
        }
    }
    return has_upgrade and has_connection and accept_ok and subprotocol_ok;
}

fn validateServerUpgradeRequest(req: *const std.http.Server.Request) ?[]const u8 {
    if (req.head.method != .GET) return null;
    var has_upgrade = false;
    var has_connection = false;
    var version_ok = false;
    var key: ?[]const u8 = null;

    var it = req.iterateHeaders();
    while (it.next()) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "upgrade")) {
            if (headerHasToken(hdr.value, "websocket")) has_upgrade = true;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "connection")) {
            if (headerHasToken(hdr.value, "upgrade")) has_connection = true;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-version")) {
            version_ok = std.mem.eql(u8, std.mem.trim(u8, hdr.value, " \t"), "13");
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-key")) {
            const trimmed = std.mem.trim(u8, hdr.value, " \t");
            if (trimmed.len > 0) key = trimmed;
        }
    }
    if (!has_upgrade or !has_connection or !version_ok) return null;
    return key;
}

const ParsedServerHead = struct {
    target: []const u8,
    key: []const u8,
};

fn parseServerUpgradeHead(bytes: []const u8) ?ParsedServerHead {
    const head = std.http.Server.Request.Head.parse(bytes) catch return null;
    if (head.method != .GET) return null;

    var it: std.http.HeaderIterator = .init(bytes);
    var has_upgrade = false;
    var has_connection = false;
    var version_ok = false;
    var key: ?[]const u8 = null;
    while (it.next()) |hdr| {
        const value = std.mem.trim(u8, hdr.value, " \t");
        if (std.ascii.eqlIgnoreCase(hdr.name, "upgrade")) {
            if (headerHasToken(value, "websocket")) has_upgrade = true;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "connection")) {
            if (headerHasToken(value, "upgrade")) has_connection = true;
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-version")) {
            version_ok = std.mem.eql(u8, value, "13");
        } else if (std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-key")) {
            if (value.len > 0) key = value;
        }
    }
    if (!has_upgrade or !has_connection or !version_ok) return null;
    return .{ .target = head.target, .key = key orelse return null };
}

fn writeServer101(w: *Io.Writer, accept_key: []const u8, deflate: bool) Io.Writer.Error!void {
    try w.writeAll(
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: ",
    );
    try w.writeAll(accept_key);
    if (deflate) {
        try w.writeAll("\r\nSec-WebSocket-Extensions: permessage-deflate; client_no_context_takeover");
    }
    try w.writeAll("\r\n\r\n");
}

/// Whether the client offers `permessage-deflate` without a limit for the server
/// or an unknown parameter.
fn offersDeflate(req: *const std.http.Server.Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |hdr| {
        if (!std.ascii.eqlIgnoreCase(hdr.name, "sec-websocket-extensions")) continue;
        var offers = std.mem.splitScalar(u8, hdr.value, ',');
        while (offers.next()) |offer| {
            if (isDeflateOffer(offer)) return true;
        }
    }
    return false;
}

fn isDeflateOffer(offer: []const u8) bool {
    var parts = std.mem.splitScalar(u8, offer, ';');
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, parts.first(), " \t"), "permessage-deflate")) return false;
    while (parts.next()) |param| {
        const name = std.mem.trim(u8, std.mem.sliceTo(param, '='), " \t");
        const allowed = std.ascii.eqlIgnoreCase(name, "client_max_window_bits") or
            std.ascii.eqlIgnoreCase(name, "client_no_context_takeover");
        if (!allowed) return false;
    }
    return true;
}

/// Compresses the messages of one connection. Each message can refer to the
/// text of the ones before it.
const Deflate = struct {
    const Slot = Io.Writer.Error!flate.Compress;
    const kept_capacity = 256 * 1024;

    out: Io.Writer.Allocating,
    slot: Slot,
    comp: *flate.Compress,
    window: [flate.max_window_len]u8,

    /// Separates `flate.Compress.init` and the error union into `noinline`
    /// frames to keep the caller's stack small.
    fn create(gpa: Allocator) Allocator.Error!*Deflate {
        comptime workaround.recheckAfter(
            "0.17.1",
            "std.compress.flate.Compress.init copies ~225 KiB through the stack in debug builds",
        );
        const self = try gpa.create(Deflate);
        errdefer gpa.destroy(self);
        self.out = try .initCapacity(gpa, 1024);
        errdefer self.out.deinit();
        initSlot(&self.slot, &self.out.writer, &self.window);
        self.comp = unwrapSlot(&self.slot) catch return error.OutOfMemory;
        return self;
    }

    fn destroy(self: *Deflate, gpa: Allocator) void {
        self.out.deinit();
        gpa.destroy(self);
    }

    noinline fn initSlot(slot: *Slot, target: *Io.Writer, window: []u8) void {
        slot.* = .init(target, window, .raw, .fastest);
    }

    noinline fn unwrapSlot(slot: *Slot) Io.Writer.Error!*flate.Compress {
        return if (slot.*) |*comp| comp else |err| err;
    }

    /// Returns the compressed message, which is valid until the next call. It
    /// ends with an empty stored block without its last four bytes (RFC 7692).
    fn compress(self: *Deflate, data: []const u8) (Allocator.Error || Io.Writer.Error)![]const u8 {
        if (self.out.writer.buffer.len > kept_capacity) {
            const gpa = self.out.allocator;
            self.out.deinit();
            self.out = .init(gpa);
            try self.out.ensureUnusedCapacity(1024);
        } else self.out.clearRetainingCapacity();
        try self.comp.writer.writeAll(data);
        try self.comp.writer.flush();
        try self.out.writer.writeByte(0);
        return self.out.written();
    }
};

/// Decompresses one message that does not refer to an earlier one.
fn inflate(gpa: Allocator, compressed: []const u8, max_bytes: usize) (Allocator.Error || Error)![]u8 {
    const stored_block_end = "\x00\x00\xff\xff";
    const final_block = "\x01\x00\x00\xff\xff";
    const input = try std.mem.concat(gpa, u8, &.{ compressed, stored_block_end, final_block });
    defer gpa.free(input);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var reader: Io.Reader = .fixed(input);
    var decompress: flate.Decompress = .init(&reader, .raw, window);
    return decompress.reader.allocRemaining(gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.MessageTooBig,
        error.ReadFailed => error.ProtocolError,
    };
}

fn applyMask(data: []u8, mask: [4]u8, start_offset: usize) void {
    for (data, 0..) |*byte, idx| {
        byte.* ^= mask[(start_offset + idx) & 3];
    }
}

const testing = std.testing;

fn listenLoopback(io: Io) !Io.net.Server {
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    return addr.listen(io, .{ .reuse_address = true });
}

fn buildRawFrame(
    gpa: Allocator,
    fin: bool,
    opcode: Opcode,
    masked: bool,
    mask: [4]u8,
    payload: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, (if (fin) @as(u8, 0x80) else 0) | @as(u8, @backingInt(opcode)));
    const m_bit: u8 = if (masked) 0x80 else 0;
    if (payload.len <= 125) {
        try out.append(gpa, m_bit | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try out.append(gpa, m_bit | 126);
        var ext: [2]u8 = undefined;
        std.mem.writeInt(u16, &ext, @intCast(payload.len), .big);
        try out.appendSlice(gpa, &ext);
    } else {
        try out.append(gpa, m_bit | 127);
        var ext: [8]u8 = undefined;
        std.mem.writeInt(u64, &ext, @intCast(payload.len), .big);
        try out.appendSlice(gpa, &ext);
    }
    if (masked) try out.appendSlice(gpa, &mask);
    const start = out.items.len;
    try out.appendSlice(gpa, payload);
    if (masked) applyMask(out.items[start..], mask, 0);
    return out.toOwnedSlice(gpa);
}

test "Conn.connect uses the proxy of the client" {
    var client: http.Client = .{
        .allocator = testing.allocator,
        .io = testing.io,
        .proxies = .{ .plain = .unsupported, .tls = .unsupported },
    };
    defer client.deinit();
    for ([_][]const u8{ "ws://example.com/", "wss://example.com/" }) |url| {
        const uri: Uri = try .parse(url);
        try testing.expectError(error.UnsupportedProxy, Conn.connect(testing.allocator, &client, uri, .{}, null));
    }
}

test "ws computeAcceptKey matches RFC 6455 test vector" {
    var buf: [28]u8 = undefined;
    const got = computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &buf);
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", got);
}

test "ws client and server exchange small, 126-byte, and 64KiB+ frames over ws and wss" {
    const io = testing.io;
    const sizes = [_]usize{ 0, 12, 126, 1024, 70_000 };

    const runCase = struct {
        fn exec(io_arg: Io, use_tls: bool) !void {
            var listener = try listenLoopback(io_arg);
            defer listener.deinit(io_arg);
            const port = listener.socket.address.getPort();

            const Server = struct {
                fn run(l: *Io.net.Server, s_io: Io, tls_mode: bool) !void {
                    var stream = try l.accept(s_io);
                    defer stream.close(s_io);

                    var identity: tls.ServerIdentity = undefined;
                    if (tls_mode) try identity.init(tls.test_p384_leaf_pem, tls.test_p384_key_pem);
                    defer if (tls_mode) identity.deinit();

                    var target: []u8 = &.{};
                    defer if (target.len > 0) testing.allocator.free(target);

                    const ws_conn: *Conn = if (tls_mode)
                        try Conn.acceptTls(testing.allocator, s_io, stream, &identity, 256 * 1024, &target)
                    else blk: {
                        var r_buf: [4096]u8 = undefined;
                        var w_buf: [4096]u8 = undefined;
                        var sr = stream.reader(s_io, &r_buf);
                        var sw = stream.writer(s_io, &w_buf);
                        var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                        var req = try http_srv.receiveHead();
                        try testing.expectEqualStrings("/echo?foo=bar", req.head.target);
                        break :blk try Conn.accept(testing.allocator, s_io, stream, &req, .{
                            .max_message_bytes = 256 * 1024,
                        });
                    };
                    defer ws_conn.deinit();
                    if (tls_mode) try testing.expectEqualStrings("/echo?foo=bar", target);

                    while (true) {
                        var msg = try ws_conn.readMessage();
                        defer msg.deinit(testing.allocator);
                        switch (msg) {
                            .text => |data| try ws_conn.writeText(data),
                            .binary => |data| try ws_conn.writeBinary(data),
                            .close => break,
                            .closed => break,
                        }
                    }
                }
            };

            var srv_task = try io_arg.concurrent(Server.run, .{ &listener, io_arg, use_tls });
            defer srv_task.cancel(io_arg) catch {};

            var trust: tls.TrustStore = undefined;
            try trust.initPem(tls.test_p521_root_pem);
            defer trust.deinit(testing.allocator);

            var client: http.Client = .{
                .allocator = testing.allocator,
                .io = io_arg,
                .custom_trust = &trust,
            };
            defer client.deinit();

            var url_buf: [128]u8 = undefined;
            const url = try std.mem.print(
                &url_buf,
                "{s}://localhost:{d}/echo?foo=bar",
                .{ if (use_tls) "wss" else "ws", port },
            );
            var conn = try Conn.connect(testing.allocator, &client, try Uri.parse(url), .{}, null);
            defer conn.deinit();

            for (sizes) |sz| {
                const payload = try testing.allocator.alloc(u8, sz);
                defer testing.allocator.free(payload);
                @memset(payload, 'a');
                try conn.writeText(payload);
                var reply = try conn.readMessage();
                defer reply.deinit(testing.allocator);
                try testing.expectEqualStrings(payload, reply.text);

                for (payload, 0..) |*b, idx| b.* = @truncate(idx *% 7 +% 1);
                try conn.writeBinary(payload);
                var bin_reply = try conn.readMessage();
                defer bin_reply.deinit(testing.allocator);
                try testing.expectEqualSlices(u8, payload, bin_reply.binary);
            }

            try conn.writeClose(.normal, "bye");
            var close_reply = try conn.readMessage();
            defer close_reply.deinit(testing.allocator);
            try testing.expectEqual(@as(?u16, 1000), close_reply.close.code);
            try srv_task.await(io_arg);
        }
    };

    try runCase.exec(io, false);
    try runCase.exec(io, true);
}

test "ws reassembles fragments, answers a ping, keeps frames that follow the 101, and sends nothing after its close" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, s_io: Io) !void {
            var stream = try l.accept(s_io);
            defer stream.close(s_io);

            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var sr = stream.reader(s_io, &r_buf);
            var sw = stream.writer(s_io, &w_buf);
            var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
            const req = try http_srv.receiveHead();
            const key = validateServerUpgradeRequest(&req) orelse return error.InvalidHandshake;
            var accept_buf: [28]u8 = undefined;
            const accept_key = computeAcceptKey(key, &accept_buf);

            const f1 = try buildRawFrame(testing.allocator, false, .text, false, .{ 0, 0, 0, 0 }, "hello ");
            defer testing.allocator.free(f1);
            const ping = try buildRawFrame(testing.allocator, true, .ping, false, .{ 0, 0, 0, 0 }, "p1");
            defer testing.allocator.free(ping);
            const f2 = try buildRawFrame(testing.allocator, true, .continuation, false, .{ 0, 0, 0, 0 }, "world");
            defer testing.allocator.free(f2);
            const close_f = try buildRawFrame(testing.allocator, true, .close, false, .{ 0, 0, 0, 0 }, "\x03\xe8done");
            defer testing.allocator.free(close_f);

            try writeServer101(&sw.interface, accept_key, false);
            try sw.interface.writeAll(f1);
            try sw.interface.writeAll(ping);
            try sw.interface.writeAll(f2);
            try sw.interface.flush();

            var pong_hdr: [2]u8 = undefined;
            try sr.interface.readSliceAll(&pong_hdr);
            try testing.expectEqual(@as(u8, 0x8A), pong_hdr[0]);
            try testing.expectEqual(@as(u8, 0x82), pong_hdr[1]);
            var pong_mask: [4]u8 = undefined;
            var pong_body: [2]u8 = undefined;
            try sr.interface.readSliceAll(&pong_mask);
            try sr.interface.readSliceAll(&pong_body);
            applyMask(&pong_body, pong_mask, 0);
            try testing.expectEqualStrings("p1", &pong_body);

            try sw.interface.writeAll(close_f);
            try sw.interface.flush();

            const echo = try sr.interface.takeArray(8);
            try testing.expectEqualSlices(u8, &.{ 0x88, 0x82 }, echo[0..2]);
            try testing.expectError(error.EndOfStream, sr.interface.takeByte());
        }
    };

    var srv_task = try io.concurrent(Server.run, .{ &listener, io });
    defer srv_task.cancel(io) catch {};

    var client: http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "ws://127.0.0.1:{d}/frag", .{port});
    var conn = try Conn.connect(testing.allocator, &client, try Uri.parse(url), .{}, null);
    defer conn.deinit();

    var msg = try conn.readMessage();
    defer msg.deinit(testing.allocator);
    try testing.expectEqualStrings("hello world", msg.text);

    var close_msg = try conn.readMessage();
    defer close_msg.deinit(testing.allocator);
    try testing.expectEqual(@as(?u16, 1000), close_msg.close.code);
    try testing.expectEqualStrings("done", close_msg.close.reason);

    var after = try conn.readMessage();
    defer after.deinit(testing.allocator);
    try testing.expect(after == .closed);
    try conn.writeClose(.normal, "");
    try testing.expectError(error.ConnectionClosed, conn.writeText("late"));
    conn.shutdown();
    try srv_task.await(io);
}

test "ws compresses messages for a client that offers permessage-deflate, and limits what it decompresses" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);

    const Server = struct {
        fn run(l: *Io.net.Server, s_io: Io) !void {
            var stream = try l.accept(s_io);
            defer stream.close(s_io);
            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var sr = stream.reader(s_io, &r_buf);
            var sw = stream.writer(s_io, &w_buf);
            var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
            var req = try http_srv.receiveHead();
            var conn = try Conn.accept(testing.allocator, s_io, stream, &req, .{
                .max_message_bytes = 1000,
                .deflate = true,
            });
            defer conn.deinit();
            while (true) {
                var message = try conn.readMessage();
                defer message.deinit(testing.allocator);
                try conn.writeText(message.text);
            }
        }
    };
    var srv_task = try io.concurrent(Server.run, .{ &listener, io });
    var joined = false;
    defer if (!joined) srv_task.cancel(io) catch {};

    const address = listener.socket.address;
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var r_buf: [4096]u8 = undefined;
    var w_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &r_buf);
    var writer = stream.writer(io, &w_buf);
    try writer.interface.writeAll("GET / HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n\r\n");
    try writer.interface.flush();
    var agreed = false;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (line.len == 2) break;
        if (std.mem.startsWith(u8, line, "Sec-WebSocket-Extensions: permessage-deflate;")) agreed = true;
    }
    try testing.expect(agreed);

    const rfc_7692_hello = "\xc1\x87\x00\x00\x00\x00\xf2\x48\xcd\xc9\xc9\x07\x00";
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(testing.allocator);
    for (0..3) |_| {
        try writer.interface.writeAll(rfc_7692_hello);
        try writer.interface.flush();
        const head = try reader.interface.takeArray(2);
        try testing.expectEqual(0xc1, head[0]);
        if (received.items.len > 0) try received.appendSlice(testing.allocator, "\x00\x00\xff\xff");
        try received.appendSlice(testing.allocator, try reader.interface.take(head[1]));
    }
    const text = try inflate(testing.allocator, received.items, 100);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("HelloHelloHello", text);

    var deflate: *Deflate = try .create(testing.allocator);
    defer deflate.destroy(testing.allocator);
    const zeros: [1001]u8 = @splat('0');
    const largest = try inflate(testing.allocator, try deflate.compress(zeros[0..1000]), 1000);
    defer testing.allocator.free(largest);
    try testing.expectEqualStrings(zeros[0..1000], largest);
    deflate.destroy(testing.allocator);
    deflate = try .create(testing.allocator);
    const bomb = try deflate.compress(&zeros);
    try testing.expect(bomb.len < 126);
    try writer.interface.writeAll(&.{ 0xc1, 0x80 | @as(u8, @intCast(bomb.len)), 0, 0, 0, 0 });
    try writer.interface.writeAll(bomb);
    try writer.interface.flush();
    joined = true;
    try testing.expectError(error.MessageTooBig, srv_task.await(io));
}

test "ws accepts permessage-deflate offers that only have client parameters" {
    try testing.expect(isDeflateOffer("permessage-deflate"));
    try testing.expect(isDeflateOffer(" permessage-deflate; client_max_window_bits"));
    try testing.expect(!isDeflateOffer("permessage-deflate; server_max_window_bits=10"));
    try testing.expect(!isDeflateOffer("permessage-deflate; server_no_context_takeover"));
    try testing.expect(!isDeflateOffer("permessage-deflate; unknown=1"));
    try testing.expect(!isDeflateOffer("x-webkit-deflate-frame"));
}

test "ws rejects invalid UTF-8, oversized frames, and populates HandshakeFailure on non-101" {
    const io = testing.io;
    var listener = try listenLoopback(io);
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Server = struct {
        fn run(l: *Io.net.Server, s_io: Io) !void {
            {
                var stream = try l.accept(s_io);
                defer stream.close(s_io);
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = stream.reader(s_io, &r_buf);
                var sw = stream.writer(s_io, &w_buf);
                var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                var req = try http_srv.receiveHead();
                try req.respond("rate limited", .{
                    .status = .too_many_requests,
                    .keep_alive = false,
                    .extra_headers = &.{.{ .name = "retry-after", .value = "7" }},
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
                var conn = try Conn.accept(testing.allocator, s_io, stream, &req, .{ .max_message_bytes = 64 });
                defer conn.deinit();
                try conn.writeText(&.{ 0xff, 0xfe });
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
                var conn = try Conn.accept(testing.allocator, s_io, stream, &req, .{ .max_message_bytes = 1024 });
                defer conn.deinit();
                const big: [100]u8 = @splat('x');
                try conn.writeText(&big);
            }
        }
    };

    var srv_task = try io.concurrent(Server.run, .{ &listener, io });
    defer srv_task.cancel(io) catch {};

    var client: http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.mem.print(&url_buf, "ws://127.0.0.1:{d}/err", .{port});
    const uri: Uri = try .parse(url);

    var failure: HandshakeFailure = .{};
    defer failure.deinit(testing.allocator);
    try testing.expectError(error.HandshakeRejected, Conn.connect(testing.allocator, &client, uri, .{}, &failure));
    try testing.expectEqual(http.Status.too_many_requests, failure.status.?);
    try testing.expectEqualStrings("7", failure.retry_after.?);
    try testing.expectEqualStrings("rate limited", failure.body);

    {
        var conn = try Conn.connect(testing.allocator, &client, uri, .{ .max_message_bytes = 64 }, null);
        defer conn.deinit();
        try testing.expectError(error.InvalidUtf8, conn.readMessage());
    }
    {
        var conn = try Conn.connect(testing.allocator, &client, uri, .{ .max_message_bytes = 64 }, null);
        defer conn.deinit();
        try testing.expectError(error.MessageTooBig, conn.readMessage());
    }

    try srv_task.await(io);
}

test "ws runs full-duplex client and server over Marionette simulated Io" {
    const mar = @import("marionette");
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const bind_addr = mar.AnyNetworkControl.hostIp4(0, 8090);
        var listener = try bind_addr.listen(io, .{});
        defer listener.deinit(io);

        const Server = struct {
            fn run(l: *Io.net.Server, s_io: Io) !void {
                var stream = try l.accept(s_io);
                defer stream.close(s_io);
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = stream.reader(s_io, &r_buf);
                var sw = stream.writer(s_io, &w_buf);
                var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
                var req = try http_srv.receiveHead();
                var conn = try Conn.accept(testing.allocator, s_io, stream, &req, .{ .max_message_bytes = 64 * 1024 });
                defer conn.deinit();
                var msg = try conn.readMessage();
                defer msg.deinit(testing.allocator);
                try conn.writeText(msg.text);
                try conn.writeClose(.normal, "");
            }
        };

        var srv_task = try io.concurrent(Server.run, .{ &listener, io });
        defer srv_task.cancel(io) catch {};

        var client: http.Client = .{
            .allocator = testing.allocator,
            .io = io,
            .tune_socket = null,
            .resolve = http.resolveWithIo,
        };
        defer client.deinit();

        var conn = try Conn.connect(
            testing.allocator,
            &client,
            try Uri.parse("ws://node0:8090/sim"),
            .{},
            null,
        );
        defer conn.deinit();

        try conn.writeText("marionette");
        var reply = try conn.readMessage();
        defer reply.deinit(testing.allocator);
        try testing.expectEqualStrings("marionette", reply.text);

        var close_msg = try conn.readMessage();
        defer close_msg.deinit(testing.allocator);
        try testing.expectEqual(@as(?u16, 1000), close_msg.close.code);
        try srv_task.await(io);
    }
}

test "ws.validateClientUpgradeResponse rejects unsolicited subprotocol and duplicate accept" {
    const expected = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";
    const ok_raw =
        "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
    const ok_head = try http.ResponseHead.parse(ok_raw);
    try testing.expect(validateClientUpgradeResponse(ok_head, expected, null));

    const unsolicited_raw =
        "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n" ++
        "Sec-WebSocket-Protocol: chat\r\n\r\n";
    const unsolicited_head = try http.ResponseHead.parse(unsolicited_raw);
    try testing.expect(!validateClientUpgradeResponse(unsolicited_head, expected, null));
    try testing.expect(validateClientUpgradeResponse(unsolicited_head, expected, "chat"));

    const dup_accept_raw =
        "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: wrong\r\n" ++
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
    const dup_head = try http.ResponseHead.parse(dup_accept_raw);
    try testing.expect(!validateClientUpgradeResponse(dup_head, expected, null));
}

test "ws.Conn.connect returns promptly on bodyless HTTP/1.1 keep-alive 401 rejection" {
    const io = testing.io;
    const bind: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try bind.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var done: Io.Event = .unset;
    const Server = struct {
        fn run(s: *Io.net.Server, run_io: Io, stop: *Io.Event) void {
            const stream = s.accept(run_io) catch return;
            defer stream.close(run_io);
            var rbuf: [1024]u8 = undefined;
            var wbuf: [1024]u8 = undefined;
            var sr = stream.reader(run_io, &rbuf);
            var sw = stream.writer(run_io, &wbuf);
            var http_srv: std.http.Server = .init(&sr.interface, &sw.interface);
            _ = http_srv.receiveHead() catch return;
            sw.interface.writeAll(
                "HTTP/1.1 401 Unauthorized\r\nConnection: keep-alive\r\n\r\n",
            ) catch return;
            sw.interface.flush() catch return;
            stop.wait(run_io) catch return;
        }
    };
    var srv_task = try io.concurrent(Server.run, .{ &listener, io, &done });
    defer {
        done.set(io);
        srv_task.await(io);
    }

    var client: http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var fail: HandshakeFailure = .{};
    defer fail.deinit(testing.allocator);
    const url = try testing.allocator.print("ws://127.0.0.1:{d}/auth", .{port});
    defer testing.allocator.free(url);
    try testing.expectError(
        error.HandshakeRejected,
        Conn.connect(testing.allocator, &client, try Uri.parse(url), .{}, &fail),
    );
    try testing.expectEqual(@as(?std.http.Status, .unauthorized), fail.status);
    try testing.expectEqualStrings("", fail.body);
}

test "ws upgrade replaces default User-Agent when extra_headers provides one" {
    const uri: Uri = try .parse("ws://example.test/socket");
    var default_req: std.ArrayList(u8) = .empty;
    defer default_req.deinit(testing.allocator);
    try formatClientUpgradeRequest(&default_req, testing.allocator, uri, "example.test", 80, "key==", .{});
    try testing.expect(std.mem.find(u8, default_req.items, "\r\nUser-Agent: jig\r\n") != null);

    var custom_req: std.ArrayList(u8) = .empty;
    defer custom_req.deinit(testing.allocator);
    try formatClientUpgradeRequest(&custom_req, testing.allocator, uri, "example.test", 80, "key==", .{
        .extra_headers = &.{.{ .name = "user-agent", .value = "custom-agent/1.0" }},
    });
    try testing.expect(std.mem.find(u8, custom_req.items, "User-Agent: jig") == null);
    try testing.expect(std.mem.find(u8, custom_req.items, "\r\nuser-agent: custom-agent/1.0\r\n") != null);
}
