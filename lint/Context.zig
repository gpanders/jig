const std = @import("std");
const Allocator = std.mem.Allocator;

const Source = @import("Source.zig");

arena: Allocator,
gpa: Allocator,
io: std.Io,
sources: *Source.Cache,
environ_map: *std.process.Environ.Map,
zig_lib_path: []const u8,
config_path: []const u8 = "lint/config.zon",
