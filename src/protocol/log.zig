//! Zero-allocation scoped logging runtime for `tau`.
//!
//! Provides:
//! - Runtime level + per-scope filtering parsed from `TAU_LOG` or `--log-level`
//!   (e.g. `TAU_LOG=warn,voice=debug,daemon=info`).
//! - Stack-buffered `[1024]u8` formatting (`HH:MM:SS.mmm [LVL][scope] ...`) with
//!   zero heap allocations.
//! - Switchable TUI-safe sink (`enterTuiMode` / `leaveTuiMode`) that routes logs
//!   to a log file and/or fixed in-memory ring buffer so zero stray bytes hit
//!   `stderr` while raw-mode full-screen TUI is active.

const std = @import("std");
const builtin = @import("builtin");

/// Maximum number of per-scope override directives supported in a filter spec.
pub const max_scope_rules: usize = 16;

/// Maximum length of a single scope name stored in a filter rule.
pub const max_scope_name_len: usize = 24;

/// Number of recent log lines retained in the static TUI ring buffer.
pub const ring_capacity: usize = 32;

/// Maximum bytes retained per ring buffer line.
pub const ring_line_max: usize = 192;

/// Optional level threshold (`null` disables logging completely for that scope/default).
pub const LevelFilter = enum(u8) {
    off = 0,
    err = 1,
    warn = 2,
    info = 3,
    debug = 4,

    /// Parses a case-insensitive level name (`off`, `none`, `err`, `error`, `warn`, `warning`, `info`, `debug`).
    pub fn parse(raw: []const u8) ?LevelFilter {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(s, "off") or std.ascii.eqlIgnoreCase(s, "none")) return .off;
        if (std.ascii.eqlIgnoreCase(s, "err") or std.ascii.eqlIgnoreCase(s, "error")) return .err;
        if (std.ascii.eqlIgnoreCase(s, "warn") or std.ascii.eqlIgnoreCase(s, "warning")) return .warn;
        if (std.ascii.eqlIgnoreCase(s, "info")) return .info;
        if (std.ascii.eqlIgnoreCase(s, "debug")) return .debug;
        return null;
    }

    /// Returns `true` when `level` passes this threshold.
    pub fn allows(self: LevelFilter, level: std.log.Level) bool {
        const rank: u8 = switch (level) {
            .err => 1,
            .warn => 2,
            .info => 3,
            .debug => 4,
        };
        return rank <= @backingInt(self);
    }
};

