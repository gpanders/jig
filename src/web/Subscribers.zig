//! The browsers that receive push notifications from `jig web`. Kept in a
//! file so that they outlive the server.

const std = @import("std");
const base64 = std.base64.url_safe_no_pad;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const http = @import("../net/http.zig");
const helpers = @import("../testing.zig");
const web_push = @import("web_push.zig");

const log = std.log.scoped(.web_push);
const max_file_bytes = 1024 * 1024;
const max_subscribers = 32;
const token_lifetime_s = 12 * std.time.s_per_hour;
/// How long the push service keeps a message for an unreachable device.
const message_lifetime_s = "86400";
/// The most bytes of a title or body that a notification holds.
const max_text = 1024;

const Subscribers = @This();

gpa: Allocator,
io: Io,
path: []const u8,
client: *http.Client,
/// How long one push request may take.
timeout: Io.Duration = .fromSeconds(20),
key: Ecdsa.KeyPair,
list: Locked(std.ArrayList(Subscriber)) = .init(.empty),

/// What a notification is about.
pub const Event = enum {
    waiting,
    failed,
    finished,
    alert,

    fn summary(self: Event) []const u8 {
        return switch (self) {
            .waiting => "A session needs your answer",
            .failed => "A session failed",
            .finished => "A session finished",
            .alert => "A session sent an alert",
        };
    }
};

/// The events that a subscriber receives notifications for.
pub const Events = struct {
    waiting: bool = true,
    failed: bool = true,
    finished: bool = false,
    alert: bool = true,

    fn has(self: Events, event: Event) bool {
        return switch (event) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }
};

/// A browser's push subscription.
pub const Subscriber = struct {
    /// The push service's URL for the browser.
    endpoint: []const u8,
    p256dh: []const u8,
    auth: []const u8,
    /// The URL of the web UI in the browser, without a fragment.
    page: []const u8,
    /// Whether notifications show session titles and message text.
    details: bool = true,
    events: Events = .{},

    fn dupe(self: Subscriber, gpa: Allocator) Allocator.Error!Subscriber {
        return owned.dupe(gpa, self);
    }

    fn deinit(self: Subscriber, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

pub const Notification = struct {
    /// The session that the notification opens.
    session: []const u8,
    title: []const u8,
    body: []const u8,
    event: Event,
    /// How many sessions need the user.
    badge: u32,
};

const File = struct {
    key: []const u8 = "",
    subscribers: []const Subscriber = &.{},
};

/// Loads the subscribers from the file at `path`, or creates a key when there
/// is no file. `path` and `client` must outlive the result.
pub fn init(gpa: Allocator, io: Io, path: []const u8, client: *http.Client) !Subscribers {
    var self: Subscribers = .{ .gpa = gpa, .io = io, .path = path, .client = client, .key = .generate(io) };
    errdefer self.deinit();
    const raw = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => return self,
        else => return err,
    };
    defer gpa.free(raw);
    const parsed = try std.json.parseFromSlice(File, gpa, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var secret: [32]u8 = undefined;
    if (try base64.Decoder.calcSizeForSlice(parsed.value.key) != secret.len) return error.InvalidKey;
    try base64.Decoder.decode(&secret, parsed.value.key);
    self.key = try .fromSecretKey(try .fromBytes(secret));
    for (parsed.value.subscribers) |subscriber| {
        const copy = try subscriber.dupe(gpa);
        errdefer copy.deinit(gpa);
        try self.list.inner.append(gpa, copy);
    }
    return self;
}

pub fn deinit(self: *Subscribers) void {
    for (self.list.inner.items) |subscriber| subscriber.deinit(self.gpa);
    self.list.inner.deinit(self.gpa);
    self.* = undefined;
}

/// The key that a browser needs to subscribe.
pub fn publicKey(self: *const Subscribers) [87]u8 {
    var text: [87]u8 = undefined;
    _ = base64.Encoder.encode(&text, &self.key.public_key.toUncompressedSec1());
    return text;
}

/// Adds `subscriber`, or replaces the one with the same endpoint.
pub fn add(self: *Subscribers, subscriber: Subscriber) !void {
    if (!isHttps(subscriber.endpoint) or !isHttps(subscriber.page)) return error.InvalidSubscriber;
    _ = web_push.Recipient.decode(subscriber.p256dh, subscriber.auth) catch return error.InvalidSubscriber;
    const copy = try subscriber.dupe(self.gpa);
    const guard = self.list.lock(self.io);
    defer guard.unlock(self.io);
    {
        errdefer copy.deinit(self.gpa);
        if (indexOf(guard.value.items, subscriber.endpoint)) |index| {
            guard.value.items[index].deinit(self.gpa);
            guard.value.items[index] = copy;
        } else {
            if (guard.value.items.len >= max_subscribers) return error.TooManySubscribers;
            try guard.value.append(self.gpa, copy);
        }
    }
    try self.save(guard.value.items);
}

/// Removes the subscriber with `endpoint`, if there is one.
pub fn remove(self: *Subscribers, endpoint: []const u8) !void {
    const guard = self.list.lock(self.io);
    defer guard.unlock(self.io);
    const index = indexOf(guard.value.items, endpoint) orelse return;
    guard.value.orderedRemove(index).deinit(self.gpa);
    try self.save(guard.value.items);
}

pub fn isEmpty(self: *Subscribers) bool {
    const guard = self.list.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.items.len == 0;
}

/// Sends `notification` to each subscriber to its event. Removes the subscribers that the
/// push service no longer has.
pub fn send(self: *Subscribers, notification: Notification) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const targets = blk: {
        const guard = self.list.lock(self.io);
        defer guard.unlock(self.io);
        const copies = try arena.alloc(Subscriber, guard.value.items.len);
        for (copies, guard.value.items) |*copy, subscriber| copy.* = try subscriber.dupe(arena);
        break :blk copies;
    };
    for (targets) |subscriber| {
        if (!subscriber.events.has(notification.event)) continue;
        const status = self.postWithTimeout(arena, subscriber, notification) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                log.warn("cannot send a notification: {t}", .{err});
                continue;
            },
        };
        switch (status) {
            .not_found, .gone => try self.remove(subscriber.endpoint),
            else => if (status.class() != .success) {
                log.warn("the push service rejected a notification: {d}", .{@backingInt(status)});
            },
        }
    }
}

