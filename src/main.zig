const std = @import("std");
const mem = std.mem;
const heap = std.heap;
const process = std.process;
const Io = std.Io;
const Args = @import("Args.zig");

const log = std.log.scoped(.main);

pub fn main(init: process.Init.Minimal) !void {
    var safe_allocator: heap.SafeAllocator = .init(std.heap.smp_allocator, .{});
    defer _ = safe_allocator.deinit();

    var arena_allocator: heap.ArenaAllocator = .init(safe_allocator.allocator());
    defer arena_allocator.deinit();

    const gpa = safe_allocator.allocator();
    const arena = arena_allocator.allocator();

    var it: process.Args.Iterator = init.args.iterateAllocator(gpa) catch |err| {
        return log.err("Fatal {t}", .{err});
    };
    defer it.deinit();

    const args = try Args.init(arena, &it);
    _ = args;
}

test {
    _ = Args;
}
