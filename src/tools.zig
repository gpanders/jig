const std = @import("std");
const os = @import("os.zig");

const Allocator = std.mem.Allocator;

pub const Context = struct {
    io: std.Io,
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
    _ = ctx;
    _ = arena;
    _ = args_json;
    _ = name;
    return .{ .text = "not implemented", .display = "not implemented", .is_error = true };
}

test {
    _ = @import("tools_test.zig");
}
