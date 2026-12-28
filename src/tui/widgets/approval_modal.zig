//! Reusable centered 1-key interactive Shell Elevation Approval Modal (`#26`):
//! - `[1]` Allow once (`allow_once`)
//! - `[2]` Allow for this session (`allow_session`)
//! - `[3]` Allow for project (`.tau/permissions.zon`) (`allow_project`)
//! - `[4]` / `Esc` Deny (`deny`)
//! - `[5]` Deny with custom reason (inline text input -> `Enter` submits)

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const input = @import("../input.zig");

/// Outcome emitted by `ApprovalModal.handleKey`.
pub const Action = union(enum) {
    none,
    consumed,
    submit: struct {
        decision: []const u8,
        reason: []const u8 = "",
    },
};

/// Floating 1-key elevation approval modal implementing the 2-pass widget contract.
pub const ApprovalModal = struct {
    open: bool = false,
    approval_id_buf: [64]u8 = undefined,
    approval_id_len: usize = 0,
    cmd_buf: [256]u8 = undefined,
    cmd_len: usize = 0,
    needs_buf: [192]u8 = undefined,
    needs_len: usize = 0,
    reason_buf: [192]u8 = undefined,
    reason_len: usize = 0,
    judge_buf: [32]u8 = undefined,
    judge_len: usize = 0,
    deny_input_active: bool = false,
    deny_reason_buf: [192]u8 = undefined,
    deny_reason_len: usize = 0,
    selected_idx: u8 = 0,
    /// Total deadline in milliseconds (`null` = wait indefinitely without deadline, `#44`).
    timeout_ms: ?u32 = null,
    /// Live remaining milliseconds updated by the TUI tick (`#44`).
    remaining_ms: ?u32 = null,

    /// Populates and opens the modal for a newly arrived `approval_required` SSE event.
    pub fn show(
        self: *ApprovalModal,
        approval_id: []const u8,
        cmd: []const u8,
        needs: []const u8,
        reason: []const u8,
        judge_verdict: []const u8,
    ) void {
        self.showWithDeadline(approval_id, cmd, needs, reason, judge_verdict, null);
    }

    /// Populates and opens the modal with an optional deadline countdown (`#44`).
    pub fn showWithDeadline(
        self: *ApprovalModal,
        approval_id: []const u8,
        cmd: []const u8,
        needs: []const u8,
        reason: []const u8,
        judge_verdict: []const u8,
        timeout_ms: ?u32,
    ) void {
        self.open = true;
        self.deny_input_active = false;
        self.deny_reason_len = 0;
        self.selected_idx = 0;
        self.timeout_ms = timeout_ms;
        self.remaining_ms = timeout_ms;
        self.approval_id_len = copyTrunc(&self.approval_id_buf, approval_id);
        self.cmd_len = copyTrunc(&self.cmd_buf, cmd);
        self.needs_len = copyTrunc(&self.needs_buf, needs);
        self.reason_len = copyTrunc(&self.reason_buf, reason);
        self.judge_len = copyTrunc(&self.judge_buf, judge_verdict);
    }

    /// Advances the countdown by `dt_ms` while open; returns `true` if displayed seconds changed.
    pub fn tickCountdown(self: *ApprovalModal, dt_ms: u32) bool {
        if (!self.open) return false;
        if (self.remaining_ms) |rem| {
            const prev_s = (rem + 999) / 1000;
            const next = rem -| dt_ms;
            self.remaining_ms = next;
            return ((next + 999) / 1000) != prev_s;
        }
        return false;
    }

    /// Closes the modal and resets inline deny-reason state.
    pub fn close(self: *ApprovalModal) void {
        self.open = false;
        self.deny_input_active = false;
        self.deny_reason_len = 0;
        self.selected_idx = 0;
        self.timeout_ms = null;
        self.remaining_ms = null;
    }

    /// Returns the active `approval_id` slice.
    pub fn approvalId(self: *const ApprovalModal) []const u8 {
        return self.approval_id_buf[0..self.approval_id_len];
    }

    /// Processes a keypress while the modal is open (`1..5`, `y`/`s`/`n`, Up/Down+Enter, `Esc`, or inline deny reason typing).
    pub fn handleKey(self: *ApprovalModal, k: input.KeyEvent) Action {
        if (!self.open) return .none;
        if (self.deny_input_active) {
            switch (k.code) {
                .escape => {
                    self.deny_input_active = false;
                    self.deny_reason_len = 0;
                    return .consumed;
                },
                .backspace => {
                    if (self.deny_reason_len > 0) self.deny_reason_len -= 1;
                    return .consumed;
                },
                .enter => {
                    const r = std.mem.trim(u8, self.deny_reason_buf[0..self.deny_reason_len], " \t");
                    self.open = false;
                    self.deny_input_active = false;
                    return .{ .submit = .{ .decision = "deny", .reason = r } };
                },
                .char => |cp| {
                    if (!k.mods.ctrl and !k.mods.alt and cp >= 0x20 and cp <= 0x10FFFF) {
                        var ubuf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                        if (n > 0 and self.deny_reason_len + n <= self.deny_reason_buf.len) {
                            @memcpy(self.deny_reason_buf[self.deny_reason_len .. self.deny_reason_len + n], ubuf[0..n]);
                            self.deny_reason_len += n;
                        }
                    }
                    return .consumed;
                },
                else => return .consumed,
            }
        }

        switch (k.code) {
            .escape => {
                self.close();
                return .{ .submit = .{ .decision = "deny", .reason = "" } };
            },
            .up => {
                self.selected_idx = if (self.selected_idx == 0) 4 else self.selected_idx - 1;
                return .consumed;
            },
            .down => {
                self.selected_idx = (self.selected_idx + 1) % 5;
                return .consumed;
            },
            .enter => return self.activateOption(self.selected_idx),
            .char => |cp| {
                if (k.mods.ctrl or k.mods.alt) return .consumed;
                return switch (cp) {
                    '1', 'y', 'Y' => self.activateOption(0),
                    '2', 's', 'S' => self.activateOption(1),
                    '3', 'p', 'P' => self.activateOption(2),
                    '4', 'n', 'N' => self.activateOption(3),
                    '5' => self.activateOption(4),
                    'j' => blk: {
                        self.selected_idx = (self.selected_idx + 1) % 5;
                        break :blk .consumed;
                    },
                    'k' => blk: {
                        self.selected_idx = if (self.selected_idx == 0) 4 else self.selected_idx - 1;
                        break :blk .consumed;
                    },
                    else => .consumed,
                };
            },
            else => return .consumed,
        }
    }

    fn activateOption(self: *ApprovalModal, idx: u8) Action {
        return switch (idx) {
            0 => blk: {
                self.close();
                break :blk .{ .submit = .{ .decision = "allow_once" } };
            },
            1 => blk: {
                self.close();
                break :blk .{ .submit = .{ .decision = "allow_session" } };
            },
            2 => blk: {
                self.close();
                break :blk .{ .submit = .{ .decision = "allow_project" } };
            },
            3 => blk: {
                self.close();
                break :blk .{ .submit = .{ .decision = "deny" } };
            },
            else => blk: {
                self.deny_input_active = true;
                self.deny_reason_len = 0;
                break :blk .consumed;
            },
        };
    }

    /// Intrinsic sizing for the centered approval card (`~76x15`).
    pub fn measure(_: *const ApprovalModal, avail: layout.SizeLimits) layout.SizeHint {
        const pref_w: u16 = @min(avail.max_w -| 4, 76);
        const pref_h: u16 = @min(avail.max_h -| 2, 15);
        return .{
            .min = .{ .w = @min(avail.max_w, 36), .h = @min(avail.max_h, 10) },
            .preferred = .{ .w = @max(@as(u16, 36), pref_w), .h = @max(@as(u16, 10), pref_h) },
            .max = .{ .w = 86, .h = 17 },
            .priority = 250,
        };
    }

    /// Renders the interactive approval card with zero heap allocations.
    pub fn render(self: *const ApprovalModal, surf: buffer.Surface, theme: style.Theme) void {
        if (!self.open or surf.width() < 20 or surf.height() < 8) return;
        const bg = theme.code_block.bg;
        const card_st = theme.text.withBg(bg);
        const muted_st = theme.muted.withBg(bg);
        const warn_st = theme.warning.withBg(bg);
        const ok_st = theme.success.withBg(bg);
        const err_st = theme.err.withBg(bg);
        const accent_st = theme.accent.withBg(bg);

        const needs_s = self.needs_buf[0..self.needs_len];
        const is_high_risk = std.mem.find(u8, needs_s, "sandbox:off") != null or
            std.mem.find(u8, needs_s, ".ssh") != null or
            std.mem.find(u8, needs_s, ".aws") != null or
            std.mem.find(u8, needs_s, ".gnupg") != null;

        const full: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.occludeImages(full);
        surf.fill(full, ' ', card_st);
        var title_buf: [80]u8 = undefined;
        const base_title: []const u8 = if (is_high_risk) "sandbox elevation · HUMAN ONLY" else "sandbox elevation required";
        const box_title: []const u8 = if (self.remaining_ms) |rem|
            std.mem.print(&title_buf, "{s} · {d}s left", .{ base_title, (rem + 999) / 1000 }) catch base_title
        else
            base_title;
        surf.drawBox(
            full,
            .rounded,
            if (is_high_risk) err_st else warn_st,
            box_title,
            if (is_high_risk) err_st else warn_st,
        );

        const inner = surf.sub(.{ .x = 2, .y = 1, .w = surf.width() -| 4, .h = surf.height() -| 2 });
        if (inner.width() < 12 or inner.height() < 6) return;

        var y: u16 = 0;
        var lbuf: [320]u8 = undefined;
        const need_line = std.mem.print(&lbuf, "Need   {s}", .{needs_s}) catch "Need";
        _ = inner.putText(0, y, need_line, if (is_high_risk) err_st else accent_st);
        y += 1;

        const cmd_line = std.mem.print(&lbuf, "Cmd    {s}", .{self.cmd_buf[0..self.cmd_len]}) catch "Cmd";
        _ = inner.putText(0, y, cmd_line, card_st);
        y += 1;

        if (self.reason_len > 0 and y + 2 < inner.height()) {
            const r_line = std.mem.print(&lbuf, "Why    {s}", .{self.reason_buf[0..self.reason_len]}) catch "";
            _ = inner.putText(0, y, r_line, muted_st);
            y += 1;
        }
        if (self.judge_len > 0 and y + 2 < inner.height()) {
            const j_line = std.mem.print(&lbuf, "Judge  {s}", .{self.judge_buf[0..self.judge_len]}) catch "";
            _ = inner.putText(0, y, j_line, warn_st);
            y += 1;
        }
        if (y + 2 < inner.height()) {
            inner.drawHLine(0, y, inner.width(), '─', theme.border.withBg(bg));
            y += 1;
        }

        if (self.deny_input_active) {
            _ = inner.putText(0, y, "Deny reason (Enter to send, Esc to cancel):", warn_st);
            if (y + 1 < inner.height()) {
                const inp = std.mem.print(&lbuf, "> {s}_", .{self.deny_reason_buf[0..self.deny_reason_len]}) catch "> _";
                _ = inner.putText(0, y + 1, inp, card_st);
            }
            return;
        }

        const opts = [_]struct { txt: []const u8, st: style.Style }{
            .{ .txt = "[1/y] Allow once", .st = ok_st },
            .{ .txt = "[2/s] Allow for this session (broadens file -> parent dir)", .st = ok_st },
            .{ .txt = "[3/p] Allow for project (.tau/permissions.zon)", .st = accent_st },
            .{ .txt = "[4/n] Deny (Esc)", .st = err_st },
            .{ .txt = "[5]   Deny with reason...", .st = warn_st },
        };
        for (opts, 0..) |o, i| {
            if (y >= inner.height()) break;
            const is_sel = self.selected_idx == @as(u8, @intCast(i));
            const row_st = if (is_sel) o.st.merge(.{ .attrs = .{ .bold = true, .reverse = true } }) else o.st;
            const row_txt = std.mem.print(&lbuf, "{s} {s}", .{ if (is_sel) "▸" else " ", o.txt }) catch o.txt;
            _ = inner.putText(0, y, row_txt, row_st);
            y += 1;
        }
    }
};

