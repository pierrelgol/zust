const std = @import("std");
const math = std.math;
const mem = std.mem;
const Io = std.Io;

const Args = @import("Args.zig");
const Colors = @import("Colors.zig");
const Entry = @import("Entry.zig");
const Line = @import("Line.zig");
const clock = @import("clock.zig");

const Report = @This();

arena: mem.Allocator,
writer: *Io.Writer,
options: Options,
root_size: u64,
size_width: usize,
name_width: usize,
bar_width: usize,
prefix: std.ArrayList(u8),

pub const Options = struct {
    measure: Entry.Measure,
    maybe_output_format: ?Args.OutputFormat,
    terminal_width: usize,
    maybe_colors: ?*const Colors,
    full_paths: bool,
    largest_first: bool,
    skip_total: bool,
    screen_reader: bool,
    hide_bars: bool,
    bars_on_right: bool,
    dim_bars: bool,
};

const Position = struct {
    parent_bar: []const Cell,
    level: usize,
    is_last: bool,
    is_largest: bool,
};

const Cell = enum {
    full,
    dark,
    medium,
    light,
    blank,

    fn text(cell: Cell) []const u8 {
        return switch (cell) {
            .full => "█",
            .dark => "▓",
            .medium => "▒",
            .light => "░",
            .blank => " ",
        };
    }
};

const branch_width = 3;
const level_width = 2;
const percent_width = 7;
const wide_width = 2;
const zero_width_joiner = 0x200D;
const first_symbol = 0x2190;
const emoji_presentation = 0xFE0F;
const first_skin_tone = 0x1F3FB;
const last_skin_tone = 0x1F3FF;
const red = "\x1b[31m";
const grey = "\x1b[90m";
const reset = "\x1b[0m";

extern "c" fn wcwidth(c_int) c_int;

pub fn draw(arena: mem.Allocator, writer: *Io.Writer, root: Line, options: Options) !void {
    var report: Report = .{
        .arena = arena,
        .writer = writer,
        .options = options,
        .root_size = root.size,
        .size_width = 0,
        .name_width = 0,
        .bar_width = 0,
        .prefix = .empty,
    };

    try report.measureSizes(root);
    const available_width = options.terminal_width -| report.size_width -| 2;
    try report.measureNames(root, 0, available_width);

    if (!options.hide_bars and !options.screen_reader) {
        report.bar_width = available_width -| report.name_width -| percent_width;
    }

    const full_bar = try arena.alloc(Cell, report.bar_width);
    @memset(full_bar, .full);

    if (options.skip_total) {
        return report.drawChildren(root, full_bar, 0);
    }

    try report.drawLine(root, .{
        .parent_bar = full_bar,
        .level = 0,
        .is_last = true,
        .is_largest = true,
    });
}

pub fn writeJson(arena: mem.Allocator, writer: *Io.Writer, root: Line, options: Options) !void {
    var stringify: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try writeJsonLine(arena, &stringify, root, options);
    try writer.writeByte('\n');
}

fn writeJsonLine(arena: mem.Allocator, stringify: *std.json.Stringify, line: Line, options: Options) !void {
    var buffer: [32]u8 = undefined;

    try stringify.beginObject();
    try stringify.objectField("size");

    if (options.measure == .count) {
        try stringify.write(try mem.print(&buffer, "{d}", .{line.size}));
    } else {
        try stringify.write(try formatSize(&buffer, line.size, options.maybe_output_format));
    }

    try stringify.objectField("name");
    try stringify.write(try replaceInvalidText(arena, line.name));
    try stringify.objectField("children");
    try stringify.beginArray();

    for (line.children) |child| {
        try writeJsonLine(arena, stringify, child, options);
    }

    try stringify.endArray();
    try stringify.endObject();
}

fn replaceInvalidText(arena: mem.Allocator, text: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) {
        return text;
    }

    return std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(text)});
}

fn measureSizes(report: *Report, line: Line) !void {
    var buffer: [32]u8 = undefined;
    const size = try report.formatMeasure(&buffer, line.size);
    report.size_width = @max(report.size_width, size.len);

    for (line.children) |child| {
        try report.measureSizes(child);
    }
}

fn measureNames(report: *Report, line: Line, level: usize, available_width: usize) !void {
    const name = try report.displayName(line);
    var width = 1 + textWidth(name);

    if (!report.options.screen_reader) {
        width = @min(width + branch_width + level * level_width, available_width);
    }

    report.name_width = @max(report.name_width, width);

    for (line.children) |child| {
        try report.measureNames(child, level + 1, available_width);
    }
}

