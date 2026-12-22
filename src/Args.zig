const std = @import("std");
const mem = std.mem;
const heap = std.heap;
const Io = std.Io;
const math = std.math;
const json = std.json;
const ascii = std.ascii;
const process = std.process;
const Args = @This();

depth: u32,
threads: u32,
ignore_directory: StringList,
dereference_links: bool,
limit_filesystem: bool,
apparent_size: bool,
maybe_min_size: ?[]const u8,
maybe_output_format: ?OutputFormat,
paths: StringList,

pub const StringList = std.ArrayList([]const u8);

pub const OutputFormat = enum {
    si,
    byte,
    kibibyte,
    mebibyte,
    gibibyte,
    tebibyte,
    kilobyte,
    megabyte,
    gigabyte,
    terabyte,

    const names: std.StaticStringMapWithEql(OutputFormat, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
        .{ "si", .si },
        .{ "b", .byte },
        .{ "k", .kibibyte },
        .{ "kib", .kibibyte },
        .{ "m", .mebibyte },
        .{ "mib", .mebibyte },
        .{ "g", .gibibyte },
        .{ "gib", .gibibyte },
        .{ "t", .tebibyte },
        .{ "tib", .tebibyte },
        .{ "kb", .kilobyte },
        .{ "mb", .megabyte },
        .{ "gb", .gigabyte },
        .{ "tb", .terabyte },
    });
};

pub const empty: Args = .{
    .depth = math.maxInt(u32),
    .threads = 0,
    .ignore_directory = .empty,
    .dereference_links = false,
    .limit_filesystem = false,
    .apparent_size = false,
    .maybe_min_size = null,
    .maybe_output_format = null,
    .paths = .empty,
};

const Option = enum {
    depth,
    threads,
    @"ignore-directory",
    @"dereference-links",
    @"limit-filesystem",
    @"apparent-size",
    @"min-size",
    @"output-format",
};

pub fn init(arena: mem.Allocator, it: *process.Args.Iterator) !Args {
    var args: Args = .empty;

    _ = it.skip();

    while (it.next()) |argument| {
        if (mem.eql(u8, argument, "--")) {
            while (it.next()) |path| {
                try args.paths.append(arena, path);
            }
        } else if (mem.cutPrefix(u8, argument, "--")) |long_argument| {
            const long_name, const maybe_value = splitLongArgument(long_argument);
            const option = std.meta.stringToEnum(Option, long_name) orelse return error.UnknownOption;

            if (!args.enableFlag(option)) {
                try args.setValue(arena, option, maybe_value orelse try nextValue(it));
            } else if (maybe_value != null) {
                return error.UnexpectedValue;
            }
        } else if (looksLikeOption(argument)) {
            for (argument[1..], 2..) |short_name, value_start| {
                const option = optionFromShortName(short_name) orelse return error.UnknownOption;

                if (!args.enableFlag(option)) {
                    const maybe_value = attachedShortValue(argument[value_start..]);
                    try args.setValue(arena, option, maybe_value orelse try nextValue(it));
                    break;
                }
            }
        } else {
            try args.paths.append(arena, argument);
        }
    }

    if (args.threads == 0) {
        args.threads = @intCast(std.Thread.getCpuCount() catch 1);
    }

    return args;
}

fn enableFlag(args: *Args, option: Option) bool {
    switch (option) {
        .@"dereference-links" => args.dereference_links = true,
        .@"limit-filesystem" => args.limit_filesystem = true,
        .@"apparent-size" => args.apparent_size = true,
        else => return false,
    }

    return true;
}

fn setValue(args: *Args, arena: mem.Allocator, option: Option, value: []const u8) !void {
    switch (option) {
        .depth => args.depth = try std.fmt.parseInt(u32, value, 10),
        .threads => args.threads = try std.fmt.parseInt(u32, value, 10),
        .@"ignore-directory" => try args.ignore_directory.append(arena, value),
        .@"min-size" => args.maybe_min_size = value,
        .@"output-format" => args.maybe_output_format = OutputFormat.names.get(value) orelse return error.InvalidValue,
        .@"dereference-links", .@"limit-filesystem", .@"apparent-size" => unreachable,
    }
}

fn nextValue(it: *process.Args.Iterator) ![]const u8 {
    const value = it.next() orelse return error.MissingValue;

    if (looksLikeOption(value)) {
        return error.MissingValue;
    }

    return value;
}

fn looksLikeOption(argument: []const u8) bool {
    return argument.len > 1 and argument[0] == '-';
}

fn splitLongArgument(long_argument: []const u8) struct { []const u8, ?[]const u8 } {
    const long_name, const value = mem.cutScalar(u8, long_argument, '=') orelse return .{ long_argument, null };
    return .{ long_name, value };
}

fn attachedShortValue(remainder: []const u8) ?[]const u8 {
    if (remainder.len == 0) {
        return null;
    }

    return mem.cutPrefix(u8, remainder, "=") orelse remainder;
}

fn optionFromShortName(short_name: u8) ?Option {
    return switch (short_name) {
        'd' => .depth,
        'T' => .threads,
        'X' => .@"ignore-directory",
        'L' => .@"dereference-links",
        'x' => .@"limit-filesystem",
        's' => .@"apparent-size",
        'z' => .@"min-size",
        'o' => .@"output-format",
        else => null,
    };
}

fn initFromSlice(arena: mem.Allocator, arguments: []const [*:0]const u8) !Args {
    const process_args: process.Args = .{ .vector = arguments };
    var it = process_args.iterate();
    return init(arena, &it);
}

test "values reach their fields" {
    var arena_allocator: heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const args = try initFromSlice(arena_allocator.allocator(), &.{
        "zust", "-Lxd3", "--threads=2", "-X", "a", "-Xb", "--min-size", "10M", "-o=KiB", "src", "--", "-s",
    });

    try std.testing.expect(args.dereference_links and args.limit_filesystem and !args.apparent_size);
    try std.testing.expectEqual(3, args.depth);
    try std.testing.expectEqual(2, args.threads);
    try std.testing.expectEqual(.kibibyte, args.maybe_output_format);
    try std.testing.expectEqualStrings("10M", args.maybe_min_size.?);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "b" }), args.ignore_directory.items);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "src", "-s" }), args.paths.items);
}

test "invalid command lines are rejected" {
    var arena_allocator: heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();

    try std.testing.expectError(error.UnknownOption, initFromSlice(arena, &.{ "zust", "--paths", "a" }));
    try std.testing.expectError(error.MissingValue, initFromSlice(arena, &.{ "zust", "-d", "-x" }));
    try std.testing.expectError(error.UnexpectedValue, initFromSlice(arena, &.{ "zust", "--apparent-size=true" }));
    try std.testing.expectError(error.InvalidValue, initFromSlice(arena, &.{ "zust", "-o", "zz" }));
}
