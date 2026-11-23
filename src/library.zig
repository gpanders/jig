//! The standard library of jig for Lua: files, paths, commands and hashes.

const std = @import("std");
const builtin = @import("builtin");
const lua = @import("lua.zig");
const extension = @import("extension.zig");
const LuaActor = @import("LuaActor.zig");
const sandbox = @import("sandbox.zig");
const tools = @import("tools.zig");
const Abort = @import("abort.zig").Abort;

const c = lua.c;
const State = lua.State;
const Host = extension.Host;

/// The most bytes that a read gives.
pub const max_read = 64 * 1024 * 1024;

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

pub const process_functions = .{
    .{ "run", processRun },
};

pub const crypto_functions = .{
    .{ "randomuuid", cryptoRandomUuid },
    .{ "randombytes", cryptoRandomBytes },
    .{ "sha256", cryptoSha256 },
};

pub const global_functions = .{
    .{ "loadfile", luaLoadfile },
    .{ "dofile", luaDofile },
};

/// The most bytes that `jig.crypto.randombytes` gives.
const max_random = 1024 * 1024;

/// Seconds that `jig.process.run` waits for a command when it is given no timeout.
const default_timeout: f64 = 30;
const max_timeout: f64 = 1e9;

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
    if (path.len == 0 or Dir.path.isAbsolute(path) or host.cwd.len == 0) {
        return path;
    }
    return Dir.path.join(host.jobArena(), &.{ host.cwd, path }) catch outOfMemory(state);
}

/// Returns `nil, "<subject>: <reason>"`, where the reason is the name of `err` in words.
fn fail(state: State, subject: []const u8, err: anyerror) c_int {
    const name = @errorName(err);
    var reason: std.ArrayList(u8) = .empty;
    const arena = Host.of(state).jobArena();
    for (name, 0..) |char, index| {
        if (index > 0 and std.ascii.isUpper(char)) reason.append(arena, ' ') catch outOfMemory(state);
        reason.append(arena, std.ascii.toLower(char)) catch outOfMemory(state);
    }
    return failWith(state, subject, reason.items);
}

fn failWith(state: State, subject: []const u8, reason: []const u8) c_int {
    c.lua_pushnil(state);
    const text = Host.of(state).jobArena().print("{s}: {s}", .{ subject, reason });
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

fn permissionsOf(mode: u16, default: Permissions) Permissions {
    return if (@hasDecl(Permissions, "fromMode")) .fromMode(@intCast(mode)) else default;
}

fn checkMode(state: State, value_index: c_int, arg_index: c_int, default: Permissions) Permissions {
    const mode = c.luaL_checkinteger(state, value_index);
    if (mode < 0 or mode > 0o7777) {
        _ = c.luaL_argerror(state, arg_index, "mode must be from 0 to 0o7777");
        unreachable;
    }
    return permissionsOf(@intCast(mode), default);
}

fn luaLoadfile(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const path = checkString(state, 1);
    if (path.len == 0) {
        _ = c.luaL_argerror(state, 1, "loadfile requires a path");
        unreachable;
    }
    if (c.lua_type(state, 2) > c.LUA_TNIL) {
        const mode = checkString(state, 2);
        if (!std.mem.eql(u8, mode, "t")) {
            _ = c.luaL_argerror(state, 2, "binary chunks are not allowed");
            unreachable;
        }
    }
    const limit = host.read_limit;
    const data = Dir.cwd().readFileAlloc(host.io, fromCwd(state, path), arena, .limited(limit)) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.StreamTooLong => {
            const size = tools.sizeText(arena, limit) catch outOfMemory(state);
            const reason = arena.print("larger than {s}", .{size}) catch outOfMemory(state);
            return failWith(state, path, reason);
        },
        else => return fail(state, path, err),
    };
    const chunk_name = arena.printSentinel("@{s}", .{path}, 0) catch outOfMemory(state);
    if (c.luaL_loadbufferx(state, data.ptr, data.len, chunk_name.ptr, "t") != c.LUA_OK) {
        c.lua_pushnil(state);
        c.lua_rotate(state, -2, 1);
        return 2;
    }
    if (c.lua_gettop(state) >= 4) {
        c.lua_pushvalue(state, 3);
        if (c.lua_setupvalue(state, -2, 1) == null) {
            c.lua_settop(state, -2);
        }
    }
    return 1;
}

