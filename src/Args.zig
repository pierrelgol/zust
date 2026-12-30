const std = @import("std");
const mem = std.mem;
const heap = std.heap;
const math = std.math;
const process = std.process;

const Entry = @import("Entry.zig");

const Args = @This();

depth: u32,
threads: u32,
maybe_config: ?[]const u8,
maybe_number_of_lines: ?usize,
full_paths: bool,
ignore_directory: StringList,
maybe_ignore_all_in_file: ?[]const u8,
dereference_links: bool,
limit_filesystem: bool,
apparent_size: bool,
reverse: bool,
no_colors: bool,
force_colors: bool,
dim: bool,
no_percent_bars: bool,
bars_on_right: bool,
maybe_min_size: ?[]const u8,
screen_reader: bool,
skip_total: bool,
filecount: bool,
ignore_hidden: bool,
invert_filter: StringList,
filter: StringList,
file_types: bool,
maybe_terminal_width: ?usize,
no_progress: bool,
print_errors: bool,
only_dir: bool,
only_file: bool,
maybe_output_format: ?OutputFormat,
has_stack_size: bool,
output_json: bool,
maybe_mtime: ?[]const u8,
maybe_atime: ?[]const u8,
maybe_ctime: ?[]const u8,
maybe_files0_from: ?[]const u8,
maybe_files_from: ?[]const u8,
collapse: StringList,
maybe_filetime: ?Entry.Measure,
maybe_information: ?Information,
paths: StringList,

pub const Information = enum { help, version };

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

    pub fn parse(text: []const u8) ?OutputFormat {
        return names.get(text);
    }

    pub fn parsePrefix(text: []const u8) ?OutputFormat {
        if (parse(text)) |format| {
            return format;
        }

        if (text.len == 0) {
            return null;
        }

        const is_binary = mem.findAny(u8, text, "iI") != null;

        return switch (std.ascii.toLower(text[0])) {
            'b' => .byte,
            'k' => pickUnit(is_binary, .kibibyte, .kilobyte),
            'm' => pickUnit(is_binary, .mebibyte, .megabyte),
            'g' => pickUnit(is_binary, .gibibyte, .gigabyte),
            't' => pickUnit(is_binary, .tebibyte, .terabyte),
            else => null,
        };
    }

    fn pickUnit(is_binary: bool, binary: OutputFormat, decimal: OutputFormat) OutputFormat {
        if (is_binary) {
            return binary;
        }

        return decimal;
    }

    pub fn unitSize(format: OutputFormat) u64 {
        return switch (format) {
            .si, .byte => 1,
            .kibibyte => 1 << 10,
            .mebibyte => 1 << 20,
            .gibibyte => 1 << 30,
            .tebibyte => 1 << 40,
            .kilobyte => 1_000,
            .megabyte => 1_000_000,
            .gigabyte => 1_000_000_000,
            .terabyte => 1_000_000_000_000,
        };
    }

    pub fn unitName(format: OutputFormat) []const u8 {
        return switch (format) {
            .si => "",
            .byte => "B",
            .kibibyte => "Ki",
            .mebibyte => "Mi",
            .gibibyte => "Gi",
            .tebibyte => "Ti",
            .kilobyte => "K",
            .megabyte => "M",
            .gigabyte => "G",
            .terabyte => "T",
        };
    }
};

const filetime_names: std.StaticStringMap(Entry.Measure) = .initComptime(.{
    .{ "a", .accessed },
    .{ "accessed", .accessed },
    .{ "c", .changed },
    .{ "changed", .changed },
    .{ "m", .modified },
    .{ "modified", .modified },
});

