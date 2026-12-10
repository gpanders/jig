//! Comptime-driven CLI argument parser and help renderer.
//! Parses long/short flags, `--flag=value`, typed values (`bool`, strings,
//! integers, enums, `Seconds`), positional arguments, and `--` passthrough
//! without heap allocations.

const std = @import("std");

const Io = std.Io;

pub const max_positionals: usize = 8;

/// Positive finite duration parsed from seconds into milliseconds.
pub const Seconds = struct {
    ms: u64,

    pub fn parse(raw: []const u8) error{InvalidValue}!Seconds {
        const secs = std.fmt.parseFloat(f64, raw) catch return error.InvalidValue;
        if (!std.math.isFinite(secs) or secs <= 0) return error.InvalidValue;
        const ms = secs * 1000.0;
        if (ms >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) {
            return .{ .ms = std.math.maxInt(u64) };
        }
        return .{ .ms = @max(@as(u64, 1), @as(u64, @intFromFloat(@ceil(ms)))) };
    }
};

pub const FlagSpec = struct {
    long: []const u8 = "",
    short: ?u8 = null,
    value: []const u8 = "",
    help: []const u8 = "",
};

pub const PositionalSpec = struct {
    name: []const u8,
    required: bool = true,
};

pub const ParseMode = struct {
    /// When true, `--` or the first positional stops flag parsing and places
    /// remaining arguments in `rest`.
    stop_at_positional: bool = false,
};

pub const Diagnostic = struct {
    kind: Kind = .none,
    field: []const u8 = "",
    flag: []const u8 = "",
    value: []const u8 = "",

    pub const Kind = enum {
        none,
        unknown_flag,
        missing_value,
        invalid_value,
        unexpected_value,
        missing_positional,
        unexpected_arg,
    };

    pub fn write(self: Diagnostic, writer: *Io.Writer, command_name: []const u8) Io.Writer.Error!void {
        switch (self.kind) {
            .none => {},
            .unknown_flag => try writer.print("{s}: unknown flag '{s}'\n", .{ command_name, self.flag }),
            .missing_value => try writer.print("{s}: {s} requires a value\n", .{ command_name, self.flag }),
            .invalid_value => try writer.print(
                "{s}: invalid value for {s}: '{s}'\n",
                .{ command_name, self.flag, self.value },
            ),
            .unexpected_value => try writer.print("{s}: {s} does not take a value\n", .{ command_name, self.flag }),
            .missing_positional => try writer.print("{s}: missing {s}\n", .{ command_name, self.value }),
            .unexpected_arg => try writer.print("{s}: unexpected argument '{s}'\n", .{ command_name, self.value }),
        }
    }
};

pub const Error = error{ParseFailed};

pub fn Parsed(comptime T: type) type {
    return struct {
        const Self = @This();

        options: T = .{},
        help: bool = false,
        positionals: [max_positionals][]const u8 = undefined,
        positional_count: usize = 0,
        rest: []const []const u8 = &.{},

        pub fn positional(self: *const Self, index: usize) ?[]const u8 {
            if (index >= self.positional_count) return null;
            return self.positionals[index];
        }
    };
}

/// Returns whether `arg` is `-h` or `--help`.
pub fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

/// Parses `args` into `T` according to `T.cli_spec` (when declared) or field
/// names alone. On failure, populates `diag` and returns `error.ParseFailed`.
pub fn parse(
    comptime T: type,
    args: []const []const u8,
    mode: ParseMode,
    diag: *Diagnostic,
) Error!Parsed(T) {
    comptime validateSpec(T);
    diag.* = .{};

    var out: Parsed(T) = .{};
    const pos_specs = comptime positionalSpecs(T);
    var end_of_flags = false;

    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (!end_of_flags and std.mem.eql(u8, arg, "--")) {
            if (mode.stop_at_positional) {
                out.rest = args[idx + 1 ..];
                return out;
            }
            end_of_flags = true;
            continue;
        }
        if (!end_of_flags and isHelp(arg)) {
            out.help = true;
            return out;
        }
        if (!end_of_flags and arg.len > 1 and arg[0] == '-') {
            try parseFlagToken(T, &out.options, args, &idx, diag);
            continue;
        }
        if (mode.stop_at_positional) {
            out.rest = args[idx..];
            return out;
        }
        if (out.positional_count >= pos_specs.len) {
            diag.* = .{ .kind = .unexpected_arg, .value = arg };
            return error.ParseFailed;
        }
        out.positionals[out.positional_count] = arg;
        out.positional_count += 1;
    }

    for (pos_specs, 0..) |spec, i| {
        if (spec.required and i >= out.positional_count) {
            diag.* = .{ .kind = .missing_positional, .value = spec.name };
            return error.ParseFailed;
        }
    }
    return out;
}