fn luaDofile(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const path = checkString(state, 1);
    if (path.len == 0) {
        _ = c.luaL_argerror(state, 1, "dofile requires a path");
        unreachable;
    }
    const limit = host.read_limit;
    const data = Dir.cwd().readFileAlloc(host.io, fromCwd(state, path), arena, .limited(limit)) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.StreamTooLong => {
            const size = tools.sizeText(arena, limit) catch outOfMemory(state);
            lua.raise(state, "{s}: larger than {s}", .{ path, size });
        },
        else => {
            _ = fail(state, path, err);
            _ = c.lua_error(state);
            unreachable;
        },
    };
    const chunk_name = arena.printSentinel("@{s}", .{path}, 0) catch outOfMemory(state);
    if (c.luaL_loadbufferx(state, data.ptr, data.len, chunk_name.ptr, "t") != c.LUA_OK) {
        _ = c.lua_error(state);
        unreachable;
    }
    const base = c.lua_gettop(state) - 1;
    c.lua_callk(state, 0, c.LUA_MULTRET, 0, null);
    return c.lua_gettop(state) - base;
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
    const text = Dir.cwd().readFileAlloc(host.io, fromCwd(state, path), host.jobArena(), .limited(limit)) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.StreamTooLong => {
            const size = tools.sizeText(host.jobArena(), limit) catch outOfMemory(state);
            const reason = host.jobArena().print("larger than {s}", .{size}) catch outOfMemory(state);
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
    line: ?std.Io.Writer.Allocating,

    fn close(self: *LineFile) void {
        if (self.file) |file| {
            file.close(self.io);
            self.file = null;
        }
        if (self.line) |*line| {
            line.deinit();
            self.line = null;
        }
    }
};

fn fsLines(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const path = checkString(state, 1);
    const full = fromCwd(state, path);
    const top = c.lua_gettop(state);
    // Attach the metatable before opening so a Lua OOM never leaks the descriptor.
    const lines: *LineFile = @ptrCast(@alignCast(c.lua_newuserdatauv(state, @sizeOf(LineFile), 0)));
    lines.* = .{
        .io = host.io,
        .file = null,
        .reader = undefined,
        .buffer = undefined,
        .line = .init(host.gpa),
    };
    if (c.luaL_newmetatable(state, lines_meta) != 0) {
        c.lua_pushcclosure(state, closeLines, 0);
        c.lua_setfield(state, -2, "__close");
        c.lua_pushcclosure(state, closeLines, 0);
        c.lua_setfield(state, -2, "__gc");
    }
    _ = c.lua_setmetatable(state, -2);
    const file = Dir.cwd().openFile(host.io, full, .{}) catch |err| {
        lines.close();
        c.lua_settop(state, top);
        return fail(state, path, err);
    };
    lines.file = file;
    lines.reader = file.readerStreaming(host.io, &lines.buffer);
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
    const line = &lines.line.?;
    line.clearRetainingCapacity();
    const reader = &lines.reader.interface;
    const size = reader.streamDelimiterLimit(&line.writer, '\n', .limited(host.read_limit)) catch |err| switch (err) {
        error.WriteFailed => outOfMemory(state),
        error.StreamTooLong => {
            const limit = tools.sizeText(host.jobArena(), host.read_limit) catch outOfMemory(state);
            lua.raise(state, "{s}: a line is longer than {s}", .{ path, limit });
        },
        error.ReadFailed => lua.raise(state, "{s}: cannot read", .{path}),
    };
    _ = reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => if (size == 0) {
            lines.close();
            return 0;
        },
        error.ReadFailed => lua.raise(state, "{s}: cannot read", .{path}),
    };
    lua.pushString(state, line.written());
    return 1;
}

