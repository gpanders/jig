//! TLS 1.2/1.3 client backed by mbedTLS 3.6.x, with a sans-I/O core (`Engine`)
//! and a `std.Io.Reader`/`std.Io.Writer` adapter (`Stream`).
//!
//! Workaround for Zig 0.17 stdlib gaps. Remove this module and mbedTLS once
//! Zig's stdlib adds:
//! 1. P-521 (`secp521r1`) in `std.crypto.ecc`, `std.crypto.sign.ecdsa`, and
//!    `std.crypto.Certificate` (ziglang/zig#36185), including SHA-256 digests
//!    with a P-521 key.
//! 2. `ecdsa_secp521r1_sha512` (`0x0603`) in `std.crypto.tls.Client`.

const std = @import("std");
const c = @import("mbedtls_c");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

/// Recommended ciphertext buffer size for `Engine` RX and TX BIOs.
/// Holds a full TLS 1.3 record (16,645 bytes) plus headroom.
pub const bio_buffer_len: usize = 18 * 1024;

const host_name_len_max: usize = 255;

/// Upper bound on handshake / record steps without forward progress.
const io_steps_max: u32 = 1024;

pub const Error = error{
    OutOfMemory,
    PsaInitFailed,
    TrustStoreFailed,
    TrustStoreEmpty,
    CertParseFailed,
    InvalidHostName,
    TlsConfigFailed,
    TlsHandshakeFailed,
    TlsAlert,
    TlsConnectionTruncated,
    TlsProtocolError,
    CertificateExpired,
    CertificateNotYetValid,
    CertificateHostnameMismatch,
    CertificateUntrusted,
    CertificateVerifyFailed,
};

pub const Step = enum {
    complete,
    want_read,
    want_write,
};

pub const ReadResult = union(enum) {
    data: usize,
    want_read,
    want_write,
    eof,
};

pub const WriteResult = union(enum) {
    written: usize,
    want_read,
    want_write,
};

// psa_crypto_init is thread-safe and returns at once after the first call.
fn ensurePsaInit() Error!void {
    if (c.psa_crypto_init() != c.PSA_SUCCESS) return error.PsaInitFailed;
}

fn psaRng(_: ?*anyopaque, out: [*c]u8, len: usize) callconv(.c) c_int {
    if (len == 0) return 0;
    if (c.psa_generate_random(out, len) == c.PSA_SUCCESS) return 0;
    return c.MBEDTLS_ERR_ENTROPY_SOURCE_FAILED;
}

/// Root certificate trust store for TLS server verification.
/// Must stay pinned in memory after initialization because mbedTLS retains
/// pointers into it.
pub const TrustStore = struct {
    chain: c.mbedtls_x509_crt,
    der_bytes: []u8,
    loaded_count: u32,

    pub fn initSystem(
        self: *TrustStore,
        gpa: Allocator,
        io: Io,
        extra_pem_path: ?[]const u8,
    ) (Error || Io.Cancelable)!void {
        try ensurePsaInit();
        c.mbedtls_x509_crt_init(&self.chain);
        self.der_bytes = &.{};
        self.loaded_count = 0;
        errdefer self.deinit(gpa);

        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(gpa);
        const now = Io.Clock.real.now(io);
        bundle.rescan(gpa, io, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.TrustStoreFailed,
        };

        const der_bytes = try bundle.bytes.toOwnedSlice(gpa);
        self.der_bytes = der_bytes;

        var it = bundle.map.valueIterator();
        while (it.next()) |offset_ptr| {
            const offset = offset_ptr.*;
            const elem = std.crypto.Certificate.der.Element.parse(self.der_bytes, offset) catch continue;
            const cert_der = self.der_bytes[offset..elem.slice.end];
            const rc = c.mbedtls_x509_crt_parse_der_nocopy(&self.chain, cert_der.ptr, cert_der.len);
            if (rc == 0) {
                self.loaded_count += 1;
            } else if (rc == c.MBEDTLS_ERR_X509_ALLOC_FAILED) {
                return error.OutOfMemory;
            }
        }

        if (extra_pem_path) |path| if (path.len > 0) {
            try self.appendPemFile(gpa, io, path);
        };
        if (self.loaded_count == 0) return error.TrustStoreEmpty;
    }

    pub fn initPem(self: *TrustStore, pem: [:0]const u8) Error!void {
        try ensurePsaInit();
        c.mbedtls_x509_crt_init(&self.chain);
        self.der_bytes = &.{};
        self.loaded_count = 0;
        errdefer c.mbedtls_x509_crt_free(&self.chain);

        const rc = c.mbedtls_x509_crt_parse(&self.chain, pem.ptr, pem.len + 1);
        if (rc == c.MBEDTLS_ERR_X509_ALLOC_FAILED) return error.OutOfMemory;
        if (rc != 0) return error.CertParseFailed;
        self.loaded_count = 1;
    }

    pub fn deinit(self: *TrustStore, gpa: Allocator) void {
        c.mbedtls_x509_crt_free(&self.chain);
        if (self.der_bytes.len > 0) gpa.free(self.der_bytes);
        self.* = undefined;
    }

    fn appendPemFile(self: *TrustStore, gpa: Allocator, io: Io, path: []const u8) (Error || Io.Cancelable)!void {
        const pem_bytes_max = 8 * 1024 * 1024;
        const pem = Io.Dir.cwd().readFileAllocOptions(
            io,
            path,
            gpa,
            .limited(pem_bytes_max),
            .of(u8),
            0,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.TrustStoreFailed,
        };
        defer gpa.free(pem);

        const before = countCerts(&self.chain);
        const rc = c.mbedtls_x509_crt_parse(&self.chain, pem.ptr, pem.len + 1);
        if (rc == c.MBEDTLS_ERR_X509_ALLOC_FAILED) return error.OutOfMemory;
        if (rc < 0) return error.CertParseFailed;
        const added = countCerts(&self.chain) - before;
        if (added == 0) return error.CertParseFailed;
        self.loaded_count += added;
    }

    fn countCerts(chain: *const c.mbedtls_x509_crt) u32 {
        var count: u32 = 0;
        var current: ?*const c.mbedtls_x509_crt = chain;
        while (current) |node| {
            if (node.raw.len > 0) count +|= 1;
            current = node.next;
        }
        return count;
    }
};

