//! Actions available to UIs and extensions.
//!
//! UIs register their own action names on attach. Core actions activate by
//! state: `interrupt` during a turn, `compact` while idle, `stop` while an
//! agent or a descendant runs or has jobs, `recall` while the user's prompts
//! are queued, and `send_now` while prompts are queued during a turn. A running
//! call offers `tool_stop` and, when supported, `tool_background`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const owned = @import("../base/owned.zig");
const protocol = @import("protocol.zig");
const Json = protocol.Json;

pub const Ended = @import("Ended.zig");

/// One selectable choice for an action parameter.
pub const ParamOption = struct {
    /// Human-readable choice label.
    label: []const u8,
    /// Optional secondary detail shown muted beside the label.
    detail: []const u8 = "",
    /// JSON value submitted in `args[param.name]`. Empty defaults to `label`.
    value: Json = .{},
};

/// Declarative parameter specification for an action.
pub const Param = struct {
    /// Whether the parameter collects free text or chooses from options.
    pub const Kind = enum { text, choice };

    /// Key in the action's `args` object.
    name: []const u8,
    /// Prompt heading shown to the user. Empty defaults to `name`.
    label: []const u8 = "",
    /// Optional description shown in the prompt.
    description: []const u8 = "",
    /// Whether the prompt collects free text or selects from options.
    kind: Kind = .text,
    /// Whether callers must supply a value.
    required: bool = true,
    /// Whether interactive callers prompt for this parameter when absent.
    prompt: bool = true,
    /// Placeholder text for text or custom input.
    placeholder: []const u8 = "",
    /// Initial text value.
    value: []const u8 = "",
    /// Static choices for `kind == .choice`.
    options: []const ParamOption = &.{},
    /// Zero-based initial selection indices for static choices.
    selected: []const u32 = &.{},
    /// Whether multiple choices can be selected.
    multiple: bool = false,
    /// Whether the user may also enter a custom text value alongside choices.
    custom: bool = false,
    /// Whether a single non-custom choice is selected automatically without prompting.
    skip_single: bool = false,
    /// Whether choices or defaults are resolved dynamically via `action_options`.
    dynamic: bool = false,
};

/// Dynamic choices and defaults returned by `action_options`.
pub const OptionsResult = struct {
    /// Available choices for a choice parameter.
    options: []const ParamOption = &.{},
    /// Zero-based initial selection indices for `options`.
    selected: []const u32 = &.{},
    /// Initial text value.
    value: []const u8 = "",
    /// Placeholder text.
    placeholder: []const u8 = "",

    pub fn deinit(self: OptionsResult, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// An action of the core that can run now.
pub const Available = struct {
    /// Action name (e.g. `interrupt` or `tool_background`).
    name: []const u8,
    /// Human-readable label (e.g. `Run in background`).
    label: []const u8,
    /// Optional longer description shown in pickers and palettes.
    description: []const u8 = "",
    /// Where the action was registered.
    source: Source = .core,
    /// Parameters collected interactively or validated on invocation.
    params: []const Param = &.{},
    /// Whether the action is omitted from direct user pickers such as command palettes.
    hidden: bool = false,

    /// Where an action comes from.
    pub const Source = enum {
        /// The core or one of its tools, while their state allows it.
        core,
        /// A command that an extension registered.
        extension,
    };
};

/// One extension action with its optional UI name scope (empty means every UI).
pub const Scoped = struct {
    available: Available,
    ui: []const []const u8 = &.{},

    pub fn allows(self: Scoped, ui_name: ?[]const u8) bool {
        if (self.ui.len == 0) return true;
        const name = ui_name orelse return false;
        for (self.ui) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
        return false;
    }
};

pub fn sameParamOption(x: ParamOption, y: ParamOption) bool {
    return std.mem.eql(u8, x.label, y.label) and
        std.mem.eql(u8, x.detail, y.detail) and
        std.mem.eql(u8, x.value.text, y.value.text);
}

pub fn sameParam(x: Param, y: Param) bool {
    if (!std.mem.eql(u8, x.name, y.name) or
        !std.mem.eql(u8, x.label, y.label) or
        !std.mem.eql(u8, x.description, y.description) or
        x.kind != y.kind or
        x.required != y.required or
        x.prompt != y.prompt or
        !std.mem.eql(u8, x.placeholder, y.placeholder) or
        !std.mem.eql(u8, x.value, y.value) or
        x.multiple != y.multiple or
        x.custom != y.custom or
        x.skip_single != y.skip_single or
        x.dynamic != y.dynamic) return false;
    if (x.options.len != y.options.len) return false;
    for (x.options, y.options) |ox, oy| {
        if (!sameParamOption(ox, oy)) return false;
    }
    return std.mem.eql(u32, x.selected, y.selected);
}

pub fn sameAvailable(x: Available, y: Available) bool {
    if (!std.mem.eql(u8, x.name, y.name) or
        !std.mem.eql(u8, x.label, y.label) or
        !std.mem.eql(u8, x.description, y.description) or
        x.source != y.source or
        x.hidden != y.hidden or
        x.params.len != y.params.len) return false;
    for (x.params, y.params) |px, py| {
        if (!sameParam(px, py)) return false;
    }
    return true;
}

pub fn sameList(a: []const Available, b: []const Available) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!sameAvailable(x, y)) return false;
    }
    return true;
}

