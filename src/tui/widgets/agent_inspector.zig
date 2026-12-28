//! Reusable `LiveAgentStrip` (1-row live phase + streaming token/tool ticker)
//! and `AgentInspector` widget (adaptive side-by-side drawer, stacked-above-chat
//! pane, or full-screen zoomed agent inspector with live 4 KiB thinking/tool
//! trace, inline steering prompt, and cancellation).
//!
//! Designed for both `tau chat` (`Alt+A` / `/agents`) and future `tau watch` (`#19`).

const std = @import("std");
const protocol = @import("protocol");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");

/// Re-exported live execution phase (`IDLE`, `THINKING`, `GENERATING`, `TOOL CALL`).
pub const AgentPhase = protocol.TaskPhase;

/// Borrowed view of one agent (either the main turn or a `delegate_async` sub-agent).
pub const AgentView = struct {
    id: []const u8,
    goal: []const u8 = "",
    status: protocol.TaskStatus = .running,
    phase: AgentPhase = .idle,
    reasoning_effort: []const u8 = "",
    steps: u32 = 0,
    max_steps: u32 = 0,
    tool_calls: u32 = 0,
    elapsed_s: i64 = 0,
    pending_messages: u32 = 0,
    current_activity: []const u8 = "",
    live_trace: []const u8 = "",
    recent_actions: []const []const u8 = &.{},
    reports: []const []const u8 = &.{},
    summary: []const u8 = "",
    err_msg: []const u8 = "",
    is_main: bool = false,
};