fn closeLines(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const lines: *LineFile = @ptrCast(@alignCast(c.luaL_checkudata(state, 1, lines_meta)));
    lines.close();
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
        checkMode(state, at, 3, .default_file);
    c.lua_settop(state, at - 1);
    const file = Dir.cwd().createFile(io, fromCwd(state, path), .{
        .truncate = !append,
        .exclusive = exclusive,
        .permissions = permissions,
    }) catch |err| return fail(state, path, err);
    const write_err: ?anyerror = write: {
        const offset = if (append) file.length(io) catch |err| break :write err else 0;
        file.writePositionalAll(io, text, offset) catch |err| break :write err;
        break :write null;
    };
    file.close(io);
    if (write_err) |err| return fail(state, path, err);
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
    const arena = host.jobArena();
    const path = checkString(state, 1);
    var dir = Dir.cwd().openDir(host.io, fromCwd(state, path), .{ .iterate = true }) catch |err| return fail(state, path, err);
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = dir.iterate();
    var read_err: ?anyerror = null;
    while (true) {
        const next = iterator.next(host.io) catch |err| {
            read_err = err;
            break;
        } orelse break;
        const name = arena.dupe(u8, next.name) catch |err| {
            read_err = err;
            break;
        };
        entries.append(arena, .{ .name = name, .kind = next.kind }) catch |err| {
            read_err = err;
            break;
        };
    }
    dir.close(host.io);
    if (read_err) |err| {
        if (err == error.OutOfMemory) outOfMemory(state);
        return fail(state, path, err);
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
    const real = Dir.cwd().realPathFileAlloc(host.io, fromCwd(state, path), host.jobArena()) catch |err| switch (err) {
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
    if (path.len == 0) return fail(state, path, error.FileNotFound);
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
    const arena = host.jobArena();
    const prefix = if (c.lua_type(state, 1) <= c.LUA_TNIL) "jig-" else checkString(state, 1);
    if (std.mem.findAny(u8, prefix, "/\\") != null or std.mem.find(u8, prefix, "..") != null) {
        _ = c.luaL_argerror(state, 1, "prefix must not contain path separators or ..");
        unreachable;
    }
    const base = tempOf(host);
    for (0..16) |_| {
        var bytes: [8]u8 = undefined;
        host.io.random(&bytes);
        const leaf = arena.print("{s}{x}", .{ prefix, bytes }) catch outOfMemory(state);
        const path = Dir.path.join(arena, &.{ base, leaf }) catch outOfMemory(state);
        Dir.cwd().createDir(host.io, path, permissionsOf(0o700, .default_dir)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return fail(state, path, err),
        };
        lua.pushString(state, path);
        return 1;
    }
    return failWith(state, base, "could not create a unique directory name");
}

/// Parsed command argv for `run` and the command label used in error prefixes.
fn commandOf(state: State, arena: std.mem.Allocator) struct { []const []const u8, []const u8 } {
    if (c.lua_type(state, 1) == c.LUA_TSTRING) {
        const script = arena.dupe(u8, checkString(state, 1)) catch outOfMemory(state);
        const shell: []const []const u8 = if (builtin.os.tag == .windows)
            &.{ "cmd.exe", "/c", script }
        else
            &.{ "/bin/sh", "-c", script };
        const argv = arena.dupe([]const u8, shell) catch outOfMemory(state);
        return .{ argv, script };
    }
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    const count: usize = @intCast(c.lua_rawlen(state, 1));
    if (count == 0) _ = c.luaL_argerror(state, 1, "command table must not be empty");
    const argv = arena.alloc([]const u8, count) catch outOfMemory(state);
    for (argv, 1..) |*arg, index| {
        _ = c.lua_rawgeti(state, 1, @intCast(index));
        if (c.lua_type(state, -1) != c.LUA_TSTRING) {
            _ = c.luaL_argerror(state, 1, "command arguments must be strings");
            unreachable;
        }
        arg.* = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state);
        c.lua_settop(state, -2);
    }
    return .{ argv, argv[0] };
}

/// The environment of the core with the changes of the table `env` at `index`,
/// where `false` removes a variable.
fn environOf(state: State, index: c_int) ?*std.process.Environ.Map {
    const host = Host.of(state);
    const at = option(state, index, "env");
    defer c.lua_settop(state, at - 1);
    if (c.lua_type(state, at) <= c.LUA_TNIL) return null;
    c.luaL_checktype(state, at, c.LUA_TTABLE);
    const arena = host.jobArena();
    const map = arena.create(std.process.Environ.Map) catch outOfMemory(state);
    map.* = if (host.environ) |given| given.clone(arena) catch outOfMemory(state) else .init(arena);
    c.lua_pushnil(state);
    while (c.lua_next(state, at) != 0) : (c.lua_settop(state, -2)) {
        if (c.lua_type(state, -2) != c.LUA_TSTRING) continue;
        const name = arena.dupe(u8, lua.string(state, -2).?) catch outOfMemory(state);
        if (c.lua_type(state, -1) == c.LUA_TBOOLEAN and c.lua_toboolean(state, -1) == 0) {
            _ = map.swapRemove(name);
        } else if (c.lua_type(state, -1) == c.LUA_TSTRING) {
            const value = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state);
            map.put(name, value) catch outOfMemory(state);
        }
    }
    return map;
}

