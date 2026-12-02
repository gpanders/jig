//! Saves uploaded web UI images to a private temporary directory, converting
//! macOS clipboard and phone formats (TIFF, BMP, HEIC) via `sips` when needed.

const std = @import("std");
const builtin = @import("builtin");

const read_tool = @import("../tools/read.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_image_bytes: usize = read_tool.max_image_bytes;
pub const max_upload_bytes: usize = 15 * 1024 * 1024;

pub const private_dir: Io.File.Permissions = .fromMode(0o700);
pub const private_file: Io.File.Permissions = .fromMode(0o600);

pub const Saved = struct {
    path: []const u8,
    bytes: usize,
};

pub const SaveError = error{
    Empty,
    TooLarge,
    UnsupportedType,
    IoFailed,
    OutOfMemory,
};

/// Saves `data` as a validated image under the private upload directory.
pub fn save(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    data: []const u8,
) SaveError!Saved {
    if (data.len == 0) return error.Empty;
    if (data.len > max_upload_bytes) return error.TooLarge;

    if (extensionFor(data)) |ext| {
        if (data.len > max_image_bytes) return error.TooLarge;
        const dir = try uploadDir(arena, io, env);
        const path = writePrivateFile(arena, io, dir, ext, data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        return .{ .path = path, .bytes = data.len };
    }

    const raw_ext = convertibleExtension(data) orelse return error.UnsupportedType;
    if (comptime builtin.os.tag != .macos) return error.UnsupportedType;

    return convertWithSips(arena, io, env, raw_ext, data);
}

fn extensionFor(data: []const u8) ?[]const u8 {
    const media = read_tool.imageType(data) orelse return null;
    if (std.mem.eql(u8, media, "image/png")) return ".png";
    if (std.mem.eql(u8, media, "image/jpeg")) return ".jpg";
    if (std.mem.eql(u8, media, "image/gif")) return ".gif";
    if (std.mem.eql(u8, media, "image/webp")) return ".webp";
    return null;
}

fn convertibleExtension(data: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, data, "II*\x00") or std.mem.startsWith(u8, data, "MM\x00*")) {
        return ".tiff";
    }
    if (std.mem.startsWith(u8, data, "BM")) return ".bmp";
    if (data.len >= 12 and std.mem.eql(u8, data[4..8], "ftyp")) {
        const brand = data[8..12];
        const brands = [_][]const u8{ "heic", "heix", "hevc", "hevx", "mif1", "msf1", "avif", "avis" };
        for (brands) |candidate| {
            if (std.mem.eql(u8, brand, candidate)) return ".heic";
        }
    }
    return null;
}

fn uploadDir(arena: Allocator, io: Io, env: *const std.process.Environ.Map) SaveError![]const u8 {
    const base = env.get("TMPDIR") orelse "/tmp";
    const trimmed = std.mem.trimEnd(u8, base, "/");
    const root = if (trimmed.len > 0) trimmed else "/";
    const uid = std.c.getuid();
    const dir = try arena.print("{s}/jig-web-{d}", .{ root, uid });
    _ = Io.Dir.cwd().createDirPathStatus(io, dir, private_dir) catch return error.IoFailed;
    return dir;
}

fn writePrivateFile(
    arena: Allocator,
    io: Io,
    dir: []const u8,
    ext: []const u8,
    data: []const u8,
) ![]const u8 {
    const path = try uniquePath(arena, io, dir, ext);
    const file = try Io.Dir.cwd().createFile(io, path, .{
        .exclusive = true,
        .permissions = private_file,
    });
    errdefer Io.Dir.cwd().deleteFile(io, path) catch {}; // ziglint-ignore: Z026
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    return path;
}

fn uniquePath(arena: Allocator, io: Io, dir: []const u8, ext: []const u8) Allocator.Error![]const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    const now_ms = Io.Clock.real.now(io).toMilliseconds();
    return arena.print("{s}/image-{d}-{s}{s}", .{ dir, now_ms, hex, ext });
}