const Fifo = struct {
    buf: []u8,
    head: usize = 0,
    tail: usize = 0,

    fn readable(self: *const Fifo) []const u8 {
        return self.buf[self.head..self.tail];
    }

    fn consume(self: *Fifo, count: usize) void {
        assert(count <= self.tail - self.head);
        self.head += count;
        if (self.head == self.tail) {
            self.head = 0;
            self.tail = 0;
        }
    }

    fn append(self: *Fifo, src: []const u8) usize {
        if (src.len == 0) return 0;
        if (self.buf.len - self.tail < src.len and self.head > 0) {
            const len = self.tail - self.head;
            @memmove(self.buf[0..len], self.buf[self.head..self.tail]);
            self.head = 0;
            self.tail = len;
        }
        const avail = self.buf.len - self.tail;
        const count = @min(src.len, avail);
        @memcpy(self.buf[self.tail..][0..count], src[0..count]);
        self.tail += count;
        return count;
    }
};

const Bio = struct {
    rx: Fifo,
    tx: Fifo,

    fn recv(ctx: ?*anyopaque, out: [*c]u8, len: usize) callconv(.c) c_int {
        const self: *Bio = @ptrCast(@alignCast(ctx.?));
        const avail = self.rx.readable();
        if (avail.len == 0) return c.MBEDTLS_ERR_SSL_WANT_READ;
        const count = @min(avail.len, len);
        @memcpy(out[0..count], avail[0..count]);
        self.rx.consume(count);
        return @intCast(count);
    }

    fn send(ctx: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) c_int {
        const self: *Bio = @ptrCast(@alignCast(ctx.?));
        const written = self.tx.append(data[0..len]);
        if (written == 0) return c.MBEDTLS_ERR_SSL_WANT_WRITE;
        return @intCast(written);
    }
};