pub const usage =
    \\usage: zust [options] [path...]
    \\
    \\what is counted
    \\  -X, --ignore-directory PATH    leave out a file or directory, repeatable
    \\  -I, --ignore-all-in-file FILE  leave out paths matching the regexes in FILE
    \\  -e, --filter REGEX             count only matching paths, repeatable
    \\  -v, --invert-filter REGEX      leave out matching paths, repeatable
    \\  -i, --ignore-hidden            leave out names starting with a dot
    \\  -L, --dereference-links        follow symbolic links
    \\  -x, --limit-filesystem         stay on the filesystems of the given paths
    \\  -M, --mtime DAYS               modified DAYS ago, +DAYS for older, -DAYS for newer
    \\  -A, --atime DAYS               same with the access time
    \\  -y, --ctime DAYS               same with the change time
    \\      --files-from FILE          read paths from FILE, one per line, - for stdin
    \\      --files0-from FILE         same with NUL between paths
    \\
    \\how it is measured
    \\  -s, --apparent-size            file lengths instead of allocated blocks
    \\  -f, --filecount                number of files
    \\  -m, --filetime a|c|m           last access, change or modification
    \\
    \\what is shown
    \\  -d, --depth N                  at most N levels below each path
    \\  -n, --number-of-lines N        the N largest entries (default: terminal height)
    \\  -z, --min-size SIZE            only entries larger than SIZE (10M, 1GiB)
    \\  -D, --only-dir                 only directories
    \\  -F, --only-file                only files
    \\  -t, --file-types               totals per file extension
    \\      --collapse PATH            do not show what is inside PATH, repeatable
    \\      --skip-total               no line for the total
    \\
    \\how it is shown
    \\  -r, --reverse                  largest first
    \\  -p, --full-paths               whole paths instead of names
    \\  -o, --output-format FORMAT     si, b, k, m, g, t, kb, mb, gb or tb
    \\  -b, --no-percent-bars          no bars and percentages
    \\  -B, --bars-on-right            bars start from the right
    \\      --dim                      grey bars
    \\  -c, --no-colors                never use colors
    \\  -C, --force-colors             always use colors
    \\  -w, --terminal-width N         width of the output
    \\  -R, --screen-reader            depth numbers instead of the tree
    \\  -j, --output-json              print JSON
    \\
    \\other
    \\  -T, --threads N                number of threads (default: every core)
    \\  -P, --no-progress              no progress display
    \\      --print-errors             list the directories that could not be read
    \\      --config FILE              read settings from FILE
    \\  -h, --help                     print this help
    \\  -V, --version                  print the version
    \\
;

pub const empty: Args = .{
    .depth = math.maxInt(u32),
    .threads = 0,
    .maybe_config = null,
    .maybe_number_of_lines = null,
    .full_paths = false,
    .ignore_directory = .empty,
    .maybe_ignore_all_in_file = null,
    .dereference_links = false,
    .limit_filesystem = false,
    .apparent_size = false,
    .reverse = false,
    .no_colors = false,
    .force_colors = false,
    .dim = false,
    .no_percent_bars = false,
    .bars_on_right = false,
    .maybe_min_size = null,
    .screen_reader = false,
    .skip_total = false,
    .filecount = false,
    .ignore_hidden = false,
    .invert_filter = .empty,
    .filter = .empty,
    .file_types = false,
    .maybe_terminal_width = null,
    .no_progress = false,
    .print_errors = false,
    .only_dir = false,
    .only_file = false,
    .maybe_output_format = null,
    .has_stack_size = false,
    .output_json = false,
    .maybe_mtime = null,
    .maybe_atime = null,
    .maybe_ctime = null,
    .maybe_files0_from = null,
    .maybe_files_from = null,
    .collapse = .empty,
    .maybe_filetime = null,
    .maybe_information = null,
    .paths = .empty,
};

const Option = enum {
    depth,
    threads,
    config,
    @"number-of-lines",
    @"full-paths",
    @"ignore-directory",
    @"ignore-all-in-file",
    @"dereference-links",
    @"limit-filesystem",
    @"apparent-size",
    reverse,
    @"no-colors",
    @"force-colors",
    dim,
    @"no-percent-bars",
    @"bars-on-right",
    @"min-size",
    @"screen-reader",
    @"skip-total",
    filecount,
    @"ignore-hidden",
    @"invert-filter",
    filter,
    @"file-types",
    @"terminal-width",
    @"no-progress",
    @"print-errors",
    @"only-dir",
    @"only-file",
    @"output-format",
    @"stack-size",
    @"output-json",
    mtime,
    atime,
    ctime,
    @"files0-from",
    @"files-from",
    collapse,
    filetime,
    help,
    version,

    fn isRepeatable(option: Option) bool {
        return switch (option) {
            .@"ignore-directory", .@"invert-filter", .filter, .collapse => true,
            else => false,
        };
    }

    fn acceptsLeadingDash(option: Option) bool {
        return switch (option) {
            .mtime, .atime, .ctime => true,
            else => false,
        };
    }
};

const conflicts = [_]struct { Option, Option }{
    .{ .@"invert-filter", .filter },
    .{ .@"invert-filter", .@"file-types" },
    .{ .filter, .@"file-types" },
    .{ .@"file-types", .depth },
    .{ .@"file-types", .@"only-dir" },
    .{ .@"only-dir", .@"only-file" },
    .{ .@"files0-from", .@"files-from" },
};

