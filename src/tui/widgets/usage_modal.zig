//! The `/usage` page: tokens and cache of the session, what fills the card and the memory, speed
//! and queue, without any allocation when drawn.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const unicode = @import("../unicode.zig");
const bars = @import("bars.zig");

/// Cumulative per-session token, cache, and latency accounting.
pub const SessionStats = struct {
    turns: u32 = 0,
    steps: u32 = 0,
    total_prompt_tokens: u64 = 0,
    total_cached_tokens: u64 = 0,
    total_completion_tokens: u64 = 0,
    last_prompt_tokens: u64 = 0,
    last_completion_tokens: u64 = 0,
    last_turn_ms: u64 = 0,
    total_turn_ms: u64 = 0,
    last_turn_tps: f64 = 0.0,

    /// Records completed-turn accounting into cumulative session counters.
    pub fn recordTurn(
        self: *SessionStats,
        prompt_tokens: u32,
        cached_tokens: u32,
        completion_tokens: u32,
        steps: u32,
        dt_ms: u64,
        decode_tps: f64,
    ) void {
        self.turns +|= 1;
        self.steps +|= steps;
        self.total_prompt_tokens +|= prompt_tokens;
        self.total_cached_tokens +|= @min(cached_tokens, prompt_tokens);
        self.total_completion_tokens +|= completion_tokens;
        if (prompt_tokens > 0 or completion_tokens > 0) {
            self.last_prompt_tokens = prompt_tokens;
            self.last_completion_tokens = completion_tokens;
        }
        self.last_turn_ms = dt_ms;
        self.total_turn_ms +|= dt_ms;
        if (decode_tps > 0.1) self.last_turn_tps = decode_tps;
    }

    /// Returns cumulative uncached (cache-miss) prompt tokens across this session.
    pub fn cacheMissTokens(self: *const SessionStats) u64 {
        return self.total_prompt_tokens -| self.total_cached_tokens;
    }

    /// Returns cumulative prefix cache hit rate percentage (`0..100`).
    pub fn cacheHitPct(self: *const SessionStats) u64 {
        if (self.total_prompt_tokens == 0) return 0;
        return @min(@as(u64, 100), (self.total_cached_tokens * 100) / self.total_prompt_tokens);
    }

    /// Returns the most recent turn's total context footprint (`prompt + completion`).
    pub fn ctxUsedTokens(self: *const SessionStats) u64 {
        return self.last_prompt_tokens +| self.last_completion_tokens;
    }
};

/// Live inference, dynamic VRAM, MoE, KV pool, RAM, and scheduler telemetry.
pub const TelemetryData = struct {
    model: []const u8 = "",
    session_id: []const u8 = "",
    branch: []const u8 = "",
    upstream_ok: bool = false,
    streaming: bool = false,

    max_ctx: u64 = 0,
    kv_used_tokens: u64 = 0,
    kv_total_tokens: u64 = 0,
    shared_prefix_pages: u64 = 0,

    active_slots: u32 = 0,
    max_slots: u32 = 0,
    queued_requests: u32 = 0,
    running_tasks: u32 = 0,

    decode_tps: f64 = 0.0,
    prefill_tps: f64 = 0.0,

    vram_used_mib: u64 = 0,
    vram_total_mib: u64 = 0,
    vram_ceiling_mib: u64 = 0,
    moe_vram_mib: u64 = 0,
    moe_host_mib: u64 = 0,
    moe_resident_pct: f64 = 0.0,
    moe_hit_rate: f64 = 0.0,
    moe_policy: []const u8 = "",
    kv_vram_mib: u64 = 0,
    kv_host_mib: u64 = 0,

    vis_vram_mib: u64 = 0,
    stt_vram_mib: u64 = 0,
    tts_vram_mib: u64 = 0,
    jev_vram_mib: u64 = 0,
    img_vram_mib: u64 = 0,
    aux_vram_mib: u64 = 0,
    aux_pinned_mib: u64 = 0,

    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,

    void_scratch_bytes: u64 = 0,
    void_media_bytes: u64 = 0,
    void_bindings: u32 = 0,
    void_stale_bindings: u32 = 0,
    void_groups: u32 = 0,
};

