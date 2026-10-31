const std = @import("std");
const os = @import("os.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Context = struct {
    io: Io,
    /// Absolute real path of the working directory.
    root: []const u8,
    abort: *const std.atomic.Value(bool),

    fn rootDir(self: Context) !std.Io.Dir {
        return std.Io.Dir.openDirAbsolute(self.io, self.root, .{});
    }
};

pub const Result = struct {
    text: []const u8,
    display: []const u8,
    is_error: bool,
    elapsed_ns: ?u64 = null,
};

pub const Definition = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};

pub const definitions = [_]Definition{
    .{
        .name = "read",
        .description =
        \\Read files from the working directory. For each file the result has a
        \\header and one line per source line, formatted LINE:OFFSET| text. OFFSET
        \\is the 0-based byte offset of the first byte of that line; pass it to
        \\edit as pos. start and end are 1-based inclusive line numbers. Output is
        \\capped at 2000 lines or 50 KB per call, and the output then says which
        \\start to use to continue. A missing, unreadable or binary file is
        \\reported for that file only. Paths outside the working directory are
        \\rejected.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"files":{"type":"array","items":{"type":"object","properties":{"path":{"type":"string"},"start":{"type":"integer"},"end":{"type":"integer"}},"required":["path"]}}},"required":["files"]}
        ,
    },
    .{
        .name = "write",
        .description =
        \\Write a file in the working directory. Parent directories are created
        \\and an existing file is overwritten. Paths outside the working
        \\directory are rejected.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}
        ,
    },
    .{
        .name = "edit",
        .description =
        \\Replace text in existing files. pos is a 0-based byte offset in the file
        \\as it is on disk; take it from the OFFSET column of read output. The
        \\bytes at pos with the length of old must equal old; an empty old inserts
        \\new at pos. Changes in one file must not overlap. All changes are
        \\validated first and nothing is written when any change fails. Paths
        \\outside the working directory are rejected.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"files":{"type":"array","items":{"type":"object","properties":{"path":{"type":"string"},"changes":{"type":"array","items":{"type":"object","properties":{"pos":{"type":"integer"},"old":{"type":"string"},"new":{"type":"string"}},"required":["pos","old","new"]}}},"required":["path","changes"]}}},"required":["files"]}
        ,
    },
    .{
        .name = "bash",
        .description =
        \\Run a command with bash -c. command, timeout (whole seconds, 1 to 600)
        \\and cwd are required; cwd must be inside the working directory. Stdin is
        \\empty and stdout and stderr are merged. The process group is killed on
        \\timeout or on user interrupt. The result is the last 2000 lines or 50 KB
        \\of output, then a status line with the exit code and elapsed time. A
        \\non-zero exit code is a normal result, not an error.
        ,
        .parameters_json =
        \\{"type":"object","properties":{"command":{"type":"string"},"timeout":{"type":"integer"},"cwd":{"type":"string"}},"required":["command","timeout","cwd"]}
        ,
    },
};

pub fn run(ctx: Context, arena: Allocator, name: []const u8, args_json: []const u8) Result {
    if (std.mem.eql(u8, name, "read")) return readFiles(ctx, arena, args_json);
    if (std.mem.eql(u8, name, "write")) return writeFile(ctx, arena, args_json);
    if (std.mem.eql(u8, name, "edit")) return editFiles(ctx, arena, args_json);
    if (std.mem.eql(u8, name, "bash")) return runBash(ctx, arena, args_json);
    return fail(arena, "unknown tool: {s}", .{name});
}

const max_output_lines = 2000;
const max_output_bytes = 50 * 1024;
const max_file_bytes = 64 * 1024 * 1024;

fn fail(arena: Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
    return .{ .text = text, .display = text, .is_error = true };
}

fn ok(arena: Allocator, comptime fmt: []const u8, args: anytype) Result {
    const text = std.fmt.allocPrint(arena, fmt, args) catch "out of memory";
    return .{ .text = text, .display = text, .is_error = false };
}

fn appendFmt(arena: Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) void {
    list.print(arena, fmt, args) catch {};
}

fn parseObject(arena: Allocator, json: []const u8) ?ObjectMap {
    const parsed = std.json.parseFromSlice(Value, arena, json, .{}) catch return null;
    return switch (parsed.value) {
        .object => |object| object,
        else => null,
    };
}

