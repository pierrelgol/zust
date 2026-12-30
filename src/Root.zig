const std = @import("std");
const mem = std.mem;

const Args = @import("Args.zig");
const Entry = @import("Entry.zig");
const paths = @import("paths.zig");

const Root = @This();

entry: Entry,
real_path: []const u8,

pub fn find(arena: mem.Allocator, given: []const []const u8, measure: Entry.Measure, missing: *Args.StringList) ![]const Root {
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

    return keepOutermost(roots.items);
}

fn findRealPath(arena: mem.Allocator, path: []const u8) ![]const u8 {
    if (try paths.resolveLinks(arena, path)) |real_path| {
        return real_path;
    }

    const real_parent = try paths.resolveLinks(arena, std.fs.path.dirname(path) orelse ".") orelse return path;
    return std.fs.path.join(arena, &.{ real_parent, std.fs.path.basename(path) });
}

fn isBefore(_: void, left: Root, right: Root) bool {
    return paths.order(left.real_path, right.real_path) == .lt;
}

fn orderPath(path: []const u8, root: Root) std.math.Order {
    return paths.order(path, root.real_path);
}

pub fn contains(root: Root, path: []const u8) bool {
    return paths.contains(root.real_path, path);
}

pub fn keepOutermost(roots: []Root) []const Root {
    mem.sort(Root, roots, {}, Root.isBefore);
    var kept_count: usize = 0;

    for (roots) |root| {
        if (kept_count > 0 and roots[kept_count - 1].contains(root.real_path)) {
            continue;
        }

        roots[kept_count] = root;
        kept_count += 1;
    }

    return roots[0..kept_count];
}

pub fn isScanned(roots: []const Root, path: []const u8) bool {
    const following_index = std.sort.upperBound(Root, roots, path, Root.orderPath);
    return following_index > 0 and roots[following_index - 1].contains(path);
}

pub fn isReached(roots: []const Root, mount_point: []const u8) bool {
    for (roots) |root| {
        if (paths.contains(mount_point, root.real_path)) {
            return true;
        }
    }

    return isScanned(roots, mount_point);
}

fn pathForTest(arena: mem.Allocator, random: std.Random) ![]const u8 {
    const names = [_][]const u8{ "a", "a b", "a-b", "a!", "ab", "b", " ", "\xff" };
    var path: std.ArrayList(u8) = .empty;

    for (0..random.uintLessThan(usize, 4)) |_| {
        try path.append(arena, '/');
        try path.appendSlice(arena, names[random.uintLessThan(usize, names.len)]);
    }

    if (path.items.len == 0) {
        return "/";
    }

    return path.items;
}

fn isInsideAnyForTest(roots: []const Root, path: []const u8) bool {
    for (roots) |root| {
        if (root.contains(path)) {
            return true;
        }
    }

    return false;
}

test "sorted roots contain the same paths as checking every root" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    var generator: std.Random.DefaultPrng = .init(1);
    const random = generator.random();

    for (0..2000) |_| {
        var given: [6]Root = undefined;

        for (&given) |*root| {
            root.* = .{ .entry = undefined, .real_path = try pathForTest(arena, random) };
        }

        var sorted = given;
        const kept = keepOutermost(&sorted);

        for (kept, 0..) |root, index| {
            try std.testing.expect(!isInsideAnyForTest(kept[0..index], root.real_path));
            try std.testing.expect(!isInsideAnyForTest(kept[index + 1 ..], root.real_path));
        }

        for (given) |root| {
            try std.testing.expect(isInsideAnyForTest(kept, root.real_path));
        }

        for (0..20) |_| {
            const path = try pathForTest(arena, random);
            try std.testing.expectEqual(isInsideAnyForTest(&given, path), isScanned(kept, path));
        }
    }
}
