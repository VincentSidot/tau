//! Pure rendering helpers for `tau chat`: top header bar, bottom status bar,
//! and virtualized `ScrollView` transcript builder (Markdown, math PNGs, thoughts, images).

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;
const TelemetrySnapshot = chat_stream.TelemetrySnapshot;
const ChatEntry = chat_stream.ChatEntry;
const EntryImage = chat_stream.EntryImage;

/// Stack buffers backing zero-allocation status bar formatting.
pub const StatusBarBuffers = struct {
    left: [192]u8 = undefined,
    right: [112]u8 = undefined,
};

/// Formats the bottom status bar (`<model> · ctx <used>/<max> · <tps> tok/s · [PHASE] agents:<N>` | `<guard> · effort:<lvl> · math:<mode> · th:<on|off>`),
/// adapting right-side verbosity to `avail_w` so left telemetry (`agents:N`) is never clipped.
pub fn formatStatusBar(
    bufs: *StatusBarBuffers,
    size_class: tui.layout.SizeClass,
    avail_w: u16,
    telemetry: *const TelemetrySnapshot,
    fallback_model: ?[]const u8,
    ctx_used_tokens: u64,
    last_turn_tps: f64,
    streaming: bool,
    spinner_glyph: u21,
    active_phase: protocol.TaskPhase,
    reasoning_effort: ?[]const u8,
    show_thoughts: bool,
    math_mode: tui.widgets.math_png.MathRenderMode,
    legend: []const u8,
    sandbox_badge: []const u8,
) tui.widgets.StatusBar {
    return formatStatusBarWithLoading(
        bufs,
        size_class,
        avail_w,
        telemetry,
        fallback_model,
        "",
        ctx_used_tokens,
        last_turn_tps,
        streaming,
        spinner_glyph,
        active_phase,
        reasoning_effort,
        show_thoughts,
        math_mode,
        legend,
        sandbox_badge,
    );
}