/// Sans-I/O TLS 1.2/1.3 state machine. Does no socket or OS I/O: feed received
/// ciphertext with `feed`, send encrypted output from `pendingWrite`, and
/// advance with `handshake`, `read`, and `write`. Must stay pinned in memory
/// after init.
pub const Engine = struct {
    ssl: c.mbedtls_ssl_context,
    conf: c.mbedtls_ssl_config,
    bio: Bio,

    pub fn initClient(
        self: *Engine,
        trust: *const TrustStore,
        host: []const u8,
        rx_buf: []u8,
        tx_buf: []u8,
    ) Error!void {
        if (host.len == 0 or host.len > host_name_len_max) return error.InvalidHostName;
        if (std.mem.findScalar(u8, host, 0) != null) return error.InvalidHostName;
        try self.initConfig(c.MBEDTLS_SSL_IS_CLIENT, rx_buf, tx_buf);
        errdefer self.deinit();

        c.mbedtls_ssl_conf_authmode(&self.conf, c.MBEDTLS_SSL_VERIFY_REQUIRED);
        // The C API takes a mutable chain but does not change it during verification.
        c.mbedtls_ssl_conf_ca_chain(&self.conf, @constCast(&trust.chain), null);
        try self.setup();

        var host_z: [host_name_len_max + 1]u8 = undefined;
        @memcpy(host_z[0..host.len], host);
        host_z[host.len] = 0;
        const host_rc = c.mbedtls_ssl_set_hostname(&self.ssl, &host_z);
        if (host_rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
        if (host_rc != 0) return error.TlsConfigFailed;
    }

    fn initConfig(self: *Engine, endpoint: c_int, rx_buf: []u8, tx_buf: []u8) Error!void {
        assert(rx_buf.len > 0);
        assert(tx_buf.len > 0);
        try ensurePsaInit();
        c.mbedtls_ssl_init(&self.ssl);
        c.mbedtls_ssl_config_init(&self.conf);
        self.bio = .{ .rx = .{ .buf = rx_buf }, .tx = .{ .buf = tx_buf } };
        errdefer self.deinit();

        const def_rc = c.mbedtls_ssl_config_defaults(
            &self.conf,
            endpoint,
            c.MBEDTLS_SSL_TRANSPORT_STREAM,
            c.MBEDTLS_SSL_PRESET_DEFAULT,
        );
        if (def_rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
        if (def_rc != 0) return error.TlsConfigFailed;
        c.mbedtls_ssl_conf_rng(&self.conf, psaRng, null);
    }

    fn setup(self: *Engine) Error!void {
        const rc = c.mbedtls_ssl_setup(&self.ssl, &self.conf);
        if (rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
        if (rc != 0) return error.TlsConfigFailed;
        c.mbedtls_ssl_set_bio(&self.ssl, &self.bio, Bio.send, Bio.recv, null);
    }

    pub fn deinit(self: *Engine) void {
        c.mbedtls_ssl_free(&self.ssl);
        c.mbedtls_ssl_config_free(&self.conf);
        self.* = undefined;
    }

    pub fn feed(self: *Engine, ciphertext: []const u8) usize {
        return self.bio.rx.append(ciphertext);
    }

    /// True when unread ciphertext or decrypted plaintext is buffered in the engine.
    pub fn hasBufferedInput(self: *const Engine) bool {
        return self.bio.rx.readable().len > 0 or c.mbedtls_ssl_get_bytes_avail(&self.ssl) > 0;
    }

    pub fn pendingWrite(self: *const Engine) []const u8 {
        return self.bio.tx.readable();
    }

    pub fn advanceWrite(self: *Engine, count: usize) void {
        self.bio.tx.consume(count);
    }

    pub fn handshake(self: *Engine) Error!Step {
        const rc = c.mbedtls_ssl_handshake(&self.ssl);
        if (rc == 0) return .complete;
        if (rc == c.MBEDTLS_ERR_SSL_WANT_READ) return .want_read;
        if (rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) return .want_write;
        return mapSslError(&self.ssl, rc, error.TlsHandshakeFailed);
    }

    pub fn read(self: *Engine, out: []u8) Error!ReadResult {
        assert(out.len > 0);
        for (0..io_steps_max) |_| {
            const rc = c.mbedtls_ssl_read(&self.ssl, out.ptr, out.len);
            if (rc > 0) return .{ .data = @intCast(rc) };
            if (rc == 0 or rc == c.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) return .eof;
            if (rc == c.MBEDTLS_ERR_SSL_WANT_READ) return .want_read;
            if (rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) return .want_write;
            if (rc == c.MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) continue;
            return mapSslError(&self.ssl, rc, error.TlsProtocolError);
        }
        return error.TlsProtocolError;
    }

    pub fn write(self: *Engine, plaintext: []const u8) Error!WriteResult {
        assert(plaintext.len > 0);
        const rc = c.mbedtls_ssl_write(&self.ssl, plaintext.ptr, plaintext.len);
        if (rc > 0) return .{ .written = @intCast(rc) };
        if (rc == c.MBEDTLS_ERR_SSL_WANT_READ) return .want_read;
        if (rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) return .want_write;
        return mapSslError(&self.ssl, rc, error.TlsProtocolError);
    }
};

fn mapSslError(ssl: *const c.mbedtls_ssl_context, rc: c_int, fallback: Error) Error {
    if (rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
    if (rc == c.MBEDTLS_ERR_SSL_FATAL_ALERT_MESSAGE) return error.TlsAlert;
    if (rc == c.MBEDTLS_ERR_X509_CERT_VERIFY_FAILED) {
        const flags = c.mbedtls_ssl_get_verify_result(ssl);
        if (flags == std.math.maxInt(u32)) return error.CertificateVerifyFailed;
        if (flags & c.MBEDTLS_X509_BADCERT_CN_MISMATCH != 0) return error.CertificateHostnameMismatch;
        if (flags & c.MBEDTLS_X509_BADCERT_EXPIRED != 0) return error.CertificateExpired;
        if (flags & c.MBEDTLS_X509_BADCERT_FUTURE != 0) return error.CertificateNotYetValid;
        if (flags & c.MBEDTLS_X509_BADCERT_NOT_TRUSTED != 0) return error.CertificateUntrusted;
        return error.CertificateVerifyFailed;
    }
    return fallback;
}

/// Blocking `std.Io.Reader` and `std.Io.Writer` adapter over `Engine`.
/// Must stay pinned in memory after `init`.
pub const Stream = struct {
    engine: Engine,
    rx_buf: [bio_buffer_len]u8,
    tx_buf: [bio_buffer_len]u8,
    input: *Reader,
    output: *Writer,
    reader: Reader,
    writer: Writer,
    read_err: ?Error = null,
    write_err: ?Error = null,
    eof_reached: bool = false,
    close: Close,

    /// How a peer must end the stream.
    pub const Close = enum {
        /// TCP EOF without close_notify is `error.TlsConnectionTruncated`.
        require_close_notify,
        /// Treats TCP EOF without close_notify as end of stream for self-delimited protocols.
        allow_truncation,
    };

    const Fill = enum { data, eof };

    pub const InitError = Error || Reader.Error || Writer.Error;

    pub fn init(
        self: *Stream,
        trust: *const TrustStore,
        host: []const u8,
        input: *Reader,
        output: *Writer,
        read_buffer: []u8,
        write_buffer: []u8,
        close: Close,
    ) InitError!void {
        assert(read_buffer.len > 0);
        self.input = input;
        self.output = output;
        self.read_err = null;
        self.write_err = null;
        self.eof_reached = false;
        self.close = close;
        self.reader = .{
            .vtable = &.{ .stream = readerStream, .readVec = readerReadVec },
            .buffer = read_buffer,
            .seek = 0,
            .end = 0,
        };
        self.writer = .{
            .vtable = &.{ .drain = writerDrain, .flush = writerFlush },
            .buffer = write_buffer,
            .end = 0,
        };
        try self.engine.initClient(trust, host, &self.rx_buf, &self.tx_buf);
        errdefer self.engine.deinit();
        try self.handshake();
    }

    pub fn deinit(self: *Stream) void {
        self.engine.deinit();
        self.* = undefined;
    }

    /// True when EOF was observed or unread bytes sit in the reader or TLS engine.
    pub fn hasBufferedInput(self: *const Stream) bool {
        return self.eof_reached or self.reader.bufferedLen() > 0 or self.engine.hasBufferedInput();
    }

    fn handshake(self: *Stream) InitError!void {
        for (0..io_steps_max) |_| {
            const step = self.engine.handshake() catch |err| {
                // Flush any TLS alert before surfacing the error.
                self.flushPending() catch {}; // ziglint-ignore: Z026
                return err;
            };
            try self.flushPending();
            switch (step) {
                .complete => return,
                .want_write => {},
                .want_read => if (try self.pumpInput() == .eof) return error.TlsConnectionTruncated,
            }
        }
        return error.TlsHandshakeFailed;
    }

    fn flushPending(self: *Stream) Writer.Error!void {
        const pending = self.engine.pendingWrite();
        if (pending.len == 0) return;
        try self.output.writeAll(pending);
        self.engine.advanceWrite(pending.len);
        try self.output.flush();
    }

    fn pumpInput(self: *Stream) Reader.Error!Fill {
        for (0..io_steps_max) |_| {
            if (self.input.buffered().len > 0) break;
            self.input.fillMore() catch |err| switch (err) {
                error.EndOfStream => return .eof,
                error.ReadFailed => return error.ReadFailed,
            };
        }
        const avail = self.input.buffered();
        if (avail.len == 0) {
            self.read_err = error.TlsProtocolError;
            return error.ReadFailed;
        }
        const fed = self.engine.feed(avail);
        if (fed == 0) {
            self.read_err = error.TlsProtocolError;
            return error.ReadFailed;
        }
        self.input.toss(fed);
        return .data;
    }

    fn readerStream(r: *Reader, w: *Writer, limit: Io.Limit) Reader.StreamError!usize {
        _ = w;
        if (limit == .nothing) return 0;
        const self: *Stream = @alignCast(@fieldParentPtr("reader", r));
        return self.fillPlaintext();
    }

    fn readerReadVec(r: *Reader, data: [][]u8) Reader.Error!usize {
        _ = data;
        const self: *Stream = @alignCast(@fieldParentPtr("reader", r));
        return self.fillPlaintext();
    }

    fn fillPlaintext(self: *Stream) Reader.Error!usize {
        if (self.eof_reached) return error.EndOfStream;
        const r = &self.reader;
        if (r.buffer.len - r.end == 0) {
            const len = r.end - r.seek;
            if (len > 0 and r.seek > 0) @memmove(r.buffer[0..len], r.buffer[r.seek..r.end]);
            r.seek = 0;
            r.end = len;
        }
        const dest = r.buffer[r.end..];
        if (dest.len == 0) {
            self.read_err = error.TlsProtocolError;
            return error.ReadFailed;
        }

        for (0..io_steps_max) |_| {
            const res = self.engine.read(dest) catch |err| {
                self.read_err = err;
                return error.ReadFailed;
            };
            self.flushPending() catch return error.ReadFailed;
            switch (res) {
                .data => |count| {
                    r.end += count;
                    return 0;
                },
                .eof => {
                    self.eof_reached = true;
                    return error.EndOfStream;
                },
                .want_write => {},
                .want_read => if (try self.pumpInput() == .eof) switch (self.close) {
                    .allow_truncation => {
                        self.eof_reached = true;
                        return error.EndOfStream;
                    },
                    .require_close_notify => {
                        self.read_err = error.TlsConnectionTruncated;
                        return error.ReadFailed;
                    },
                },
            }
        }
        self.read_err = error.TlsProtocolError;
        return error.ReadFailed;
    }

    fn writeAllPlaintext(self: *Stream, bytes: []const u8) Writer.Error!void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            for (0..io_steps_max) |_| {
                const res = self.engine.write(bytes[offset..]) catch |err| {
                    self.write_err = err;
                    return error.WriteFailed;
                };
                try self.flushPending();
                switch (res) {
                    .written => |count| {
                        offset += count;
                        break;
                    },
                    .want_write => {},
                    .want_read => {
                        const fill = self.pumpInput() catch {
                            self.write_err = self.read_err;
                            return error.WriteFailed;
                        };
                        if (fill == .eof) {
                            self.write_err = error.TlsConnectionTruncated;
                            return error.WriteFailed;
                        }
                    },
                }
            } else {
                self.write_err = error.TlsProtocolError;
                return error.WriteFailed;
            }
        }
    }

    fn writerDrain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Stream = @alignCast(@fieldParentPtr("writer", w));
        const buffered = w.buffered();
        if (buffered.len > 0) {
            try self.writeAllPlaintext(buffered);
            w.end = 0;
        }
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len > 0) {
                try self.writeAllPlaintext(slice);
                consumed += slice.len;
            }
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0) {
            for (0..splat) |_| {
                try self.writeAllPlaintext(pattern);
                consumed += pattern.len;
            }
        }
        return consumed;
    }

    fn writerFlush(w: *Writer) Writer.Error!void {
        const self: *Stream = @alignCast(@fieldParentPtr("writer", w));
        const buffered = w.buffered();
        if (buffered.len > 0) {
            try self.writeAllPlaintext(buffered);
            w.end = 0;
        }
        try self.flushPending();
    }
};

