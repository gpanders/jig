//! Generic deep-copy and release for plain owned Zig value trees.
//!
//! Supports scalars, enums, arrays, optionals, slices (including sentinel-
//! terminated slices), structs, tagged unions, and `std.json.ArrayHashMap`.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Returns a deep copy of `value` whose slices and maps are owned by `gpa`.
pub fn dupe(gpa: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    if (comptime mapValue(T)) |_| {
        var copy: T = .{};
        errdefer deinit(gpa, copy);
        try copy.map.ensureTotalCapacity(gpa, value.map.count());
        for (value.map.keys(), value.map.values()) |key, item| {
            const owned_key = try gpa.dupe(u8, key);
            const owned_item = dupe(gpa, item) catch |err| {
                gpa.free(owned_key);
                return err;
            };
            copy.map.putAssumeCapacity(owned_key, owned_item);
        }
        return copy;
    }
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => return value,
        .optional => return if (value) |inner| try dupe(gpa, inner) else null,
        .array => |info| {
            if (comptime isPlain(info.child)) return value;
            var copy: T = undefined;
            var done: usize = 0;
            errdefer for (copy[0..done]) |item| deinit(gpa, item);
            while (done < info.len) : (done += 1) copy[done] = try dupe(gpa, value[done]);
            return copy;
        },
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .slice);
            if (comptime pointer.sentinel()) |sentinel| {
                comptime std.debug.assert(isPlain(pointer.child));
                return gpa.dupeSentinel(pointer.child, value, sentinel);
            }
            if (comptime isPlain(pointer.child)) return gpa.dupe(pointer.child, value);
            const copy = try gpa.alloc(pointer.child, value.len);
            var done: usize = 0;
            errdefer {
                for (copy[0..done]) |item| deinit(gpa, item);
                gpa.free(copy);
            }
            while (done < value.len) : (done += 1) copy[done] = try dupe(gpa, value[done]);
            return copy;
        },
        .@"struct" => |info| {
            if (comptime isPlain(T)) return value;
            var copy: T = undefined;
            inline for (info.field_names, 0..) |name, index| {
                @field(copy, name) = dupe(gpa, @field(value, name)) catch |err| {
                    inline for (info.field_names[0..index]) |earlier| deinit(gpa, @field(copy, earlier));
                    return err;
                };
            }
            return copy;
        },
        .@"union" => |info| {
            comptime std.debug.assert(info.tag_type != null);
            return switch (value) {
                inline else => |payload, tag| @unionInit(T, @tagName(tag), try dupe(gpa, payload)),
            };
        },
        else => @compileError("owned.dupe cannot copy " ++ @typeName(T)),
    }
}

/// Frees every slice and map inside `value` owned by `gpa`.
pub fn deinit(gpa: Allocator, value: anytype) void {
    const T = @TypeOf(value);
    if (comptime mapValue(T)) |_| {
        for (value.map.keys(), value.map.values()) |key, item| {
            gpa.free(key);
            deinit(gpa, item);
        }
        var map = value.map;
        map.deinit(gpa);
        return;
    }
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .optional => if (value) |inner| deinit(gpa, inner),
        .array => |info| if (comptime !isPlain(info.child)) {
            for (value) |item| deinit(gpa, item);
        },
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .slice);
            if (comptime pointer.sentinel() != null) {
                if (value.len > 0) gpa.free(value);
                return;
            }
            if (comptime !isPlain(pointer.child)) {
                for (value) |item| deinit(gpa, item);
            }
            gpa.free(value);
        },
        .@"struct" => |info| if (comptime !isPlain(T)) {
            inline for (info.field_names) |name| deinit(gpa, @field(value, name));
        },
        .@"union" => switch (value) {
            inline else => |payload| deinit(gpa, payload),
        },
        else => @compileError("owned.deinit cannot free " ++ @typeName(T)),
    }
}

/// Reports deep structural equality of two plain owned value trees.
pub fn eql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .void => return true,
        .bool, .int, .float, .@"enum" => return a == b,
        .optional => {
            if (a == null and b == null) return true;
            if (a == null or b == null) return false;
            return eql(a.?, b.?);
        },
        .array => |info| {
            if (comptime info.child == u8) return std.mem.eql(u8, &a, &b);
            for (a, b) |x, y| if (!eql(x, y)) return false;
            return true;
        },
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .slice);
            if (a.len != b.len) return false;
            if (comptime pointer.child == u8) return std.mem.eql(u8, a, b);
            for (a, b) |x, y| if (!eql(x, y)) return false;
            return true;
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!eql(@field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => |info| {
            comptime std.debug.assert(info.tag_type != null);
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |payload, tag| eql(payload, @field(b, @tagName(tag))),
            };
        },
        else => @compileError("owned.eql cannot compare " ++ @typeName(T)),
    }
}

fn isPlain(comptime T: type) bool {
    if (comptime mapValue(T) != null) return false;
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => true,
        .optional => |opt| isPlain(opt.child),
        .array => |arr| isPlain(arr.child),
        .@"struct" => |info| inline for (info.field_types) |Field| {
            if (!isPlain(Field)) break false;
        } else true,
        .@"union" => |info| inline for (info.field_types) |Field| {
            if (!isPlain(Field)) break false;
        } else true,
        else => false,
    };
}

pub fn mapValue(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct" or !@hasField(T, "map")) return null;
    const Value = @FieldType(@FieldType(T, "map").KV, "value");
    return if (T == std.json.ArrayHashMap(Value)) Value else null;
}