/// Formats the bottom status bar with an optional live `loading_model` hot-swap indicator (`#27`).
pub fn formatStatusBarWithLoading(
    bufs: *StatusBarBuffers,
    size_class: tui.layout.SizeClass,
    avail_w: u16,
    telemetry: *const TelemetrySnapshot,
    fallback_model: ?[]const u8,
    loading_model: []const u8,
    ctx_used_tokens: u64,
    last_turn_tps: f64,
    streaming: bool,
    spinner_glyph: u21,
    active_phase: protocol.TaskPhase,
    reasoning_effort: ?[]const u8,
    show_thoughts: bool,
    math_mode: tui.widgets.math_png.MathRenderMode,
    legend: []const u8,
    sandbox_badge: []const u8,
) tui.widgets.StatusBar {
    const raw_model = if (telemetry.modelSlice().len > 0)
        telemetry.modelSlice()
    else
        fallback_model orelse "none";
    const is_unloaded = raw_model.len == 0 or std.mem.eql(u8, raw_model, "none");
    const model_cap: usize = switch (size_class) {
        .compact => 14,
        .medium => 18,
        .wide => 26,
    };
    const model = if (is_unloaded) "unloaded" else clipModelName(raw_model, model_cap);

    const used_toks: u64 = if (ctx_used_tokens > 0) ctx_used_tokens else telemetry.kv_used_tokens;
    var used_b: [20]u8 = undefined;
    var max_b: [20]u8 = undefined;
    const used_s = protocol.fmt.formatTokensCompact(&used_b, used_toks);
    const max_s = if (telemetry.max_ctx > 0) protocol.fmt.formatTokensCompact(&max_b, telemetry.max_ctx) else "?";

    const tps: f64 = if (telemetry.decode_tps > 0.1) telemetry.decode_tps else last_turn_tps;
    const main_busy: u32 = if (streaming) 1 else 0;
    const agents: u32 = @max(telemetry.running_tasks + main_busy, telemetry.active_slots);

    const show_spin = streaming or loading_model.len > 0;
    var sp_buf: [5]u8 = undefined;
    const sp_prefix: []const u8 = if (show_spin) blk: {
        const n = std.unicode.utf8Encode(spinner_glyph, sp_buf[0..4]) catch 0;
        if (n > 0) {
            sp_buf[n] = ' ';
            break :blk sp_buf[0 .. n + 1];
        }
        break :blk "";
    } else "";

    var auto_buf: [40]u8 = undefined;
    const auto_suffix: []const u8 = if (telemetry.loop_max > 0 and telemetry.active_crons > 0)
        (std.mem.print(&auto_buf, " · ↻ {d}/{d} · ⏱ {d}", .{ telemetry.loop_iter, telemetry.loop_max, telemetry.active_crons }) catch "")
    else if (telemetry.loop_max > 0)
        (std.mem.print(&auto_buf, " · ↻ {d}/{d}", .{ telemetry.loop_iter, telemetry.loop_max }) catch "")
    else if (telemetry.active_crons > 0)
        (std.mem.print(&auto_buf, " · ⏱ {d}", .{telemetry.active_crons}) catch "")
    else
        "";

    const left = if (loading_model.len > 0) blk: {
        const lm = clipModelName(loading_model, model_cap);
        break :blk if (std.mem.eql(u8, loading_model, "unloading"))
            (std.mem.print(&bufs.left, "{s}unloading model…", .{sp_prefix}) catch "unloading…")
        else
            (std.mem.print(&bufs.left, "{s}loading {s}…", .{ sp_prefix, lm }) catch lm);
    } else if (is_unloaded and telemetry.max_ctx == 0) blk: {
        break :blk if (size_class == .compact)
            (std.mem.print(&bufs.left, "unloaded {s}{s} a:{d}", .{ sp_prefix, active_phase.shortLabel(), agents }) catch "unloaded")
        else
            (std.mem.print(&bufs.left, "model: unloaded · (/model) · {s}[{s}] agents:{d}{s}", .{ sp_prefix, active_phase.label(), agents, auto_suffix }) catch "model: unloaded");
    } else if (size_class == .compact)
        std.mem.print(&bufs.left, "{s} {s}/{s} {d:.0}t/s {s}{s} a:{d}", .{
            model, used_s, max_s, tps, sp_prefix, active_phase.shortLabel(), agents,
        }) catch model
    else
        std.mem.print(&bufs.left, "{s} · ctx {s}/{s} · {d:.1} tok/s · {s}[{s}] agents:{d}{s}", .{
            model, used_s, max_s, tps, sp_prefix, active_phase.label(), agents, auto_suffix,
        }) catch model;

    const effort_full = reasoning_effort orelse "default";
    const effort_short = reasoning_effort orelse "def";
    const sb_pre = if (sandbox_badge.len > 0) sandbox_badge else "";
    const sb_sep = if (sandbox_badge.len > 0) " · " else "";
    const th_s = if (show_thoughts) "on" else "off";
    const left_w = tui.unicode.displayWidth(left);
    const budget: usize = if (avail_w > left_w + 4) avail_w - left_w - 4 else 0;

    const right = formatRightAdaptive(&bufs.right, size_class, budget, sb_pre, sb_sep, effort_full, effort_short, math_mode.label(), th_s);

    return .{
        .left = left,
        .center = if (size_class == .wide) legend else "",
        .right = right,
    };
}

