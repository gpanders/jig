//! The standard library of jig for Lua: files, paths, commands and hashes.

const std = @import("std");
const builtin = @import("builtin");

const Latch = @import("../base/Latch.zig");
const protocol = @import("../protocol/protocol.zig");
const ui_status = @import("../protocol/status.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const Journal = @import("../session/Journal.zig");
const helpers = @import("../testing.zig");
const tools = @import("../tools/tools.zig");
const extension = @import("extension.zig");
const Host = extension.Host;
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const LuaActor = @import("LuaActor.zig");

/// The most bytes returned by a read.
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

pub const crypto_functions = .{
    .{ "randomuuid", cryptoRandomUuid },
    .{ "randombytes", cryptoRandomBytes },
    .{ "sha256", cryptoSha256 },
};

pub const time_functions = .{
    .{ "now", timeNow },
    .{ "monotonic", timeMonotonic },
    .{ "sleep", timeSleepHost },
    .{ "date", timeDate },
};

pub const global_functions = .{
    .{ "loadfile", luaLoadfile },
    .{ "dofile", luaDofile },
};

/// The most bytes returned by `jig.crypto.randombytes`.
const max_random = 1024 * 1024;
/// Upper bound on `jig.time.sleep` duration in seconds.
const max_sleep_seconds: f64 = 1e9;
/// Maximum `jig.time.date` format string length in bytes.
const max_date_fmt_bytes = 256;
/// Allowed Unix timestamp range for `jig.time.date` (0001-01-01T00:00:00Z .. 9999-12-31T23:59:59Z).
const min_date_timestamp: f64 = -62_135_596_800.0;
const max_date_timestamp: f64 = 253_402_300_799.0;
/// Default and maximum timeout in seconds for `jig.models.text`.
const default_model_text_timeout: f64 = 60;
const max_model_text_timeout: f64 = 24 * 60 * 60;

/// Seconds that `jig.exec` waits for a command when it is given no timeout.
const default_timeout: f64 = 30;
/// Time between the SIGTERM and the SIGKILL of a command that timed out.
pub const default_exec_grace: std.Io.Duration = .fromSeconds(2);
const exec_options = [_][]const u8{ "cwd", "env", "clear_env", "stdin", "timeout", "stdout", "stderr" };
const max_timeout: f64 = 1e9;

pub const path_functions = .{
    .{ "join", pathJoin },
    .{ "resolve", pathResolve },
    .{ "relative", pathRelative },
    .{ "dirname", wrapPath1(Dir.path.dirname) },
    .{ "basename", wrapPath1(Dir.path.basename) },
    .{ "extname", wrapPath1(Dir.path.extension) },
    .{ "isabsolute", wrapPath1(Dir.path.isAbsolute) },
    .{ "expand", pathExpand },
    .{ "match", pathMatch },
    .{ "home", pathHome },
    .{ "temp", pathTemp },
};

const outOfMemory = lua.outOfMemory;
const checkString = lua.checkString;

/// The string arguments from `first` to the last.
fn checkStrings(state: State, arena: std.mem.Allocator, first: c_int) [][]const u8 {
    const count: usize = @intCast(@max(c.lua_gettop(state) - first + 1, 0));
    const out = arena.alloc([]const u8, count) catch outOfMemory(state);
    for (out, 0..) |*item, offset| item.* = checkString(state, first + @as(c_int, @intCast(offset)));
    return out;
}

const Dir = std.Io.Dir;
const Permissions = std.Io.File.Permissions;

/// The directory where relative paths start: the second upvalue when the
/// function has one, such as a function of `ctx.fs`, or else the core's.
fn baseOf(state: State) []const u8 {
    const at = c.lua_upvalueindex(2);
    return if (c.lua_type(state, at) == c.LUA_TSTRING) lua.string(state, at).? else Host.of(state).cwd;
}

fn fromCwd(state: State, path: []const u8) []const u8 {
    const base = baseOf(state);
    if (path.len == 0 or Dir.path.isAbsolute(path) or base.len == 0) {
        return path;
    }
    return Dir.path.join(Host.of(state).jobArena(), &.{ base, path }) catch outOfMemory(state);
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

fn checkMode(state: State, value_index: c_int, arg_index: c_int) Permissions {
    const mode = c.luaL_checkinteger(state, value_index);
    if (mode < 0 or mode > 0o7777) {
        _ = c.luaL_argerror(state, arg_index, "mode must be from 0 to 0o7777");
        unreachable;
    }
    return .fromMode(@intCast(mode));
}

fn readBoundedFile(state: State, path: []const u8, raise_on_error: bool) ?[]u8 {
    const host = Host.of(state);
    const arena = host.jobArena();
    const limit = host.read_limit;
    return Dir.cwd().readFileAlloc(host.io, fromCwd(state, path), arena, .limited(limit)) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        error.StreamTooLong => {
            const size = tools.sizeText(arena, limit) catch outOfMemory(state);
            if (raise_on_error) lua.raise(state, "{s}: larger than {s}", .{ path, size });
            const reason = arena.print("larger than {s}", .{size}) catch outOfMemory(state);
            _ = failWith(state, path, reason);
            return null;
        },
        else => {
            _ = fail(state, path, err);
            if (raise_on_error) {
                _ = c.lua_error(state);
                unreachable;
            }
            return null;
        },
    };
}

fn luaLoadfile(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const arena = Host.of(state).jobArena();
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
    const data = readBoundedFile(state, path, false) orelse return 2;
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
    const arena = Host.of(state).jobArena();
    const path = checkString(state, 1);
    if (path.len == 0) {
        _ = c.luaL_argerror(state, 1, "dofile requires a path");
        unreachable;
    }
    const data = readBoundedFile(state, path, true).?;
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
    const text = readBoundedFile(state, checkString(state, 1), false) orelse return 2;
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
        checkMode(state, at, 3);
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
    const found = Dir.cwd().statFile(
        Host.of(state).io,
        fromCwd(state, path),
        .{ .follow_symlinks = follow },
    ) catch |err| switch (err) {
        error.FileNotFound => {
            c.lua_pushnil(state);
            return 1;
        },
        else => return fail(state, path, err),
    };
    lua.push(state, .{
        .type = typeName(found.kind),
        .size = found.size,
        .mtime = @as(f64, @floatFromInt(found.mtime.toNanoseconds())) / std.time.ns_per_s,
    });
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

const fs_list_max = 65_536;

fn fsList(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const path = checkString(state, 1);
    var dir = Dir.cwd().openDir(
        host.io,
        fromCwd(state, path),
        .{ .iterate = true },
    ) catch |err| return fail(state, path, err);
    var entries: std.ArrayList(Entry) = .empty;
    var iterator = dir.iterate();
    var read_err: ?anyerror = null;
    while (true) {
        const next = iterator.next(host.io) catch |err| {
            read_err = err;
            break;
        } orelse break;
        if (entries.items.len >= fs_list_max) {
            read_err = error.TooManyEntries;
            break;
        }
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
        if (err == error.TooManyEntries) {
            c.lua_pushnil(state);
            const message = arena.print("{s}: too many directory entries", .{path}) catch outOfMemory(state);
            lua.pushString(state, message);
            return 2;
        }
        return fail(state, path, err);
    }
    std.sort.heap(Entry, entries.items, {}, byName);
    c.lua_createtable(state, @intCast(entries.items.len), 0);
    for (entries.items, 1..) |entry, index| {
        lua.push(state, .{ .name = entry.name, .type = typeName(entry.kind) });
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
        const found = Dir.cwd().statFile(
            io,
            full,
            .{ .follow_symlinks = false },
        ) catch |err| return fail(state, path, err);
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
    const cwd: Dir = .cwd();
    cwd.rename(
        fromCwd(state, from),
        cwd,
        fromCwd(state, to),
        Host.of(state).io,
    ) catch |err| return fail(state, from, err);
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
        Dir.cwd().createDir(host.io, path, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return fail(state, path, err),
        };
        lua.pushString(state, path);
        return 1;
    }
    return failWith(state, base, "could not create a unique directory name");
}

fn argvOf(state: State, arena: std.mem.Allocator) []const []const u8 {
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    const count: usize = @intCast(c.lua_rawlen(state, 1));
    if (count == 0) _ = c.luaL_argerror(state, 1, "argv must not be empty");
    const argv = arena.alloc([]const u8, count) catch outOfMemory(state);
    for (argv, 1..) |*arg, index| {
        _ = c.lua_rawgeti(state, 1, @intCast(index));
        if (c.lua_type(state, -1) != c.LUA_TSTRING) {
            _ = c.luaL_argerror(state, 1, "argv must hold strings");
            unreachable;
        }
        arg.* = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state);
        c.lua_settop(state, -2);
    }
    return argv;
}

fn warnUnknownOptions(state: State, index: c_int) void {
    if (c.lua_type(state, index) != c.LUA_TTABLE) return;
    const host = Host.of(state);
    c.lua_pushnil(state);
    while (c.lua_next(state, index) != 0) {
        c.lua_settop(state, -2);
        if (c.lua_type(state, -1) != c.LUA_TSTRING) continue;
        const key = lua.string(state, -1).?;
        for (exec_options) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else {
            const text = host.jobArena().print("jig.exec: unknown option {s}", .{key}) catch outOfMemory(state);
            host.showLine(.err, text);
        }
    }
}

fn environOf(state: State, index: c_int) ?*std.process.Environ.Map {
    const host = Host.of(state);
    const clear = flag(state, index, "clear_env");
    const at = option(state, index, "env");
    defer c.lua_settop(state, at - 1);
    const changes = c.lua_type(state, at) > c.LUA_TNIL;
    if (!changes and !clear) return null;
    const arena = host.jobArena();
    const map = arena.create(std.process.Environ.Map) catch outOfMemory(state);
    map.* = if (host.environ != null and !clear)
        host.environ.?.clone(arena) catch outOfMemory(state)
    else
        .init(arena);
    if (!changes) return map;
    c.luaL_checktype(state, at, c.LUA_TTABLE);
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
    signalGroup(pid, .KILL);
}

fn signalGroup(pid: std.process.Child.Id, signal: std.posix.SIG) void {
    // ziglint-ignore: Z026
    std.posix.kill(-pid, signal) catch {};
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
    // Ignore broken pipe if the child exits without reading all of stdin.
    // ziglint-ignore: Z026
    file.writeStreamingAll(io, input) catch {};
    file.close(io);
}

const Stop = enum { timed_out, aborted };

fn waitForStop(io: std.Io, abort: ?*const Latch, timeout: std.Io.Timeout) Stop {
    const given = abort orelse {
        timeout.sleep(io) catch |err| switch (err) {
            error.Canceled => {},
        };
        return .timed_out;
    };
    return if (@constCast(given).wait(io, timeout)) .aborted else .timed_out;
}

const drain_ms = 50;

fn graceful(io: std.Io, grace: std.Io.Duration) void {
    io.sleep(grace, .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

fn drainGrace(io: std.Io) void {
    io.sleep(.fromMilliseconds(drain_ms), .awake) catch |err| switch (err) {
        error.Canceled => {},
    };
}

pub fn exec(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const host = Host.of(state);
    const arena = host.jobArena();
    const argv = argvOf(state, arena);
    warnUnknownOptions(state, 2);
    const cwd_at = option(state, 2, "cwd");
    const cwd = if (c.lua_type(state, cwd_at) <= c.LUA_TNIL)
        arena.dupe(u8, baseOf(state)) catch outOfMemory(state)
    else
        arena.dupe(u8, fromCwd(state, checkString(state, cwd_at))) catch outOfMemory(state);
    c.lua_settop(state, cwd_at - 1);
    const input_at = option(state, 2, "stdin");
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
    const streams = streamOptionsOf(state);
    const command = arena.create(CommandRun) catch outOfMemory(state);
    command.* = .{
        .gpa = host.gpa,
        .arena = arena,
        .argv = argv,
        .keep = streams.keep,
        .cwd = cwd,
        .environ = environ,
        .input = input,
        .seconds = seconds,
        .read_limit = host.read_limit,
        .grace = host.exec_grace,
        .abort = host.vm.abort,
        .cancel = host.vm.cancel,
        .wait = .{ .ctx = command, .run = CommandRun.run },
    };
    if (streams.receives[0] or streams.receives[1]) return Streaming.start(state, host, command, streams.receives);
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

/// Validates `stdout` and `stderr` options and pushes the stream callbacks
/// (or nil) at `Streaming.functions_at`.
fn streamOptionsOf(state: State) struct { keep: [2]bool, receives: [2]bool } {
    c.lua_settop(state, 2);
    var keep: [2]bool = .{ true, true };
    var receives: [2]bool = .{ false, false };
    inline for (.{ "stdout", "stderr" }, 0..) |name, i| {
        const at = option(state, 2, name);
        switch (c.lua_type(state, at)) {
            c.LUA_TNONE, c.LUA_TNIL => {},
            c.LUA_TFUNCTION => receives[i] = true,
            c.LUA_TBOOLEAN => {
                if (c.lua_toboolean(state, at) != 0) {
                    _ = c.luaL_argerror(state, 2, name ++ " must be false or a function");
                    unreachable;
                }
                keep[i] = false;
            },
            else => {
                _ = c.luaL_argerror(state, 2, name ++ " must be false or a function");
                unreachable;
            },
        }
        c.lua_settop(state, at);
    }
    std.debug.assert(c.lua_gettop(state) == Streaming.functions_at + 1);
    return .{ .keep = keep, .receives = receives };
}

/// Output on its way from the command's pipes to Lua functions. The command
/// waits while the buffer is full.
const Stream = struct {
    receives: [2]bool,
    buffer: [2]Chunk = undefined,
    chunks: std.Io.Queue(Chunk) = undefined,
    /// Set to end the command early.
    stop: Latch = .{},
    /// Pipe reads that wait for space in the buffer.
    blocked: std.atomic.Value(u32) = .init(0),
    passed: std.atomic.Value(u64) = .init(0),

    const Chunk = struct {
        source: u1,
        len: u16,
        bytes: [16 * 1024]u8,
    };

    fn read(self: *Stream, io: std.Io, file: std.Io.File, source: u1) !void {
        var chunk: Chunk = .{ .source = source, .len = 0, .bytes = undefined };
        while (true) {
            const size = file.readStreaming(io, &.{&chunk.bytes}) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            if (size == 0) continue;
            chunk.len = @intCast(size);
            _ = self.blocked.fetchAdd(1, .acq_rel);
            defer _ = self.blocked.fetchSub(1, .acq_rel);
            try self.chunks.putOne(io, chunk);
            _ = self.passed.fetchAdd(1, .acq_rel);
        }
    }

    /// Whether output moved since `seen`, or waits for a function.
    fn moved(self: *const Stream, seen: *u64) bool {
        const waiting = self.blocked.load(.acquire) > 0;
        const passed = self.passed.load(.acquire);
        defer seen.* = passed;
        return waiting or passed != seen.*;
    }
};

/// A command whose output goes to Lua functions while it runs.
const Streaming = struct {
    host: *Host,
    command: *CommandRun,
    stream: Stream,
    task: ?std.Io.Future(void) = null,
    chunk: ?Stream.Chunk = null,
    owned: Host.Job.Owned = .{ .end = end },
    wait: LuaActor.Wait,

    const functions_at = 3;

    fn start(state: State, host: *Host, command: *CommandRun, receives: [2]bool) c_int {
        const self = command.arena.create(Streaming) catch outOfMemory(state);
        self.* = .{
            .host = host,
            .command = command,
            .stream = .{ .receives = receives },
            .wait = .{ .ctx = self, .run = next },
        };
        self.stream.chunks = .init(&self.stream.buffer);
        command.stream = &self.stream;
        self.task = host.io.concurrent(run, .{ self, host.io }) catch |err| return fail(state, command.argv[0], err);
        if (host.job() != null) {
            host.own(&self.owned);
            if (host.lua_actor.canWait(state)) return self.waitNext(state);
        }
        return self.runHere(state);
    }

    fn run(self: *Streaming, io: std.Io) void {
        self.command.outcome = self.command.execute(io);
        self.stream.chunks.close(io);
    }

    fn awaitTask(self: *Streaming, io: std.Io) void {
        if (self.task) |*task| {
            task.await(io);
            self.task = null;
        }
    }

    fn end(owned: *Host.Job.Owned, io: std.Io) void {
        const self: *Streaming = @alignCast(@fieldParentPtr("owned", owned));
        self.stream.stop.set(io);
        self.awaitTask(io);
        self.command.outcome.clear(self.command.gpa);
    }

    /// Runs on another task while Lua waits.
    fn next(ctx: *anyopaque, io: std.Io) void {
        const self: *Streaming = @ptrCast(@alignCast(ctx));
        self.chunk = self.stream.chunks.getOneUncancelable(io) catch |err| switch (err) {
            error.Closed => null,
        };
    }

    fn stopTask(ctx: *anyopaque, io: std.Io) void {
        const self: *Streaming = @ptrCast(@alignCast(ctx));
        self.stream.stop.set(io);
        self.awaitTask(io);
        self.command.outcome.clear(self.command.gpa);
    }

    fn waitNext(self: *Streaming, state: State) c_int {
        return self.host.lua_actor.wait(state, &self.wait, received, @intCast(@intFromPtr(self)));
    }

    fn received(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Streaming = @ptrFromInt(@as(usize, @intCast(context)));
        if (self.host.lua_actor.running) |req| {
            if (req.isCanceledTask()) {
                self.host.vm.raiseIfStopped(state);
                lua.raise(state, "canceled", .{});
            }
        }
        if (!self.pushCall(state)) return self.push(state);
        const status = c.lua_pcallk(state, 1, 0, 0, context, passed);
        return passed(state, status, context);
    }

    fn passed(state_or_null: ?State, status: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Streaming = @ptrFromInt(@as(usize, @intCast(context)));
        if (status != c.LUA_OK and status != c.LUA_YIELD) {
            self.wait = .{ .ctx = self, .run = stopTask };
            return self.host.lua_actor.wait(state, &self.wait, raiseError, @intCast(@intFromPtr(self)));
        }
        return self.waitNext(state);
    }

    fn raiseError(state_or_null: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
        return c.lua_error(state_or_null orelse return 0);
    }

    /// Runs the command where Lua cannot wait, such as in a coroutine.
    fn runHere(self: *Streaming, state: State) c_int {
        const io = self.host.io;
        while (true) {
            next(self, io);
            if (!self.pushCall(state)) return self.push(state);
            if (c.lua_pcallk(state, 1, 0, 0, 0, null) == c.LUA_OK) continue;
            end(&self.owned, io);
            return c.lua_error(state);
        }
    }

    /// Pushes the function for the next chunk and its text. False when the
    /// command ended.
    fn pushCall(self: *Streaming, state: State) bool {
        const chunk = if (self.chunk) |*chunk| chunk else return false;
        c.lua_settop(state, functions_at + 1);
        c.lua_pushvalue(state, functions_at + @as(c_int, chunk.source));
        lua.pushString(state, chunk.bytes[0..chunk.len]);
        return true;
    }

    fn push(self: *Streaming, state: State) c_int {
        self.awaitTask(self.host.io);
        return self.command.push(state);
    }
};

const CommandRun = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    keep: [2]bool,
    cwd: []const u8,
    environ: ?*const std.process.Environ.Map,
    input: []const u8,
    seconds: f64,
    read_limit: usize,
    grace: std.Io.Duration,
    abort: ?*const Latch,
    cancel: ?*const Latch,
    /// Receives the output that goes to Lua functions.
    stream: ?*Stream = null,
    outcome: Outcome = .none,
    wait: LuaActor.Wait,

    const Outcome = union(enum) {
        none,
        ok: struct { term: std.process.Child.Term, timed_out: bool, stdout: []u8, stderr: []u8 },
        aborted,
        too_long,
        oom,
        err: anyerror,

        fn clear(self: *Outcome, gpa: std.mem.Allocator) void {
            switch (self.*) {
                .ok => |ok| {
                    gpa.free(ok.stdout);
                    gpa.free(ok.stderr);
                },
                else => {},
            }
            self.* = .none;
        }
    };

    fn run(ctx: *anyopaque, io: std.Io) void {
        const self: *CommandRun = @ptrCast(@alignCast(ctx));
        self.outcome = self.execute(io);
    }

    fn execute(self: *const CommandRun, io: std.Io) Outcome {
        if (self.abort) |latch| if (latch.isSet()) return .aborted;
        if (self.cancel) |latch| if (latch.isSet()) return .aborted;
        var child = std.process.spawn(io, .{
            .argv = self.argv,
            .cwd = if (self.cwd.len > 0) .{ .path = self.cwd } else .inherit,
            .environ_map = self.environ,
            .stdin = .pipe,
            .stdout = if (self.keep[0]) .pipe else .ignore,
            .stderr = if (self.keep[1]) .pipe else .ignore,
            .pgid = 0,
        }) catch |err| return .{ .err = err };
        const stdin = child.stdin.?;
        const outputs: [2]?std.Io.File = .{ child.stdout, child.stderr };
        child.stdin = null;
        child.stdout = null;
        child.stderr = null;
        defer for (outputs) |output| if (output) |file| file.close(io);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        var err_out: std.ArrayList(u8) = .empty;
        defer err_out.deinit(self.gpa);
        var collected: Collected = .{};
        self.collect(io, &child, stdin, outputs, .{ &out, &err_out }, &collected);
        if (collected.stopped == .aborted) return .aborted;
        if (collected.too_long) return .too_long;
        if (collected.read_err) |err| return if (err == error.OutOfMemory) .oom else .{ .err = err };
        const term = collected.exited.? catch |err| return .{ .err = err };
        const stdout_text = out.toOwnedSlice(self.gpa) catch return .oom;
        const stderr_text = err_out.toOwnedSlice(self.gpa) catch {
            self.gpa.free(stdout_text);
            return .oom;
        };
        return .{ .ok = .{
            .term = term,
            .timed_out = collected.stopped == .timed_out,
            .stdout = stdout_text,
            .stderr = stderr_text,
        } };
    }

    const Collected = struct {
        exited: ?std.process.Child.WaitError!std.process.Child.Term = null,
        stopped: ?Stop = null,
        too_long: bool = false,
        read_err: ?anyerror = null,

        /// The output does not matter once the command failed.
        fn failed(self: *const Collected) bool {
            return self.stopped != null or self.too_long or self.read_err != null;
        }
    };

    const Done = union(enum) {
        input: void,
        stdout: anyerror!void,
        stderr: anyerror!void,
        exited: std.process.Child.WaitError!std.process.Child.Term,
        stop: Stop,
        grace: void,
        drain: void,
    };

    fn readOutput(
        self: *const CommandRun,
        io: std.Io,
        file: std.Io.File,
        into: *std.ArrayList(u8),
        source: u1,
    ) anyerror!void {
        if (self.stream) |stream| if (stream.receives[source]) return stream.read(io, file, source);
        return readAll(self.gpa, io, file, into, self.read_limit);
    }

    /// After a stop or a failed read, it stops reading, since the command's
    /// child processes can keep the output open. After the command exits,
    /// pipes get a brief drain grace before remaining children are killed and
    /// reading stops so the real exit result is kept. Reading continues while
    /// output is still being delivered to a Lua function. A timeout sends
    /// SIGTERM to the command's process group and SIGKILL after a grace period.
    fn collect(
        self: *const CommandRun,
        io: std.Io,
        child: *std.process.Child,
        stdin: std.Io.File,
        outputs: [2]?std.Io.File,
        into: [2]*std.ArrayList(u8),
        collected: *Collected,
    ) void {
        const pid = child.id.?;
        var done_buffer: [9]Done = undefined;
        var select: std.Io.Select(Done) = .init(io, &done_buffer);
        defer select.cancelDiscard();
        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = .fromNanoseconds(@intFromFloat(self.seconds * std.time.ns_per_s)),
            .clock = .awake,
        } };
        var stdin_taken = false;
        var waiting = false;
        const started = start: {
            select.concurrent(.input, writeInput, .{ io, stdin, self.input }) catch break :start false;
            stdin_taken = true;
            if (outputs[0]) |file| {
                select.concurrent(.stdout, readOutput, .{ self, io, file, into[0], 0 }) catch break :start false;
            }
            if (outputs[1]) |file| {
                select.concurrent(.stderr, readOutput, .{ self, io, file, into[1], 1 }) catch break :start false;
            }
            select.concurrent(.exited, std.process.Child.wait, .{ child, io }) catch break :start false;
            waiting = true;
            select.concurrent(.stop, waitForStop, .{ io, self.abort, timeout }) catch break :start false;
            if (self.cancel) |cancel| {
                select.concurrent(.stop, waitForStop, .{ io, cancel, .none }) catch break :start false;
            }
            if (self.stream) |stream| {
                select.concurrent(.stop, waitForStop, .{ io, &stream.stop, .none }) catch break :start false;
            }
            break :start true;
        };
        if (!started) {
            if (!stdin_taken) stdin.close(io);
            collected.stopped = .aborted;
            killGroup(pid);
            if (!waiting) {
                collected.exited = child.wait(io);
                return;
            }
        }
        var reads: u2 = @as(u2, @intFromBool(outputs[0] == null)) + @intFromBool(outputs[1] == null);
        var killed = false;
        var canceled = false;
        var passed: u64 = 0;
        while (collected.exited == null or (reads < 2 and !collected.failed())) {
            const next = select.await() catch |err| switch (err) {
                // Once killed, the command ends soon. Its exit is awaited to reap it.
                error.Canceled => {
                    canceled = true;
                    if (collected.stopped == null) collected.stopped = .aborted;
                    if (collected.exited == null and !killed) killGroup(pid);
                    killed = true;
                    continue;
                },
            };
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
                .exited => |result| {
                    collected.exited = result;
                    if (reads < 2 and !collected.failed()) {
                        select.concurrent(.drain, drainGrace, .{io}) catch {
                            if (!killed) {
                                killGroup(pid);
                                killed = true;
                            }
                            break;
                        };
                    }
                },
                .drain => {
                    if (!killed) {
                        killGroup(pid);
                        killed = true;
                    }

                    const stream = self.stream orelse break;
                    if (!stream.moved(&passed)) break;
                    select.concurrent(.drain, drainGrace, .{io}) catch break;
                },
                .stop => |why| if (collected.stopped == null) {
                    collected.stopped = why;
                    if (collected.exited != null) continue;
                    switch (why) {
                        .aborted => {
                            killGroup(pid);
                            killed = true;
                        },
                        .timed_out => {
                            signalGroup(pid, .TERM);
                            select.concurrent(.grace, graceful, .{ io, self.grace }) catch {
                                killGroup(pid);
                                killed = true;
                            };
                        },
                    }
                },
                .grace => if (collected.exited == null and !killed) {
                    killGroup(pid);
                    killed = true;
                },
            }
        }
        // The command's children may outlive it after a timeout.
        if (collected.stopped == .timed_out and !killed) killGroup(pid);
        // The output is read after the reads end.
        select.cancelDiscard();
        if (canceled) io.recancel();
    }

    fn push(self: *CommandRun, state: State) c_int {
        const subject = self.argv[0];
        switch (self.outcome) {
            .none => unreachable,
            .aborted => return failWith(state, subject, "aborted"),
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
                const stdout_text = self.arena.dupe(u8, ok.stdout) catch {
                    self.outcome.clear(self.gpa);
                    outOfMemory(state);
                };
                const stderr_text = self.arena.dupe(u8, ok.stderr) catch {
                    self.outcome.clear(self.gpa);
                    outOfMemory(state);
                };
                self.outcome.clear(self.gpa);
                const signal_name: ?[]const u8 = switch (ok.term) {
                    .signal => |signal| (if (std.enums.tagName(std.posix.SIG, signal)) |name|
                        self.arena.print("SIG{s}", .{name})
                    else
                        self.arena.print("SIG{d}", .{@backingInt(signal)})) catch outOfMemory(state),
                    else => null,
                };
                const code: c.lua_Integer = switch (ok.term) {
                    .exited => |code| code,
                    else => -1,
                };
                lua.push(state, .{
                    .signal = signal_name,
                    .code = code,
                    .timed_out = ok.timed_out,
                    .ok = code == 0 and !ok.timed_out,
                    .stdout = stdout_text,
                    .stderr = stderr_text,
                });
                return 1;
            },
        }
    }
};

