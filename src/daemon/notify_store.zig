//! Atomic persistence, partial `PUT` merging, and pure-Zig local timezone
//! resolution (RFC 8536 TZif `/etc/localtime`) for notification settings (`#102`).

const std = @import("std");
const protocol = @import("protocol");

const nw = protocol.notify;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.daemon);

/// Filename under `global_config_dir` (`~/.config/tau/notifications.json`).
pub const settings_filename: []const u8 = "notifications.json";

/// Errors returned while parsing a partial `PUT /notifications/settings` payload.
pub const PatchError = error{
    OutOfMemory,
    InvalidJson,
    InvalidField,
};

/// Timezone source used to resolve local hour (`0..23`) from a Unix timestamp (`#102`).
pub const TimezoneSource = union(enum) {
    /// Reads system timezone from `/etc/localtime` (RFC 8536 TZif on Linux & macOS).
    system,
    /// Fixed UTC offset in seconds east of UTC (e.g. `+3600` for CET, `+7200` for CEST).
    fixed_offset_sec: i32,
    /// Explicit TZif file bytes (for deterministic DST tests across any host timezone).
    tzif_bytes: []const u8,
};

/// Loads persisted `NotificationSettings` from `<global_config_dir>/notifications.json`.
/// - Missing file -> returns defaults silently.
/// - Unreadable or corrupt file -> logs a warning, returns defaults, and NEVER overwrites the file.
pub fn loadSettings(io: std.Io, gpa: Allocator, global_config_dir: ?[]const u8) nw.NotificationSettings {
    const dir_path = global_config_dir orelse return .{};
    const path = gpa.print("{s}/{s}", .{ dir_path, settings_filename }) catch return .{};
    defer gpa.free(path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            log.warn("cannot read notification settings '{s}' ({t}); using defaults", .{ path, err });
            return .{};
        },
    };
    defer gpa.free(raw);

    return mergeSettingsPatch(gpa, .{}, raw) catch |err| {
        log.warn("ignoring invalid notification settings '{s}' ({t}); using defaults without overwriting", .{ path, err });
        return .{};
    };
}

/// Atomically persists `settings` to `<global_config_dir>/notifications.json` (temp + rename).
pub fn saveSettings(
    io: std.Io,
    gpa: Allocator,
    global_config_dir: ?[]const u8,
    settings: nw.NotificationSettings,
) void {
    const dir_path = global_config_dir orelse return;
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| {
        log.warn("cannot create config dir '{s}' for notification settings: {t}", .{ dir_path, err });
        return;
    };

    const json = std.json.Stringify.valueAlloc(gpa, settings, .{ .whitespace = .indent_2 }) catch return;
    defer gpa.free(json);
    const body = gpa.print("{s}\n", .{json}) catch return;
    defer gpa.free(body);

    const dst = gpa.print("{s}/{s}", .{ dir_path, settings_filename }) catch return;
    defer gpa.free(dst);
    const ts = std.Io.Clock.awake.now(io).nanoseconds;
    const tmp = gpa.print("{s}/{s}.tmp.{d}", .{ dir_path, settings_filename, ts }) catch return;
    defer gpa.free(tmp);

    var file = std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true }) catch |err| {
        log.warn("cannot create temp notification settings '{s}': {t}", .{ tmp, err });
        return;
    };
    var wbuf: [1024]u8 = undefined;
    var wr = file.writer(io, &wbuf);
    wr.interface.writeAll(body) catch |err| {
        file.close(io);
        std.Io.Dir.cwd().deleteFile(io, tmp) catch |del_err| log.debug("tmp cleanup skipped: {t}", .{del_err});
        log.warn("cannot write notification settings '{s}': {t}", .{ tmp, err });
        return;
    };
    wr.interface.flush() catch |err| {
        file.close(io);
        std.Io.Dir.cwd().deleteFile(io, tmp) catch |del_err| log.debug("tmp cleanup skipped: {t}", .{del_err});
        log.warn("cannot flush notification settings '{s}': {t}", .{ tmp, err });
        return;
    };
    file.close(io);

    std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), dst, io) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch |del_err| log.debug("tmp cleanup skipped: {t}", .{del_err});
        log.warn("cannot atomically replace '{s}': {t}", .{ dst, err });
    };
}

/// Applies a partial JSON update onto `current` (`#102`):
/// - Missing keys keep their existing values from `current`.
/// - Explicit `null` on `quiet_start_hour` / `quiet_end_hour` clears quiet hours (`null`).
/// - Invalid JSON, non-object root, wrong field types, or hours `>= 24` return an error.
pub fn mergeSettingsPatch(
    gpa: Allocator,
    current: nw.NotificationSettings,
    json_body: []const u8,
) PatchError!nw.NotificationSettings {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, json_body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidJson;

    const obj = parsed.value.object;
    var next = current;

    if (obj.get("answer_ready")) |v| {
        if (v != .bool) return error.InvalidField;
        next.answer_ready = v.bool;
    }
    if (obj.get("approval_needed")) |v| {
        if (v != .bool) return error.InvalidField;
        next.approval_needed = v.bool;
    }
    if (obj.get("run_failed")) |v| {
        if (v != .bool) return error.InvalidField;
        next.run_failed = v.bool;
    }
    if (obj.get("agent_done")) |v| {
        if (v != .bool) return error.InvalidField;
        next.agent_done = v.bool;
    }
    if (obj.get("cron_done")) |v| {
        if (v != .bool) return error.InvalidField;
        next.cron_done = v.bool;
    }
    if (obj.get("min_duration_s")) |v| {
        if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u32)) return error.InvalidField;
        next.min_duration_s = @intCast(v.integer);
    }
    if (obj.get("quiet_start_hour")) |v| {
        next.quiet_start_hour = try parseQuietHourField(v);
    }
    if (obj.get("quiet_end_hour")) |v| {
        next.quiet_end_hour = try parseQuietHourField(v);
    }
    return next;
}