fn killGroup(pid: std.process.Child.Id) void {
    if (builtin.os.tag == .windows) {
        // A process that already ended cannot be killed, and needs no kill.
        std.os.windows.TerminateProcess(pid, 1) catch |err| switch (err) {
            else => {},
        };
    } else {
        std.posix.kill(-pid, .KILL) catch |err| switch (err) {
            error.ProcessNotFound, error.PermissionDenied, error.Unexpected => {},
        };
    }
}

fn readAll(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, out: *std.ArrayList(u8), limit: usize) !void {
    var buffer: [4096]u8 = undefined;
    while (true) {
        const size = file.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => |e| return e,
        };
        if (out.items.len + size > limit) return error.StreamTooLong;
        try out.appendSlice(gpa, buffer[0..size]);
    }
}

fn writeInput(io: std.Io, file: std.Io.File, input: []const u8) void {
    // A command can end without reading all of its input.
    file.writeStreamingAll(io, input) catch |err| switch (err) {
        else => {},
    };
    file.close(io);
}

const Stop = enum { timed_out, aborted };

fn waitForStop(io: std.Io, abort: ?*const Abort, timeout: std.Io.Timeout) Stop {
    const given = abort orelse {
        timeout.sleep(io) catch |err| switch (err) {
            error.Canceled => {},
        };
        return .timed_out;
    };
    return if (@constCast(given).wait(io, timeout)) .aborted else .timed_out;
}

fn processRun(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const argv, const subject = commandOf(state, arena);
    const cwd_at = option(state, 2, "cwd");
    const cwd = if (c.lua_type(state, cwd_at) <= c.LUA_TNIL)
        host.cwd
    else
        arena.dupe(u8, fromCwd(state, checkString(state, cwd_at))) catch outOfMemory(state);
    c.lua_settop(state, cwd_at - 1);
    const input_at = option(state, 2, "input");
    const input: []const u8 = if (c.lua_type(state, input_at) <= c.LUA_TNIL)
        ""
    else
        arena.dupe(u8, checkString(state, input_at)) catch outOfMemory(state);
    const timeout_at = option(state, 2, "timeout");
    const seconds = if (c.lua_type(state, timeout_at) <= c.LUA_TNIL)
        default_timeout
    else
        c.luaL_checknumber(state, timeout_at);
    c.lua_settop(state, input_at - 1);
    if (!std.math.isFinite(seconds) or seconds < 0 or seconds > max_timeout) {
        _ = c.luaL_argerror(state, 2, "timeout must be a non-negative finite number");
        unreachable;
    }
    const environ: ?*const std.process.Environ.Map = environOf(state, 2) orelse host.environ;
    const command = arena.create(CommandRun) catch outOfMemory(state);
    command.* = .{
        .gpa = host.gpa,
        .arena = arena,
        .argv = argv,
        .subject = subject,
        .cwd = cwd,
        .environ = environ,
        .input = input,
        .seconds = seconds,
        .read_limit = host.read_limit,
        .abort = host.vm.abort,
        .cancel = host.vm.cancel,
        .wait = .{ .ctx = command, .run = CommandRun.run },
    };
    if (host.lua_actor.canWait(state)) {
        return host.lua_actor.wait(state, &command.wait, ranCommand, @intCast(@intFromPtr(command)));
    }
    command.outcome = command.execute(host.io);
    return command.push(state);
}

fn ranCommand(state: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const command: *CommandRun = @ptrFromInt(@as(usize, @intCast(context)));
    return command.push(state.?);
}