fn convertWithSips(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    raw_ext: []const u8,
    data: []const u8,
) SaveError!Saved {
    const dir = try uploadDir(arena, io, env);
    const src_path = writePrivateFile(arena, io, dir, raw_ext, data) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    defer Io.Dir.cwd().deleteFile(io, src_path) catch {}; // ziglint-ignore: Z026

    const attempts = [_]struct { format: []const u8, ext: []const u8, quality: ?[]const u8 }{
        .{ .format = "png", .ext = ".png", .quality = null },
        .{ .format = "jpeg", .ext = ".jpg", .quality = "85" },
    };
    var saw_oversize = false;
    for (attempts) |attempt| {
        const out_path = try uniquePath(arena, io, dir, attempt.ext);
        const ok = runSips(arena, io, src_path, out_path, attempt.format, attempt.quality) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
        if (!ok) {
            Io.Dir.cwd().deleteFile(io, out_path) catch {}; // ziglint-ignore: Z026
            continue;
        }
        const stat = Io.Dir.cwd().statFile(io, out_path, .{}) catch {
            Io.Dir.cwd().deleteFile(io, out_path) catch {}; // ziglint-ignore: Z026
            continue;
        };
        if (stat.size <= max_image_bytes) {
            // Restrict permissions on the newly created output file.
            if (Io.Dir.cwd().openFile(io, out_path, .{ .mode = .read_only })) |f| {
                defer f.close(io);
                f.setPermissions(io, private_file) catch {}; // ziglint-ignore: Z026
            } else |_| {}
            return .{ .path = out_path, .bytes = @intCast(stat.size) };
        }
        saw_oversize = true;
        Io.Dir.cwd().deleteFile(io, out_path) catch {}; // ziglint-ignore: Z026
    }
    return if (saw_oversize) error.TooLarge else error.UnsupportedType;
}

fn runSips(
    arena: Allocator,
    io: Io,
    src_path: []const u8,
    out_path: []const u8,
    format: []const u8,
    quality: ?[]const u8,
) !bool {
    var argv_buf: [10][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "sips";
    argc += 1;
    argv_buf[argc] = "-s";
    argc += 1;
    argv_buf[argc] = "format";
    argc += 1;
    argv_buf[argc] = format;
    argc += 1;
    if (quality) |q| {
        argv_buf[argc] = "-s";
        argc += 1;
        argv_buf[argc] = "formatOptions";
        argc += 1;
        argv_buf[argc] = q;
        argc += 1;
    }
    argv_buf[argc] = src_path;
    argc += 1;
    argv_buf[argc] = "--out";
    argc += 1;
    argv_buf[argc] = out_path;
    argc += 1;

    const result = try std.process.run(arena, io, .{
        .argv = argv_buf[0..argc],
    });
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

const testing = std.testing;
const helpers = @import("../testing.zig");

const sample_png =
    "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01" ++
    "\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\nIDATx\x9cc\x00\x01" ++
    "\x00\x00\x05\x00\x01\r\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";

test "web: upload saves valid PNG and rejects invalid or oversized inputs" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();

    var env: std.process.Environ.Map = .init(arena);
    try env.put("TMPDIR", tmp.path());

    try testing.expectError(error.Empty, save(arena, io, &env, ""));
    try testing.expectError(error.UnsupportedType, save(arena, io, &env, "not an image"));

    const big = try arena.alloc(u8, max_image_bytes + 1);
    @memset(big, 0);
    @memcpy(big[0..8], "\x89PNG\r\n\x1a\n");
    try testing.expectError(error.TooLarge, save(arena, io, &env, big));

    const saved = try save(arena, io, &env, sample_png);
    try testing.expect(std.mem.endsWith(u8, saved.path, ".png"));
    try testing.expectEqual(sample_png.len, saved.bytes);
    const on_disk = try Io.Dir.cwd().readFileAlloc(io, saved.path, arena, .limited(1024));
    try testing.expectEqualStrings(sample_png, on_disk);
}

test "web: upload converts macOS TIFF to PNG via sips" {
    if (comptime builtin.os.tag != .macos) return;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init();
    defer tmp.cleanup();

    const png_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "in.png" });
    const tiff_path = try Io.Dir.path.join(arena, &.{ tmp.path(), "in.tiff" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = png_path, .data = sample_png });
    const conv = try std.process.run(arena, io, .{
        .argv = &.{ "sips", "-s", "format", "tiff", png_path, "--out", tiff_path },
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, conv.term);

    const tiff = try Io.Dir.cwd().readFileAlloc(io, tiff_path, arena, .limited(1024 * 1024));
    var env: std.process.Environ.Map = .init(arena);
    try env.put("TMPDIR", tmp.path());

    const saved = try save(arena, io, &env, tiff);
    try testing.expect(std.mem.endsWith(u8, saved.path, ".png"));
    const converted = try Io.Dir.cwd().readFileAlloc(io, saved.path, arena, .limited(1024 * 1024));
    try testing.expect(std.mem.startsWith(u8, converted, "\x89PNG\r\n\x1a\n"));
}
