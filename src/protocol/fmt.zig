//! Zero-allocation stack-buffer formatting helpers shared across TUI widgets,
//! CLI status bars, and standalone `apps/tau-*` frontends.

const std = @import("std");

/// Formats a token count with 1-decimal SI suffixes (`950`, `12.3k`, `1.2M`).
pub fn formatTokens(buf: []u8, n: u64) []const u8 {
    if (n >= 1_000_000) {
        return std.mem.print(buf, "{d:.1}M", .{@as(f64, @floatFromInt(n)) / 1_000_000.0}) catch "?";
    }
    if (n >= 1_000) {
        return std.mem.print(buf, "{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1_000.0}) catch "?";
    }
    return std.mem.print(buf, "{d}", .{n}) catch "0";
}

/// Formats a token count in ultra-compact status-bar style (`950`, `4.2k`, `128k`, `1.2M`).
pub fn formatTokensCompact(buf: []u8, n: u64) []const u8 {
    if (n >= 1_000_000) {
        return std.mem.print(buf, "{d:.1}M", .{@as(f64, @floatFromInt(n)) / 1_000_000.0}) catch "?";
    }
    if (n >= 10_000) {
        return std.mem.print(buf, "{d}k", .{n / 1_000}) catch "?";
    }
    if (n >= 1_000) {
        return std.mem.print(buf, "{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1_000.0}) catch "?";
    }
    return std.mem.print(buf, "{d}", .{n}) catch "0";
}

/// Formats a byte count using binary IEC units (`B`, `KiB`, `MiB`, `GiB`).
pub fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    const gib: u64 = 1024 * 1024 * 1024;
    const mib: u64 = 1024 * 1024;
    const kib: u64 = 1024;
    if (bytes >= gib) {
        return std.mem.print(buf, "{d:.1} GiB", .{@as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(gib))}) catch "?";
    }
    if (bytes >= mib) {
        return std.mem.print(buf, "{d:.1} MiB", .{@as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(mib))}) catch "?";
    }
    if (bytes >= kib) {
        return std.mem.print(buf, "{d:.1} KiB", .{@as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(kib))}) catch "?";
    }
    return std.mem.print(buf, "{d} B", .{bytes}) catch "0 B";
}

/// Formats a MiB memory value in compact `G`/`M` notation (`21.1G` when `>= 1024`, else `280M`).
pub fn formatMibShort(buf: []u8, mib: u64) []const u8 {
    if (mib >= 1024) {
        return std.mem.print(buf, "{d:.1}G", .{@as(f64, @floatFromInt(mib)) / 1024.0}) catch "?";
    }
    return std.mem.print(buf, "{d}M", .{mib}) catch "0M";
}

/// Formats a millisecond duration (`450ms`, `11.2s`, `2m05s`).
pub fn formatDurationMs(buf: []u8, ms: u64) []const u8 {
    if (ms < 1_000) {
        return std.mem.print(buf, "{d}ms", .{ms}) catch "0ms";
    }
    if (ms < 60_000) {
        return std.mem.print(buf, "{d}.{d}s", .{ ms / 1_000, (ms % 1_000) / 100 }) catch "0.0s";
    }
    const total_s = ms / 1_000;
    return std.mem.print(buf, "{d}m{d:0>2}s", .{ total_s / 60, total_s % 60 }) catch "0m00s";
}

/// Formats an elapsed duration in whole seconds (`14s`, `2m05s`).
pub fn formatDurationSec(buf: []u8, secs: i64) []const u8 {
    const clamped: u64 = if (secs > 0) @intCast(secs) else 0;
    if (clamped < 60) {
        return std.mem.print(buf, "{d}s", .{clamped}) catch "0s";
    }
    return std.mem.print(buf, "{d}m{d:0>2}s", .{ clamped / 60, clamped % 60 }) catch "0m00s";
}