pub fn sameScopedList(a: []const Scoped, b: []const Scoped) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!sameAvailable(x.available, y.available)) return false;
        if (x.ui.len != y.ui.len) return false;
        for (x.ui, y.ui) |ux, uy| {
            if (!std.mem.eql(u8, ux, uy)) return false;
        }
    }
    return true;
}

pub fn copyScopedList(gpa: Allocator, list: []const Scoped) Allocator.Error![]const Scoped {
    return owned.dupe(gpa, list);
}

pub fn freeScopedList(gpa: Allocator, list: []const Scoped) void {
    owned.deinit(gpa, list);
}

pub fn allows(action: Available, ui_name: ?[]const u8, scoped: []const Scoped) bool {
    if (action.source != .extension) return true;
    for (scoped) |entry| {
        if (std.mem.eql(u8, entry.available.name, action.name)) return entry.allows(ui_name);
    }
    return true;
}

fn isOverriddenForUi(action: Available, list: []const Available, ui_name: ?[]const u8, scoped: []const Scoped) bool {
    if (action.source != .core) return false;
    for (list) |other| {
        if (other.source != .extension) continue;
        if (std.mem.eql(u8, other.name, action.name) and allows(other, ui_name, scoped)) return true;
    }
    return false;
}

pub fn filterForUi(
    gpa: Allocator,
    list: []const Available,
    ui_name: ?[]const u8,
    scoped: []const Scoped,
) Allocator.Error![]Available {
    var count: usize = 0;
    for (list) |action| {
        if (allows(action, ui_name, scoped) and !isOverriddenForUi(action, list, ui_name, scoped)) count += 1;
    }
    const out = try gpa.alloc(Available, count);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |action| owned.deinit(gpa, action);
        gpa.free(out);
    }
    for (list) |action| {
        if (!allows(action, ui_name, scoped) or isOverriddenForUi(action, list, ui_name, scoped)) continue;
        out[made] = try owned.dupe(gpa, action);
        made += 1;
    }
    return out;
}

pub fn copyList(gpa: Allocator, list: []const Available) Allocator.Error![]Available {
    return copyConcat(gpa, list, &.{});
}

pub fn copyConcat(gpa: Allocator, first: []const Available, second: []const Available) Allocator.Error![]Available {
    const copied = try gpa.alloc(Available, first.len + second.len);
    var made: usize = 0;
    errdefer {
        for (copied[0..made]) |action| owned.deinit(gpa, action);
        gpa.free(copied);
    }
    for ([_][]const Available{ first, second }) |slice| {
        for (slice) |action| {
            copied[made] = try owned.dupe(gpa, action);
            made += 1;
        }
    }
    return copied;
}

pub fn freeList(gpa: Allocator, list: []const Available) void {
    owned.deinit(gpa, list);
}

