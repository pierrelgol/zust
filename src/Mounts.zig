const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Io = std.Io;

const Entry = @import("Entry.zig");
const Root = @import("Root.zig");
const Scanner = @import("Scanner.zig");
const paths = @import("paths.zig");

const Mounts = @This();

repeated_devices: Scanner.DeviceSet,
repeats_subvolumes: bool,
serial_devices: Scanner.DeviceSet,
blockless_devices: Scanner.DeviceSet,
process_devices: Scanner.DeviceSet,

pub const empty: Mounts = .{
    .repeated_devices = .empty,
    .repeats_subvolumes = false,
    .serial_devices = .empty,
    .blockless_devices = .empty,
    .process_devices = .empty,
};

const Mount = struct {
    device: u64,
    root: []const u8,
    point: []const u8,
    kind: Kind,

    fn isBlockless(mount: Mount) bool {
        return mount.kind == .blockless or mount.kind == .process;
    }

    fn isBefore(_: void, left: Mount, right: Mount) bool {
        if (left.device != right.device) {
            return left.device < right.device;
        }

        return paths.order(left.root, right.root) == .lt;
    }
};

const Kind = enum { ordinary, subvolume, serial, blockless, process };

const kinds: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "squashfs", .serial },
    .{ "btrfs", .subvolume },
    .{ "autofs", .blockless },
    .{ "binfmt_misc", .blockless },
    .{ "cgroup2", .blockless },
    .{ "configfs", .blockless },
    .{ "debugfs", .blockless },
    .{ "proc", .process },
    .{ "securityfs", .blockless },
    .{ "sysfs", .blockless },
    .{ "tracefs", .blockless },
});

pub fn read(arena: mem.Allocator, io: Io, roots: []const Root) !Mounts {
    if (builtin.os.tag != .linux) {
        return .empty;
    }

    const table = readTable(arena, io) catch |err| {
        std.log.scoped(.zust).warn("cannot read /proc/self/mountinfo ({t}), bind mounts may be counted twice", .{err});
        return .empty;
    };

    return classify(arena, try parseTable(arena, table), roots);
}

fn readTable(arena: mem.Allocator, io: Io) ![]const u8 {
    const table = try Io.Dir.cwd().openFile(io, "/proc/self/mountinfo", .{});
    defer table.close(io);

    var buffer: [4096]u8 = undefined;
    var reader = table.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(arena, .limited(16 * 1024 * 1024));
}

fn parseTable(arena: mem.Allocator, table: []const u8) ![]Mount {
    var mounts: std.ArrayList(Mount) = .empty;
    var lines = mem.tokenizeScalar(u8, table, '\n');

    while (lines.next()) |line| {
        var fields = mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next();
        _ = fields.next();
        const device = parseDevice(fields.next() orelse continue) orelse continue;
        const root = fields.next() orelse continue;
        const point = fields.next() orelse continue;
        _, const source = mem.cut(u8, line, " - ") orelse continue;
        const filesystem, _ = mem.cutScalar(u8, source, ' ') orelse continue;

        try mounts.append(arena, .{
            .device = device,
            .root = try decodeOctalEscapes(arena, root),
            .point = try decodeOctalEscapes(arena, point),
            .kind = kinds.get(filesystem) orelse .ordinary,
        });
    }

    return mounts.items;
}

fn parseDevice(text: []const u8) ?u64 {
    const major_text, const minor_text = mem.cutScalar(u8, text, ':') orelse return null;
    const major = std.fmt.parseInt(u32, major_text, 10) catch return null;
    const minor = std.fmt.parseInt(u32, minor_text, 10) catch return null;
    return Entry.linuxDevice(major, minor);
}

fn decodeOctalEscapes(arena: mem.Allocator, escaped: []const u8) ![]const u8 {
    var decoded: std.ArrayList(u8) = .empty;
    var index: usize = 0;

    while (index < escaped.len) {
        if (escaped[index] == '\\' and index + 4 <= escaped.len) {
            try decoded.append(arena, std.fmt.parseInt(u8, escaped[index + 1 ..][0..3], 8) catch return escaped);
            index += 4;
        } else {
            try decoded.append(arena, escaped[index]);
            index += 1;
        }
    }

    return decoded.items;
}

pub fn isRepeated(mounts: *const Mounts, device: u64) bool {
    return mounts.repeats_subvolumes or mounts.repeated_devices.contains(device);
}

fn classify(arena: mem.Allocator, mounts: []Mount, roots: []const Root) !Mounts {
    var classified: Mounts = .empty;
    classified.blockless_devices = try findBlocklessDevices(arena, mounts);

    for (mounts) |mount| {
        if (mount.kind == .serial) {
            try classified.serial_devices.put(arena, mount.device, {});
        }

        if (mount.kind == .process) {
            try classified.process_devices.put(arena, mount.device, {});
        }
    }

    try classified.findRepeated(arena, mounts, roots);
    return classified;
}