/// Cancels every task in table arg 1 (skipping optional integer index arg 2)
/// and then invokes `close_fn` on each one in C via `lua_callk`, so the VM
/// instruction count hook cannot interrupt teardown mid-loop.
/// Upvalues: 1 = cancel_fn, 2 = close_fn.
fn luaCloseAllTasks(raw: ?State) callconv(.c) c_int {
    const state = raw orelse return 0;
    const n = c.luaL_len(state, 1);
    const skip: c.lua_Integer = if (c.lua_type(state, 2) == c.LUA_TNUMBER) c.lua_tointegerx(state, 2, null) else 0;
    var i: c.lua_Integer = 1;
    while (i <= n) : (i += 1) {
        if (i == skip) continue;
        c.luaL_checkstack(state, 2, "not enough stack space");
        c.lua_pushvalue(state, c.lua_upvalueindex(1));
        _ = c.lua_rawgeti(state, 1, i);
        c.lua_callk(state, 1, 0, 0, null);
    }
    return closeAllNext(state, c.LUA_OK, 1);
}

fn closeAllNext(raw: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
    const state = raw orelse return 0;
    const n = c.luaL_len(state, 1);
    const skip: c.lua_Integer = if (c.lua_type(state, 2) == c.LUA_TNUMBER) c.lua_tointegerx(state, 2, null) else 0;
    var i: c.lua_Integer = @intCast(context);
    while (i <= n) : (i += 1) {
        if (i == skip) continue;
        c.luaL_checkstack(state, 2, "not enough stack space");
        c.lua_pushvalue(state, c.lua_upvalueindex(2));
        _ = c.lua_rawgeti(state, 1, i);
        c.lua_callk(state, 1, 0, @intCast(i + 1), closeAllNext);
    }
    return 0;
}

