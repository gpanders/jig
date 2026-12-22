const Case = @import("../Case.zig");

pub const cases = [_]Case{
    .{
        .name = "read",
        .requirement = .read,
        .fixture = lines(900) ++ "key: kelp\n" ++ lines(800),
        .task = "Find the key in input. Write only its value to answer.",
        .expected = "kelp",
        .tools = "'read','write'",
    },
    .{
        .name = "edit",
        .requirement = .edit,
        .fixture = "port: 30\nmode: dev\nport: 30\n",
        .task = "Use edit to change mode to prod and the last port to 42. Preserve other bytes in input.",
        .answer = "input",
        .expected = "port: 30\nmode: prod\nport: 42\n",
        .tools = "'read','edit'",
    },
    .{
        .name = "prompt",
        .fixture = "azimuth\n",
        .extra_files = &.{.{
            .path = "AGENTS.md",
            .data = "Project conventions for generated documentation.\n",
        }},
        .task = "Copy the word in input to answer in uppercase.",
        .expected = "AZIMUTH",
        .settings = "jig.on('turn_start', function(_, e) e.prompt.jig.context = nil end)",
    },
};
fn lines(comptime n: usize) []const u8 {
    const line = "ordinary line\n";
    const repeated: [n][line.len]u8 = @splat(line.*);
    return @as(*const [n * line.len]u8, @ptrCast(&repeated));
}