const testing = std.testing;

/// In-memory TLS server for tests.
pub const TestServer = struct {
    engine: Engine,
    cert: c.mbedtls_x509_crt,
    key: c.mbedtls_pk_context,

    pub fn init(
        self: *TestServer,
        cert_pem: [:0]const u8,
        key_pem: [:0]const u8,
        rx_buf: []u8,
        tx_buf: []u8,
    ) Error!void {
        try self.engine.initConfig(c.MBEDTLS_SSL_IS_SERVER, rx_buf, tx_buf);
        errdefer self.engine.deinit();
        c.mbedtls_x509_crt_init(&self.cert);
        c.mbedtls_pk_init(&self.key);
        errdefer self.freeIdentity();

        if (c.mbedtls_x509_crt_parse(&self.cert, cert_pem.ptr, cert_pem.len + 1) != 0)
            return error.CertParseFailed;
        if (c.mbedtls_pk_parse_key(&self.key, key_pem.ptr, key_pem.len + 1, null, 0, psaRng, null) != 0)
            return error.CertParseFailed;
        if (c.mbedtls_ssl_conf_own_cert(&self.engine.conf, &self.cert, &self.key) != 0)
            return error.TlsConfigFailed;
        try self.engine.setup();
    }

    pub fn deinit(self: *TestServer) void {
        self.engine.deinit();
        self.freeIdentity();
        self.* = undefined;
    }

    fn freeIdentity(self: *TestServer) void {
        c.mbedtls_x509_crt_free(&self.cert);
        c.mbedtls_pk_free(&self.key);
    }

    /// Runs the handshake over a socket.
    pub fn accept(self: *TestServer, in: *Reader, out: *Writer) !void {
        for (0..io_steps_max) |_| {
            const step = try self.engine.handshake();
            try self.flush(out);
            switch (step) {
                .complete => return,
                .want_read => try self.fill(in),
                .want_write => {},
            }
        }
        return error.TlsHandshakeFailed;
    }

    /// Reads plaintext from a socket into `dest`. Returns 0 on close_notify.
    pub fn readSome(self: *TestServer, in: *Reader, out: *Writer, dest: []u8) !usize {
        for (0..io_steps_max) |_| {
            switch (try self.engine.read(dest)) {
                .data => |count| return count,
                .eof => return 0,
                .want_read => try self.fill(in),
                .want_write => try self.flush(out),
            }
        }
        return error.TlsProtocolError;
    }

    pub fn writeAll(self: *TestServer, out: *Writer, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            switch (try self.engine.write(bytes[offset..])) {
                .written => |count| offset += count,
                .want_write => {},
                .want_read => return error.TlsProtocolError,
            }
            try self.flush(out);
        }
    }

    pub fn closeNotify(self: *TestServer, out: *Writer) !void {
        if (c.mbedtls_ssl_close_notify(&self.engine.ssl) != 0) return error.TlsProtocolError;
        try self.flush(out);
    }

    fn flush(self: *TestServer, out: *Writer) !void {
        const pending = self.engine.pendingWrite();
        if (pending.len == 0) return;
        try out.writeAll(pending);
        try out.flush();
        self.engine.advanceWrite(pending.len);
    }

    fn fill(self: *TestServer, in: *Reader) !void {
        if (in.buffered().len == 0) try in.fillMore();
        in.toss(self.engine.feed(in.buffered()));
    }
};