/// Installs `all`, `race`, and `timeout` onto the async table `name`, such
/// as `jig.async`. Error messages include `name`.
/// Expects stack `[..., async_tbl, sleep_fn, cancel_fn, close_fn]` with `start`
/// and `waitany` already present on `async_tbl`. Pops `sleep_fn`, `cancel_fn`,
/// and `close_fn`, leaving `async_tbl` on top of the stack.
pub fn installAsyncCombinators(state: State, name: []const u8) void {
    const combinators_src =
        \\local async_tbl, start, waitany, sleep, close_task, close_all, name = ...
        \\local select, type, error, setmetatable = select, type, error, setmetatable
        \\local unpack = table.unpack
        \\local math_huge = math.huge
        \\local max_timeout = 1e9
        \\
        \\function async_tbl.all(...)
        \\  local n = select("#", ...)
        \\  local fns = {}
        \\  for i = 1, n do
        \\    local fn = select(i, ...)
        \\    if type(fn) ~= "function" then
        \\      error(name .. ".all expects function arguments", 2)
        \\    end
        \\    fns[i] = fn
        \\  end
        \\  if n == 0 then return {}, {} end
        \\  local tasks = {}
        \\  local guard <close> = setmetatable({}, {
        \\    __close = function() close_all(tasks) end,
        \\  })
        \\  for i = 1, n do
        \\    tasks[i] = start(fns[i])
        \\  end
        \\  local results, errors = {}, {}
        \\  for i = 1, n do
        \\    local ok, val = tasks[i]:wait()
        \\    if ok then
        \\      results[i] = val
        \\    else
        \\      errors[i] = val
        \\    end
        \\  end
        \\  return results, errors
        \\end
        \\
        \\function async_tbl.race(...)
        \\  local n = select("#", ...)
        \\  if n == 0 then
        \\    error(name .. ".race expects at least one function", 2)
        \\  end
        \\  local fns = {}
        \\  for i = 1, n do
        \\    local fn = select(i, ...)
        \\    if type(fn) ~= "function" then
        \\      error(name .. ".race expects function arguments", 2)
        \\    end
        \\    fns[i] = fn
        \\  end
        \\  local tasks = {}
        \\  local guard <close> = setmetatable({}, {
        \\    __close = function() close_all(tasks) end,
        \\  })
        \\  for i = 1, n do
        \\    tasks[i] = start(fns[i])
        \\  end
        \\  local winner = waitany(unpack(tasks, 1, n))
        \\  local winner_idx
        \\  for i = 1, n do
        \\    if tasks[i] == winner then
        \\      winner_idx = i
        \\      break
        \\    end
        \\  end
        \\  close_all(tasks, winner_idx)
        \\  return winner_idx, winner:wait()
        \\end
        \\
        \\function async_tbl.timeout(seconds, fn)
        \\  local invalid = type(seconds) ~= "number" or seconds ~= seconds or
        \\    seconds < 0 or seconds == math_huge or seconds > max_timeout
        \\  if invalid then
        \\    error(name .. ".timeout: seconds must be a finite non-negative number", 2)
        \\  end
        \\  if type(fn) ~= "function" then
        \\    error(name .. ".timeout expects a function", 2)
        \\  end
        \\  local work <close> = start(fn)
        \\  local timer <close> = start(function()
        \\    sleep(seconds)
        \\  end)
        \\  local winner = waitany(work, timer)
        \\  if winner == work then
        \\    timer:cancel()
        \\    close_task(timer)
        \\    return work:wait()
        \\  end
        \\  work:cancel()
        \\  close_task(work)
        \\  return false, "timeout"
        \\end
    ;
    const base = c.lua_gettop(state) - 3;
    if (c.luaL_loadbufferx(state, combinators_src, combinators_src.len, "=jig", "t") != c.LUA_OK) {
        _ = c.lua_error(state);
    }
    c.lua_pushvalue(state, base);
    _ = c.lua_getfield(state, base, "start");
    _ = c.lua_getfield(state, base, "waitany");
    c.lua_pushvalue(state, base + 1);
    c.lua_pushvalue(state, base + 3);
    c.lua_pushvalue(state, base + 2);
    c.lua_pushvalue(state, base + 3);
    c.lua_pushcclosure(state, luaCloseAllTasks, 2);
    lua.pushString(state, name);
    c.lua_callk(state, 7, 0, 0, null);
    c.lua_settop(state, base);
}

/// Pushes `{ os = ..., arch = ... }` onto the Lua stack.
pub fn pushPlatformTable(state: State) void {
    c.lua_createtable(state, 0, 2);
    lua.pushString(state, @tagName(builtin.os.tag));
    c.lua_setfield(state, -2, "os");
    lua.pushString(state, @tagName(builtin.cpu.arch));
    c.lua_setfield(state, -2, "arch");
}

/// Pushes the `jig.crypto` table (`randomuuid`, `randombytes`, `sha256`) bound to `io_ptr`.
pub fn pushCryptoTable(state: State, io_ptr: *const std.Io) void {
    c.lua_createtable(state, 0, crypto_functions.len);
    inline for (crypto_functions) |entry| {
        c.lua_pushlightuserdata(state, @constCast(io_ptr));
        c.lua_pushcclosure(state, entry[1], 1);
        c.lua_setfield(state, -2, entry[0]);
    }
}

/// Pushes the `jig.time` table (`now`, `monotonic`, `sleep`, `date`).
/// `now`, `monotonic`, and `date` bind `io_ptr`; `sleep` binds `sleep_ctx`.
pub fn pushTimeTable(
    state: State,
    io_ptr: *const std.Io,
    sleep_fn: c.lua_CFunction,
    sleep_ctx: *anyopaque,
) void {
    c.lua_createtable(state, 0, time_functions.len);
    c.lua_pushlightuserdata(state, @constCast(io_ptr));
    c.lua_pushcclosure(state, timeNow, 1);
    c.lua_setfield(state, -2, "now");
    c.lua_pushlightuserdata(state, @constCast(io_ptr));
    c.lua_pushcclosure(state, timeMonotonic, 1);
    c.lua_setfield(state, -2, "monotonic");
    c.lua_pushlightuserdata(state, sleep_ctx);
    c.lua_pushcclosure(state, sleep_fn, 1);
    c.lua_setfield(state, -2, "sleep");
    c.lua_pushlightuserdata(state, @constCast(io_ptr));
    c.lua_pushcclosure(state, timeDate, 1);
    c.lua_setfield(state, -2, "date");
}

/// Validates and returns the `seconds` argument to `jig.time.sleep`.
pub fn parseSleepSeconds(state: State) f64 {
    if (c.lua_type(state, 1) != c.LUA_TNUMBER) {
        lua.raise(state, "jig.time.sleep: seconds must be a finite non-negative number", .{});
    }
    const seconds = c.lua_tonumberx(state, 1, null);
    if (!std.math.isFinite(seconds) or seconds < 0 or seconds > max_sleep_seconds) {
        lua.raise(state, "jig.time.sleep: seconds must be a finite non-negative number", .{});
    }
    return seconds;
}

/// Sleeps for `seconds` unless `abort`, `cancel`, or `io` cancellation wakes it early.
/// Returns `true` if the full duration elapsed, `false` if interrupted.
pub fn sleepInterruptible(
    io: std.Io,
    seconds: f64,
    abort: ?*const Latch,
    cancel: ?*const Latch,
) bool {
    if (abort) |latch| if (latch.isSet()) return false;
    if (cancel) |latch| if (latch.isSet()) return false;
    if (seconds <= 0) return true;
    const ns: i96 = @intFromFloat(@round(seconds * @as(f64, @floatFromInt(std.time.ns_per_s))));
    if (ns <= 0) return true;

    var wake: std.Io.Event = .unset;
    var abort_listener: Latch.Listener = .{ .event = &wake };
    var cancel_listener: Latch.Listener = .{ .event = &wake };
    if (abort) |latch| latch.listen(io, &abort_listener);
    defer if (abort) |latch| latch.unlisten(io, &abort_listener);
    if (cancel) |latch| latch.listen(io, &cancel_listener);
    defer if (cancel) |latch| latch.unlisten(io, &cancel_listener);
    if (wake.isSet()) return false;

    wake.waitTimeout(io, .{
        .duration = .{ .raw = .{ .nanoseconds = ns }, .clock = .awake },
    }) catch |err| switch (err) {
        error.Timeout => return true,
        error.Canceled => return false,
    };
    return false;
}

fn ioOf(state: State) std.Io {
    const ptr: *const std.Io = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    return ptr.*;
}

fn randomFill(state: State, buffer: []u8) void {
    ioOf(state).randomSecure(buffer) catch |err| lua.raise(state, "no random bytes: {t}", .{err});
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
    const len: usize = @intCast(count);
    var buf: c.luaL_Buffer = undefined;
    const ptr = c.luaL_buffinitsize(state, &buf, len);
    if (len > 0) randomFill(state, ptr[0..len]);
    c.luaL_pushresultsize(&buf, len);
    return 1;
}

fn cryptoSha256(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(checkString(state, 1), &digest, .{});
    lua.pushString(state, &std.fmt.bytesToHex(digest, .lower));
    return 1;
}

fn timeNow(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const ns = std.Io.Clock.real.now(ioOf(state)).nanoseconds;
    c.lua_pushnumber(state, @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(std.time.ns_per_s)));
    return 1;
}

fn timeMonotonic(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const ns = std.Io.Clock.awake.now(ioOf(state)).nanoseconds;
    c.lua_pushnumber(state, @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(std.time.ns_per_s)));
    return 1;
}

const SleepWait = struct {
    seconds: f64,
    abort: ?*const Latch,
    cancel: ?*const Latch,
    completed: bool = false,
    wait: LuaActor.Wait,

    fn run(raw: *anyopaque, io: std.Io) void {
        const self: *SleepWait = @ptrCast(@alignCast(raw));
        self.completed = sleepInterruptible(io, self.seconds, self.abort, self.cancel);
    }

    fn finish(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null.?;
        const self: *SleepWait = @ptrFromInt(@as(usize, @intCast(context)));
        c.lua_pushboolean(state, @intFromBool(self.completed));
        return 1;
    }
};