/// The figures of the session and of the card, one line each.
pub const UsageModal = struct {
    stats: SessionStats = .{},
    telemetry: TelemetryData = .{},

    /// Whole width, one row per figure.
    pub fn measure(self: *const UsageModal, avail: layout.SizeLimits) layout.SizeHint {
        var p: Page = .{ .surf = null, .theme = .dark, .edge = 118 };
        self.write(&p);
        const h = @min(avail.max_h, p.y);
        return .{
            .min = .{ .w = @min(avail.max_w, 34), .h = @min(avail.max_h, 6) },
            .preferred = .{ .w = avail.max_w, .h = h },
            .max = .{ .w = avail.max_w, .h = h },
            .priority = 240,
        };
    }

    /// Draws the figures; the last ones leave when there is no room.
    pub fn render(self: *const UsageModal, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() < 30 or surf.height() < 3) return;
        const full: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.occludeImages(full);
        surf.fill(full, ' ', theme.panel_bg);
        var p: Page = .{ .surf = surf, .theme = theme, .edge = layout.readingEdge(surf.width()) };
        self.write(&p);
    }

    fn write(self: *const UsageModal, p: *Page) void {
        const t = self.telemetry;
        const st = self.stats;
        const theme = p.theme;
        var a: [24]u8 = undefined;
        var b: [24]u8 = undefined;
        var c: [24]u8 = undefined;

        p.title(if (t.model.len > 0) protocol.fmt.shortModelName(t.model) else "No model", if (t.upstream_ok) "" else "the card does not answer");

        const ctx = if (st.ctxUsedTokens() > 0) st.ctxUsedTokens() else t.kv_used_tokens;
        const full_soon = t.max_ctx > 0 and ctx * 100 >= t.max_ctx * 85;
        if (t.max_ctx == 0) p.text("Thread", "{s} tokens", .{tokens(&a, ctx)}) else p.bar("Thread", &.{.{ .color = theme.hue(if (full_soon) .bad else .write).fg, .value = ctx }}, t.max_ctx, 0, "{s} of {s}", .{ tokens(&a, ctx), tokens(&b, t.max_ctx) });
        p.text("Turns", "{d} in {d} steps, {s} tokens written", .{ st.turns, st.steps, tokens(&a, st.total_completion_tokens) });
        const miss = st.cacheMissTokens();
        p.bar("Read", &.{
            .{ .color = theme.hue(.read).fg, .value = st.total_cached_tokens },
            .{ .color = theme.hue(.run).fg, .value = miss },
        }, st.total_prompt_tokens, 0, "{s} new of {s}, {d}% known already", .{ tokens(&a, miss), tokens(&b, st.total_prompt_tokens), st.cacheHitPct() });
        const tps = if (t.decode_tps > 0.1) t.decode_tps else st.last_turn_tps;
        p.text("Speed", "writes {d:.1} tokens a second, reads {d:.0}, last turn {d:.1} s", .{ tps, t.prefill_tps, @as(f64, @floatFromInt(st.last_turn_ms)) / 1000.0 });
        p.gap();

        p.card(t);
        if (t.moe_vram_mib > 0) {
            p.text("Experts", "{d:.0}% on the card, found there {d:.0}% of the time, {s}", .{ t.moe_resident_pct, t.moe_hit_rate * 100.0, if (t.moe_policy.len > 0) t.moe_policy else "fixed" });
        }
        if (t.ram_total_mib > 0) p.bar("Memory", &.{
            .{ .color = theme.hue(.read).fg, .value = t.moe_host_mib },
            .{ .color = theme.hue(.write).fg, .value = t.kv_host_mib },
            .{ .color = theme.muted.fg, .value = t.ram_used_mib -| (t.moe_host_mib +| t.kv_host_mib) },
        }, t.ram_total_mib, 0, "{d:.1} of {d:.1} GB", .{ gib(t.ram_used_mib), gib(t.ram_total_mib) });
        if (t.vram_total_mib + t.ram_total_mib > 0) p.gap();

        const busy = @max(t.running_tasks + @intFromBool(t.streaming), t.active_slots);
        p.text("At work", "{d} of {d} seats, {d} waiting, {d} agents", .{ busy, @max(t.max_slots, busy), t.queued_requests, t.running_tasks });
        if (t.kv_total_tokens > 0) p.text("Cache", "{s} of {s} tokens, {d} pages shared", .{ tokens(&a, t.kv_used_tokens), tokens(&b, t.kv_total_tokens), t.shared_prefix_pages });
        if (t.void_scratch_bytes > 0 or t.void_media_bytes > 0 or t.void_bindings > 0 or t.void_groups > 0) {
            p.text("/void", "{s} of files, {s} of pictures, {d} variables ({d} old), {d} groups", .{
                protocol.fmt.formatBytes(&a, t.void_scratch_bytes), protocol.fmt.formatBytes(&c, t.void_media_bytes), t.void_bindings, t.void_stale_bindings, t.void_groups,
            });
        }
        p.text("Name", "{s}, {s}", .{ t.session_id, if (t.branch.len > 0) t.branch else "main" });
    }
};