// A P-521 root signs a P-384 leaf with ecdsa-with-SHA256, as Cloudflare Gateway does.
pub const test_p521_root_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIICCDCCAWmgAwIBAgIUVYlGcT8ffgpm3s0RCMO/HrtcjOEwCgYIKoZIzj0EAwQw
    \\HTEbMBkGA1UEAwwSVGVzdCBQLTUyMSBSb290IENBMCAXDTIwMDEwMTAwMDAwMFoY
    \\DzIxMjAwMTAxMDAwMDAwWjAdMRswGQYDVQQDDBJUZXN0IFAtNTIxIFJvb3QgQ0Ew
    \\gZswEAYHKoZIzj0CAQYFK4EEACMDgYYABAGT2xDY9GW8CzzJoLadJ2FkX9XRAgoD
    \\RYO9KmPgWjJKx3ddfwv5iUYmzA8vzszhbidtji6V2OJUdmURpJfisyl3UgF1MQC5
    \\FDhJSSXAnMR2ms4KZ/pNfWylhegko1auSZeLJSadCdRXVOPFyVn0Ynj5eLdSoATI
    \\fxFa7VZX4kIOyWsxjaNCMEAwHQYDVR0OBBYEFJ1HV9hhfyiKrT74ZrVsq19mfvRw
    \\MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMEA4GM
    \\ADCBiAJCAMFpYgfQr9Av8n+XDyyiAvzCn/2zNTIutHLO43iu57v87EltKESoXrmN
    \\lIE/PFEjJYQbijefxIMvhsLhvo77NzcdAkIBujsXIJcDOR1WFPXuDeMa1+UettpJ
    \\pO2RK2FYIBZSB2E+YBAUcpB8JwX8HB+iRIq429A9XJtguzVsfCVXaojE01A=
    \\-----END CERTIFICATE-----
    \\
;

pub const test_p384_leaf_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIB5TCCAUagAwIBAgIUVQUuKLz4DidVC+w9In8B/c/mJlYwCgYIKoZIzj0EAwIw
    \\HTEbMBkGA1UEAwwSVGVzdCBQLTUyMSBSb290IENBMCAXDTIwMDEwMTAwMDAwMFoY
    \\DzIxMjAwMTAxMDAwMDAwWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwdjAQBgcqhkjO
    \\PQIBBgUrgQQAIgNiAAQY1Od2cC4s0DCRjETLzdevGr02UTvylcDjWNIsFPPjafjy
    \\sGcgQZ+ZkX8Vn7hRMyK/qnanM2UOL+KsYQW+muehtWVSNdDwWnDSPS4z5zolYNTn
    \\I+Oydl9shvYO8dKHb2ejTjBMMAkGA1UdEwQCMAAwDgYDVR0PAQH/BAQDAgeAMBMG
    \\A1UdJQQMMAoGCCsGAQUFBwMBMBoGA1UdEQQTMBGCCWxvY2FsaG9zdIcEfwAAATAK
    \\BggqhkjOPQQDAgOBjAAwgYgCQgCzCnPRiIDOQD3cp7u96+sDQNvFdvqyzOEXeduJ
    \\HWbPeDaLeUxRzYjKeRwpGxXtleWldn8aqIJIo18MWDAOUJ1lPwJCAKiYv6HRAx96
    \\j4Zkh0NOCvzPb40bTyWa5WYeJPIsTE6LsXXE5AsW9VqAPX8DmFRYUteY0J/O0Xi7
    \\EPRm1m7IVEA8
    \\-----END CERTIFICATE-----
    \\
;

pub const test_p384_key_pem: [:0]const u8 =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MIGkAgEBBDBvP+Psi5PsaW/dwrRhmZcUfk6B5/SWNLLapK5XdhZUg9TFwAUQBLGp
    \\sdGrunHTnnmgBwYFK4EEACKhZANiAAQY1Od2cC4s0DCRjETLzdevGr02UTvylcDj
    \\WNIsFPPjafjysGcgQZ+ZkX8Vn7hRMyK/qnanM2UOL+KsYQW+muehtWVSNdDwWnDS
    \\PS4z5zolYNTnI+Oydl9shvYO8dKHb2c=
    \\-----END EC PRIVATE KEY-----
    \\
;