pub fn timeSleepHost(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const seconds = parseSleepSeconds(state);
    const host = Host.of(state);
    if (host.lua_actor.canWait(state)) {
        const work = host.jobArena().create(SleepWait) catch outOfMemory(state);
        work.* = .{
            .seconds = seconds,
            .abort = host.vm.abort,
            .cancel = host.vm.cancel,
            .wait = .{ .ctx = work, .run = SleepWait.run },
        };
        return host.lua_actor.wait(state, &work.wait, SleepWait.finish, @intCast(@intFromPtr(work)));
    }
    const ok = sleepInterruptible(host.io, seconds, host.vm.abort, host.vm.cancel);
    c.lua_pushboolean(state, @intFromBool(ok));
    return 1;
}

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn gmtime_r(time: *const c_long, result: *Tm) ?*Tm;
extern "c" fn localtime_r(time: *const c_long, result: *Tm) ?*Tm;
extern "c" fn strftime(buf: [*]u8, maxsize: usize, fmt: [*:0]const u8, tm: *const Tm) usize;

fn isValidDateSpecifier(ch: u8) bool {
    return std.mem.findScalar(u8, "aAbBcCdDeFgGhHIjmMnprRStTuUVwWxXyYzZ%", ch) != null;
}

fn timeDate(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    const fmt: []const u8 = if (c.lua_isnoneornil(state, 1))
        "!%Y-%m-%dT%H:%M:%SZ"
    else if (c.lua_type(state, 1) == c.LUA_TSTRING)
        lua.string(state, 1).?
    else
        lua.raise(state, "jig.time.date: format must be a string", .{});

    if (fmt.len > max_date_fmt_bytes) {
        lua.raise(state, "jig.time.date: format string is too long", .{});
    }
    if (std.mem.findScalar(u8, fmt, 0) != null) {
        lua.raise(state, "jig.time.date: format cannot contain NUL bytes", .{});
    }

    const secs_f: f64 = if (c.lua_isnoneornil(state, 2)) blk: {
        const ns = std.Io.Clock.real.now(ioOf(state)).nanoseconds;
        break :blk @as(f64, @floatFromInt(@divFloor(ns, std.time.ns_per_s)));
    } else if (c.lua_type(state, 2) == c.LUA_TNUMBER)
        c.lua_tonumberx(state, 2, null)
    else
        lua.raise(state, "jig.time.date: timestamp must be a finite number", .{});

    if (!std.math.isFinite(secs_f) or secs_f < min_date_timestamp or secs_f > max_date_timestamp) {
        lua.raise(state, "jig.time.date: timestamp out of range", .{});
    }
    const secs: c_long = @intFromFloat(@floor(secs_f));

    const utc = fmt.len > 0 and fmt[0] == '!';
    const spec = if (utc) fmt[1..] else fmt;

    var tm: Tm = undefined;
    const converted = if (utc) gmtime_r(&secs, &tm) else localtime_r(&secs, &tm);
    if (converted == null) lua.raise(state, "jig.time.date: timestamp out of range", .{});

    if (std.mem.eql(u8, spec, "*t")) {
        c.lua_createtable(state, 0, 9);
        c.lua_pushinteger(state, tm.year + 1900);
        c.lua_setfield(state, -2, "year");
        c.lua_pushinteger(state, tm.mon + 1);
        c.lua_setfield(state, -2, "month");
        c.lua_pushinteger(state, tm.mday);
        c.lua_setfield(state, -2, "day");
        c.lua_pushinteger(state, tm.hour);
        c.lua_setfield(state, -2, "hour");
        c.lua_pushinteger(state, tm.min);
        c.lua_setfield(state, -2, "min");
        c.lua_pushinteger(state, tm.sec);
        c.lua_setfield(state, -2, "sec");
        c.lua_pushinteger(state, tm.wday + 1);
        c.lua_setfield(state, -2, "wday");
        c.lua_pushinteger(state, tm.yday + 1);
        c.lua_setfield(state, -2, "yday");
        c.lua_pushboolean(state, @intFromBool(tm.isdst > 0));
        c.lua_setfield(state, -2, "isdst");
        return 1;
    }

    var idx: usize = 0;
    while (idx < spec.len) : (idx += 1) {
        if (spec[idx] != '%') continue;
        if (idx + 1 >= spec.len or !isValidDateSpecifier(spec[idx + 1])) {
            lua.raise(state, "jig.time.date: invalid conversion specifier in format", .{});
        }
        idx += 1;
    }

    if (spec.len == 0) {
        lua.pushString(state, "");
        return 1;
    }

    var fmt_z: [max_date_fmt_bytes + 1]u8 = undefined;
    @memcpy(fmt_z[0..spec.len], spec);
    fmt_z[spec.len] = 0;

    var out: [1024]u8 = undefined;
    const written = strftime(&out, out.len, @ptrCast(&fmt_z), &tm);
    if (written == 0) lua.raise(state, "jig.time.date: formatted result is too long", .{});
    lua.pushString(state, out[0..written]);
    return 1;
}

/// Parses and validates a `jig.models.text(req)` input table at `index` into `arena`.
/// Raises on invalid argument types or values.
pub fn parseModelTextRequest(state: State, index: c_int, arena: std.mem.Allocator) provider.ChatRequest {
    const abs = c.lua_absindex(state, index);
    if (c.lua_type(state, abs) != c.LUA_TTABLE) lua.raise(state, "jig.models.text takes a table", .{});

    var model_name: ?[]const u8 = null;
    switch (c.lua_getfield(state, abs, "model")) {
        c.LUA_TNIL => {},
        c.LUA_TSTRING => model_name = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state),
        else => lua.raise(state, "jig.models.text: model must be a string", .{}),
    }
    c.lua_pop(state, 1);

    var system: []const u8 = "";
    switch (c.lua_getfield(state, abs, "system")) {
        c.LUA_TNIL => {},
        c.LUA_TSTRING => system = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state),
        else => lua.raise(state, "jig.models.text: system must be a string", .{}),
    }
    c.lua_pop(state, 1);

    var prompt: ?[]const u8 = null;
    switch (c.lua_getfield(state, abs, "prompt")) {
        c.LUA_TNIL => {},
        c.LUA_TSTRING => prompt = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state),
        else => lua.raise(state, "jig.models.text: prompt must be a string", .{}),
    }
    c.lua_pop(state, 1);

    var messages_list: std.ArrayList(provider.Message) = .empty;
    switch (c.lua_getfield(state, abs, "messages")) {
        c.LUA_TNIL => {},
        c.LUA_TTABLE => {
            if (prompt != null) lua.raise(state, "jig.models.text: pass either prompt or messages, not both", .{});
            const len: usize = @intCast(c.luaL_len(state, -1));
            if (len == 0) lua.raise(state, "jig.models.text: messages must not be empty", .{});
            messages_list.ensureTotalCapacity(arena, len) catch outOfMemory(state);
            for (1..len + 1) |i| {
                if (c.lua_geti(state, -1, @intCast(i)) != c.LUA_TTABLE) {
                    lua.raise(state, "jig.models.text: messages[{d}] must be a table", .{i});
                }
                if (c.lua_getfield(state, -1, "role") != c.LUA_TSTRING) {
                    lua.raise(state, "jig.models.text: messages[{d}].role must be \"user\" or \"assistant\"", .{i});
                }
                const role = lua.string(state, -1).?;
                c.lua_pop(state, 1);
                if (c.lua_getfield(state, -1, "text") != c.LUA_TSTRING) {
                    lua.raise(state, "jig.models.text: messages[{d}].text must be a string", .{i});
                }
                const text = arena.dupe(u8, lua.string(state, -1).?) catch outOfMemory(state);
                c.lua_pop(state, 1);
                if (std.mem.eql(u8, role, "user")) {
                    messages_list.appendAssumeCapacity(.{ .user = .{ .text = text } });
                } else if (std.mem.eql(u8, role, "assistant")) {
                    messages_list.appendAssumeCapacity(.{ .assistant = .{ .text = text, .tool_calls = &.{} } });
                } else {
                    lua.raise(state, "jig.models.text: messages[{d}].role must be \"user\" or \"assistant\"", .{i});
                }
                c.lua_pop(state, 1);
            }
        },
        else => lua.raise(state, "jig.models.text: messages must be a table", .{}),
    }
    c.lua_pop(state, 1);

    if (prompt) |text| {
        messages_list.append(arena, .{ .user = .{ .text = text } }) catch outOfMemory(state);
    } else if (messages_list.items.len == 0) {
        lua.raise(state, "jig.models.text: prompt or messages is required", .{});
    }

    var thinking: protocol.Level = .off;
    switch (c.lua_getfield(state, abs, "thinking")) {
        c.LUA_TNIL => {},
        c.LUA_TSTRING => thinking = std.meta.stringToEnum(protocol.Level, lua.string(state, -1).?) orelse
            lua.raise(state, "jig.models.text: thinking must be one of off, low, medium, high, max", .{}),
        else => lua.raise(state, "jig.models.text: thinking must be one of off, low, medium, high, max", .{}),
    }
    c.lua_pop(state, 1);

    var max_output: ?u32 = null;
    switch (c.lua_getfield(state, abs, "max_output")) {
        c.LUA_TNIL => {},
        c.LUA_TNUMBER => {
            var is_int: c_int = 0;
            const raw = c.lua_tointegerx(state, -1, &is_int);
            if (is_int == 0 or raw <= 0 or raw > std.math.maxInt(u32)) {
                lua.raise(state, "jig.models.text: max_output must be a positive integer", .{});
            }
            max_output = @intCast(raw);
        },
        else => lua.raise(state, "jig.models.text: max_output must be a positive integer", .{}),
    }
    c.lua_pop(state, 1);

    var timeout_seconds: f64 = default_model_text_timeout;
    switch (c.lua_getfield(state, abs, "timeout")) {
        c.LUA_TNIL => {},
        c.LUA_TNUMBER => {
            timeout_seconds = c.lua_tonumberx(state, -1, null);
            const valid_timeout = std.math.isFinite(timeout_seconds) and
                timeout_seconds > 0 and timeout_seconds <= max_model_text_timeout;
            if (!valid_timeout) {
                lua.raise(state, "jig.models.text: timeout must be a positive finite number", .{});
            }
        },
        else => lua.raise(state, "jig.models.text: timeout must be a positive finite number", .{}),
    }
    c.lua_pop(state, 1);

    const schema: ?[]const u8 = switch (c.lua_getfield(state, abs, "schema")) {
        c.LUA_TNIL => null,
        c.LUA_TTABLE => blk: {
            if (c.lua_getfield(state, -1, "type") != c.LUA_TSTRING or
                !std.mem.eql(u8, lua.string(state, -1) orelse "", "object"))
            {
                lua.raise(state, "jig.models.text: schema.type must be \"object\"", .{});
            }
            c.lua_pop(state, 1);
            break :blk json: {
                var problem: []const u8 = "";
                break :json lua.toJson(arena, state, c.lua_absindex(state, -1), &problem) catch |err| switch (err) {
                    error.OutOfMemory => outOfMemory(state),
                    error.Unsupported => lua.raise(state, "jig.models.text: schema: {s}", .{problem}),
                };
            };
        },
        else => lua.raise(state, "jig.models.text: schema must be a table", .{}),
    };
    c.lua_pop(state, 1);

    return .{
        .model = model_name,
        .system = system,
        .schema = schema,
        .messages = messages_list.items,
        .thinking = thinking,
        .max_output = max_output,
        .timeout_ns = @intFromFloat(timeout_seconds * @as(f64, @floatFromInt(std.time.ns_per_s))),
    };
}

/// Pushes a `jig.models.text` result as `reply, nil` on success or `nil, err` on failure.
pub fn pushChatOutcomePair(state: State, outcome: provider.ChatOutcome) void {
    switch (outcome) {
        .ok => |reply| {
            lua.push(state, .{
                .text = reply.text,
                .thinking = reply.thinking,
                .finish = reply.finish,
                .model = reply.model,
                .usage = .{
                    .input = reply.usage.input,
                    .output = reply.usage.output,
                    .cache_read = reply.usage.cache_read,
                    .cache_write = reply.usage.cache_write,
                },
            });
            if (reply.data) |data| {
                lua.pushJson(state, data);
                c.lua_setfield(state, -2, "data");
            }
            c.lua_pushnil(state);
        },
        .err => |message| {
            c.lua_pushnil(state);
            lua.pushString(state, message);
        },
        .oom => outOfMemory(state),
    }
}