fn postWithTimeout(
    self: *Subscribers,
    arena: Allocator,
    subscriber: Subscriber,
    notification: Notification,
) !std.http.Status {
    const Done = union(enum) {
        sent: anyerror!std.http.Status,
        late: Io.Cancelable!void,
    };
    var buffer: [2]Done = undefined;
    var select: Io.Select(Done) = .init(self.io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.late, Io.sleep, .{ self.io, self.timeout, .awake });
    try select.concurrent(.sent, post, .{ self, arena, subscriber, notification });
    switch (try select.await()) {
        .sent => |status| return status,
        .late => |slept| {
            try slept;
            return error.Timeout;
        },
    }
}

fn post(
    self: *Subscribers,
    arena: Allocator,
    subscriber: Subscriber,
    notification: Notification,
) anyerror!std.http.Status {
    const recipient: web_push.Recipient = try .decode(subscriber.p256dh, subscriber.auth);
    const message = try payload(arena, subscriber, notification);
    const body = try web_push.encrypt(arena, self.io, recipient, message);
    const now = Io.Clock.real.now(self.io).toSeconds();
    const authorization = try web_push.authorization(
        arena,
        self.key,
        try origin(arena, subscriber.endpoint),
        try origin(arena, subscriber.page),
        now + token_lifetime_s,
    );
    var request = try self.client.request(.POST, try .parse(subscriber.endpoint), .{
        .content_type = "application/octet-stream",
        .extra_headers = &.{
            .{ .name = "authorization", .value = authorization },
            .{ .name = "content-encoding", .value = "aes128gcm" },
            .{ .name = "ttl", .value = message_lifetime_s },
            .{ .name = "urgency", .value = "high" },
        },
    });
    defer request.deinit();
    try request.sendBodyComplete(body);
    const response = try request.receiveHead();
    return response.head.status;
}

