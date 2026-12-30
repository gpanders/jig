//! TLS 1.2/1.3 client backed by mbedTLS 3.6.x, exposing a blocking
//! `std.Io.Reader`/`std.Io.Writer` adapter (`Stream`).
//!
//! Workaround for Zig 0.17 stdlib gaps. Remove this module and mbedTLS once
//! Zig's stdlib adds:
//! 1. P-521 (`secp521r1`) in `std.crypto.ecc`, `std.crypto.sign.ecdsa`, and
//!    `std.crypto.Certificate` (ziglang/zig#36185), including SHA-256 digests
//!    with a P-521 key.
//! 2. `ecdsa_secp521r1_sha512` (`0x0603`) in `std.crypto.tls.Client`.

const std = @import("std");

const c = @import("mbedtls_c");

const Locked = @import("../base/locked.zig").Locked;
const logging = @import("../base/log.zig");
const workaround = @import("../base/workaround.zig");
const helpers = @import("../testing.zig");

comptime {
    workaround.removeWhen(@hasDecl(std.crypto.ecc, "P521"), "std.crypto has no P-521 (ziglang/zig#36185)");
}

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

const log = logging.Scoped(.tls);

const host_name_len_max: usize = 255;

/// Upper bound on non-application TLS records skipped during one read.
const io_steps_max: u32 = 1024;
const duplex_rx_capacity: usize = 32 * 1024;
const duplex_tx_bytes_max: usize = 256 * 1024;
const duplex_read_steps_max: u32 = 32 * 1024;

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

// psa_crypto_init is thread-safe and returns at once after the first call.
fn ensurePsaInit() Error!void {
    if (c.psa_crypto_init() != c.PSA_SUCCESS) return error.PsaInitFailed;
}

fn psaRng(_: ?*anyopaque, out: [*c]u8, len: usize) callconv(.c) c_int {
    if (len == 0) return 0;
    if (c.psa_generate_random(out, len) == c.PSA_SUCCESS) return 0;
    return c.MBEDTLS_ERR_ENTROPY_SOURCE_FAILED;
}

/// The trusted root certificates, which load on first use. HTTP clients can
/// share it, and it must outlive them.
pub const Roots = struct {
    /// A PEM file with more roots, typically from `SSL_CERT_FILE`.
    ssl_cert_file: ?[]const u8 = null,
    store: Locked(?*TrustStore) = .init(null),

    /// Every call and `deinit` must use the same allocator.
    pub fn get(self: *Roots, gpa: Allocator, io: Io) (Error || Io.Cancelable)!*const TrustStore {
        const guard = try self.store.lockCancelable(io);
        defer guard.unlock(io);
        if (guard.value.*) |store| return store;

        const store = try gpa.create(TrustStore);
        errdefer gpa.destroy(store);
        try store.initSystem(gpa, io, self.ssl_cert_file);
        guard.value.* = store;
        return store;
    }

    pub fn deinit(self: *Roots, gpa: Allocator) void {
        if (self.store.inner) |store| {
            store.deinit(gpa);
            gpa.destroy(store);
        }
        self.* = undefined;
    }
};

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

        var skipped: u32 = 0;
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
            } else {
                skipped += 1;
            }
        }
        if (skipped > 0) log.warn("{d} system root certificates cannot be read", .{skipped});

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

const IoBio = struct {
    input: *Reader = undefined,
    output: *Writer = undefined,
    /// Reports that input is wanted instead of reading `input` when nothing is buffered.
    buffered_only: bool = false,
    eof: bool = false,
    read_failed: bool = false,
    write_failed: bool = false,

    fn send(ctx: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) c_int {
        const self: *IoBio = @ptrCast(@alignCast(ctx.?));
        self.output.writeAll(data[0..len]) catch {
            self.write_failed = true;
            return c.MBEDTLS_ERR_SSL_INTERNAL_ERROR;
        };
        self.output.flush() catch {
            self.write_failed = true;
            return c.MBEDTLS_ERR_SSL_INTERNAL_ERROR;
        };
        return @intCast(len);
    }

    fn recv(ctx: ?*anyopaque, out: [*c]u8, len: usize) callconv(.c) c_int {
        const self: *IoBio = @ptrCast(@alignCast(ctx.?));
        if (self.input.buffered().len == 0) {
            if (self.buffered_only) return c.MBEDTLS_ERR_SSL_WANT_READ;
            self.input.fillMore() catch |err| switch (err) {
                error.EndOfStream => {
                    self.eof = true;
                    return 0;
                },
                error.ReadFailed => {
                    self.read_failed = true;
                    return c.MBEDTLS_ERR_SSL_INTERNAL_ERROR;
                },
            };
        }
        const avail = self.input.buffered();
        const count = @min(avail.len, len);
        @memcpy(out[0..count], avail[0..count]);
        self.input.toss(count);
        return @intCast(count);
    }
};

