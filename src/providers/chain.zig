//! Links a request to a reply that the server stored, so that the request
//! sends only the messages after that reply.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

const http = @import("http.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");

pub const Error = std.Io.Writer.Error || Allocator.Error;

/// Links a request to the stored reply that it continues. It holds no
/// credential and is never kept.
pub const Chain = struct {
    /// A hash of the endpoint and the request headers, credentials included.
    account: [Sha256.digest_length]u8 = @splat(0),
    /// Cleared to send the full history, such as after the server rejected
    /// the stored reply.
    allowed: bool = true,
    /// The ID of the stored reply that the request continues, or empty.
    previous: []const u8 = "",
    /// Whether the request asked the server to store its reply.
    store: bool = false,
    /// The input before the reply, as the full history sends it.
    input: Sha256 = .init(.{}),
    /// Set when the server rejected `previous` without generating a reply.
    rejected: bool = false,
    /// Content prefix digest (`system`, `tools`, and messages before the reply)
    /// for providers that bind thinking signatures to the conversation prefix.
    prefix: ?[Sha256.digest_length]u8 = null,
    /// Emitted message index from which replayed thinking blocks are omitted.
    drop_thinking_from: ?usize = null,
    /// Set when the server rejected a replayed thinking block signature.
    thinking_rejected: ?usize = null,

    /// Sets the account to that of a request to `url` with `headers`.
    pub fn identify(self: *Chain, url: []const u8, headers: []const std.http.Header) void {
        var hash: Sha256 = .init(.{});
        hashPart(&hash, url);
        for (headers) |header| {
            hashPart(&hash, header.name);
            hashPart(&hash, header.value);
        }
        hash.final(&self.account);
    }
};

/// The last item of the state of a stored reply:
/// `{"type":<kind>,"id":...,"digest":...}`.
pub const Link = struct {
    id: []const u8,
    digest: []const u8,
    /// The items of the state before the link, without brackets.
    before: []const u8,
};

/// The link that ends the state array `json`, if its last item is a link of
/// type `kind`.
pub fn linkOf(json: []const u8, kind: []const u8) ?Link {
    var buffer: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var scanner: std.json.Scanner = .initCompleteInput(fixed.allocator(), json);
    defer scanner.deinit();
    return scanLink(&scanner, json, kind) catch null;
}

fn scanLink(scanner: *std.json.Scanner, json: []const u8, kind: []const u8) !?Link {
    if (try scanner.next() != .array_begin) return null;
    var found: ?Link = null;
    while (true) {
        const token = try scanner.peekNextTokenType();
        if (token == .array_end) break;
        const start = scanner.cursor;
        found = null;
        if (token != .object_begin) {
            try scanner.skipValue();
            continue;
        }
        _ = try scanner.next();
        const Field = enum { type, id, digest };
        var fields: std.EnumArray(Field, []const u8) = .initFill("");
        while (true) {
            const name = switch (try scanner.next()) {
                .object_end => break,
                .string => |name| name,
                else => return null,
            };
            const field = std.meta.stringToEnum(Field, name) orelse {
                try scanner.skipValue();
                continue;
            };
            switch (try scanner.next()) {
                .string => |value| fields.set(field, value),
                else => return null,
            }
        }
        if (std.mem.eql(u8, fields.get(.type), kind)) found = .{
            .id = fields.get(.id),
            .digest = fields.get(.digest),
            .before = if (start > 1) json[1 .. start - 1] else "",
        };
    }
    _ = try scanner.next();
    if (try scanner.next() != .end_of_document) return null;
    return found;
}

/// Hashes the input of `request` into `chain` and returns the index of the
/// first message after the newest stored reply that `request` continues, or
/// 0. A link continues only if the account, the model, `fixed` and each
/// message before it are those of the request that stored it. `fixed` holds
/// the request fields that the server keeps with a stored reply.
/// `writeMessage(scratch, json, message, model)` writes the parts of a
/// message as the full history sends them.
pub fn find(
    scratch: Allocator,
    request: provider.Request,
    chain: *Chain,
    kind: []const u8,
    fixed: []const u8,
    comptime writeMessage: anytype,
) Error!usize {
    return findWith(scratch, request, chain, kind, fixed, {}, writeMessage);
}

