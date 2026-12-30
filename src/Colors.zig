const std = @import("std");
const mem = std.mem;
const Io = std.Io;

const Entry = @import("Entry.zig");

const Colors = @This();

indicators: std.EnumArray(Indicator, ?Style),
files_use_normal: bool,
suffixes: []const Suffix,

pub const File = struct {
    mode: u32,
    link_count: u64,

    pub fn read(path: [:0]const u8) ?File {
        const status = Entry.readStatus(std.c.AT.FDCWD, path, true) catch return null;
        return .{ .mode = status.mode, .link_count = status.link_count };
    }
};

pub const Style = struct {
    effects: std.EnumSet(Effect),
    maybe_foreground: ?Color,
    maybe_background: ?Color,

    const plain: Style = .{ .effects = .empty, .maybe_foreground = null, .maybe_background = null };

    pub fn start(style: Style, writer: *Io.Writer) !void {
        var separator: []const u8 = "\x1b[";
        var effects = style.effects.iterator();

        while (effects.next()) |effect| {
            try writer.print("{s}{d}", .{ separator, @backingInt(effect) });
            separator = ";";
        }

        if (style.maybe_background) |background| {
            try writer.writeAll(separator);
            try background.write(writer, 10);
            separator = ";";
        }

        if (style.maybe_foreground) |foreground| {
            try writer.writeAll(separator);
            try foreground.write(writer, 0);
        }

        try writer.writeByte('m');
    }

    fn isPlain(style: Style) bool {
        return std.meta.eql(style, plain);
    }
};

const Effect = enum(u8) {
    bold = 1,
    dimmed = 2,
    italic = 3,
    underline = 4,
    blink = 5,
    reverse = 7,
    hidden = 8,
    strikethrough = 9,
};

const Color = union(enum) {
    named: u8,
    fixed: u8,
    rgb: [3]u8,

    fn write(color: Color, writer: *Io.Writer, offset: u8) !void {
        switch (color) {
            .named => |code| try writer.print("{d}", .{code + offset}),
            .fixed => |index| try writer.print("{d};5;{d}", .{ 38 + offset, index }),
            .rgb => |parts| try writer.print("{d};2;{d};{d};{d}", .{ 38 + offset, parts[0], parts[1], parts[2] }),
        }
    }
};

const Suffix = struct {
    text: []const u8,
    maybe_style: ?Style,
};

const Indicator = enum { no, fi, di, ln, pi, so, bd, cd, do, @"or", mi, su, sg, st, ow, tw, ex, mh };

const default_colors = "ex=01;32:sg=30;43:su=37;41:di=01;34:st=37;44:ow=34;42:tw=30;42:" ++
    "ln=01;36:bd=01;33:cd=01;33:do=01;35:pi=33:so=01;35:";

pub fn init(arena: mem.Allocator, maybe_text: ?[]const u8) !Colors {
    var suffixes: std.ArrayList(Suffix) = .empty;
    var colors: Colors = .{
        .indicators = .initFill(null),
        .files_use_normal = true,
        .suffixes = &.{},
    };

    try colors.add(arena, &suffixes, default_colors);

    if (maybe_text) |text| {
        try colors.add(arena, &suffixes, text);
    }

    colors.suffixes = suffixes.items;
    return colors;
}

fn add(colors: *Colors, arena: mem.Allocator, suffixes: *std.ArrayList(Suffix), text: []const u8) !void {
    var entries = mem.splitScalar(u8, text, ':');

    while (entries.next()) |entry| {
        var parts = mem.splitScalar(u8, entry, '=');
        const key = parts.first();
        const maybe_style = parseStyle(parts.next() orelse continue);

        if (mem.cutPrefix(u8, key, "*")) |suffix| {
            try suffixes.append(arena, .{ .text = suffix, .maybe_style = maybe_style });
        } else if (std.meta.stringToEnum(Indicator, key)) |indicator| {
            colors.indicators.set(indicator, maybe_style);

            if (indicator == .fi and maybe_style == null) {
                colors.files_use_normal = false;
            }
        }
    }
}