fn drawChildren(report: *Report, line: Line, bar: []const Cell, level: usize) error{ OutOfMemory, WriteFailed, NoSpaceLeft, InvalidTime }!void {
    const count = line.children.len;

    for (0..count) |index| {
        const child_index = report.childIndex(index, count);

        try report.drawLine(line.children[child_index], .{
            .parent_bar = bar,
            .level = level,
            .is_last = child_index == count - 1,
            .is_largest = child_index == 0,
        });
    }
}

fn drawLine(report: *Report, line: Line, position: Position) !void {
    const bar = try report.fillBar(report.shareOfRoot(line), position);

    if (report.options.largest_first) {
        try report.writeLine(line, position, bar);
    }

    const prefix_length = report.prefix.items.len;
    try report.prefix.appendSlice(report.arena, continuation(position.is_last));
    try report.drawChildren(line, bar, position.level + 1);
    report.prefix.shrinkRetainingCapacity(prefix_length);

    if (!report.options.largest_first) {
        try report.writeLine(line, position, bar);
    }
}

fn writeLine(report: *Report, line: Line, position: Position, bar: []const Cell) !void {
    const writer = report.writer;

    if (report.options.screen_reader) {
        try report.writeName(line, 0);
        try writer.print(" {d} ", .{position.level});
        try report.writeSize(line, position.is_largest);
        try writer.writeByte(' ');
        try report.writePercent(line);
        return writer.writeByte('\n');
    }

    try report.writeSize(line, position.is_largest);
    try writer.print(" {s}{s}", .{ report.prefix.items, report.branch(position.is_last, line.children.len > 0) });

    if (!report.options.measure.isTime()) {
        try writer.writeByte(' ');
    }

    try report.writeName(line, branch_width + position.level * level_width);

    if (bar.len > 0 and !report.options.measure.isTime()) {
        try report.writeBar(bar);
        try report.writePercent(line);
    }

    try writer.writeByte('\n');
}

fn writeSize(report: *Report, line: Line, is_largest: bool) !void {
    var buffer: [32]u8 = undefined;
    const size = try report.formatMeasure(&buffer, line.size);
    const is_colored = is_largest and report.options.maybe_colors != null;

    if (is_colored) {
        try report.writer.writeAll(red);
    }

    try report.writer.splatByteAll(' ', report.size_width - size.len);
    try report.writer.writeAll(size);

    if (is_colored) {
        try report.writer.writeAll(reset);
    }
}

fn writeName(report: *Report, line: Line, indent_width: usize) !void {
    const name = try report.displayName(line);
    const maybe_style = try report.findStyle(line);

    if (maybe_style) |style| {
        try style.start(report.writer);
    }

    const room = report.name_width -| indent_width;

    if (report.bar_width > 0 or report.options.screen_reader) {
        try report.writer.writeAll(name);
        try report.writer.splatByteAll(' ', room -| 1 -| textWidth(name));
    } else if (textWidth(name) > room) {
        try report.writer.print("{s}..", .{truncateToWidth(name, room -| 2)});
    } else {
        try report.writer.writeAll(name);
    }

    if (maybe_style != null) {
        try report.writer.writeAll(reset);
    }
}

fn findStyle(report: *const Report, line: Line) !?Colors.Style {
    const colors = report.options.maybe_colors orelse return null;
    const path = try report.arena.dupeSentinel(u8, line.name, 0);
    return colors.styleFor(std.fs.path.basename(line.name), Colors.File.read(path));
}

fn writeBar(report: *Report, bar: []const Cell) !void {
    try report.writer.writeAll("│");

    if (report.options.dim_bars) {
        try report.writer.writeAll(grey);
    }

    for (0..bar.len) |index| {
        try report.writer.writeAll(bar[report.cellIndex(index, bar.len)].text());
    }

    if (report.options.dim_bars) {
        try report.writer.writeAll(reset);
    }

    try report.writer.writeAll(" │ ");
}

fn writePercent(report: *Report, line: Line) !void {
    const percent = math.lossyCast(u32, roundHalfToEven(@as(f32, report.shareOfRoot(line) * 100)));
    var buffer: [16]u8 = undefined;
    try report.writer.print("{s:>4}", .{try mem.print(&buffer, "{d}%", .{percent})});
}

fn childIndex(report: *const Report, index: usize, count: usize) usize {
    if (report.options.largest_first) {
        return index;
    }

    return count - 1 - index;
}