/// Single per-scope override rule (e.g. `voice=debug`).
pub const ScopeRule = struct {
    name_buf: [max_scope_name_len]u8 = undefined,
    name_len: u8 = 0,
    level: LevelFilter = .info,

    /// Returns the stored scope name slice.
    pub fn name(self: *const ScopeRule) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Stack-allocated runtime log filter (`TAU_LOG` / `--log-level`).
pub const Filter = struct {
    default_level: LevelFilter = .info,
    rules: [max_scope_rules]ScopeRule = undefined,
    rule_count: usize = 0,

    /// Parses a comma-separated filter spec such as `"warn,voice=debug,daemon=info"`.
    /// Unknown tokens are ignored gracefully without failing.
    pub fn parse(spec: []const u8) Filter {
        var f: Filter = .{};
        var it = std.mem.splitScalar(u8, spec, ',');
        while (it.next()) |raw_part| {
            const part = std.mem.trim(u8, raw_part, " \t\r\n");
            if (part.len == 0) continue;
            if (std.mem.findScalar(u8, part, '=')) |eq| {
                const scope_raw = std.mem.trim(u8, part[0..eq], " \t\r\n");
                const lvl_raw = std.mem.trim(u8, part[eq + 1 ..], " \t\r\n");
                const lvl = LevelFilter.parse(lvl_raw) orelse continue;
                if (scope_raw.len == 0 or scope_raw.len > max_scope_name_len) continue;
                if (std.ascii.eqlIgnoreCase(scope_raw, "default") or std.mem.eql(u8, scope_raw, "*")) {
                    f.default_level = lvl;
                    continue;
                }
                // Update existing rule if scope already listed, otherwise append.
                var updated = false;
                for (f.rules[0..f.rule_count]) |*r| {
                    if (std.ascii.eqlIgnoreCase(r.name(), scope_raw)) {
                        r.level = lvl;
                        updated = true;
                        break;
                    }
                }
                if (!updated and f.rule_count < max_scope_rules) {
                    var rule: ScopeRule = .{ .level = lvl, .name_len = @intCast(scope_raw.len) };
                    @memcpy(rule.name_buf[0..scope_raw.len], scope_raw);
                    f.rules[f.rule_count] = rule;
                    f.rule_count += 1;
                }
            } else if (LevelFilter.parse(part)) |lvl| {
                f.default_level = lvl;
            }
        }
        return f;
    }

    /// Returns `true` if a log record at `(level, scope_name)` should be emitted.
    pub fn allows(self: *const Filter, level: std.log.Level, scope_name: []const u8) bool {
        for (self.rules[0..self.rule_count]) |*r| {
            if (std.ascii.eqlIgnoreCase(r.name(), scope_name)) {
                return r.level.allows(level);
            }
        }
        return self.default_level.allows(level);
    }
};

const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

const RingSlot = struct {
    buf: [ring_line_max]u8 = undefined,
    len: u16 = 0,
};

const LogState = struct {
    mu: SpinLock = .{},
    filter: Filter = .{},
    tui_active: bool = false,
    tui_fd: ?std.posix.fd_t = null,
    ring: [ring_capacity]RingSlot = @splat(.{}),
    ring_head: usize = 0,
    ring_count: usize = 0,

    fn pushRingLocked(self: *LogState, line: []const u8) void {
        const trimmed = std.mem.trimEnd(u8, line, "\r\n");
        const n = @min(trimmed.len, ring_line_max);
        const idx = if (self.ring_count < ring_capacity) blk: {
            const tail = (self.ring_head + self.ring_count) % ring_capacity;
            self.ring_count += 1;
            break :blk tail;
        } else blk: {
            const slot = self.ring_head;
            self.ring_head = (self.ring_head + 1) % ring_capacity;
            break :blk slot;
        };
        @memcpy(self.ring[idx].buf[0..n], trimmed[0..n]);
        self.ring[idx].len = @intCast(n);
    }
};

// zlinter-disable-next-line no_global_vars - Process-wide std_options.logFn state required by std.log ABI
var g_state: LogState = .{};

/// Parses and activates a `TAU_LOG` / `--log-level` filter specification.
pub fn configure(spec: []const u8) void {
    const parsed = Filter.parse(spec);
    g_state.mu.lock();
    defer g_state.mu.unlock();
    g_state.filter = parsed;
}

/// Resets the runtime filter to defaults (`info`, no scope overrides).
pub fn resetFilter() void {
    g_state.mu.lock();
    defer g_state.mu.unlock();
    g_state.filter = .{};
}

/// Redirects `logFn` away from `stderr` while raw-mode full-screen TUI is active.
/// If `file_fd` is provided, logs are appended to it in addition to the static
/// in-memory ring buffer. If `file_fd` is `null` and a file fd was already set,
/// the existing fd is preserved; otherwise logs are retained in the ring buffer only.
pub fn enterTuiMode(file_fd: ?std.posix.fd_t) void {
    g_state.mu.lock();
    defer g_state.mu.unlock();
    g_state.tui_active = true;
    if (file_fd) |fd| g_state.tui_fd = fd;
}

/// Leaves TUI mode, clearing any attached file fd (caller closes its handle) and
/// restoring normal `stderr` output.
pub fn leaveTuiMode() void {
    g_state.mu.lock();
    defer g_state.mu.unlock();
    g_state.tui_active = false;
    g_state.tui_fd = null;
}

/// Returns `true` when TUI-safe sink redirection is active.
pub fn isTuiMode() bool {
    g_state.mu.lock();
    defer g_state.mu.unlock();
    return g_state.tui_active;
}

/// Clears the static TUI ring buffer.
pub fn clearRing() void {
    g_state.mu.lock();
    defer g_state.mu.unlock();
    g_state.ring_head = 0;
    g_state.ring_count = 0;
}

/// Copies the most recent buffered log line from the TUI ring into `out_buf`,
/// returning the written slice or `null` if the ring is empty.
pub fn copyLatestRingLine(out_buf: []u8) ?[]const u8 {
    g_state.mu.lock();
    defer g_state.mu.unlock();
    if (g_state.ring_count == 0) return null;
    const idx = (g_state.ring_head + g_state.ring_count - 1) % ring_capacity;
    const slot = &g_state.ring[idx];
    const n = @min(out_buf.len, slot.len);
    @memcpy(out_buf[0..n], slot.buf[0..n]);
    return out_buf[0..n];
}

/// Returns the number of lines currently stored in the TUI ring buffer.
pub fn ringCount() usize {
    g_state.mu.lock();
    defer g_state.mu.unlock();
    return g_state.ring_count;
}

/// Formats one log line into `buf` with `0` heap allocations:
/// `HH:MM:SS.mmm [LVL][scope] message\n`.
/// Truncates cleanly with `...\n` when the formatted message exceeds `buf.len`.
pub fn formatLine(
    buf: []u8,
    epoch_ms: u64,
    level: std.log.Level,
    scope_name: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) []const u8 {
    if (buf.len == 0) return buf[0..0];

    const ms_of_day = epoch_ms % std.time.ms_per_day;
    const hours = ms_of_day / std.time.ms_per_hour;
    const mins = (ms_of_day % std.time.ms_per_hour) / std.time.ms_per_min;
    const secs = (ms_of_day % std.time.ms_per_min) / std.time.ms_per_s;
    const millis = ms_of_day % std.time.ms_per_s;

    const lvl_tag: []const u8 = switch (level) {
        .err => "ERR",
        .warn => "WRN",
        .info => "INF",
        .debug => "DBG",
    };

    var w: std.Io.Writer = .fixed(buf);
    w.print("{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} [{s}][{s}] ", .{
        hours,
        mins,
        secs,
        millis,
        lvl_tag,
        scope_name,
    }) catch return finalizeTruncated(buf, w.end);

    w.print(fmt, args) catch return finalizeTruncated(buf, w.end);
    w.writeByte('\n') catch return finalizeTruncated(buf, w.end);
    return buf[0..w.end];
}

fn finalizeTruncated(buf: []u8, written: usize) []const u8 {
    if (buf.len >= 4) {
        const base = @min(written, buf.len - 4);
        @memcpy(buf[base .. base + 4], "...\n");
        return buf[0 .. base + 4];
    }
    buf[buf.len - 1] = '\n';
    return buf;
}

/// Custom `std_options.logFn` implementation (zero heap allocations, runtime
/// scope filtering, and TUI-safe sink redirection).
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const scope_name = @tagName(scope);

    // Fast filter check under lock (copying active filter decision & sink flags).
    g_state.mu.lock();
    const allowed = g_state.filter.allows(level, scope_name);
    g_state.mu.unlock();
    if (!allowed) return;

    var stack_buf: [1024]u8 = undefined;
    const line = formatLine(&stack_buf, realtimeEpochMs(), level, scope_name, format, args);

    g_state.mu.lock();
    defer g_state.mu.unlock();

    if (g_state.tui_active) {
        g_state.pushRingLocked(line);
        if (g_state.tui_fd) |fd| {
            writeAllRawFd(fd, line);
        }
        return;
    }

    writeAllRawFd(std.posix.STDERR_FILENO, line);
}