fn formatRightAdaptive(
    buf: *[112]u8,
    size_class: tui.layout.SizeClass,
    budget: usize,
    sb_pre: []const u8,
    sb_sep: []const u8,
    effort_full: []const u8,
    effort_short: []const u8,
    math_lbl: []const u8,
    th_s: []const u8,
) []const u8 {
    if (size_class == .wide) {
        const full = std.mem.print(buf, "{s}{s}effort:{s} · {s} · th:{s}", .{ sb_pre, sb_sep, effort_full, math_lbl, th_s }) catch math_lbl;
        if (tui.unicode.displayWidth(full) <= budget) return full;
    }
    if (size_class != .compact) {
        const med = std.mem.print(buf, "{s}{s}eff:{s} · {s} · th:{s}", .{ sb_pre, sb_sep, effort_short, math_lbl, th_s }) catch math_lbl;
        if (tui.unicode.displayWidth(med) <= budget) return med;
        const tight = std.mem.print(buf, "{s}{s}eff:{s} · th:{s}", .{ sb_pre, sb_sep, effort_short, th_s }) catch math_lbl;
        if (tui.unicode.displayWidth(tight) <= budget) return tight;
    }
    return std.mem.print(buf, "{s}{s}eff:{s}", .{ sb_pre, sb_sep, effort_short }) catch math_lbl;
}

fn clipModelName(name: []const u8, max_len: usize) []const u8 {
    const base = protocol.fmt.shortModelName(name);
    return if (base.len > max_len) base[0..max_len] else base;
}

/// Renders the top 1-2 line session header bar for `tau chat`.
pub fn renderHeader(
    surf: tui.buffer.Surface,
    theme: tui.style.Theme,
    session_id: []const u8,
    branch: []const u8,
    streaming: bool,
    spinner_glyph: u21,
    has_staged_image: bool,
) void {
    if (surf.width() == 0 or surf.height() == 0) return;
    var x: u16 = 1;
    x += surf.putText(x, 0, "tau chat", theme.accent);
    x += surf.putText(x, 0, " · ", theme.muted);
    const sid_short = session_id[0..@min(session_id.len, 14)];
    x += surf.putText(x, 0, sid_short, theme.text);
    x += surf.putText(x, 0, " [", theme.muted);
    x += surf.putText(x, 0, branch, theme.accent_soft);
    x += surf.putText(x, 0, "]", theme.muted);
    if (protocol.isPrivateSessionId(session_id)) {
        x += surf.putText(x, 0, " · ", theme.muted);
        x += surf.putText(x, 0, "PRIVATE", theme.warning.merge(.{ .attrs = .{ .bold = true } }));
    }

    if (streaming) {
        x += surf.putText(x, 0, "  ", theme.muted);
        surf.putChar(x, 0, spinner_glyph, theme.warning);
        x += 1;
        x += surf.putText(x, 0, " streaming…", theme.warning);
    }
    if (has_staged_image) {
        x += surf.putText(x, 0, "  [img staged]", theme.info);
    }
    if (surf.height() >= 2) {
        surf.drawHLine(0, 1, surf.width(), '─', theme.border);
    }
}