fn tokens(buf: []u8, n: u64) []const u8 {
    return protocol.fmt.formatTokensCompact(buf, n);
}

fn gib(mib: u64) f64 {
    return @as(f64, @floatFromInt(mib)) / 1024.0;
}

/// The memory of the card alone, on two rows.
pub fn renderCard(surf: buffer.Surface, theme: style.Theme, telemetry: TelemetryData) void {
    var p: Page = .{ .surf = surf, .theme = theme, .edge = surf.width() };
    p.card(telemetry);
}

/// Writes one figure after the other, down to the end of the surface.
const Page = struct {
    /// `null` only counts the rows.
    surf: ?buffer.Surface,
    theme: style.Theme,
    edge: u16,
    y: u16 = 0,

    const label_cols = 10;
    const value_x = layout.text_x + label_cols;

    fn title(p: *Page, words: []const u8, aside: []const u8) void {
        p.y = 1;
        const surf = p.surf orelse return;
        const w = surf.putText(layout.text_x, 0, words, p.theme.text);
        _ = surf.putText(layout.text_x + w + 2, 0, aside, p.theme.ink(.bad));
    }

    fn gap(p: *Page) void {
        if (p.surf == null or p.surf.?.height() >= 14) p.y += 1;
    }

    fn text(p: *Page, label: []const u8, comptime fmt: []const u8, args: anytype) void {
        defer p.y += 1;
        const surf = p.surf orelse return;
        if (p.y >= surf.height()) return;
        var buf: [192]u8 = undefined;
        const s = std.mem.print(&buf, fmt, args) catch return;
        _ = surf.putText(layout.text_x, p.y, label, p.theme.muted);
        _ = surf.putText(value_x, p.y, unicode.truncateToWidth(s, p.edge -| value_x).slice, p.theme.soft);
    }

    fn bar(p: *Page, label: []const u8, segments: []const bars.Segment, total: u64, ceiling: u64, comptime fmt: []const u8, args: anytype) void {
        defer p.y += 1;
        const surf = p.surf orelse return;
        if (p.y >= surf.height()) return;
        var buf: [96]u8 = undefined;
        const s = std.mem.print(&buf, fmt, args) catch return;
        _ = surf.putText(layout.text_x, p.y, label, p.theme.muted);
        const room = p.edge -| value_x;
        // The figure matters more than its drawing.
        const words: u16 = @intCast(@min(unicode.displayWidth(s), room));
        const bar_w = @min(room -| (words + 2), 40);
        var x: u16 = value_x;
        if (bar_w >= 8) {
            const b: bars.StackedBar = .{ .segments = segments, .total = total, .ceiling = ceiling };
            b.render(surf.sub(.{ .x = x, .y = p.y, .w = bar_w, .h = 1 }), p.theme);
            x += bar_w + 2;
        }
        _ = surf.putText(x, p.y, unicode.truncateToWidth(s, p.edge -| x).slice, p.theme.soft);
    }

    /// What fills the memory of the card.
    fn card(p: *Page, t: TelemetryData) void {
        const known = t.moe_vram_mib +| t.kv_vram_mib +| t.aux_vram_mib;
        const base = t.vram_used_mib -| known;
        if (t.vram_total_mib > 0) p.bar("Card", &.{
            .{ .color = p.theme.hue(.think).fg, .value = base },
            .{ .color = p.theme.hue(.read).fg, .value = t.moe_vram_mib },
            .{ .color = p.theme.hue(.write).fg, .value = t.kv_vram_mib },
            .{ .color = p.theme.hue(.edit).fg, .value = t.aux_vram_mib },
        }, t.vram_total_mib, t.vram_ceiling_mib, "{d:.1} of {d:.1} GB", .{ gib(t.vram_used_mib), gib(t.vram_total_mib) });
        if (known + base > 0) p.legend(&.{ .{ .think, "model", base }, .{ .read, "experts", t.moe_vram_mib }, .{ .write, "thread", t.kv_vram_mib }, .{ .edit, "eyes, voice, drawings", t.aux_vram_mib } });
    }

    fn legend(p: *Page, parts: []const struct { style.Hue, []const u8, u64 }) void {
        defer p.y += 1;
        const surf = p.surf orelse return;
        if (p.y >= surf.height()) return;
        var x: u16 = value_x;
        for (parts) |part| {
            if (part[2] == 0) continue;
            var buf: [48]u8 = undefined;
            const s = std.mem.print(&buf, "{s} {d:.1}", .{ part[1], gib(part[2]) }) catch continue;
            if (x + s.len + 2 > p.edge) break;
            surf.putChar(x, p.y, '■', p.theme.ink(part[0]));
            x += 2 + surf.putText(x + 2, p.y, s, p.theme.muted) + 3;
        }
    }
};