fn initSslConfig(ssl: *c.mbedtls_ssl_context, conf: *c.mbedtls_ssl_config, endpoint: c_int) Error!void {
    try ensurePsaInit();
    c.mbedtls_ssl_init(ssl);
    c.mbedtls_ssl_config_init(conf);
    errdefer {
        c.mbedtls_ssl_free(ssl);
        c.mbedtls_ssl_config_free(conf);
    }

    const def_rc = c.mbedtls_ssl_config_defaults(
        conf,
        endpoint,
        c.MBEDTLS_SSL_TRANSPORT_STREAM,
        c.MBEDTLS_SSL_PRESET_DEFAULT,
    );
    if (def_rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
    if (def_rc != 0) return error.TlsConfigFailed;
    c.mbedtls_ssl_conf_rng(conf, psaRng, null);
}

fn setupSsl(ssl: *c.mbedtls_ssl_context, conf: *const c.mbedtls_ssl_config, bio: *IoBio) Error!void {
    const rc = c.mbedtls_ssl_setup(ssl, conf);
    if (rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
    if (rc != 0) return error.TlsConfigFailed;
    c.mbedtls_ssl_set_bio(ssl, bio, IoBio.send, IoBio.recv, null);
}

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

/// Blocking TLS 1.2/1.3 `std.Io.Reader` and `std.Io.Writer` stream.
/// Must stay pinned in memory after `init`.
pub const Stream = struct {
    ssl: c.mbedtls_ssl_context,
    conf: c.mbedtls_ssl_config,
    bio: IoBio,
    reader: Reader,
    writer: Writer,
    read_err: ?Error = null,
    write_err: ?Error = null,
    eof_reached: bool = false,

    pub const InitError = Error || Reader.Error || Writer.Error;

    pub fn init(
        self: *Stream,
        trust: *const TrustStore,
        host: []const u8,
        input: *Reader,
        output: *Writer,
        read_buffer: []u8,
        write_buffer: []u8,
    ) InitError!void {
        assert(read_buffer.len > 0);
        if (host.len == 0 or host.len > host_name_len_max) return error.InvalidHostName;
        if (std.mem.findScalar(u8, host, 0) != null) return error.InvalidHostName;

        self.bio = .{ .input = input, .output = output };
        self.read_err = null;
        self.write_err = null;
        self.eof_reached = false;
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

        try initSslConfig(&self.ssl, &self.conf, c.MBEDTLS_SSL_IS_CLIENT);
        errdefer self.deinit();

        c.mbedtls_ssl_conf_authmode(&self.conf, c.MBEDTLS_SSL_VERIFY_REQUIRED);
        // The C API takes a mutable chain but does not change it during verification.
        c.mbedtls_ssl_conf_ca_chain(&self.conf, @constCast(&trust.chain), null);
        try setupSsl(&self.ssl, &self.conf, &self.bio);

        var host_z: [host_name_len_max + 1]u8 = undefined;
        @memcpy(host_z[0..host.len], host);
        host_z[host.len] = 0;
        const host_rc = c.mbedtls_ssl_set_hostname(&self.ssl, &host_z);
        if (host_rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
        if (host_rc != 0) return error.TlsConfigFailed;

        const rc = c.mbedtls_ssl_handshake(&self.ssl);
        if (rc == 0) return;
        if (self.bio.read_failed) return error.ReadFailed;
        if (self.bio.write_failed) return error.WriteFailed;
        if (self.bio.eof or rc == c.MBEDTLS_ERR_SSL_CONN_EOF) return error.TlsConnectionTruncated;
        return mapSslError(&self.ssl, rc, error.TlsHandshakeFailed);
    }

    pub fn deinit(self: *Stream) void {
        c.mbedtls_ssl_free(&self.ssl);
        c.mbedtls_ssl_config_free(&self.conf);
        self.* = undefined;
    }

    /// True when EOF was observed or unread plaintext is buffered in the stream.
    pub fn hasBufferedInput(self: *const Stream) bool {
        return self.eof_reached or self.reader.bufferedLen() > 0 or c.mbedtls_ssl_get_bytes_avail(&self.ssl) > 0;
    }

    fn readerStream(r: *Reader, w: *Writer, limit: Io.Limit) Reader.StreamError!usize {
        _ = w;
        if (limit == .nothing) return 0;
        const self: *Stream = @alignCast(@fieldParentPtr("reader", r));
        assert(try self.fillPlaintext());
        return 0;
    }

    fn readerReadVec(r: *Reader, data: [][]u8) Reader.Error!usize {
        _ = data;
        const self: *Stream = @alignCast(@fieldParentPtr("reader", r));
        assert(try self.fillPlaintext());
        return 0;
    }

    /// Decrypts input that the transport has already buffered into `reader`.
    /// Returns false, without waiting, when more input is needed.
    pub fn fillBuffered(self: *Stream) Reader.Error!bool {
        assert(!self.bio.buffered_only);
        self.bio.buffered_only = true;
        defer self.bio.buffered_only = false;
        return self.fillPlaintext();
    }

    /// Returns false only when `bio` holds too little buffered input to decrypt.
    fn fillPlaintext(self: *Stream) Reader.Error!bool {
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
            const rc = c.mbedtls_ssl_read(&self.ssl, dest.ptr, dest.len);
            if (rc > 0) {
                r.end += @intCast(rc);
                return true;
            }
            if (rc == c.MBEDTLS_ERR_SSL_WANT_READ and self.bio.buffered_only) return false;
            if (rc == c.MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) continue;
            if (rc == c.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) {
                self.eof_reached = true;
                return error.EndOfStream;
            }
            if (self.bio.read_failed or self.bio.write_failed) return error.ReadFailed;
            if (rc == 0 or rc == c.MBEDTLS_ERR_SSL_CONN_EOF or self.bio.eof) {
                self.read_err = error.TlsConnectionTruncated;
                return error.ReadFailed;
            }
            self.read_err = mapSslError(&self.ssl, rc, error.TlsProtocolError);
            return error.ReadFailed;
        }
        self.read_err = error.TlsProtocolError;
        return error.ReadFailed;
    }

    fn writeAllPlaintext(self: *Stream, bytes: []const u8) Writer.Error!void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const rc = c.mbedtls_ssl_write(&self.ssl, bytes[offset..].ptr, bytes[offset..].len);
            if (rc > 0) {
                offset += @intCast(rc);
                continue;
            }
            if (self.bio.write_failed or self.bio.read_failed) return error.WriteFailed;
            if (self.bio.eof or rc == c.MBEDTLS_ERR_SSL_CONN_EOF) {
                self.write_err = error.TlsConnectionTruncated;
                return error.WriteFailed;
            }
            self.write_err = mapSslError(&self.ssl, rc, error.TlsProtocolError);
            return error.WriteFailed;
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
    }
};

const MemBio = struct {
    gpa: Allocator,
    rx_buf: [duplex_rx_capacity]u8 = undefined,
    rx_head: usize = 0,
    rx_tail: usize = 0,
    tx: std.ArrayList(u8) = .empty,
    tx_oom: bool = false,

    fn deinit(self: *MemBio) void {
        self.tx.deinit(self.gpa);
        self.* = undefined;
    }

    fn rxLen(self: *const MemBio) usize {
        return self.rx_tail - self.rx_head;
    }

    fn rxFree(self: *const MemBio) usize {
        return self.rx_buf.len - self.rx_tail;
    }

    fn compactRx(self: *MemBio) void {
        const len = self.rxLen();
        if (len == 0) {
            self.rx_head = 0;
            self.rx_tail = 0;
        } else if (self.rx_head > 0) {
            @memmove(self.rx_buf[0..len], self.rx_buf[self.rx_head..self.rx_tail]);
            self.rx_head = 0;
            self.rx_tail = len;
        }
    }

    fn pushRx(self: *MemBio, bytes: []const u8) usize {
        if (self.rxFree() == 0) self.compactRx();
        const count = @min(bytes.len, self.rxFree());
        if (count > 0) {
            @memcpy(self.rx_buf[self.rx_tail .. self.rx_tail + count], bytes[0..count]);
            self.rx_tail += count;
        }
        return count;
    }

    fn send(ctx: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) c_int {
        const raw = ctx orelse return c.MBEDTLS_ERR_SSL_INTERNAL_ERROR;
        const self: *MemBio = @ptrCast(@alignCast(raw));
        if (len == 0) return 0;
        if (len > duplex_tx_bytes_max - self.tx.items.len) {
            if (self.tx.items.len > 0) return c.MBEDTLS_ERR_SSL_WANT_WRITE;
            return c.MBEDTLS_ERR_SSL_INTERNAL_ERROR;
        }
        self.tx.appendSlice(self.gpa, data[0..len]) catch {
            self.tx_oom = true;
            return c.MBEDTLS_ERR_SSL_ALLOC_FAILED;
        };
        return @intCast(len);
    }

    fn recv(ctx: ?*anyopaque, out: [*c]u8, len: usize) callconv(.c) c_int {
        const raw = ctx orelse return c.MBEDTLS_ERR_SSL_INTERNAL_ERROR;
        const self: *MemBio = @ptrCast(@alignCast(raw));
        const avail = self.rxLen();
        if (avail == 0) return c.MBEDTLS_ERR_SSL_WANT_READ;
        const count = @min(avail, len);
        @memcpy(out[0..count], self.rx_buf[self.rx_head .. self.rx_head + count]);
        self.rx_head += count;
        if (self.rx_head == self.rx_tail) {
            self.rx_head = 0;
            self.rx_tail = 0;
        }
        return @intCast(count);
    }
};

/// X.509 certificate chain and private key for a TLS server.
/// Must stay pinned in memory while any `Duplex` server uses it.
pub const ServerIdentity = struct {
    cert: c.mbedtls_x509_crt,
    key: c.mbedtls_pk_context,

    pub fn init(self: *ServerIdentity, cert_pem: [:0]const u8, key_pem: [:0]const u8) Error!void {
        try ensurePsaInit();
        c.mbedtls_x509_crt_init(&self.cert);
        c.mbedtls_pk_init(&self.key);
        errdefer self.deinit();

        if (c.mbedtls_x509_crt_parse(&self.cert, cert_pem.ptr, cert_pem.len + 1) != 0) {
            return error.CertParseFailed;
        }
        if (c.mbedtls_pk_parse_key(&self.key, key_pem.ptr, key_pem.len + 1, null, 0, psaRng, null) != 0) {
            return error.CertParseFailed;
        }
    }

    pub fn deinit(self: *ServerIdentity) void {
        c.mbedtls_x509_crt_free(&self.cert);
        c.mbedtls_pk_free(&self.key);
        self.* = undefined;
    }
};

/// Full-duplex TLS 1.2/1.3 transport backed by in-memory ciphertext BIOs.
/// Supports one concurrent reader and any number of concurrent writers over
/// `std.Io`. Must stay pinned in memory after `init` or `initServer`.
pub const Duplex = struct {
    gpa: Allocator,
    io: Io,
    input: *Reader,
    tx_sock_lock: Locked(TxSink),
    ssl_lock: Locked(State),

    const TxSink = struct {
        output: *Writer,
        drain: std.ArrayList(u8) = .empty,
    };

    const State = struct {
        ssl: c.mbedtls_ssl_context,
        conf: c.mbedtls_ssl_config,
        bio: MemBio,
        eof_reached: bool = false,
    };

    pub const InitError = Error || Reader.Error || Writer.Error;
    pub const ReadError = Error || Reader.Error || Writer.Error || Io.Cancelable;
    pub const WriteError = Error || Writer.Error || Io.Cancelable;

    pub fn init(
        self: *Duplex,
        gpa: Allocator,
        io: Io,
        trust: *const TrustStore,
        host: []const u8,
        input: *Reader,
        output: *Writer,
    ) InitError!void {
        if (host.len == 0 or host.len > host_name_len_max) return error.InvalidHostName;
        if (std.mem.findScalar(u8, host, 0) != null) return error.InvalidHostName;

        self.initCommon(gpa, io, input, output);
        const state = &self.ssl_lock.inner;
        try initSslConfig(&state.ssl, &state.conf, c.MBEDTLS_SSL_IS_CLIENT);
        errdefer self.deinit();

        c.mbedtls_ssl_conf_authmode(&state.conf, c.MBEDTLS_SSL_VERIFY_REQUIRED);
        c.mbedtls_ssl_conf_ca_chain(&state.conf, @constCast(&trust.chain), null);
        try setupMemSsl(state);

        var host_z: [host_name_len_max + 1]u8 = undefined;
        @memcpy(host_z[0..host.len], host);
        host_z[host.len] = 0;
        const host_rc = c.mbedtls_ssl_set_hostname(&state.ssl, &host_z);
        if (host_rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
        if (host_rc != 0) return error.TlsConfigFailed;

        try self.runHandshake();
    }

    pub fn initServer(
        self: *Duplex,
        gpa: Allocator,
        io: Io,
        identity: *const ServerIdentity,
        input: *Reader,
        output: *Writer,
    ) InitError!void {
        self.initCommon(gpa, io, input, output);
        const state = &self.ssl_lock.inner;
        try initSslConfig(&state.ssl, &state.conf, c.MBEDTLS_SSL_IS_SERVER);
        errdefer self.deinit();

        const cert_rc = c.mbedtls_ssl_conf_own_cert(
            &state.conf,
            @constCast(&identity.cert),
            @constCast(&identity.key),
        );
        if (cert_rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
        if (cert_rc != 0) return error.TlsConfigFailed;
        try setupMemSsl(state);

        try self.runHandshake();
    }

    pub fn deinit(self: *Duplex) void {
        const state = &self.ssl_lock.inner;
        c.mbedtls_ssl_free(&state.ssl);
        c.mbedtls_ssl_config_free(&state.conf);
        state.bio.deinit();
        self.tx_sock_lock.inner.drain.deinit(self.gpa);
        self.* = undefined;
    }

    /// Reads up to `dest.len` decrypted bytes. Returns 0 on peer `close_notify`.
    pub fn read(self: *Duplex, dest: []u8) ReadError!usize {
        if (dest.len == 0) return 0;
        for (0..duplex_read_steps_max) |_| {
            const step = try self.readStep(dest);
            switch (step) {
                .bytes => |b| {
                    if (b.has_tx) try self.flushPendingTx();
                    return b.count;
                },
                .eof => |has_tx| {
                    if (has_tx) {
                        // ziglint-ignore: Z026 -- best-effort flush on peer close_notify
                        self.flushPendingTx() catch {};
                    }
                    return 0;
                },
                .again => |has_tx| {
                    if (has_tx) try self.flushPendingTx();
                },
                .want_read => |has_tx| {
                    if (has_tx) try self.flushPendingTx();
                    try self.refillRx();
                },
                .want_write => try self.flushPendingTx(),
                .err => |info| {
                    if (info.has_tx) {
                        // ziglint-ignore: Z026 -- best-effort alert flush before returning TLS error
                        self.flushPendingTx() catch {};
                    }
                    return info.err;
                },
            }
        }
        return error.TlsProtocolError;
    }

    /// Encrypts and writes all of `bytes` to the underlying writer in record order.
    pub fn writeAll(self: *Duplex, bytes: []const u8) WriteError!void {
        if (bytes.len == 0) return;
        const tx_guard = try self.tx_sock_lock.lockCancelable(self.io);
        defer tx_guard.unlock(self.io);

        var offset: usize = 0;
        var idle_steps: u32 = 0;
        while (offset < bytes.len) {
            if (idle_steps >= io_steps_max) return error.TlsProtocolError;
            const res = try self.writeStep(tx_guard.value, bytes[offset..]);
            if (tx_guard.value.drain.items.len > 0) {
                if (res.err != null) {
                    // ziglint-ignore: Z026 -- best-effort alert flush before returning TLS error
                    writeDrainToSink(tx_guard.value) catch {};
                } else {
                    try writeDrainToSink(tx_guard.value);
                }
            }
            if (res.err) |err| return err;
            if (res.written > 0) {
                offset += res.written;
                idle_steps = 0;
            } else {
                idle_steps += 1;
            }
        }
    }

    /// Sends a TLS `close_notify` alert to the peer.
    pub fn closeNotify(self: *Duplex) WriteError!void {
        const tx_guard = try self.tx_sock_lock.lockCancelable(self.io);
        defer tx_guard.unlock(self.io);

        for (0..io_steps_max) |_| {
            const step = blk: {
                const ssl_guard = try self.ssl_lock.lockCancelable(self.io);
                defer ssl_guard.unlock(self.io);
                const state = ssl_guard.value;
                state.bio.tx_oom = false;
                const r = c.mbedtls_ssl_close_notify(&state.ssl);
                std.mem.swap(std.ArrayList(u8), &state.bio.tx, &tx_guard.value.drain);
                break :blk .{ .rc = r, .oom = state.bio.tx_oom };
            };
            if (tx_guard.value.drain.items.len > 0) {
                try writeDrainToSink(tx_guard.value);
            }
            if (step.rc == 0) return;
            if (step.oom) return error.OutOfMemory;
            if (step.rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) continue;
            return error.TlsProtocolError;
        }
        return error.TlsProtocolError;
    }

    fn initCommon(self: *Duplex, gpa: Allocator, io: Io, input: *Reader, output: *Writer) void {
        self.gpa = gpa;
        self.io = io;
        self.input = input;
        self.tx_sock_lock = .init(.{ .output = output });
        self.ssl_lock = .init(.{
            .ssl = undefined,
            .conf = undefined,
            .bio = .{ .gpa = gpa },
        });
    }

    fn setupMemSsl(state: *State) Error!void {
        const rc = c.mbedtls_ssl_setup(&state.ssl, &state.conf);
        if (rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED) return error.OutOfMemory;
        if (rc != 0) return error.TlsConfigFailed;
        c.mbedtls_ssl_set_bio(&state.ssl, &state.bio, MemBio.send, MemBio.recv, null);
    }

    fn runHandshake(self: *Duplex) InitError!void {
        const state = &self.ssl_lock.inner;
        const sink = &self.tx_sock_lock.inner;
        for (0..duplex_read_steps_max) |_| {
            const rc = c.mbedtls_ssl_handshake(&state.ssl);
            if (state.bio.tx.items.len > 0) {
                std.mem.swap(std.ArrayList(u8), &state.bio.tx, &sink.drain);
                if (rc != 0 and rc != c.MBEDTLS_ERR_SSL_WANT_READ and rc != c.MBEDTLS_ERR_SSL_WANT_WRITE) {
                    // ziglint-ignore: Z026 -- best-effort alert flush before returning handshake error
                    writeDrainToSink(sink) catch {};
                } else {
                    try writeDrainToSink(sink);
                }
            }
            if (rc == 0) return;
            if (rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) continue;
            if (rc == c.MBEDTLS_ERR_SSL_WANT_READ) {
                try self.refillRxUnlocked(state);
                continue;
            }
            if (state.bio.tx_oom) return error.OutOfMemory;
            if (rc == c.MBEDTLS_ERR_SSL_CONN_EOF) return error.TlsConnectionTruncated;
            return mapSslError(&state.ssl, rc, error.TlsHandshakeFailed);
        }
        return error.TlsHandshakeFailed;
    }

    const ReadStep = union(enum) {
        bytes: struct { count: usize, has_tx: bool },
        eof: bool,
        again: bool,
        want_read: bool,
        want_write,
        err: struct { err: Error, has_tx: bool },
    };

    fn readStep(self: *Duplex, dest: []u8) Io.Cancelable!ReadStep {
        const ssl_guard = try self.ssl_lock.lockCancelable(self.io);
        defer ssl_guard.unlock(self.io);
        const state = ssl_guard.value;
        if (state.eof_reached) return .{ .eof = state.bio.tx.items.len > 0 };

        const rc = c.mbedtls_ssl_read(&state.ssl, dest.ptr, dest.len);
        const has_tx = state.bio.tx.items.len > 0;
        if (rc > 0) return .{ .bytes = .{ .count = @intCast(rc), .has_tx = has_tx } };
        if (rc == c.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) {
            state.eof_reached = true;
            return .{ .eof = has_tx };
        }
        if (rc == c.MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) return .{ .again = has_tx };
        if (rc == c.MBEDTLS_ERR_SSL_WANT_READ) return .{ .want_read = has_tx };
        if (rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) return .want_write;
        const mapped: Error = if (state.bio.tx_oom)
            error.OutOfMemory
        else if (rc == 0 or rc == c.MBEDTLS_ERR_SSL_CONN_EOF)
            error.TlsConnectionTruncated
        else
            mapSslError(&state.ssl, rc, error.TlsProtocolError);
        return .{ .err = .{ .err = mapped, .has_tx = has_tx } };
    }

    const WriteStepResult = struct {
        written: usize = 0,
        err: ?Error = null,
    };

    fn writeStep(self: *Duplex, sink: *TxSink, chunk: []const u8) Io.Cancelable!WriteStepResult {
        const ssl_guard = try self.ssl_lock.lockCancelable(self.io);
        defer ssl_guard.unlock(self.io);
        const state = ssl_guard.value;
        const rc = c.mbedtls_ssl_write(&state.ssl, chunk.ptr, chunk.len);
        std.mem.swap(std.ArrayList(u8), &state.bio.tx, &sink.drain);
        if (rc > 0) return .{ .written = @intCast(rc) };
        if (rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) return .{};
        const mapped: Error = if (state.bio.tx_oom)
            error.OutOfMemory
        else if (rc == c.MBEDTLS_ERR_SSL_CONN_EOF)
            error.TlsConnectionTruncated
        else
            mapSslError(&state.ssl, rc, error.TlsProtocolError);
        return .{ .err = mapped };
    }

    fn flushPendingTx(self: *Duplex) (Writer.Error || Io.Cancelable)!void {
        const tx_guard = try self.tx_sock_lock.lockCancelable(self.io);
        defer tx_guard.unlock(self.io);
        {
            const ssl_guard = try self.ssl_lock.lockCancelable(self.io);
            defer ssl_guard.unlock(self.io);
            std.mem.swap(std.ArrayList(u8), &ssl_guard.value.bio.tx, &tx_guard.value.drain);
        }
        if (tx_guard.value.drain.items.len > 0) {
            try writeDrainToSink(tx_guard.value);
        }
    }

    fn writeDrainToSink(sink: *TxSink) Writer.Error!void {
        defer sink.drain.clearRetainingCapacity();
        try sink.output.writeAll(sink.drain.items);
        try sink.output.flush();
    }

    fn refillRx(self: *Duplex) (Error || Reader.Error || Io.Cancelable)!void {
        if (self.input.buffered().len == 0) {
            self.input.fillMore() catch |err| return switch (err) {
                error.EndOfStream => error.TlsConnectionTruncated,
                error.ReadFailed => error.ReadFailed,
            };
        }
        const avail = self.input.buffered();
        const pushed = blk: {
            const ssl_guard = try self.ssl_lock.lockCancelable(self.io);
            defer ssl_guard.unlock(self.io);
            break :blk ssl_guard.value.bio.pushRx(avail);
        };
        if (pushed == 0) return error.TlsProtocolError;
        self.input.toss(pushed);
    }

    fn refillRxUnlocked(self: *Duplex, state: *State) (Error || Reader.Error)!void {
        if (self.input.buffered().len == 0) {
            self.input.fillMore() catch |err| return switch (err) {
                error.EndOfStream => error.TlsConnectionTruncated,
                error.ReadFailed => error.ReadFailed,
            };
        }
        const avail = self.input.buffered();
        const pushed = state.bio.pushRx(avail);
        if (pushed == 0) return error.TlsProtocolError;
        self.input.toss(pushed);
    }
};

const testing = std.testing;

/// Blocking TLS server for tests. Must stay pinned after `init`.
pub const TestServer = struct {
    ssl: c.mbedtls_ssl_context,
    conf: c.mbedtls_ssl_config,
    bio: IoBio,
    cert: c.mbedtls_x509_crt,
    key: c.mbedtls_pk_context,

    pub fn init(self: *TestServer, cert_pem: [:0]const u8, key_pem: [:0]const u8) Error!void {
        self.bio = .{};
        try initSslConfig(&self.ssl, &self.conf, c.MBEDTLS_SSL_IS_SERVER);
        errdefer {
            c.mbedtls_ssl_free(&self.ssl);
            c.mbedtls_ssl_config_free(&self.conf);
        }
        c.mbedtls_x509_crt_init(&self.cert);
        c.mbedtls_pk_init(&self.key);
        errdefer self.freeIdentity();

        if (c.mbedtls_x509_crt_parse(&self.cert, cert_pem.ptr, cert_pem.len + 1) != 0)
            return error.CertParseFailed;
        if (c.mbedtls_pk_parse_key(&self.key, key_pem.ptr, key_pem.len + 1, null, 0, psaRng, null) != 0)
            return error.CertParseFailed;
        if (c.mbedtls_ssl_conf_own_cert(&self.conf, &self.cert, &self.key) != 0)
            return error.TlsConfigFailed;
        try setupSsl(&self.ssl, &self.conf, &self.bio);
    }

    pub fn deinit(self: *TestServer) void {
        c.mbedtls_ssl_free(&self.ssl);
        c.mbedtls_ssl_config_free(&self.conf);
        self.freeIdentity();
        self.* = undefined;
    }

    fn freeIdentity(self: *TestServer) void {
        c.mbedtls_x509_crt_free(&self.cert);
        c.mbedtls_pk_free(&self.key);
    }

    /// Runs the handshake over a socket.
    pub fn accept(self: *TestServer, in: *Reader, out: *Writer) !void {
        self.bio = .{ .input = in, .output = out };
        const rc = c.mbedtls_ssl_handshake(&self.ssl);
        if (rc != 0) return mapSslError(&self.ssl, rc, error.TlsHandshakeFailed);
    }

    /// Reads plaintext from a socket into `dest`. Returns 0 on close_notify or EOF.
    pub fn readSome(self: *TestServer, in: *Reader, out: *Writer, dest: []u8) !usize {
        self.bio = .{ .input = in, .output = out };
        for (0..io_steps_max) |_| {
            const rc = c.mbedtls_ssl_read(&self.ssl, dest.ptr, dest.len);
            if (rc > 0) return @intCast(rc);
            if (rc == 0 or rc == c.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY or rc == c.MBEDTLS_ERR_SSL_CONN_EOF) return 0;
            if (rc == c.MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) continue;
            return mapSslError(&self.ssl, rc, error.TlsProtocolError);
        }
        return error.TlsProtocolError;
    }

    pub fn writeAll(self: *TestServer, out: *Writer, bytes: []const u8) !void {
        self.bio.output = out;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const rc = c.mbedtls_ssl_write(&self.ssl, bytes[offset..].ptr, bytes[offset..].len);
            if (rc <= 0) return mapSslError(&self.ssl, rc, error.TlsProtocolError);
            offset += @intCast(rc);
        }
    }

    pub fn closeNotify(self: *TestServer, out: *Writer) !void {
        self.bio.output = out;
        if (c.mbedtls_ssl_close_notify(&self.ssl) != 0) return error.TlsProtocolError;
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

const test_sha1_root_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBfjCCASWgAwIBAgIUDyyqfEbDMR56TL6cyNMOEWA08A8wCQYHKoZIzj0EATAd
    \\MRswGQYDVQQDDBJUZXN0IFNIQS0xIFJvb3QgQ0EwIBcNMjYxMjI5MTQzMTE2WhgP
    \\MjEwMDEyMDExNDMxMTZaMB0xGzAZBgNVBAMMElRlc3QgU0hBLTEgUm9vdCBDQTBZ
    \\MBMGByqGSM49AgEGCCqGSM49AwEHA0IABFFQZ3WIutNtdRf9XuB9LOdJ8l2Fsej4
    \\owO+0DjGPaCzpo2zxN2ro0Y/o08652c080ThylB7NHZ0LMs3sACwNeajQjBAMA8G
    \\A1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgIEMB0GA1UdDgQWBBR7GdffEiST
    \\v8FdRKtOEU3gpwCjtDAJBgcqhkjOPQQBA0gAMEUCIFmA3ovEwp2jHX1xtj2i/7oD
    \\H8aQCUAkAW+Hi/VVLolKAiEA+N7/0P/IY0MDVq+R8W1v6corn9vbUJ00SWvg2pbc
    \\hKM=
    \\-----END CERTIFICATE-----
    \\
;

const test_sha1_leaf_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBYTCCAQegAwIBAgIBBzAJBgcqhkjOPQQBMB0xGzAZBgNVBAMMElRlc3QgU0hB
    \\LTEgUm9vdCBDQTAgFw0yNjEyMjkxNDMxMTZaGA8yMTAwMTIwMTE0MzExNlowFDES
    \\MBAGA1UEAwwJbG9jYWxob3N0MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEGNTndnAu
    \\LNAwkYxEy83Xrxq9NlE78pXA41jSLBTz42n48rBnIEGfmZF/FZ+4UTMiv6p2pzNl
    \\Di/irGEFvprnobVlUjXQ8Fpw0j0uM+c6JWDU5yPjsnZfbIb2DvHSh29noyMwITAJ
    \\BgNVHRMEAjAAMBQGA1UdEQQNMAuCCWxvY2FsaG9zdDAJBgcqhkjOPQQBA0kAMEYC
    \\IQCGTB4HkUzKfukv2nkuwL90JJfH6oMAhJhDliLJO7nBdwIhAOfmRlYP+NdRQyQx
    \\XMPo71TJtDazmVuaHbzsWmPioNRW
    \\-----END CERTIFICATE-----
    \\
;

const test_sha256_leaf_pem: [:0]const u8 =
    \\-----BEGIN CERTIFICATE-----
    \\MIIBYjCCAQigAwIBAgIBBzAKBggqhkjOPQQDAjAdMRswGQYDVQQDDBJUZXN0IFNI
    \\QS0xIFJvb3QgQ0EwIBcNMjYxMjI5MTQzMTE2WhgPMjEwMDEyMDExNDMxMTZaMBQx
    \\EjAQBgNVBAMMCWxvY2FsaG9zdDB2MBAGByqGSM49AgEGBSuBBAAiA2IABBjU53Zw
    \\LizQMJGMRMvN168avTZRO/KVwONY0iwU8+Np+PKwZyBBn5mRfxWfuFEzIr+qdqcz
    \\ZQ4v4qxhBb6a56G1ZVI10PBacNI9LjPnOiVg1Ocj47J2X2yG9g7x0odvZ6MjMCEw
    \\CQYDVR0TBAIwADAUBgNVHREEDTALgglsb2NhbGhvc3QwCgYIKoZIzj0EAwIDSAAw
    \\RQIhAJ+z9dhy9DTRaqCLcy9r4roupa3Mu0lBKXUH32rOZ3HFAiBXa2R/fP/RQ+KW
    \\wqsiOIPswnJykhGYd/YqfEzRsvtFVQ==
    \\-----END CERTIFICATE-----
    \\
;

fn testHandshake(
    io: Io,
    trust: *const TrustStore,
    host: []const u8,
    cert_pem: [:0]const u8,
    key_pem: [:0]const u8,
) !void {
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const Accept = struct {
        fn run(l: *Io.net.Server, io_arg: Io, cert: [:0]const u8, key: [:0]const u8) void {
            var conn = l.accept(io_arg) catch return;
            defer conn.close(io_arg);
            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var sr = conn.reader(io_arg, &r_buf);
            var sw = conn.writer(io_arg, &w_buf);
            var server: TestServer = undefined;
            server.init(cert, key) catch return;
            defer server.deinit();
            server.accept(&sr.interface, &sw.interface) catch return;
            server.closeNotify(&sw.interface) catch return;
        }
    };

    var task = try io.concurrent(Accept.run, .{ &listener, io, cert_pem, key_pem });
    defer task.await(io);

    const connect_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var sock = try connect_addr.connect(io, .{ .mode = .stream });
    defer sock.close(io);
    var sr_buf: [4096]u8 = undefined;
    var sw_buf: [4096]u8 = undefined;
    var sr = sock.reader(io, &sr_buf);
    var sw = sock.writer(io, &sw_buf);
    var tr_buf: [4096]u8 = undefined;
    var tw_buf: [4096]u8 = undefined;
    var stream: Stream = undefined;
    try stream.init(trust, host, &sr.interface, &sw.interface, &tr_buf, &tw_buf);
    defer stream.deinit();
}

test "Stream verifies P-521 root with P-384 and P-521 leaves and rejects bad certificates" {
    var p521_trust: TrustStore = undefined;
    try p521_trust.initPem(test_p521_root_pem);
    defer p521_trust.deinit(testing.allocator);

    var other_trust: TrustStore = undefined;
    try other_trust.initPem(test_other_root_pem);
    defer other_trust.deinit(testing.allocator);

    try testHandshake(testing.io, &p521_trust, "localhost", test_p384_leaf_pem, test_p384_key_pem);
    try testHandshake(testing.io, &p521_trust, "127.0.0.1", test_p521_leaf_pem, test_p521_key_pem);

    const cases = [_]struct { trust: *const TrustStore, host: []const u8, leaf: [:0]const u8, expected: Error }{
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
        try testing.expectError(
            case.expected,
            testHandshake(testing.io, case.trust, case.host, case.leaf, test_p384_key_pem),
        );
    }
}

test "a root signed with SHA-1 is trusted, and a leaf signed with SHA-1 is not" {
    var trust: TrustStore = undefined;
    try trust.initPem(test_sha1_root_pem);
    defer trust.deinit(testing.allocator);

    try testHandshake(testing.io, &trust, "localhost", test_sha256_leaf_pem, test_p384_key_pem);
    try testing.expectError(
        error.CertificateVerifyFailed,
        testHandshake(testing.io, &trust, "localhost", test_sha1_leaf_pem, test_p384_key_pem),
    );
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

    try testHandshake(testing.io, &trust, "localhost", test_p384_leaf_pem, test_p384_key_pem);
}

test "Roots loads one store for all callers" {
    const io = testing.io;
    var roots: Roots = .{};
    defer roots.deinit(testing.allocator);

    var first = try io.concurrent(Roots.get, .{ &roots, testing.allocator, io });
    defer _ = first.cancel(io) catch {};
    var second = try io.concurrent(Roots.get, .{ &roots, testing.allocator, io });
    defer _ = second.cancel(io) catch {};
    const store = try first.await(io);
    try testing.expectEqual(store, try second.await(io));
    try testing.expect(store.loaded_count > 0);
}

test "Stream transfers multi-record payload over loopback TCP with P-521 CA" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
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

            var server: TestServer = undefined;
            try server.init(test_p384_leaf_pem, test_p384_key_pem);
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
    defer task.cancel(io) catch {};

    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    const connect_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var sock = try connect_addr.connect(io, .{ .mode = .stream });
    defer sock.close(io);

    var sock_r_buf: [4096]u8 = undefined;
    var sock_w_buf: [4096]u8 = undefined;
    var sock_reader = sock.reader(io, &sock_r_buf);
    var sock_writer = sock.writer(io, &sock_w_buf);

    var tls_r_buf: [8192]u8 = undefined;
    var tls_w_buf: [4096]u8 = undefined;
    var stream: Stream = undefined;
    try stream.init(&trust, "localhost", &sock_reader.interface, &sock_writer.interface, &tls_r_buf, &tls_w_buf);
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

test "tls.Stream reports TlsConnectionTruncated on abrupt TCP EOF" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const ServerTask = struct {
        fn run(l: *Io.net.Server, io_arg: Io) !void {
            {
                var conn = try l.accept(io_arg);
                defer conn.close(io_arg);
                var r_buf: [4096]u8 = undefined;
                var w_buf: [4096]u8 = undefined;
                var sr = conn.reader(io_arg, &r_buf);
                var sw = conn.writer(io_arg, &w_buf);
                var server: TestServer = undefined;
                try server.init(test_p521_leaf_pem, test_p521_key_pem);
                defer server.deinit();
                try server.accept(&sr.interface, &sw.interface);
                try server.writeAll(&sw.interface, "hi");
            }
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
    defer task.cancel(io) catch {};

    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    const connect_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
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
        try stream.init(&trust, "localhost", &sr.interface, &sw.interface, &tr_buf, &tw_buf);
        defer stream.deinit();
        var got: [2]u8 = undefined;
        try stream.reader.readSliceAll(&got);
        try testing.expectEqualStrings("hi", &got);
        var extra: [1]u8 = undefined;
        try testing.expectError(error.ReadFailed, stream.reader.readSliceAll(&extra));
        try testing.expectEqual(error.TlsConnectionTruncated, stream.read_err.?);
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
            stream.init(&trust, "localhost", &sr.interface, &sw.interface, &tr_buf, &tw_buf),
        );
    }

    try task.await(io);
}

test "TrustStore.initSystem handles invalid SSL_CERT_FILE and Stream.init rejects invalid hostnames" {
    var trust: TrustStore = undefined;
    try testing.expectError(
        error.TrustStoreFailed,
        trust.initSystem(testing.allocator, testing.io, "/nonexistent/jig-missing-ca.pem"),
    );

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.pem", .data = "not a pem" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const bad_path = try Io.Dir.path.join(testing.allocator, &.{ root, "bad.pem" });
    defer testing.allocator.free(bad_path);
    try testing.expectError(
        error.CertParseFailed,
        trust.initSystem(testing.allocator, testing.io, bad_path),
    );

    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);
    var in: Reader = .fixed("");
    var out_buf: [1]u8 = undefined;
    var out: Writer = .fixed(&out_buf);
    var rb: [1]u8 = undefined;
    var wb: [1]u8 = undefined;
    var stream: Stream = undefined;
    try testing.expectError(error.InvalidHostName, stream.init(&trust, "", &in, &out, &rb, &wb));
    try testing.expectError(error.InvalidHostName, stream.init(&trust, "a\x00b", &in, &out, &rb, &wb));
    const too_long: [host_name_len_max + 1]u8 = @splat('a');
    try testing.expectError(error.InvalidHostName, stream.init(&trust, &too_long, &in, &out, &rb, &wb));
}

fn checkDuplexFullDuplex(io: Io, listener: *Io.net.Server, connect_addr: Io.net.IpAddress) !void {
    const chunk_count: usize = 32;
    const chunk_len: usize = 2048;
    const total_len: usize = chunk_count * chunk_len;

    const c2s_payload = try testing.allocator.alloc(u8, total_len);
    defer testing.allocator.free(c2s_payload);
    const s2c_payload = try testing.allocator.alloc(u8, total_len);
    defer testing.allocator.free(s2c_payload);
    for (c2s_payload, 0..) |*b, idx| b.* = @truncate(idx *% 17 +% 3);
    for (s2c_payload, 0..) |*b, idx| b.* = @truncate(idx *% 29 +% 11);

    const WriterTask = struct {
        fn run(duplex: *Duplex, data: []const u8) !void {
            var offset: usize = 0;
            while (offset < data.len) {
                const end = @min(offset + chunk_len, data.len);
                try duplex.writeAll(data[offset..end]);
                offset = end;
            }
        }
    };

    const ReaderTask = struct {
        fn run(duplex: *Duplex, expected: []const u8) !void {
            const got = try testing.allocator.alloc(u8, expected.len);
            defer testing.allocator.free(got);
            var offset: usize = 0;
            while (offset < expected.len) {
                const n = try duplex.read(got[offset..]);
                if (n == 0) return error.UnexpectedEof;
                offset += n;
            }
            try testing.expectEqualSlices(u8, expected, got);
        }
    };

    const ServerTask = struct {
        fn run(l: *Io.net.Server, io_arg: Io, send_data: []const u8, expect_data: []const u8) !void {
            var conn = try l.accept(io_arg);
            defer conn.close(io_arg);

            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var sr = conn.reader(io_arg, &r_buf);
            var sw = conn.writer(io_arg, &w_buf);

            var identity: ServerIdentity = undefined;
            try identity.init(test_p384_leaf_pem, test_p384_key_pem);
            defer identity.deinit();

            var srv: Duplex = undefined;
            try srv.initServer(testing.allocator, io_arg, &identity, &sr.interface, &sw.interface);
            defer srv.deinit();

            var w_task = try io_arg.concurrent(WriterTask.run, .{ &srv, send_data });
            defer w_task.cancel(io_arg) catch {};
            try ReaderTask.run(&srv, expect_data);
            try w_task.await(io_arg);
            try srv.closeNotify();

            var tail: [16]u8 = undefined;
            try testing.expectEqual(@as(usize, 0), try srv.read(&tail));
        }
    };

    var srv_task = try io.concurrent(ServerTask.run, .{ listener, io, s2c_payload, c2s_payload });
    defer srv_task.cancel(io) catch {};

    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    var sock = try connect_addr.connect(io, .{ .mode = .stream });
    defer sock.close(io);
    var sr_buf: [4096]u8 = undefined;
    var sw_buf: [4096]u8 = undefined;
    var sr = sock.reader(io, &sr_buf);
    var sw = sock.writer(io, &sw_buf);

    var client: Duplex = undefined;
    try client.init(testing.allocator, io, &trust, "localhost", &sr.interface, &sw.interface);
    defer client.deinit();

    var w_task = try io.concurrent(WriterTask.run, .{ &client, c2s_payload });
    defer w_task.cancel(io) catch {};
    try ReaderTask.run(&client, s2c_payload);
    try w_task.await(io);
    try client.closeNotify();

    var tail: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try client.read(&tail));
    try srv_task.await(io);
}

test "tls.Duplex runs concurrent full-duplex transfers and clean close_notify" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const connect_addr: Io.net.IpAddress = .{
        .ip4 = .loopback(listener.socket.address.getPort()),
    };
    try checkDuplexFullDuplex(io, &listener, connect_addr);
}