/// 1-row live activity strip rendered above the composer whenever the main agent
/// or any background sub-agent is active (`IDLE` collapses to 0 rows).
pub const LiveAgentStrip = struct {
    active: bool = false,
    agent_id: []const u8 = "main",
    phase: AgentPhase = .idle,
    live_tail: []const u8 = "",
    running_subagents: u32 = 0,
    spinner_glyph: u21 = '⠋',
    show_thoughts: bool = false,
    /// Optional live upstream prefill progress (`GET /v1/metrics` -> `"live"`).
    prefill: protocol.LiveProgress = .{},

    /// 0-height when idle; 1-row collapsible strip when any agent or prefill is active.
    pub fn measure(self: *const LiveAgentStrip, avail: layout.SizeLimits) layout.SizeHint {
        if (!self.active and self.running_subagents == 0 and self.prefill.phase != .prefilling) return .{};
        return .{
            .min = .{ .w = @min(avail.max_w, 16), .h = 1 },
            .preferred = .{ .w = avail.max_w, .h = 1 },
            .max = .{ .w = avail.max_w, .h = 1 },
            .priority = 95,
            .collapsible = true,
        };
    }

    /// Renders either the live prefill progress bar (`PREFILL [████░░░░] ...`) or
    /// `⠋ [THINKING] <live streaming tail>  ·  ⚡ 1 sub  Alt+A` with zero allocs.
    pub fn render(self: *const LiveAgentStrip, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() < 8 or surf.height() == 0) return;
        if (!self.active and self.running_subagents == 0 and self.prefill.phase != .prefilling) return;

        const bg = theme.code_block.bg;
        surf.fill(.{ .x = 0, .y = 0, .w = surf.width(), .h = 1 }, ' ', theme.muted.withBg(bg));

        // Reserve right-aligned hint (`⚡ N sub · Alt+A`).
        var right_buf: [48]u8 = undefined;
        const right_txt = if (self.running_subagents > 0)
            std.mem.print(&right_buf, "⚡ {d} sub · Alt+A", .{self.running_subagents}) catch "Alt+A"
        else
            "Alt+A agents";
        const right_w: u16 = @intCast(@min(unicode.displayWidth(right_txt), surf.width() / 2));
        const right_x: u16 = surf.width() -| right_w -| 1;

        if (self.prefill.phase == .prefilling) {
            self.renderPrefillBar(surf, theme, bg, right_x, right_txt);
            return;
        }

        var x: u16 = 1;
        const p_st = phaseStyle(self.phase, theme).withBg(bg);
        surf.putChar(x, 0, if (self.phase == .tool_call) '▶' else self.spinner_glyph, p_st);
        x += 2;

        var badge_buf: [48]u8 = undefined;
        const badge = std.mem.print(&badge_buf, "[{s}]", .{self.phase.label()}) catch "[RUN]";
        x += surf.putText(x, 0, badge, p_st.merge(.{ .attrs = .{ .bold = true } }));
        x += surf.putText(x, 0, " ", theme.muted.withBg(bg));

        // Live one-line streaming snippet (normalized newlines -> spaces, clipped to tail).
        const room = right_x -| x -| 1;
        if (room >= 4) {
            if (self.phase == .thinking and !self.show_thoughts and std.mem.eql(u8, self.agent_id, "main")) {
                _ = surf.putText(x, 0, unicode.truncateToWidth("reasoning… (Ctrl+T to peek)", room).slice, theme.thought.withBg(bg));
            } else {
                var clean_buf: [1024]u8 = undefined;
                const snippet = extractOneLineTail(&clean_buf, self.live_tail, room);
                if (snippet.len > 0) {
                    const snip_st = switch (self.phase) {
                        .thinking => theme.thought.withBg(bg),
                        .tool_call => theme.tool.withBg(bg),
                        .idle, .generating => theme.text.withBg(bg),
                    };
                    _ = surf.putText(x, 0, snippet, snip_st);
                }
            }
        }

        if (right_x > x + 2) {
            _ = surf.putText(right_x, 0, right_txt, theme.accent_soft.withBg(bg));
        }
    }

    fn renderPrefillBar(
        self: *const LiveAgentStrip,
        surf: buffer.Surface,
        theme: style.Theme,
        bg: style.Color,
        right_x: u16,
        right_txt: []const u8,
    ) void {
        const p = self.prefill;
        var x: u16 = 1;
        const accent_st = theme.accent.withBg(bg);
        const bold_accent = accent_st.merge(.{ .attrs = .{ .bold = true } });
        const muted_st = theme.muted.withBg(bg);
        const text_st = theme.text.withBg(bg);

        surf.putChar(x, 0, self.spinner_glyph, accent_st);
        x += 2;

        if (p.prefill_total == 0) {
            x += surf.putText(x, 0, "prefilling...", accent_st);
            if (right_x > x + 2) {
                _ = surf.putText(right_x, 0, right_txt, theme.accent_soft.withBg(bg));
            }
            return;
        }

        const clamped_done = @min(p.prefill_done, p.prefill_total);
        const pct: u64 = @min(@as(u64, 100), (clamped_done * 100) / p.prefill_total);
        const bar_cells: u16 = if (surf.width() >= 110) 16 else if (surf.width() >= 76) 12 else 8;
        const filled: u16 = @intCast(@min(@as(u64, bar_cells), (clamped_done * bar_cells) / p.prefill_total));

        x += surf.putText(x, 0, "PREFILL ", bold_accent);
        if (x + bar_cells + 2 < surf.width()) {
            x += surf.putText(x, 0, "[", muted_st);
            for (0..bar_cells) |i| {
                const is_fill = i < filled;
                surf.putChar(x, 0, if (is_fill) '█' else '░', if (is_fill) accent_st else muted_st);
                x += 1;
            }
            x += surf.putText(x, 0, "] ", muted_st);
        }

        var done_b: [20]u8 = undefined;
        var tot_b: [20]u8 = undefined;
        var cache_b: [20]u8 = undefined;
        const done_s = protocol.fmt.formatTokens(&done_b, clamped_done);
        const tot_s = protocol.fmt.formatTokens(&tot_b, p.prefill_total);

        var stats_buf: [144]u8 = undefined;
        const stats = if (p.cached_tokens > 0)
            std.mem.print(
                &stats_buf,
                "{d}% · {s}/{s} tok · {d:.0} t/s · {d}.{d}s · +{s} cached",
                .{
                    pct,
                    done_s,
                    tot_s,
                    p.live_tps,
                    p.elapsed_ms / 1000,
                    (p.elapsed_ms % 1000) / 100,
                    protocol.fmt.formatTokens(&cache_b, p.cached_tokens),
                },
            ) catch ""
        else
            std.mem.print(
                &stats_buf,
                "{d}% · {s}/{s} tok · {d:.0} t/s · {d}.{d}s",
                .{
                    pct,
                    done_s,
                    tot_s,
                    p.live_tps,
                    p.elapsed_ms / 1000,
                    (p.elapsed_ms % 1000) / 100,
                },
            ) catch "";

        const show_right = right_x > x + 12 and (x + unicode.displayWidth(stats) + 2 < right_x);
        const max_stats_w: u16 = if (show_right) right_x -| x -| 1 else surf.width() -| x -| 1;
        if (stats.len > 0 and max_stats_w >= 4) {
            _ = surf.putText(x, 0, unicode.truncateToWidth(stats, max_stats_w).slice, text_st);
        }
        if (show_right) {
            _ = surf.putText(right_x, 0, right_txt, theme.accent_soft.withBg(bg));
        }
    }
};

