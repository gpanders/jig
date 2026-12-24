//! Encrypts and signs Web Push messages (RFC 8030, RFC 8291, RFC 8292).

const std = @import("std");
const base64 = std.base64.url_safe_no_pad;
const Aes128Gcm = std.crypto.aead.aes_gcm.Aes128Gcm;
const P256 = std.crypto.ecc.P256;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Allocator = std.mem.Allocator;

const record_size = 4096;
/// Marks the end of the last record.
const last_record = 2;
const header_len = 16 + 4 + 1 + 65;

/// The longest message that fits in one encrypted record.
pub const max_message = record_size - header_len - Aes128Gcm.tag_length - 1;

/// The keys that a browser created for a subscription.
pub const Recipient = struct {
    public_key: [65]u8,
    auth: [16]u8,

    /// Decodes the `p256dh` and `auth` keys of a push subscription.
    pub fn decode(p256dh: []const u8, auth: []const u8) error{InvalidKey}!Recipient {
        const public_key = try decodeFixed(65, p256dh);
        const point = P256.fromSec1(&public_key) catch return error.InvalidKey;
        point.rejectIdentity() catch return error.InvalidKey;
        return .{ .public_key = public_key, .auth = try decodeFixed(16, auth) };
    }
};

/// Encrypts `message` for `recipient` with a new key and salt.
pub fn encrypt(gpa: Allocator, io: std.Io, recipient: Recipient, message: []const u8) ![]u8 {
    var salt: [16]u8 = undefined;
    io.random(&salt);
    return encryptWith(gpa, recipient, message, .generate(io), salt);
}

fn encryptWith(
    gpa: Allocator,
    recipient: Recipient,
    message: []const u8,
    sender: Ecdsa.KeyPair,
    salt: [16]u8,
) ![]u8 {
    if (message.len > max_message) return error.MessageTooLong;
    const sender_public = sender.public_key.toUncompressedSec1();
    const point: P256 = try .fromSec1(&recipient.public_key);
    const shared = (try point.mul(sender.secret_key.toBytes(), .big)).affineCoordinates().x.toBytes(.big);

    var input_key: [32]u8 = undefined;
    const key_info = "WebPush: info\x00".* ++ recipient.public_key ++ sender_public;
    Hkdf.expand(&input_key, &key_info, Hkdf.extract(&recipient.auth, &shared));
    const secret = Hkdf.extract(&salt, &input_key);
    var key: [Aes128Gcm.key_length]u8 = undefined;
    Hkdf.expand(&key, "Content-Encoding: aes128gcm\x00", secret);
    var nonce: [Aes128Gcm.nonce_length]u8 = undefined;
    Hkdf.expand(&nonce, "Content-Encoding: nonce\x00", secret);

    const body = try gpa.alloc(u8, header_len + message.len + 1 + Aes128Gcm.tag_length);
    errdefer comptime unreachable;
    body[0..16].* = salt;
    std.mem.writeInt(u32, body[16..20], record_size, .big);
    body[20] = sender_public.len;
    body[21..header_len].* = sender_public;
    const text = body[header_len..][0 .. message.len + 1];
    @memcpy(text[0..message.len], message);
    text[message.len] = last_record;
    Aes128Gcm.encrypt(text, body[body.len - Aes128Gcm.tag_length ..][0..Aes128Gcm.tag_length], text, "", nonce, key);
    return body;
}

/// Returns the `Authorization` header that identifies this server to the push
/// service at `origin`. `expires` is in Unix seconds.
pub fn authorization(
    arena: Allocator,
    key: Ecdsa.KeyPair,
    origin: []const u8,
    subject: []const u8,
    expires: i64,
) ![]const u8 {
    const claims = try std.json.Stringify.valueAlloc(arena, .{ .aud = origin, .exp = expires, .sub = subject }, .{});
    const token = try arena.print("{s}.{s}", .{
        try encode(arena, "{\"typ\":\"JWT\",\"alg\":\"ES256\"}"),
        try encode(arena, claims),
    });
    const signature = (try key.sign(token, null)).toBytes();
    const public_key = key.public_key.toUncompressedSec1();
    return arena.print("vapid t={s}.{s}, k={s}", .{
        token,
        try encode(arena, &signature),
        try encode(arena, &public_key),
    });
}

