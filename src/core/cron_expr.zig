//! Pure-Zig standard 5-field cron expression parser and next-run UTC calculator
//! (`min hour dom month dow`) with zero external dependencies (`#29`).

const std = @import("std");

/// Errors returned while parsing a 5-field cron expression.
pub const ParseError = error{
    InvalidFieldCount,
    InvalidFieldValue,
    InvalidStep,
    InvalidRange,
};

/// Compiled bitset representation of a 5-field cron schedule (`min hour dom month dow`).
pub const CronExpr = struct {
    /// Minutes 0..59 (bit `m`).
    minutes: u64 = 0,
    /// Hours 0..23 (bit `h`).
    hours: u32 = 0,
    /// Day-of-month 1..31 (bit `d`).
    dom: u32 = 0,
    /// Month 1..12 (bit `m`).
    months: u16 = 0,
    /// Day-of-week 0..6 (`0 = Sunday`, `7` normalized to `0`).
    dow: u8 = 0,
    /// True when `dom` was explicitly restricted (not `*`).
    dom_restricted: bool = false,
    /// True when `dow` was explicitly restricted (not `*`).
    dow_restricted: bool = false,

    /// Parses a standard 5-field cron expression (e.g. `"*/5 * * * *"`, `"0 9 * * 1-5"`).
    pub fn parse(raw: []const u8) ParseError!CronExpr {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        const f_min = it.next() orelse return error.InvalidFieldCount;
        const f_hr = it.next() orelse return error.InvalidFieldCount;
        const f_dom = it.next() orelse return error.InvalidFieldCount;
        const f_mon = it.next() orelse return error.InvalidFieldCount;
        const f_dow = it.next() orelse return error.InvalidFieldCount;
        if (it.next() != null) return error.InvalidFieldCount;

        const min_mask = try parseField(u64, f_min, 0, 59, false);
        const hr_mask = try parseField(u32, f_hr, 0, 23, false);
        const dom_mask = try parseField(u32, f_dom, 1, 31, false);
        const mon_mask = try parseField(u16, f_mon, 1, 12, false);
        const dow_mask = try parseField(u8, f_dow, 0, 6, true);

        return .{
            .minutes = min_mask,
            .hours = hr_mask,
            .dom = dom_mask,
            .months = mon_mask,
            .dow = dow_mask,
            .dom_restricted = !std.mem.eql(u8, f_dom, "*"),
            .dow_restricted = !std.mem.eql(u8, f_dow, "*"),
        };
    }

    /// Returns `true` when the UTC date-time components match this schedule.
    pub fn matchesUtc(self: CronExpr, month: u4, day: u5, dow: u3, hour: u5, minute: u6) bool {
        if ((self.minutes & (@as(u64, 1) << minute)) == 0) return false;
        if ((self.hours & (@as(u32, 1) << hour)) == 0) return false;
        if ((self.months & (@as(u16, 1) << month)) == 0) return false;

        const dom_ok = (self.dom & (@as(u32, 1) << day)) != 0;
        const dow_ok = (self.dow & (@as(u8, 1) << dow)) != 0;
        if (self.dom_restricted and self.dow_restricted) {
            return dom_ok or dow_ok;
        }
        return dom_ok and dow_ok;
    }

    /// Computes the next Unix timestamp (UTC seconds) strictly after `after_unix_sec`,
    /// bounded to a 1-year lookahead (`527040` minutes) so invalid dates like Feb 31 never hang.
    pub fn nextAfter(self: CronExpr, after_unix_sec: i64) ?i64 {
        const base: i64 = @max(after_unix_sec, 0);
        // Advance to the start of the next whole minute strictly after `base`.
        var candidate: u64 = @intCast(@divFloor(base, 60) * 60 + 60);
        const max_steps: usize = 366 * 24 * 60;
        var steps: usize = 0;
        while (steps < max_steps) : (steps += 1) {
            const es = std.time.epoch.EpochSeconds{ .secs = candidate };
            const ed = es.getEpochDay();
            const yd = ed.calculateYearDay();
            const md = yd.calculateMonthDay();
            const ds = es.getDaySeconds();

            const month: u4 = md.month.numeric();
            const day: u5 = @intCast(md.day_index + 1);
            // 1970-01-01 was Thursday (dow = 4).
            const dow: u3 = @intCast((ed.day + 4) % 7);
            const hour: u5 = @intCast(ds.getHoursIntoDay());
            const minute: u6 = @intCast(ds.getMinutesIntoHour());

            if (self.matchesUtc(month, day, dow, hour, minute)) {
                return @intCast(candidate);
            }
            // Fast-skip whole hours when hour/day/month do not match.
            if ((self.months & (@as(u16, 1) << month)) == 0 or
                (self.hours & (@as(u32, 1) << hour)) == 0)
            {
                const rem_mins: u64 = 60 - @as(u64, minute);
                candidate += rem_mins * 60;
                steps += @intCast(rem_mins - 1);
            } else {
                candidate += 60;
            }
        }
        return null;
    }
};