// ---- Unit tests ------------------------------------------------------------

test "the usage page tells the tokens, the cache, the card and the queue" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(90, 26);
    screen.beginFrame();

    var stats: SessionStats = .{};
    stats.recordTurn(4000, 3000, 500, 2, 1200, 41.6);
    try std.testing.expectEqual(@as(u64, 1000), stats.cacheMissTokens());
    try std.testing.expectEqual(@as(u64, 75), stats.cacheHitPct());

    const modal: UsageModal = .{
        .stats = stats,
        .telemetry = .{
            .model = "NemoChonk-Nano-95B",
            .session_id = "s-demo-01",
            .branch = "main",
            .upstream_ok = true,
            .max_ctx = 128_000,
            .kv_used_tokens = 4500,
            .kv_total_tokens = 128_000,
            .shared_prefix_pages = 12,
            .active_slots = 1,
            .max_slots = 4,
            .running_tasks = 2,
            .decode_tps = 64.5,
            .prefill_tps = 1420.0,
            .vram_used_mib = 18_400,
            .vram_total_mib = 24_576,
            .vram_ceiling_mib = 22_000,
            .moe_vram_mib = 10_200,
            .moe_host_mib = 14_000,
            .moe_resident_pct = 62.5,
            .moe_hit_rate = 0.94,
            .moe_policy = "lru",
            .kv_vram_mib = 2_400,
            .ram_used_mib = 32_768,
            .ram_total_mib = 65_536,
        },
    };
    modal.render(screen.surface(), style.Theme.dark);

    const out = try screen.diffToSlice();
    const wanted = [_][]const u8{ "NemoChonk-Nano-95B", "1.0k new of 4.0k, 75% known already", "18.0 of 24.0 GB", "experts 10.0", "found there 94% of the time", "2 of 4 seats", "s-demo-01, main" };
    for (wanted) |w| {
        std.testing.expect(std.mem.find(u8, out, w) != null) catch |err| {
            std.debug.print("missing: {s}\n", .{w});
            return err;
        };
    }
}