fn asString(value: Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn asInt(value: Value) ?i64 {
    return switch (value) {
        .integer => |number| number,
        else => null,
    };
}

fn asArray(value: Value) ?std.json.Array {
    return switch (value) {
        .array => |array| array,
        else => null,
    };
}

fn asObject(value: Value) ?ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn stringField(object: ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return asString(value);
}

fn intField(object: ObjectMap, name: []const u8) ?i64 {
    const value = object.get(name) orelse return null;
    return asInt(value);
}

fn arrayField(object: ObjectMap, name: []const u8) ?std.json.Array {
    const value = object.get(name) orelse return null;
    return asArray(value);
}

const PathError = error{ OutsideRoot, NotFound, AccessDenied, Unexpected } || Allocator.Error;

fn pathMessage(err: PathError) []const u8 {
    return switch (err) {
        error.OutsideRoot => "path is outside the working directory",
        error.FileNotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.Unexpected => "cannot resolve the path",
        error.OutOfMemory => "out of memory",
    };
}

fn absolute(ctx: Context, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(path)) return arena.dupe(u8, path);
    return std.fs.path.join(arena, &.{ ctx.root, path });
}

fn stripRoot(root: []const u8, path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, root)) return null;
    if (path.len == root.len) return "";
    if (path[root.len] != std.fs.path.sep) return null;
    return path[root.len + 1 ..];
}

/// Real path of an existing entry, as a path relative to the root.
fn resolveExisting(ctx: Context, arena: Allocator, path: []const u8) PathError![]const u8 {
    const abs = try absolute(ctx, arena, path);
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, abs, arena) catch |err| return switch (err) {
        error.FileNotFound, error.AccessDenied, error.AccessDenied => err,
        else => error.Unexpected,
    };
    return stripRoot(ctx.root, real) orelse error.OutsideRoot;
}

/// Real path of a new file, checked through its nearest existing parent.
fn resolveNew(ctx: Context, arena: Allocator, path: []const u8) PathError![]const u8 {
    const abs = try absolute(ctx, arena, path);
    var prefix = abs;
    while (true) {
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, prefix, arena) catch |err| switch (err) {
            error.FileNotFound => {
                const parent = std.fs.path.dirname(prefix) orelse return error.Unexpected;
                if (parent.len == prefix.len) return error.Unexpected;
                prefix = parent;
                continue;
            },
            error.AccessDenied => return error.AccessDenied,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unexpected,
        };
        const rest = std.mem.trimStart(u8, abs[prefix.len..], std.fs.path.sep_str);
        const full = if (rest.len == 0) real else try std.fs.path.resolve(arena, &.{ real, rest });
        return stripRoot(ctx.root, full) orelse error.OutsideRoot;
    }
}

fn subPath(rel: []const u8) []const u8 {
    return if (rel.len == 0) "." else rel;
}

fn ioMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        error.StreamTooLong => "file too large",
        else => @errorName(err),
    };
}

fn lineCount(data: []const u8) usize {
    if (data.len == 0) return 0;
    var count: usize = 0;
    for (data) |byte| {
        if (byte == '\n') count += 1;
    }
    if (data[data.len - 1] != '\n') count += 1;
    return count;
}

fn lineBounds(data: []const u8, line: usize) struct { start: usize, end: usize } {
    var line_no: usize = 1;
    var start: usize = 0;
    while (start < data.len) {
        const rest = data[start..];
        const end = start + (std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len);
        if (line_no == line) return .{ .start = start, .end = end };
        if (end == data.len) break;
        start = end + 1;
        line_no += 1;
    }
    return .{ .start = data.len, .end = data.len };
}