/// A command of `jig.process.run`, which runs while its Lua code waits.
const CommandRun = struct {
    gpa: std.mem.Allocator,
    /// Holds the output.
    arena: std.mem.Allocator,
    argv: []const []const u8,
    /// Names the command in a failure.
    subject: []const u8,
    cwd: []const u8,
    environ: ?*const std.process.Environ.Map,
    input: []const u8,
    seconds: f64,
    read_limit: usize,
    /// Either one stops the command.
    abort: ?*const Abort,
    cancel: ?*const Abort,
    outcome: Outcome = undefined,
    wait: LuaActor.Wait,

    const Outcome = union(enum) {
        ok: struct { term: std.process.Child.Term, stdout: []const u8, stderr: []const u8 },
        stopped: Stop,
        too_long,
        oom,
        err: anyerror,
    };

    fn run(ctx: *anyopaque, io: std.Io) void {
        const self: *CommandRun = @ptrCast(@alignCast(ctx));
        self.outcome = self.execute(io);
    }

    fn execute(self: *const CommandRun, io: std.Io) Outcome {
        var child = std.process.spawn(io, .{
            .argv = self.argv,
            .cwd = if (self.cwd.len > 0) .{ .path = self.cwd } else .inherit,
            .environ_map = self.environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = if (builtin.os.tag == .windows) null else 0,
        }) catch |err| return .{ .err = err };
        const stdin = child.stdin.?;
        const stdout = child.stdout.?;
        const stderr = child.stderr.?;
        child.stdin = null;
        child.stdout = null;
        child.stderr = null;
        defer stdout.close(io);
        defer stderr.close(io);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        var err_out: std.ArrayList(u8) = .empty;
        defer err_out.deinit(self.gpa);
        var collected: Collected = .{};
        self.collect(io, &child, stdin, .{ stdout, stderr }, .{ &out, &err_out }, &collected);
        if (collected.stopped) |why| return .{ .stopped = why };
        if (collected.too_long) return .too_long;
        if (collected.read_err) |err| return if (err == error.OutOfMemory) .oom else .{ .err = err };
        const term = collected.exited.? catch |err| return .{ .err = err };
        const stdout_text = self.arena.dupe(u8, out.items) catch return .oom;
        const stderr_text = self.arena.dupe(u8, err_out.items) catch return .oom;
        return .{ .ok = .{ .term = term, .stdout = stdout_text, .stderr = stderr_text } };
    }

    const Collected = struct {
        exited: ?std.process.Child.WaitError!std.process.Child.Term = null,
        stopped: ?Stop = null,
        too_long: bool = false,
        read_err: ?anyerror = null,
    };

    const Done = union(enum) {
        input: void,
        stdout: anyerror!void,
        stderr: anyerror!void,
        exited: std.process.Child.WaitError!std.process.Child.Term,
        stop: Stop,
    };

    /// Writes the input, reads the output and waits until the command
    /// ended, or kills its process group when it is stopped.
    fn collect(
        self: *const CommandRun,
        io: std.Io,
        child: *std.process.Child,
        stdin: std.Io.File,
        outputs: [2]std.Io.File,
        into: [2]*std.ArrayList(u8),
        collected: *Collected,
    ) void {
        const pid = child.id.?;
        var done_buffer: [6]Done = undefined;
        var select: std.Io.Select(Done) = .init(io, &done_buffer);
        defer select.cancelDiscard();
        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = .fromNanoseconds(@intFromFloat(self.seconds * std.time.ns_per_s)),
            .clock = .awake,
        } };
        var stdin_taken = false;
        const started = start: {
            select.concurrent(.input, writeInput, .{ io, stdin, self.input }) catch break :start false;
            stdin_taken = true;
            const limit = self.read_limit;
            select.concurrent(.stdout, readAll, .{ self.gpa, io, outputs[0], into[0], limit }) catch break :start false;
            select.concurrent(.stderr, readAll, .{ self.gpa, io, outputs[1], into[1], limit }) catch break :start false;
            select.concurrent(.exited, std.process.Child.wait, .{ child, io }) catch break :start false;
            select.concurrent(.stop, waitForStop, .{ io, self.abort, timeout }) catch break :start false;
            select.concurrent(.stop, waitForStop, .{ io, self.cancel, .none }) catch break :start false;
            break :start true;
        };
        if (!started) {
            if (!stdin_taken) stdin.close(io);
            return stopNow(io, child, &select, collected);
        }
        var reads: u2 = 0;
        // A command that is stopped still ends, and its output closes with its group.
        while (collected.exited == null or reads < 2) {
            const next = select.await() catch return stopNow(io, child, &select, collected);
            switch (next) {
                .input => {},
                .stdout, .stderr => |result| {
                    reads += 1;
                    result catch |err| {
                        if (err == error.StreamTooLong) {
                            collected.too_long = true;
                        } else if (collected.read_err == null) {
                            collected.read_err = err;
                        }
                        if (collected.exited == null) killGroup(pid);
                    };
                },
                .exited => |result| collected.exited = result,
                .stop => |why| if (collected.stopped == null) {
                    collected.stopped = why;
                    if (collected.exited == null) killGroup(pid);
                },
            }
        }
    }

    fn stopNow(
        io: std.Io,
        child: *std.process.Child,
        select: *std.Io.Select(Done),
        collected: *Collected,
    ) void {
        if (collected.exited == null) killGroup(child.id.?);
        select.cancelDiscard();
        if (child.id != null) _ = child.wait(io) catch |err| switch (err) {
            else => {},
        };
        collected.stopped = .aborted;
    }

    /// Pushes what `jig.process.run` returns.
    fn push(self: *const CommandRun, state: State) c_int {
        const subject = self.subject;
        switch (self.outcome) {
            .stopped => |why| return switch (why) {
                .aborted => failWith(state, subject, "aborted"),
                .timed_out => failWith(
                    state,
                    subject,
                    self.arena.print("timed out after {d} s", .{self.seconds}) catch outOfMemory(state),
                ),
            },
            .too_long => {
                const limit = tools.sizeText(self.arena, self.read_limit) catch outOfMemory(state);
                return failWith(
                    state,
                    subject,
                    self.arena.print("the output is larger than {s}", .{limit}) catch outOfMemory(state),
                );
            },
            .oom => outOfMemory(state),
            .err => |err| return fail(state, subject, err),
            .ok => |ok| {
                c.lua_createtable(state, 0, 4);
                switch (ok.term) {
                    .exited => |code| c.lua_pushinteger(state, code),
                    .signal => |signal| {
                        const number: c.lua_Integer = @intCast(@backingInt(signal));
                        c.lua_pushinteger(state, number);
                        c.lua_setfield(state, -2, "signal");
                        c.lua_pushinteger(state, 128 + number);
                    },
                    else => c.lua_pushinteger(state, 1),
                }
                c.lua_setfield(state, -2, "code");
                lua.pushString(state, ok.stdout);
                c.lua_setfield(state, -2, "stdout");
                lua.pushString(state, ok.stderr);
                c.lua_setfield(state, -2, "stderr");
                return 1;
            },
        }
    }
};

