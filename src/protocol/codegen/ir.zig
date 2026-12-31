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
    action_args: []const Node = &.{},
    action_results: []const Node = &.{},
};

pub const Node = struct {
    name: Text = "",
    doc: Text = "",
    kind: enum {
        object,
        enumeration,
        variant,
        reference,
        string,
        number,
        boolean,
        nullable,
        or_false,
        array,
        map,
        json,
        none,
        literal,
    },
    target: Text = "",
    /// The range of a `number` node.
    number: ?Number = null,
    optional: bool = false,
    fields: []const Node = &.{},
};

/// The values that a JSON number can hold.
pub const Number = struct {
    /// Whether the number is an integer rather than a floating-point number.
    integer: bool,
    /// Whether the number can be negative.
    signed: bool,
    bits: u16,
};
