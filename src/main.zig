const std = @import("std");
const mem = std.mem;
const process = std.process;
const Io = std.Io;

const Args = @import("Args.zig");
const Colors = @import("Colors.zig");
const Config = @import("Config.zig");
const Entry = @import("Entry.zig");
const Line = @import("Line.zig");
const Report = @import("Report.zig");
const Root = @import("Root.zig");
const ScanOptions = @import("ScanOptions.zig");
const Scanner = @import("Scanner.zig");
const input = @import("input.zig");
const paths = @import("paths.zig");
const build_options = @import("build_options");

const log = std.log.scoped(.zust);

const minimum_terminal_rows = 30;
const default_terminal_columns = 80;
const maximum_terminal_columns = 1 << 20;
const rows_kept_free = 10;
const wanted_open_files = 10240;
const wanted_stack_size = 120 * 1024 * 1024;
const usage_exit_code = 2;
const stack_size_reason = "the walker no longer recurses, so a custom stack is unnecessary.";

pub fn main(init: process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try readArguments(arena, init);

    if (args.maybe_information) |information| {
        const text = switch (information) {
            .help => Args.usage,
            .version => "zust " ++ build_options.version ++ "\n",
        };

        return Io.File.stdout().writeStreamingAll(io, text) catch |err| {
            if (err == error.BrokenPipe) {
                return;
            }

            return err;
        };
    }

    if (args.has_stack_size) {
        std.debug.print("warning: --stack-size/-S is deprecated and ignored; {s}\n", .{stack_size_reason});
    }

    raiseLimit(.NOFILE, wanted_open_files);
    raiseLimit(.STACK, wanted_stack_size);
    _ = std.c.setlocale(.CTYPE, "en_US.UTF-8") orelse std.c.setlocale(.CTYPE, "C.UTF-8");

    const maybe_terminal = findTerminalSize();
    var missing: Args.StringList = .empty;
    const given_paths = try findPaths(arena, io, args);
    const roots = try Root.find(arena, given_paths, args.measure(), &missing);
    const options: ScanOptions = try .init(arena, io, args, given_paths, roots, maximumLines(args, maybe_terminal));
    const progress = std.Progress.start(io, .{
        .root_name = "Scanning directories",
        .estimated_total_items = roots.len,
        .disable_printing = args.no_progress,
    });

    const entries = try arena.alloc(Entry, roots.len);

    for (roots, entries) |root, *entry| {
        entry.* = root.entry;
    }

    const result = try Scanner.scan(arena, io, progress, entries, threadCount(args), options);
    progress.end();

    try missing.appendSlice(arena, result.problems.missing.items);
    printProblems(arena, io, missing.items, result.problems, args.print_errors) catch |err| log.debug("problems not printed: {t}", .{err});

    if (result.root.children.len == 0 and missing.items.len > 0) {
        process.exit(1);
    }

    var buffer: [16 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);

    writeReport(arena, &stdout.interface, result.root, args.output_json, .{
        .measure = options.measure,
        .maybe_output_format = args.maybe_output_format,
        .terminal_width = @min(args.maybe_terminal_width orelse terminalColumns(maybe_terminal), maximum_terminal_columns),
        .maybe_colors = try findColors(arena, args, init.environ_map, maybe_terminal),
        .full_paths = args.full_paths,
        .largest_first = args.reverse,
        .skip_total = args.skip_total,
        .screen_reader = args.screen_reader,
        .hide_bars = args.no_percent_bars,
        .bars_on_right = args.bars_on_right,
        .dim_bars = args.dim,
    }) catch |err| {
        const write_error = stdout.err orelse return err;

        if (write_error == error.BrokenPipe) {
            return;
        }

        return err;
    };
}

fn writeReport(arena: mem.Allocator, writer: *Io.Writer, root: Line, output_json: bool, options: Report.Options) !void {
    if (output_json) {
        try Report.writeJson(arena, writer, root, options);
    } else {
        try Report.draw(arena, writer, root, options);
    }

    try writer.flush();
}

fn readArguments(arena: mem.Allocator, init: process.Init) !Args {
    const given = try parseArguments(arena, init.minimal.args, .empty);

    if (given.maybe_information != null) {
        return given;
    }

    const config = try Config.read(arena, init.io, init.environ_map, given.maybe_config);
    return parseArguments(arena, init.minimal.args, config);
}

fn parseArguments(arena: mem.Allocator, process_args: process.Args, defaults: Args) !Args {
    var argument_iterator = try process_args.iterateAllocator(arena);
    var rejected: []const u8 = "";

    return Args.init(arena, &argument_iterator, defaults, &rejected) catch |err| {
        const problem = switch (err) {
            error.UnknownOption => "is not an option",
            error.MissingValue => "needs a value",
            error.UnexpectedValue => "does not take a value",
            error.InvalidValue => "has an invalid value",
            error.RepeatedOption => "is given more than once",
            error.ConflictingOptions => "cannot be used with the other options",
            else => |other| return other,
        };

        std.debug.print("zust: {s} {s}, see zust --help\n", .{ rejected, problem });
        process.exit(usage_exit_code);
    };
}