/// Interactive Agent Inspector panel supporting side-by-side drawer, stacked-top
/// pane, and centered modal/zoom layouts (implements 2-pass widget contract).
pub const AgentInspector = struct {
    agents: []const AgentView = &.{},
    selected_idx: usize = 0,
    focused: bool = false,
    zoomed: bool = false,
    is_modal: bool = false,
    steer_active: bool = false,
    steer_text: []const u8 = "",
    spinner_glyph: u21 = '⠋',

    /// Content-aware intrinsic sizing used with `layout.adaptiveSplit` or `centeredModal`.
    pub fn measure(self: *const AgentInspector, avail: layout.SizeLimits) layout.SizeHint {
        if (self.zoomed) {
            return .{
                .min = .{ .w = @min(avail.max_w, 36), .h = @min(avail.max_h, 10) },
                .preferred = .{ .w = avail.max_w, .h = avail.max_h },
                .max = .{ .w = avail.max_w, .h = avail.max_h },
                .priority = 230,
            };
        }
        const pref_w: u16 = @min(avail.max_w, @max(@as(u16, 40), (avail.max_w * 38) / 100));
        const pref_h: u16 = @min(avail.max_h, @max(@as(u16, 9), (avail.max_h * 42) / 100));
        return .{
            .min = .{ .w = @min(avail.max_w, 32), .h = @min(avail.max_h, 7) },
            .preferred = .{ .w = pref_w, .h = pref_h },
            .max = .{ .w = @min(avail.max_w, 72), .h = @min(avail.max_h, 24) },
            .priority = 180,
        };
    }

    /// Renders agent roster, selected agent timeline, live 4 KiB trace tail, and inline steer prompt.
    pub fn render(self: *const AgentInspector, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() < 16 or surf.height() < 5) return;
        const full: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        if (self.is_modal or self.zoomed) surf.occludeImages(full);

        const bg = theme.code_block.bg;
        const card_st = theme.text.withBg(bg);
        const muted_st = theme.muted.withBg(bg);

        surf.fill(full, ' ', card_st);

        var running_cnt: u32 = 0;
        for (self.agents) |a| {
            if (a.status == .running) running_cnt += 1;
        }
        var title_buf: [64]u8 = undefined;
        const title = if (self.zoomed and self.selected_idx < self.agents.len)
            std.mem.print(&title_buf, "agent {s} [ZOOM]", .{self.agents[self.selected_idx].id}) catch "agent [ZOOM]"
        else
            std.mem.print(&title_buf, "agents ({d} running / {d})", .{ running_cnt, self.agents.len }) catch "agents";

        const border_st = (if (self.focused) theme.border_focus else theme.border).withBg(bg);
        surf.drawBox(full, .rounded, border_st, title, theme.accent.withBg(bg));

        const inner = surf.sub(full.inner());
        if (inner.width() < 12 or inner.height() < 3) return;

        if (self.agents.len == 0) {
            _ = inner.putText(1, 0, "No active or recent agents in this session.", muted_st);
            _ = inner.putText(1, inner.height() - 1, "Esc / Alt+A to close", muted_st);
            return;
        }

        const sel_idx = @min(self.selected_idx, self.agents.len - 1);
        const sel = self.agents[sel_idx];
        var y: u16 = 0;
        var line_buf: [256]u8 = undefined;

        // 1. Compact roster list (omitted in full-screen zoom mode to maximize trace space).
        if (!self.zoomed) {
            const max_roster: u16 = @min(@as(u16, @intCast(self.agents.len)), @max(@as(u16, 2), inner.height() / 3));
            const start_i: usize = if (sel_idx >= max_roster) sel_idx - max_roster + 1 else 0;
            const end_i: usize = @min(self.agents.len, start_i + max_roster);
            for (self.agents[start_i..end_i], start_i..) |ag, idx| {
                if (y + 2 >= inner.height()) break;
                const is_sel = idx == sel_idx;
                const row_bg = if (is_sel) theme.selection.bg else bg;
                if (is_sel) {
                    inner.fill(.{ .x = 0, .y = y, .w = inner.width(), .h = 1 }, ' ', theme.selection);
                }
                const icon = statusIcon(ag.status, self.spinner_glyph);
                const p_st = phaseStyle(ag.phase, theme).withBg(row_bg);
                const row_st = if (is_sel) theme.selection else card_st;
                var x: u16 = 0;
                x += inner.putText(x, y, if (is_sel) "▸ " else "  ", row_st);
                inner.putChar(x, y, icon, p_st);
                x += 2;
                const hdr = std.mem.print(&line_buf, "{s} [{s}] {d}/{d} {d}s ", .{
                    ag.id,
                    ag.phase.shortLabel(),
                    ag.steps,
                    ag.max_steps,
                    ag.elapsed_s,
                }) catch ag.id;
                x += inner.putText(x, y, hdr, p_st);
                const goal_room = inner.width() -| x;
                if (goal_room > 2 and ag.goal.len > 0) {
                    _ = inner.putText(x, y, unicode.truncateToWidth(ag.goal, goal_room).slice, row_st);
                }
                y += 1;
            }
            if (y + 2 < inner.height()) {
                inner.drawHLine(0, y, inner.width(), '─', theme.border.withBg(bg));
                y += 1;
            }
        }

        // 2. Selected agent detail header + goal + current activity.
        const footer_rows: u16 = if (self.steer_active) 2 else 1;
        const body_end: u16 = inner.height() -| footer_rows;

        if (y < body_end) {
            const p_st = phaseStyle(sel.phase, theme).withBg(bg).merge(.{ .attrs = .{ .bold = true } });
            const meta = std.mem.print(&line_buf, "{s} · {s} · step {d}/{d} · tools:{d} · {d}s", .{
                sel.id,
                sel.phase.label(),
                sel.steps,
                sel.max_steps,
                sel.tool_calls,
                sel.elapsed_s,
            }) catch sel.id;
            _ = inner.putText(0, y, unicode.truncateToWidth(meta, inner.width()).slice, p_st);
            y += 1;
        }
        if (y < body_end and sel.goal.len > 0) {
            const gl = std.mem.print(&line_buf, "Goal: {s}", .{sel.goal}) catch sel.goal;
            _ = inner.putText(0, y, unicode.truncateToWidth(gl, inner.width()).slice, card_st);
            y += 1;
        }
        if (y < body_end and sel.current_activity.len > 0) {
            const al = std.mem.print(&line_buf, "Now:  {s}", .{sel.current_activity}) catch sel.current_activity;
            _ = inner.putText(0, y, unicode.truncateToWidth(al, inner.width()).slice, theme.tool.withBg(bg));
            y += 1;
        }

        // 3. Recent actions / progress reports timeline.
        if (y + 1 < body_end and (sel.recent_actions.len > 0 or sel.reports.len > 0)) {
            const max_acts: usize = @min(sel.recent_actions.len, if (self.zoomed) @as(usize, 6) else @as(usize, 3));
            const act_start = sel.recent_actions.len - max_acts;
            for (sel.recent_actions[act_start..]) |act| {
                if (y >= body_end) break;
                const s = std.mem.print(&line_buf, "  ✓ {s}", .{act}) catch act;
                _ = inner.putText(0, y, unicode.truncateToWidth(s, inner.width()).slice, muted_st);
                y += 1;
            }
            if (sel.reports.len > 0 and y < body_end) {
                const rep = sel.reports[sel.reports.len - 1];
                const s = std.mem.print(&line_buf, "  ▸ report: {s}", .{rep}) catch rep;
                _ = inner.putText(0, y, unicode.truncateToWidth(s, inner.width()).slice, theme.info.withBg(bg));
                y += 1;
            }
        }

        // 4. Live trace stream (thinking / generating / tool output) or final summary/error.
        const trace_src = if (sel.live_trace.len > 0)
            sel.live_trace
        else if (sel.summary.len > 0)
            sel.summary
        else
            sel.err_msg;

        if (y < body_end and trace_src.len > 0) {
            if (y + 1 < body_end) {
                const lbl = if (sel.live_trace.len > 0) "Live trace:" else if (sel.summary.len > 0) "Summary:" else "Error:";
                _ = inner.putText(0, y, lbl, theme.accent_soft.withBg(bg));
                y += 1;
            }
            const trace_st = if (sel.err_msg.len > 0 and sel.live_trace.len == 0)
                theme.err.withBg(bg)
            else if (sel.phase == .thinking)
                theme.thought.withBg(bg)
            else
                card_st;
            renderWrappedTail(inner, y, body_end, trace_src, trace_st);
        }

        // 5. Optional inline steer prompt + bottom shortcut legend.
        if (self.steer_active and inner.height() >= 2) {
            const sy = inner.height() - 2;
            inner.fill(.{ .x = 0, .y = sy, .w = inner.width(), .h = 1 }, ' ', theme.selection);
            const prompt = std.mem.print(&line_buf, "Steer {s}> {s}▌", .{ sel.id, self.steer_text }) catch "Steer>";
            _ = inner.putText(0, sy, unicode.truncateToWidth(prompt, inner.width()).slice, theme.selection);
        }

        const hint = if (self.steer_active)
            "Enter send steer  ·  Esc cancel"
        else if (self.zoomed)
            "[m] Steer  [x] Cancel  [Esc/Enter] Unzoom"
        else
            "[↑↓] Sel [Enter] Zoom [m] Steer [x] Kill [Tab] Focus [Esc] Close";
        _ = inner.putText(0, inner.height() - 1, unicode.truncateToWidth(hint, inner.width()).slice, muted_st);
    }
};