/// Rebuilds the virtualized `ScrollView` transcript from `entries` (Markdown, math PNGs, thoughts, images).
pub fn rebuildTranscript(
    gpa: Allocator,
    io: std.Io,
    scroll: *tui.widgets.ScrollView,
    entries: []const ChatEntry,
    show_thoughts: bool,
    math_mode: tui.widgets.math_png.MathRenderMode,
    math_cache: *tui.widgets.math_png.MathPngCache,
    max_w: u16,
    theme: tui.style.Theme,
    cell_metrics: tui.graphics.CellMetrics,
    kitty_on: bool,
) Allocator.Error!void {
    scroll.clearRetainingCapacity();
    if (entries.len == 0) {
        try scroll.pushBlank(gpa);
        try scroll.pushLine(gpa, "  Welcome to tau chat — raw TUI mode. Type a message or /help.", theme.muted);
        return;
    }

    var placement_seq: u32 = 1;
    for (entries) |entry| {
        switch (entry.role) {
            .user => {
                try scroll.pushLine(gpa, "you", theme.user_label);
                try scroll.pushWrapped(gpa, entry.text.items, max_w, "  ", theme.text);
                try appendEntryImages(gpa, scroll, entry.images.items, max_w, cell_metrics, kitty_on, &placement_seq);
                try scroll.pushBlank(gpa);
            },
            .assistant => {
                try scroll.pushLine(gpa, "tau", theme.assistant_label);
                var prev_kind: ?chat_stream.EntryBlock.Kind = null;
                for (entry.blocks.items) |blk| {
                    switch (blk.kind) {
                        .thought => {
                            const body = std.mem.trim(u8, blk.body.items, "\r\n");
                            if (std.mem.trim(u8, body, " \t\r\n").len == 0) continue;
                            if (prev_kind != null and prev_kind.? != .thought) try scroll.pushBlank(gpa);
                            var hdr_buf: [112]u8 = undefined;
                            const arrow: []const u8 = if (show_thoughts) "▾" else "▸";
                            const budget_s: []const u8 = if (entry.thinking_budget_hit) " · thought budget reached" else "";
                            const hdr = std.mem.print(&hdr_buf, "  {s} thoughts ({d} bytes{s}, Ctrl+T to toggle)", .{ arrow, blk.body.items.len, budget_s }) catch "  ▸ thoughts";
                            try scroll.pushLine(gpa, hdr, theme.muted);
                            if (show_thoughts) {
                                try scroll.pushWrapped(gpa, body, max_w, "    ", theme.thought);
                            }
                            prev_kind = .thought;
                        },
                        .tool => {
                            if (blk.body.items.len == 0) continue;
                            if (prev_kind != null and prev_kind.? != .thought) try scroll.pushBlank(gpa);
                            try appendHighlightedTools(gpa, scroll, blk.body.items, max_w, theme);
                            prev_kind = .tool;
                        },
                        .text => {
                            const body = std.mem.trim(u8, blk.body.items, "\r\n");
                            if (std.mem.trim(u8, body, " \t\r\n").len == 0) continue;
                            if (prev_kind != null and prev_kind.? != .thought) try scroll.pushBlank(gpa);
                            try tui.widgets.markdown.appendMarkdownWithOptions(
                                gpa,
                                scroll,
                                body,
                                max_w,
                                "  ",
                                theme,
                                .{
                                    .math_mode = math_mode,
                                    .math_cache = math_cache,
                                    .io = io,
                                    .kitty_graphics = kitty_on,
                                    .cell_metrics = cell_metrics,
                                    .placement_seq = &placement_seq,
                                },
                            );
                            prev_kind = .text;
                        },
                    }
                }
                if (entry.blocks.items.len == 0 and entry.text.items.len > 0) {
                    try tui.widgets.markdown.appendMarkdownWithOptions(
                        gpa,
                        scroll,
                        entry.text.items,
                        max_w,
                        "  ",
                        theme,
                        .{
                            .math_mode = math_mode,
                            .math_cache = math_cache,
                            .io = io,
                            .kitty_graphics = kitty_on,
                            .cell_metrics = cell_metrics,
                            .placement_seq = &placement_seq,
                        },
                    );
                }
                try appendEntryImages(gpa, scroll, entry.images.items, max_w, cell_metrics, kitty_on, &placement_seq);
                if (entry.stop_warning.items.len > 0) {
                    try scroll.pushWrapped(gpa, entry.stop_warning.items, max_w, "  ", theme.warning);
                }
                if (entry.meta.items.len > 0) {
                    try scroll.pushLine(gpa, entry.meta.items, theme.muted);
                }
                try scroll.pushBlank(gpa);
            },
            .system => {
                try scroll.pushWrapped(gpa, entry.text.items, max_w, "  ", theme.warning);
                try appendEntryImages(gpa, scroll, entry.images.items, max_w, cell_metrics, kitty_on, &placement_seq);
                try scroll.pushBlank(gpa);
            },
            .shell => {
                const hdr = if (entry.meta.items.len > 0) entry.meta.items else "$";
                const hdr_st = if (std.mem.find(u8, hdr, "(exit=0)") != null)
                    theme.success
                else if (std.mem.find(u8, hdr, "(exit=") != null)
                    theme.err
                else
                    theme.warning;
                try scroll.pushLine(gpa, hdr, hdr_st);
                if (entry.text.items.len > 0) {
                    try tui.widgets.markdown.appendMarkdownWithOptions(
                        gpa,
                        scroll,
                        entry.text.items,
                        max_w,
                        "  ",
                        theme,
                        .{
                            .math_mode = math_mode,
                            .math_cache = math_cache,
                            .io = io,
                            .kitty_graphics = kitty_on,
                            .cell_metrics = cell_metrics,
                            .placement_seq = &placement_seq,
                        },
                    );
                }
                try scroll.pushBlank(gpa);
            },
        }
    }
}