fn readFiles(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "read: arguments must be a JSON object", .{});
    const files = arrayField(args, "files") orelse return fail(arena, "read: \"files\" must be an array", .{});

    var dir = ctx.rootDir() catch |err| return fail(arena, "read: {s}", .{ioMessage(err)});
    defer dir.close(ctx.io);

    const Entry = struct { path: []const u8, spec: ObjectMap, rel: ?[]const u8 };
    var entries: std.ArrayList(Entry) = .empty;
    for (files.items) |item| {
        const spec = asObject(item) orelse return fail(arena, "read: every entry of \"files\" must be an object", .{});
        const path = stringField(spec, "path") orelse return fail(arena, "read: every entry of \"files\" needs a string \"path\"", .{});
        const rel = resolveExisting(ctx, arena, path) catch |err| blk: {
            if (err == error.OutsideRoot) return fail(arena, "{s}", .{pathMessage(err)});
            break :blk null;
        };
        entries.append(arena, .{ .path = path, .spec = spec, .rel = rel }) catch {};
    }

    var out: std.ArrayList(u8) = .empty;
    var lines_emitted: usize = 0;
    var files_read: usize = 0;
    var cap_line: ?usize = null;

    for (entries.items) |entry| {
        if (cap_line != null) break;
        const spec = entry.spec;
        const rel = entry.rel orelse {
            appendFmt(arena, &out, "{s}: no such file or directory\n", .{entry.path});
            continue;
        };
        const data = dir.readFileAlloc(ctx.io, subPath(rel), arena, .limited(max_file_bytes)) catch |err| {
            appendFmt(arena, &out, "{s}: {s}\n", .{ entry.path, ioMessage(err) });
            continue;
        };
        if (std.mem.indexOfScalar(u8, data, 0) != null) {
            appendFmt(arena, &out, "{s}: binary file\n", .{entry.path});
            continue;
        }

        const total = lineCount(data);
        const start_line = blk: {
            const start = intField(spec, "start") orelse break :blk 1;
            if (start < 1) break :blk 1;
            break :blk @min(@as(usize, @intCast(start)), @max(total, 1));
        };
        const end_line = blk: {
            const end = intField(spec, "end") orelse break :blk total;
            break :blk @min(@as(usize, @intCast(@max(end, 0))), total);
        };
        appendFmt(arena, &out, "== {s} (lines {d}-{d} of {d}) ==\n", .{ entry.path, if (total == 0) 0 else start_line, end_line, total });
        files_read += 1;

        var line_no = start_line;
        while (line_no <= end_line) : (line_no += 1) {
            const bounds = lineBounds(data, line_no);
            const text = data[bounds.start..bounds.end];
            if (lines_emitted == max_output_lines or out.items.len + text.len > max_output_bytes) {
                cap_line = line_no;
                break;
            }
            appendFmt(arena, &out, "{d}:{d}| {s}\n", .{ line_no, bounds.start, text });
            lines_emitted += 1;
        }
    }

    if (cap_line) |line| appendFmt(arena, &out, "[output capped; continue with start={d}]\n", .{line});

    const result: Result = .{
        .text = out.items,
        .display = std.fmt.allocPrint(arena, "read {d} file(s), {d} lines", .{ files_read, lines_emitted }) catch "read",
        .is_error = files_read == 0,
    };

    return result;
}

fn writeFile(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "write: arguments must be a JSON object", .{});
    const path = stringField(args, "path") orelse return fail(arena, "write: \"path\" must be a string", .{});
    const content = stringField(args, "content") orelse return fail(arena, "write: \"content\" must be a string", .{});

    const rel = resolveNew(ctx, arena, path) catch |err| return fail(arena, "{s}", .{pathMessage(err)});

    var dir = ctx.rootDir() catch |err| return fail(arena, "write: {s}", .{ioMessage(err)});
    defer dir.close(ctx.io);

    if (std.fs.path.dirname(rel)) |parent| dir.createDirPath(ctx.io, parent) catch |err| {
        return fail(arena, "write: {s}: {s}", .{ path, ioMessage(err) });
    };
    dir.writeFile(ctx.io, .{ .sub_path = rel, .data = content }) catch |err| {
        return fail(arena, "write: {s}: {s}", .{ path, ioMessage(err) });
    };

    return ok(arena, "wrote {d} bytes to {s}", .{ content.len, path });
}

const Change = struct {
    pos: usize,
    old: []const u8,
    new: []const u8,
};

const FilePlan = struct {
    path: []const u8,
    rel: []const u8,
    data: []const u8,
    changes: []const Change,
};