fn phaseStyle(phase: AgentPhase, theme: style.Theme) style.Style {
    return switch (phase) {
        .idle => theme.muted,
        .thinking => theme.accent_soft,
        .generating => theme.success,
        .tool_call => theme.warning,
    };
}

fn statusIcon(status: protocol.TaskStatus, spinner: u21) u21 {
    return switch (status) {
        .running => spinner,
        .done => '✓',
        .failed => '✗',
        .cancelled => '⊘',
    };
}

fn extractOneLineTail(buf: *[1024]u8, src: []const u8, max_cols: u16) []const u8 {
    if (src.len == 0 or max_cols == 0) return "";
    // Normalize the last <=1024 bytes into a single printable line.
    const start = if (src.len > buf.len) blk: {
        var s = src.len - buf.len;
        while (s < src.len and (src[s] & 0xC0) == 0x80) : (s += 1) {}
        break :blk s;
    } else 0;
    var n: usize = 0;
    var prev_space = false;
    for (src[start..]) |b| {
        const is_ws = (b == '\n' or b == '\r' or b == '\t' or b == ' ');
        if (is_ws) {
            if (!prev_space and n > 0 and n < buf.len) {
                buf[n] = ' ';
                n += 1;
            }
            prev_space = true;
        } else if (n < buf.len) {
            buf[n] = b;
            n += 1;
            prev_space = false;
        }
    }
    const clean = std.mem.trim(u8, buf[0..n], " ");
    const w = unicode.displayWidth(clean);
    if (w <= max_cols) return clean;
    // Walk backward from the end accumulating exact UTF-8 display column width so
    // wide terminals and multi-byte UTF-8 text fill the entire available width cleanly.
    var cols_used: usize = 0;
    var pos: usize = clean.len;
    while (pos > 0) {
        var char_start = pos - 1;
        while (char_start > 0 and (clean[char_start] & 0xC0) == 0x80) : (char_start -= 1) {}
        const cw = unicode.displayWidth(clean[char_start..pos]);
        if (cols_used + cw > max_cols) break;
        cols_used += cw;
        pos = char_start;
    }
    return clean[pos..];
}

