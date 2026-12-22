//! A simulated world for tests: virtual time, a disk, and a network of nodes.

const std = @import("std");
const net = std.Io.net;
const testing = std.testing;

const mar = @import("marionette");
const test_options = @import("test_options");

const Signals = @import("../base/Signals.zig");
const helpers = @import("../testing.zig");

const Sim = @This();

world: mar.World,
simulation: mar.Sim,

/// The seed that `-Dsim-seed` selects, 0 by default.
pub const first_seed: u64 = test_options.sim_seed;

const tick_ns = std.time.ns_per_ms;
const simulate_options: mar.World.SimulateOptions = .{ .network = .{ .nodes = 1 } };

pub const Options = struct {
    seed: u64 = 0,
    /// Supplies each scheduling, fault and random choice in place of the
    /// seed, as `fuzzDecisions` does from fuzz input.
    decisions: ?mar.World.DecisionSource = null,
};

/// Draws each choice of a world from fuzz input, so the fuzzer steers the
/// order in which tasks run. `smith` must outlive the world.
pub const fuzzDecisions = mar.testing.fuzzDecisions;

/// Starts the world. Its clocks start at a fixed time and advance in steps of 1 ms.
pub fn init(self: *Sim, options: Options) !void {
    self.world = try .init(std.heap.smp_allocator, .{
        .seed = options.seed,
        .tick_ns = tick_ns,
        .decision_source = options.decisions,
    });
    errdefer self.world.deinit();
    self.simulation = try self.world.simulate(simulate_options);
}

pub fn deinit(self: *Sim) void {
    self.world.deinit();
    self.* = undefined;
}

/// The `Io` of `node`.
pub fn io(self: *Sim, node: mar.NodeId) !std.Io {
    return (try self.simulation.envForNode(node)).io();
}

/// A world like `init` starts for each seed that the build options
/// `-Dsim-seed` (the first seed, 0 by default) and `-Dsim-seeds` (the number
/// of seeds, 1 by default) select, one after another:
///
///     var seeds = Sim.seeds();
///     defer seeds.deinit();
///     while (try seeds.next()) |sim| { ... }
pub fn seeds() mar.testing.Seeds {
    return .init(.{
        .allocator = std.heap.smp_allocator,
        .first_seed = first_seed,
        .count = test_options.sim_seeds,
        .world = .{ .tick_ns = tick_ns },
        .simulate = simulate_options,
    });
}

/// A Zig function that runs as a simulated child process.
pub const Program = mar.process.Program;

/// Signals for the simulated children of node 0 of `simulation`.
pub fn signals(simulation: *const mar.Sim) Signals {
    return .{ .ptr = @constCast(simulation), .send_fn = sendSimulated };
}

fn sendSimulated(ptr: ?*anyopaque, target: Signals.Target, signal: Signals.Signal) Signals.Error!void {
    const simulation: *const mar.Sim = @ptrCast(@alignCast(ptr));
    const which: mar.process.Signal = switch (signal) {
        .hup => .hup,
        .int => .int,
        .term => .term,
        .kill => .kill,
    };
    const selected: mar.process.SignalTarget = switch (target) {
        .process => |pid| .{ .process = pid },
        .group => |pid| .{ .group = pid },
    };
    simulation.signal(0, selected, which) catch |err| return switch (err) {
        error.ProcessNotFound => error.ProcessNotFound,
        error.InvalidNode => error.Unexpected,
    };
}

/// A peer check that admits every client. A simulated socket has no peer
/// credentials, and every simulated client runs as the user of the test.
pub fn admitsAny(_: net.Socket.Handle) bool {
    return true;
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
/// simulated world for each seed of `seeds`.
pub fn onRealAndSimulated(real: std.Io, check: fn (std.Io, []const u8) anyerror!void) !void {
    var tmp: helpers.TempDir = try .init(real);
    defer tmp.cleanup();
    try check(real, tmp.path());

    var cases = seeds();
    defer cases.deinit();
    while (try cases.next()) |sim| {
        const io_ = try sim.io(0);
        try std.Io.Dir.cwd().createDirPath(io_, "run");
        try check(io_, "run");
    }
}

fn sleepMain(context: *Program.Context) u8 {
    context.io.sleep(.fromSeconds(30), .awake) catch return 1;
    return 0;
}

const sleep_program: Program = .{ .name = "sleep", .main = sleepMain };

fn checkTermEndsGroup(io_: std.Io, sender: Signals) !void {
    var child = try std.process.spawn(io_, .{
        .argv = &.{ "sleep", "30" },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const id = child.id orelse return error.TestUnexpectedResult;
    try sender.send(.{ .group = id }, .term);
    try testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try child.wait(io_));
    try testing.expectError(error.ProcessNotFound, sender.send(.{ .process = id }, .term));
}

test "a term signal to a child's group ends it, and a reaped child is not found" {
    try checkTermEndsGroup(testing.io, .os);
    var cases = seeds();
    defer cases.deinit();
    while (try cases.next()) |sim| {
        sim.sim.installPrograms(&.{sleep_program});
        try checkTermEndsGroup(try sim.io(0), signals(&sim.sim));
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