fn editFiles(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "edit: arguments must be a JSON object", .{});
    const files = arrayField(args, "files") orelse return fail(arena, "edit: \"files\" must be an array", .{});

    var dir = ctx.rootDir() catch |err| return fail(arena, "edit: {s}", .{ioMessage(err)});
    defer dir.close(ctx.io);

    var plans: std.ArrayList(FilePlan) = .empty;
    for (files.items) |item| {
        const file = asObject(item) orelse return fail(arena, "edit: every entry of \"files\" must be an object", .{});
        const path = stringField(file, "path") orelse return fail(arena, "edit: every entry of \"files\" needs a string \"path\"", .{});
        const changes_value = arrayField(file, "changes") orelse return fail(arena, "edit: {s} needs an array \"changes\"", .{path});

        const rel = resolveExisting(ctx, arena, path) catch |err| return fail(arena, "{s}", .{pathMessage(err)});
        const data = dir.readFileAlloc(ctx.io, subPath(rel), arena, .limited(max_file_bytes)) catch |err| {
            return fail(arena, "{s}: {s}", .{ path, ioMessage(err) });
        };

        var changes: std.ArrayList(Change) = .empty;
        for (changes_value.items, 0..) |change_value, index| {
            const change = asObject(change_value) orelse return fail(arena, "edit: {s} change {d} must be an object", .{ path, index + 1 });
            const pos = intField(change, "pos") orelse return fail(arena, "edit: {s} change {d} needs an integer \"pos\"", .{ path, index + 1 });
            const old = stringField(change, "old") orelse return fail(arena, "edit: {s} change {d} needs a string \"old\"", .{ path, index + 1 });
            const new = stringField(change, "new") orelse return fail(arena, "edit: {s} change {d} needs a string \"new\"", .{ path, index + 1 });
            if (pos < 0 or @as(usize, @intCast(pos)) > data.len) {
                return fail(arena, "edit: {s} change {d}: pos {d} is beyond the end of the file (length {d})", .{ path, index + 1, pos, data.len });
            }
            const at: usize = @intCast(pos);
            if (at + old.len > data.len or !std.mem.eql(u8, data[at .. at + old.len], old)) {
                const found = data[at..@min(data.len, at + 200)];
                return fail(arena, "edit: {s} change {d} does not match the file contents; found at pos {d}: \"{s}\"", .{ path, index + 1, at, found });
            }
            changes.append(arena, .{ .pos = at, .old = old, .new = new }) catch {};
        }

        for (changes.items, 0..) |a, i| {
            for (changes.items[i + 1 ..], i + 1..) |b, j| {
                if (a.pos == b.pos) return fail(arena, "edit: {s} changes {d} and {d} both start at pos {d}", .{ path, i + 1, j + 1, a.pos });
                const a_end = a.pos + a.old.len;
                const b_end = b.pos + b.old.len;
                if (a.pos < b_end and b.pos < a_end) return fail(arena, "edit: {s} changes {d} and {d} overlap", .{ path, i + 1, j + 1 });
            }
        }

        plans.append(arena, .{ .path = path, .rel = rel, .data = data, .changes = changes.items }) catch {};
    }

    var out: std.ArrayList(u8) = .empty;
    for (plans.items) |plan| {
        var content: std.ArrayList(u8) = .empty;
        content.appendSlice(arena, plan.data) catch {};
        const order = arena.alloc(usize, plan.changes.len) catch return fail(arena, "edit: out of memory", .{});
        for (order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, order, plan.changes, struct {
            fn lessThan(changes: []const Change, a: usize, b: usize) bool {
                return changes[a].pos > changes[b].pos;
            }
        }.lessThan);
        for (order) |index| {
            const change = plan.changes[index];
            content.replaceRange(arena, change.pos, change.old.len, change.new) catch {};
        }
        dir.writeFile(ctx.io, .{ .sub_path = subPath(plan.rel), .data = content.items }) catch |err| {
            return fail(arena, "{s}: {s}", .{ plan.path, ioMessage(err) });
        };
        appendFmt(arena, &out, "edited {s}: {d} change(s)\n", .{ plan.path, plan.changes.len });
    }

    if (out.items.len > 0 and out.items[out.items.len - 1] == '\n') out.items.len -= 1;
    return .{
        .text = out.items,
        .display = out.items,
        .is_error = false,
    };
}

const Tail = struct {
    lines: [max_output_lines][]const u8 = undefined,
    head: usize = 0,
    count: usize = 0,
    partial: std.ArrayList(u8) = .empty,
    arena: Allocator,

    fn feed(self: *Tail, data: []const u8) void {
        var rest = data;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |index| {
            self.partial.appendSlice(self.arena, rest[0..index]) catch {};
            self.push(self.partial.items);
            self.partial.clearRetainingCapacity();
            rest = rest[index + 1 ..];
        }
        self.partial.appendSlice(self.arena, rest) catch {};
    }

    fn push(self: *Tail, line: []const u8) void {
        const copy = self.arena.dupe(u8, line) catch return;
        if (self.count == max_output_lines) {
            self.lines[self.head] = copy;
            self.head = (self.head + 1) % max_output_lines;
        } else {
            self.lines[(self.head + self.count) % max_output_lines] = copy;
            self.count += 1;
        }
    }

    fn render(self: *Tail) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..self.count) |i| {
            if (i != 0) out.append(self.arena, '\n') catch {};
            out.appendSlice(self.arena, self.lines[(self.head + i) % max_output_lines]) catch {};
        }
        if (self.partial.items.len > 0) {
            if (self.count > 0) out.append(self.arena, '\n') catch {};
            out.appendSlice(self.arena, self.partial.items) catch {};
        }
        if (out.items.len <= max_output_bytes) return out.items;
        const tail = out.items[out.items.len - max_output_bytes ..];
        const start = (std.mem.indexOfScalar(u8, tail, '\n') orelse 0) + 1;
        return tail[@min(start, tail.len)..];
    }
};

