//! The standard library of jig for Lua: files, paths, commands and hashes.

const std = @import("std");
const lua = @import("lua.zig");
const extension = @import("extension.zig");
const sandbox = @import("sandbox.zig");
const tools = @import("tools.zig");

const c = lua.c;
const State = lua.State;
const Host = extension.Host;

/// The most bytes that a read gives.
pub const max_read = 64 * 1024 * 1024;

/// The functions of the `jig.fs` table.
pub const fs_functions = .{
    .{ "read", fsRead },
    .{ "lines", fsLines },
    .{ "write", fsWrite },
    .{ "stat", fsStat },
    .{ "lstat", fsLstat },
    .{ "list", fsList },
    .{ "realpath", fsRealpath },
    .{ "mkdir", fsMkdir },
    .{ "remove", fsRemove },
    .{ "rename", fsRename },
    .{ "tempdir", fsTempdir },
};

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

const Dir = std.Io.Dir;
const Permissions = std.Io.File.Permissions;

/// `path` from the working directory of the session.
fn fromCwd(state: State, path: []const u8) []const u8 {
    const host = Host.of(state);
    if (std.fs.path.isAbsolute(path) or host.cwd.len == 0) return path;
    return std.fs.path.join(host.scratch.allocator(), &.{ host.cwd, path }) catch outOfMemory(state);
}

/// Returns `nil, "<subject>: <reason>"`, where the reason is the name of `err` in words.
fn fail(state: State, subject: []const u8, err: anyerror) c_int {
    const name = @errorName(err);
    var reason: std.ArrayList(u8) = .empty;
    const arena = Host.of(state).scratch.allocator();
    for (name, 0..) |char, index| {
        if (index > 0 and std.ascii.isUpper(char)) reason.append(arena, ' ') catch outOfMemory(state);
        reason.append(arena, std.ascii.toLower(char)) catch outOfMemory(state);
    }
    return failWith(state, subject, reason.items);
}

fn failWith(state: State, subject: []const u8, reason: []const u8) c_int {
    c.lua_pushnil(state);
    const text = std.fmt.allocPrint(Host.of(state).scratch.allocator(), "{s}: {s}", .{ subject, reason });
    lua.pushString(state, text catch outOfMemory(state));
    return 2;
}

/// The field `name` of the table of options at `index`, when there is one.
fn option(state: State, index: c_int, name: [:0]const u8) c_int {
    if (c.lua_type(state, index) <= c.LUA_TNIL) {
        c.lua_pushnil(state);
    } else {
        c.luaL_checktype(state, index, c.LUA_TTABLE);
        _ = c.lua_getfield(state, index, name);
    }
    return c.lua_gettop(state);
}

fn flag(state: State, index: c_int, name: [:0]const u8) bool {
    const at = option(state, index, name);
    defer c.lua_settop(state, at - 1);
    return c.lua_toboolean(state, at) != 0;
}

fn permissionsOf(mode: anytype, default: Permissions) Permissions {
    return if (@hasDecl(Permissions, "fromMode")) .fromMode(@intCast(mode)) else default;
}

fn typeName(kind: std.Io.File.Kind) []const u8 {
    return switch (kind) {
        .file => "file",
        .directory => "directory",
        .sym_link => "symlink",
        else => "other",
    };
}

fn fsRead(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const path = checkString(state, 1);
    const limit = host.read_limit;
    const text = Dir.cwd().readFileAlloc(host.io, fromCwd(state, path), host.scratch.allocator(), .limited(limit)) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.StreamTooLong => {
            const size = tools.sizeText(host.scratch.allocator(), limit) catch outOfMemory(state);
            const reason = std.fmt.allocPrint(host.scratch.allocator(), "larger than {s}", .{size}) catch outOfMemory(state);
            return failWith(state, path, reason);
        },
        else => return fail(state, path, err),
    };
    lua.pushString(state, text);
    return 1;
}

/// The name of the metatable of a file that `lines` reads.
const lines_meta = "jig.fs.lines";

/// A file that `lines` reads, which closes when the loop ends.
const LineFile = struct {
    io: std.Io,
    file: ?std.Io.File,
    reader: std.Io.File.Reader,
    buffer: [4096]u8,
};

