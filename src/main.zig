const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const process = std.process;
const Io = std.Io;

const Args = @import("Args.zig");
const Colors = @import("Colors.zig");
const Config = @import("Config.zig");
const Entry = @import("Entry.zig");
const Filter = @import("Filter.zig");
const Line = @import("Line.zig");
const Mounts = @import("Mounts.zig");
const Regex = @import("Regex.zig");
const Report = @import("Report.zig");
const Root = @import("Root.zig");
const Scanner = @import("Scanner.zig");
const clock = @import("clock.zig");
const paths = @import("paths.zig");
const build_options = @import("build_options");

const log = std.log.scoped(.zust);

const data_volume = "/System/Volumes/Data";
const minimum_terminal_rows = 30;
const default_terminal_columns = 80;
const maximum_terminal_columns = 1 << 20;
const rows_kept_free = 10;
const wanted_open_files = 10240;
const wanted_stack_size = 120 * 1024 * 1024;

const maximum_text_size = 1 << 30;
const usage_exit_code = 2;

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
        log.warn("--stack-size is ignored", .{});
    }

    raiseLimit(.NOFILE, wanted_open_files);
    raiseLimit(.STACK, wanted_stack_size);
    _ = std.c.setlocale(.CTYPE, "en_US.UTF-8") orelse std.c.setlocale(.CTYPE, "C.UTF-8");

    const maybe_terminal = findTerminalSize();
    var missing: Args.StringList = .empty;
    const roots = try findRoots(arena, try findPaths(arena, io, args), measureFrom(args), &missing);
    const options = try scanOptions(arena, io, args, roots, maximumLines(args, maybe_terminal));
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

    var colors: Colors = undefined;
    var maybe_colors: ?*const Colors = null;

    if (wantsColors(args, init.environ_map, maybe_terminal)) {
        colors = try .init(arena, init.environ_map.get("LS_COLORS"));
        maybe_colors = &colors;
    }

    var buffer: [16 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);

    writeReport(arena, &stdout.interface, result.root, args.output_json, .{
        .measure = options.measure,
        .maybe_output_format = args.maybe_output_format,
        .terminal_width = @min(args.maybe_terminal_width orelse terminalColumns(maybe_terminal), maximum_terminal_columns),
        .maybe_colors = maybe_colors,
        .full_paths = args.full_paths,
        .largest_first = args.reverse,
        .skip_total = args.skip_total,
        .screen_reader = args.screen_reader,
        .hide_bars = args.no_percent_bars,
        .bars_on_right = args.bars_on_right,
        .dim_bars = args.dim,
    }) catch |err| {
        if (stdout.err != null and stdout.err.? == error.BrokenPipe) {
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

    const config = try readConfig(arena, init.io, init.environ_map, given.maybe_config);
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

fn readConfig(arena: mem.Allocator, io: Io, environment: *const process.Environ.Map, maybe_path: ?[]const u8) !Args {
    if (maybe_path) |path| {
        const text = readText(arena, io, path) catch |err| {
            log.warn("cannot read config file {s}: {t}", .{ path, err });
            return .empty;
        };

        return Config.parse(arena, text) catch |err| {
            log.warn("ignoring config file {s}: {t}", .{ path, err });
            return .empty;
        };
    }

    const home = environment.get("HOME") orelse return .empty;
    var config_home: []const u8 = try std.fs.path.join(arena, &.{ home, ".config" });

    if (environment.get("XDG_CONFIG_HOME")) |path| {
        if (std.fs.path.isAbsolute(path)) {
            config_home = path;
        }
    }

    const locations = [_][]const u8{
        try std.fs.path.join(arena, &.{ home, ".dust.toml" }),
        try std.fs.path.join(arena, &.{ config_home, "dust", "config.toml" }),
    };

    for (locations) |path| {
        const text = readText(arena, io, path) catch continue;
        return Config.parse(arena, text) catch continue;
    }

    return .empty;
}

fn readText(arena: mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    if (mem.eql(u8, path, "-")) {
        return readAll(arena, io, .stdin());
    }

    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    return readAll(arena, io, file);
}

fn readAll(arena: mem.Allocator, io: Io, file: Io.File) ![]const u8 {
    var buffer: [16 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(maximum_text_size));
}

fn findPaths(arena: mem.Allocator, io: Io, args: Args) ![]const []const u8 {
    var given = args.paths.items;

    if (args.maybe_files0_from orelse args.maybe_files_from) |source| {
        var separator: u8 = '\n';

        if (args.maybe_files0_from != null) {
            separator = 0;
        }

        given = readPaths(arena, io, source, separator) catch |err| {
            log.warn("cannot read paths from {s}: {t}, using the current directory", .{ source, err });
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

fn readPaths(arena: mem.Allocator, io: Io, source: []const u8, separator: u8) ![][]const u8 {
    const text = try readText(arena, io, source);

    if (!std.unicode.utf8ValidateSlice(text)) {
        return error.InvalidUtf8;
    }

    var given: Args.StringList = .empty;
    var lines = mem.splitScalar(u8, text, separator);

    while (lines.next()) |line| {
        if (separator == '\n') {
            try given.append(arena, mem.cutSuffix(u8, line, "\r") orelse line);
        } else {
            try given.append(arena, line);
        }
    }

    const has_paths = given.items.len > 0 and (separator != 0 or mem.findNone(u8, text, "\x00") != null);

    if ((text.len == 0 or !has_paths) and mem.eql(u8, source, "-")) {
        return error.EndOfStream;
    }

    return given.items;
}

fn scanOptions(arena: mem.Allocator, io: Io, args: Args, roots: []const Root, maximum_lines: usize) !Scanner.Options {
    var maybe_allowed_devices: ?Scanner.DeviceSet = null;

    if (args.limit_filesystem) {
        var devices: Scanner.DeviceSet = .empty;

        for (roots) |root| {
            try devices.put(arena, root.entry.device, {});
        }

        maybe_allowed_devices = devices;
    }

    const maybe_minimum_size = args.minimumSize() catch |err| ignored: {
        log.warn("ignoring --min-size: {t}", .{err});
        break :ignored null;
    };
    const ignored = try findIgnored(arena, args, roots);

    return .{
        .measure = measureFrom(args),
        .counts_every_link = args.apparent_size,
        .dereference_links = args.dereference_links,
        .skips_hidden = args.ignore_hidden,
        .selection = selectionFrom(args),
        .groups_types = args.file_types,
        .labels_roots = !args.full_paths,
        .maximum_depth = args.depth,
        .maximum_nodes = maximum_lines,
        .maybe_minimum_size = maybe_minimum_size,
        .lists_denied = args.print_errors,
        .maybe_allowed_devices = maybe_allowed_devices,
        .filter = try findFilter(arena, io, args),
        .ignored_names = ignored.names,
        .ignored_paths = ignored.paths,
        .ignored_roots = ignored.roots,
        .collapsed_names = try findCollapsed(arena, args, roots),
        .firmlink_targets = try findFirmlinkTargets(arena, io, roots),
        .mounts = try Mounts.read(arena, io, roots),
    };
}

fn measureFrom(args: Args) Entry.Measure {
    if (args.filecount) {
        return .count;
    }

    if (args.maybe_filetime) |filetime| {
        return switch (filetime) {
            .accessed => .accessed,
            .changed => .changed,
            .modified => .modified,
        };
    }

    if (args.apparent_size) {
        return .length;
    }

    return .allocated;
}

fn selectionFrom(args: Args) Scanner.Selection {
    if (args.only_dir) {
        return .directories;
    }

    if (args.only_file) {
        return .files;
    }

    return .everything;
}

fn threadCount(args: Args) usize {
    if (args.threads > 0) {
        return args.threads;
    }

    return std.Thread.getCpuCount() catch 1;
}

fn findFilter(arena: mem.Allocator, io: Io, args: Args) !Filter {
    var excluded = args.invert_filter;

    if (args.maybe_ignore_all_in_file) |path| {
        const text = readText(arena, io, path) catch |err| process.fatal("cannot read {s}: {t}", .{ path, err });
        var lines = mem.splitScalar(u8, mem.cutSuffix(u8, text, "\n") orelse text, '\n');

        while (lines.next()) |line| {
            if (text.len > 0) {
                try excluded.append(arena, mem.cutSuffix(u8, line, "\r") orelse line);
            }
        }
    }

    const midnight = clock.midnight();

    return .{
        .included = try compilePatterns(arena, args.filter.items),
        .excluded = try compilePatterns(arena, excluded.items),
        .maybe_accessed = parseDays(args.maybe_atime, midnight),
        .maybe_changed = parseDays(args.maybe_ctime, midnight),
        .maybe_modified = parseDays(args.maybe_mtime, midnight),
    };
}

fn compilePatterns(arena: mem.Allocator, patterns: []const []const u8) ![]const Regex {
    const compiled = try arena.alloc(Regex, patterns.len);

    for (patterns, compiled) |pattern, *regex| {
        regex.* = Regex.compile(arena, pattern) catch |err| process.fatal("bad regex {s}: {t}", .{ pattern, err });
    }

    return compiled;
}

fn parseDays(maybe_text: ?[]const u8, midnight: i64) ?Filter.TimeRange {
    const text = maybe_text orelse return null;
    return Filter.TimeRange.parse(text, midnight) catch process.fatal("invalid number of days: {s}", .{text});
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

fn wantsColors(args: Args, environment: *const process.Environ.Map, maybe_terminal: ?std.posix.winsize) bool {
    if (args.force_colors) {
        return true;
    }

    return !args.no_colors and environment.get("NO_COLOR") == null and maybe_terminal != null;
}

fn raiseLimit(resource: std.posix.rlimit_resource, wanted: u64) void {
    var limit = std.posix.getrlimit(resource) catch return;
    limit.cur = @max(limit.cur, @min(limit.max, wanted));
    std.posix.setrlimit(resource, limit) catch |err| log.debug("{t} limit unchanged: {t}", .{ resource, err });
}

fn findRoots(arena: mem.Allocator, given: []const []const u8, measure: Entry.Measure, missing: *Args.StringList) ![]const Root {
    var roots: std.ArrayList(Root) = .empty;

    for (given) |path| {
        if (mem.findScalar(u8, path, 0) != null) {
            try missing.append(arena, path);
            continue;
        }

        const path_z = try arena.dupeSentinel(u8, path, 0);
        const entry = Entry.read(std.c.AT.FDCWD, path_z, true, measure) catch
            Entry.read(std.c.AT.FDCWD, path_z, false, measure) catch {
            try missing.append(arena, path);
            continue;
        };

        if (entry.kind != .directory and entry.kind != .file) {
            try missing.append(arena, path);
        }

        try roots.append(arena, .{
            .entry = entry,
            .real_path = try findRealPath(arena, path),
        });
    }

    return Root.keepOutermost(roots.items);
}

fn findRealPath(arena: mem.Allocator, path: []const u8) ![]const u8 {
    var buffer: [std.c.PATH_MAX]u8 = undefined;

    if (std.c.realpath(try arena.dupeSentinel(u8, path, 0), &buffer)) |real_path| {
        return arena.dupe(u8, mem.sliceTo(real_path, 0));
    }

    const parent = std.fs.path.dirname(path) orelse ".";
    const real_parent = std.c.realpath(try arena.dupeSentinel(u8, parent, 0), &buffer) orelse return path;
    return std.fs.path.join(arena, &.{ mem.sliceTo(real_parent, 0), std.fs.path.basename(path) });
}

const Ignored = struct {
    names: Scanner.Names,
    paths: std.StringHashMapUnmanaged(void),
    roots: Scanner.Identity.Set,

    const empty: Ignored = .{ .names = .empty, .paths = .empty, .roots = .empty };
};

fn addName(arena: mem.Allocator, names: *Scanner.Names, path: []const u8) !void {
    const parent = try findIdentity(arena, std.fs.path.dirname(path) orelse return) orelse return;
    const parent_names = try names.getOrPutValue(arena, parent, .empty);
    try parent_names.value_ptr.put(arena, std.fs.path.basename(path), {});
}

fn addPath(arena: mem.Allocator, ignored_paths: *std.StringHashMapUnmanaged(void), path: []const u8) !void {
    if (try findIdentity(arena, path) != null) {
        try ignored_paths.put(arena, path, {});
    }
}

fn findIgnored(arena: mem.Allocator, args: Args, roots: []const Root) !Ignored {
    var ignored: Ignored = .empty;

    for (args.ignore_directory.items) |ignored_path| {
        if (std.fs.path.isAbsolute(ignored_path)) {
            const path = try resolveAbsolutePath(arena, ignored_path);
            try addName(arena, &ignored.names, path);
            try addPath(arena, &ignored.paths, path);
            continue;
        }

        for (roots) |root| {
            try addName(arena, &ignored.names, try std.fs.path.resolvePosix(arena, &.{ root.real_path, ignored_path }));

            if (std.fs.path.isAbsolute(root.entry.name)) {
                try addPath(arena, &ignored.paths, try std.fs.path.resolvePosix(arena, &.{ root.entry.name, ignored_path }));
            }
        }
    }

    for (roots) |root| {
        if (paths.isInsideAny(ignored.paths, root.real_path)) {
            try ignored.roots.put(arena, .{ .device = root.entry.device, .inode = root.entry.inode }, {});
        }
    }

    return ignored;
}

fn findCollapsed(arena: mem.Allocator, args: Args, roots: []const Root) !Scanner.Names {
    var names: Scanner.Names = .empty;

    for (args.collapse.items) |collapsed_path| {
        for (roots) |root| {
            try addName(arena, &names, try std.fs.path.resolvePosix(arena, &.{ root.real_path, collapsed_path }));
        }
    }

    return names;
}

fn resolveAbsolutePath(arena: mem.Allocator, ignored_path: []const u8) ![]const u8 {
    const path = try std.fs.path.resolvePosix(arena, &.{ignored_path});
    var real_path_buffer: [std.c.PATH_MAX]u8 = undefined;
    const real_path = std.c.realpath(try arena.dupeSentinel(u8, path, 0), &real_path_buffer) orelse return path;
    return arena.dupe(u8, mem.sliceTo(real_path, 0));
}

fn findFirmlinkTargets(arena: mem.Allocator, io: Io, roots: []const Root) !Scanner.Identity.Set {
    var targets: Scanner.Identity.Set = .empty;

    if (builtin.os.tag != .macos or !Root.isScanned(roots, data_volume)) {
        return targets;
    }

    const firmlinks = Io.Dir.cwd().readFileAlloc(io, "/usr/share/firmlinks", arena, .limited(64 * 1024)) catch |err| {
        log.warn("cannot read /usr/share/firmlinks ({t}), {s} may be counted twice", .{ err, data_volume });
        return targets;
    };
    var lines = mem.tokenizeScalar(u8, firmlinks, '\n');

    while (lines.next()) |line| {
        const source, const target = mem.cutScalar(u8, line, '\t') orelse continue;

        if (Root.isScanned(roots, source)) {
            const path = try std.fs.path.join(arena, &.{ data_volume, target });
            try targets.put(arena, try findIdentity(arena, path) orelse continue, {});
        }
    }

    return targets;
}

fn findIdentity(arena: mem.Allocator, path: []const u8) !?Scanner.Identity {
    const path_z = try arena.dupeSentinel(u8, path, 0);
    const entry = Entry.read(std.c.AT.FDCWD, path_z, false, .allocated) catch return null;
    return .{ .device = entry.device, .inode = entry.inode };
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
    _ = Filter;
    _ = Line;
    _ = Regex;
    _ = clock;
    _ = Mounts;
    _ = Report;
    _ = Root;
    _ = paths;
    _ = Scanner;
}