pub fn init(arena: mem.Allocator, it: *process.Args.Iterator, defaults: Args, rejected: *[]const u8) !Args {
    var args = defaults;
    var given: std.EnumSet(Option) = .empty;

    _ = it.skip();

    while (it.next()) |argument| {
        rejected.* = argument;

        if (mem.eql(u8, argument, "--")) {
            while (it.next()) |path| {
                try args.paths.append(arena, path);
            }
        } else if (mem.cutPrefix(u8, argument, "--")) |long_argument| {
            const long_name, const maybe_value = splitLongArgument(long_argument);
            const option = std.meta.stringToEnum(Option, long_name) orelse return error.UnknownOption;
            try args.markGiven(&given, option);

            if (!args.enableFlag(option)) {
                try args.setValue(arena, option, maybe_value orelse try nextValue(it, option));
            } else if (maybe_value != null) {
                return error.UnexpectedValue;
            }

            if (args.maybe_information != null) {
                return args;
            }
        } else if (looksLikeOption(argument)) {
            for (argument[1..], 2..) |short_name, value_start| {
                const option = optionFromShortName(short_name) orelse return error.UnknownOption;
                try args.markGiven(&given, option);

                if (!args.enableFlag(option)) {
                    const maybe_value = attachedShortValue(argument[value_start..]);
                    try args.setValue(arena, option, maybe_value orelse try nextValue(it, option));
                    break;
                }

                if (args.maybe_information != null) {
                    return args;
                }
            }
        } else {
            try args.paths.append(arena, argument);
        }
    }

    for (conflicts) |conflict| {
        if (given.contains(conflict[0]) and given.contains(conflict[1])) {
            rejected.* = @tagName(conflict[0]);
            return error.ConflictingOptions;
        }
    }

    return args;
}

fn markGiven(args: *Args, given: *std.EnumSet(Option), option: Option) !void {
    if (given.contains(option)) {
        if (!option.isRepeatable()) {
            return error.RepeatedOption;
        }

        return;
    }

    given.insert(option);

    switch (option) {
        .@"ignore-directory" => args.ignore_directory = .empty,
        .@"invert-filter" => args.invert_filter = .empty,
        .collapse => args.collapse = .empty,
        else => {},
    }
}

pub fn minimumSize(args: *const Args) !?u64 {
    const text = args.maybe_min_size orelse return null;
    const digit_count = mem.findNone(u8, text, "0123456789") orelse return try std.fmt.parseInt(u64, text, 10);
    const count = try std.fmt.parseInt(u64, text[0..digit_count], 10);
    return try math.mul(u64, count, try unitSizeFromSuffix(text[digit_count..]));
}

pub fn measure(args: *const Args) Entry.Measure {
    if (args.filecount and args.maybe_filetime != null) {
        return .largest_count;
    }

    if (args.filecount) {
        return .count;
    }

    if (args.maybe_filetime) |filetime| {
        return filetime;
    }

    if (args.apparent_size) {
        return .length;
    }

    return .allocated;
}

fn unitSizeFromSuffix(suffix: []const u8) !u64 {
    for (suffix) |byte| {
        if (byte < 128 and byte != '_' and !std.ascii.isAlphanumeric(byte)) {
            return error.InvalidValue;
        }
    }

    const exponent: u64 = switch (std.ascii.toLower(suffix[0])) {
        'b' => return 1,
        'k' => 1,
        'm' => 2,
        'g' => 3,
        't' => 4,
        'p' => 5,
        else => return error.InvalidValue,
    };

    var base: u64 = 1000;

    if (suffix.len == 1 or mem.findAny(u8, suffix, "iI") != null) {
        base = 1024;
    }

    return math.powi(u64, base, exponent) catch unreachable;
}

fn enableFlag(args: *Args, option: Option) bool {
    switch (option) {
        .@"full-paths" => args.full_paths = true,
        .@"dereference-links" => args.dereference_links = true,
        .@"limit-filesystem" => args.limit_filesystem = true,
        .@"apparent-size" => args.apparent_size = true,
        .reverse => args.reverse = true,
        .@"no-colors" => args.no_colors = true,
        .@"force-colors" => args.force_colors = true,
        .dim => args.dim = true,
        .@"no-percent-bars" => args.no_percent_bars = true,
        .@"bars-on-right" => args.bars_on_right = true,
        .@"screen-reader" => args.screen_reader = true,
        .@"skip-total" => args.skip_total = true,
        .filecount => args.filecount = true,
        .@"ignore-hidden" => args.ignore_hidden = true,
        .@"file-types" => args.file_types = true,
        .@"no-progress" => args.no_progress = true,
        .@"print-errors" => args.print_errors = true,
        .@"only-dir" => args.only_dir = true,
        .@"only-file" => args.only_file = true,
        .@"output-json" => args.output_json = true,
        .help => args.maybe_information = .help,
        .version => args.maybe_information = .version,
        else => return false,
    }

    return true;
}