/// Like `find`, passing `ctx` and the message index to `writeMessage`.
pub fn findWith(
    scratch: Allocator,
    request: provider.Request,
    chain: *Chain,
    kind: []const u8,
    fixed: []const u8,
    ctx: anytype,
    comptime writeMessage: anytype,
) Error!usize {
    var buffer: [1024]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(Sha256) = .initHasher(.init(.{}), &buffer);
    hashPart(&hashing.hasher, &chain.account);
    hashPart(&hashing.hasher, request.model.id);
    hashPart(&hashing.hasher, fixed);
    var start: usize = 0;
    chain.previous = "";
    chain.store = true;
    for (request.messages, 0..) |message, at| {
        if (chain.allowed) if (linkIn(message, request.model, kind)) |link| {
            try hashing.writer.flush();
            const assistant = message.assistant;
            var text: [Sha256.digest_length]u8 = undefined;
            Sha256.hash(assistant.text, &text, .{});
            var digest: Digest = .init(hashing.hasher, link.id, link.before, &text);
            for (assistant.tool_calls) |call| digest.addCall(call.id, call.name, call.args_json);
            if (std.mem.eql(u8, &digest.hex(), link.digest)) {
                start = at + 1;
                chain.previous = link.id;
            }
        };
        var json: std.json.Stringify = .{ .writer = &hashing.writer };
        try json.beginArray();
        if (@TypeOf(ctx) == void) {
            try writeMessage(scratch, &json, message, request.model);
        } else {
            try writeMessage(ctx, scratch, &json, message, at, request.model);
        }
        try json.endArray();
    }
    try hashing.writer.flush();
    chain.input = hashing.hasher;
    return start;
}

/// The link of type `kind` that ends the state of `message`, if `model` produced it.
fn linkIn(message: provider.Message, model: *const models.Entry, kind: []const u8) ?Link {
    const assistant = switch (message) {
        .assistant => |assistant| assistant,
        else => return null,
    };
    if (http.stateItems(assistant, model).len == 0) return null;
    return linkOf(assistant.state.?.json, kind);
}

/// The digest of a stored reply: the input before it, its ID, the items of
/// its state before the link, the hash of its text and its calls.
pub const Digest = struct {
    hash: Sha256,

    pub fn init(input: Sha256, id: []const u8, before: []const u8, text: *const [Sha256.digest_length]u8) Digest {
        var hash = input;
        hashPart(&hash, id);
        hashPart(&hash, before);
        hash.update(text);
        return .{ .hash = hash };
    }

    pub fn addCall(self: *Digest, id: []const u8, name: []const u8, args: []const u8) void {
        hashPart(&self.hash, id);
        hashPart(&self.hash, name);
        hashPart(&self.hash, args);
    }

    pub fn hex(self: Digest) [2 * Sha256.digest_length]u8 {
        var hash = self.hash;
        var digest: [Sha256.digest_length]u8 = undefined;
        hash.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }
};

/// Writes the link item of type `kind` to `buffer` and returns it.
pub fn writeLink(buffer: []u8, kind: []const u8, id: []const u8, digest: Digest) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    std.json.Stringify.value(.{ .type = kind, .id = id, .digest = &digest.hex() }, .{}, &writer) catch return null;
    return writer.buffered();
}

pub fn hashPart(hash: *Sha256, bytes: []const u8) void {
    hash.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, bytes.len)));
    hash.update(bytes);
}

const testing = std.testing;

test "a link is read only from the last item of a state, with the items before it" {
    const cases = [_]struct { json: []const u8, kind: []const u8, link: ?Link }{
        .{
            .json = "[{\"type\":\"thinking\",\"thinking\":\"x\"},{\"type\":\"thread\",\"id\":\"m1\"," ++
                "\"digest\":\"ab\"}]",
            .kind = "thread",
            .link = .{ .id = "m1", .digest = "ab", .before = "{\"type\":\"thinking\",\"thinking\":\"x\"}" },
        },
        .{
            .json = "[{\"type\":\"thread\",\"id\":\"m1\",\"digest\":\"ab\"}]",
            .kind = "thread",
            .link = .{ .id = "m1", .digest = "ab", .before = "" },
        },
        .{ .json = "[{\"type\":\"thread\",\"id\":\"m1\",\"digest\":\"ab\"}]", .kind = "response", .link = null },
        .{
            .json = "[{\"type\":\"thread\",\"id\":\"m1\",\"digest\":\"ab\"},{\"type\":\"thinking\"}]",
            .kind = "thread",
            .link = null,
        },
        .{ .json = "[{\"type\":\"thread\",\"id\":\"m1\",\"digest\":\"ab\"}", .kind = "thread", .link = null },
        .{ .json = "[]", .kind = "thread", .link = null },
    };
    for (cases) |case| {
        const link = linkOf(case.json, case.kind);
        if (case.link) |expected| {
            try testing.expectEqualStrings(expected.id, link.?.id);
            try testing.expectEqualStrings(expected.digest, link.?.digest);
            try testing.expectEqualStrings(expected.before, link.?.before);
        } else {
            try testing.expectEqual(null, link);
        }
    }
}