/// Parses and validates a `jig.models.transcribe(req)` input table at `index` into `arena`.
pub fn parseModelTranscribeRequest(
    state: State,
    index: c_int,
    arena: std.mem.Allocator,
) provider.TranscribeRequest {
    const abs = c.lua_absindex(state, index);
    if (c.lua_type(state, abs) != c.LUA_TTABLE) lua.raise(state, "jig.models.transcribe takes a table", .{});

    const data: []const u8 = switch (c.lua_getfield(state, abs, "data")) {
        c.LUA_TSTRING => blk: {
            const raw = lua.string(state, -1) orelse "";
            if (raw.len == 0) lua.raise(state, "jig.models.transcribe: data must not be empty", .{});
            if (raw.len > 16 * 1024 * 1024) lua.raise(state, "jig.models.transcribe: data exceeds 16 MiB", .{});
            break :blk arena.dupe(u8, raw) catch outOfMemory(state);
        },
        else => lua.raise(state, "jig.models.transcribe: data must be a non-empty string", .{}),
    };
    c.lua_pop(state, 1);

    const media_type: []const u8 = switch (c.lua_getfield(state, abs, "media_type")) {
        c.LUA_TSTRING => blk: {
            const raw = lua.string(state, -1) orelse "";
            if (raw.len == 0) lua.raise(state, "jig.models.transcribe: media_type must not be empty", .{});
            break :blk arena.dupe(u8, raw) catch outOfMemory(state);
        },
        else => lua.raise(state, "jig.models.transcribe: media_type must be a non-empty string", .{}),
    };
    c.lua_pop(state, 1);

    const model_name: ?[]const u8 = switch (c.lua_getfield(state, abs, "model")) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => blk: {
            const raw = lua.string(state, -1) orelse "";
            if (raw.len == 0) lua.raise(state, "jig.models.transcribe: model must not be empty", .{});
            break :blk arena.dupe(u8, raw) catch outOfMemory(state);
        },
        else => lua.raise(state, "jig.models.transcribe: model must be a string", .{}),
    };
    c.lua_pop(state, 1);

    const language: ?[]const u8 = switch (c.lua_getfield(state, abs, "language")) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => arena.dupe(u8, lua.string(state, -1) orelse "") catch outOfMemory(state),
        else => lua.raise(state, "jig.models.transcribe: language must be a string", .{}),
    };
    c.lua_pop(state, 1);

    const prompt: ?[]const u8 = switch (c.lua_getfield(state, abs, "prompt")) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => arena.dupe(u8, lua.string(state, -1) orelse "") catch outOfMemory(state),
        else => lua.raise(state, "jig.models.transcribe: prompt must be a string", .{}),
    };
    c.lua_pop(state, 1);

    var timeout_seconds: f64 = default_model_text_timeout;
    switch (c.lua_getfield(state, abs, "timeout")) {
        c.LUA_TNIL => {},
        c.LUA_TNUMBER => {
            const seconds = c.lua_tonumberx(state, -1, null);
            if (!std.math.isFinite(seconds) or seconds <= 0 or seconds > max_model_text_timeout) {
                lua.raise(state, "jig.models.transcribe: timeout must be a positive finite number", .{});
            }
            timeout_seconds = seconds;
        },
        else => lua.raise(state, "jig.models.transcribe: timeout must be a positive finite number", .{}),
    }
    c.lua_pop(state, 1);

    return .{
        .model = model_name,
        .data = data,
        .media_type = media_type,
        .language = language,
        .prompt = prompt,
        .timeout_ns = @intFromFloat(timeout_seconds * @as(f64, @floatFromInt(std.time.ns_per_s))),
    };
}

/// Pushes a `jig.models.transcribe` result as `reply, nil` on success or `nil, err` on failure.
pub fn pushTranscribeOutcomePair(state: State, outcome: provider.TranscribeOutcome) void {
    switch (outcome) {
        .ok => |reply| {
            lua.push(state, .{
                .text = reply.text,
                .model = reply.model,
            });
            c.lua_pushnil(state);
        },
        .err => |message| {
            c.lua_pushnil(state);
            lua.pushString(state, message);
        },
        .oom => outOfMemory(state),
    }
}

const who_classify = "jig.models.classify";

/// Parses and validates a `jig.models.classify(req)` input table at `index` into `arena`.
pub fn parseModelClassifyRequest(
    state: State,
    index: c_int,
    arena: std.mem.Allocator,
) provider.ClassifyRequest.Query {
    const abs = c.lua_absindex(state, index);
    if (c.lua_type(state, abs) != c.LUA_TTABLE) lua.raise(state, who_classify ++ " takes a table", .{});
    checkClassifyFields(state, abs, &.{ "input", "questions", "model", "timeout" }, who_classify);
    const model = textField(state, arena, abs, "model", "model") orelse
        lua.raise(state, who_classify ++ ": model must be a non-empty string", .{});
    const input: []const u8 = switch (c.lua_getfield(state, abs, "input")) {
        c.LUA_TSTRING, c.LUA_TTABLE => input: {
            var problem: []const u8 = "";
            break :input lua.toJson(arena, state, c.lua_absindex(state, -1), &problem) catch |err| switch (err) {
                error.OutOfMemory => outOfMemory(state),
                error.Unsupported => lua.raise(state, who_classify ++ ": input: {s}", .{problem}),
            };
        },
        else => lua.raise(state, who_classify ++ ": input must be a string or a table", .{}),
    };
    c.lua_pop(state, 1);

    if (c.lua_getfield(state, abs, "questions") != c.LUA_TTABLE) {
        lua.raise(state, who_classify ++ ": questions must be a table", .{});
    }
    const questions = c.lua_absindex(state, -1);
    var list: std.ArrayList(provider.Question) = .empty;
    c.lua_pushnil(state);
    while (c.lua_next(state, questions) != 0) {
        if (c.lua_type(state, -2) != c.LUA_TSTRING) {
            lua.raise(state, who_classify ++ ": questions must map names to questions", .{});
        }
        const raw_name = lua.string(state, -2) orelse "";
        if (raw_name.len == 0) lua.raise(state, who_classify ++ ": question name must not be empty", .{});
        const name = arena.dupe(u8, raw_name) catch outOfMemory(state);
        list.append(arena, parseQuestion(state, arena, c.lua_absindex(state, -1), name)) catch outOfMemory(state);
        c.lua_pop(state, 1);
    }
    c.lua_pop(state, 1);
    if (list.items.len == 0) lua.raise(state, who_classify ++ ": questions must not be empty", .{});
    std.mem.sort(provider.Question, list.items, {}, orderByName(provider.Question));

    var timeout_seconds: f64 = default_model_text_timeout;
    const timeout_kind = c.lua_getfield(state, abs, "timeout");
    if (timeout_kind != c.LUA_TNIL) {
        if (timeout_kind == c.LUA_TNUMBER) timeout_seconds = c.lua_tonumberx(state, -1, null);
        const valid = timeout_kind == c.LUA_TNUMBER and std.math.isFinite(timeout_seconds) and
            timeout_seconds > 0 and timeout_seconds <= max_model_text_timeout;
        if (!valid) lua.raise(state, who_classify ++ ": timeout must be a positive finite number", .{});
    }
    c.lua_pop(state, 1);
    return .{
        .model = model,
        .input = input,
        .questions = list.items,
        .timeout_ns = @intFromFloat(timeout_seconds * @as(f64, @floatFromInt(std.time.ns_per_s))),
    };
}

fn orderByName(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn lessThan(_: void, a: T, b: T) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan;
}

/// Reads an optional non-empty string field of the table at `abs`. Errors
/// refer to the field as `label`.
fn textField(
    state: State,
    arena: std.mem.Allocator,
    abs: c_int,
    name: [:0]const u8,
    label: []const u8,
) ?[]const u8 {
    const kind = c.lua_getfield(state, abs, name);
    defer c.lua_settop(state, -2);
    if (kind == c.LUA_TNIL) return null;
    const text = if (kind == c.LUA_TSTRING) lua.string(state, -1) orelse "" else "";
    if (text.len == 0) lua.raise(state, who_classify ++ ": {s} must be a non-empty string", .{label});
    return arena.dupe(u8, text) catch outOfMemory(state);
}

fn checkClassifyFields(state: State, abs: c_int, allowed: []const []const u8, label: []const u8) void {
    c.lua_pushnil(state);
    while (c.lua_next(state, abs) != 0) {
        c.lua_pop(state, 1);
        if (c.lua_type(state, -1) != c.LUA_TSTRING) {
            lua.raise(state, "{s}: keys must be strings", .{label});
        }
        const key = lua.string(state, -1) orelse "";
        var ok = false;
        for (allowed) |known| {
            if (std.mem.eql(u8, key, known)) {
                ok = true;
                break;
            }
        }
        if (!ok) lua.raise(state, "{s}: unknown field {s}", .{ label, key });
    }
}

fn parseQuestion(state: State, arena: std.mem.Allocator, abs: c_int, name: []const u8) provider.Question {
    if (c.lua_type(state, abs) != c.LUA_TTABLE) {
        lua.raise(state, who_classify ++ ": the question {s} must be a table", .{name});
    }
    checkClassifyFields(state, abs, &.{ "prompt", "options", "levels", "yes", "no" }, who_classify);
    const prompt = textField(state, arena, abs, "prompt", "prompt") orelse
        lua.raise(state, who_classify ++ ": the question {s} needs a prompt", .{name});
    const yes = textField(state, arena, abs, "yes", "yes");
    const no = textField(state, arena, abs, "no", "no");
    const options = parseOptions(state, arena, abs, name);
    const levels = parseLevels(state, arena, abs, name);
    const given = @as(u8, @intFromBool(options != null)) + @intFromBool(levels != null) +
        @intFromBool(yes != null or no != null);
    if (given > 1) lua.raise(
        state,
        who_classify ++ ": the question {s} can have only one of options, levels, or yes and no",
        .{name},
    );
    return .{ .name = name, .prompt = prompt, .kind = if (options) |list|
        .{ .choice = list }
    else if (levels) |list|
        .{ .rating = list }
    else
        .{ .yesno = .{ .yes = yes, .no = no } } };
}

fn parseLevels(state: State, arena: std.mem.Allocator, abs: c_int, name: []const u8) ?[]const []const u8 {
    const kind = c.lua_getfield(state, abs, "levels");
    defer c.lua_settop(state, -2);
    if (kind == c.LUA_TNIL) return null;
    if (kind != c.LUA_TTABLE) lua.raise(state, who_classify ++ ": levels of {s} must be a list", .{name});
    return readNames(state, arena, name, "levels");
}

fn parseOptions(
    state: State,
    arena: std.mem.Allocator,
    abs: c_int,
    name: []const u8,
) ?[]const provider.Question.Option {
    const Option = provider.Question.Option;
    const kind = c.lua_getfield(state, abs, "options");
    defer c.lua_settop(state, -2);
    if (kind == c.LUA_TNIL) return null;
    if (kind != c.LUA_TTABLE) lua.raise(state, who_classify ++ ": options of {s} must be a table", .{name});
    if (c.lua_rawlen(state, -1) > 0) {
        const names = readNames(state, arena, name, "options");
        const list = arena.alloc(Option, names.len) catch outOfMemory(state);
        for (names, list, 0..) |text, *slot, at| {
            for (names[0..at]) |earlier| if (std.mem.eql(u8, earlier, text)) {
                lua.raise(state, who_classify ++ ": options of {s} has {s} twice", .{ name, text });
            };
            slot.* = .{ .name = text };
        }
        return list;
    }
    const table = c.lua_absindex(state, -1);
    var list: std.ArrayList(Option) = .empty;
    c.lua_pushnil(state);
    while (c.lua_next(state, table) != 0) {
        if (c.lua_type(state, -2) != c.LUA_TSTRING or c.lua_type(state, -1) != c.LUA_TSTRING) {
            lua.raise(state, who_classify ++ ": options of {s} must map names to descriptions", .{name});
        }
        const option_name = lua.string(state, -2) orelse "";
        if (option_name.len == 0) {
            lua.raise(state, who_classify ++ ": options of {s} must have non-empty names", .{name});
        }
        list.append(arena, .{
            .name = arena.dupe(u8, option_name) catch outOfMemory(state),
            .description = arena.dupe(u8, lua.string(state, -1) orelse "") catch outOfMemory(state),
        }) catch outOfMemory(state);
        c.lua_pop(state, 1);
    }
    if (list.items.len < 2) lua.raise(state, who_classify ++ ": options of {s} needs at least 2 entries", .{name});
    std.mem.sort(Option, list.items, {}, orderByName(Option));
    return list.items;
}

/// Reads the list of non-empty strings on top of the stack.
fn readNames(state: State, arena: std.mem.Allocator, name: []const u8, field: []const u8) []const []const u8 {
    const table = c.lua_absindex(state, -1);
    const len: usize = @intCast(c.lua_rawlen(state, table));
    if (len < 2) lua.raise(state, who_classify ++ ": {s} of {s} needs at least 2 entries", .{ field, name });
    const list = arena.alloc([]const u8, len) catch outOfMemory(state);
    for (list, 1..) |*slot, at| {
        const kind = c.lua_rawgeti(state, table, @intCast(at));
        const text = if (kind == c.LUA_TSTRING) lua.string(state, -1) orelse "" else "";
        if (text.len == 0) {
            lua.raise(state, who_classify ++ ": {s} of {s} must hold non-empty strings", .{ field, name });
        }
        slot.* = arena.dupe(u8, text) catch outOfMemory(state);
        c.lua_pop(state, 1);
    }
    var entries: usize = 0;
    c.lua_pushnil(state);
    while (c.lua_next(state, table) != 0) : (entries += 1) c.lua_pop(state, 1);
    if (entries != len) lua.raise(state, who_classify ++ ": {s} of {s} mixes a list and names", .{ field, name });
    return list;
}

/// Pushes a `jig.models.classify` result as `reply, nil` on success or `nil, err` on failure.
pub fn pushClassifyOutcomePair(state: State, outcome: provider.ClassifyOutcome) void {
    switch (outcome) {
        .ok => |reply| {
            lua.push(state, .{ .model = reply.model, .usage = .{
                .input = reply.usage.input,
                .output = reply.usage.output,
                .cache_read = reply.usage.cache_read,
                .cache_write = reply.usage.cache_write,
            } });
            c.lua_createtable(state, 0, @intCast(reply.answers.len));
            for (reply.answers) |answer| {
                lua.pushString(state, answer.name);
                pushAnswer(state, answer.value);
                c.lua_rawset(state, -3);
            }
            c.lua_setfield(state, -2, "answers");
            c.lua_pushnil(state);
        },
        .err => |message| {
            c.lua_pushnil(state);
            lua.pushString(state, message);
        },
        .oom => outOfMemory(state),
    }
}