fn fsLines(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const path = checkString(state, 1);
    const file = Dir.cwd().openFile(host.io, fromCwd(state, path), .{}) catch |err| return fail(state, path, err);
    const lines: *LineFile = @ptrCast(@alignCast(c.lua_newuserdatauv(state, @sizeOf(LineFile), 0)));
    lines.* = .{ .io = host.io, .file = file, .reader = undefined, .buffer = undefined };
    lines.reader = file.readerStreaming(host.io, &lines.buffer);
    if (c.luaL_newmetatable(state, lines_meta) != 0) {
        c.lua_pushcclosure(state, closeLines, 0);
        c.lua_setfield(state, -2, "__close");
        c.lua_pushcclosure(state, closeLines, 0);
        c.lua_setfield(state, -2, "__gc");
    }
    _ = c.lua_setmetatable(state, -2);
    // The iterator, then the state and the control of the loop, then the file to close.
    c.lua_pushlightuserdata(state, host);
    c.lua_pushvalue(state, -2);
    c.lua_pushvalue(state, 1);
    c.lua_pushcclosure(state, nextLine, 3);
    c.lua_pushnil(state);
    c.lua_pushnil(state);
    c.lua_rotate(state, -4, -1);
    return 4;
}

fn nextLine(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const lines: *LineFile = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(2)).?));
    const path = lua.string(state, c.lua_upvalueindex(3)) orelse "";
    if (lines.file == null) return 0;
    var line: std.Io.Writer.Allocating = .init(host.scratch.allocator());
    const reader = &lines.reader.interface;
    const size = reader.streamDelimiterLimit(&line.writer, '\n', .limited(host.read_limit)) catch |err| switch (err) {
        error.WriteFailed => outOfMemory(state),
        error.StreamTooLong => {
            const limit = tools.sizeText(host.scratch.allocator(), host.read_limit) catch outOfMemory(state);
            lua.raise(state, "{s}: a line is longer than {s}", .{ path, limit });
        },
        error.ReadFailed => lua.raise(state, "{s}: cannot read", .{path}),
    };
    _ = reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => if (size == 0) return 0,
        error.ReadFailed => lua.raise(state, "{s}: cannot read", .{path}),
    };
    lua.pushString(state, line.written());
    return 1;
}

fn closeLines(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const lines: *LineFile = @ptrCast(@alignCast(c.luaL_checkudata(state, 1, lines_meta)));
    if (lines.file) |file| file.close(lines.io);
    lines.file = null;
    return 0;
}

fn fsWrite(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const io = Host.of(state).io;
    const path = checkString(state, 1);
    const text = checkString(state, 2);
    const append = flag(state, 3, "append");
    const exclusive = flag(state, 3, "exclusive");
    const at = option(state, 3, "mode");
    const permissions: Permissions = if (c.lua_type(state, at) <= c.LUA_TNIL)
        .default_file
    else
        permissionsOf(c.luaL_checkinteger(state, at), .default_file);
    c.lua_settop(state, at - 1);
    const file = Dir.cwd().createFile(io, fromCwd(state, path), .{
        .truncate = !append,
        .exclusive = exclusive,
        .permissions = permissions,
    }) catch |err| return fail(state, path, err);
    defer file.close(io);
    const offset = if (append) file.length(io) catch |err| return fail(state, path, err) else 0;
    file.writePositionalAll(io, text, offset) catch |err| return fail(state, path, err);
    c.lua_pushboolean(state, 1);
    return 1;
}

fn statOf(state: State, follow: bool) c_int {
    const path = checkString(state, 1);
    const found = Dir.cwd().statFile(Host.of(state).io, fromCwd(state, path), .{ .follow_symlinks = follow }) catch |err| switch (err) {
        error.FileNotFound => {
            c.lua_pushnil(state);
            return 1;
        },
        else => return fail(state, path, err),
    };
    c.lua_createtable(state, 0, 3);
    lua.pushString(state, typeName(found.kind));
    c.lua_setfield(state, -2, "type");
    c.lua_pushinteger(state, @intCast(found.size));
    c.lua_setfield(state, -2, "size");
    const seconds = @as(f64, @floatFromInt(found.mtime.toNanoseconds())) / std.time.ns_per_s;
    c.lua_pushnumber(state, seconds);
    c.lua_setfield(state, -2, "mtime");
    return 1;
}