const test_expired_leaf_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIB4zCCAUSgAwIBAgIUVQUuKLz4DidVC+w9In8B/c/mJlcwCgYIKoZIzj0EAwIw
    \\HTEbMBkGA1UEAwwSVGVzdCBQLTUyMSBSb290IENBMB4XDTIwMDEwMTAwMDAwMFoX
    \\DTIwMDEwMjAwMDAwMFowFDESMBAGA1UEAwwJbG9jYWxob3N0MHYwEAYHKoZIzj0C
    \\AQYFK4EEACIDYgAEGNTndnAuLNAwkYxEy83Xrxq9NlE78pXA41jSLBTz42n48rBn
    \\IEGfmZF/FZ+4UTMiv6p2pzNlDi/irGEFvprnobVlUjXQ8Fpw0j0uM+c6JWDU5yPj
    \\snZfbIb2DvHSh29no04wTDAJBgNVHRMEAjAAMA4GA1UdDwEB/wQEAwIHgDATBgNV
    \\HSUEDDAKBggrBgEFBQcDATAaBgNVHREEEzARgglsb2NhbGhvc3SHBH8AAAEwCgYI
    \\KoZIzj0EAwIDgYwAMIGIAkIBorVALwaZeodGyYiOnvRyfgXqDciQHXpH0CyuQvp0
    \\9mr7XqJ/dVSetstuTwWwaMeDUKJR7j/KWuYo7D4qf+RkDd4CQgGKtlwqmYVdNj7r
    \\R33Cz0V2n7cSSyBYgEsv0nqS1MS0bT3oeR3LUikG2GBT24oS/sR+CASrlcugRjsq
    \\MuFpzvKV7A==
    \\-----END CERTIFICATE-----
    \\
;

const test_other_root_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBdDCCARygAwIBAgIUJZbom62yO796Pr9mnH6iD/tBXf8wCgYIKoZIzj0EAwIw
    \\GDEWMBQGA1UEAwwNT3RoZXIgUm9vdCBDQTAgFw0yMDAxMDEwMDAwMDBaGA8yMTIw
    \\MDEwMTAwMDAwMFowGDEWMBQGA1UEAwwNT3RoZXIgUm9vdCBDQTBZMBMGByqGSM49
    \\AgEGCCqGSM49AwEHA0IABC3wG8sGfL4dQi86jl1p69VLUt2tee+D9p5XMOe3gmdY
    \\WBjhu7va/bvQIqXRl9oivw3yYgHXE+Qr3AVQbp5ak26jQjBAMB0GA1UdDgQWBBRR
    \\SkLMDDnjMbUb1FUhjg/E1UXCXTAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQE
    \\AwIBBjAKBggqhkjOPQQDAgNGADBDAiAWQ5m2fct9AInXzhb03YuCjK5mF0c0NURF
    \\rUCtPOJPMAIfQhOlYXq2qkQWid2H3hgAaiUk38njDVt67JgPGMtsWw==
    \\-----END CERTIFICATE-----
    \\
;

const test_p521_leaf_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIICCjCCAWygAwIBAgIUVQUuKLz4DidVC+w9In8B/c/mJlgwCgYIKoZIzj0EAwQw
    \\HTEbMBkGA1UEAwwSVGVzdCBQLTUyMSBSb290IENBMCAXDTIwMDEwMTAwMDAwMFoY
    \\DzIxMjAwMTAxMDAwMDAwWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwgZswEAYHKoZI
    \\zj0CAQYFK4EEACMDgYYABAFe874lCb7uBGT5xYnFyecuiUJECPZVClWro8slA91w
    \\yj9Pk1EDUjQ6PgTsR+gUj2TETcONxk0jgM6U80P4n4McGgAEKWuvDEYKUPg/8glM
    \\8LYPipLe6Ym9kmDQ9DffGVX1dfZX8BX3qgDm2s2J9ZCFO4GODGCBOk9hXmruF7qm
    \\3V0dJ6NOMEwwCQYDVR0TBAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYI
    \\KwYBBQUHAwEwGgYDVR0RBBMwEYIJbG9jYWxob3N0hwR/AAABMAoGCCqGSM49BAME
    \\A4GLADCBhwJBJtJgWXVPInxkxAE5nlNz+IsCNVDl85BLnUZqLrHazAMYUcIEHO1K
    \\ySCJQixAEL3oPM9vemA6aAZ6cUwIOPZLBy8CQgE8RZ6pYOPmE/YSpMZV9x6JhC5x
    \\7eSTPOwpW8k3xVYTxRrCwYzXAZ7Peloj7GEWhGfD/CMGO3PGsBGyrWLt/npJvw==
    \\-----END CERTIFICATE-----
    \\
;

const test_p521_key_pem: [:0]const u8 =
    \\-----BEGIN EC PRIVATE KEY-----
    \\MIHcAgEBBEIBxQLkKrZt1V8NGP3xfVsGTho8YNCKc39LX7zeT+kaN0uIFMSwaH57
    \\rqemWqZe88S79fxuGpeX8B3SwDVGseOcDZGgBwYFK4EEACOhgYkDgYYABAFe874l
    \\Cb7uBGT5xYnFyecuiUJECPZVClWro8slA91wyj9Pk1EDUjQ6PgTsR+gUj2TETcON
    \\xk0jgM6U80P4n4McGgAEKWuvDEYKUPg/8glM8LYPipLe6Ym9kmDQ9DffGVX1dfZX
    \\8BX3qgDm2s2J9ZCFO4GODGCBOk9hXmruF7qm3V0dJw==
    \\-----END EC PRIVATE KEY-----
    \\
;

fn pumpPair(client: *Engine, server: *Engine) void {
    client.advanceWrite(server.feed(client.pendingWrite()));
    server.advanceWrite(client.feed(server.pendingWrite()));
}

fn handshakePair(client: *Engine, server: *Engine) !void {
    var client_done = false;
    var server_done = false;
    for (0..64) |_| {
        if (!client_done) {
            if (try client.handshake() == .complete) client_done = true;
        }
        pumpPair(client, server);
        if (!server_done) {
            if (try server.handshake() == .complete) server_done = true;
        }
        pumpPair(client, server);
        if (client_done and server_done) return;
    }
    return error.TlsHandshakeFailed;
}

