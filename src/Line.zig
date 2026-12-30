const std = @import("std");
const mem = std.mem;

const Entry = @import("Entry.zig");
const paths = @import("paths.zig");

const Line = @This();

name: []const u8,
size: u64,
children: []const Line,

pub const total_name = "(total)";

const no_extension_name = "(no extension)";
const others_name = "(others)";

pub fn isBefore(_: void, left: Line, right: Line) bool {
    if (left.size != right.size) {
        return left.size > right.size;
    }

    return paths.order(left.name, right.name) == .gt;
}

pub fn typeName(file_name: []const u8) []const u8 {
    const dot = mem.findScalarLast(u8, file_name, '.') orelse return no_extension_name;

    if (dot == 0) {
        return no_extension_name;
    }

    return file_name[dot..];
}

pub fn groupTypes(arena: mem.Allocator, types: []Line, maximum_lines: usize, measure: Entry.Measure) !Line {
    mem.sortUnstable(Line, types, {}, isBefore);

    const kept_count = @min(types.len, @max(1, maximum_lines -| 1));
    var lines: std.ArrayList(Line) = .empty;
    try lines.appendSlice(arena, types[0..kept_count]);

    if (kept_count < types.len) {
        try lines.append(arena, .{
            .name = others_name,
            .size = combineSizes(types[kept_count..], measure),
            .children = &.{},
        });

        mem.sortUnstable(Line, lines.items, {}, isBefore);
    }

    return .{
        .name = total_name,
        .size = combineSizes(lines.items, measure),
        .children = lines.items,
    };
}

fn combineSizes(lines: []const Line, measure: Entry.Measure) u64 {
    var size: u64 = 0;

    for (lines) |line| {
        size = measure.combine(size, line.size);
    }

    return size;
}

test "the smallest file types are grouped" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    try std.testing.expectEqualStrings(".gz", typeName("a.tar.gz"));
    try std.testing.expectEqualStrings(".", typeName("a."));
    try std.testing.expectEqualStrings(no_extension_name, typeName(".profile"));

    var types = [_]Line{
        .{ .name = ".a", .size = 1, .children = &.{} },
        .{ .name = ".b", .size = 4, .children = &.{} },
        .{ .name = ".c", .size = 3, .children = &.{} },
        .{ .name = ".d", .size = 2, .children = &.{} },
    };

    const total = try groupTypes(arena, &types, 2, .allocated);
    try std.testing.expectEqual(10, total.size);
    try std.testing.expectEqualStrings(others_name, total.children[0].name);
    try std.testing.expectEqualStrings(".b", total.children[1].name);
}
