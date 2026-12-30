const std = @import("std");
const mem = std.mem;
const math = std.math;

const Args = @import("Args.zig");

const Config = @This();

arena: mem.Allocator,
text: []const u8,
index: usize,

pub const Error = error{ InvalidConfig, OutOfMemory };

const Value = union(enum) {
    boolean: bool,
    integer: u64,
    text: []const u8,
    list: Args.StringList,
};

const Setting = enum {
    @"display-full-paths",
    @"display-apparent-size",
    reverse,
    @"no-colors",
    @"force-colors",
    dim,
    @"no-bars",
    @"skip-total",
    @"screen-reader",
    @"ignore-hidden",
    @"limit-filesystem",
    @"output-format",
    @"min-size",
    @"only-dir",
    @"only-file",
    @"disable-progress",
    depth,
    @"bars-on-right",
    threads,
    @"output-json",
    @"print-errors",
    @"files0-from",
    @"number-of-lines",
    @"files-from",
    collapse,
    @"ignore-directory",
    @"invert-filter",
};

pub fn parse(arena: mem.Allocator, text: []const u8) Error!Args {
    var args: Args = .empty;
    var config: Config = .{ .arena = arena, .text = text, .index = 0 };

    while (config.skipToNextKey()) {
        if (config.peek() == '[') {
            break;
        }

        const key = try config.parseKey();
        config.skipSpaces();

        if (config.peek() == '.') {
            try config.skipSetting();
            continue;
        }

        const setting = std.meta.stringToEnum(Setting, key) orelse {
            try config.skipSetting();
            continue;
        };

        try config.expect('=');
        config.skipSpaces();
        try apply(&args, setting, try config.parseValue());
        try config.expectLineEnd();
    }

    return args;
}

fn apply(args: *Args, setting: Setting, value: Value) Error!void {
    switch (setting) {
        .@"display-full-paths" => args.full_paths = try booleanFrom(value),
        .@"display-apparent-size" => args.apparent_size = try booleanFrom(value),
        .reverse => args.reverse = try booleanFrom(value),
        .@"no-colors" => args.no_colors = try booleanFrom(value),
        .@"force-colors" => args.force_colors = try booleanFrom(value),
        .dim => args.dim = try booleanFrom(value),
        .@"no-bars" => args.no_percent_bars = try booleanFrom(value),
        .@"skip-total" => args.skip_total = try booleanFrom(value),
        .@"screen-reader" => args.screen_reader = try booleanFrom(value),
        .@"ignore-hidden" => args.ignore_hidden = try booleanFrom(value),
        .@"limit-filesystem" => args.limit_filesystem = try booleanFrom(value),
        .@"output-format" => args.maybe_output_format = .parsePrefix(try textFrom(value)),
        .@"min-size" => args.maybe_min_size = try textFrom(value),
        .@"only-dir" => args.only_dir = try booleanFrom(value),
        .@"only-file" => args.only_file = try booleanFrom(value),
        .@"disable-progress" => args.no_progress = try booleanFrom(value),
        .depth => args.depth = Args.clampDepth(try integerFrom(value)),
        .@"bars-on-right" => args.bars_on_right = try booleanFrom(value),
        .threads => args.threads = math.lossyCast(u32, try integerFrom(value)),
        .@"output-json" => args.output_json = try booleanFrom(value),
        .@"print-errors" => args.print_errors = try booleanFrom(value),
        .@"files0-from" => args.maybe_files0_from = try textFrom(value),
        .@"number-of-lines" => args.maybe_number_of_lines = math.lossyCast(usize, try integerFrom(value)),
        .@"files-from" => args.maybe_files_from = try textFrom(value),
        .collapse => args.collapse = try listFrom(value),
        .@"ignore-directory" => args.ignore_directory = try listFrom(value),
        .@"invert-filter" => args.invert_filter = try listFrom(value),
    }
}

fn booleanFrom(value: Value) Error!bool {
    return switch (value) {
        .boolean => |boolean| boolean,
        else => error.InvalidConfig,
    };
}