test "sans-io engine verifies P-521 root signing P-384 leaf with ecdsa-with-SHA256" {
    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    var c_rx: [bio_buffer_len]u8 = undefined;
    var c_tx: [bio_buffer_len]u8 = undefined;
    var s_rx: [bio_buffer_len]u8 = undefined;
    var s_tx: [bio_buffer_len]u8 = undefined;

    var client: Engine = undefined;
    try client.initClient(&trust, "localhost", &c_rx, &c_tx);
    defer client.deinit();

    var server: TestServer = undefined;
    try server.init(test_p384_leaf_pem, test_p384_key_pem, &s_rx, &s_tx);
    defer server.deinit();

    try handshakePair(&client, &server.engine);

    const request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";
    try testing.expectEqual(WriteResult{ .written = request.len }, try client.write(request));
    pumpPair(&client, &server.engine);

    var got: [128]u8 = undefined;
    try testing.expectEqual(ReadResult{ .data = request.len }, try server.engine.read(&got));
    try testing.expectEqualStrings(request, got[0..request.len]);

    const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    try testing.expectEqual(WriteResult{ .written = reply.len }, try server.engine.write(reply));
    pumpPair(&client, &server.engine);

    try testing.expectEqual(ReadResult{ .data = reply.len }, try client.read(&got));
    try testing.expectEqualStrings(reply, got[0..reply.len]);
}

test "sans-io engine verifies P-521 leaf certificate and CertificateVerify" {
    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    var c_rx: [bio_buffer_len]u8 = undefined;
    var c_tx: [bio_buffer_len]u8 = undefined;
    var s_rx: [bio_buffer_len]u8 = undefined;
    var s_tx: [bio_buffer_len]u8 = undefined;

    var client: Engine = undefined;
    try client.initClient(&trust, "127.0.0.1", &c_rx, &c_tx);
    defer client.deinit();

    var server: TestServer = undefined;
    try server.init(test_p521_leaf_pem, test_p521_key_pem, &s_rx, &s_tx);
    defer server.deinit();

    try handshakePair(&client, &server.engine);
}

test "engine rejects hostname mismatch, untrusted root, and expired leaf" {
    var p521_trust: TrustStore = undefined;
    try p521_trust.initPem(test_p521_root_pem);
    defer p521_trust.deinit(testing.allocator);

    var other_trust: TrustStore = undefined;
    try other_trust.initPem(test_other_root_pem);
    defer other_trust.deinit(testing.allocator);

    const Case = struct {
        trust: *const TrustStore,
        host: []const u8,
        leaf: [:0]const u8,
        expected: Error,
    };
    const cases = [_]Case{
        .{
            .trust = &p521_trust,
            .host = "wrong.example",
            .leaf = test_p384_leaf_pem,
            .expected = error.CertificateHostnameMismatch,
        },
        .{
            .trust = &other_trust,
            .host = "localhost",
            .leaf = test_p384_leaf_pem,
            .expected = error.CertificateUntrusted,
        },
        .{
            .trust = &p521_trust,
            .host = "localhost",
            .leaf = test_expired_leaf_pem,
            .expected = error.CertificateExpired,
        },
    };

    for (cases) |case| {
        var c_rx: [bio_buffer_len]u8 = undefined;
        var c_tx: [bio_buffer_len]u8 = undefined;
        var s_rx: [bio_buffer_len]u8 = undefined;
        var s_tx: [bio_buffer_len]u8 = undefined;

        var client: Engine = undefined;
        try client.initClient(case.trust, case.host, &c_rx, &c_tx);
        defer client.deinit();

        var server: TestServer = undefined;
        try server.init(case.leaf, test_p384_key_pem, &s_rx, &s_tx);
        defer server.deinit();

        try testing.expectError(case.expected, handshakePair(&client, &server.engine));
    }
}

test "TrustStore loads host OS root certificates and extra PEM file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "extra.pem", .data = test_p521_root_pem });
    const extra_path = try tmp.dir.realPathFileAlloc(testing.io, "extra.pem", testing.allocator);
    defer testing.allocator.free(extra_path);

    var trust: TrustStore = undefined;
    try trust.initSystem(testing.allocator, testing.io, extra_path);
    defer trust.deinit(testing.allocator);
    try testing.expect(trust.loaded_count > 1);

    var c_rx: [bio_buffer_len]u8 = undefined;
    var c_tx: [bio_buffer_len]u8 = undefined;
    var s_rx: [bio_buffer_len]u8 = undefined;
    var s_tx: [bio_buffer_len]u8 = undefined;
    var client: Engine = undefined;
    try client.initClient(&trust, "localhost", &c_rx, &c_tx);
    defer client.deinit();
    var server: TestServer = undefined;
    try server.init(test_p384_leaf_pem, test_p384_key_pem, &s_rx, &s_tx);
    defer server.deinit();
    try handshakePair(&client, &server.engine);
}