fn lastLines(text: []const u8, max: usize) []const u8 {
    var end = text.len;
    if (end > 0 and text[end - 1] == '\n') end -= 1;
    var start = end;
    var seen: usize = 0;
    while (start > 0) {
        start -= 1;
        if (text[start] == '\n') {
            seen += 1;
            if (seen == max) {
                start += 1;
                break;
            }
        }
    }
    return text[start..end];
}

fn runBash(ctx: Context, arena: Allocator, args_json: []const u8) Result {
    const args = parseObject(arena, args_json) orelse return fail(arena, "bash: arguments must be a JSON object", .{});
    const command = stringField(args, "command") orelse return fail(arena, "bash: \"command\" must be a string", .{});
    const timeout = intField(args, "timeout") orelse return fail(arena, "bash: \"timeout\" must be an integer", .{});
    const cwd = stringField(args, "cwd") orelse return fail(arena, "bash: \"cwd\" must be a string", .{});
    if (timeout < 1 or timeout > 600) return fail(arena, "bash: \"timeout\" must be between 1 and 600 seconds", .{});

    const rel = resolveExisting(ctx, arena, cwd) catch |err| return fail(arena, "{s}", .{pathMessage(err)});
    const cwd_abs = std.fs.path.join(arena, &.{ ctx.root, rel }) catch return fail(arena, "bash: out of memory", .{});

    const pipe = os.pipe(ctx.io) catch |err| return fail(arena, "bash: cannot create a pipe: {s}", .{@errorName(err)});
    var child = os.spawn(ctx.io, command, cwd_abs, pipe.write) catch |err| {
        pipe.read.close(ctx.io);
        pipe.write.close(ctx.io);
        return fail(arena, "bash: cannot start bash: {s}", .{ioMessage(err)});
    };
    pipe.write.close(ctx.io);
    defer pipe.read.close(ctx.io);

    const start = Io.Clock.awake.now(ctx.io);
    const timeout_ns: i96 = @as(i96, timeout) * std.time.ns_per_s;

    var tail: Tail = .{ .arena = arena };
    var buffer: [64 * 1024]u8 = undefined;
    const Killed = enum { timed_out, aborted };
    var killed: ?Killed = null;
    var at_end = false;

    while (true) {
        const chunk = os.readAvailable(pipe.read, &buffer) catch |err| {
            os.killGroup(@intCast(child.id.?));
            child.kill(ctx.io);
            return fail(arena, "bash: cannot read the output: {s}", .{ioMessage(err)});
        };
        if (chunk) |size| {
            if (size == 0) {
                at_end = true;
                break;
            }
            tail.feed(buffer[0..size]);
            continue;
        }
        if (ctx.abort.load(.acquire)) {
            killed = .aborted;
            break;
        }
        if (start.untilNow(ctx.io, .awake).nanoseconds >= timeout_ns) {
            killed = .timed_out;
            break;
        }
        Io.sleep(ctx.io, .fromMilliseconds(5), .awake) catch {};
    }

    if (killed != null) {
        os.killGroup(@intCast(child.id.?));
        child.kill(ctx.io);
    }

    var exit_code: u32 = 0;
    if (at_end) {
        const term = child.wait(ctx.io) catch |err| return fail(arena, "bash: cannot wait for bash: {s}", .{ioMessage(err)});
        exit_code = switch (term) {
            .exited => |code| code,
            .signal => |signal| 128 + @as(u32, @intCast(@backingInt(signal))),
            else => 1,
        };
    }

    const elapsed_ns: u64 = @intCast(start.untilNow(ctx.io, .awake).nanoseconds);
    const seconds = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;

    const status = if (killed) |how| switch (how) {
        .timed_out => std.fmt.allocPrint(arena, "[timed out after {d}s, killed, elapsed {d:.2}s]", .{ timeout, seconds }) catch "",
        .aborted => std.fmt.allocPrint(arena, "[aborted by user, elapsed {d:.2}s]", .{seconds}) catch "",
    } else std.fmt.allocPrint(arena, "[exit code {d}, elapsed {d:.2}s]", .{ exit_code, seconds }) catch "";

    const output = tail.render();
    const text = if (output.len == 0) status else std.fmt.allocPrint(arena, "{s}\n{s}", .{ output, status }) catch status;

    return .{
        .text = text,
        .display = lastLines(text, 15),
        .is_error = false,
        .elapsed_ns = elapsed_ns,
    };
}

test {
    _ = @import("tools_test.zig");
}