/// Writes generated usage and flag help for `T` to `writer`.
pub fn writeHelp(
    comptime T: type,
    writer: *Io.Writer,
    command_name: []const u8,
    summary: []const u8,
    footer: []const u8,
) Io.Writer.Error!void {
    comptime validateSpec(T);
    const field_names = @typeInfo(T).@"struct".field_names;
    const pos_specs = comptime positionalSpecs(T);

    try writer.print("Usage: {s}", .{command_name});
    for (pos_specs) |spec| {
        if (spec.required) {
            try writer.print(" {s}", .{spec.name});
        } else {
            try writer.print(" [{s}]", .{spec.name});
        }
    }
    if (field_names.len > 0) try writer.writeAll(" [options]");
    try writer.writeByte('\n');

    if (summary.len > 0) {
        try writer.print("\n{s}\n", .{summary});
    }
    if (field_names.len > 0) {
        try writer.writeAll("\nOptions:\n");
        const col_width = comptime maxFlagColumnWidth(T);
        inline for (field_names) |name| {
            const spec = comptime flagSpecFor(T, name);
            const label = comptime flagLabel(@FieldType(T, name), name, spec);
            try writer.print("  {s}", .{label});
            if (spec.help.len > 0) {
                const pad = col_width - label.len + 2;
                var p: usize = 0;
                while (p < pad) : (p += 1) try writer.writeByte(' ');
                try writer.writeAll(spec.help);
            }
            try writer.writeByte('\n');
        }
    }
    if (footer.len > 0) {
        try writer.print("\n{s}\n", .{footer});
    }
}

fn parseFlagToken(
    comptime T: type,
    options: *T,
    args: []const []const u8,
    idx: *usize,
    diag: *Diagnostic,
) Error!void {
    const arg = args[idx.*];
    const eq = std.mem.findScalar(u8, arg, '=');
    const raw_name = if (eq) |pos| arg[0..pos] else arg;
    const inline_val: ?[]const u8 = if (eq) |pos| arg[pos + 1 ..] else null;

    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const FieldType = @FieldType(T, name);
        const spec = comptime flagSpecFor(T, name);
        const long_flag = comptime "--" ++ longName(name, spec);
        const matched_long = std.mem.eql(u8, raw_name, long_flag);
        const matched_short = if (spec.short) |ch|
            raw_name.len == 2 and raw_name[0] == '-' and raw_name[1] == ch
        else
            false;
        if (matched_long or matched_short) {
            if (FieldType == bool) {
                if (inline_val != null) {
                    diag.* = .{ .kind = .unexpected_value, .field = name, .flag = raw_name };
                    return error.ParseFailed;
                }
                @field(options, name) = true;
                return;
            }
            const raw_val = inline_val orelse blk: {
                if (idx.* + 1 >= args.len) {
                    diag.* = .{ .kind = .missing_value, .field = name, .flag = raw_name };
                    return error.ParseFailed;
                }
                idx.* += 1;
                break :blk args[idx.*];
            };
            const parsed = parseValue(FieldType, raw_val) catch {
                diag.* = .{
                    .kind = .invalid_value,
                    .field = name,
                    .flag = raw_name,
                    .value = raw_val,
                };
                return error.ParseFailed;
            };
            @field(options, name) = parsed;
            return;
        }
    }
    diag.* = .{ .kind = .unknown_flag, .flag = raw_name };
    return error.ParseFailed;
}

