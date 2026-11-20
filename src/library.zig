//! The standard library of jig for Lua: files, paths, commands and hashes.

const std = @import("std");
const lua = @import("lua.zig");
const extension = @import("extension.zig");
const sandbox = @import("sandbox.zig");

const c = lua.c;
const State = lua.State;
const Host = extension.Host;

/// The functions of the `jig.fs` table.
pub const fs_functions = .{};

/// The functions of the `jig.fs.path` table.
pub const path_functions = .{
    .{ "join", pathJoin },
    .{ "resolve", pathResolve },
    .{ "relative", pathRelative },
    .{ "dirname", pathDirname },
    .{ "basename", pathBasename },
    .{ "extname", pathExtname },
    .{ "isabsolute", pathIsAbsolute },
    .{ "expand", pathExpand },
    .{ "match", pathMatch },
    .{ "home", pathHome },
    .{ "temp", pathTemp },
};

fn outOfMemory(state: State) noreturn {
    lua.raise(state, "out of memory", .{});
}

fn checkString(state: State, index: c_int) []const u8 {
    var len: usize = 0;
    return c.luaL_checklstring(state, index, &len)[0..len];
}

/// The string arguments from `first` to the last.
fn checkStrings(state: State, arena: std.mem.Allocator, first: c_int) [][]const u8 {
    const count: usize = @intCast(@max(c.lua_gettop(state) - first + 1, 0));
    const out = arena.alloc([]const u8, count) catch outOfMemory(state);
    for (out, 0..) |*item, offset| item.* = checkString(state, first + @as(c_int, @intCast(offset)));
    return out;
}

fn pathJoin(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const arena = Host.of(state).scratch.allocator();
    lua.pushString(state, std.fs.path.join(arena, checkStrings(state, arena, 1)) catch outOfMemory(state));
    return 1;
}

fn pathResolve(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.scratch.allocator();
    const given = checkStrings(state, arena, 1);
    const paths = std.mem.concat(arena, []const u8, &.{ &.{host.cwd}, given }) catch outOfMemory(state);
    lua.pushString(state, std.fs.path.resolveAlloc(arena, paths) catch outOfMemory(state));
    return 1;
}

fn pathRelative(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const relative = std.fs.path.relativeAlloc(host.scratch.allocator(), host.cwd, null, checkString(state, 1), checkString(state, 2));
    lua.pushString(state, relative catch outOfMemory(state));
    return 1;
}

fn pathDirname(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (std.fs.path.dirname(checkString(state, 1))) |dir| lua.pushString(state, dir) else c.lua_pushnil(state);
    return 1;
}

fn pathBasename(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    lua.pushString(state, std.fs.path.basename(checkString(state, 1)));
    return 1;
}

fn pathExtname(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    lua.pushString(state, std.fs.path.extension(checkString(state, 1)));
    return 1;
}

fn pathIsAbsolute(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.lua_pushboolean(state, @intFromBool(std.fs.path.isAbsolute(checkString(state, 1))));
    return 1;
}

fn pathExpand(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const path = checkString(state, 1);
    const home = homeOf(Host.of(state)) orelse path;
    if (std.mem.eql(u8, path, "~")) {
        lua.pushString(state, home);
    } else if (std.mem.startsWith(u8, path, "~/")) {
        const arena = Host.of(state).scratch.allocator();
        lua.pushString(state, std.fs.path.join(arena, &.{ home, path[2..] }) catch outOfMemory(state));
    } else {
        lua.pushString(state, path);
    }
    return 1;
}

fn pathMatch(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.lua_pushboolean(state, @intFromBool(sandbox.glob(checkString(state, 1), checkString(state, 2))));
    return 1;
}

fn pathHome(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (homeOf(Host.of(state))) |home| lua.pushString(state, home) else c.lua_pushnil(state);
    return 1;
}

fn pathTemp(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    lua.pushString(state, tempOf(Host.of(state)));
    return 1;
}

fn homeOf(host: *const Host) ?[]const u8 {
    const environ = host.environ orelse return null;
    return environ.get("HOME");
}

/// The directory for temporary files, without a `/` at its end.
fn tempOf(host: *const Host) []const u8 {
    const dir = if (host.environ) |environ| environ.get("TMPDIR") orelse "/tmp" else "/tmp";
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

const testing = std.testing;
const TestHost = extension.TestHost;

test "path functions join, split and resolve paths, and relative paths start at the working directory" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", "/home/me");
    try environ.put("TMPDIR", "/tmp/x/");
    t.host.cwd = "/work";
    t.host.environ = &environ;
    try t.loadClean(
        \\local path = jig.fs.path
        \\assert(path.join("a", "b", "c.txt") == "a/b/c.txt")
        \\assert(path.resolve("src", "../lib") == "/work/lib")
        \\assert(path.resolve("/etc", "hosts") == "/etc/hosts")
        \\assert(path.relative("/work/a/b", "/work/c") == "../../c")
        \\assert(path.relative("a", "b") == "../b")
        \\assert(path.dirname("/a/b.txt") == "/a")
        \\assert(path.dirname("b.txt") == nil)
        \\assert(path.basename("/a/b.txt") == "b.txt")
        \\assert(path.extname("/a/b.tar.gz") == ".gz")
        \\assert(path.extname("Makefile") == "")
        \\assert(path.isabsolute("/a") and not path.isabsolute("a"))
        \\assert(path.expand("~/notes") == "/home/me/notes")
        \\assert(path.expand("~") == "/home/me")
        \\assert(path.expand("a/~") == "a/~")
        \\assert(path.home() == "/home/me")
        \\assert(path.temp() == "/tmp/x")
        \\assert(path.match("src/*.zig", "src/main.zig"))
        \\assert(not path.match("src/*.zig", "src/a/main.zig"))
        \\assert(path.match("src/**.zig", "src/a/main.zig"))
        \\assert(path.match("?.txt", "a.txt") and not path.match("?.txt", "ab.txt"))
    );
}
