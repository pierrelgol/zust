const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const process = std.process;
const Io = std.Io;

const Args = @import("Args.zig");
const Entry = @import("Entry.zig");
const Filter = @import("Filter.zig");
const Mounts = @import("Mounts.zig");
const Regex = @import("Regex.zig");
const Root = @import("Root.zig");
const Scanner = @import("Scanner.zig");
const clock = @import("clock.zig");
const input = @import("input.zig");
const paths = @import("paths.zig");

const ScanOptions = @This();

const log = std.log.scoped(.zust);

measure: Entry.Measure,
counts_every_link: bool,
dereference_links: bool,
skips_hidden: bool,
selection: Selection,
groups_types: bool,
labels_roots: bool,
maximum_depth: u32,
maximum_nodes: usize,
maybe_minimum_size: ?u64,
lists_denied: bool,
maybe_allowed_devices: ?Scanner.DeviceSet,
filter: Filter,
ignored_names: Scanner.Names,
ignored_paths: std.StringHashMapUnmanaged(void),
ignored_roots: Scanner.Identity.Set,
collapsed_names: Scanner.Names,
firmlink_targets: Scanner.Identity.Set,
mounts: Mounts,

pub const Selection = enum {
    everything,
    directories,
    files,
    childless_directories,

    pub fn skipsParents(selection: Selection) bool {
        return selection == .files or selection == .childless_directories;
    }
};

const Ignored = struct {
    names: Scanner.Names,
    paths: std.StringHashMapUnmanaged(void),
    roots: Scanner.Identity.Set,

    const empty: Ignored = .{ .names = .empty, .paths = .empty, .roots = .empty };
};

const data_volume = "/System/Volumes/Data";

pub fn init(arena: mem.Allocator, io: Io, args: Args, given_paths: []const []const u8, roots: []const Root, maximum_lines: usize) !ScanOptions {
    var maybe_allowed_devices: ?Scanner.DeviceSet = null;

    if (args.limit_filesystem) {
        var devices: Scanner.DeviceSet = .empty;

        for (roots) |root| {
            try devices.put(arena, root.entry.device, {});
        }

        maybe_allowed_devices = devices;
    }

    const ignored = try findIgnored(arena, args, roots);

    return .{
        .measure = args.measure(),
        .counts_every_link = args.apparent_size,
        .dereference_links = args.dereference_links,
        .skips_hidden = args.ignore_hidden,
        .selection = selectionFrom(args),
        .groups_types = args.file_types,
        .labels_roots = !args.full_paths,
        .maximum_depth = args.depth,
        .maximum_nodes = maximum_lines,
        .maybe_minimum_size = findMinimumSize(args),
        .lists_denied = args.print_errors,
        .maybe_allowed_devices = maybe_allowed_devices,
        .filter = try findFilter(arena, io, args),
        .ignored_names = ignored.names,
        .ignored_paths = ignored.paths,
        .ignored_roots = ignored.roots,
        .collapsed_names = try findCollapsed(arena, args, given_paths, roots),
        .firmlink_targets = try findFirmlinkTargets(arena, io, roots),
        .mounts = try Mounts.read(arena, io, roots),
    };
}

fn findMinimumSize(args: Args) ?u64 {
    return args.minimumSize() catch {
        std.debug.print("Ignoring invalid min-size: {s}\n", .{args.maybe_min_size orelse unreachable});
        return null;
    };
}

fn selectionFrom(args: Args) Selection {
    if (args.only_dir and args.only_file) {
        return .childless_directories;
    }

    if (args.only_dir) {
        return .directories;
    }

    if (args.only_file) {
        return .files;
    }

    return .everything;
}

fn findFilter(arena: mem.Allocator, io: Io, args: Args) !Filter {
    var excluded = args.invert_filter;

    if (args.maybe_ignore_all_in_file) |path| {
        const text = input.readText(arena, io, path) catch |err| stop("Failed to read file {s}: {s}\n", .{ path, input.describe(err) });
        try excluded.appendSlice(arena, try input.splitLines(arena, text));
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
        regex.* = Regex.compile(arena, pattern) catch stop("Ignoring bad value for regex {s}\n", .{pattern});
    }

    return compiled;
}

fn parseDays(maybe_text: ?[]const u8, midnight: i64) ?Filter.TimeRange {
    const text = maybe_text orelse return null;
    return Filter.TimeRange.parse(text, midnight) catch stop("Invalid value for time filter: \"{s}\"\n", .{text});
}

fn stop(comptime format: []const u8, arguments: anytype) noreturn {
    std.debug.print(format, arguments);
    process.exit(1);
}

fn findIgnored(arena: mem.Allocator, args: Args, roots: []const Root) !Ignored {
    var ignored: Ignored = .empty;

    for (args.ignore_directory.items) |ignored_path| {
        if (std.fs.path.isAbsolute(ignored_path)) {
            const resolved_path = try std.fs.path.resolvePosix(arena, &.{ignored_path});
            const path = try paths.resolveLinks(arena, resolved_path) orelse resolved_path;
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

fn findCollapsed(arena: mem.Allocator, args: Args, given_paths: []const []const u8, roots: []const Root) !Scanner.Names {
    var names: Scanner.Names = .empty;

    for (args.collapse.items) |collapsed_path| {
        for (given_paths) |given_path| {
            const path = try joinPaths(arena, given_path, collapsed_path);

            for (roots) |root| {
                const relative_path = paths.cutDirectory(path, root.entry.name) orelse continue;

                if (relative_path.len == 0 and roots.len > 1) {
                    const root_names = try names.getOrPutValue(arena, Scanner.total_identity, .empty);
                    try root_names.value_ptr.put(arena, root.entry.name, {});
                } else if (relative_path.len > 0 and !hasParentComponent(relative_path)) {
                    try addName(arena, &names, try std.fs.path.join(arena, &.{ root.real_path, relative_path }));
                }
            }
        }
    }

    return names;
}

fn joinPaths(arena: mem.Allocator, directory: []const u8, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) {
        return paths.normalize(arena, path);
    }

    return paths.normalize(arena, try std.fs.path.join(arena, &.{ directory, path }));
}

fn hasParentComponent(path: []const u8) bool {
    var components = mem.tokenizeScalar(u8, path, '/');

    while (components.next()) |component| {
        if (mem.eql(u8, component, "..")) {
            return true;
        }
    }

    return false;
}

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
