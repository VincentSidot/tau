//! 2-pass responsive layout, status bar, transcript rendering, and modal/popover
//! overlays for the interactive `tau chat` TUI.

const std = @import("std");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");
const chat_render = @import("chat_render.zig");
const chat_tui = @import("chat_tui.zig");
const chat_tui_keys = @import("chat_tui_keys.zig");

const log = std.log.scoped(.chat);

/// Renders one complete responsive `tau chat` frame onto `surf`.
pub fn renderView(self: *const chat_tui.ChatTuiModel, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
    const mut_self: *chat_tui.ChatTuiModel = @constCast(self);
    const full: tui.buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
    const avail = tui.layout.SizeLimits.fromRect(full);
    const size_class = avail.class();

    const header_h: u16 = if (size_class == .compact) 1 else 2;
    const header_hint: tui.layout.SizeHint = .{
        .min = .{ .w = 10, .h = 1 },
        .preferred = .{ .w = avail.max_w, .h = header_h },
        .max = .{ .w = avail.max_w, .h = 2 },
        .priority = 120,
    };

    var pending_buf: [192]u8 = undefined;
    var toast_text: []const u8 = self.toast_buf[0..self.toast_len];
    var toast_lvl = self.toast_level;
    if (toast_text.len == 0) {
        if (self.pending_steer) |ps| {
            const clip = tui.unicode.truncateToWidth(ps.text, 48).slice;
            toast_text = if (self.queued_messages.items.len > 0)
                std.mem.print(&pending_buf, "↪ steer: \"{s}\" · queued:{d}  [Ctrl+X s send now · Ctrl+X p promote]", .{ clip, self.queued_messages.items.len }) catch "↪ steer pending"
            else
                std.mem.print(&pending_buf, "↪ steer: \"{s}\"  [Ctrl+X s send now · Ctrl+X e edit]", .{clip}) catch "↪ steer pending";
            toast_lvl = .info;
        } else if (self.queued_messages.items.len > 0) {
            const clip = tui.unicode.truncateToWidth(self.queued_messages.items[0].text, 48).slice;
            toast_text = std.mem.print(&pending_buf, "⏳ queued ({d}): \"{s}\"  [Ctrl+X p promote · Ctrl+X s send now · Ctrl+X q clear]", .{ self.queued_messages.items.len, clip }) catch "⏳ queued";
            toast_lvl = .info;
        }
    }
    const toast: tui.widgets.Toast = .{
        .text = toast_text,
        .level = toast_lvl,
    };
    const live_strip = self.agents.buildLiveStrip(self.streaming, self.spinner.glyph(), self.state.show_thoughts);
    var status_bufs: chat_stream.StatusBarBuffers = .{};
    var sb_badge_buf: [48]u8 = undefined;
    const sb_badge = self.sandbox_badge.formatBadge(&sb_badge_buf);
    const status = chat_render.formatStatusBarWithLoading(
        &status_bufs,
        size_class,
        full.w,
        &self.telemetry,
        self.model_ui.activeModelSlice() orelse self.state.model,
        self.model_ui.loadingSlice(),
        self.ctx_used_tokens,
        self.last_turn_tps,
        self.streaming,
        self.spinner.glyph(),
        self.agents.activePhase(self.streaming),
        self.state.reasoning,
        self.state.show_thoughts,
        self.math_mode,
        chat_tui_keys.chat_keys.legend,
        sb_badge,
    );

    const rects = tui.layout.solveVertical(full, .{
        .header = header_hint,
        .body = self.scroll.measure(avail),
        .toast = toast.measure(avail),
        .live = live_strip.measure(avail),
        .input = self.editor.measure(avail),
        .status = status.measure(avail),
    });

    chat_stream.renderHeader(
        surf.sub(rects.header),
        theme,
        self.state.session_id,
        self.state.branch,
        self.streaming,
        self.spinner.glyph(),
        self.state.staged_image != null,
    );

    // Adaptive body split: full chat, side-by-side (>=116 cols), stacked above chat (<116 cols), or zoom/modal.
    const split = self.agents.computeBodyRects(rects.body);
    if (!split.chat_rect.isEmpty()) {
        mut_self.scroll.last_viewport_rows = split.chat_rect.h;
        const body_w: u16 = if (split.chat_rect.w > 2) split.chat_rect.w - 1 else split.chat_rect.w;
        const kitty_on = surf.screen.kitty_graphics;
        if (mut_self.rendered_version != self.doc_version or
            mut_self.rendered_width != body_w or
            mut_self.rendered_kitty != kitty_on)
        {
            chat_stream.rebuildTranscript(
                self.gpa,
                self.state.io,
                &mut_self.scroll,
                self.entries.items,
                self.state.show_thoughts,
                self.math_mode,
                &mut_self.math_cache,
                body_w,
                theme,
                surf.screen.cell_metrics,
                kitty_on,
            ) catch |err| {
                log.warn("chat transcript rebuild failed: {t}", .{err});
            };
            mut_self.rendered_version = self.doc_version;
            mut_self.rendered_width = body_w;
            mut_self.rendered_kitty = kitty_on;
        }
        // Re-upload any math or feed PNGs whose last placement previously vanished (Ghostty safety).
        var van_buf: [32]u32 = undefined;
        const vanished = surf.screen.drainVanishedImageIds(&van_buf);
        if (vanished.len > 0) {
            mut_self.math_cache.markVanished(vanished);
            for (mut_self.entries.items) |*e| {
                for (e.images.items) |*img| {
                    for (vanished) |vid| {
                        if (img.image_id == vid) img.needs_reupload = true;
                    }
                }
            }
        }
        self.scroll.render(surf.sub(split.chat_rect), theme);
        if (kitty_on) {
            mut_self.math_cache.flushUploads(surf.screen) catch |err| {
                log.warn("math PNG upload flush failed: {t}", .{err});
            };
            for (mut_self.entries.items) |*e| {
                for (e.images.items) |*img| {
                    if (img.needs_reupload and img.png_bytes.len > 0 and surf.screen.hasBackPlacementForImage(img.image_id)) {
                        surf.screen.queueImageUploadDirect(img.image_id, .png, img.px_w, img.px_h, img.png_bytes) catch |err| {
                            log.warn("feed PNG re-upload failed: {t}", .{err});
                        };
                        img.needs_reupload = false;
                    }
                }
            }
        }
    }
    if (!split.panel_rect.isEmpty()) {
        var views_buf: [32]tui.widgets.agent_inspector.AgentView = undefined;
        const views = self.agents.collectViews(&views_buf, self.streaming);
        const insp: tui.widgets.AgentInspector = .{
            .agents = views,
            .selected_idx = self.agents.selected_idx,
            .focused = self.agents.focused,
            .zoomed = self.agents.zoomed,
            .is_modal = split.is_modal,
            .steer_active = self.agents.steer_active,
            .steer_text = self.agents.steer_buf[0..self.agents.steer_len],
            .spinner_glyph = self.spinner.glyph(),
        };
        insp.render(surf.sub(split.panel_rect), theme);
    }

    if (!rects.toast.isEmpty()) toast.render(surf.sub(rects.toast), theme);
    if (!rects.live.isEmpty()) live_strip.render(surf.sub(rects.live), theme);
    const is_bang_shell = std.mem.startsWith(u8, std.mem.trimStart(u8, self.editor.slice(), " \t"), "!");
    mut_self.editor.prompt = if (is_bang_shell) "$ " else "❯ ";
    mut_self.editor.title = if (is_bang_shell) "shell (!cmd)" else "";
    mut_self.editor.busy_spinner = if (self.streaming or self.shell_running) self.spinner.glyph() else null;
    mut_self.editor.placeholder = if (self.streaming)
        "Steer next step (Enter) · !cmd shell · /queue · Shift+Enter newline · Ctrl+P"
    else
        "Message tau… (Enter send, !cmd shell, Shift+Enter newline, Ctrl+V paste, Ctrl+P)";
    if (!rects.input.isEmpty()) self.editor.render(surf.sub(rects.input), theme);
    if (!rects.status.isEmpty()) status.render(surf.sub(rects.status), theme);

    // Interactive Shell Elevation Approval Modal (`1..5` + deny reason + scrollable details) overlays everything when active.
    if (self.approval_modal.open) {
        const ah = self.approval_modal.measure(avail);
        const arect = tui.layout.centeredModal(full, ah.preferred.w, ah.preferred.h);
        if (!arect.isEmpty()) mut_self.approval_modal.render(surf.sub(arect), theme);
        return;
    }

    // Top-of-screen VS Code-style Command Palette (`Ctrl+P` / `Alt+P`) overlays everything when open.
    if (self.palette.open) {
        const prect = self.palette.computeRect(full);
        if (!prect.isEmpty()) {
            self.palette.render(surf.sub(prect), theme);
        }
        return;
    }

    // Centered interactive `/model` preset picker modal.
    if (self.model_ui.modal.open) {
        const mh = self.model_ui.modal.measure(avail);
        const mrect = tui.layout.centeredModal(full, mh.preferred.w, mh.preferred.h);
        if (!mrect.isEmpty()) self.model_ui.modal.render(surf.sub(mrect), theme);
        return;
    }

    // Centered `/usage` modal popup takes priority over bottom popovers when open.
    if (self.usage_modal_open) {
        const modal: tui.widgets.UsageModal = .{
            .stats = self.session_stats,
            .telemetry = self.telemetry.toModalData(
                self.state.model,
                self.state.session_id,
                self.state.branch,
                self.streaming,
            ),
        };
        const mh = modal.measure(avail);
        const mrect = tui.layout.centeredModal(full, mh.preferred.w, mh.preferred.h);
        mut_self.usage_modal_rect = mrect;
        if (!mrect.isEmpty()) {
            modal.render(surf.sub(mrect), theme);
        }
        return;
    }
    mut_self.usage_modal_rect = .empty;

    // Floating `/slash` autocomplete popup OR Claude-Code-style attachment popover
    // (triggered when hovering or placing cursor on `[Image #N]` / `[Pasted text #N]`).
    if (self.autocomplete_open and self.autocomplete.matchCount() > 0) {
        const ac_hint = self.autocomplete.measure(avail);
        const pop_rect = tui.layout.popupAbove(full, rects.input, ac_hint.preferred.w, ac_hint.preferred.h);
        if (!pop_rect.isEmpty()) {
            self.autocomplete.render(surf.sub(pop_rect), theme);
        }
    } else if (self.editor.activePreviewAttachment()) |att| {
        const pop: tui.widgets.AttachmentPopover = .{
            .attachment = att,
            .cell_metrics = surf.screen.cell_metrics,
            .kitty_graphics = surf.screen.kitty_graphics,
        };
        const ph = pop.measure(avail);
        const pop_rect = tui.layout.popupAbove(full, rects.input, ph.preferred.w, ph.preferred.h);
        if (!pop_rect.isEmpty()) {
            pop.render(surf.sub(pop_rect), theme);
        }
    }
}
