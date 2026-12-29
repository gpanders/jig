const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

fn xdgDir(
    arena: Allocator,
    env: *const Environ.Map,
    env_var: []const u8,
    fallback: []const []const u8,
) error{ OutOfMemory, NoHome }![]const u8 {
    if (env.get(env_var)) |base| if (base.len > 0) {
        return Io.Dir.path.join(arena, &.{ base, "jig" });
    };
    const home = env.get("HOME") orelse return error.NoHome;
    var parts: [4][]const u8 = undefined;
    parts[0] = home;
    @memcpy(parts[1 .. 1 + fallback.len], fallback);
    parts[1 + fallback.len] = "jig";
    return Io.Dir.path.join(arena, parts[0 .. 2 + fallback.len]);
}

pub fn configDir(arena: Allocator, env: *const Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    return xdgDir(arena, env, "XDG_CONFIG_HOME", &.{".config"});
}

pub fn dataDir(arena: Allocator, env: *const Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    return xdgDir(arena, env, "XDG_DATA_HOME", &.{ ".local", "share" });
}

pub fn stateDir(arena: Allocator, env: *const Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    return xdgDir(arena, env, "XDG_STATE_HOME", &.{ ".local", "state" });
}

pub fn cacheDir(arena: Allocator, env: *const Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    return xdgDir(arena, env, "XDG_CACHE_HOME", &.{".cache"});
}

pub fn extensionsDir(
    arena: Allocator,
    env: *const Environ.Map,
) error{ OutOfMemory, NoHome }![]const u8 {
    return Io.Dir.path.join(arena, &.{ try dataDir(arena, env), "extensions" });
}

const testing = std.testing;

test "the config is in the XDG config directory, or below the home directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.config/jig", try configDir(arena, &env));
    try env.put("XDG_CONFIG_HOME", "");
    try testing.expectEqualStrings("/home/u/.config/jig", try configDir(arena, &env));
    try env.put("XDG_CONFIG_HOME", "/cfg");
    try testing.expectEqualStrings("/cfg/jig", try configDir(arena, &env));
    _ = env.swapRemove("HOME");
    _ = env.swapRemove("XDG_CONFIG_HOME");
    try testing.expectError(error.NoHome, configDir(arena, &env));
}

test "the data is in the XDG data directory, or below the home directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.local/share/jig", try dataDir(arena, &env));
    try env.put("XDG_DATA_HOME", "");
    try testing.expectEqualStrings("/home/u/.local/share/jig", try dataDir(arena, &env));
    try env.put("XDG_DATA_HOME", "/data");
    try testing.expectEqualStrings("/data/jig", try dataDir(arena, &env));
    try testing.expectEqualStrings("/data/jig/extensions", try extensionsDir(arena, &env));
    _ = env.swapRemove("HOME");
    _ = env.swapRemove("XDG_DATA_HOME");
    try testing.expectError(error.NoHome, dataDir(arena, &env));
    try testing.expectError(error.NoHome, extensionsDir(arena, &env));
}

test "the state is in the XDG state directory, or below the home directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    try testing.expectEqualStrings("/home/u/.local/state/jig", try stateDir(arena, &env));
    try env.put("XDG_STATE_HOME", "");
    try testing.expectEqualStrings("/home/u/.local/state/jig", try stateDir(arena, &env));
    try env.put("XDG_STATE_HOME", "/state");
    try testing.expectEqualStrings("/state/jig", try stateDir(arena, &env));
    _ = env.swapRemove("HOME");
    _ = env.swapRemove("XDG_STATE_HOME");
    try testing.expectError(error.NoHome, stateDir(arena, &env));
}