pub const interrupt: Available = .{ .name = "interrupt", .label = "Interrupt", .description = "Stop the active turn" };
/// Ends the turn and stops jobs for the agent and any busy agents below it.
pub const stop: Available = .{ .name = "stop", .label = "Stop", .description = "Stop the agent and its jobs" };
/// Returns the user's queued prompts to the editor while the current turn
/// continues.
pub const recall: Available = .{
    .name = "recall",
    .label = "Recall queued",
    .description = "Return queued prompts to the editor",
};
/// Interrupts the active step and sends queued prompts immediately.
pub const send_now: Available = .{
    .name = "send_now",
    .label = "Send now",
    .description = "Interrupt and send queued prompts",
};
/// Parameters for the built-in `compact` action.
pub const compact_params = [_]Param{.{
    .name = "instructions",
    .label = "Compact instructions (optional)",
    .kind = .text,
    .required = false,
    .prompt = true,
    .placeholder = "Enter for default compaction",
}};
/// Accepts `{ instructions = "..." }` as JSON arguments.
pub const compact: Available = .{
    .name = "compact",
    .label = "Compact",
    .description = "Summarize earlier conversation",
    .params = &compact_params,
};
/// Parameters for the built-in `mcp_refresh` action.
pub const mcp_refresh_params = [_]Param{.{
    .name = "server",
    .label = "MCP server",
    .kind = .choice,
    .required = false,
    .prompt = true,
    .skip_single = true,
    .dynamic = true,
}};
/// Refreshes tool catalogs and reconnects failed MCP servers.
pub const mcp_refresh: Available = .{
    .name = "mcp_refresh",
    .label = "Refresh MCP",
    .description = "Refresh tools and reconnect MCP servers",
    .params = &mcp_refresh_params,
};
/// Stops a running foreground tool call without aborting the step.
pub const tool_stop: Available = .{
    .name = "tool_stop",
    .label = "Stop",
    .description = "Stop the running tool call",
};
/// Moves a running foreground tool call to a background job.
pub const tool_background: Available = .{
    .name = "tool_background",
    .label = "Run in background",
    .description = "Move running tool to background",
};

const set_transcription_model_params = [_]Param{.{
    .name = "model",
    .label = "Transcription model",
    .kind = .choice,
    .dynamic = true,
}};
/// Selects the model that transcribes voice prompts.
pub const set_transcription_model: Available = .{
    .name = "set_transcription_model",
    .label = "Switch transcription model",
    .description = "Choose the speech-to-text model",
    .params = &set_transcription_model_params,
};

/// Parameters for the built-in `convert` action. The core lists the languages
/// of the registered converters as the options of `lang`.
pub const convert_params = [_]Param{
    .{ .name = "lang", .label = "Language", .kind = .choice },
    .{ .name = "data", .label = "Text" },
    .{ .name = "options", .label = "Options", .required = false, .prompt = false },
};
/// Converts a fenced code block to a MIME type that the calling UI accepts.
pub const convert: Available = .{
    .name = "convert",
    .label = "Convert code block",
    .description = "Convert a code block with an extension's converter",
    .params = &convert_params,
    .hidden = true,
};

/// Arguments for the built-in `compact` action.
pub const CompactArgs = struct {
    /// Optional custom instructions for the compaction summary.
    instructions: []const u8 = "",
};

/// Arguments for the built-in `mcp_refresh` action.
pub const McpRefreshArgs = struct {
    /// Optional MCP server name to refresh. Omit to refresh all servers.
    server: ?[]const u8 = null,
};

/// Arguments for the built-in `set_transcription_model` action.
pub const SetTranscriptionModelArgs = struct {
    /// `provider/name`, or `auto` to let the core select the model.
    model: []const u8,

    pub const automatic = "auto";
};

/// Arguments for the built-in `convert` action.
pub const ConvertArgs = struct {
    /// Language of the code block.
    lang: []const u8,
    /// Text of the code block.
    data: []const u8,
    /// Any JSON value. The core passes it to the converter without reading it.
    options: Json = .{},
};