fn integerFrom(value: Value) Error!u64 {
    return switch (value) {
        .integer => |integer| integer,
        else => error.InvalidConfig,
    };
}

fn textFrom(value: Value) Error![]const u8 {
    return switch (value) {
        .text => |text| text,
        else => error.InvalidConfig,
    };
}

fn listFrom(value: Value) Error!Args.StringList {
    return switch (value) {
        .list => |list| list,
        else => error.InvalidConfig,
    };
}

fn parseKey(config: *Config) Error![]const u8 {
    if (config.peek() == '"' or config.peek() == '\'') {
        return config.parseText();
    }

    return config.takeWord();
}

fn parseValue(config: *Config) Error!Value {
    const first = config.peek() orelse return error.InvalidConfig;

    if (first == '"' or first == '\'') {
        return .{ .text = try config.parseText() };
    }

    if (first == '[') {
        return .{ .list = try config.parseList() };
    }

    if (first == '+') {
        config.index += 1;
    }

    const word = try config.takeWord();

    if (mem.eql(u8, word, "true")) {
        return .{ .boolean = true };
    }

    if (mem.eql(u8, word, "false")) {
        return .{ .boolean = false };
    }

    return .{ .integer = std.fmt.parseInt(u64, word, 0) catch return error.InvalidConfig };
}

fn parseList(config: *Config) Error!Args.StringList {
    var list: Args.StringList = .empty;
    try config.expect('[');

    while (config.skipToNextKey()) {
        if (config.peek() == ']') {
            config.index += 1;
            return list;
        }

        try list.append(config.arena, try config.parseText());
        _ = config.skipToNextKey();

        if (config.peek() == ',') {
            config.index += 1;
        } else if (config.peek() != ']') {
            return error.InvalidConfig;
        }
    }

    return error.InvalidConfig;
}

fn parseText(config: *Config) Error![]const u8 {
    const quote = config.peek() orelse return error.InvalidConfig;

    if (quote != '"' and quote != '\'') {
        return error.InvalidConfig;
    }

    if (mem.startsWith(u8, config.text[config.index..], &.{ quote, quote, quote })) {
        return config.parseLongText(quote);
    }

    config.index += 1;
    var text: std.ArrayList(u8) = .empty;

    while (config.take()) |byte| {
        if (byte == quote) {
            return text.items;
        }

        if (byte == '\n') {
            return error.InvalidConfig;
        }

        if (byte == '\\' and quote == '"') {
            try config.parseEscape(&text);
        } else {
            try text.append(config.arena, byte);
        }
    }

    return error.InvalidConfig;
}

fn parseLongText(config: *Config, quote: u8) Error![]const u8 {
    const delimiter = [_]u8{ quote, quote, quote };
    config.index += delimiter.len;

    if (config.peek() == '\n') {
        config.index += 1;
    }

    var text: std.ArrayList(u8) = .empty;

    while (!mem.startsWith(u8, config.text[config.index..], &delimiter)) {
        const byte = config.take() orelse return error.InvalidConfig;

        if (byte == '\\' and quote == '"') {
            try config.parseEscape(&text);
        } else {
            try text.append(config.arena, byte);
        }
    }

    config.index += delimiter.len;
    return text.items;
}

fn skipSetting(config: *Config) Error!void {
    var nesting: usize = 0;

    while (config.peek()) |byte| {
        switch (byte) {
            '"', '\'' => _ = try config.parseText(),
            '#' => config.skipLine(),
            '[', '{' => {
                nesting += 1;
                config.index += 1;
            },
            ']', '}' => {
                nesting -|= 1;
                config.index += 1;
            },
            '\n' => {
                if (nesting == 0) {
                    return;
                }

                config.index += 1;
            },
            else => config.index += 1,
        }
    }
}