fn parseValue(comptime V: type, raw: []const u8) error{InvalidValue}!V {
    if (@typeInfo(V) == .optional) {
        return try parseValue(@typeInfo(V).optional.child, raw);
    }
    if (V == []const u8) return raw;
    if (V == Seconds) return Seconds.parse(raw);
    return switch (@typeInfo(V)) {
        .int => std.fmt.parseInt(V, raw, 10) catch return error.InvalidValue,
        .@"enum" => std.meta.stringToEnum(V, raw) orelse return error.InvalidValue,
        else => @compileError("unsupported CLI option type: " ++ @typeName(V)),
    };
}

fn positionalSpecs(comptime T: type) []const PositionalSpec {
    if (!@hasDecl(T, "cli_spec")) return &.{};
    const spec = T.cli_spec;
    if (!@hasField(@TypeOf(spec), "positionals")) return &.{};
    const raw = spec.positionals;
    comptime {
        var out: [raw.len]PositionalSpec = undefined;
        for (raw, 0..) |entry, i| {
            out[i] = .{
                .name = entry.name,
                .required = if (@hasField(@TypeOf(entry), "required")) entry.required else true,
            };
        }
        const final = out;
        return &final;
    }
}

fn flagSpecFor(comptime T: type, comptime field_name: []const u8) FlagSpec {
    if (!@hasDecl(T, "cli_spec")) return .{};
    const spec = T.cli_spec;
    if (!@hasField(@TypeOf(spec), "flags")) return .{};
    const flags = spec.flags;
    if (!@hasField(@TypeOf(flags), field_name)) return .{};
    const entry = @field(flags, field_name);
    return .{
        .long = if (@hasField(@TypeOf(entry), "long")) entry.long else "",
        .short = if (@hasField(@TypeOf(entry), "short")) entry.short else null,
        .value = if (@hasField(@TypeOf(entry), "value")) entry.value else "",
        .help = if (@hasField(@TypeOf(entry), "help")) entry.help else "",
    };
}

fn longName(comptime field_name: []const u8, comptime spec: FlagSpec) []const u8 {
    if (spec.long.len > 0) return spec.long;
    comptime {
        var buf: [field_name.len]u8 = undefined;
        for (field_name, 0..) |ch, i| {
            buf[i] = if (ch == '_') '-' else ch;
        }
        const final = buf;
        return &final;
    }
}

fn flagLabel(comptime FieldType: type, comptime field_name: []const u8, comptime spec: FlagSpec) []const u8 {
    const long_part = "--" ++ longName(field_name, spec);
    const prefix = if (spec.short) |ch|
        [_]u8{ '-', ch, ',', ' ' } ++ long_part
    else
        long_part;
    if (FieldType == bool) return prefix;
    const val = if (spec.value.len > 0) spec.value else "VALUE";
    return prefix ++ " " ++ val;
}

fn maxFlagColumnWidth(comptime T: type) usize {
    var max_len: usize = 0;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const spec = flagSpecFor(T, name);
        const len = flagLabel(@FieldType(T, name), name, spec).len;
        if (len > max_len) max_len = len;
    }
    return max_len;
}

fn validateSpec(comptime T: type) void {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("cli options must be a struct");
    const pos = positionalSpecs(T);
    if (pos.len > max_positionals) @compileError("too many positional specs");
    var saw_optional = false;
    for (pos) |p| {
        if (!p.required) {
            saw_optional = true;
        } else if (saw_optional) {
            @compileError("required positional cannot follow optional positional");
        }
    }
    if (@hasDecl(T, "cli_spec") and @hasField(@TypeOf(T.cli_spec), "flags")) {
        inline for (@typeInfo(@TypeOf(T.cli_spec.flags)).@"struct".field_names) |spec_name| {
            if (!@hasField(T, spec_name)) {
                @compileError("cli_spec.flags names unknown field: " ++ spec_name);
            }
        }
    }
    const names = info.@"struct".field_names;
    inline for (names, 0..) |a, i| {
        const sa = flagSpecFor(T, a);
        const la = longName(a, sa);
        inline for (names[i + 1 ..]) |b| {
            const sb = flagSpecFor(T, b);
            if (std.mem.eql(u8, la, longName(b, sb))) {
                @compileError("duplicate CLI flag: --" ++ la);
            }
            if (sa.short != null and sb.short != null and sa.short.? == sb.short.?) {
                @compileError("duplicate CLI short flag");
            }
        }
    }
}