fn renderWrappedTail(surf: buffer.Surface, y0: u16, y1: u16, src: []const u8, st: style.Style) void {
    const avail_rows: usize = y1 -| y0;
    if (avail_rows == 0 or surf.width() < 4) return;
    const w = surf.width() -| 2;

    // Collect up to 32 wrapped lines into a fixed stack ring so we always show the newest tail.
    var ring: [32][]const u8 = undefined;
    var count: usize = 0;
    var head: usize = 0;

    var line_it = std.mem.splitScalar(u8, src, '\n');
    while (line_it.next()) |raw| {
        var rest = std.mem.trimEnd(u8, raw, "\r");
        if (rest.len == 0) {
            ring[head] = "";
            head = (head + 1) % ring.len;
            count = @min(ring.len, count + 1);
            continue;
        }
        while (rest.len > 0) {
            const cut = unicode.truncateToWidth(rest, w);
            const seg = if (cut.slice.len > 0) cut.slice else rest[0..1];
            ring[head] = seg;
            head = (head + 1) % ring.len;
            count = @min(ring.len, count + 1);
            rest = rest[seg.len..];
        }
    }

    const show = @min(count, avail_rows);
    const start = (head + ring.len - show) % ring.len;
    for (0..show) |i| {
        const idx = (start + i) % ring.len;
        _ = surf.putText(1, y0 + @as(u16, @intCast(i)), ring[idx], st);
    }
}

