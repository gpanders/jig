const std = @import("std");
const Io = std.Io;

const catches = @import("catches.zig");
const comments = @import("comments.zig");
const cwd = @import("cwd.zig");
const debug_prints = @import("debug_prints.zig");
const errdefers = @import("errdefers.zig");
const Finding = @import("Finding.zig");
const ignores = @import("ignores.zig");
const imports = @import("imports.zig");
const locks = @import("locks.zig");
const paths = @import("paths.zig");
const platform = @import("platform.zig");
const policies = @import("policies.zig");
const temp_dirs = @import("temp_dirs.zig");
const test_io = @import("test_io.zig");
const tripwires = @import("tripwires.zig");
const unwraps = @import("unwraps.zig");
const words = @import("words.zig");

const checkers = .{
    imports,
    comments,
    words,
    catches,
    paths,
    platform,
    cwd,
    debug_prints,
    test_io,
    temp_dirs,
    tripwires,
    ignores,
    unwraps,
    locks,
    errdefers,
    policies,
};

const Config = config: {
    var names: [checkers.len][]const u8 = undefined;
    var types: [checkers.len]type = undefined;
    for (checkers, &names, &types) |checker, *name, *Type| {
        name.* = checker.name;
        Type.* = checker.Config;
    }
    break :config @Struct(.auto, null, &names, &types, &@splat(.{}));
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) fatal("usage: lint CONFIG", .{});
    const source = Io.Dir.cwd().readFileAllocOptions(io, argv[1], arena, .limited(1 << 20), .of(u8), 0) catch |err|
        fatal("{s}: {t}", .{ argv[1], err });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromSlice(Config, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            diagnostics.log(argv[1]);
            std.process.exit(2);
        },
    };

    var findings: std.ArrayList(Finding) = .empty;
    inline for (checkers) |checker| {
        checker.check(arena, io, @field(config, checker.name), &findings) catch |err|
            fatal("{s}: {t}", .{ checker.name, err });
    }

    std.mem.sort(Finding, findings.items, {}, Finding.lessThan);
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writer(io, &buffer);
    for (findings.items) |finding| try stderr.interface.print("{f}\n", .{finding});
    try stderr.interface.flush();
    if (findings.items.len > 0) std.process.exit(1);
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.log.err(format, args);
    std.process.exit(2);
}

test {
    inline for (checkers) |checker| _ = checker;
}