fn appendHighlightedTools(
    gpa: Allocator,
    scroll: *tui.widgets.ScrollView,
    tools_text: []const u8,
    max_w: u16,
    theme: tui.style.Theme,
) Allocator.Error!void {
    const syntax = tui.widgets.syntax;
    const bg = theme.code_block.bg;
    var lisp_depth: u8 = 0;
    var it = std.mem.splitScalar(u8, tools_text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "  lisp| ")) {
            const code = tui.unicode.truncateToWidth(line["  lisp| ".len..], max_w -| 6).slice;
            _ = try scroll.beginLine(gpa, bg);
            try scroll.pushRun(gpa, "  ", theme.text);
            try scroll.pushRun(gpa, "│ ", theme.border.withBg(bg));
            try syntax.emitHighlightedLine(gpa, scroll, code, .lisp, bg, theme, &lisp_depth);
            continue;
        }
        if (std.mem.startsWith(u8, line, "  sh| ")) {
            const cmd = tui.unicode.truncateToWidth(line["  sh| ".len..], max_w -| 6).slice;
            _ = try scroll.beginLine(gpa, bg);
            try scroll.pushRun(gpa, "  ", theme.text);
            try scroll.pushRun(gpa, "$ ", theme.accent_soft.withBg(bg));
            var dummy: u8 = 0;
            try syntax.emitHighlightedLine(gpa, scroll, cmd, .sh, bg, theme, &dummy);
            continue;
        }
        lisp_depth = 0;
        _ = try scroll.beginLine(gpa, .default);
        try scroll.pushRun(gpa, "  ", theme.text);
        if (std.mem.startsWith(u8, line, "▶ ")) {
            try scroll.pushRun(gpa, "▶ ", theme.tool);
            const rest = line["▶ ".len..];
            if (std.mem.findScalar(u8, rest, '(')) |open_p| {
                try scroll.pushRun(gpa, rest[0..open_p], theme.accent.merge(.{ .attrs = .{ .bold = true } }));
                try scroll.pushRun(gpa, "(", theme.border);
                const inner_raw = rest[open_p + 1 ..];
                const has_close = inner_raw.len > 0 and inner_raw[inner_raw.len - 1] == ')';
                const inner = if (has_close) inner_raw[0 .. inner_raw.len - 1] else inner_raw;
                const cut = tui.unicode.truncateToWidth(inner, max_w -| @as(u16, @intCast(@min(open_p + 6, max_w)))).slice;
                var dummy: u8 = 0;
                try syntax.emitHighlightedLine(gpa, scroll, cut, .json, .default, theme, &dummy);
                if (has_close) try scroll.pushRun(gpa, ")", theme.border);
            } else {
                try scroll.pushRun(gpa, rest, theme.accent.merge(.{ .attrs = .{ .bold = true } }));
            }
        } else {
            try scroll.pushRun(gpa, tui.unicode.truncateToWidth(line, max_w -| 2).slice, theme.tool);
        }
    }
}