test "tls.Duplex socket shutdown unblocks concurrent read" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var server_release: Io.Event = .unset;
    const ServerTask = struct {
        fn run(l: *Io.net.Server, io_arg: Io, release: *Io.Event) !void {
            var conn = try l.accept(io_arg);
            defer conn.close(io_arg);
            var r_buf: [4096]u8 = undefined;
            var w_buf: [4096]u8 = undefined;
            var sr = conn.reader(io_arg, &r_buf);
            var sw = conn.writer(io_arg, &w_buf);
            var identity: ServerIdentity = undefined;
            try identity.init(test_p384_leaf_pem, test_p384_key_pem);
            defer identity.deinit();
            var srv: Duplex = undefined;
            try srv.initServer(testing.allocator, io_arg, &identity, &sr.interface, &sw.interface);
            defer srv.deinit();
            release.waitUncancelable(io_arg);
        }
    };

    var srv_task = try io.concurrent(ServerTask.run, .{ &listener, io, &server_release });
    defer {
        server_release.set(io);
        srv_task.cancel(io) catch {};
    }

    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    const connect_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var sock = try connect_addr.connect(io, .{ .mode = .stream });
    defer sock.close(io);
    var sr_buf: [4096]u8 = undefined;
    var sw_buf: [4096]u8 = undefined;
    var sr = sock.reader(io, &sr_buf);
    var sw = sock.writer(io, &sw_buf);

    var client: Duplex = undefined;
    try client.init(testing.allocator, io, &trust, "localhost", &sr.interface, &sw.interface);
    defer client.deinit();

    var reading: Io.Event = .unset;
    const ReadTask = struct {
        fn run(duplex: *Duplex, io_arg: Io, started: *Io.Event) Duplex.ReadError!usize {
            started.set(io_arg);
            var buf: [64]u8 = undefined;
            return duplex.read(&buf);
        }
    };

    var read_task = try io.concurrent(ReadTask.run, .{ &client, io, &reading });
    defer _ = read_task.cancel(io) catch {};
    try reading.wait(io);
    try Io.sleep(io, .fromMilliseconds(10), .awake);
    try sock.shutdown(io, .both);

    const result = read_task.await(io);
    if (result) |n| {
        try testing.expectEqual(@as(usize, 0), n);
    } else |_| {}
    server_release.set(io);
    try srv_task.await(io);
}

test "tls.Duplex runs full-duplex transfer on Marionette simulated Io" {
    const mar = @import("marionette");
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const bind_addr = mar.AnyNetworkControl.hostIp4(0, 8443);
        var listener = try bind_addr.listen(io, .{});
        defer listener.deinit(io);
        try checkDuplexFullDuplex(io, &listener, bind_addr);
    }
}