// ---- Unit tests ------------------------------------------------------------

test "LiveAgentStrip and AgentInspector render live phase, trace tail, and steer prompt cleanly" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(84, 22);
    screen.beginFrame();

    const strip: LiveAgentStrip = .{
        .active = true,
        .agent_id = "main",
        .phase = .thinking,
        .live_tail = "Checking KV cache eviction edge case in src/llm/sse.zig",
        .running_subagents = 1,
        .show_thoughts = true,
    };
    strip.render(screen.surface().sub(.{ .x = 0, .y = 0, .w = 84, .h = 1 }), style.Theme.dark);

    const actions = [_][]const u8{ "read(src/llm/sse.zig)", "bash(zig build test)" };
    const agents = [_]AgentView{.{
        .id = "t-1",
        .goal = "Audit memory leaks in sse.zig",
        .status = .running,
        .phase = .tool_call,
        .steps = 3,
        .max_steps = 12,
        .tool_calls = 2,
        .elapsed_s = 14,
        .current_activity = "bash(zig build test)",
        .live_trace = "All 43 tui tests passed.\nChecking leak counters...",
        .recent_actions = &actions,
    }};
    const insp: AgentInspector = .{
        .agents = &agents,
        .selected_idx = 0,
        .focused = true,
        .steer_active = true,
        .steer_text = "also check daemon routes",
    };
    insp.render(screen.surface().sub(.{ .x = 0, .y = 2, .w = 84, .h = 18 }), style.Theme.dark);

    const out = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, out, "[THINKING]") != null);
    try std.testing.expect(std.mem.find(u8, out, "eviction edge case in src/llm/sse.zig") != null);
    try std.testing.expect(std.mem.find(u8, out, "t-1") != null);
    try std.testing.expect(std.mem.find(u8, out, "TOOL CALL") != null);
    try std.testing.expect(std.mem.find(u8, out, "Checking leak counters...") != null);
    try std.testing.expect(std.mem.find(u8, out, "Steer t-1> also check daemon routes") != null);
}

test "LiveAgentStrip fills full wide terminal width with UTF-8 live transcript (#39)" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    const wide_w: u16 = 220;
    try screen.resize(wide_w, 2);
    screen.beginFrame();

    // Long French multi-byte transcript (>350 bytes) that used to truncate at 192 bytes.
    const long_tail =
        "Vérification complète de l'implémentation du streaming SSE, des résultats d'outils, " ++
        "de la mémoire /void/self/scratch et du rendu plein écran sur terminal large avec " ++
        "accents français éàçùêîô et un marqueur de fin très précis: END_WIDE_MARKER_220.";
    const strip: LiveAgentStrip = .{
        .active = true,
        .agent_id = "main",
        .phase = .generating,
        .live_tail = long_tail,
        .running_subagents = 0,
        .show_thoughts = true,
    };
    strip.render(screen.surface().sub(.{ .x = 0, .y = 0, .w = wide_w, .h = 1 }), style.Theme.dark);
    _ = try screen.diffToSlice();

    const row = try screen.frontRowTextAlloc(gpa, 0);
    defer gpa.free(row);
    try std.testing.expect(std.mem.find(u8, row, "END_WIDE_MARKER_220.") != null);
    try std.testing.expect(std.mem.find(u8, row, "Alt+A agents") != null);
    // Verify the live snippet actually used >170 columns (not capped at old ~130-160 cols).
    const trimmed_end = std.mem.trimEnd(u8, row, " ");
    try std.testing.expect(unicode.displayWidth(trimmed_end) >= wide_w - 2);
    // Verify full background fill across 0..wide_w.
    const expected_bg = style.Theme.dark.code_block.bg;
    for (0..wide_w) |x| {
        try std.testing.expectEqual(expected_bg, screen.front.items[x].style.bg);
    }
}
