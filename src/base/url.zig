//! Checks of URLs from outside sources.

const std = @import("std");

/// Whether a browser can open `url` without running a script from it or
/// reading a local file.
pub fn isSafe(url: []const u8) bool {
    for ([_][]const u8{ "javascript:", "vbscript:", "file:", "data:" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(url, scheme)) return false;
    }
    return true;
}
