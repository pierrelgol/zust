const std = @import("std");
const math = std.math;
const mem = std.mem;

pub const Range = struct { u21, u21 };

pub const word_ranges = parseComptime(@embedFile("unicode/word.txt"));
pub const decimal_ranges = parseComptime(@embedFile("unicode/decimal.txt"));
const case_pairs = parseComptime(@embedFile("unicode/folds.txt"));
const ascii_case_pairs = findAsciiCasePairs();
const properties = @embedFile("unicode/properties.txt");

pub fn contains(ranges: []const Range, codepoint: u21) bool {
    return std.sort.binarySearch(Range, ranges, codepoint, orderRange) != null;
}

fn orderRange(codepoint: u21, range: Range) math.Order {
    if (codepoint < range[0]) {
        return .lt;
    }

    if (codepoint > range[1]) {
        return .gt;
    }

    return .eq;
}

pub fn findCasePairs(codepoint: u21) []const Range {
    if (codepoint < ascii_case_pairs.len) {
        return ascii_case_pairs[codepoint];
    }

    return searchCasePairs(codepoint);
}

fn searchCasePairs(codepoint: u21) []const Range {
    const first, const last = std.sort.equalRange(Range, &case_pairs, codepoint, orderCasePair);
    return case_pairs[first..last];
}

fn findAsciiCasePairs() [128][]const Range {
    @setEvalBranchQuota(100_000);
    var pairs: [128][]const Range = undefined;

    for (&pairs, 0..) |*codepoint_pairs, codepoint| {
        codepoint_pairs.* = searchCasePairs(codepoint);
    }

    return pairs;
}

fn orderCasePair(codepoint: u21, pair: Range) math.Order {
    return math.order(codepoint, pair[0]);
}

pub fn findProperty(arena: mem.Allocator, wanted: []const u8) !?[]const Range {
    var lines = mem.tokenizeScalar(u8, properties, '\n');

    while (lines.next()) |line| {
        const names, const ranges_text = mem.cut(u8, line, ": ") orelse continue;
        var remaining_names = mem.tokenizeScalar(u8, names, ' ');

        while (remaining_names.next()) |name| {
            if (mem.eql(u8, name, wanted)) {
                const ranges = try arena.alloc(Range, countRanges(ranges_text));
                parseRanges(ranges, ranges_text);
                return ranges;
            }
        }
    }

    return null;
}

fn parseComptime(comptime text: []const u8) [countComptime(text)]Range {
    @setEvalBranchQuota(2_000_000);
    var ranges: [countComptime(text)]Range = undefined;
    parseRanges(&ranges, text);
    return ranges;
}

fn countComptime(comptime text: []const u8) usize {
    @setEvalBranchQuota(2_000_000);
    return countRanges(text);
}

fn countRanges(text: []const u8) usize {
    var count: usize = 1;

    for (text) |byte| {
        count += @intFromBool(byte == ' ');
    }

    return count;
}

fn parseRanges(ranges: []Range, text: []const u8) void {
    var remaining = mem.tokenizeAny(u8, text, " \n");

    for (ranges) |*range| {
        const range_text = remaining.next() orelse unreachable;
        const first, const last = mem.cutScalar(u8, range_text, '-') orelse .{ range_text, range_text };
        range.* = .{ parseCodepoint(first), parseCodepoint(last) };
    }
}

fn parseCodepoint(text: []const u8) u21 {
    return std.fmt.parseInt(u21, text, 16) catch unreachable;
}

test "properties are found by every name" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();

    for ([_][]const u8{ "greek", "sc=grek", "l", "gc=letter", "alphabetic" }) |name| {
        const ranges = try findProperty(arena, name) orelse return error.PropertyNotFound;
        try std.testing.expect(contains(ranges, 0x3B1) and !contains(ranges, '1'));
    }

    try std.testing.expectEqual(null, try findProperty(arena, "klingon"));
    try std.testing.expectEqual(2, findCasePairs('k').len);
}