const testing = std.testing;

test "cli.parse handles flags, short aliases, equals form, enums, Seconds, and positionals" {
    const Mode = enum { fast, slow };
    const Opts = struct {
        all: bool = false,
        count: u32 = 1,
        mode: Mode = .fast,
        timeout: ?Seconds = null,
        log_file: ?[]const u8 = null,

        pub const cli_spec = .{
            .positionals = &.{
                .{ .name = "TARGET" },
                .{ .name = "TEXT", .required = false },
            },
            .flags = .{
                .all = .{ .short = 'a', .help = "include all" },
                .count = .{ .value = "N", .help = "item count" },
                .mode = .{ .value = "MODE", .help = "fast or slow" },
                .timeout = .{ .value = "SEC", .help = "timeout" },
                .log_file = .{ .value = "PATH", .help = "log path" },
            },
        };
    };

    var diag: Diagnostic = .{};
    const parsed = try parse(Opts, &.{
        "-a",
        "--count=5",
        "--mode",
        "slow",
        "--timeout",
        "0.25",
        "--log-file",
        "-dash-path",
        "target-1",
        "--",
        "--literal-text",
    }, .{}, &diag);
    try testing.expect(!parsed.help);
    try testing.expect(parsed.options.all);
    try testing.expectEqual(@as(u32, 5), parsed.options.count);
    try testing.expectEqual(Mode.slow, parsed.options.mode);
    try testing.expectEqual(@as(u64, 250), parsed.options.timeout.?.ms);
    try testing.expectEqualStrings("-dash-path", parsed.options.log_file.?);
    try testing.expectEqualStrings("target-1", parsed.positional(0).?);
    try testing.expectEqualStrings("--literal-text", parsed.positional(1).?);
}

test "cli.parse reports diagnostics, help, and stop_at_positional passthrough" {
    const Opts = struct {
        port: u16 = 8080,
        verbose: bool = false,

        pub const cli_spec = .{
            .flags = .{
                .port = .{ .value = "PORT", .help = "listen port" },
                .verbose = .{ .short = 'v', .help = "verbose output" },
            },
        };
    };

    var diag: Diagnostic = .{};
    const pass = try parse(Opts, &.{ "--port", "9000", "--", "--model", "fake" }, .{
        .stop_at_positional = true,
    }, &diag);
    try testing.expectEqual(@as(u16, 9000), pass.options.port);
    try testing.expectEqual(@as(usize, 2), pass.rest.len);
    try testing.expectEqualStrings("--model", pass.rest[0]);

    const help = try parse(Opts, &.{"--help"}, .{}, &diag);
    try testing.expect(help.help);

    try testing.expectError(error.ParseFailed, parse(Opts, &.{"--nope"}, .{}, &diag));
    try testing.expectEqual(Diagnostic.Kind.unknown_flag, diag.kind);
    try testing.expectEqualStrings("--nope", diag.flag);

    try testing.expectError(error.ParseFailed, parse(Opts, &.{"--port"}, .{}, &diag));
    try testing.expectEqual(Diagnostic.Kind.missing_value, diag.kind);

    try testing.expectError(error.ParseFailed, parse(Opts, &.{ "--port", "abc" }, .{}, &diag));
    try testing.expectEqual(Diagnostic.Kind.invalid_value, diag.kind);
    try testing.expectEqualStrings("abc", diag.value);

    try testing.expectError(error.ParseFailed, parse(Opts, &.{"--verbose=1"}, .{}, &diag));
    try testing.expectEqual(Diagnostic.Kind.unexpected_value, diag.kind);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeHelp(Opts, &out.writer, "jig demo", "Demo command.", "");
    try testing.expect(std.mem.find(u8, out.written(), "--port PORT") != null);
    try testing.expect(std.mem.find(u8, out.written(), "-v, --verbose") != null);
}