fn realtimeEpochMs() u64 {
    if (comptime builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = undefined;
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (std.os.linux.errno(rc) != .SUCCESS or ts.sec < 0) return 0;
        const sec_u: u64 = @intCast(ts.sec);
        const nsec_u: u64 = if (ts.nsec > 0) @intCast(ts.nsec) else 0;
        return sec_u * 1000 + nsec_u / std.time.ns_per_ms;
    } else if (comptime builtin.os.tag == .macos) {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0 or ts.sec < 0) return 0;
        const sec_u: u64 = @intCast(ts.sec);
        const nsec_u: u64 = if (ts.nsec > 0) @intCast(ts.nsec) else 0;
        return sec_u * 1000 + nsec_u / std.time.ns_per_ms;
    } else {
        return 0;
    }
}

fn writeAllRawFd(fd: std.posix.fd_t, src: []const u8) void {
    var off: usize = 0;
    while (off < src.len) {
        const rc = std.posix.system.write(fd, src[off..].ptr, src.len - off);
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) return;
        off += @intCast(rc);
    }
}

// ---- Unit tests ------------------------------------------------------------

test "Filter.parse and per-scope filtering (TAU_LOG)" {
    const f = Filter.parse("warn, voice=debug, daemon=err, tasks=off");
    try std.testing.expect(f.allows(.warn, "core"));
    try std.testing.expect(f.allows(.err, "core"));
    try std.testing.expect(!f.allows(.info, "core"));
    try std.testing.expect(!f.allows(.debug, "core"));

    // Per-scope overrides take precedence over default `warn`.
    try std.testing.expect(f.allows(.debug, "voice"));
    try std.testing.expect(f.allows(.info, "voice"));
    try std.testing.expect(!f.allows(.warn, "daemon"));
    try std.testing.expect(f.allows(.err, "daemon"));
    try std.testing.expect(!f.allows(.err, "tasks"));

    // Duplicate scope overrides apply last-wins; unknown tokens are ignored.
    const f2 = Filter.parse("info,bogus_token,voice=err,voice=debug");
    try std.testing.expect(f2.allows(.info, "store"));
    try std.testing.expect(f2.allows(.debug, "voice"));
}