fn parseQuietHourField(v: std.json.Value) PatchError!?u8 {
    return switch (v) {
        .null => null,
        .integer => |n| if (n >= 0 and n < 24) @intCast(n) else error.InvalidField,
        else => error.InvalidField,
    };
}

/// Computes local hour (`0..23`) for `unix_sec` using `tz` (`#102`).
pub fn localHourForSource(io: std.Io, gpa: Allocator, tz: TimezoneSource, unix_sec: i64) u8 {
    const off_sec = resolveOffsetSec(io, gpa, tz, unix_sec);
    const local_sec = unix_sec + @as(i64, off_sec);
    return @intCast(@mod(@divFloor(local_sec, 3600), 24));
}

/// Computes UTC offset in seconds east of UTC for `unix_sec` under `tz`.
pub fn resolveOffsetSec(io: std.Io, gpa: Allocator, tz: TimezoneSource, unix_sec: i64) i32 {
    return switch (tz) {
        .fixed_offset_sec => |off| off,
        .tzif_bytes => |bytes| offsetFromTzif(bytes, unix_sec) orelse 0,
        .system => resolveSystemOffsetSec(io, gpa, unix_sec),
    };
}

/// Reads `/etc/localtime` (standard RFC 8536 TZif on Linux & macOS) to resolve the host's
/// local UTC offset at `unix_sec`, automatically handling DST transitions with zero libc.
fn resolveSystemOffsetSec(io: std.Io, gpa: Allocator, unix_sec: i64) i32 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, "/etc/localtime", gpa, .limited(256 * 1024)) catch return 0;
    defer gpa.free(bytes);
    return offsetFromTzif(bytes, unix_sec) orelse 0;
}

/// Pure-Zig RFC 8536 TZif (v1/v2/v3) UTC offset lookup for `unix_sec`.
/// Prefers the 64-bit v2/v3 data block when present; falls back to v1 32-bit block.
pub fn offsetFromTzif(data: []const u8, unix_sec: i64) ?i32 {
    if (data.len < 44 or !std.mem.eql(u8, data[0..4], "TZif")) return null;
    const version = data[4];

    const v1_isutcnt = std.mem.readInt(u32, data[20..24], .big);
    const v1_isstdcnt = std.mem.readInt(u32, data[24..28], .big);
    const v1_leapcnt = std.mem.readInt(u32, data[28..32], .big);
    const v1_timecnt = std.mem.readInt(u32, data[32..36], .big);
    const v1_typecnt = std.mem.readInt(u32, data[36..40], .big);
    const v1_charcnt = std.mem.readInt(u32, data[40..44], .big);

    const v1_body: usize = @as(usize, v1_timecnt) * 5 +
        @as(usize, v1_typecnt) * 6 +
        @as(usize, v1_charcnt) +
        @as(usize, v1_leapcnt) * 8 +
        @as(usize, v1_isstdcnt) +
        @as(usize, v1_isutcnt);
    const v2_off: usize = 44 + v1_body;

    if ((version == '2' or version == '3') and v2_off + 44 <= data.len and std.mem.eql(u8, data[v2_off .. v2_off + 4], "TZif")) {
        return parseTzifBlock(data[v2_off..], 8, unix_sec);
    }
    return parseTzifBlock(data, 4, unix_sec);
}

fn parseTzifBlock(blk: []const u8, comptime time_bytes: usize, unix_sec: i64) ?i32 {
    if (blk.len < 44) return null;
    const timecnt: usize = std.mem.readInt(u32, blk[32..36], .big);
    const typecnt: usize = std.mem.readInt(u32, blk[36..40], .big);
    if (typecnt == 0) return null;

    const times_off: usize = 44;
    const types_off: usize = times_off + timecnt * time_bytes;
    const ttinfo_off: usize = types_off + timecnt;
    const ttinfo_end: usize = ttinfo_off + typecnt * 6;
    if (ttinfo_end > blk.len) return null;

    var chosen_type: usize = 0;
    if (timecnt > 0) {
        const first_t = readTransition(blk, times_off, 0, time_bytes);
        if (unix_sec < first_t) {
            // Before first transition: RFC 8536 uses the first non-DST ttinfo (or 0).
            chosen_type = 0;
            for (0..typecnt) |ti| {
                if (blk[ttinfo_off + ti * 6 + 4] == 0) {
                    chosen_type = ti;
                    break;
                }
            }
        } else {
            // Binary search for greatest index `lo` with transition[lo] <= unix_sec.
            var lo: usize = 0;
            var hi: usize = timecnt;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                if (readTransition(blk, times_off, mid, time_bytes) <= unix_sec) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
            chosen_type = blk[types_off + lo];
        }
    }
    if (chosen_type >= typecnt) return null;
    const off_pos = ttinfo_off + chosen_type * 6;
    return std.mem.readInt(i32, blk[off_pos..][0..4], .big);
}

fn readTransition(blk: []const u8, times_off: usize, idx: usize, comptime time_bytes: usize) i64 {
    const pos = times_off + idx * time_bytes;
    if (time_bytes == 8) {
        return std.mem.readInt(i64, blk[pos..][0..8], .big);
    }
    return @as(i64, std.mem.readInt(i32, blk[pos..][0..4], .big));
}