fn fsStat(state_or_null: ?State) callconv(.c) c_int {
    return statOf(state_or_null.?, true);
}

fn fsLstat(state_or_null: ?State) callconv(.c) c_int {
    return statOf(state_or_null.?, false);
}

const Entry = struct { name: []const u8, kind: std.Io.File.Kind };

fn byName(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn fsList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.scratch.allocator();
    const path = checkString(state, 1);
    var dir = Dir.cwd().openDir(host.io, fromCwd(state, path), .{ .iterate = true }) catch |err| return fail(state, path, err);
    defer dir.close(host.io);
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(host.io) catch |err| return fail(state, path, err)) |entry| {
        const name = arena.dupe(u8, entry.name) catch outOfMemory(state);
        entries.append(arena, .{ .name = name, .kind = entry.kind }) catch outOfMemory(state);
    }
    std.sort.heap(Entry, entries.items, {}, byName);
    c.lua_createtable(state, @intCast(entries.items.len), 0);
    for (entries.items, 1..) |entry, index| {
        c.lua_createtable(state, 0, 2);
        lua.pushString(state, entry.name);
        c.lua_setfield(state, -2, "name");
        lua.pushString(state, typeName(entry.kind));
        c.lua_setfield(state, -2, "type");
        c.lua_rawseti(state, -2, @intCast(index));
    }
    return 1;
}

fn fsRealpath(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const path = checkString(state, 1);
    const real = Dir.cwd().realPathFileAlloc(host.io, fromCwd(state, path), host.scratch.allocator()) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        else => return fail(state, path, err),
    };
    lua.pushString(state, real);
    return 1;
}

fn fsMkdir(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const io = Host.of(state).io;
    const path = checkString(state, 1);
    const full = fromCwd(state, path);
    if (flag(state, 2, "parents")) {
        Dir.cwd().createDirPath(io, full) catch |err| return fail(state, path, err);
    } else {
        Dir.cwd().createDir(io, full, .default_dir) catch |err| return fail(state, path, err);
    }
    c.lua_pushboolean(state, 1);
    return 1;
}

fn fsRemove(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const io = Host.of(state).io;
    const path = checkString(state, 1);
    const full = fromCwd(state, path);
    if (flag(state, 2, "recursive")) {
        Dir.cwd().deleteTree(io, full) catch |err| return fail(state, path, err);
    } else {
        const found = Dir.cwd().statFile(io, full, .{ .follow_symlinks = false }) catch |err| return fail(state, path, err);
        if (found.kind == .directory) {
            Dir.cwd().deleteDir(io, full) catch |err| return fail(state, path, err);
        } else {
            Dir.cwd().deleteFile(io, full) catch |err| return fail(state, path, err);
        }
    }
    c.lua_pushboolean(state, 1);
    return 1;
}

fn fsRename(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const from = checkString(state, 1);
    const to = checkString(state, 2);
    const cwd = Dir.cwd();
    cwd.rename(fromCwd(state, from), cwd, fromCwd(state, to), Host.of(state).io) catch |err| return fail(state, from, err);
    c.lua_pushboolean(state, 1);
    return 1;
}

