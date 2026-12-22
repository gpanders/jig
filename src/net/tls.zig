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

const workaround = @import("../base/workaround.zig");

comptime {
    workaround.removeWhen(@hasDecl(std.crypto.ecc, "P521"), "std.crypto has no P-521 (ziglang/zig#36185)");
}

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

const host_name_len_max: usize = 255;

/// Upper bound on non-application TLS records skipped during one read.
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

const IoBio = struct {
    input: *Reader = undefined,
    output: *Writer = undefined,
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
            const rc = c.mbedtls_ssl_read(&self.ssl, dest.ptr, dest.len);
            if (rc > 0) {
                r.end += @intCast(rc);
                return 0;
            }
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

fn testHandshake(
    io: Io,
    trust: *const TrustStore,
    host: []const u8,
    cert_pem: [:0]const u8,
    key_pem: [:0]const u8,
) !void {
    const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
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

    const connect_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(port) };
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
    const addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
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
    defer task.cancel(io) catch {}; // ziglint-ignore: Z026

    var trust: TrustStore = undefined;
    try trust.initPem(test_p521_root_pem);
    defer trust.deinit(testing.allocator);

    const connect_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(port) };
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