fn appendEntryImages(
    gpa: Allocator,
    scroll: *tui.widgets.ScrollView,
    imgs: []const EntryImage,
    max_w: u16,
    cell_metrics: tui.graphics.CellMetrics,
    kitty_on: bool,
    placement_seq: *u32,
) Allocator.Error!void {
    for (imgs) |img| {
        if (img.px_w == 0 or img.px_h == 0) continue;
        const fitted = tui.graphics.computeAspectCells(
            img.px_w,
            img.px_h,
            @min(max_w -| 4, 48),
            14,
            cell_metrics,
            .contain,
        );
        if (fitted.cols > 0 and fitted.rows > 0) {
            try scroll.pushImage(gpa, .{
                .start_row = 0,
                .indent_cols = 2,
                .image_id = img.image_id,
                .placement_id = placement_seq.*,
                .full_cols = fitted.cols,
                .full_rows = fitted.rows,
                .px_w = img.px_w,
                .px_h = img.px_h,
                .label = img.label,
                .kitty_graphics = kitty_on,
            });
            placement_seq.* += 1;
        }
    }
}

test "rebuildTranscript preserves chronological thought/text/tool interleaving across multi-step turns" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var entry: ChatEntry = .{ .role = .assistant };
    defer entry.deinit(gpa);
    try entry.appendThought(gpa, "step 1 plan");
    try entry.appendText(gpa, "First commentary.");
    try entry.appendToolLine(gpa, "▶ read({\"path\": \"/void/manual/index\"})");
    try entry.appendToolLine(gpa, "✓ read (exit=0)");
    try entry.appendThought(gpa, "step 2 plan");
    try entry.appendText(gpa, "Second commentary.");
    try entry.appendToolLine(gpa, "▶ eval\n  lisp| (sys/status)");
    try entry.appendToolLine(gpa, "✓ eval (exit=0)");
    try entry.appendText(gpa, "Final answer.");

    var scroll: tui.widgets.ScrollView = .{};
    defer scroll.deinit(gpa);
    var math_cache: tui.widgets.math_png.MathPngCache = .{};
    defer math_cache.deinit(gpa);

    try rebuildTranscript(
        gpa,
        io,
        &scroll,
        &.{entry},
        false,
        .png_hd,
        &math_cache,
        100,
        tui.style.Theme.dark,
        .{},
        false,
    );

    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(gpa);
    for (scroll.lines.items) |ln| {
        row_buf.clearRetainingCapacity();
        const runs = scroll.runs.items[ln.run_start .. ln.run_start + ln.run_count];
        for (runs) |r| {
            try row_buf.appendSlice(gpa, scroll.text_pool.items[r.byte_start .. r.byte_start + r.byte_len]);
        }
        try lines.append(gpa, try gpa.dupe(u8, row_buf.items));
    }

    const find_idx = struct {
        fn call(all: []const []u8, needle: []const u8, after: usize) ?usize {
            for (all[after..], after..) |ln, idx| {
                if (std.mem.find(u8, ln, needle) != null) return idx;
            }
            return null;
        }
    }.call;

    const i_th1 = find_idx(lines.items, "▸ thoughts", 0) orelse return error.TestUnexpectedResult;
    const i_txt1 = find_idx(lines.items, "First commentary.", i_th1 + 1) orelse return error.TestUnexpectedResult;
    const i_read = find_idx(lines.items, "read(", i_txt1 + 1) orelse return error.TestUnexpectedResult;
    const i_th2 = find_idx(lines.items, "▸ thoughts", i_read + 1) orelse return error.TestUnexpectedResult;
    const i_txt2 = find_idx(lines.items, "Second commentary.", i_th2 + 1) orelse return error.TestUnexpectedResult;
    const i_eval = find_idx(lines.items, "(sys/status)", i_txt2 + 1) orelse return error.TestUnexpectedResult;
    const i_final = find_idx(lines.items, "Final answer.", i_eval + 1) orelse return error.TestUnexpectedResult;
    try std.testing.expect(i_th1 < i_txt1 and i_txt1 < i_read and i_read < i_th2 and i_th2 < i_txt2 and i_txt2 < i_eval and i_eval < i_final);
    try std.testing.expect(find_idx(lines.items, "First commentary.Second commentary.", 0) == null);
}