fn findPaths(arena: mem.Allocator, io: Io, args: Args) ![]const []const u8 {
    var given = args.paths.items;

    if (args.maybe_files0_from orelse args.maybe_files_from) |source| {
        var separator: u8 = '\n';

        if (args.maybe_files0_from != null) {
            separator = 0;
        }

        given = input.readPaths(arena, io, source, separator) catch |err| {
            if (mem.eql(u8, source, "-")) {
                std.debug.print("No files provided, defaulting to current directory\n", .{});
            } else {
                std.debug.print("Failed to read file: {s}\n", .{input.describe(err)});
            }

            return &.{"."};
        };
    } else if (given.len == 0) {
        return &.{"."};
    }

    var normalized: Args.StringList = .empty;

    for (given) |path| {
        if (path.len > 0) {
            try normalized.append(arena, try paths.normalize(arena, path));
        }
    }

    return normalized.items;
}

fn threadCount(args: Args) usize {
    if (args.threads > 0) {
        return args.threads;
    }

    return std.Thread.getCpuCount() catch 1;
}

fn printProblems(arena: mem.Allocator, io: Io, missing: [][]const u8, problems: Scanner.Problems, print_errors: bool) !void {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    const writer = &stderr.interface;

    if (missing.len > 0) {
        try writer.print("No such file or directory: {s}\n", .{try joinSorted(arena, missing)});
    }

    if (problems.denied.items.len > 0) {
        if (print_errors) {
            try writer.print("Did not have permissions for directories: {s}\n", .{try joinSorted(arena, problems.denied.items)});
        } else {
            try writer.writeAll("Did not have permissions for all directories (add --print-errors to see errors)\n");
        }
    }

    if (problems.other.items.len > 0) {
        try writer.print("Unknown Error: {s}\n", .{try joinSorted(arena, problems.other.items)});
    }

    try writer.flush();
}

fn joinSorted(arena: mem.Allocator, texts: [][]const u8) ![]const u8 {
    mem.sortUnstable([]const u8, texts, {}, isTextBefore);
    var unique: Args.StringList = .empty;

    for (texts, 0..) |text, index| {
        if (index == 0 or !mem.eql(u8, texts[index - 1], text)) {
            try unique.append(arena, text);
        }
    }

    return mem.join(arena, ", ", unique.items);
}

fn isTextBefore(_: void, left: []const u8, right: []const u8) bool {
    return mem.lessThan(u8, left, right);
}

fn findColors(arena: mem.Allocator, args: Args, environment: *const process.Environ.Map, maybe_terminal: ?std.posix.winsize) !?Colors {
    const allows_colors = !args.no_colors and environment.get("NO_COLOR") == null and maybe_terminal != null;

    if (!args.force_colors and !allows_colors) {
        return null;
    }

    return try .init(arena, environment.get("LS_COLORS"));
}

fn raiseLimit(resource: std.posix.rlimit_resource, wanted: u64) void {
    var limit = std.posix.getrlimit(resource) catch return;
    limit.cur = @max(limit.cur, @min(limit.max, wanted));
    std.posix.setrlimit(resource, limit) catch |err| log.debug("{t} limit unchanged: {t}", .{ resource, err });
}

fn findTerminalSize() ?std.posix.winsize {
    for ([_]std.c.fd_t{ std.c.STDOUT_FILENO, std.c.STDERR_FILENO, std.c.STDIN_FILENO }) |descriptor| {
        var size: std.posix.winsize = undefined;

        if (std.c.ioctl(descriptor, std.c.T.IOCGWINSZ, &size) == 0 and size.col > 0 and size.row > 0) {
            return size;
        }
    }

    return null;
}

fn terminalColumns(maybe_terminal: ?std.posix.winsize) usize {
    const terminal = maybe_terminal orelse return default_terminal_columns;
    return terminal.col;
}

fn maximumLines(args: Args, maybe_terminal: ?std.posix.winsize) usize {
    if (args.maybe_number_of_lines) |number_of_lines| {
        return number_of_lines;
    }

    if (args.depth != Args.empty.depth or args.output_json) {
        return std.math.maxInt(usize);
    }

    const terminal = maybe_terminal orelse return minimum_terminal_rows - rows_kept_free;
    return @max(terminal.row, minimum_terminal_rows) - rows_kept_free;
}

test {
    _ = Args;
    _ = Colors;
    _ = Config;
    _ = Report;
    _ = Root;
    _ = ScanOptions;
    _ = Scanner;
    _ = input;
    _ = paths;
}
