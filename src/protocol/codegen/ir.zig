const std = @import("std");
const Writer = std.Io.Writer;
const Text = []const u8;

pub const Backend = struct {
    filename: Text,
    write: *const fn (*Writer, *const Schema) Writer.Error!void,
};

pub const Schema = struct {
    requests: []const Node,
    results: []const Node,
    messages: []const Node,
    errors: []const Node,
    types: []const Node,

    pub fn envelopes(self: *const Schema) [3]Node {
        return .{
            .{ .name = "Notifications", .kind = .object, .fields = self.messages },
            .{ .name = "Requests", .kind = .object, .fields = self.requests },
            .{ .name = "Results", .kind = .object, .fields = self.results },
        };
    }
};

pub const Node = struct {
    name: Text = "",
    doc: Text = "",
    kind: enum {
        object,
        enumeration,
        variant,
        flattened,
        reference,
        string,
        number,
        boolean,
        nullable,
        array,
        map,
        json,
        none,
        literal,
    },
    target: Text = "",
    optional: bool = false,
    fields: []const Node = &.{},
};