fn cellIndex(report: *const Report, index: usize, count: usize) usize {
    if (report.options.bars_on_right) {
        return count - 1 - index;
    }

    return index;
}

fn shareOfRoot(report: *const Report, line: Line) f32 {
    if (report.root_size == 0) {
        return 0;
    }

    const size: f32 = @floatFromInt(line.size);
    const root_size: f32 = @floatFromInt(report.root_size);
    return size / root_size;
}

fn fillBar(report: *const Report, share: f32, position: Position) ![]const Cell {
    const bar = try report.arena.alloc(Cell, report.bar_width);
    const bar_width: f32 = @floatFromInt(report.bar_width);
    const full_cells = math.lossyCast(usize, bar_width * share) +| 1;

    for (bar, position.parent_bar, 0..) |*cell, parent_cell, index| {
        if (index < full_cells) {
            cell.* = .full;
        } else if (parent_cell == .full) {
            cell.* = shadeForLevel(position.level);
        } else {
            cell.* = parent_cell;
        }
    }

    return bar;
}

fn shadeForLevel(level: usize) Cell {
    return switch (level) {
        0, 1 => .blank,
        2 => .light,
        3 => .medium,
        else => .dark,
    };
}

fn branch(report: *const Report, is_last: bool, has_children: bool) []const u8 {
    if (!is_last) {
        if (!has_children) {
            return "├──";
        }

        if (report.options.largest_first) {
            return "├─┬";
        }

        return "├─┴";
    }

    if (report.options.largest_first) {
        if (has_children) {
            return "└─┬";
        }

        return "└──";
    }

    if (has_children) {
        return "┌─┴";
    }

    return "┌──";
}

fn continuation(is_last: bool) []const u8 {
    if (is_last) {
        return "  ";
    }

    return "│ ";
}

fn displayName(report: *const Report, line: Line) ![]const u8 {
    const name = std.fs.path.basename(line.name);

    if (report.options.full_paths or name.len == 0) {
        return encodeName(report.arena, line.name);
    }

    return encodeName(report.arena, name);
}