fn fsTempdir(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const prefix = if (c.lua_type(state, 1) <= c.LUA_TNIL) "jig-" else checkString(state, 1);
    const base = tempOf(host);
    for (0..16) |_| {
        var bytes: [8]u8 = undefined;
        host.io.random(&bytes);
        const path = std.fmt.allocPrint(host.scratch.allocator(), "{s}/{s}{x}", .{ base, prefix, bytes }) catch outOfMemory(state);
        Dir.cwd().createDir(host.io, path, permissionsOf(0o700, .default_dir)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return fail(state, path, err),
        };
        lua.pushString(state, path);
        return 1;
    }
    return failWith(state, base, "no free name for a directory");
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

test "file functions read, write, list and remove files, and give errors as values" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    t.host.cwd = t.dir.root;
    _ = try t.dir.write("a.txt", "");
    try t.dir.tmp.dir.symLink(testing.io, "a.txt", "link", .{});
    try t.loadClean(
        \\local fs, path = jig.fs, jig.fs.path
        \\assert(fs.write("a.txt", "one\n") == true)
        \\assert(fs.write("a.txt", "two\n", { append = true }))
        \\assert(fs.read("a.txt") == "one\ntwo\n")
        \\local ok, err = fs.write("a.txt", "x", { exclusive = true })
        \\assert(ok == nil and err == "a.txt: path already exists", err)
        \\assert(fs.write("m.txt", "", { mode = tonumber("600", 8) }))
        \\ok, err = fs.read("none.txt")
        \\assert(ok == nil and err == "none.txt: file not found", err)
        \\
        \\local info = fs.stat("a.txt")
        \\assert(info.type == "file" and info.size == 8 and info.mtime > 0)
        \\ok, err = fs.stat("none.txt")
        \\assert(ok == nil and err == nil)
        \\assert(fs.stat("link").type == "file" and fs.lstat("link").type == "symlink")
        \\assert(fs.realpath("link") == fs.realpath("a.txt") and path.isabsolute(fs.realpath("a.txt")))
        \\
        \\assert(fs.mkdir("d/e", { parents = true }))
        \\ok, err = fs.mkdir("x/y")
        \\assert(ok == nil and err == "x/y: file not found", err)
        \\assert(fs.write("d/b.txt", "") and fs.write("d/a.txt", ""))
        \\local entries = fs.list("d")
        \\assert(#entries == 3, #entries)
        \\assert(entries[1].name == "a.txt" and entries[1].type == "file")
        \\assert(entries[2].name == "b.txt" and entries[3].name == "e" and entries[3].type == "directory")
        \\
        \\ok, err = fs.remove("d")
        \\assert(ok == nil and err == "d: dir not empty", err)
        \\assert(fs.remove("d", { recursive = true }) and fs.stat("d") == nil)
        \\assert(fs.write("r1", "r") and fs.rename("r1", "r2") and fs.read("r2") == "r" and fs.stat("r1") == nil)
        \\
        \\local temp = fs.tempdir("jig-test-")
        \\assert(fs.stat(temp).type == "directory" and path.basename(temp):match("^jig%-test%-"), temp)
        \\assert(fs.remove(temp))
    );
    const mode = (try t.dir.tmp.dir.statFile(testing.io, "m.txt", .{})).permissions.toMode();
    try testing.expectEqual(0o600, mode & 0o777);

    t.host.read_limit = 4;
    try t.loadClean(
        \\local ok, err = jig.fs.read("a.txt")
        \\assert(ok == nil and err == "a.txt: larger than 4 bytes", err)
    );
}

test "lines gives the lines of a file and closes it when the loop ends" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    t.host.cwd = t.dir.root;
    _ = try t.dir.write("three.txt", "a\n\nc\n");
    _ = try t.dir.write("open.txt", "a\nb");
    try t.loadClean(
        \\local fs = jig.fs
        \\local got = {}
        \\for line in fs.lines("three.txt") do got[#got + 1] = line end
        \\assert(table.concat(got, "|") == "a||c", table.concat(got, "|"))
        \\got = {}
        \\for line in fs.lines("open.txt") do got[#got + 1] = line end
        \\assert(table.concat(got, "|") == "a|b", table.concat(got, "|"))
        \\collectgarbage("stop")
        \\for _ = 1, 1000 do
        \\  for _ in fs.lines("three.txt") do break end
        \\end
        \\collectgarbage("restart")
        \\assert(fs.remove("three.txt"))
        \\local ok, err = fs.lines("none.txt")
        \\assert(ok == nil and err == "none.txt: file not found", err)
    );
    t.host.read_limit = 1;
    try t.loadClean(
        \\local ok, err = pcall(function() for _ in jig.fs.lines("open.txt") do end end)
        \\assert(not ok and err:match("open.txt: a line is longer than 1 bytes"), err)
    );
}
