const std = @import("std");
const mem = std.mem;
const Io = std.Io;

const Args = @import("Args.zig");

const maximum_text_size = 1 << 30;

pub fn readText(arena: mem.Allocator, io: Io, path: []const u8) ![]const u8 {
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
    return reader.interface.allocRemaining(arena, .limited(maximum_text_size)) catch |err| {
        if (err == error.ReadFailed) {
            return reader.err orelse err;
        }

        return err;
    };
}

pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "No such file or directory (os error 2)",
        error.AccessDenied => "Permission denied (os error 13)",
        error.IsDir => "Is a directory (os error 21)",
        else => @errorName(err),
    };
}

pub fn readPaths(arena: mem.Allocator, io: Io, source: []const u8, separator: u8) ![][]const u8 {
    const text = try readText(arena, io, source);

    if (!std.unicode.utf8ValidateSlice(text)) {
        return error.InvalidUtf8;
    }

    const has_paths = text.len > 0 and (separator != 0 or mem.findNone(u8, text, "\x00") != null);

    if (!has_paths and mem.eql(u8, source, "-")) {
        return error.EndOfStream;
    }

    if (separator == '\n') {
        return splitLines(arena, text);
    }

    var given: Args.StringList = .empty;
    var parts = mem.splitScalar(u8, text, separator);

    while (parts.next()) |part| {
        try given.append(arena, part);
    }

    return given.items;
}

pub fn splitLines(arena: mem.Allocator, text: []const u8) ![][]const u8 {
    var split: Args.StringList = .empty;

    if (text.len == 0) {
        return split.items;
    }

    var lines = mem.splitScalar(u8, mem.cutSuffix(u8, text, "\n") orelse text, '\n');

    while (lines.next()) |line| {
        try split.append(arena, mem.cutSuffix(u8, line, "\r") orelse line);
    }

    return split.items;
}

test "lines end with an optional carriage return" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "", "b" }), try splitLines(arena, "a\r\n\nb\n"));
    try std.testing.expectEqual(0, (try splitLines(arena, "")).len);
}