fn findRepeated(classified: *Mounts, arena: mem.Allocator, mounts: []Mount, roots: []const Root) !void {
    mem.sort(Mount, mounts, {}, Mount.isBefore);
    var maybe_outer: ?Mount = null;

    for (mounts) |mount| {
        if (!Root.isReached(roots, mount.point)) {
            continue;
        }

        const outer = maybe_outer orelse mount;
        const is_inside = maybe_outer != null and outer.device == mount.device and paths.contains(outer.root, mount.root);

        if (!is_inside) {
            maybe_outer = mount;
            continue;
        }

        try classified.repeated_devices.put(arena, mount.device, {});
        classified.repeats_subvolumes = classified.repeats_subvolumes or mount.kind == .subvolume;
    }
}

fn findBlocklessDevices(arena: mem.Allocator, mounts: []const Mount) !Scanner.DeviceSet {
    var devices: Scanner.DeviceSet = .empty;
    var device_by_point: std.StringHashMapUnmanaged(u64) = .empty;

    for (mounts) |mount| {
        if (mount.isBlockless()) {
            try devices.put(arena, mount.device, {});
            try device_by_point.put(arena, mount.point, mount.device);
        }
    }

    for (mounts) |mount| {
        if (mount.isBlockless()) {
            continue;
        }

        var path = mount.point;

        while (std.fs.path.dirname(path)) |parent| {
            if (device_by_point.get(parent)) |device| {
                _ = devices.remove(device);
            }

            path = parent;
        }
    }

    return devices;
}

test "only mounts that show the same directories are repeated" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const home: Root = .{ .entry = undefined, .real_path = "/home" };
    const spaced: Root = .{ .entry = undefined, .real_path = "/home/a b" };
    const everything: Root = .{ .entry = undefined, .real_path = "/" };

    const original: Root = .{ .entry = undefined, .real_path = "/srv/a" };
    const inside_bound: Root = .{ .entry = undefined, .real_path = "/home/bound/a" };

    const plain = "1 0 8:1 / / rw - ext4 a rw\n2 1 8:2 / /home/disk rw - ext4 b rw\n";
    const bound = plain ++ "3 1 8:1 /srv /home/bound rw - ext4 a rw\n";
    const escaped = "1 0 8:1 /srv /home/a\\040b rw - ext4 a rw\n2 1 8:1 / / rw - ext4 a rw\n";
    const subvolumes = "1 0 0:30 /@ / rw - btrfs a rw\n2 1 0:30 /@home /home rw - btrfs a rw\n";
    const nested_subvolumes = subvolumes ++ "3 1 0:30 / /mnt rw - btrfs a rw\n";

    try std.testing.expectEqual(0, (try classify(arena, try parseTable(arena, plain), &.{home})).repeated_devices.count());
    try std.testing.expectEqual(1, (try classify(arena, try parseTable(arena, bound), &.{home})).repeated_devices.count());
    try std.testing.expectEqual(1, (try classify(arena, try parseTable(arena, bound), &.{ inside_bound, original })).repeated_devices.count());
    try std.testing.expectEqual(0, (try classify(arena, try parseTable(arena, bound), &.{original})).repeated_devices.count());
    try std.testing.expectEqual(1, (try classify(arena, try parseTable(arena, escaped), &.{spaced})).repeated_devices.count());
    try std.testing.expect(!(try classify(arena, try parseTable(arena, subvolumes), &.{everything})).isRepeated(1));
    try std.testing.expect((try classify(arena, try parseTable(arena, nested_subvolumes), &.{everything})).isRepeated(1));
    try std.testing.expectEqualStrings("\\x", try decodeOctalEscapes(arena, "\\x"));
}

test "a blockless device is kept only when nothing else is mounted below it" {
    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const table =
        "1 0 8:1 / / rw - ext4 a rw\n" ++
        "2 1 0:5 / /proc rw shared:1 - proc proc rw\n" ++
        "3 2 0:6 / /proc/sys/misc rw - autofs a rw\n" ++
        "4 1 0:7 / /sys rw - sysfs s rw\n" ++
        "5 4 0:8 / /sys/fs/cgroup rw - cgroup2 c rw\n" ++
        "6 5 0:9 / /sys/fs/cgroup/a/disk rw - tmpfs t rw\n" ++
        "7 1 7:1 / /snap/a/1 ro - squashfs q ro\n";

    const mounts = try classify(arena, try parseTable(arena, table), &.{});
    try std.testing.expectEqual(2, mounts.blockless_devices.count());
    try std.testing.expect(mounts.blockless_devices.contains(Entry.linuxDevice(0, 5)));
    try std.testing.expect(mounts.blockless_devices.contains(Entry.linuxDevice(0, 6)));
    try std.testing.expectEqual(1, mounts.process_devices.count());
    try std.testing.expect(mounts.process_devices.contains(Entry.linuxDevice(0, 5)));
    try std.testing.expectEqual(1, mounts.serial_devices.count());
    try std.testing.expect(mounts.serial_devices.contains(Entry.linuxDevice(7, 1)));
}

test "the mount table is read on Linux" {
    if (builtin.os.tag != .linux) {
        return error.SkipZigTest;
    }

    var arena_allocator: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_allocator.deinit();

    const arena = arena_allocator.allocator();
    const mounts = try parseTable(arena, try readTable(arena, std.testing.io));
    try std.testing.expect(mounts.len > 0);
}