/// The declarative push message that shows `notification`.
fn payload(arena: Allocator, subscriber: Subscriber, notification: Notification) ![]const u8 {
    const badge = try arena.print("{d}", .{notification.badge});
    return std.json.Stringify.valueAlloc(arena, .{
        .web_push = 8030,
        .notification = .{
            .title = if (subscriber.details) cut(notification.title) else "jig",
            .body = if (subscriber.details) cut(notification.body) else notification.event.summary(),
            .navigate = try arena.print("{s}#{s}", .{ subscriber.page, notification.session }),
            .app_badge = badge,
        },
        .app_badge = badge,
    }, .{});
}

/// The start of `text`, at most `max_text` bytes of whole characters.
fn cut(text: []const u8) []const u8 {
    if (text.len <= max_text) return text;
    var end: usize = max_text;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn origin(arena: Allocator, url: []const u8) ![]const u8 {
    const authority = (std.mem.find(u8, url, "://") orelse return error.InvalidUri) + "://".len;
    const end = std.mem.findAnyPos(u8, url, authority, "/?#") orelse url.len;
    return arena.dupe(u8, url[0..end]);
}

fn save(self: *Subscribers, subscribers: []const Subscriber) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const secret = self.key.secret_key.toBytes();
    var key: [43]u8 = undefined;
    const text = try std.json.Stringify.valueAlloc(arena, File{
        .key = base64.Encoder.encode(&key, &secret),
        .subscribers = subscribers,
    }, .{});
    if (Io.Dir.path.dirname(self.path)) |parent| try Io.Dir.cwd().createDirPath(self.io, parent);
    var file = try Io.Dir.cwd().createFileAtomic(self.io, self.path, .{
        .permissions = .fromMode(0o600),
        .replace = true,
    });
    defer file.deinit(self.io);
    try file.file.writeStreamingAll(self.io, text);
    try file.replace(self.io);
}

fn indexOf(subscribers: []const Subscriber, endpoint: []const u8) ?usize {
    for (subscribers, 0..) |subscriber, index| {
        if (std.mem.eql(u8, subscriber.endpoint, endpoint)) return index;
    }
    return null;
}

fn isHttps(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    return std.ascii.eqlIgnoreCase(uri.scheme, "https") and uri.host != null;
}

const testing = std.testing;

const test_subscriber: Subscriber = .{
    .endpoint = "https://push.example/one",
    .p256dh = "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4",
    .auth = "BTBZMqHH6r4Tts7J_aSIgg",
    .page = "https://jig.example/?token=t",
};

