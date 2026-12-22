//! Test-only allocator that places each allocation on its own virtual memory
//! page(s) with a trailing `PROT_NONE` guard page and transitions freed pages
//! to `PROT_NONE` (quarantined until `deinit`) so single-threaded use-after-free
//! reads and writes trap immediately with `SIGSEGV`.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const workaround = @import("../base/workaround.zig");

comptime {
    workaround.recheckAfter(
        "0.17.1",
        "std.heap.DebugAllocator does not unmap or PROT_NONE freed pages to trap single-threaded use-after-free",
    );
}

const GuardAllocator = @This();

const Mapping = struct {
    slice: []align(std.heap.page_size_min) u8,
    live: bool,
};

io: Io,
backing: Allocator,
lock: Io.Mutex = .init,
mappings: std.ArrayList(Mapping) = .empty,

pub fn init(backing: Allocator, io: Io) GuardAllocator {
    return .{ .io = io, .backing = backing };
}

pub fn deinit(self: *GuardAllocator) void {
    var leaked: usize = 0;
    for (self.mappings.items) |mapping| {
        if (mapping.live) leaked += 1;
        std.posix.munmap(mapping.slice);
    }
    self.mappings.deinit(self.backing);
    assert(leaked == 0);
    self.* = undefined;
}

pub fn allocator(self: *GuardAllocator) Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        },
    };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const self: *GuardAllocator = @ptrCast(@alignCast(ctx));
    const page = std.heap.pageSize();
    if (alignment.toByteUnits() > page) return null;
    const data_len = std.mem.alignForward(usize, @max(len, 1), page);
    const total_len = std.math.add(usize, data_len, page) catch return null;

    const mapped = std.posix.mmap(
        null,
        total_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    ) catch return null;

    const guard_ptr: *align(std.heap.page_size_min) anyopaque = @ptrCast(@alignCast(mapped.ptr + data_len));
    if (std.c.mprotect(guard_ptr, page, .{}) != 0) {
        std.posix.munmap(mapped);
        return null;
    }

    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    self.mappings.append(self.backing, .{ .slice = mapped, .live = true }) catch {
        std.posix.munmap(mapped);
        return null;
    };
    return mapped.ptr;
}

fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
    return false;
}

fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
    return null;
}

fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    const self: *GuardAllocator = @ptrCast(@alignCast(ctx));
    self.lock.lockUncancelable(self.io);
    defer self.lock.unlock(self.io);
    for (self.mappings.items) |*mapping| {
        if (mapping.slice.ptr == memory.ptr) {
            assert(mapping.live);
            mapping.live = false;
            const rc = std.c.mprotect(@ptrCast(mapping.slice.ptr), mapping.slice.len, .{});
            assert(rc == 0);
            return;
        }
    }
    unreachable;
}

const testing = std.testing;

test "GuardAllocator allocates, frees to PROT_NONE quarantine, and detects zero leaks on deinit" {
    var guard: GuardAllocator = .init(testing.allocator, testing.io);
    defer guard.deinit();
    const gpa = guard.allocator();

    const buf = try gpa.alloc(u8, 64);
    @memset(buf, 0x5a);
    try testing.expectEqual(@as(u8, 0x5a), buf[0]);
    try testing.expectEqual(@as(u8, 0x5a), buf[63]);
    gpa.free(buf);
}