fn randomFill(state: State, buffer: []u8) void {
    Host.of(state).io.randomSecure(buffer) catch |err| lua.raise(state, "no random bytes: {t}", .{err});
}

fn cryptoRandomUuid(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    var bytes: [16]u8 = undefined;
    randomFill(state, &bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    var text: [36]u8 = undefined;
    _ = std.mem.print(
        &text,
        "{s}-{s}-{s}-{s}-{s}",
        .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] },
    ) catch unreachable;
    lua.pushString(state, &text);
    return 1;
}

fn cryptoRandomBytes(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const count = c.luaL_checkinteger(state, 1);
    if (count < 0 or count > max_random) _ = c.luaL_argerror(state, 1, "must be from 0 to 1 MiB");
    const bytes = Host.of(state).jobArena().alloc(u8, @intCast(count)) catch outOfMemory(state);
    randomFill(state, bytes);
    lua.pushString(state, bytes);
    return 1;
}

fn cryptoSha256(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(checkString(state, 1), &digest, .{});
    lua.pushString(state, &std.fmt.bytesToHex(digest, .lower));
    return 1;
}

fn pathJoin(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const arena = Host.of(state).jobArena();
    lua.pushString(
        state,
        Dir.path.join(arena, checkStrings(state, arena, 1)) catch outOfMemory(state),
    );
    return 1;
}

fn pathResolve(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const given = checkStrings(state, arena, 1);
    const paths = std.mem.concat(
        arena,
        []const u8,
        &.{ &.{host.cwd}, given },
    ) catch outOfMemory(state);
    lua.pushString(state, Dir.path.resolveAlloc(arena, paths) catch outOfMemory(state));
    return 1;
}

fn pathRelative(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const relative = Dir.path.relativeAlloc(
        host.jobArena(),
        host.cwd,
        null,
        checkString(state, 1),
        checkString(state, 2),
    );
    lua.pushString(state, relative catch outOfMemory(state));
    return 1;
}

fn pathDirname(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (Dir.path.dirname(checkString(state, 1))) |dir| {
        lua.pushString(state, dir);
    } else {
        c.lua_pushnil(state);
    }
    return 1;
}

fn pathBasename(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    lua.pushString(state, Dir.path.basename(checkString(state, 1)));
    return 1;
}

fn pathExtname(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    lua.pushString(state, Dir.path.extension(checkString(state, 1)));
    return 1;
}

