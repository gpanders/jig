//! A simulated world for tests: virtual time, a disk, and a network of nodes
//! that share the disk. A Unix socket is a simulated TCP connection that its
//! path names, so code that listens and connects by path runs unchanged.
//! Unlike a real Unix socket, a write to a peer that closed fails only after
//! the simulated TCP FIN_WAIT_2 timeout of 60 s.

const Sim = @This();

const std = @import("std");
const net = std.Io.net;
const testing = std.testing;

const mar = @import("marionette");

const helpers = @import("../testing.zig");
const test_options = @import("test_options");

seed: u64,
world: mar.World,
simulation: mar.Sim,
nodes: []Node,
/// The listener that each Unix socket path names.
sockets: std.StringHashMapUnmanaged(Listener) = .empty,
next_port: u16 = first_port,

const first_port = 10_000;

pub const Options = struct {
    seed: u64 = 0,
    nodes: mar.NodeId = 1,
};

/// One node of the world. Its `Io` passes every operation to the node's
/// simulated `Io`.
const Node = struct {
    sim: *Sim,
    id: mar.NodeId,
    inner: std.Io,
};

const Listener = struct {
    node: mar.NodeId,
    port: u16,
};

/// Starts the world. Its clocks start at a fixed time and advance in steps of 1 ms.
pub fn init(self: *Sim, options: Options) !void {
    const gpa = std.heap.smp_allocator;
    self.* = .{ .seed = options.seed, .world = undefined, .simulation = undefined, .nodes = &.{} };
    self.world = try .init(gpa, .{ .seed = options.seed, .tick_ns = std.time.ns_per_ms });
    errdefer self.world.deinit();
    self.simulation = try self.world.simulate(.{ .network = .{ .nodes = options.nodes } });
    self.nodes = try gpa.alloc(Node, options.nodes);
    errdefer gpa.free(self.nodes);
    for (self.nodes, 0..) |*node, id| {
        const node_id: mar.NodeId = @intCast(id);
        node.* = .{ .sim = self, .id = node_id, .inner = (try self.simulation.envForNode(node_id)).io() };
    }
}

pub fn deinit(self: *Sim) void {
    const gpa = std.heap.smp_allocator;
    var keys = self.sockets.keyIterator();
    while (keys.next()) |key| gpa.free(key.*);
    self.sockets.deinit(gpa);
    gpa.free(self.nodes);
    self.world.deinit();
    self.* = undefined;
}

/// A world for each seed that the build options `-Dsim-seed` (the first
/// seed, 0 by default) and `-Dsim-seeds` (the number of seeds, 1 by default)
/// select, one after another:
///
///     var seeds: Sim.Seeds = .selected;
///     defer seeds.deinit();
///     while (try seeds.next()) |sim| { ... }
pub const Seeds = struct {
    next_seed: u64,
    end: u64,
    sim: Sim = undefined,
    running: bool = false,

    pub const selected: Seeds = .{
        .next_seed = test_options.sim_seed,
        .end = test_options.sim_seed + test_options.sim_seeds,
    };

    /// Ends the world of the previous seed and starts the world of the next
    /// seed. Returns null after the last seed.
    pub fn next(self: *Seeds) !?*Sim {
        if (self.running) {
            self.running = false;
            self.sim.deinit();
        }
        if (self.next_seed == self.end) return null;
        try self.sim.init(.{ .seed = self.next_seed });
        self.next_seed += 1;
        self.running = true;
        return &self.sim;
    }

    /// Ends the world of the current seed. A world is still running only
    /// when the loop ended early on an error, so `deinit` prints its seed.
    pub fn deinit(self: *Seeds) void {
        if (self.running) {
            std.debug.print("failed with -Dsim-seed={d}\n", .{self.sim.seed});
            self.sim.deinit();
        }
        self.* = undefined;
    }
};

/// A peer check that admits every client. A simulated socket has no peer
/// credentials, and every simulated client runs as the user of the test.
pub fn admitsAny(_: net.Socket.Handle) bool {
    return true;
}

/// The `Io` of `node`.
pub fn io(self: *Sim, node: mar.NodeId) std.Io {
    return .{ .userdata = &self.nodes[node], .vtable = &vtable };
}

const vtable: std.Io.VTable = table: {
    var table: std.Io.VTable = undefined;
    for (@typeInfo(std.Io.VTable).@"struct".field_names) |name| {
        @field(table, name) = forward(name);
    }
    table.netListenUnix = listenUnix;
    table.netConnectUnix = connectUnix;
    break :table table;
};