pub fn styleFor(colors: *const Colors, name: []const u8, maybe_file: ?File) ?Style {
    const indicator = colors.indicatorFor(maybe_file);
    var maybe_style: ?Style = null;

    if (indicator == .fi) {
        if (!std.unicode.utf8ValidateSlice(name)) {
            return null;
        }

        maybe_style = colors.styleForSuffix(name);
    }

    const style = maybe_style orelse colors.styleForIndicator(indicator) orelse return null;

    if (style.isPlain()) {
        return null;
    }

    return style;
}

fn indicatorFor(colors: *const Colors, maybe_file: ?File) Indicator {
    const file = maybe_file orelse return .fi;

    return switch (file.mode & std.c.S.IFMT) {
        std.c.S.IFREG => {
            if (colors.isSet(.su) and file.mode & 0o4000 != 0) {
                return .su;
            }

            if (colors.isSet(.sg) and file.mode & 0o2000 != 0) {
                return .sg;
            }

            if (colors.isSet(.ex) and file.mode & 0o111 != 0) {
                return .ex;
            }

            if (colors.isSet(.mh) and file.link_count > 1) {
                return .mh;
            }

            return .fi;
        },
        std.c.S.IFDIR => {
            if (colors.isSet(.tw) and file.mode & 0o1002 == 0o1002) {
                return .tw;
            }

            if (colors.isSet(.ow) and file.mode & 0o002 != 0) {
                return .ow;
            }

            if (colors.isSet(.st) and file.mode & 0o1000 != 0) {
                return .st;
            }

            return .di;
        },
        std.c.S.IFIFO => .pi,
        std.c.S.IFSOCK => .so,
        std.c.S.IFBLK => .bd,
        std.c.S.IFCHR => .cd,
        else => .mi,
    };
}

fn isSet(colors: *const Colors, indicator: Indicator) bool {
    return colors.indicators.get(indicator) != null;
}

fn styleForIndicator(colors: *const Colors, indicator: Indicator) ?Style {
    const fallback: Indicator = switch (indicator) {
        .su, .sg, .ex, .mh => .fi,
        .tw, .ow, .st => .di,
        .@"or" => .ln,
        .mi => .@"or",
        else => indicator,
    };

    if (colors.indicators.get(indicator) orelse colors.indicators.get(fallback)) |style| {
        return style;
    }

    if (indicator == .fi and !colors.files_use_normal) {
        return null;
    }

    return colors.indicators.get(.no);
}

fn styleForSuffix(colors: *const Colors, name: []const u8) ?Style {
    var index = colors.suffixes.len;

    while (index > 0) {
        index -= 1;
        const suffix = colors.suffixes[index];

        if (mem.endsWith(u8, name, suffix.text)) {
            return suffix.maybe_style;
        }

        if (std.ascii.endsWithIgnoreCase(name, suffix.text) and !colors.dependsOnCase(suffix.text)) {
            return suffix.maybe_style;
        }
    }

    return null;
}

fn dependsOnCase(colors: *const Colors, text: []const u8) bool {
    var maybe_last: ?Suffix = null;
    var index = colors.suffixes.len;

    while (index > 0) {
        index -= 1;
        const suffix = colors.suffixes[index];

        if (!std.ascii.eqlIgnoreCase(suffix.text, text)) {
            continue;
        }

        const last = maybe_last orelse {
            maybe_last = suffix;
            continue;
        };

        if (colors.isLastOccurrence(index) and !std.meta.eql(last.maybe_style, suffix.maybe_style)) {
            return true;
        }
    }

    return false;
}

fn isLastOccurrence(colors: *const Colors, index: usize) bool {
    for (colors.suffixes[index + 1 ..]) |suffix| {
        if (mem.eql(u8, suffix.text, colors.suffixes[index].text)) {
            return false;
        }
    }

    return true;
}