/// The converted form of a code block.
pub const ConvertResult = struct {
    /// MIME type of `data`, one that the UI accepts.
    mime: []const u8,
    /// Text, or base64 when the type is binary.
    data: []const u8,
};

/// Typed arguments for built-in core actions that accept structured payloads.
pub const CoreArgs = union(enum) {
    /// Arguments for `compact`.
    compact: CompactArgs,
    /// Arguments for `mcp_refresh`.
    mcp_refresh: McpRefreshArgs,
    /// Arguments for `set_transcription_model`.
    set_transcription_model: SetTranscriptionModelArgs,
    /// Arguments for `convert`.
    convert: ConvertArgs,
};

/// Typed return values for built-in core actions that return structured payloads.
pub const CoreResult = union(enum) {
    /// `compact` returns null.
    compact,
    /// `mcp_refresh` returns null.
    mcp_refresh,
    /// `set_transcription_model` returns null.
    set_transcription_model,
    /// `convert` returns null when no converter returned a type that the UI accepts.
    convert: ?ConvertResult,
};

/// Dispatches the functions of extension actions asynchronously.
pub const Caller = struct {
    pub const Changed = struct {
        ctx: *anyopaque,
        notify: *const fn (ctx: *anyopaque) void,
    };

    pub const Outcome = union(enum) {
        /// JSON-encoded return value, or empty when the action returned nothing.
        ok: []const u8,
        /// Error message when the action failed or was interrupted.
        err: []const u8,
    };

    pub const Done = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, outcome: Outcome) void,

        pub const nobody: Done = .{ .ctx = undefined, .run = ignore };

        pub fn call(self: Done, outcome: Outcome) void {
            self.run(self.ctx, outcome);
        }

        fn ignore(_: *anyopaque, _: Outcome) void {}
    };

    ctx: *anyopaque,
    /// Starts `function` with optional `args_json`, the invoking client's
    /// serial (null when triggered internally) and the id of the agent
    /// that it runs for, without blocking. Invokes `done` from any task
    /// when finished.
    call: *const fn (
        ctx: *anyopaque,
        function: i32,
        args_json: []const u8,
        peer: ?u32,
        agent: []const u8,
        done: Done,
    ) error{OutOfMemory}!void,
    /// Starts a dynamic parameter options function and delivers a serialized
    /// `OptionsResult` JSON payload via `done`.
    call_options: ?*const fn (
        ctx: *anyopaque,
        function: i32,
        args_json: []const u8,
        peer: ?u32,
        agent: []const u8,
        done: Done,
    ) error{OutOfMemory}!void = null,
    /// Stops all running action functions.
    stop: *const fn (ctx: *anyopaque) void,
    /// Returns registered extension actions allocated in `arena`.
    list: ?*const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const Scoped = null,
    /// Looks up a registered extension action's function ref by `name`.
    lookup: ?*const fn (ctx: *anyopaque, name: []const u8) ?i32 = null,
    /// Looks up a dynamic parameter's options function ref by action and param name.
    lookup_param: ?*const fn (ctx: *anyopaque, name: []const u8, param: []const u8) ?i32 = null,
    /// Registers or clears the callback invoked when extension actions change.
    set_changed: ?*const fn (ctx: *anyopaque, changed: ?Changed) void = null,
    /// Whether no background extension timer callbacks are currently running.
    idle: ?*const fn (ctx: *anyopaque) bool = null,
};

/// Validates that `args_json` supplies every required parameter in `params`.
pub fn hasRequiredArgs(gpa: Allocator, params: []const Param, args_json: []const u8) bool {
    var has_required = false;
    for (params) |param| {
        if (param.required) {
            has_required = true;
            break;
        }
    }
    if (!has_required) return true;
    if (args_json.len == 0) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, args_json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;
    for (params) |param| {
        if (!param.required) continue;
        const val = obj.get(param.name) orelse return false;
        if (val == .null) return false;
        if (param.kind == .text) {
            if (val != .string or val.string.len == 0) return false;
        }
    }
    return true;
}
