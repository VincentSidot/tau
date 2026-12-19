//! Reusable centered `/usage` modal popup widget displaying cumulative session
//! token/cache accounting (in/out/cache-hit/cache-miss), context window usage,
//! color-coded dynamic VRAM (`StackedBar` with ceiling tick `│`), MoE residency
//! & hit-rate telemetry, Host RAM offload, throughput (`tok/s`), and scheduler
//! slots / running sub-agents — with zero allocations during `render()`.

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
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

/// Centered floating `/usage` modal popup implementing the 2-pass widget contract.
pub const UsageModal = struct {
    stats: SessionStats = .{},
    telemetry: TelemetryData = .{},

    /// Intrinsic sizing for a classic centered usage popup (`~78x20`, shrinks cleanly).
    pub fn measure(self: *const UsageModal, avail: layout.SizeLimits) layout.SizeHint {
        _ = self;
        const pref_w: u16 = @min(avail.max_w -| 4, 80);
        const pref_h: u16 = @min(avail.max_h -| 2, 21);
        return .{
            .min = .{ .w = @min(avail.max_w, 34), .h = @min(avail.max_h, 11) },
            .preferred = .{ .w = @max(@as(u16, 34), pref_w), .h = @max(@as(u16, 11), pref_h) },
            .max = .{ .w = 88, .h = 23 },
            .priority = 240,
        };
    }

    /// Renders the modal box, session token/cache stats, dynamic VRAM & RAM bars,
    /// and throughput/scheduler metrics with zero heap allocations.
    pub fn render(self: *const UsageModal, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() < 16 or surf.height() < 6) return;
        const bg = theme.code_block.bg;
        const card_st = theme.text.withBg(bg);
        const muted_st = theme.muted.withBg(bg);
        const accent_st = theme.accent.withBg(bg);
        const ok_st = theme.success.withBg(bg);
        const warn_st = theme.warning.withBg(bg);

        const full_rect: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.occludeImages(full_rect);
        surf.fill(full_rect, ' ', card_st);
        surf.drawBox(
            .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() },
            .rounded,
            theme.accent_soft.withBg(bg),
            "session usage & telemetry",
            accent_st,
        );

        const inner = surf.sub(.{
            .x = 2,
            .y = 1,
            .w = surf.width() -| 4,
            .h = surf.height() -| 2,
        });
        if (inner.width() < 12 or inner.height() < 4) return;

        var y: u16 = 0;
        var line_buf: [256]u8 = undefined;
        var aux_b1: [32]u8 = undefined;
        var aux_b2: [32]u8 = undefined;

        // 1. Model & session header
        const t = self.telemetry;
        const st = self.stats;
        const model_name = if (t.model.len > 0) protocol.fmt.shortModelName(t.model) else "no-model";
        const sid_short = t.session_id[0..@min(t.session_id.len, 14)];
        const br = if (t.branch.len > 0) t.branch else "main";
        var x: u16 = 0;
        x += inner.putText(x, y, if (t.upstream_ok) "● " else "○ ", if (t.upstream_ok) ok_st else warn_st);
        x += inner.putText(x, y, model_name, accent_st);
        const sess_s = std.mem.print(&line_buf, "  ·  {s} [{s}]", .{ sid_short, br }) catch "";
        _ = inner.putText(x, y, sess_s, muted_st);
        y += 1;
        if (y + 1 >= inner.height()) return;

        inner.drawHLine(0, y, inner.width(), '─', theme.border.withBg(bg));
        y += 1;
        if (y + 1 >= inner.height()) return;

        // 2. Session tokens IN / OUT + Prefix cache HIT / MISS
        const tot_tok = st.total_prompt_tokens +| st.total_completion_tokens;
        const miss_tok = st.cacheMissTokens();
        const hit_pct = st.cacheHitPct();
        const tok_line = std.mem.print(
            &line_buf,
            "Tokens  in:{s}  out:{s}  tot:{d}  turns:{d} (steps:{d})",
            .{
                protocol.fmt.formatTokens(&aux_b1, st.total_prompt_tokens),
                protocol.fmt.formatTokens(&aux_b2, st.total_completion_tokens),
                tot_tok,
                st.turns,
                st.steps,
            },
        ) catch "";
        _ = inner.putText(0, y, tok_line, card_st);
        y += 1;
        if (y + 1 >= inner.height()) return;

        const cache_line = std.mem.print(
            &line_buf,
            "Cache   hit:{s}  miss:{s}  ({d}% hit)",
            .{
                protocol.fmt.formatTokens(&aux_b1, st.total_cached_tokens),
                protocol.fmt.formatTokens(&aux_b2, miss_tok),
                hit_pct,
            },
        ) catch "";
        _ = inner.putText(0, y, cache_line, if (hit_pct >= 50 or st.total_prompt_tokens == 0) ok_st else warn_st);
        y += 1;
        if (y + 1 >= inner.height()) return;

        // Prefix cache hit/miss stacked bar
        const cache_segs = [_]bars.Segment{
            .{ .color = theme.success.fg, .value = st.total_cached_tokens },
            .{ .color = theme.warning.fg, .value = miss_tok },
        };
        const cache_suf = std.mem.print(&aux_b1, "{d}% hit / {d}% miss", .{
            hit_pct,
            if (st.total_prompt_tokens > 0) 100 -| hit_pct else 0,
        }) catch "";
        const cache_bar: bars.StackedBar = .{
            .label = "Cache ",
            .segments = &cache_segs,
            .total = st.total_prompt_tokens,
            .suffix = cache_suf,
        };
        cache_bar.render(inner.sub(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }), theme);
        y += 1;
        if (y + 1 >= inner.height()) return;

        // 3. Context window bar + KV pool
        const ctx_used = if (st.ctxUsedTokens() > 0) st.ctxUsedTokens() else t.kv_used_tokens;
        const ctx_pct: u64 = if (t.max_ctx > 0) @min(@as(u64, 100), (ctx_used * 100) / t.max_ctx) else 0;
        const ctx_segs = [_]bars.Segment{
            .{ .color = if (ctx_pct >= 85) theme.warning.fg else theme.accent.fg, .value = ctx_used },
        };
        const ctx_suf = if (t.max_ctx > 0)
            std.mem.print(&line_buf, "{s}/{s} ({d}%)", .{
                protocol.fmt.formatTokens(&aux_b1, ctx_used),
                protocol.fmt.formatTokens(&aux_b2, t.max_ctx),
                ctx_pct,
            }) catch ""
        else
            std.mem.print(&line_buf, "{s}/?", .{protocol.fmt.formatTokens(&aux_b1, ctx_used)}) catch "";
        const ctx_bar: bars.StackedBar = .{
            .label = "Ctx   ",
            .segments = &ctx_segs,
            .total = t.max_ctx,
            .suffix = ctx_suf,
        };
        ctx_bar.render(inner.sub(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }), theme);
        y += 1;
        if (y + 1 >= inner.height()) return;

        const kv_line = std.mem.print(
            &line_buf,
            "KV Pool {s}/{s} tok  ·  shared prefix pages: {d}",
            .{
                protocol.fmt.formatTokens(&aux_b1, t.kv_used_tokens),
                protocol.fmt.formatTokens(&aux_b2, t.kv_total_tokens),
                t.shared_prefix_pages,
            },
        ) catch "";
        _ = inner.putText(0, y, kv_line, muted_st);
        y += 1;
        if (y + 1 >= inner.height()) return;

        inner.drawHLine(0, y, inner.width(), '─', theme.border.withBg(bg));
        y += 1;
        if (y + 1 >= inner.height()) return;

        // 4. Dynamic VRAM StackedBar with ceiling tick (`│`)
        const accounted = t.moe_vram_mib +| t.kv_vram_mib +| t.aux_vram_mib;
        const base_vram = t.vram_used_mib -| accounted;
        const vram_segs = [_]bars.Segment{
            .{ .color = style.Color.rgb(96, 152, 248), .value = base_vram },
            .{ .color = style.Color.rgb(82, 214, 232), .value = t.moe_vram_mib },
            .{ .color = theme.success.fg, .value = t.kv_vram_mib },
            .{ .color = style.Color.rgb(214, 132, 245), .value = t.aux_vram_mib },
        };
        const vram_suf = if (t.vram_ceiling_mib > 0)
            std.mem.print(&line_buf, "{d}/{d} MiB (ceil {d}M)", .{
                t.vram_used_mib, t.vram_total_mib, t.vram_ceiling_mib,
            }) catch ""
        else
            std.mem.print(&line_buf, "{d}/{d} MiB", .{ t.vram_used_mib, t.vram_total_mib }) catch "";
        const vram_bar: bars.StackedBar = .{
            .label = "VRAM  ",
            .segments = &vram_segs,
            .total = t.vram_total_mib,
            .ceiling = t.vram_ceiling_mib,
            .suffix = vram_suf,
        };
        vram_bar.render(inner.sub(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }), theme);
        y += 1;
        if (y + 1 >= inner.height()) return;

        // VRAM legend + elastic MoE nerd line
        const pol = if (t.moe_policy.len > 0) t.moe_policy else "static";
        const moe_line = std.mem.print(
            &line_buf,
            "base:{d}M · moe:{d}M ({d:.0}% res, hit {d:.0}%, {s}) · kv:{d}M · aux:{d}M",
            .{
                base_vram,
                t.moe_vram_mib,
                t.moe_resident_pct,
                t.moe_hit_rate * 100.0,
                pol,
                t.kv_vram_mib,
                t.aux_vram_mib,
            },
        ) catch "";
        _ = inner.putText(0, y, moe_line, muted_st);
        y += 1;
        if (y + 1 >= inner.height()) return;

        // Optional Aux engines line when any aux engine is loaded
        const any_aux = (t.vis_vram_mib | t.stt_vram_mib | t.tts_vram_mib | t.jev_vram_mib | t.img_vram_mib | t.aux_pinned_mib) > 0;
        if (any_aux and y + 2 < inner.height()) {
            const aux_line = std.mem.print(
                &line_buf,
                "Aux     vis:{d}M  stt:{d}M  tts:{d}M  jev:{d}M  img:{d}M  pin:{d}M",
                .{
                    t.vis_vram_mib,
                    t.stt_vram_mib,
                    t.tts_vram_mib,
                    t.jev_vram_mib,
                    t.img_vram_mib,
                    t.aux_pinned_mib,
                },
            ) catch "";
            _ = inner.putText(0, y, aux_line, muted_st);
            y += 1;
        }

        // 5. Host RAM StackedBar (MoE host offload + KV host + other system RAM)
        if (y + 2 < inner.height()) {
            const other_ram = t.ram_used_mib -| (t.moe_host_mib +| t.kv_host_mib);
            const ram_segs = [_]bars.Segment{
                .{ .color = style.Color.rgb(82, 214, 232), .value = t.moe_host_mib },
                .{ .color = theme.success.fg, .value = t.kv_host_mib },
                .{ .color = theme.muted.fg, .value = other_ram },
            };
            const ram_suf = std.mem.print(&line_buf, "{d:.1}/{d:.1} GiB (moe:{d}M kv:{d}M)", .{
                @as(f64, @floatFromInt(t.ram_used_mib)) / 1024.0,
                @as(f64, @floatFromInt(t.ram_total_mib)) / 1024.0,
                t.moe_host_mib,
                t.kv_host_mib,
            }) catch "";
            const ram_bar: bars.StackedBar = .{
                .label = "RAM   ",
                .segments = &ram_segs,
                .total = t.ram_total_mib,
                .suffix = ram_suf,
            };
            ram_bar.render(inner.sub(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }), theme);
            y += 1;
        }

        if (y + 2 < inner.height()) {
            inner.drawHLine(0, y, inner.width(), '─', theme.border.withBg(bg));
            y += 1;
        }

        // 6. Throughput & Scheduler slots / agents
        if (y + 1 < inner.height()) {
            const live_tps = if (t.decode_tps > 0.1) t.decode_tps else st.last_turn_tps;
            const speed_line = std.mem.print(
                &line_buf,
                "Speed   dec:{d:.1} tok/s  ·  prefill:{d:.0} tok/s  ·  last:{d:.1} tok/s ({d}ms)",
                .{ live_tps, t.prefill_tps, st.last_turn_tps, st.last_turn_ms },
            ) catch "";
            _ = inner.putText(0, y, speed_line, card_st);
            y += 1;
        }

        if (y + 1 < inner.height()) {
            const main_busy: u32 = if (t.streaming) 1 else 0;
            const agents: u32 = @max(t.running_tasks + main_busy, t.active_slots);
            const sched_line = std.mem.print(
                &line_buf,
                "Sched   slots:{d}/{d}  ·  queued:{d}  ·  agents:{d} (sub-tasks:{d})",
                .{ t.active_slots, t.max_slots, t.queued_requests, agents, t.running_tasks },
            ) catch "";
            _ = inner.putText(0, y, sched_line, card_st);
            y += 1;
        }

        if (y + 1 < inner.height() and (t.void_scratch_bytes > 0 or t.void_media_bytes > 0 or t.void_bindings > 0 or t.void_groups > 0)) {
            const void_line = std.mem.print(
                &line_buf,
                "VoidFS  scratch:{d}K  ·  media:{d}K  ·  vars:{d} (stale:{d})  ·  groups:{d}",
                .{
                    t.void_scratch_bytes / 1024,
                    t.void_media_bytes / 1024,
                    t.void_bindings,
                    t.void_stale_bindings,
                    t.void_groups,
                },
            ) catch "";
            _ = inner.putText(0, y, void_line, muted_st);
            y += 1;
        }

        // Footer dismiss hint anchored to bottom line of inner area
        const hint_y = inner.height() - 1;
        _ = inner.putText(0, hint_y, "Esc / Enter / q / click outside to close  ·  r refresh", muted_st);
    }
};

// ---- Unit tests ------------------------------------------------------------

test "UsageModal renders session token/cache stats, dynamic VRAM bar with ceiling, and scheduler info" {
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
    const full: buffer.Rect = .{ .x = 0, .y = 0, .w = 90, .h = 26 };
    const hint = modal.measure(layout.SizeLimits.fromRect(full));
    const rect = layout.centeredModal(full, hint.preferred.w, hint.preferred.h);
    modal.render(screen.surface().sub(rect), style.Theme.dark);

    const out = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, out, "session usage & telemetry") != null);
    try std.testing.expect(std.mem.find(u8, out, "NemoChonk-Nano-95B") != null);
    try std.testing.expect(std.mem.find(u8, out, "miss:1.0k") != null);
    try std.testing.expect(std.mem.find(u8, out, "75% hit") != null);
    try std.testing.expect(std.mem.find(u8, out, "ceil 22000M") != null);
    try std.testing.expect(std.mem.find(u8, out, "agents:2") != null);
}