test "Stream transfers multi-record payload over loopback TCP with P-521 CA" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const payload_len = 40 * 1024;
    const payload = try testing.allocator.alloc(u8, payload_len);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*b, idx| b.* = @truncate(idx *% 31 +% 7);

    const ServerTask = struct {
        fn run(l: *Io.net.Server, io_arg: Io, expected: []const u8) !void {
            var conn = try l.accept(io_arg);
            defer conn.close(io_arg);

            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var s_reader = conn.reader(io_arg, &r_buf);
            var s_writer = conn.writer(io_arg, &w_buf);
            const in = &s_reader.interface;
            const out = &s_writer.interface;

            var rx: [bio_buffer_len]u8 = undefined;
            var tx: [bio_buffer_len]u8 = undefined;
            var server: TestServer = undefined;
            try server.init(test_p384_leaf_pem, test_p384_key_pem, &rx, &tx);
            defer server.deinit();
            try server.accept(in, out);

            var echoed: usize = 0;
            var chunk: [4096]u8 = undefined;
            while (echoed < expected.len) {
                const count = try server.readSome(in, out, &chunk);
                if (count == 0) break;
                try server.writeAll(out, chunk[0..count]);
                echoed += count;
            }
            try server.closeNotify(out);
        }
    };

    var task = try io.concurrent(ServerTask.run, .{ &listener, io, payload });
    defer task.cancel(io) catch {}; // ziglint-ignore: Z026

    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    const connect_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(port) };
    var sock = try connect_addr.connect(io, .{ .mode = .stream });
    defer sock.close(io);

    var sock_r_buf: [4096]u8 = undefined;
    var sock_w_buf: [4096]u8 = undefined;
    var sock_reader = sock.reader(io, &sock_r_buf);
    var sock_writer = sock.writer(io, &sock_w_buf);

    var tls_r_buf: [8192]u8 = undefined;
    var tls_w_buf: [4096]u8 = undefined;
    var stream: Stream = undefined;
    try stream.init(
        &trust,
        "localhost",
        &sock_reader.interface,
        &sock_writer.interface,
        &tls_r_buf,
        &tls_w_buf,
        .require_close_notify,
    );
    defer stream.deinit();

    try stream.writer.writeAll(payload);
    try stream.writer.flush();

    const received = try testing.allocator.alloc(u8, payload_len);
    defer testing.allocator.free(received);
    try stream.reader.readSliceAll(received);
    try testing.expectEqualSlices(u8, payload, received);

    var tail: [1]u8 = undefined;
    try testing.expectError(error.EndOfStream, stream.reader.readSliceAll(&tail));
    try task.await(io);
}

test "tls.Stream distinguishes require_close_notify vs allow_truncation on abrupt TCP EOF" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const ServerTask = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            for (0..2) |_| {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var sw = conn.writer(io_arg, &w_buf);
                var rx: [bio_buffer_len]u8 = undefined;
                var tx: [bio_buffer_len]u8 = undefined;
                var server: TestServer = undefined;
                try server.init(test_p521_leaf_pem, test_p521_key_pem, &rx, &tx);
                defer server.deinit();
                try server.accept(&sr.interface, &sw.interface);
                try server.writeAll(&sw.interface, "hi");
                // Close without close_notify.
            }
            // Third connection: close mid-handshake. Closing with the client's
            // hello unread would reset the connection instead of ending it.
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                try conn.shutdown(io_arg, .send);
                var r_buf: [4096]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                _ = try sr.interface.discardRemaining();
            }
        }
    };

    var task = try io.concurrent(ServerTask.run, .{ &listener, io });
    defer task.cancel(io) catch {}; // ziglint-ignore: Z026

    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    const connect_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(port) };
    for ([_]Stream.Close{ .require_close_notify, .allow_truncation }) |mode| {
        var sock = try connect_addr.connect(io, .{ .mode = .stream });
        defer sock.close(io);
        var sr_buf: [4096]u8 = undefined;
        var sw_buf: [4096]u8 = undefined;
        var sr = sock.reader(io, &sr_buf);
        var sw = sock.writer(io, &sw_buf);
        var tr_buf: [4096]u8 = undefined;
        var tw_buf: [4096]u8 = undefined;
        var stream: Stream = undefined;
        try stream.init(&trust, "localhost", &sr.interface, &sw.interface, &tr_buf, &tw_buf, mode);
        defer stream.deinit();
        var got: [2]u8 = undefined;
        try stream.reader.readSliceAll(&got);
        try testing.expectEqualStrings("hi", &got);
        var extra: [1]u8 = undefined;
        if (mode == .require_close_notify) {
            try testing.expectError(error.ReadFailed, stream.reader.readSliceAll(&extra));
            try testing.expectEqual(error.TlsConnectionTruncated, stream.read_err.?);
        } else {
            try testing.expectError(error.EndOfStream, stream.reader.readSliceAll(&extra));
        }
    }

    {
        var sock = try connect_addr.connect(io, .{ .mode = .stream });
        defer sock.close(io);
        var sr_buf: [4096]u8 = undefined;
        var sw_buf: [4096]u8 = undefined;
        var sr = sock.reader(io, &sr_buf);
        var sw = sock.writer(io, &sw_buf);
        var tr_buf: [4096]u8 = undefined;
        var tw_buf: [4096]u8 = undefined;
        var stream: Stream = undefined;
        try testing.expectError(
            error.TlsConnectionTruncated,
            stream.init(&trust, "localhost", &sr.interface, &sw.interface, &tr_buf, &tw_buf, .require_close_notify),
        );
    }

    try task.await(io);
}

test "TrustStore.initSystem handles invalid SSL_CERT_FILE and Engine.initClient rejects invalid hostnames" {
    var trust: TrustStore = undefined;
    try testing.expectError(
        error.TrustStoreFailed,
        trust.initSystem(testing.allocator, testing.io, "/nonexistent/jig-missing-ca.pem"),
    );

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.pem", .data = "not a pem" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const bad_path = try Io.Dir.path.join(testing.allocator, &.{ root, "bad.pem" });
    defer testing.allocator.free(bad_path);
    try testing.expectError(
        error.CertParseFailed,
        trust.initSystem(testing.allocator, testing.io, bad_path),
    );

    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);
    var rx: [bio_buffer_len]u8 = undefined;
    var tx: [bio_buffer_len]u8 = undefined;
    var engine: Engine = undefined;
    try testing.expectError(error.InvalidHostName, engine.initClient(&trust, "", &rx, &tx));
    try testing.expectError(error.InvalidHostName, engine.initClient(&trust, "a\x00b", &rx, &tx));
    const too_long: [host_name_len_max + 1]u8 = @splat('a');
    try testing.expectError(error.InvalidHostName, engine.initClient(&trust, &too_long, &rx, &tx));
}