test "formatStatusBarWithLoading handles unloaded daemon (max_ctx=0) and live hot-swap indicator" {
    var bufs: StatusBarBuffers = .{};
    var snap: TelemetrySnapshot = .{};
    snap.setModel("none");
    snap.max_ctx = 0;

    const bar_unloaded = formatStatusBarWithLoading(
        &bufs,
        .wide,
        140,
        &snap,
        null,
        "",
        0,
        0.0,
        false,
        '⠋',
        .idle,
        null,
        false,
        .png_hd,
        "",
        "",
    );
    try std.testing.expect(std.mem.find(u8, bar_unloaded.left, "model: unloaded") != null);

    const bar_loading = formatStatusBarWithLoading(
        &bufs,
        .wide,
        140,
        &snap,
        null,
        "qwen4-35b-a3b",
        0,
        0.0,
        false,
        '⠋',
        .idle,
        null,
        false,
        .png_hd,
        "",
        "",
    );
    try std.testing.expect(std.mem.find(u8, bar_loading.left, "loading qwen4-35b-a3b…") != null);
}

/// Formats an inline warning badge for abnormal turn termination (`#30`):
/// `repetition_loop`, `max_tokens` truncation, or `max_steps_reached`.
pub fn formatStopWarningAlloc(
    gpa: Allocator,
    stop_reason: ?protocol.StopReason,
    loop_metrics: ?protocol.LoopMetrics,
    max_steps_reached: bool,
    steps: u32,
) Allocator.Error!?[]u8 {
    if (stop_reason) |sr| switch (sr) {
        .repetition_loop => {
            if (loop_metrics) |lm| {
                const pct: u32 = @intFromFloat(@round(@max(@as(f32, 0.0), @min(@as(f32, 1.0), lm.unique_ngram_ratio)) * 100.0));
                return try gpa.print(
                    "⚠ Stopped repetition loop (period={d} tok, unique 8-grams={d}%, H={d:.3})",
                    .{ lm.period_tokens, pct, lm.mean_entropy },
                );
            }
            return try gpa.dupe(u8, "⚠ Stopped repetition loop");
        },
        .max_tokens => return try gpa.dupe(u8, "⚠ Output truncated at max_tokens — reply may be incomplete"),
        else => {},
    };
    if (max_steps_reached) {
        return try gpa.print("⚠ Paused at max_steps ({d}) — send a message to continue", .{steps});
    }
    return null;
}

test "formatStopWarningAlloc formats repetition_loop, max_tokens, and max_steps warnings" {
    const gpa = std.testing.allocator;
    const w_loop = (try formatStopWarningAlloc(gpa, .repetition_loop, .{
        .window_tokens = 256,
        .unique_ngram_ratio = 0.14,
        .period_tokens = 38,
        .mean_entropy = 0.012,
    }, false, 1)).?;
    defer gpa.free(w_loop);
    try std.testing.expectEqualStrings("⚠ Stopped repetition loop (period=38 tok, unique 8-grams=14%, H=0.012)", w_loop);

    const w_trunc = (try formatStopWarningAlloc(gpa, .max_tokens, null, false, 1)).?;
    defer gpa.free(w_trunc);
    try std.testing.expect(std.mem.find(u8, w_trunc, "Output truncated at max_tokens") != null);

    const w_steps = (try formatStopWarningAlloc(gpa, .tool_calls, null, true, 16)).?;
    defer gpa.free(w_steps);
    try std.testing.expect(std.mem.find(u8, w_steps, "Paused at max_steps (16)") != null);

    try std.testing.expect((try formatStopWarningAlloc(gpa, .eos, null, false, 1)) == null);
}