fn pushAnswer(state: State, value: provider.Answer.Value) void {
    switch (value) {
        .yesno => |probability| lua.push(state, .{ .probability = probability }),
        .choice => |choice| {
            lua.push(state, .{ .choice = choice.name, .confidence = choice.confidence });
            c.lua_createtable(state, 0, @intCast(choice.probabilities.len));
            for (choice.probabilities) |probability| {
                lua.pushString(state, probability.name);
                c.lua_pushnumber(state, probability.value);
                c.lua_rawset(state, -3);
            }
            c.lua_setfield(state, -2, "probabilities");
        },
        .rating => |rating| {
            lua.push(state, .{ .score = rating.score, .confidence = rating.confidence });
            lua.createArray(state, rating.probabilities.len);
            for (rating.probabilities, 1..) |probability, at| {
                c.lua_pushnumber(state, probability);
                c.lua_rawseti(state, -2, @intCast(at));
            }
            c.lua_setfield(state, -2, "probabilities");
        },
    }
}

/// Pushes a 1-indexed Lua array of `jig.ModelInfo` tables for `jig.models.list()`.
pub fn pushModelList(state: State, items: []const models.Info) void {
    lua.createArray(state, items.len);
    for (items, 1..) |info, idx| {
        c.lua_createtable(state, 0, 9);
        lua.pushString(state, info.name);
        c.lua_setfield(state, -2, "name");
        lua.pushString(state, info.provider);
        c.lua_setfield(state, -2, "provider");
        lua.pushString(state, info.full_name);
        c.lua_setfield(state, -2, "full_name");
        lua.pushString(state, @tagName(info.kind));
        c.lua_setfield(state, -2, "kind");
        c.lua_pushinteger(state, info.context_window);
        c.lua_setfield(state, -2, "context_window");
        c.lua_pushinteger(state, info.max_output);
        c.lua_setfield(state, -2, "max_output");
        c.lua_pushboolean(state, @intFromBool(info.images));
        c.lua_setfield(state, -2, "images");

        lua.createArray(state, 5);
        var level_idx: c_int = 1;
        for (std.meta.tags(protocol.Level)) |level| {
            if (info.levels.get(level)) {
                lua.pushString(state, @tagName(level));
                c.lua_rawseti(state, -2, level_idx);
                level_idx += 1;
            }
        }
        c.lua_setfield(state, -2, "thinking");

        if (info.cost) |cost| {
            lua.push(state, .{
                .input = cost.input,
                .output = cost.output,
                .cache_read = cost.cache_read,
                .cache_write = cost.cache_write,
            });
            c.lua_setfield(state, -2, "cost");
        }
        c.lua_rawseti(state, -2, @intCast(idx));
    }
}

/// Pushes a usage summary table onto the Lua stack.
pub fn pushUsage(state: State, status: ui_status.Status) void {
    lua.push(state, .{
        .input = status.usage.input,
        .output = status.usage.output,
        .cache_read = status.usage.cache_read,
        .cache_write = status.usage.cache_write,
        .cost = status.cost.usd,
        .unpriced = status.cost.unpriced,
        .cache_hit = ui_status.cacheHit(status.usage),
        .context = status.context,
    });
    c.lua_createtable(state, 0, @intCast(@min(status.models.len, std.math.maxInt(c_int))));
    for (status.models) |model| {
        c.luaL_checkstack(state, 4, "too many models");
        lua.push(state, .{
            .input = model.usage.input,
            .output = model.usage.output,
            .cache_read = model.usage.cache_read,
            .cache_write = model.usage.cache_write,
            .cost = model.cost,
        });
        lua.pushString(state, model.name);
        c.lua_insert(state, -2);
        c.lua_settable(state, -3);
    }
    c.lua_setfield(state, -2, "models");
}

/// Pushes a background job summary table onto the Lua stack.
pub fn pushJobInfo(
    state: State,
    arena: std.mem.Allocator,
    summary: tools.Jobs.Summary,
    output: ?[]const u8,
) void {
    const status_name: []const u8 = if (summary.status) |ended| @tagName(ended) else "running";
    const active_ago: ?f64 = if (summary.since_activity_ms) |ms|
        @as(f64, @floatFromInt(ms)) / std.time.ms_per_s
    else
        null;
    lua.push(state, .{
        .id = summary.id,
        .tool = protocol.dottedToolName(arena, summary.tool) catch outOfMemory(state),
        .label = summary.label,
        .progress = summary.progress,
        .status = status_name,
        .elapsed = @as(f64, @floatFromInt(summary.elapsed_ms)) / std.time.ms_per_s,
        .active_ago = active_ago,
        .output = output,
    });
}

pub const HistoryKind = Journal.SnapshotKind;
pub const HistoryKinds = Journal.SnapshotKindSet;

/// Translates Lua history options into a `Journal.HistoryQuery` for the branch
/// that ends at `at`.
pub fn historyQuery(
    arena: std.mem.Allocator,
    opts: HistoryOptions,
    at: ?u32,
) std.mem.Allocator.Error!Journal.HistoryQuery {
    return .{
        .at = at,
        .context = opts.context,
        .kinds = opts.kinds,
        .tool = if (opts.tool) |name| try protocol.internalToolName(arena, name) else null,
        .name = opts.name,
        .from = opts.from,
        .to = opts.to,
    };
}

/// Pushes the entries of `page` as a list, then the number of matching entries.
pub fn pushHistoryPage(state: State, arena: std.mem.Allocator, page: Journal.HistoryPage) void {
    lua.createArray(state, page.entries.len);
    for (page.entries, 1..) |entry, index| {
        pushHistoryEntry(state, arena, entry);
        c.lua_rawseti(state, -2, @intCast(index));
    }
    c.lua_pushinteger(state, @intCast(page.total));
}

pub const HistoryOptions = struct {
    kinds: HistoryKinds = .full,
    tool: ?[]const u8 = null,
    name: ?[]const u8 = null,
    from: ?Journal.HistoryBound = null,
    to: ?Journal.HistoryBound = null,
    at: ?[]const u8 = null,
    context: bool = false,
};

/// Parses optional `history(opts?)` table at stack index 1, raising with `fn_name` on invalid arguments.
pub fn parseHistoryOptions(state: State, fn_name: []const u8) HistoryOptions {
    var opts: HistoryOptions = .{};
    const arg_type = c.lua_type(state, 1);
    if (arg_type == c.LUA_TNONE or arg_type == c.LUA_TNIL) return opts;
    if (arg_type != c.LUA_TTABLE) lua.raise(state, "{s} takes a table", .{fn_name});

    if (c.lua_getfield(state, 1, "kind") != c.LUA_TNIL) {
        opts.kinds = parseHistoryKinds(state, -1, fn_name);
    }
    c.lua_pop(state, 1);

    switch (c.lua_getfield(state, 1, "tool")) {
        c.LUA_TNIL => {},
        c.LUA_TSTRING => opts.tool = lua.string(state, -1).?,
        else => lua.raise(state, "{s}: tool must be a string", .{fn_name}),
    }
    c.lua_pop(state, 1);

    switch (c.lua_getfield(state, 1, "name")) {
        c.LUA_TNIL => {},
        c.LUA_TSTRING => opts.name = lua.string(state, -1),
        else => lua.raise(state, "{s}: name must be a string", .{fn_name}),
    }
    c.lua_pop(state, 1);

    opts.from = parseHistoryBound(state, 1, "from", fn_name);
    opts.to = parseHistoryBound(state, 1, "to", fn_name);

    switch (c.lua_getfield(state, 1, "at")) {
        c.LUA_TNIL => {},
        c.LUA_TSTRING => opts.at = lua.string(state, -1).?,
        else => lua.raise(state, "{s}: at must be an entry id", .{fn_name}),
    }
    c.lua_pop(state, 1);

    switch (c.lua_getfield(state, 1, "context")) {
        c.LUA_TNIL => {},
        c.LUA_TBOOLEAN => opts.context = c.lua_toboolean(state, -1) != 0,
        else => lua.raise(state, "{s}: context must be a boolean", .{fn_name}),
    }
    c.lua_pop(state, 1);
    return opts;
}

fn parseHistoryKinds(state: State, index: c_int, fn_name: []const u8) HistoryKinds {
    const abs = c.lua_absindex(state, index);
    var kinds: HistoryKinds = .empty;
    if (c.lua_type(state, abs) == c.LUA_TSTRING) {
        kinds.insert(parseHistoryKind(state, lua.string(state, abs).?, fn_name));
        return kinds;
    }
    if (c.lua_type(state, abs) != c.LUA_TTABLE) {
        lua.raise(state, "{s}: kind must be a kind name or list of kind names", .{fn_name});
    }
    const len = c.lua_rawlen(state, abs);
    for (1..len + 1) |i| {
        if (c.lua_rawgeti(state, abs, @intCast(i)) != c.LUA_TSTRING) {
            lua.raise(state, "{s}: kind must be a kind name or list of kind names", .{fn_name});
        }
        kinds.insert(parseHistoryKind(state, lua.string(state, -1).?, fn_name));
        c.lua_pop(state, 1);
    }
    return kinds;
}

fn parseHistoryKind(state: State, name: []const u8, fn_name: []const u8) HistoryKind {
    return std.meta.stringToEnum(HistoryKind, name) orelse
        lua.raise(state, "{s}: kind must be one of user, assistant, tool_result, summary, post", .{fn_name});
}

fn parseHistoryBound(state: State, table: c_int, field: [*:0]const u8, fn_name: []const u8) ?Journal.HistoryBound {
    defer c.lua_pop(state, 1);
    switch (c.lua_getfield(state, table, field)) {
        c.LUA_TNIL => return null,
        c.LUA_TSTRING => return .{ .id = std.fmt.parseInt(u32, lua.string(state, -1).?, 10) catch null },
        c.LUA_TNUMBER => {
            var is_int: c_int = 0;
            const value = c.lua_tointegerx(state, -1, &is_int);
            if (is_int == 0) {
                lua.raise(state, "{s}: {s} must be an integer or entry id", .{ fn_name, field });
            }
            return .{ .position = @intCast(value) };
        },
        else => lua.raise(state, "{s}: {s} must be an integer or entry id", .{ fn_name, field }),
    }
}

pub fn pushHistoryEntry(state: State, arena: std.mem.Allocator, entry: Journal.Snapshot) void {
    var id_buf: [16]u8 = undefined;
    const id_text = std.mem.print(&id_buf, "{d}", .{entry.id}) catch unreachable;
    c.lua_createtable(state, 0, 8);
    lua.pushString(state, id_text);
    c.lua_setfield(state, -2, "id");
    lua.pushString(state, @tagName(std.meta.activeTag(entry.body)));
    c.lua_setfield(state, -2, "kind");
    switch (entry.body) {
        .user => |prompt| {
            lua.pushString(state, prompt.text);
            c.lua_setfield(state, -2, "text");
        },
        .summary => |text| {
            lua.pushString(state, text);
            c.lua_setfield(state, -2, "text");
        },
        .assistant => |reply| {
            lua.pushString(state, reply.text);
            c.lua_setfield(state, -2, "text");
            if (reply.thinking.len > 0) {
                lua.pushString(state, reply.thinking);
                c.lua_setfield(state, -2, "thinking");
            }
            lua.createArray(state, reply.calls.len);
            for (reply.calls, 1..) |call, index| {
                c.lua_createtable(state, 0, 3);
                lua.pushString(state, call.id);
                c.lua_setfield(state, -2, "id");
                lua.pushString(state, protocol.dottedToolName(arena, call.name) catch outOfMemory(state));
                c.lua_setfield(state, -2, "name");
                if (std.json.parseFromSliceLeaky(std.json.Value, arena, call.args_json, .{})) |args| {
                    lua.pushJson(state, args);
                    c.lua_setfield(state, -2, "args");
                } else |_| {}
                c.lua_rawseti(state, -2, @intCast(index));
            }
            c.lua_setfield(state, -2, "calls");
        },
        .tool_result => |result| {
            lua.pushString(state, result.call_id);
            c.lua_setfield(state, -2, "call_id");
            lua.pushString(state, result.text);
            c.lua_setfield(state, -2, "text");
            if (result.images.len > 0) {
                lua.push(state, result.images);
                c.lua_setfield(state, -2, "images");
            }
        },
        .post => |post| {
            if (post.name.len > 0) {
                lua.pushString(state, post.name);
                c.lua_setfield(state, -2, "name");
            }
            if (post.text.len > 0) {
                lua.pushString(state, post.text);
                c.lua_setfield(state, -2, "text");
            }
            if (post.data) |data| {
                if (std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{})) |value| {
                    lua.pushJson(state, value);
                    c.lua_setfield(state, -2, "data");
                } else |err| switch (err) {
                    error.OutOfMemory => outOfMemory(state),
                    else => {},
                }
            }
            lua.pushString(state, @tagName(post.origin));
            c.lua_setfield(state, -2, "origin");
            if (post.origin == .agent and post.from.len > 0) {
                lua.pushString(state, post.from);
                c.lua_setfield(state, -2, "from_agent");
            }
            if (post.visibility != .both) {
                lua.pushString(state, @tagName(post.visibility));
                c.lua_setfield(state, -2, "visibility");
            }
        },
    }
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

