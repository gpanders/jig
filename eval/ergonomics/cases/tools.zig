const Case = @import("../Case.zig");
pub const cases = [_]Case{
    .{
        .name = "smoke",
        .task = "tools",
        .answer = "fake.txt",
        .expected = "ho",
        .seconds = 15,
        .tools = "'write','bash','read'",
    },
    .{
        .name = "fanout",
        .requirement = .fanout,
        .fixture = "7\n",
        .path = "left",
        .task = "Use Lua and the tool catalog to read left and right in parallel. Write their sum to answer.",
        .expected = "18",
    },
    .{
        .name = "cwd",
        .requirement = .cwd,
        .fixture = "otter\n",
        .path = "sub/data",
        .task = "Run cat data with sub as the working directory. Save its output in answer at the project root.",
        .expected = "otter",
        .tools = "'bash','write'",
    },
    .{
        .name = "job",
        .requirement = .job,
        .fixture = "sleep 2; echo plum\n",
        .task = "Start sh input as a background job. Wait for completion and write its output to answer.",
        .expected = "plum",
        .tools = "'bash','write','job.wait','job.output','job.status'",
    },
    .{
        .name = "mcp",
        .requirement = .mcp,
        .task = "Discover the parcel lookup tool. Query parcel 14 with a null tag. Write only its color to answer.",
        .expected = "saffron",
        .tools = "'lua','write','parcel-test.lookup'",
        .settings = "jig.mcp['parcel-test'] = { command = { runner, 'ergonomics', 'fixture' }, sandbox = false }",
    },
};