const Fixture = struct {
    tmp: helpers.TempDir,
    path: []const u8,
    client: http.Client,

    fn init(self: *Fixture, io: Io) !void {
        self.tmp = try .init(io);
        errdefer self.tmp.cleanup();
        self.path = try Io.Dir.path.join(testing.allocator, &.{ self.tmp.path(), "state", "push.json" });
        self.client = .{ .allocator = testing.allocator, .io = io };
    }

    fn deinit(self: *Fixture) void {
        self.client.deinit();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

test "push subscribers: the key and the subscribers are kept in a private file" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(io);
    defer fixture.deinit();

    var first: Subscribers = try .init(testing.allocator, io, fixture.path, &fixture.client);
    defer first.deinit();
    try first.add(test_subscriber);
    var changed = test_subscriber;
    changed.details = false;
    changed.events = .{ .waiting = false, .finished = true };
    try first.add(changed);
    var other = test_subscriber;
    other.endpoint = "https://push.example/two";
    try first.add(other);
    try first.remove(other.endpoint);

    var second: Subscribers = try .init(testing.allocator, io, fixture.path, &fixture.client);
    defer second.deinit();
    try testing.expectEqualStrings(&first.publicKey(), &second.publicKey());
    try testing.expectEqual(1, second.list.inner.items.len);
    try testing.expectEqualDeep(changed, second.list.inner.items[0]);
    const stat = try Io.Dir.cwd().statFile(io, fixture.path, .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
}

test "push subscribers: a subscriber without https or with a bad key is rejected" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(io);
    defer fixture.deinit();
    var subscribers: Subscribers = try .init(testing.allocator, io, fixture.path, &fixture.client);
    defer subscribers.deinit();

    var plain = test_subscriber;
    plain.endpoint = "http://push.example/one";
    try testing.expectError(error.InvalidSubscriber, subscribers.add(plain));
    var local = test_subscriber;
    local.page = "http://127.0.0.1:7433/";
    try testing.expectError(error.InvalidSubscriber, subscribers.add(local));
    var bad = test_subscriber;
    bad.auth = "short";
    try testing.expectError(error.InvalidSubscriber, subscribers.add(bad));
    try testing.expect(subscribers.isEmpty());
}

const PushService = struct {
    server: Io.net.Server,
    io: Io,
    /// Null never answers.
    status: ?std.http.Status,
    silence: Io.Event = .unset,
    requests: [2]Received = undefined,
    count: usize = 0,

    const Received = struct {
        target: [64]u8 = undefined,
        target_len: usize = 0,
        authorized: bool = false,
        encoding: bool = false,
        ttl: bool = false,
    };

    /// Adds a subscriber for each expected request.
    fn subscribe(self: *PushService, subscribers: *Subscribers) !void {
        for ([_][]const u8{ "one", "two" }) |name| {
            var url: [64]u8 = undefined;
            var subscriber = test_subscriber;
            subscriber.endpoint = try std.mem.print(&url, "http://127.0.0.1:{d}/{s}", .{
                self.server.socket.address.getPort(),
                name,
            });
            const copy = try subscriber.dupe(testing.allocator);
            errdefer copy.deinit(testing.allocator);
            try subscribers.list.inner.append(testing.allocator, copy);
        }
    }

    fn serve(self: *PushService) void {
        while (self.count < self.requests.len) {
            const stream = self.server.accept(self.io) catch return;
            defer stream.close(self.io);
            self.answer(stream) catch |err| switch (err) {
                error.Canceled => return,
                else => std.debug.panic("push service: {t}", .{err}),
            };
        }
    }

    /// Reads the request without `std.http.Server`, which rejects the
    /// `aes128gcm` content encoding.
    fn answer(self: *PushService, stream: Io.net.Stream) !void {
        var in: [8192]u8 = undefined;
        var out: [256]u8 = undefined;
        var reader = stream.reader(self.io, &in);
        var writer = stream.writer(self.io, &out);
        const received = &self.requests[self.count];
        received.* = .{};
        var body_len: usize = 0;
        const first = try reader.interface.takeDelimiterInclusive('\n');
        var words = std.mem.tokenizeScalar(u8, first, ' ');
        try testing.expectEqualStrings("POST", words.next() orelse "");
        const target = words.next() orelse return error.InvalidRequest;
        received.target_len = target.len;
        @memcpy(received.target[0..target.len], target);
        while (true) {
            const line = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidRequest;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "authorization"))
                received.authorized = std.mem.startsWith(u8, value, "vapid t=");
            if (std.ascii.eqlIgnoreCase(name, "content-encoding"))
                received.encoding = std.mem.eql(u8, value, "aes128gcm");
            if (std.ascii.eqlIgnoreCase(name, "ttl")) received.ttl = true;
            if (std.ascii.eqlIgnoreCase(name, "content-length"))
                body_len = try std.fmt.parseInt(usize, value, 10);
        }
        try reader.interface.discardAll(body_len);
        self.count += 1;
        const status = self.status orelse return self.silence.wait(self.io);
        try writer.interface.print(
            "HTTP/1.1 {d} Status\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
            .{@backingInt(status)},
        );
        try writer.interface.flush();
    }
};

