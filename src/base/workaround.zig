//! Compile-time checks for code that works around a Zig bug or a gap in std.
//! Each check fails compilation when the workaround may no longer be needed.
//! Search for `workaround.` to find every workaround.

const std = @import("std");
const builtin = @import("builtin");

/// Fails compilation when `fixed` is true. `fixed` is a comptime test that
/// is true once Zig fixes `problem`.
pub fn removeWhen(comptime fixed: bool, comptime problem: []const u8) void {
    if (fixed) @compileError("Zig fixed this, so remove the workaround: " ++ problem);
}

/// Fails compilation with any Zig release newer than `version`. Use it when
/// no comptime test can detect the fix. After an upgrade, remove the
/// workaround if Zig fixed `problem`, or else set `version` to the new release.
pub fn recheckAfter(comptime version: []const u8, comptime problem: []const u8) void {
    const checked = std.SemanticVersion.parse(version) catch @compileError("invalid version: " ++ version);
    if (builtin.zig_version.order(checked) == .gt) {
        @compileError("check whether Zig " ++ builtin.zig_version_string ++ " fixed this, " ++
            "then remove the workaround or set its version: " ++ problem);
    }
}
