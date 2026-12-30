const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const Entry = @This();

name: [:0]const u8,
kind: Kind,
is_incomplete: bool,
inode: u64,
device: u64,
link_count: u32,
size: u64,
times: Times,

pub const Kind = enum { directory, symbolic_link, file, other };

pub const Times = struct {
    accessed: i64,
    changed: i64,
    modified: i64,

    pub const zero: Times = .{ .accessed = 0, .changed = 0, .modified = 0 };
};

pub const Measure = enum {
    allocated,
    length,
    count,
    largest_count,
    accessed,
    changed,
    modified,

    pub fn isCount(measure: Measure) bool {
        return measure == .count or measure == .largest_count;
    }

    pub fn keepsLargest(measure: Measure) bool {
        return switch (measure) {
            .allocated, .length, .count => false,
            .largest_count, .accessed, .changed, .modified => true,
        };
    }

    pub fn combine(measure: Measure, left: u64, right: u64) u64 {
        if (measure.keepsLargest()) {
            return @max(left, right);
        }

        return left +% right;
    }

    pub fn pick(measure: Measure, kind: Kind, size: u64, times: Times) u64 {
        return switch (measure) {
            .allocated, .length => size,
            .count, .largest_count => @intFromBool(kind == .file),
            .accessed => @abs(times.accessed),
            .changed => @abs(times.changed),
            .modified => @abs(times.modified),
        };
    }
};

const block_size = 512;
const preallocated_block_count = 65536;
pub const minimum_capped_size = block_size * preallocated_block_count;

pub const ReadError = error{ NotFound, Unreadable };

const Status = struct {
    mode: u32,
    inode: u64,
    device: u64,
    link_count: u32,
    length: u64,
    block_count: u64,
    preferred_size: u64,
    times: Times,
};

pub fn read(directory: std.c.fd_t, name: [:0]const u8, follows_links: bool, measure: Measure) ReadError!Entry {
    const status = try readStatus(directory, name, follows_links);
    const kind = kindFromMode(status.mode);

    return .{
        .name = name,
        .kind = kind,
        .is_incomplete = false,
        .inode = status.inode,
        .device = status.device,
        .link_count = status.link_count,
        .size = measure.pick(kind, pickSize(status, measure), status.times),
        .times = status.times,
    };
}

pub fn readStatus(directory: std.c.fd_t, name: [:0]const u8, follows_links: bool) ReadError!Status {
    return switch (builtin.os.tag) {
        .linux => readLinuxStatus(directory, name, follows_links),
        else => readDarwinStatus(directory, name, follows_links),
    };
}

fn readLinuxStatus(directory: std.c.fd_t, name: [:0]const u8, follows_links: bool) ReadError!Status {
    var status: linux.Statx = undefined;
    const flags = linux.AT.NO_AUTOMOUNT | linkFlag(follows_links);
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .NLINK = true,
        .INO = true,
        .SIZE = true,
        .BLOCKS = true,
        .ATIME = true,
        .CTIME = true,
        .MTIME = true,
    };

    switch (linux.errno(linux.statx(directory, name, flags, mask, &status))) {
        .SUCCESS => {},
        .NOENT => return error.NotFound,
        else => return error.Unreadable,
    }

    return .{
        .mode = status.mode,
        .inode = status.ino,
        .device = linuxDevice(status.dev_major, status.dev_minor),
        .link_count = status.nlink,
        .length = status.size,
        .block_count = status.blocks,
        .preferred_size = status.blksize,
        .times = .{
            .accessed = status.atime.sec,
            .changed = status.ctime.sec,
            .modified = status.mtime.sec,
        },
    };
}

fn readDarwinStatus(directory: std.c.fd_t, name: [:0]const u8, follows_links: bool) ReadError!Status {
    var status: std.c.Stat = undefined;

    if (std.c.fstatat(directory, name, &status, linkFlag(follows_links)) != 0) {
        if (std.c._errno().* == @backingInt(std.c.E.NOENT)) {
            return error.NotFound;
        }

        return error.Unreadable;
    }

    return .{
        .mode = status.mode,
        .inode = status.ino,
        .device = @as(u32, @bitCast(status.dev)),
        .link_count = status.nlink,
        .length = @intCast(status.size),
        .block_count = @intCast(status.blocks),
        .preferred_size = @intCast(status.blksize),
        .times = .{
            .accessed = status.atime().sec,
            .changed = status.ctime().sec,
            .modified = status.mtime().sec,
        },
    };
}

pub fn linuxDevice(major: u32, minor: u32) u64 {
    return @as(u64, major) << 32 | minor;
}

fn linkFlag(follows_links: bool) u32 {
    if (follows_links) {
        return 0;
    }

    return std.c.AT.SYMLINK_NOFOLLOW;
}

fn kindFromMode(mode: u32) Kind {
    return switch (mode & std.c.S.IFMT) {
        std.c.S.IFDIR => .directory,
        std.c.S.IFLNK => .symbolic_link,
        std.c.S.IFREG => .file,
        else => .other,
    };
}

fn pickSize(status: Status, measure: Measure) u64 {
    if (measure == .length) {
        return status.length;
    }

    const allocated_size = status.block_count * block_size;

    if (status.preferred_size == 0) {
        return allocated_size;
    }

    const expected_block_count = std.math.divCeil(u64, status.length, status.preferred_size) catch unreachable;
    const rounded_size = expected_block_count *| status.preferred_size;

    if (allocated_size > rounded_size +| status.preferred_size * preallocated_block_count) {
        return rounded_size;
    }

    return allocated_size;
}

fn sizeForTest(length: u64, block_count: u64, measure: Measure) u64 {
    return pickSize(.{
        .mode = 0,
        .inode = 0,
        .device = 0,
        .link_count = 1,
        .length = length,
        .block_count = block_count,
        .preferred_size = 4096,
        .times = .zero,
    }, measure);
}

test "only large preallocations are left out of the size" {
    const preallocated_size = 4096 * preallocated_block_count;

    try std.testing.expectEqual(4096 + preallocated_size, sizeForTest(1, preallocated_size / block_size + 8, .allocated));
    try std.testing.expectEqual(4096, sizeForTest(1, preallocated_size / block_size + 9, .allocated));
    try std.testing.expectEqual(1, sizeForTest(1, preallocated_size, .length));
}