fn encodeName(arena: mem.Allocator, name: []const u8) ![]const u8 {
    var encoded: Io.Writer.Allocating = .init(arena);
    const writer = &encoded.writer;
    var remaining = try replaceInvalidText(arena, name);

    while (remaining.len > 0) {
        const length = std.unicode.utf8ByteSequenceLength(remaining[0]) catch unreachable;

        switch (remaining[0]) {
            0xC2 => try encodeLatinCodepoint(writer, remaining[0..length]),
            '\\' => try writer.writeAll("\\\\"),
            '\t' => try writer.writeAll("\\t"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            0...8, 11, 12, 14...31, 127 => |byte| try writer.print("\\x{X:0>2}", .{byte}),
            else => try writer.writeAll(remaining[0..length]),
        }

        remaining = remaining[length..];
    }

    return encoded.written();
}

fn encodeLatinCodepoint(writer: *Io.Writer, sequence: []const u8) !void {
    if (sequence[1] < 0xA0) {
        return writer.print("\\x{X:0>2}", .{sequence[1]});
    }

    return writer.writeAll(sequence);
}

fn textWidth(text: []const u8) usize {
    var width: usize = 0;
    var previous_width: usize = 0;
    var previous_codepoint: u21 = 0;
    var codepoints = std.unicode.Utf8View.initUnchecked(text).iterator();

    while (codepoints.nextCodepoint()) |codepoint| {
        const added_width = widthInSequence(previous_codepoint, previous_width, codepoint);
        width += added_width;
        previous_width = added_width;
        previous_codepoint = codepoint;
    }

    return width;
}

fn widthInSequence(previous_codepoint: u21, previous_width: usize, codepoint: u21) usize {
    if (previous_codepoint == zero_width_joiner and codepoint >= first_symbol) {
        return 0;
    }

    return switch (codepoint) {
        emoji_presentation => @intFromBool(previous_width == 1),
        first_skin_tone...last_skin_tone => wide_width - @min(previous_width, wide_width),
        else => codepointWidth(codepoint),
    };
}

fn truncateToWidth(text: []const u8, maximum_width: usize) []const u8 {
    var width: usize = 0;
    var codepoints = std.unicode.Utf8View.initUnchecked(text).iterator();
    var end: usize = 0;

    while (codepoints.nextCodepoint()) |codepoint| {
        width += codepointWidth(codepoint);

        if (width > maximum_width) {
            break;
        }

        end = codepoints.i;
    }

    return text[0..end];
}

fn codepointWidth(codepoint: u21) usize {
    return @intCast(@max(0, wcwidth(codepoint)));
}

fn formatMeasure(report: *const Report, buffer: []u8, size: u64) ![]const u8 {
    return switch (report.options.measure) {
        .allocated, .length => formatSize(buffer, size, report.options.maybe_output_format),
        .count => formatCount(buffer, size),
        .accessed, .changed, .modified => clock.format(buffer, size),
    };
}

fn formatCount(buffer: []u8, count: u64) ![]const u8 {
    var writer: Io.Writer = .fixed(buffer);
    var digits_buffer: [20]u8 = undefined;
    const digits = try mem.print(&digits_buffer, "{d}", .{count});

    for (digits, 0..) |digit, index| {
        if (index > 0 and (digits.len - index) % 3 == 0) {
            try writer.writeByte(',');
        }

        try writer.writeByte(digit);
    }

    return writer.buffered();
}

fn formatSize(buffer: []u8, size: u64, maybe_output_format: ?Args.OutputFormat) ![]const u8 {
    const format = maybe_output_format orelse return formatScaled(buffer, size, 1024);

    if (format == .si) {
        return formatScaled(buffer, size, 1000);
    }

    return mem.print(buffer, "{d}{s}", .{ size / format.unitSize(), format.unitName() });
}

fn formatScaled(buffer: []u8, size: u64, base: u64) ![]const u8 {
    var unit_size = math.powi(u64, base, 5) catch unreachable;

    for ("PTGMK") |unit| {
        if (size >= unit_size) {
            const scaled = @as(f32, @floatFromInt(size)) / @as(f32, @floatFromInt(unit_size));
            const tenths: u64 = @trunc(roundHalfToEven(@as(f64, scaled) * 10));
            const suffix = binarySuffix(base);

            if (size / unit_size >= 10 or tenths >= 100) {
                return mem.print(buffer, "{d}{c}{s}", .{ @max(10, size / unit_size), unit, suffix });
            }

            return mem.print(buffer, "{d}.{d}{c}{s}", .{ tenths / 10, tenths % 10, unit, suffix });
        }

        unit_size /= base;
    }

    return mem.print(buffer, "{d}B", .{size});
}

fn binarySuffix(base: u64) []const u8 {
    if (base == 1024) {
        return "i";
    }

    return "";
}

fn roundHalfToEven(value: anytype) @TypeOf(value) {
    const floor = @floor(value);
    const fraction = value - floor;

    if (fraction > 0.5 or (fraction == 0.5 and @mod(floor, 2) == 1)) {
        return floor + 1;
    }

    return floor;
}

test "sizes are written like dust" {
    var buffer: [32]u8 = undefined;

    try std.testing.expectEqualStrings("0B", try formatSize(&buffer, 0, null));
    try std.testing.expectEqualStrings("1.2Mi", try formatSize(&buffer, 1024 * 1024 * 5 / 4, null));
    try std.testing.expectEqualStrings("10Ki", try formatSize(&buffer, 10 * 1024 - 1, null));
    try std.testing.expectEqualStrings("21Gi", try formatSize(&buffer, 23199117312, null));
    try std.testing.expectEqualStrings("23G", try formatSize(&buffer, 23199117312, .si));
    try std.testing.expectEqualStrings("23199M", try formatSize(&buffer, 23199117312, .megabyte));
}

test "emoji sequences take two columns" {
    _ = std.c.setlocale(.CTYPE, "en_US.UTF-8") orelse std.c.setlocale(.CTYPE, "C.UTF-8");

    for ([_][]const u8{ "❤️", "👍🏽", "👩‍💻", "🏳️‍🌈" }) |text| {
        try std.testing.expectEqual(2, textWidth(text));
    }
}

test "counts are grouped by thousands" {
    var buffer: [32]u8 = undefined;

    try std.testing.expectEqualStrings("0", try formatCount(&buffer, 0));
    try std.testing.expectEqualStrings("999", try formatCount(&buffer, 999));
    try std.testing.expectEqualStrings("1,234,567", try formatCount(&buffer, 1234567));
}

test "control bytes in names never reach the terminal" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const encoded = try encodeName(arena_allocator.allocator(), "a\x1b[31m\n\xff\\é\u{9b}\u{a9}\xe6\x97");
    try std.testing.expectEqualStrings("a\\x1B[31m\\n\u{FFFD}\\\\é\\x9B\u{a9}\u{FFFD}", encoded);
}