fn parseEscape(config: *Config, text: *std.ArrayList(u8)) Error!void {
    const escaped = config.take() orelse return error.InvalidConfig;

    switch (escaped) {
        'b' => try text.append(config.arena, 0x08),
        't' => try text.append(config.arena, '\t'),
        'n' => try text.append(config.arena, '\n'),
        'f' => try text.append(config.arena, 0x0C),
        'r' => try text.append(config.arena, '\r'),
        '"', '\\' => try text.append(config.arena, escaped),
        'u' => try config.parseCodepoint(text, 4),
        'U' => try config.parseCodepoint(text, 8),
        else => return error.InvalidConfig,
    }
}

fn parseCodepoint(config: *Config, text: *std.ArrayList(u8), digit_count: usize) Error!void {
    if (config.text.len - config.index < digit_count) {
        return error.InvalidConfig;
    }

    const digits = config.text[config.index..][0..digit_count];
    config.index += digit_count;
    const codepoint = std.fmt.parseInt(u21, digits, 16) catch return error.InvalidConfig;
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(codepoint, &buffer) catch return error.InvalidConfig;
    try text.appendSlice(config.arena, buffer[0..length]);
}

fn takeWord(config: *Config) Error![]const u8 {
    const start = config.index;

    while (config.peek()) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') {
            break;
        }

        config.index += 1;
    }

    if (config.index == start) {
        return error.InvalidConfig;
    }

    return config.text[start..config.index];
}

fn expect(config: *Config, expected: u8) Error!void {
    if (config.take() != expected) {
        return error.InvalidConfig;
    }
}

fn expectLineEnd(config: *Config) Error!void {
    config.skipSpaces();
    const byte = config.peek() orelse return;

    if (byte != '\n' and byte != '\r' and byte != '#') {
        return error.InvalidConfig;
    }
}

fn skipToNextKey(config: *Config) bool {
    while (config.peek()) |byte| {
        switch (byte) {
            ' ', '\t', '\r', '\n' => config.index += 1,
            '#' => config.skipLine(),
            else => return true,
        }
    }

    return false;
}

fn skipSpaces(config: *Config) void {
    while (config.peek() == ' ' or config.peek() == '\t') {
        config.index += 1;
    }
}

fn skipLine(config: *Config) void {
    config.index = mem.findScalarPos(u8, config.text, config.index, '\n') orelse config.text.len;
}

fn peek(config: *const Config) ?u8 {
    if (config.index == config.text.len) {
        return null;
    }

    return config.text[config.index];
}

fn take(config: *Config) ?u8 {
    const byte = config.peek() orelse return null;
    config.index += 1;
    return byte;
}

test "settings reach the arguments" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const args = try parse(arena_allocator.allocator(),
        \\# a comment
        \\reverse = true
        \\depth=3 # levels
        \\"output-format" = "si"
        \\unknown = 1979-05-27
        \\dotted.key = 1
        \\other = [
        \\  "]", { depth = 1 },
        \\]
        \\min-size = """1M"""
        \\ignore-directory = [
        \\  "a\tb", # tab
        \\  'c\d',
        \\]
        \\
        \\[section]
        \\depth = 9
    );

    try std.testing.expect(args.reverse and !args.dim);
    try std.testing.expectEqual(.kilobyte, Args.OutputFormat.parsePrefix("Kbytes"));
    try std.testing.expectEqual(.mebibyte, Args.OutputFormat.parsePrefix("mebibytes"));
    try std.testing.expectEqual(null, Args.OutputFormat.parsePrefix("x"));
    try std.testing.expectEqual(3, args.depth);
    try std.testing.expectEqualStrings("1M", args.maybe_min_size orelse "");
    try std.testing.expectEqual(.si, args.maybe_output_format);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a\tb", "c\\d" }), args.ignore_directory.items);
}

test "invalid settings are rejected" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    for ([_][]const u8{ "depth", "depth = ", "depth = \"3\"", "dim = 1", "collapse = [\"a\"", "min-size = \"a", "dim = true false" }) |text| {
        try std.testing.expectError(error.InvalidConfig, parse(arena_allocator.allocator(), text));
    }
}