fn copyTrunc(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

test "ApprovalModal handles 1..5 decisions and inline deny reason" {
    const gpa = std.testing.allocator;
    var modal: ApprovalModal = .{};
    modal.show("apr-1", "git fetch", "net:github.com", "sync refs", "UNCERTAIN");
    try std.testing.expect(modal.open);

    // Press 5 -> enter deny reason -> submit
    try std.testing.expectEqual(Action.consumed, modal.handleKey(.{ .code = .{ .char = '5' } }));
    try std.testing.expect(modal.deny_input_active);
    _ = modal.handleKey(.{ .code = .{ .char = 'n' } });
    _ = modal.handleKey(.{ .code = .{ .char = 'o' } });
    const act = modal.handleKey(.{ .code = .enter });
    try std.testing.expect(!modal.open);
    switch (act) {
        .submit => |s| {
            try std.testing.expectEqualStrings("deny", s.decision);
            try std.testing.expectEqualStrings("no", s.reason);
        },
        else => return error.TestUnexpectedResult,
    }

    // Reopen and render + navigate with Down + Enter -> allow_session (`#40`)
    modal.show("apr-2", "zig build", "fs:rw:/tmp", "build", "");
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(80, 20);
    screen.beginFrame();
    modal.render(screen.surface(), style.Theme.dark);
    try std.testing.expectEqual(Action.consumed, modal.handleKey(.{ .code = .down }));
    try std.testing.expectEqual(@as(u8, 1), modal.selected_idx);
    const act2 = modal.handleKey(.{ .code = .enter });
    switch (act2) {
        .submit => |s| try std.testing.expectEqualStrings("allow_session", s.decision),
        else => return error.TestUnexpectedResult,
    }

    // High-risk human_only target shows `HUMAN ONLY` badge and `y` triggers allow_once.
    modal.show("apr-3", "cat ~/.ssh/id_ed25519", "fs:ro:~/.ssh/id_ed25519", "inspect", "");
    screen.beginFrame();
    modal.render(screen.surface(), style.Theme.dark);
    _ = try screen.diffToSlice();
    const hdr = try screen.frontRowTextAlloc(gpa, 0);
    defer gpa.free(hdr);
    try std.testing.expect(std.mem.find(u8, hdr, "HUMAN ONLY") != null);
    const act3 = modal.handleKey(.{ .code = .{ .char = 'y' } });
    switch (act3) {
        .submit => |s| try std.testing.expectEqualStrings("allow_once", s.decision),
        else => return error.TestUnexpectedResult,
    }
}