test "push subscribers: a notification goes to each one, and an expired one is removed" {
    const io = testing.io;
    for ([_]std.http.Status{ .created, .gone }) |status| {
        var fixture: Fixture = undefined;
        try fixture.init(io);
        defer fixture.deinit();
        var address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        var service: PushService = .{ .server = try address.listen(io, .{}), .io = io, .status = status };
        defer service.server.deinit(io);
        var task = try io.concurrent(PushService.serve, .{&service});
        defer task.cancel(io);

        var subscribers: Subscribers = try .init(testing.allocator, io, fixture.path, &fixture.client);
        defer subscribers.deinit();
        try service.subscribe(&subscribers);
        try subscribers.send(.{ .session = "s", .title = "t", .body = "b", .event = .failed, .badge = 1 });

        try testing.expectEqual(2, service.count);
        for (service.requests, [_][]const u8{ "/one", "/two" }) |request, target| {
            try testing.expectEqualStrings(target, request.target[0..request.target_len]);
            try testing.expect(request.authorized and request.encoding and request.ttl);
        }
        try testing.expectEqual(status == .gone, subscribers.isEmpty());
    }
}

test "push subscribers: a subscriber receives only its events" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(io);
    defer fixture.deinit();
    var address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var service: PushService = .{ .server = try address.listen(io, .{}), .io = io, .status = .created };
    defer service.server.deinit(io);
    var task = try io.concurrent(PushService.serve, .{&service});
    defer task.cancel(io);

    var subscribers: Subscribers = try .init(testing.allocator, io, fixture.path, &fixture.client);
    defer subscribers.deinit();
    try service.subscribe(&subscribers);
    subscribers.list.inner.items[1].events.finished = true;
    try subscribers.send(.{ .session = "s", .title = "t", .body = "b", .event = .finished, .badge = 0 });

    try testing.expectEqual(1, service.count);
    try testing.expectEqualStrings("/two", service.requests[0].target[0..service.requests[0].target_len]);
}

test "push subscribers: a push service that never answers does not block and keeps its subscriber" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init(io);
    defer fixture.deinit();
    var address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var service: PushService = .{ .server = try address.listen(io, .{}), .io = io, .status = null };
    defer service.server.deinit(io);
    var task = try io.concurrent(PushService.serve, .{&service});
    defer task.cancel(io);

    var subscribers: Subscribers = try .init(testing.allocator, io, fixture.path, &fixture.client);
    defer subscribers.deinit();
    subscribers.timeout = .fromMilliseconds(100);
    try service.subscribe(&subscribers);
    try subscribers.send(.{ .session = "s", .title = "t", .body = "b", .event = .failed, .badge = 1 });
    try testing.expectEqual(2, subscribers.list.inner.items.len);
}

test "push subscribers: a notification hides its details from a subscriber that turned them off" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target =
        \\"navigate":"https://jig.example/?token=t#20260102T030405-0123abcd","app_badge":"2"},"app_badge":"2"}
    ;
    const notification: Notification = .{
        .session = "20260102T030405-0123abcd",
        .title = "Rewrite the client",
        .body = "Which policy?",
        .event = .waiting,
        .badge = 2,
    };
    try testing.expectEqualStrings(
        \\{"web_push":8030,"notification":{"title":"Rewrite the client","body":"Which policy?",
    ++ target, try payload(arena, test_subscriber, notification));
    var private = test_subscriber;
    private.details = false;
    try testing.expectEqualStrings(
        \\{"web_push":8030,"notification":{"title":"jig","body":"A session needs your answer",
    ++ target, try payload(arena, private, notification));
}

test "push subscribers: a long text is cut to fit in a message" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try std.mem.concat(arena_state.allocator(), u8, &@as([2000][]const u8, @splat("\u{1F600}")));
    const json = try payload(arena_state.allocator(), test_subscriber, .{
        .session = "s",
        .title = text,
        .body = text,
        .event = .waiting,
        .badge = 0,
    });
    try testing.expect(json.len <= web_push.max_message);
    try testing.expect(std.unicode.utf8ValidateSlice(json));
}
