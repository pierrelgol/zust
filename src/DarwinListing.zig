const std = @import("std");
const assert = std.debug.assert;

const Entry = @import("Entry.zig");

const DarwinListing = @This();

descriptor: std.c.fd_t,
device: u64,
buffer: []align(8) u8,
measure: Entry.Measure,
reads_times: bool,
remaining_entries: usize,
offset: usize,
failed_entries: usize,

const AttributeSet = extern struct { common: u32, volume: u32, directory: u32, file: u32, fork: u32 };
const AttributeList = extern struct { bitmap_count: u16, reserved: u16, requested: AttributeSet };
const NameReference = extern struct { offset: i32, length: u32 };

const common_name = 0x00000001;
const common_object_type = 0x00000008;
const common_modified_time = 0x00000400;
const common_changed_time = 0x00000800;
const common_accessed_time = 0x00001000;
const common_flags = 0x00040000;
const common_file_id = 0x02000000;
const common_error = 0x20000000;
const common_returned_attributes = 0x80000000;
const directory_mount_status = 0x00000004;
const directory_data_length = 0x00000020;
const file_link_count = 0x00000001;
const file_allocated_size = 0x00000004;
const file_data_length = 0x00000200;

const vnode_file = 1;
const vnode_directory = 2;
const vnode_symbolic_link = 5;
const firmlink_flag = 0x00800000;
const mount_point_status = 0x00000001;

extern "c" fn getattrlistbulk(c_int, *const AttributeList, [*]u8, usize, u64) c_int;

pub fn init(
    descriptor: std.c.fd_t,
    device: u64,
    buffer: []align(8) u8,
    measure: Entry.Measure,
    reads_times: bool,
) DarwinListing {
    return .{
        .descriptor = descriptor,
        .device = device,
        .buffer = buffer,
        .measure = measure,
        .reads_times = reads_times or measure.keepsLargest(),
        .remaining_entries = 0,
        .offset = 0,
        .failed_entries = 0,
    };
}

pub fn next(listing: *DarwinListing) error{Unreadable}!?Entry {
    while (true) {
        if (listing.remaining_entries == 0) {
            const count = getattrlistbulk(listing.descriptor, &listing.request(), listing.buffer.ptr, listing.buffer.len, 0);

            if (count < 0) {
                return error.Unreadable;
            }

            if (count == 0) {
                return null;
            }

            listing.remaining_entries = @intCast(count);
            listing.offset = 0;
        }

        return listing.parseEntry() orelse {
            listing.failed_entries += 1;
            continue;
        };
    }
}

fn request(listing: *const DarwinListing) AttributeList {
    return .{
        .bitmap_count = 5,
        .reserved = 0,
        .requested = .{
            .common = listing.commonAttributes(),
            .volume = 0,
            .directory = listing.directoryAttributes(),
            .file = file_link_count | listing.sizeAttribute(),
            .fork = 0,
        },
    };
}

fn commonAttributes(listing: *const DarwinListing) u32 {
    const attributes = common_returned_attributes | common_error | common_name | common_object_type | common_flags | common_file_id;

    if (listing.reads_times) {
        return attributes | common_modified_time | common_changed_time | common_accessed_time;
    }

    return attributes;
}

fn directoryAttributes(listing: *const DarwinListing) u32 {
    if (listing.measure == .length) {
        return directory_mount_status | directory_data_length;
    }

    return directory_mount_status;
}

fn sizeAttribute(listing: *const DarwinListing) u32 {
    if (listing.measure == .length) {
        return file_data_length;
    }

    return file_allocated_size;
}

fn parseEntry(listing: *DarwinListing) ?Entry {
    assert(listing.remaining_entries > 0);

    var cursor: [*]const u8 = listing.buffer.ptr + listing.offset;
    const entry_length = take(u32, &cursor);
    const returned = take(AttributeSet, &cursor);

    listing.offset += entry_length;
    listing.remaining_entries -= 1;

    if (returned.common & common_error != 0 and take(u32, &cursor) != 0) {
        return null;
    }

    if (returned.common & common_name == 0) {
        return null;
    }

    const name_start = cursor;
    const name_reference = take(NameReference, &cursor);
    const name_bytes = name_start + @as(usize, @intCast(name_reference.offset));
    const object_type = takeReturned(u32, returned.common, common_object_type, &cursor);
    const modified_time = takeReturned(std.c.timespec, returned.common, common_modified_time, &cursor);
    const changed_time = takeReturned(std.c.timespec, returned.common, common_changed_time, &cursor);
    const accessed_time = takeReturned(std.c.timespec, returned.common, common_accessed_time, &cursor);
    const flags = takeReturned(u32, returned.common, common_flags, &cursor);
    const inode = takeReturned(u64, returned.common, common_file_id, &cursor);
    const mount_status = takeReturned(u32, returned.directory, directory_mount_status, &cursor);
    const directory_length = takeReturned(u64, returned.directory, directory_data_length, &cursor);
    const link_count = takeReturned(u32, returned.file, file_link_count, &cursor);
    const file_size = takeReturned(u64, returned.file, listing.sizeAttribute(), &cursor);
    const size = file_size + directory_length;
    const has_length = returned.directory & directory_data_length != 0 or returned.file & file_data_length != 0;
    const lacks_length = listing.measure == .length and !has_length;
    const is_redirected = flags & firmlink_flag != 0 or mount_status & mount_point_status != 0;
    const may_be_capped = listing.measure == .allocated and size >= Entry.minimum_capped_size;

    const kind: Entry.Kind = switch (object_type) {
        vnode_file => .file,
        vnode_directory => .directory,
        vnode_symbolic_link => .symbolic_link,
        else => .other,
    };

    const times: Entry.Times = .{
        .accessed = accessed_time.sec,
        .changed = changed_time.sec,
        .modified = modified_time.sec,
    };

    return .{
        .name = name_bytes[0 .. name_reference.length - 1 :0],
        .kind = kind,
        .is_incomplete = is_redirected or may_be_capped or lacks_length,
        .inode = inode,
        .device = listing.device,
        .link_count = link_count,
        .size = listing.measure.pick(kind, size, times),
        .times = times,
    };
}

fn takeReturned(comptime T: type, returned: u32, attribute: u32, cursor: *[*]const u8) T {
    if (returned & attribute == 0) {
        return std.mem.zeroes(T);
    }

    return take(T, cursor);
}

fn take(comptime T: type, cursor: *[*]const u8) T {
    const value: *align(1) const T = @ptrCast(cursor.*);
    cursor.* += @sizeOf(T);
    return value.*;
}