/// Creates a file at the path, as a bound socket does, and listens on a
/// simulated TCP port that the path then names.
fn listenUnix(
    userdata: ?*anyopaque,
    address: *const net.UnixAddress,
    options: net.UnixAddress.ListenOptions,
) net.UnixAddress.ListenError!net.Socket.Handle {
    const node: *Node = @ptrCast(@alignCast(userdata));
    const sim = node.sim;
    const inner = node.inner;
    const gpa = std.heap.smp_allocator;
    const cwd = std.Io.Dir.cwd();
    const file = cwd.createFile(inner, address.path, .{ .exclusive = true }) catch |err| return switch (err) {
        error.PathAlreadyExists => error.AddressInUse,
        error.FileNotFound => error.FileNotFound,
        error.NotDir => error.NotDir,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
    file.close(inner);

    const entry = sim.sockets.getOrPut(gpa, address.path) catch return error.SystemResources;
    if (!entry.found_existing) {
        entry.key_ptr.* = gpa.dupe(u8, address.path) catch {
            sim.sockets.removeByPtr(entry.key_ptr);
            return error.SystemResources;
        };
    }
    const port = sim.next_port;
    sim.next_port += 1;
    entry.value_ptr.* = .{ .node = node.id, .port = port };
    const ip = mar.AnyNetworkControl.hostIp4(node.id, port);
    const server = ip.listen(inner, .{ .kernel_backlog = options.kernel_backlog }) catch |err| return switch (err) {
        error.AddressInUse => error.AddressInUse,
        error.SystemResources => error.SystemResources,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
    return server.socket.handle;
}

/// Connects to the listener that the path names. A path with no file fails
/// with `FileNotFound`, and a file with no listener behind it fails with
/// `ConnectionRefused`, as a stale socket does.
fn connectUnix(userdata: ?*anyopaque, address: *const net.UnixAddress) net.UnixAddress.ConnectError!net.Socket.Handle {
    const node: *Node = @ptrCast(@alignCast(userdata));
    const inner = node.inner;
    std.Io.Dir.cwd().access(inner, address.path, .{}) catch |err| return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.SystemResources => error.SystemResources,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
    const listener = node.sim.sockets.get(address.path) orelse return error.ConnectionRefused;
    const ip = mar.AnyNetworkControl.hostIp4(listener.node, listener.port);
    const stream = ip.connect(inner, .{ .mode = .stream }) catch |err| return switch (err) {
        error.ConnectionRefused => error.ConnectionRefused,
        error.SystemResources => error.SystemResources,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
    return stream.socket.handle;
}

/// A vtable function that calls the node's simulated `Io`.
fn forward(comptime name: []const u8) @FieldType(std.Io.VTable, name) {
    const info = @typeInfo(@typeInfo(@FieldType(std.Io.VTable, name)).pointer.child).@"fn";
    const return_type = info.return_type.?;
    const params = info.param_types;
    const Call = struct {
        fn call(userdata: ?*anyopaque, args: anytype) return_type {
            const node: *Node = @ptrCast(@alignCast(userdata));
            const inner = node.inner;
            return @call(.auto, @field(inner.vtable, name), .{inner.userdata} ++ args);
        }
    };
    return switch (params.len) {
        1 => struct {
            fn f(u: ?*anyopaque) return_type {
                return Call.call(u, .{});
            }
        }.f,
        2 => struct {
            fn f(u: ?*anyopaque, a: params[1].?) return_type {
                return Call.call(u, .{a});
            }
        }.f,
        3 => struct {
            fn f(u: ?*anyopaque, a: params[1].?, b: params[2].?) return_type {
                return Call.call(u, .{ a, b });
            }
        }.f,
        4 => struct {
            fn f(u: ?*anyopaque, a: params[1].?, b: params[2].?, c: params[3].?) return_type {
                return Call.call(u, .{ a, b, c });
            }
        }.f,
        5 => struct {
            fn f(u: ?*anyopaque, a: params[1].?, b: params[2].?, c: params[3].?, d: params[4].?) return_type {
                return Call.call(u, .{ a, b, c, d });
            }
        }.f,
        6 => struct {
            fn f(
                u: ?*anyopaque,
                a: params[1].?,
                b: params[2].?,
                c: params[3].?,
                d: params[4].?,
                e: params[5].?,
            ) return_type {
                return Call.call(u, .{ a, b, c, d, e });
            }
        }.f,
        7 => struct {
            fn f(
                u: ?*anyopaque,
                a: params[1].?,
                b: params[2].?,
                c: params[3].?,
                d: params[4].?,
                e: params[5].?,
                g: params[6].?,
            ) return_type {
                return Call.call(u, .{ a, b, c, d, e, g });
            }
        }.f,
        else => @compileError("no forwarder for " ++ name),
    };
}

fn sendLine(io_: std.Io, stream: net.Stream, line: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var writer = stream.writer(io_, &buffer);
    try writer.interface.writeAll(line);
    try writer.interface.flush();
}

fn expectLine(io_: std.Io, stream: net.Stream, line: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var reader = stream.reader(io_, &buffer);
    try testing.expectEqualStrings(line, try reader.interface.takeDelimiterInclusive('\n'));
}

fn socketPath(buffer: []u8, dir: []const u8) !net.UnixAddress {
    return net.UnixAddress.init(try std.mem.print(buffer, "{s}/sock", .{dir}));
}

fn checkRoundTrip(io_: std.Io, dir: []const u8) !void {
    var buffer: [net.UnixAddress.max_len]u8 = undefined;
    const address = try socketPath(&buffer, dir);
    var server = try address.listen(io_, .{});
    defer server.deinit(io_);
    const client = try address.connect(io_);
    defer client.close(io_);
    const accepted = try server.accept(io_);
    defer accepted.close(io_);

    try sendLine(io_, client, "ping\n");
    try expectLine(io_, accepted, "ping\n");
    try sendLine(io_, accepted, "pong\n");
    try expectLine(io_, client, "pong\n");
}

fn checkRefusals(io_: std.Io, dir: []const u8) !void {
    var buffer: [net.UnixAddress.max_len]u8 = undefined;
    const address = try socketPath(&buffer, dir);
    try testing.expectError(error.FileNotFound, address.connect(io_));

    var server = try address.listen(io_, .{});
    server.deinit(io_);
    try testing.expectError(error.ConnectionRefused, address.connect(io_));
    try testing.expectError(error.AddressInUse, address.listen(io_, .{}));
}

fn checkClosedPeer(io_: std.Io, dir: []const u8) !void {
    var buffer: [net.UnixAddress.max_len]u8 = undefined;
    const address = try socketPath(&buffer, dir);
    var server = try address.listen(io_, .{});
    defer server.deinit(io_);
    const client = try address.connect(io_);
    defer client.close(io_);
    const accepted = try server.accept(io_);
    accepted.close(io_);

    var write_buffer: [64]u8 = undefined;
    var writer = client.writer(io_, &write_buffer);
    for (0..1000) |_| {
        writer.interface.writeAll("line\n") catch break;
        writer.interface.flush() catch break;
        try io_.sleep(.fromSeconds(1), .awake);
    } else return error.TestUnexpectedResult;
}

/// Runs `check` in a temporary directory on `real` and in a directory of a
/// simulated world for each seed of `Seeds.selected`.
pub fn onRealAndSimulated(real: std.Io, check: fn (std.Io, []const u8) anyerror!void) !void {
    var tmp = try helpers.TempDir.init(real);
    defer tmp.cleanup();
    try check(real, tmp.path());

    var seeds: Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        try std.Io.Dir.cwd().createDirPath(sim.io(0), "run");
        try check(sim.io(0), "run");
    }
}

test "a Unix socket carries bytes both ways" {
    try onRealAndSimulated(testing.io, checkRoundTrip);
}

test "a Unix socket path with no listener refuses connections and stays in use" {
    try onRealAndSimulated(testing.io, checkRefusals);
}

test "a write to a Unix socket whose peer closed fails" {
    try onRealAndSimulated(testing.io, checkClosedPeer);
}

test "the seeds start one world after another, one for each seed" {
    var seeds: Seeds = .{ .next_seed = 5, .end = 8 };
    defer seeds.deinit();
    var seen: [4]u64 = undefined;
    var count: usize = 0;
    while (try seeds.next()) |sim| {
        const file = try std.Io.Dir.cwd().createFile(sim.io(0), "f", .{ .exclusive = true });
        file.close(sim.io(0));
        seen[count] = sim.seed;
        count += 1;
    }
    try testing.expectEqualSlices(u64, &.{ 5, 6, 7 }, seen[0..count]);
}
