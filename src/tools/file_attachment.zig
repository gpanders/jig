//! Built-in sandboxed `file` (`@`) attachment provider for single-level
//! directory completion and bounded file snapshots.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const attachments = @import("../protocol/attachments.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const read = @import("read.zig");
const registry = @import("registry.zig");
const tools = @import("tools.zig");

const max_collected: usize = 8192;

/// Built-in `@` file attachment provider registered before `init.lua`.
pub const provider: registry.AttachmentProvider = .{
    .name = "file",
    .prefix = "@",
    .description = "Files",
    .icon = "file",
    .complete = complete,
    .resolve = resolve,
    .normalize = normalize,
};

fn normalize(
    _: ?*anyopaque,
    arena: Allocator,
    env: tools.Env,
    value: []const u8,
) Allocator.Error![]const u8 {
    const resolved = try env.resolve(arena, value);
    const cwd = env.metadata.cwd orelse ".";
    return sandbox.resolve(arena, env.io, cwd, resolved) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => resolved,
    };
}

const Entry = struct {
    name: []const u8,
    value: []const u8,
    label: []const u8,
    description: ?[]const u8,
    is_dir: bool,
    hidden: bool,
};

fn complete(
    _: ?*anyopaque,
    arena: Allocator,
    env: tools.Env,
    query: []const u8,
    abort: ?*const Latch,
    _: *registry.Diagnostics,
) anyerror!registry.CompleteResult {
    const sep = std.mem.findScalarLast(u8, query, '/');
    const dir_prefix = if (sep) |idx| query[0 .. idx + 1] else "";
    const name_prefix = if (sep) |idx| query[idx + 1 ..] else query;
    const cwd = env.metadata.cwd orelse ".";
    const target_dir = if (dir_prefix.len == 0)
        cwd
    else
        try env.resolve(arena, dir_prefix);

    if (try tools.refusal(env, arena, .read, target_dir)) |_| {
        return .{ .items = &.{}, .separators = &.{"/"} };
    }
    var dir = std.Io.Dir.cwd().openDir(env.io, target_dir, .{ .iterate = true }) catch {
        return .{ .items = &.{}, .separators = &.{"/"} };
    };
    defer dir.close(env.io);

    var collected: std.ArrayList(Entry) = .empty;
    var incomplete = false;
    var it = dir.iterate();
    while (it.next(env.io) catch null) |entry| {
        if (abort) |latch| if (latch.isSet()) return error.Canceled;
        if (incomplete and !startsWithIgnoreCase(entry.name, name_prefix)) continue;
        const built = (try buildEntry(arena, env, target_dir, dir_prefix, entry.name)) orelse continue;
        if (collected.items.len >= max_collected) break;
        try collected.append(arena, built);
        if (!incomplete and collected.items.len > attachments.max_complete_items) {
            incomplete = true;
            var kept: usize = 0;
            for (collected.items) |item| {
                if (!startsWithIgnoreCase(item.name, name_prefix)) continue;
                collected.items[kept] = item;
                kept += 1;
            }
            collected.shrinkRetainingCapacity(kept);
        }
    }

    std.mem.sort(Entry, collected.items, {}, entryLess);
    const out_len = @min(collected.items.len, attachments.max_complete_items);
    const items = try arena.alloc(registry.CompleteItem, out_len);
    for (collected.items[0..out_len], items) |src, *dst| {
        dst.* = .{
            .value = src.value,
            .label = src.label,
            .description = src.description,
            .icon = if (src.is_dir) "folder" else "file",
        };
    }
    return .{ .items = items, .separators = &.{"/"}, .incomplete = incomplete };
}

fn buildEntry(
    arena: Allocator,
    env: tools.Env,
    target_dir: []const u8,
    dir_prefix: []const u8,
    name: []const u8,
) Allocator.Error!?Entry {
    const entry_path = try std.Io.Dir.path.join(arena, &.{ target_dir, name });
    if (try tools.refusal(env, arena, .read, entry_path)) |_| return null;
    const stat = std.Io.Dir.cwd().statFile(env.io, entry_path, .{}) catch return null;
    return switch (stat.kind) {
        .directory => .{
            .name = try arena.dupe(u8, name),
            .value = try arena.print("{s}{s}/", .{ dir_prefix, name }),
            .label = try arena.print("{s}/", .{name}),
            .description = null,
            .is_dir = true,
            .hidden = name.len > 0 and name[0] == '.',
        },
        .file => .{
            .name = try arena.dupe(u8, name),
            .value = try arena.print("{s}{s}", .{ dir_prefix, name }),
            .label = try arena.dupe(u8, name),
            .description = try tools.sizeText(arena, stat.size),
            .is_dir = false,
            .hidden = name.len > 0 and name[0] == '.',
        },
        else => null,
    };
}

