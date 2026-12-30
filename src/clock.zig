const std = @import("std");
const mem = std.mem;

const CalendarTime = extern struct {
    second: c_int,
    minute: c_int,
    hour: c_int,
    day: c_int,
    month: c_int,
    year: c_int,
    week_day: c_int,
    year_day: c_int,
    is_daylight_saving: c_int,
    utc_offset: c_long,
    zone_name: ?[*:0]const u8,
};

pub const day_seconds = 24 * 60 * 60;
pub const text_width = 19;

const first_year = 1900;

extern "c" fn time(?*std.c.time_t) std.c.time_t;
extern "c" fn localtime_r(*const std.c.time_t, *CalendarTime) ?*CalendarTime;
extern "c" fn mktime(*CalendarTime) std.c.time_t;

pub fn midnight() i64 {
    const now = time(null);
    var calendar_time: CalendarTime = undefined;
    _ = localtime_r(&now, &calendar_time) orelse return now;

    calendar_time.second = 0;
    calendar_time.minute = 0;
    calendar_time.hour = 0;
    calendar_time.is_daylight_saving = -1;
    return mktime(&calendar_time);
}

pub fn format(buffer: []u8, seconds: u64) ![]const u8 {
    const timestamp = std.math.cast(std.c.time_t, seconds) orelse 0;
    var calendar_time: CalendarTime = undefined;
    _ = localtime_r(&timestamp, &calendar_time) orelse return error.InvalidTime;

    return mem.print(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        @as(u64, @intCast(@as(i64, calendar_time.year) + first_year)),
        @as(u32, @intCast(calendar_time.month + 1)),
        @as(u32, @intCast(calendar_time.day)),
        @as(u32, @intCast(calendar_time.hour)),
        @as(u32, @intCast(calendar_time.minute)),
        @as(u32, @intCast(calendar_time.second)),
    });
}

test "midnight starts the current day" {
    var buffer: [32]u8 = undefined;
    const text = try format(&buffer, @intCast(midnight()));
    try std.testing.expectEqual(text_width, text.len);
    try std.testing.expectEqualStrings("T00:00:00", text[10..]);
    try std.testing.expect(time(null) - midnight() < 2 * day_seconds);
}