/// Strips any directory prefix from a model path (e.g. `"org/model"` -> `"model"`).
pub fn shortModelName(name: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, name, '/')) |idx| name[idx + 1 ..] else name;
}

/// Truncates UTF-8 string `s` to at most `max_bytes` bytes without ever splitting
/// a multi-byte UTF-8 codepoint (`#64`).
pub fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

/// Formats the model-facing user message for a completed async task report (`#93`).
/// Single source of truth shared across `core`, `daemon/voice_features`, and `cli/chat`.
pub fn formatAsyncTaskReport(
    gpa: std.mem.Allocator,
    task_id: []const u8,
    status_opt: ?[]const u8,
    summary: []const u8,
) std.mem.Allocator.Error![]u8 {
    if (status_opt) |st| {
        if (st.len > 0) {
            return gpa.print(
                "[async task {s} ({s}) completed — terminal result; respond directly to the user without re-delegating]\n{s}",
                .{ task_id, st, summary },
            );
        }
    }
    return gpa.print(
        "[async task {s} completed — terminal result; respond directly to the user without re-delegating]\n{s}",
        .{ task_id, summary },
    );
}

// ---- Unit tests ------------------------------------------------------------

test "formatTokens and formatTokensCompact format SI suffixes accurately" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0", formatTokens(&buf, 0));
    try std.testing.expectEqualStrings("950", formatTokens(&buf, 950));
    try std.testing.expectEqualStrings("1.0k", formatTokens(&buf, 1_000));
    try std.testing.expectEqualStrings("12.3k", formatTokens(&buf, 12_288));
    try std.testing.expectEqualStrings("1.2M", formatTokens(&buf, 1_234_567));

    try std.testing.expectEqualStrings("4.2k", formatTokensCompact(&buf, 4_200));
    try std.testing.expectEqualStrings("128k", formatTokensCompact(&buf, 128_000));
    try std.testing.expectEqualStrings("1.5M", formatTokensCompact(&buf, 1_500_000));
}

test "formatBytes, formatMibShort, and formatDuration format expected strings" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("512 B", formatBytes(&buf, 512));
    try std.testing.expectEqualStrings("2.0 KiB", formatBytes(&buf, 2048));
    try std.testing.expectEqualStrings("1.5 MiB", formatBytes(&buf, 1572864));
    try std.testing.expectEqualStrings("2.0 GiB", formatBytes(&buf, 2 * 1024 * 1024 * 1024));

    try std.testing.expectEqualStrings("280M", formatMibShort(&buf, 280));
    try std.testing.expectEqualStrings("21.1G", formatMibShort(&buf, 21_606));

    try std.testing.expectEqualStrings("450ms", formatDurationMs(&buf, 450));
    try std.testing.expectEqualStrings("11.2s", formatDurationMs(&buf, 11_200));
    try std.testing.expectEqualStrings("2m05s", formatDurationMs(&buf, 125_000));
    try std.testing.expectEqualStrings("14s", formatDurationSec(&buf, 14));
    try std.testing.expectEqualStrings("2m05s", formatDurationSec(&buf, 125));
    try std.testing.expectEqualStrings("qwen-35b", shortModelName("/models/qwen-35b"));
}

test "truncateUtf8 never splits multi-byte codepoints and always yields valid UTF-8 JSON (#64)" {
    const gpa = std.testing.allocator;
    const s = "Café 🚀 été";
    for (0..s.len + 2) |lim| {
        const cut = truncateUtf8(s, lim);
        try std.testing.expect(cut.len <= lim);
        try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
        const js = try std.json.Stringify.valueAlloc(gpa, cut, .{});
        defer gpa.free(js);
        try std.testing.expectEqual(@as(u8, '"'), js[0]);
    }
    try std.testing.expectEqualStrings("Caf", truncateUtf8("Café", 4));
    try std.testing.expectEqualStrings("Café", truncateUtf8("Café", 5));
}
