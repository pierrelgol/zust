const std = @import("std");
const math = std.math;
const mem = std.mem;

const Entry = @import("Entry.zig");
const Regex = @import("Regex.zig");
const clock = @import("clock.zig");

const Filter = @This();

included: []const Regex,
excluded: []const Regex,
maybe_accessed: ?TimeRange,
maybe_changed: ?TimeRange,
maybe_modified: ?TimeRange,

pub const empty: Filter = .{
    .included = &.{},
    .excluded = &.{},
    .maybe_accessed = null,
    .maybe_changed = null,
    .maybe_modified = null,
};

pub const TimeRange = struct {
    first: i64,
    last: i64,

    pub fn parse(text: []const u8, midnight: i64) !TimeRange {
        if (mem.findScalar(u8, text, '_') != null) {
            return error.InvalidCharacter;
        }

        const days = try std.fmt.parseInt(i64, text, 10);
        const start = midnight -| (math.cast(i64, @abs(days)) orelse return error.Overflow) *| clock.day_seconds;

        return switch (text[0]) {
            '+' => .{ .first = math.minInt(i64), .last = start -| clock.day_seconds },
            '-' => .{ .first = start, .last = math.maxInt(i64) },
            else => .{ .first = start -| clock.day_seconds, .last = start -| 1 },
        };
    }

    fn contains(range: TimeRange, seconds: i64) bool {
        return seconds >= range.first and seconds <= range.last;
    }
};

pub fn isActive(filter: *const Filter) bool {
    return filter.hasPatterns() or filter.hasTimes();
}

pub fn hasPatterns(filter: *const Filter) bool {
    return filter.included.len > 0 or filter.excluded.len > 0;
}

pub fn hasTimes(filter: *const Filter) bool {
    return filter.maybe_accessed != null or filter.maybe_changed != null or filter.maybe_modified != null;
}

pub fn allowsTimes(filter: *const Filter, times: Entry.Times) bool {
    return isAllowed(filter.maybe_accessed, times.accessed) and
        isAllowed(filter.maybe_changed, times.changed) and
        isAllowed(filter.maybe_modified, times.modified);
}

fn isAllowed(maybe_range: ?TimeRange, seconds: i64) bool {
    const range = maybe_range orelse return true;
    return range.contains(seconds);
}

pub fn allowsPath(filter: *const Filter, allocator: mem.Allocator, scratch: *Regex.Scratch, path: []const u8) !bool {
    if (!std.unicode.utf8ValidateSlice(path)) {
        const valid_path = try std.fmt.allocPrint(allocator, "{f}", .{std.unicode.fmtUtf8(path)});
        defer allocator.free(valid_path);
        return filter.allowsPath(allocator, scratch, valid_path);
    }

    if (filter.included.len > 0 and !try matchesAny(filter.included, allocator, scratch, path)) {
        return false;
    }

    return !try matchesAny(filter.excluded, allocator, scratch, path);
}

fn matchesAny(patterns: []const Regex, allocator: mem.Allocator, scratch: *Regex.Scratch, path: []const u8) !bool {
    for (patterns) |*pattern| {
        if (try pattern.isMatch(allocator, scratch, path)) {
            return true;
        }
    }

    return false;
}

test "invalid names match as replacement characters" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    var filter: Filter = .empty;
    filter.included = &.{try .compile(arena, "^a\\x{FFFD}\\x{FFFD}$")};
    var scratch: Regex.Scratch = .empty;
    try std.testing.expect(try filter.allowsPath(arena, &scratch, "a\xff\xe6\x97"));
}

test "days are counted back from midnight" {
    const day = clock.day_seconds;
    const midnight = 100 * day;

    const today: TimeRange = try .parse("-0", midnight);
    try std.testing.expect(today.contains(midnight) and !today.contains(midnight - 1));

    const yesterday: TimeRange = try .parse("0", midnight);
    try std.testing.expect(yesterday.contains(midnight - 1) and yesterday.contains(midnight - day));
    try std.testing.expect(!yesterday.contains(midnight) and !yesterday.contains(midnight - day - 1));

    const older: TimeRange = try .parse("+1", midnight);
    try std.testing.expect(older.contains(midnight - 2 * day) and !older.contains(midnight - 2 * day + 1));

    try std.testing.expectError(error.InvalidCharacter, TimeRange.parse("two", midnight));
    try std.testing.expectError(error.InvalidCharacter, TimeRange.parse("1_0", midnight));
}