fn entryLess(_: void, a: Entry, b: Entry) bool {
    if (a.hidden != b.hidden) return !a.hidden;
    if (a.is_dir != b.is_dir) return a.is_dir;
    const order = std.ascii.orderIgnoreCase(a.name, b.name);
    if (order != .eq) return order == .lt;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn resolve(
    _: ?*anyopaque,
    arena: Allocator,
    env: tools.Env,
    value: []const u8,
    abort: ?*const Latch,
    diagnostics: *registry.Diagnostics,
) anyerror!registry.ResolvedAttachment {
    if (abort) |latch| if (latch.isSet()) return error.Canceled;
    const display = try arena.print("@{s}", .{value});
    return switch (try read.readForAttachment(env, arena, value)) {
        .text => |res| .{
            .content = .{ .text = res.content },
            .display = display,
            .mime = "text/plain",
            .presentation = .{ .shown = .{
                .icon = "file",
                .summary = .{ .text = if (res.bytes == 0)
                    "empty file"
                else
                    try arena.print("{d} {s} · {s}", .{
                        res.lines,
                        if (res.lines == 1) "line" else "lines",
                        try tools.sizeText(arena, res.bytes),
                    }) },
            } },
            .file = .{ .path = res.path, .start = 1 },
            .path_only = false,
        },
        .path_only => |res| blk: {
            const size = try tools.sizeText(arena, res.bytes);
            const note = if (res.lines) |lines|
                try arena.print(
                    "[Path only: {s}, {d} lines, {s}. File exceeds inline attachment limit; " ++
                        "use the read tool to inspect specific ranges.]",
                    .{ res.path, lines, size },
                )
            else
                try arena.print(
                    "[Path only: {s}, {s}. File exceeds inline attachment limit; " ++
                        "use the read tool to inspect specific ranges.]",
                    .{ res.path, size },
                );
            const summary_text = if (res.lines) |lines|
                try arena.print("{d} lines · {s}", .{ lines, size })
            else
                size;
            break :blk .{
                .content = .{ .text = note },
                .display = display,
                .presentation = .{ .shown = .{
                    .icon = "file",
                    .summary = .{ .text = summary_text },
                } },
                .file = .{ .path = res.path, .start = 1 },
                .path_only = true,
            };
        },
        .image => |res| .{
            .content = .{ .image = .{ .media_type = res.media_type, .data = res.data } },
            .display = display,
            .mime = res.media_type,
            .presentation = .{ .shown = .{
                .icon = "file",
                .summary = .{ .text = try arena.print(
                    "{s}, {s}",
                    .{ res.media_type, try tools.sizeText(arena, res.bytes) },
                ) },
            } },
            .file = .{ .path = res.path, .start = 1 },
            .path_only = false,
        },
        .err => |msg| {
            diagnostics.set(msg);
            return error.Failed;
        },
    };
}

const testing = std.testing;

fn testEnv(dir: *tools.TestDir, sb: ?*const sandbox.Sandbox) tools.Env {
    var env = dir.context().env;
    env.metadata.cwd = dir.root;
    env.sandbox = sb;
    return env;
}

test "file_attachment completes one level, sorts hidden last, handles spaces, and enforces sandbox" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();

    _ = try dir.write("alpha.txt", "a");
    _ = try dir.write("my file.txt", "space");
    _ = try dir.write(".hidden", "h");
    _ = try dir.write(".gitignore", "ignored.txt\n");
    _ = try dir.write("ignored.txt", "ign");
    _ = try dir.write("sub/nested.txt", "n");
    _ = try dir.write("secret/key.txt", "s");
    _ = try dir.write("secret.txt", "s");

    const secret_dir = try dir.path("secret");
    const secret_file = try dir.path("secret.txt");
    const spec: sandbox.Spec = .{
        .read = .{ .deny = &.{ secret_dir, secret_file } },
    };
    var problems: std.ArrayList([]const u8) = .empty;
    var sb: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = try sandbox.build(arena, testing.io, &.{spec}, .{ .cwd = dir.root }, &problems),
    };
    const env = testEnv(&dir, &sb);
    var diag: registry.Diagnostics = .{};

    const top = try provider.complete.?(null, arena, env, "", null, &diag);
    try testing.expectEqualStrings("/", top.separators[0]);
    try testing.expect(!top.incomplete);
    var saw_hidden = false;
    var saw_sub = false;
    var saw_space = false;
    var saw_ignored = false;
    for (top.items) |item| {
        try testing.expect(std.mem.find(u8, item.value, "secret") == null);
        try testing.expect(std.mem.find(u8, item.value, "nested") == null);
        if (std.mem.eql(u8, item.value, "sub/")) saw_sub = true;
        if (std.mem.eql(u8, item.value, "my file.txt")) saw_space = true;
        if (std.mem.eql(u8, item.value, "ignored.txt")) saw_ignored = true;
        if (std.mem.eql(u8, item.value, ".hidden")) saw_hidden = true;
    }
    try testing.expect(saw_sub and saw_space and saw_ignored and saw_hidden);
    try testing.expect(top.items[top.items.len - 1].value[0] == '.');

    const filtered = try provider.complete.?(null, arena, env, "my", null, &diag);
    try testing.expectEqual(top.items.len, filtered.items.len);

    const denied = try provider.complete.?(null, arena, env, "secret/", null, &diag);
    try testing.expectEqual(@as(usize, 0), denied.items.len);

    const sub = try provider.complete.?(null, arena, env, "sub/", null, &diag);
    try testing.expectEqual(@as(usize, 1), sub.items.len);
    try testing.expectEqualStrings("sub/nested.txt", sub.items[0].value);
}