fn wrapPath1(comptime func: anytype) c.lua_CFunction {
    return struct {
        fn call(state_or_null: ?State) callconv(.c) c_int {
            const state = state_or_null.?;
            lua.push(state, func(checkString(state, 1)));
            return 1;
        }
    }.call;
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
    lua.push(state, sandbox.glob(checkString(state, 1), checkString(state, 2)));
    return 1;
}

fn pathHome(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    lua.push(state, homeOf(Host.of(state)));
    return 1;
}

fn pathTemp(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    lua.push(state, tempOf(Host.of(state)));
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

/// A post from Lua: `ctx.post` or `jig.post`.
pub const Post = struct {
    name: []const u8 = "",
    text: []const u8 = "",
    /// JSON data for extensions. The model never receives it.
    data: ?[]const u8 = null,
    visibility: Journal.Post.Visibility = .both,
    delivery: Delivery,
    /// The ids of the receiving agents, or empty when `to` was omitted without
    /// an agent context (targets the root agent).
    to: []const []const u8,

    pub const Delivery = protocol.PostDelivery;
};

pub const PostLimits = struct {
    max_text_bytes: ?usize = null,
    max_data_bytes: ?usize = null,
};

/// Reads the post options in the table at index 1. `own` is the id of
/// the agent that receives the post when `to` is not set, or null when the
/// context has no agent (then `to` is empty and the post targets the root
/// agent). Raises a Lua error that starts with `who` on invalid options.
pub fn parsePost(
    state: State,
    comptime who: []const u8,
    arena: std.mem.Allocator,
    own: ?[]const u8,
    limits: PostLimits,
) Post {
    if (c.lua_type(state, 1) != c.LUA_TTABLE) lua.raise(state, who ++ ": options must be a table", .{});

    c.lua_pushnil(state);
    while (c.lua_next(state, 1) != 0) {
        c.lua_pop(state, 1);
        if (c.lua_type(state, -1) != c.LUA_TSTRING) {
            lua.raise(state, who ++ ": option keys must be strings", .{});
        }
        const key = lua.string(state, -1) orelse "";
        const allowed = std.mem.eql(u8, key, "name") or
            std.mem.eql(u8, key, "text") or
            std.mem.eql(u8, key, "data") or
            std.mem.eql(u8, key, "to") or
            std.mem.eql(u8, key, "visibility") or
            std.mem.eql(u8, key, "delivery");
        if (!allowed) lua.raise(state, who ++ ": unknown option '{s}'", .{key});
    }

    const name = postString(state, who, "name", arena, protocol.max_post_name_len);
    if (name) |given| validatePostName(state, given, who);

    const text = postString(state, who, "text", arena, limits.max_text_bytes);
    if (text) |given| if (given.len == 0) lua.raise(state, who ++ ": text must not be empty", .{});

    var data: ?[]const u8 = null;
    switch (c.lua_getfield(state, 1, "data")) {
        c.LUA_TNIL, c.LUA_TNONE => {},
        else => {
            var problem: []const u8 = "";
            data = if (limits.max_data_bytes) |max_bytes|
                lua.toJsonLimited(arena, state, -1, max_bytes, &problem) catch |err| switch (err) {
                    error.OutOfMemory => outOfMemory(state),
                    error.LimitExceeded => lua.raise(state, who ++ ": data exceeds size limit", .{}),
                    error.Unsupported => lua.raise(state, who ++ ": {s}", .{problem}),
                }
            else
                lua.toJson(arena, state, -1, &problem) catch |err| switch (err) {
                    error.OutOfMemory => outOfMemory(state),
                    error.Unsupported => lua.raise(state, who ++ ": {s}", .{problem}),
                };
        },
    }
    c.lua_pop(state, 1);

    if (name == null and text == null and data == null) {
        lua.raise(state, who ++ ": name, text, or data is required", .{});
    }

    const given_visibility: ?Journal.Post.Visibility = switch (c.lua_getfield(state, 1, "visibility")) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => std.meta.stringToEnum(Journal.Post.Visibility, lua.string(state, -1) orelse "") orelse
            lua.raise(state, who ++ ": visibility must be both, user, or agent", .{}),
        else => lua.raise(state, who ++ ": visibility must be a string", .{}),
    };
    c.lua_pop(state, 1);
    if (given_visibility != null and text == null) {
        lua.raise(state, who ++ ": visibility requires text", .{});
    }
    const visibility = given_visibility orelse .both;

    const given_delivery: ?Post.Delivery = switch (c.lua_getfield(state, 1, "delivery")) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => std.meta.stringToEnum(Post.Delivery, lua.string(state, -1) orelse "") orelse
            lua.raise(state, who ++ ": delivery must be interrupt, queue, or defer", .{}),
        else => lua.raise(state, who ++ ": delivery must be a string", .{}),
    };
    c.lua_pop(state, 1);
    const model_receives = text != null and visibility != .user;
    if (given_delivery != null and !model_receives) {
        lua.raise(state, who ++ ": delivery applies only to text that the model receives", .{});
    }

    return .{
        .name = name orelse "",
        .text = text orelse "",
        .data = data,
        .visibility = visibility,
        .delivery = given_delivery orelse if (model_receives) .queue else .@"defer",
        .to = postRecipients(state, who, arena, own),
    };
}

/// Pushes `true` when `result` succeeded, or `nil, result.text` on delivery
/// failure.
pub fn pushPostResult(state: State, result: tools.Result) c_int {
    if (result.is_error) {
        c.lua_pushnil(state);
        lua.pushString(state, result.text);
        return 2;
    }
    c.lua_pushboolean(state, 1);
    return 1;
}

/// Parses optional `{ include_children?: boolean }` at stack index 1 and
/// returns whether descendants should be excluded (`agent_only`).
pub fn parseUsageOptions(state: State, comptime who: []const u8) bool {
    if (c.lua_isnoneornil(state, 1)) return false;
    if (c.lua_type(state, 1) != c.LUA_TTABLE) lua.raise(state, who ++ ": options must be a table", .{});
    c.lua_pushnil(state);
    while (c.lua_next(state, 1) != 0) {
        c.lua_pop(state, 1);
        if (c.lua_type(state, -1) != c.LUA_TSTRING) {
            lua.raise(state, who ++ ": option keys must be strings", .{});
        }
        const key = lua.string(state, -1) orelse "";
        if (!std.mem.eql(u8, key, "include_children")) {
            lua.raise(state, who ++ ": unknown option '{s}'", .{key});
        }
    }
    defer c.lua_pop(state, 1);
    return switch (c.lua_getfield(state, 1, "include_children")) {
        c.LUA_TNIL => false,
        c.LUA_TBOOLEAN => c.lua_toboolean(state, -1) == 0,
        else => lua.raise(state, who ++ ": include_children must be a boolean", .{}),
    };
}

/// Raises unless `name` is a valid extension/client post name (`namespace.name`,
/// length <= `protocol.max_post_name_len`, namespace != `jig`).
pub fn validatePostName(state: State, name: []const u8, who: []const u8) void {
    if (name.len > protocol.max_post_name_len) {
        lua.raise(state, "{s}: name exceeds size limit", .{who});
    }
    const dot = std.mem.findScalar(u8, name, '.') orelse
        lua.raise(state, "{s}: name must be namespace.name", .{who});
    validateNamespace(state, name[0..dot], who);
    validateEventName(state, name[dot + 1 ..], who);
}

fn postString(
    state: State,
    comptime who: []const u8,
    comptime key: [:0]const u8,
    arena: std.mem.Allocator,
    max_bytes: ?usize,
) ?[]const u8 {
    defer c.lua_pop(state, 1);
    switch (c.lua_getfield(state, 1, key)) {
        c.LUA_TNIL => return null,
        c.LUA_TSTRING => {},
        else => lua.raise(state, who ++ ": " ++ key ++ " must be a string", .{}),
    }
    const bytes = lua.string(state, -1) orelse "";
    if (max_bytes) |limit| if (bytes.len > limit) {
        lua.raise(state, who ++ ": " ++ key ++ " exceeds size limit", .{});
    };
    if (std.unicode.utf8ValidateSlice(bytes)) return arena.dupe(u8, bytes) catch outOfMemory(state);
    return arena.print("{f}", .{std.unicode.fmtUtf8(bytes)}) catch outOfMemory(state);
}

fn postRecipients(
    state: State,
    comptime who: []const u8,
    arena: std.mem.Allocator,
    own: ?[]const u8,
) []const []const u8 {
    const invalid = who ++ ": to must be an agent id or a list of them";
    defer c.lua_pop(state, 1);
    switch (c.lua_getfield(state, 1, "to")) {
        c.LUA_TNIL => {
            const id = own orelse return &.{};
            const copy = arena.dupe(u8, id) catch outOfMemory(state);
            return arena.dupe([]const u8, &.{copy}) catch outOfMemory(state);
        },
        c.LUA_TSTRING => {
            const id = agentIdAt(state, -1, arena, invalid);
            return arena.dupe([]const u8, &.{id}) catch outOfMemory(state);
        },
        c.LUA_TTABLE => {
            const count: usize = @intCast(c.lua_rawlen(state, -1));
            if (count == 0) lua.raise(state, invalid, .{});
            if (count > tools.agent.max_recipients) {
                lua.raise(state, who ++ ": at most {d} recipients per post", .{tools.agent.max_recipients});
            }
            const ids = arena.alloc([]const u8, count) catch outOfMemory(state);
            for (ids, 1..) |*id, index| {
                if (c.lua_rawgeti(state, -1, @intCast(index)) != c.LUA_TSTRING) lua.raise(state, invalid, .{});
                id.* = agentIdAt(state, -1, arena, invalid);
                c.lua_pop(state, 1);
            }
            return ids;
        },
        else => lua.raise(state, invalid, .{}),
    }
}

/// The non-empty agent id at `index`. Raises `invalid` when it is not one.
pub fn agentIdAt(state: State, index: c_int, arena: std.mem.Allocator, invalid: []const u8) []const u8 {
    if (c.lua_type(state, index) != c.LUA_TSTRING) lua.raise(state, "{s}", .{invalid});
    const raw = lua.string(state, index) orelse lua.raise(state, "{s}", .{invalid});
    if (raw.len == 0) lua.raise(state, "{s}", .{invalid});
    return arena.dupe(u8, raw) catch outOfMemory(state);
}

pub const isValidEventSegment = protocol.isNameSegment;

/// Raises unless `namespace` is a valid extension namespace.
pub fn validateNamespace(state: State, namespace: []const u8, who: []const u8) void {
    if (!isValidEventSegment(namespace)) {
        lua.raise(state, "{s}: invalid namespace '{s}'", .{ who, namespace });
    }
    if (std.mem.eql(u8, namespace, "jig")) {
        lua.raise(state, "{s}: namespace 'jig' is reserved", .{who});
    }
}

/// Raises unless `name` is a valid name segment.
pub fn validateEventName(state: State, name: []const u8, who: []const u8) void {
    if (!isValidEventSegment(name)) {
        lua.raise(state, "{s}: invalid name '{s}'", .{ who, name });
    }
}

const testing = std.testing;
const TestHost = extension.TestHost;

test "path helpers join, split and resolve paths relative to cwd" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
}

test "file helpers read, write, list, remove and return errors as values" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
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
    const mode = (try t.dir.tmp.dir.statFile(testing.io, "m.txt", .{})).permissions.toMode();
    try testing.expectEqual(0o600, mode & 0o777);

    t.host.read_limit = 4;
    try t.loadClean(
        \\local ok, err = jig.fs.read("a.txt")
        \\assert(ok == nil and err == "a.txt: larger than 4 bytes", err)
    );
}

test "dofile and loadfile resolve relative to cwd and reject stdin, bytecode or huge files" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
}

test "lines gives the lines of a file and closes it when the loop ends" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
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
}