test "formatLine formats timestamp/scope and truncates cleanly with zero allocs" {
    var buf: [128]u8 = undefined;
    // 01:02:03.456 UTC
    const ts_ms: u64 = (1 * 3600 + 2 * 60 + 3) * 1000 + 456;
    const line = formatLine(&buf, ts_ms, .warn, "voice", "dropped {d} frame(s)", .{3});
    try std.testing.expectEqualStrings("01:02:03.456 [WRN][voice] dropped 3 frame(s)\n", line);

    // Tiny buffer must truncate cleanly with "...\n" and never panic.
    var tiny: [24]u8 = undefined;
    const trunc = formatLine(&tiny, ts_ms, .info, "daemon", "a very long message that overflows", .{});
    try std.testing.expect(trunc.len <= tiny.len);
    try std.testing.expect(std.mem.endsWith(u8, trunc, "...\n"));
}

test "logFn TUI sink redirection suppresses stderr and captures ring lines" {
    defer {
        leaveTuiMode();
        clearRing();
        resetFilter();
    }

    configure("warn,voice=debug");
    clearRing();
    enterTuiMode(null);
    try std.testing.expect(isTuiMode());

    // Filtered out: core.info is below default `warn`.
    logFn(.info, .core, "should be skipped {d}", .{1});
    try std.testing.expectEqual(@as(usize, 0), ringCount());

    // Allowed via scope override: voice.debug.
    logFn(.debug, .voice, "frame {d} captured", .{42});
    try std.testing.expectEqual(@as(usize, 1), ringCount());

    var latest_buf: [ring_line_max]u8 = undefined;
    const latest = copyLatestRingLine(&latest_buf).?;
    try std.testing.expect(std.mem.find(u8, latest, "[DBG][voice] frame 42 captured") != null);
}