fn pathIsAbsolute(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.lua_pushboolean(state, @intFromBool(Dir.path.isAbsolute(checkString(state, 1))));
    return 1;
}

fn pathExpand(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const path = checkString(state, 1);
    const home = homeOf(Host.of(state)) orelse {
        lua.pushString(state, path);
        return 1;
    };
    if (std.mem.eql(u8, path, "~")) {
        lua.pushString(state, home);
    } else if (std.mem.startsWith(u8, path, "~/")) {
        const arena = Host.of(state).jobArena();
        lua.pushString(state, Dir.path.join(arena, &.{ home, path[2..] }) catch outOfMemory(state));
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
    const home = environ.get("HOME") orelse return null;
    return if (home.len > 0) home else null;
}

/// The directory for temporary files, without a `/` at its end.
fn tempOf(host: *const Host) []const u8 {
    const dir = if (host.environ) |environ|
        if (environ.get("TMPDIR")) |value| if (value.len > 0) value else "/tmp" else "/tmp"
    else
        "/tmp";
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

const testing = std.testing;
const TestHost = extension.TestHost;

test "path helpers join, split and resolve paths relative to cwd" {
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
    try environ.put("HOME", "");
    try environ.put("TMPDIR", "");
    try t.loadClean(
        \\local path = jig.fs.path
        \\assert(path.home() == nil)
        \\assert(path.expand("~/notes") == "~/notes", path.expand("~/notes"))
        \\assert(path.expand("~") == "~", path.expand("~"))
        \\assert(path.temp() == "/tmp", path.temp())
    );
}

test "file helpers read, write, list, remove and return errors as values" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("TMPDIR", t.dir.root);
    t.host.cwd = t.dir.root;
    t.host.environ = &environ;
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
        \\assert(not pcall(fs.write, "bad.txt", "", { mode = -1 }))
        \\assert(not pcall(fs.write, "bad.txt", "", { mode = 0x10000 }))
        \\ok, err = fs.read("none.txt")
        \\assert(ok == nil and err == "none.txt: file not found", err)
        \\ok, err = fs.remove("", { recursive = true })
        \\assert(ok == nil and err ~= nil and fs.stat("a.txt") ~= nil)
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
        \\assert(not pcall(fs.tempdir, "../escape-"))
        \\assert(not pcall(fs.tempdir, "a/b"))
    );
    if (@hasDecl(Permissions, "toMode")) {
        const mode = (try t.dir.tmp.dir.statFile(testing.io, "m.txt", .{})).permissions.toMode();
        try testing.expectEqual(0o600, mode & 0o777);
    }

    t.host.read_limit = 4;
    try t.loadClean(
        \\local ok, err = jig.fs.read("a.txt")
        \\assert(ok == nil and err == "a.txt: larger than 4 bytes", err)
    );
}

test "dofile and loadfile resolve relative to cwd and reject stdin, bytecode or huge files" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    t.host.cwd = t.dir.root;
    _ = try t.dir.write("mod.lua", "return x or 42");
    try t.loadClean(
        \\assert(dofile("mod.lua") == 42)
        \\local fn = assert(loadfile("mod.lua", "t", { x = 7 }))
        \\assert(fn() == 7)
        \\assert(not pcall(dofile))
        \\assert(not pcall(dofile, ""))
        \\assert(not pcall(loadfile))
        \\assert(not pcall(loadfile, ""))
        \\assert(not pcall(loadfile, "mod.lua", "b"))
        \\assert(not pcall(loadfile, "mod.lua", "bt"))
        \\assert(jig.fs.write("bin.luac", string.dump(function() return 1 end)))
        \\local chunk, err = loadfile("bin.luac")
        \\assert(chunk == nil and err:match("binary"), err)
    );
    t.host.read_limit = 4;
    try t.loadClean(
        \\local chunk, err = loadfile("mod.lua")
        \\assert(chunk == nil and err == "mod.lua: larger than 4 bytes", err)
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
        \\local it = fs.lines("open.txt")
        \\assert(it() == "a" and it() == "b" and it() == nil and it() == nil)
        \\collectgarbage("restart")
        \\assert(fs.remove("three.txt"))
        \\local ok, err = fs.lines("none.txt")
        \\assert(ok == nil and err == "none.txt: file not found", err)
    );
    t.host.read_limit = 1;
    try t.loadClean(
        \\local ok, err = pcall(function() for _ in jig.fs.lines("open.txt") do end end)
        \\assert(not ok and err:match("open.txt: a line is longer than 1 byte"), err)
    );
}