fn parseStyle(text: []const u8) ?Style {
    if (text.len == 0 or mem.eql(u8, text, "0") or mem.eql(u8, text, "00")) {
        return null;
    }

    var validated = mem.splitScalar(u8, text, ';');

    while (validated.next()) |part| {
        _ = std.fmt.parseInt(u8, part, 10) catch return null;
    }

    var style: Style = .plain;
    var parts = mem.splitScalar(u8, text, ';');

    while (parts.next()) |part| {
        const code = std.fmt.parseInt(u8, part, 10) catch unreachable;

        switch (code) {
            0 => style.effects = .empty,
            1 => style.effects.insert(.bold),
            2 => style.effects.insert(.dimmed),
            3 => style.effects.insert(.italic),
            4 => style.effects.insert(.underline),
            5, 6 => style.effects.insert(.blink),
            7 => style.effects.insert(.reverse),
            8 => style.effects.insert(.hidden),
            9 => style.effects.insert(.strikethrough),
            22 => {
                style.effects.remove(.bold);
                style.effects.remove(.dimmed);
            },
            23 => style.effects.remove(.italic),
            24 => style.effects.remove(.underline),
            25 => style.effects.remove(.blink),
            27 => style.effects.remove(.reverse),
            28 => style.effects.remove(.hidden),
            29 => style.effects.remove(.strikethrough),
            30...37 => style.maybe_foreground = .{ .named = code },
            90...97 => style.maybe_foreground = .{ .fixed = code - 82 },
            38 => style.maybe_foreground = parseColor(&parts) orelse break,
            39 => style.maybe_foreground = null,
            40...47 => style.maybe_background = .{ .named = code - 10 },
            100...107 => style.maybe_background = .{ .fixed = code - 92 },
            48 => style.maybe_background = parseColor(&parts) orelse break,
            49 => style.maybe_background = null,
            58 => _ = parseColor(&parts) orelse break,
            else => {},
        }
    }

    return style;
}

fn parseColor(parts: *mem.SplitIterator(u8, .scalar)) ?Color {
    const kind = nextCode(parts) orelse return null;
    const first = nextCode(parts) orelse return null;

    if (kind == 5) {
        return .{ .fixed = first };
    }

    if (kind != 2) {
        return null;
    }

    const second = nextCode(parts) orelse return null;
    const third = nextCode(parts) orelse return null;
    return .{ .rgb = .{ first, second, third } };
}

fn nextCode(parts: *mem.SplitIterator(u8, .scalar)) ?u8 {
    return std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch null;
}

fn expectStyle(expected: []const u8, colors: *const Colors, name: []const u8, maybe_file: ?File) !void {
    var buffer: [64]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    if (colors.styleFor(name, maybe_file)) |style| {
        try style.start(&writer);
    }

    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "styles follow LS_COLORS" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const defaults: Colors = try .init(arena, null);
    try expectStyle("\x1b[1;34m", &defaults, "a", .{ .mode = std.c.S.IFDIR | 0o755, .link_count = 2 });
    try expectStyle("\x1b[42;30m", &defaults, "a", .{ .mode = std.c.S.IFDIR | 0o1777, .link_count = 2 });
    try expectStyle("\x1b[1;32m", &defaults, "a", .{ .mode = std.c.S.IFREG | 0o755, .link_count = 1 });
    try expectStyle("", &defaults, "a", .{ .mode = std.c.S.IFREG | 0o644, .link_count = 1 });

    const custom: Colors = try .init(arena, "*.gz=38;5;202:*.TAR=01;31:*.tar=01;35:di=0:no=33");
    const regular: File = .{ .mode = std.c.S.IFREG | 0o644, .link_count = 1 };
    try expectStyle("\x1b[38;5;202m", &custom, "a.GZ", regular);
    try expectStyle("\x1b[1;31m", &custom, "a.TAR", regular);
    try expectStyle("\x1b[1;35m", &custom, "a.tar", null);
    try expectStyle("\x1b[33m", &custom, "a.Tar", regular);
    try expectStyle("\x1b[33m", &custom, "a", .{ .mode = std.c.S.IFDIR | 0o755, .link_count = 2 });
}