test "file_attachment caps large listings and supports narrowing to late entries" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    var i: usize = 0;
    while (i < 1050) : (i += 1) {
        const name = try arena.print("f{d:0>4}.txt", .{i});
        _ = try dir.write(name, "x");
    }
    const env = testEnv(&dir, null);
    var diag: registry.Diagnostics = .{};
    const full = try provider.complete.?(null, arena, env, "", null, &diag);
    try testing.expectEqual(attachments.max_complete_items, full.items.len);
    try testing.expect(full.incomplete);

    const narrow = try provider.complete.?(null, arena, env, "f104", null, &diag);
    try testing.expectEqual(@as(usize, 10), narrow.items.len);
    try testing.expect(narrow.incomplete);
    try testing.expectEqualStrings("f1049.txt", narrow.items[9].value);
}

test "file_attachment matches default read cutoff on empty, 2000/2001 lines, 50 KiB, oversized line, and images" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const arena = dir.arena();
    const env = testEnv(&dir, null);
    var diag: registry.Diagnostics = .{};

    _ = try dir.write("empty.txt", "");
    const empty = try provider.resolve.?(null, arena, env, "empty.txt", null, &diag);
    try testing.expect(!empty.path_only);
    try testing.expectEqualStrings("", empty.content.text);

    var buf2000: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 2000) : (i += 1) try buf2000.appendSlice(arena, "hi\n");
    _ = try dir.write("lines2000.txt", buf2000.items);
    const r2000 = try provider.resolve.?(null, arena, env, "./lines2000.txt", null, &diag);
    try testing.expect(!r2000.path_only);
    try testing.expectEqualStrings("@./lines2000.txt", r2000.display.?);
    try testing.expectEqualStrings(buf2000.items, r2000.content.text);
    const read2000 = try read.execute(env, .{}, arena, .{ .path = .{ .value = "lines2000.txt" } });
    try testing.expect(!read2000.details.truncated);

    try buf2000.appendSlice(arena, "hi\n");
    _ = try dir.write("lines2001.txt", buf2000.items);
    const r2001 = try provider.resolve.?(null, arena, env, "lines2001.txt", null, &diag);
    try testing.expect(r2001.path_only);
    try testing.expect(std.mem.find(u8, r2001.content.text, "Path only:") != null);
    try testing.expect(std.mem.find(u8, r2001.content.text, "2001 lines") != null);
    try testing.expect(std.mem.find(u8, r2001.content.text, "hi\n") == null);
    const read2001 = try read.execute(env, .{}, arena, .{ .path = .{ .value = "lines2001.txt" } });
    try testing.expect(read2001.details.truncated);

    const big_line = try arena.alloc(u8, tools.max_output_bytes + 10);
    @memset(big_line, 'a');
    _ = try dir.write("bigline.txt", big_line);
    const rbig = try provider.resolve.?(null, arena, env, "bigline.txt", null, &diag);
    try testing.expect(rbig.path_only);
    try testing.expect(std.mem.find(u8, rbig.content.text, "aaaa") == null);

    _ = try dir.write("pic.png", "\x89PNG\r\n\x1a\n\x00\x00\x00\x00");
    const rimg = try provider.resolve.?(null, arena, env, "pic.png", null, &diag);
    try testing.expectEqualStrings("image/png", rimg.content.image.media_type);

    _ = try dir.write("bin.dat", "abc\x00def");
    diag = .{};
    try testing.expectError(error.Failed, provider.resolve.?(null, arena, env, "bin.dat", null, &diag));
    try testing.expect(std.mem.find(u8, diag.message(), "binary") != null);

    _ = try dir.write("sub/x.txt", "x");
    diag = .{};
    try testing.expectError(error.Failed, provider.resolve.?(null, arena, env, "sub", null, &diag));
    try testing.expect(std.mem.find(u8, diag.message(), "not a regular file") != null);

    const norm_a = try provider.normalize.?(null, arena, env, "./sub/../empty.txt");
    const norm_b = try provider.normalize.?(null, arena, env, "empty.txt");
    try testing.expectEqualStrings(norm_a, norm_b);
}
