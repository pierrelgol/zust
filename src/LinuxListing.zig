const std = @import("std");
const linux = std.os.linux;

const Entry = @import("Entry.zig");

const LinuxListing = @This();

descriptor: std.c.fd_t,
device: u64,
buffer: []align(8) u8,
measure: Entry.Measure,
filled: usize,
offset: usize,
failed_entries: usize,
is_part: bool,

const minimum_split_size = 16 * 1024;
const unknown_link_count = 2;
const name_offset = @offsetOf(linux.dirent64, "name");

pub fn init(descriptor: std.c.fd_t, device: u64, buffer: []align(8) u8, measure: Entry.Measure, _: bool) LinuxListing {
    return .{
        .descriptor = descriptor,
        .device = device,
        .buffer = buffer,
        .measure = measure,
        .filled = 0,
        .offset = 0,
        .failed_entries = 0,
        .is_part = false,
    };
}

pub fn initPart(descriptor: std.c.fd_t, device: u64, records: []align(8) u8, measure: Entry.Measure) LinuxListing {
    var listing: LinuxListing = .init(descriptor, device, records, measure, false);
    listing.filled = records.len;
    listing.is_part = true;
    return listing;
}

pub fn takeHalf(listing: *LinuxListing) []align(8) const u8 {
    const remaining = listing.filled - listing.offset;

    if (remaining < minimum_split_size) {
        return &.{};
    }

    const middle = listing.offset + remaining / 2;
    var split = listing.offset;

    while (split < middle) {
        const record: *const linux.dirent64 = @ptrCast(@alignCast(listing.buffer.ptr + split));
        split += record.reclen;
    }

    const half: []align(8) const u8 = @alignCast(listing.buffer[split..listing.filled]);
    listing.filled = split;
    return half;
}

pub fn next(listing: *LinuxListing) error{Unreadable}!?Entry {
    while (true) {
        if (listing.offset == listing.filled) {
            if (listing.is_part) {
                return null;
            }

            const result = linux.getdents64(listing.descriptor, listing.buffer.ptr, @intCast(listing.buffer.len));

            if (linux.errno(result) != .SUCCESS) {
                std.c._errno().* = @backingInt(linux.errno(result));
                return error.Unreadable;
            }

            if (result == 0) {
                return null;
            }

            listing.filled = result;
            listing.offset = 0;
        }

        const record: *const linux.dirent64 = @ptrCast(@alignCast(listing.buffer.ptr + listing.offset));
        const name_start: [*:0]const u8 = @ptrCast(listing.buffer.ptr + listing.offset + name_offset);
        const name = std.mem.span(name_start);
        listing.offset += record.reclen;

        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
            continue;
        }

        return Entry.read(listing.descriptor, name, false, listing.measure) catch |err| {
            if (err == error.Unreadable and listing.measure.isCount() and record.type != linux.DT.DIR) {
                return listing.countUnreadable(record, name);
            }

            if (err == error.Unreadable) {
                listing.failed_entries += 1;
            }

            continue;
        };
    }
}

fn countUnreadable(listing: *const LinuxListing, record: *const linux.dirent64, name: [:0]const u8) Entry {
    const kind = kindFromType(record.type);

    return .{
        .name = name,
        .kind = kind,
        .is_incomplete = false,
        .inode = record.ino,
        .device = listing.device,
        .link_count = unknown_link_count,
        .size = @intFromBool(kind == .file),
        .times = .zero,
    };
}

fn kindFromType(record_type: u8) Entry.Kind {
    return switch (record_type) {
        linux.DT.REG => .file,
        linux.DT.LNK => .symbolic_link,
        else => .other,
    };
}
