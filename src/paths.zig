const std = @import("std");
const math = std.math;
const mem = std.mem;

pub fn contains(directory: []const u8, path: []const u8) bool {
    return cutDirectory(path, directory) != null;
}

pub fn cutDirectory(path: []const u8, directory: []const u8) ?[]const u8 {
    const remainder = mem.cutPrefix(u8, path, directory) orelse return null;

    if (remainder.len == 0 or remainder[0] == '/' or mem.endsWith(u8, directory, "/")) {
        return mem.trimStart(u8, remainder, "/");
    }

    return null;
}

pub fn normalize(arena: mem.Allocator, path: []const u8) ![:0]const u8 {
    var normalized: std.ArrayList(u8) = .empty;
    var components = mem.tokenizeScalar(u8, path, '/');

    if (path[0] == '/') {
        try normalized.append(arena, '/');
    }

    while (components.next()) |component| {
        const is_first = normalized.items.len == 0;

        if (mem.eql(u8, component, ".") and !is_first) {
            continue;
        }

        if (!is_first and !mem.endsWith(u8, normalized.items, "/")) {
            try normalized.append(arena, '/');
        }

        try normalized.appendSlice(arena, component);
    }

    return arena.dupeSentinel(u8, normalized.items, 0);
}

pub fn resolveLinks(arena: mem.Allocator, path: []const u8) !?[]const u8 {
    var buffer: [std.c.PATH_MAX]u8 = undefined;
    const real_path = std.c.realpath(try arena.dupeSentinel(u8, path, 0), &buffer) orelse return null;
    return try arena.dupe(u8, mem.sliceTo(real_path, 0));
}

pub fn order(left: []const u8, right: []const u8) math.Order {
    const difference = mem.findDiff(u8, left, right) orelse return .eq;

    if (difference == left.len or difference == right.len) {
        return math.order(left.len, right.len);
    }

    if (left[difference] == '/') {
        return .lt;
    }

    if (right[difference] == '/') {
        return .gt;
    }

    return math.order(left[difference], right[difference]);
}

pub fn isInsideAny(directories: std.StringHashMapUnmanaged(void), path: []const u8) bool {
    var maybe_ancestor: ?[]const u8 = path;

    while (maybe_ancestor) |ancestor| {
        if (directories.contains(ancestor)) {
            return true;
        }

        maybe_ancestor = std.fs.path.dirname(ancestor);
    }

    return false;
}

test "a directory contains only whole path components" {
    try std.testing.expect(contains("/a", "/a") and contains("/a", "/a/b") and contains("/", "/a"));
    try std.testing.expect(!contains("/a", "/ab") and !contains("/a", "/"));
}

test "normal paths keep a leading dot and parent components" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();

    for ([_]struct { []const u8, []const u8 }{
        .{ ".", "." },
        .{ "./a//b/./", "./a/b" },
        .{ "a/../b/", "a/../b" },
        .{ "//", "/" },
        .{ "/./a", "/a" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], try normalize(arena, case[0]));
    }
}