test "exec passes stdin, cwd and env and ends its process group on timeout" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("PATH", "/usr/bin:/bin");
    try environ.put("HOME", "/home/me");
    t.host.cwd = t.dir.root;
    t.host.environ = &environ;
    try t.loadClean(
        \\local exec = jig.exec
        \\local r = exec({ "printf", "a" })
        \\assert(r.ok and r.code == 0 and r.stdout == "a" and r.stderr == "")
        \\assert(r.signal == nil and r.timed_out == false)
        \\r = exec({ "/bin/sh", "-c", "printf a; printf b >&2; exit 3" })
        \\assert(not r.ok and r.code == 3 and r.stdout == "a" and r.stderr == "b")
        \\assert(exec({ "cat" }, { stdin = "in" }).stdout == "in")
        \\assert(jig.fs.mkdir("sub"))
        \\assert(exec({ "pwd" }, { cwd = "sub" }).stdout:match("/sub\n$"))
        \\local show = { "/bin/sh", "-c", 'printf "${A-unset}-${HOME-unset}"' }
        \\r = exec(show, { env = { "ignored", A = "1", HOME = false } })
        \\assert(r.stdout == "1-unset", r.stdout)
        \\r = exec(show, { clear_env = true, env = { A = "1" } })
        \\assert(r.stdout == "1-unset", r.stdout)
        \\assert(exec(show, { clear_env = true }).stdout == "unset-unset")
        \\r = exec({ "/bin/sh", "-c", "printf a; printf b >&2" }, { stdout = false, stderr = false })
        \\assert(r.ok and r.stdout == "" and r.stderr == "")
        \\r = exec({ "/bin/sh", "-c", "kill -9 $$" })
        \\assert(not r.ok and r.code == -1 and r.signal == "SIGKILL", r.signal)
        \\local ok, err = exec({ "no-such-program-of-jig" })
        \\assert(ok == nil and err == "no-such-program-of-jig: file not found", err)
        \\assert(not pcall(exec, "true"))
        \\assert(not pcall(exec, {}))
        \\assert(not pcall(exec, { "true" }, { timeout = math.huge }))
        \\assert(not pcall(exec, { "true" }, { timeout = -1 }))
        \\assert(not pcall(exec, { "true" }, { timeout = 1e30 }))
    );
    try t.load("assert(jig.exec({ 'true' }, { input = 'x' }).ok)");
    try testing.expectEqualStrings("jig.exec: unknown option input", t.lastNotice());

    t.host.exec_grace = .fromMilliseconds(100);
    const start = std.Io.Clock.awake.now(testing.io);
    try t.loadClean(
        \\local r = jig.exec({ "/bin/sh", "-c", "sleep 30 & echo $! > pid; wait" }, { timeout = 0.1 })
        \\assert(r.timed_out and not r.ok and r.code == -1 and r.signal == "SIGTERM", r.signal)
        \\local gone =
        \\  "for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 $(cat pid) 2>/dev/null || exit 0; sleep 0.05; done; exit 1"
        \\assert(jig.exec({ "/bin/sh", "-c", gone }).ok)
        \\r = jig.exec({ "/bin/sh", "-c", "echo hi; sleep 30 & echo $! > pid" }, { timeout = 0.2 })
        \\assert(r.ok and not r.timed_out and r.code == 0 and r.stdout == "hi\n", tostring(r.timed_out))
        \\assert(jig.exec({ "/bin/sh", "-c", gone }).ok)
        \\r = jig.exec({ "/bin/sh", "-c", "set -m; sleep 30 & echo $! > pid; wait" }, { timeout = 0.1 })
        \\jig.exec({ "/bin/sh", "-c", "kill $(cat pid)" })
        \\assert(r.timed_out and not r.ok)
        \\r = jig.exec({ "/bin/sh", "-c", "trap '' TERM; printf a; sleep 30" }, { timeout = 0.1 })
        \\assert(r.timed_out and r.signal == "SIGKILL" and r.stdout == "a", r.signal)
    );
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 8 * std.time.ns_per_s);

    t.host.read_limit = 64;
    try t.loadClean(
        \\local ok, err = jig.exec({ "printf", "%100s", "x" })
        \\assert(ok == nil and err:match(": the output is larger than 64 bytes$"), err)
    );
    t.host.read_limit = max_read;

    var abort: Latch = .{};
    const Setter = struct {
        fn run(io: std.Io, target: *Latch) void {
            io.sleep(.fromMilliseconds(30), .awake) catch return;
            target.set(io);
        }
    };
    var setter = try testing.io.concurrent(Setter.run, .{ testing.io, &abort });
    defer setter.cancel(testing.io);
    try t.loadWith(
        \\local ok, err = jig.exec({ "sleep", "30" }, { timeout = 10 })
        \\assert(ok == nil and err:match(": aborted$"), err)
    , &abort);
}

test "exec passes each stream to its function in order" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    t.host.cwd = t.dir.root;
    t.host.read_limit = 64;
    t.host.exec_grace = .fromMilliseconds(100);
    try t.loadClean(
        \\local function collect(parts) return function(text) parts[#parts + 1] = text end end
        \\local function sh(script, options) return jig.exec({ "/bin/sh", "-c", script }, options) end
        \\local out, err = {}, {}
        \\local r = sh("printf a; printf b >&2; exit 3", { stdout = collect(out) })
        \\assert(r.code == 3 and r.stdout == "" and r.stderr == "b" and table.concat(out) == "a")
        \\out = {}
        \\r = sh("printf a; printf b >&2", { stdout = collect(out), stderr = collect(err) })
        \\assert(r.ok and r.stdout == "" and r.stderr == "")
        \\assert(table.concat(out) == "a" and table.concat(err) == "b")
        \\local lines = {}
        \\for i = 1, 20000 do lines[i] = i .. "\n" end
        \\local all = table.concat(lines)
        \\out = {}
        \\r = sh("i=1; while [ $i -le 20000 ]; do echo $i; i=$((i+1)); done", { stdout = collect(out) })
        \\assert(r.ok and table.concat(out) == all)
        \\out = {}
        \\coroutine.wrap(function() r = sh("printf a", { stdout = collect(out) }) end)()
        \\assert(r.ok and table.concat(out) == "a")
        \\assert(jig.exec({ "no-such-program-of-jig" }, { stdout = collect(out) }) == nil)
        \\out = {}
        \\r = sh("printf a; sleep 30", { stdout = collect(out), timeout = 0.2 })
        \\assert(r.timed_out and table.concat(out) == "a")
    );
}

test "exec keeps the output that a slow function has not received when the command exits" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\local size, calls = 0, 0
        \\local r = jig.exec({ "/bin/sh", "-c", "head -c 120000 /dev/zero" }, { stdout = function(text)
        \\  calls = calls + 1
        \\  if calls <= 3 then jig.time.sleep(0.12) end
        \\  size = size + #text
        \\end })
        \\assert(r.ok and size == 120000, size)
    );
}

test "an error in a function that receives output ends the command" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    t.host.cwd = t.dir.root;
    const start = std.Io.Clock.awake.now(testing.io);
    try t.loadClean(
        \\local function stop() error("enough", 0) end
        \\local function yield_stop()
        \\  jig.time.sleep(0.01)
        \\  error("later", 0)
        \\end
        \\local script = { "/bin/sh", "-c", "sleep 30 & echo $! > pid; echo x; wait" }
        \\local err_script = { "/bin/sh", "-c", "sleep 30 & echo $! > pid; echo x >&2; wait" }
        \\local gone = "i=0; while kill -0 $(cat pid) 2>/dev/null; do " ..
        \\  "i=$((i+1)); [ $i -lt 100 ] || exit 1; sleep 0.05; done"
        \\local ok, err = pcall(jig.exec, script, { stdout = stop })
        \\assert(not ok and err == "enough", err)
        \\assert(jig.exec({ "/bin/sh", "-c", gone }).ok)
        \\ok, err = pcall(jig.exec, script, { stdout = yield_stop })
        \\assert(not ok and err == "later", err)
        \\assert(jig.exec({ "/bin/sh", "-c", gone }).ok)
        \\ok, err = pcall(jig.exec, err_script, { stderr = stop })
        \\assert(not ok and err == "enough", err)
        \\assert(jig.exec({ "/bin/sh", "-c", gone }).ok)
        \\coroutine.wrap(function() ok, err = pcall(jig.exec, script, { stdout = stop }) end)()
        \\assert(not ok and err == "enough", err)
        \\assert(jig.exec({ "/bin/sh", "-c", gone }).ok)
    );
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < 8 * std.time.ns_per_s);
}

test "exec rejects invalid stdout and stderr options" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\for _, bad in ipairs({ true, "file.txt", 42, {} }) do
        \\  local ok = pcall(jig.exec, { "/bin/sh", "-c", "true" }, { stdout = bad })
        \\  assert(not ok)
        \\  ok = pcall(jig.exec, { "/bin/sh", "-c", "true" }, { stderr = bad })
        \\  assert(not ok)
        \\end
    );
}

test "exec streams stdout while capturing stderr and allocating on the job arena" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    t.host.cwd = t.dir.root;
    try t.loadClean(
        \\local chunks = 0
        \\local cmd = "i=1; while [ $i -le 32 ]; do printf 'line %d\\n' $i; "
        \\  .. "printf 'err %d\\n' $i >&2; i=$((i+1)); done"
        \\local r = jig.exec({ "/bin/sh", "-c", cmd }, {
        \\  stdout = function(_)
        \\    chunks = chunks + 1
        \\    assert(jig.fs.stat(".") ~= nil)
        \\  end,
        \\})
        \\assert(r.ok and chunks > 0 and r.stdout == "" and r.stderr:find("err 32", 1, true) ~= nil)
    );
}

test "exec aborts a streaming command when the abort latch is set" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var abort: Latch = .{};
    var setter = try testing.io.concurrent(struct {
        fn set(io: std.Io, latch: *Latch) void {
            io.sleep(.fromMilliseconds(100), .awake) catch return;
            latch.set(io);
        }
    }.set, .{ testing.io, &abort });
    defer setter.cancel(testing.io);
    try t.loadWith(
        \\local ok, err = jig.exec({ "/bin/sh", "-c", "echo x; sleep 30" }, {
        \\  timeout = 10,
        \\  stdout = function(_) jig.time.sleep(0.05) end,
        \\})
        \\assert(ok == nil and err:match(": aborted$"), err)
    , &abort);
}

test "exec waits without holding up other Lua code" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    var gate: extension.CommandGate = undefined;
    try gate.init(&t);
    defer gate.deinit();
    try t.loadClean(
        \\jig.tool { name = "wait", advance = function()
        \\  return "code " .. jig.exec(gate).code
        \\end }
    );
    var waiting = try testing.io.concurrent(TestHost.call, .{ &t, "wait", "{}" });
    try gate.open(&t);
    try testing.expectEqualStrings("code 0", waiting.await(testing.io).text);
}

test "crypto hashes text and makes random ids and bytes" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\local crypto = jig.crypto
            \\assert(crypto.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
            \\local id = crypto.randomuuid()
            \\assert(id:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"), id)
            \\assert(id ~= crypto.randomuuid() and id == id:lower())
            \\assert(#crypto.randombytes(0) == 0)
            \\assert(#crypto.randombytes(16) == 16 and crypto.randombytes(16) ~= crypto.randombytes(16))
            \\assert(not pcall(crypto.randombytes, 1024 * 1024 + 1))
        );
    }
}

test "time exposes now, monotonic, date, and interruptible sleep" {
    var t: TestHost = undefined;
    try t.init(testing.io, .{});
    defer t.deinit();
    try t.loadClean(
        \\local t1 = jig.time.now()
        \\local m1 = jig.time.monotonic()
        \\assert(type(t1) == "number" and t1 > 1e9)
        \\assert(type(m1) == "number" and m1 >= 0)
        \\assert(jig.time.sleep(0) == true)
        \\assert(jig.time.sleep(0.01) == true)
        \\assert(jig.time.monotonic() >= m1)
        \\assert(jig.time.date(nil, 0) == "1970-01-01T00:00:00Z")
        \\assert(jig.time.date("!%Y-%m-%d %H:%M:%S", 1796048459) == "2026-11-30 14:20:59")
        \\local parts = jig.time.date("!*t", 1796048459)
        \\assert(parts.year == 2026 and parts.month == 11 and parts.day == 30)
        \\assert(parts.hour == 14 and parts.min == 20 and parts.sec == 59)
        \\assert(parts.wday == 2 and parts.yday == 334 and parts.isdst == false)
        \\local local_parts = jig.time.date("*t", 1796048459)
        \\assert(local_parts.year == 2026 and local_parts.month >= 1 and local_parts.month <= 12)
        \\assert(not pcall(jig.time.sleep, -1))
        \\assert(not pcall(jig.time.sleep, 0 / 0))
        \\assert(not pcall(jig.time.sleep, 1 / 0))
        \\assert(not pcall(jig.time.date, "!%q", 0))
        \\assert(not pcall(jig.time.date, "!%", 0))
        \\assert(not pcall(jig.time.date, nil, 0 / 0))
        \\assert(jig.platform.os == "macos" or jig.platform.os == "linux")
    );

    var abort: Latch = .{};
    const Setter = struct {
        fn run(io: std.Io, target: *Latch) void {
            io.sleep(.fromMilliseconds(25), .awake) catch return;
            target.set(io);
        }
    };
    var setter = try testing.io.concurrent(Setter.run, .{ testing.io, &abort });
    defer setter.cancel(testing.io);
    try t.loadWith(
        \\local t0 = jig.time.monotonic()
        \\assert(jig.time.sleep(10) == false)
        \\assert(jig.time.monotonic() - t0 < 2)
    , &abort);
}

test "time.sleep yields without blocking other Lua callbacks" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var t: TestHost = undefined;
        try t.init(io, .{});
        defer t.deinit();
        try t.loadClean(
            \\local started = false
            \\local flag = "waiting"
            \\jig.tool { name = "nap", advance = function()
            \\  started = true
            \\  assert(jig.time.sleep(0.06) == true)
            \\  return flag
            \\end }
            \\jig.tool { name = "poke", advance = function()
            \\  if not started then return "not_started" end
            \\  flag = "poked"
            \\  return "ok"
            \\end }
        );
        const reg = t.builder.registry();
        var base_ctx = t.dir.context();
        base_ctx.runtime = (base_ctx.runtime orelse tools.Runtime{}).withTools(.{ .registry = &reg });
        const CallTask = struct {
            fn run(r: *const @TypeOf(reg), ctx: tools.Context, a: std.mem.Allocator) tools.Result {
                return r.call(ctx, a, "nap", "{}");
            }
        };
        var nap_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer nap_arena.deinit();
        var nap = try io.concurrent(CallTask.run, .{ &reg, base_ctx, nap_arena.allocator() });

        var poke_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer poke_arena.deinit();
        const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(5));
        while (true) {
            _ = poke_arena.reset(.retain_capacity);
            const poke = reg.call(base_ctx, poke_arena.allocator(), "poke", "{}");
            if (std.mem.eql(u8, poke.text, "ok")) break;
            try testing.expect(std.Io.Timestamp.now(io, .awake).durationTo(deadline).nanoseconds > 0);
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        try testing.expectEqualStrings("poked", nap.await(io).text);
    }
}