fn encode(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    return base64.Encoder.encode(try arena.alloc(u8, base64.Encoder.calcSize(bytes.len)), bytes);
}

fn decodeFixed(comptime len: usize, text: []const u8) error{InvalidKey}![len]u8 {
    const trimmed = std.mem.trimEnd(u8, text, "=");
    const size = base64.Decoder.calcSizeForSlice(trimmed) catch return error.InvalidKey;
    if (size != len) return error.InvalidKey;
    var out: [len]u8 = undefined;
    base64.Decoder.decode(&out, trimmed) catch return error.InvalidKey;
    return out;
}

const testing = std.testing;

test "web push: a message is encrypted as in the RFC 8291 example" {
    const recipient: Recipient = try .decode(
        "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4",
        "BTBZMqHH6r4Tts7J_aSIgg",
    );
    const secret = try decodeFixed(32, "yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw");
    const sender: Ecdsa.KeyPair = try .fromSecretKey(try .fromBytes(secret));
    const body = try encryptWith(
        testing.allocator,
        recipient,
        "When I grow up, I want to be a watermelon",
        sender,
        try decodeFixed(16, "DGv6ra1nlYgDCS1FRnbzlw"),
    );
    defer testing.allocator.free(body);
    var text: [512]u8 = undefined;
    try testing.expectEqualStrings(
        "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocIn" ++
            "mYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3" ++
            "oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN",
        base64.Encoder.encode(&text, body),
    );
}

test "web push: a message that does not fit in one record is rejected" {
    const recipient: Recipient = .{
        .public_key = Ecdsa.KeyPair.generate(testing.io).public_key.toUncompressedSec1(),
        .auth = @splat(1),
    };
    const longest = try encrypt(testing.allocator, testing.io, recipient, &@as([max_message]u8, @splat('a')));
    defer testing.allocator.free(longest);
    try testing.expectEqual(record_size, longest.len);
    try testing.expectError(
        error.MessageTooLong,
        encrypt(testing.allocator, testing.io, recipient, &@as([max_message + 1]u8, @splat('a'))),
    );
}

test "web push: a subscription with a malformed key is rejected" {
    const auth = "BTBZMqHH6r4Tts7J_aSIgg";
    try testing.expectError(error.InvalidKey, Recipient.decode("", auth));
    try testing.expectError(error.InvalidKey, Recipient.decode("not base64!", auth));
    const off_curve: [65]u8 = @splat(4);
    var text: [87]u8 = undefined;
    try testing.expectError(error.InvalidKey, Recipient.decode(base64.Encoder.encode(&text, &off_curve), auth));
}

test "web push: the authorization header holds a signed token for the push service" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key: Ecdsa.KeyPair = .generate(testing.io);
    const header = try authorization(arena, key, "https://push.example", "https://jig.example", 1234);

    var public: [87]u8 = undefined;
    const suffix = try arena.print(", k={s}", .{
        base64.Encoder.encode(&public, &key.public_key.toUncompressedSec1()),
    });
    try testing.expectStringStartsWith(header, "vapid t=");
    try testing.expectStringEndsWith(header, suffix);

    const token = header["vapid t=".len .. header.len - suffix.len];
    const dot = std.mem.findScalarLast(u8, token, '.').?;
    const signature: Ecdsa.Signature = .fromBytes(try decodeFixed(64, token[dot + 1 ..]));
    try signature.verify(token[0..dot], key.public_key);

    const claims = token[std.mem.findScalar(u8, token, '.').? + 1 .. dot];
    const json = try arena.alloc(u8, try base64.Decoder.calcSizeForSlice(claims));
    try base64.Decoder.decode(json, claims);
    try testing.expectEqualStrings(
        \\{"aud":"https://push.example","exp":1234,"sub":"https://jig.example"}
    , json);
}