fn parseField(T: type, raw: []const u8, min_val: u8, max_val: u8, allow_seven_as_zero: bool) ParseError!T {
    var mask: T = 0;
    var items = std.mem.splitScalar(u8, raw, ',');
    while (items.next()) |part| {
        if (part.len == 0) return error.InvalidFieldValue;
        var step: u8 = 1;
        var range_str = part;
        if (std.mem.findScalar(u8, part, '/')) |slash| {
            range_str = part[0..slash];
            const step_str = part[slash + 1 ..];
            step = std.fmt.parseInt(u8, step_str, 10) catch return error.InvalidStep;
            if (step == 0) return error.InvalidStep;
        }
        var lo: u8 = min_val;
        var hi: u8 = max_val;
        if (std.mem.eql(u8, range_str, "*")) {
            lo = min_val;
            hi = max_val;
        } else if (std.mem.findScalar(u8, range_str, '-')) |dash| {
            lo = try parseAtom(range_str[0..dash], min_val, max_val, allow_seven_as_zero);
            hi = try parseAtom(range_str[dash + 1 ..], min_val, max_val, allow_seven_as_zero);
            if (lo > hi) return error.InvalidRange;
        } else {
            lo = try parseAtom(range_str, min_val, max_val, allow_seven_as_zero);
            hi = if (std.mem.findScalar(u8, part, '/') != null) max_val else lo;
        }

        var v: u16 = lo;
        while (v <= hi) : (v += step) {
            const bit: std.math.Log2Int(T) = @intCast(if (allow_seven_as_zero and v == 7) 0 else v);
            mask |= (@as(T, 1) << bit);
        }
    }
    if (mask == 0) return error.InvalidFieldValue;
    return mask;
}

fn parseAtom(s: []const u8, min_val: u8, max_val: u8, allow_seven_as_zero: bool) ParseError!u8 {
    const raw = std.fmt.parseInt(u8, s, 10) catch return error.InvalidFieldValue;
    const v: u8 = if (allow_seven_as_zero and raw == 7) 0 else raw;
    if (v < min_val or v > max_val) return error.InvalidFieldValue;
    return v;
}

test "CronExpr parses */5, ranges, lists, and computes exact next UTC timestamps" {
    const e1 = try CronExpr.parse("*/5 * * * *");
    // 1970-01-01 00:01:30 -> next is 00:05:00 (300)
    try std.testing.expectEqual(@as(?i64, 300), e1.nextAfter(90));
    // 1970-01-01 00:05:00 -> strictly after -> 00:10:00 (600)
    try std.testing.expectEqual(@as(?i64, 600), e1.nextAfter(300));

    const e2 = try CronExpr.parse("30 14 * * 1-5");
    // 1970-01-01 was Thursday (dow=4). 14:30 UTC = 14*3600 + 30*60 = 52200
    try std.testing.expectEqual(@as(?i64, 52200), e2.nextAfter(0));

    const e3 = try CronExpr.parse("0 0 1 1 *");
    // Next Jan 1 00:00 UTC after 1970-01-01 00:00:00 is 1971-01-01 00:00:00 (365 * 86400 = 31536000)
    try std.testing.expectEqual(@as(?i64, 31536000), e3.nextAfter(0));

    try std.testing.expectError(error.InvalidFieldCount, CronExpr.parse("* * *"));
    try std.testing.expectError(error.InvalidStep, CronExpr.parse("*/0 * * * *"));
    try std.testing.expectError(error.InvalidRange, CronExpr.parse("10-5 * * * *"));
}