fn setValue(args: *Args, arena: mem.Allocator, option: Option, value: []const u8) !void {
    switch (option) {
        .depth => args.depth = clampDepth(try parseCount(value)),
        .threads => args.threads = math.lossyCast(u32, try parseCount(value)),
        .config => args.maybe_config = value,
        .@"number-of-lines" => args.maybe_number_of_lines = try parseCount(value),
        .@"ignore-directory" => try args.ignore_directory.append(arena, value),
        .@"ignore-all-in-file" => args.maybe_ignore_all_in_file = value,
        .@"min-size" => {
            var given = args.*;
            given.maybe_min_size = value;

            if (args.maybe_min_size == null or !std.meta.isError(given.minimumSize())) {
                args.maybe_min_size = value;
            }
        },
        .@"invert-filter" => try args.invert_filter.append(arena, value),
        .filter => try args.filter.append(arena, value),
        .@"terminal-width" => args.maybe_terminal_width = try parseCount(value),
        .@"output-format" => args.maybe_output_format = OutputFormat.parse(value) orelse return error.InvalidValue,
        .@"stack-size" => {
            _ = try parseCount(value);
            args.has_stack_size = true;
        },
        .mtime => args.maybe_mtime = value,
        .atime => args.maybe_atime = value,
        .ctime => args.maybe_ctime = value,
        .@"files0-from" => args.maybe_files0_from = value,
        .@"files-from" => args.maybe_files_from = value,
        .collapse => try args.collapse.append(arena, value),
        .filetime => args.maybe_filetime = filetime_names.get(value) orelse return error.InvalidValue,
        else => unreachable,
    }
}

pub fn clampDepth(depth: u64) u32 {
    return @intCast(@min(depth, empty.depth - 1));
}

fn parseCount(text: []const u8) !usize {
    if (mem.findAny(u8, text, "_-") != null) {
        return error.InvalidValue;
    }

    return std.fmt.parseInt(usize, text, 10) catch return error.InvalidValue;
}

fn nextValue(it: *process.Args.Iterator, option: Option) ![]const u8 {
    const value = it.next() orelse return error.MissingValue;

    if (looksLikeOption(value) and !option.acceptsLeadingDash()) {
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
        'n' => .@"number-of-lines",
        'p' => .@"full-paths",
        'X' => .@"ignore-directory",
        'I' => .@"ignore-all-in-file",
        'L' => .@"dereference-links",
        'x' => .@"limit-filesystem",
        's' => .@"apparent-size",
        'r' => .reverse,
        'c' => .@"no-colors",
        'C' => .@"force-colors",
        'b' => .@"no-percent-bars",
        'B' => .@"bars-on-right",
        'z' => .@"min-size",
        'R' => .@"screen-reader",
        'f' => .filecount,
        'i' => .@"ignore-hidden",
        'v' => .@"invert-filter",
        'e' => .filter,
        't' => .@"file-types",
        'w' => .@"terminal-width",
        'P' => .@"no-progress",
        'D' => .@"only-dir",
        'F' => .@"only-file",
        'o' => .@"output-format",
        'S' => .@"stack-size",
        'j' => .@"output-json",
        'M' => .mtime,
        'A' => .atime,
        'y' => .ctime,
        'm' => .filetime,
        'h' => .help,
        'V' => .version,
        else => null,
    };
}

fn initFromSlice(arena: mem.Allocator, arguments: []const [*:0]const u8) !Args {
    const process_args: process.Args = .{ .vector = arguments };
    var it = process_args.iterate();
    var rejected: []const u8 = "";
    return init(arena, &it, .empty, &rejected);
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
    try std.testing.expectEqual(10 << 20, try args.minimumSize());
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
    try std.testing.expectError(error.InvalidValue, initFromSlice(arena, &.{ "zust", "-n", "1_0" }));
    try std.testing.expectError(error.RepeatedOption, initFromSlice(arena, &.{ "zust", "-rr" }));
    try std.testing.expectError(error.ConflictingOptions, initFromSlice(arena, &.{ "zust", "-D", "--only-file" }));
}

test "minimum sizes accept every unit" {
    for ([_]struct { []const u8, u64 }{
        .{ "12", 12 },
        .{ "3b", 3 },
        .{ "2k", 2048 },
        .{ "2KB", 2000 },
        .{ "2kib", 2048 },
        .{ "1p", 1 << 50 },
    }) |case| {
        var args: Args = .empty;
        args.maybe_min_size = case[0];
        try std.testing.expectEqual(case[1], try args.minimumSize());
    }

    for ([_][]const u8{ "", "k", "5si", "5 k", "99999999p" }) |text| {
        var args: Args = .empty;
        args.maybe_min_size = text;
        try std.testing.expect(std.meta.isError(args.minimumSize()));
    }
}