test "run passes stdin, cwd and env and kills its process group on timeout" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("HOME", "/home/me");
    t.host.cwd = t.dir.root;
    t.host.environ = &environ;
    try t.loadClean(
        \\local run = jig.process.run
        \\local r = run({ "printf", "a" })
        \\assert(r.code == 0 and r.stdout == "a" and r.stderr == "" and r.signal == nil)
        \\r = run("printf a; printf b >&2; exit 3")
        \\assert(r.code == 3 and r.stdout == "a" and r.stderr == "b")
        \\assert(run("cat", { input = "in" }).stdout == "in")
        \\assert(jig.fs.mkdir("sub"))
        \\assert(run("pwd", { cwd = "sub" }).stdout:match("/sub\n$"))
        \\r = run('printf "$A-${HOME-unset}"', { env = { "ignored", A = "1", HOME = false } })
        \\assert(r.stdout == "1-unset", r.stdout)
        \\r = run("kill -9 $$")
        \\assert(r.code == 137 and r.signal == 9)
        \\local ok, err = run({ "no-such-program-of-jig" })
        \\assert(ok == nil and err == "no-such-program-of-jig: file not found", err)
        \\assert(not pcall(run, "true", { timeout = math.huge }))
        \\assert(not pcall(run, "true", { timeout = -1 }))
        \\assert(not pcall(run, "true", { timeout = 1e30 }))
    );
    const start = std.Io.Clock.awake.now(testing.io);
    try t.loadClean(
        \\local ok, err = jig.process.run("sleep 30 & echo $! > pid; wait", { timeout = 0.1 })
        \\assert(ok == nil and err:match(": timed out after 0%.1 s$"), err)
        \\local gone = "for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 $(cat pid) 2>/dev/null || exit 0; sleep 0.05; done; exit 1"
        \\assert(jig.process.run(gone).code == 0)
    );
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 5 * std.time.ns_per_s);

    t.host.read_limit = 64;
    try t.loadClean(
        \\local ok, err = jig.process.run("printf '%100s' x")
        \\assert(ok == nil and err:match(": the output is larger than 64 bytes$"), err)
    );
    t.host.read_limit = max_read;

    var abort: Abort = .{};
    const Setter = struct {
        fn run(target: *Abort) void {
            testing.io.sleep(.fromMilliseconds(30), .awake) catch return;
            target.set(testing.io);
        }
    };
    var setter = try testing.io.concurrent(Setter.run, .{&abort});
    defer setter.cancel(testing.io);
    try t.loadWith(
        \\local ok, err = jig.process.run("sleep 30", { timeout = 10 })
        \\assert(ok == nil and err:match(": aborted$"), err)
    , &abort);
}

test "run waits without holding up other Lua code" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    t.host.cwd = t.dir.root;
    t.host.environ = &environ;
    try t.loadClean(
        \\jig.tool { name = "wait", execute = function()
        \\  local gate = "touch started; for i in $(seq 500); do [ -e gate ] && exit 0; sleep 0.01; done; exit 1"
        \\  return "code " .. jig.process.run(gate).code
        \\end }
    );
    var waiting = try testing.io.concurrent(TestHost.call, .{ &t, "wait", "{}" });
    const started = try Dir.path.join(testing.allocator, &.{ t.dir.root, "started" });
    defer testing.allocator.free(started);
    const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
    while (Dir.cwd().access(testing.io, started, .{})) |_| break else |_| {
        if (std.Io.Clock.awake.now(testing.io).compare(.gt, deadline)) return error.TestUnexpectedResult;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try t.loadClean("assert(jig.fs.write('gate', ''))");
    try testing.expectEqualStrings("code 0", waiting.await(testing.io).text);
}

test "crypto hashes text and makes random ids and bytes" {
    var t: TestHost = undefined;
    try t.init(.{});
    defer t.deinit();
    try t.loadClean(
        \\local crypto = jig.crypto
        \\assert(crypto.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        \\local id = crypto.randomuuid()
        \\assert(id:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"), id)
        \\assert(id ~= crypto.randomuuid() and id == id:lower())
        \\assert(#crypto.randombytes(16) == 16 and crypto.randombytes(16) ~= crypto.randombytes(16))
        \\assert(not pcall(crypto.randombytes, 1024 * 1024 + 1))
    );
}
