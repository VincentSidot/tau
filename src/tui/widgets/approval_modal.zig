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

    /// Populates and opens the modal for a newly arrived `approval_required` SSE event.
    pub fn show(
        self: *ApprovalModal,
        approval_id: []const u8,
        cmd: []const u8,
        needs: []const u8,
        reason: []const u8,
        judge_verdict: []const u8,
    ) void {
        self.open = true;
        self.deny_input_active = false;
        self.deny_reason_len = 0;
        self.approval_id_len = copyTrunc(&self.approval_id_buf, approval_id);
        self.cmd_len = copyTrunc(&self.cmd_buf, cmd);
        self.needs_len = copyTrunc(&self.needs_buf, needs);
        self.reason_len = copyTrunc(&self.reason_buf, reason);
        self.judge_len = copyTrunc(&self.judge_buf, judge_verdict);
    }

    /// Closes the modal and resets inline deny-reason state.
    pub fn close(self: *ApprovalModal) void {
        self.open = false;
        self.deny_input_active = false;
        self.deny_reason_len = 0;
    }

    /// Returns the active `approval_id` slice.
    pub fn approvalId(self: *const ApprovalModal) []const u8 {
        return self.approval_id_buf[0..self.approval_id_len];
    }

    /// Processes a keypress while the modal is open (`1..5`, `Esc`, or inline deny reason typing).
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
            .char => |cp| {
                if (k.mods.ctrl or k.mods.alt) return .consumed;
                return switch (cp) {
                    '1' => blk: {
                        self.close();
                        break :blk .{ .submit = .{ .decision = "allow_once" } };
                    },
                    '2' => blk: {
                        self.close();
                        break :blk .{ .submit = .{ .decision = "allow_session" } };
                    },
                    '3' => blk: {
                        self.close();
                        break :blk .{ .submit = .{ .decision = "allow_project" } };
                    },
                    '4', 'n', 'N' => blk: {
                        self.close();
                        break :blk .{ .submit = .{ .decision = "deny" } };
                    },
                    '5' => blk: {
                        self.deny_input_active = true;
                        self.deny_reason_len = 0;
                        break :blk .consumed;
                    },
                    else => .consumed,
                };
            },
            else => return .consumed,
        }
    }

    /// Intrinsic sizing for the centered approval card (`~74x14`).
    pub fn measure(_: *const ApprovalModal, avail: layout.SizeLimits) layout.SizeHint {
        const pref_w: u16 = @min(avail.max_w -| 4, 74);
        const pref_h: u16 = @min(avail.max_h -| 2, 14);
        return .{
            .min = .{ .w = @min(avail.max_w, 36), .h = @min(avail.max_h, 10) },
            .preferred = .{ .w = @max(@as(u16, 36), pref_w), .h = @max(@as(u16, 10), pref_h) },
            .max = .{ .w = 84, .h = 16 },
            .priority = 250,
        };
    }

    /// Renders the 1-key approval card with zero heap allocations.
    pub fn render(self: *const ApprovalModal, surf: buffer.Surface, theme: style.Theme) void {
        if (!self.open or surf.width() < 20 or surf.height() < 8) return;
        const bg = theme.code_block.bg;
        const card_st = theme.text.withBg(bg);
        const muted_st = theme.muted.withBg(bg);
        const warn_st = theme.warning.withBg(bg);
        const ok_st = theme.success.withBg(bg);
        const err_st = theme.err.withBg(bg);
        const accent_st = theme.accent.withBg(bg);

        const full: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.occludeImages(full);
        surf.fill(full, ' ', card_st);
        surf.drawBox(full, .rounded, warn_st, "sandbox elevation required", warn_st);

        const inner = surf.sub(.{ .x = 2, .y = 1, .w = surf.width() -| 4, .h = surf.height() -| 2 });
        if (inner.width() < 12 or inner.height() < 6) return;

        var y: u16 = 0;
        var lbuf: [320]u8 = undefined;
        const need_line = std.mem.print(&lbuf, "Need   {s}", .{self.needs_buf[0..self.needs_len]}) catch "Need";
        _ = inner.putText(0, y, need_line, accent_st);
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
            .{ .txt = "[1] Allow once", .st = ok_st },
            .{ .txt = "[2] Allow for this session", .st = ok_st },
            .{ .txt = "[3] Allow for project (.tau/permissions.zon)", .st = accent_st },
            .{ .txt = "[4] Deny (Esc)", .st = err_st },
            .{ .txt = "[5] Deny with reason...", .st = warn_st },
        };
        for (opts) |o| {
            if (y >= inner.height()) break;
            _ = inner.putText(0, y, o.txt, o.st);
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

    // Reopen and render + press 2 (allow_session)
    modal.show("apr-2", "zig build", "fs:rw:/tmp", "build", "");
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(80, 20);
    screen.beginFrame();
    modal.render(screen.surface(), style.Theme.dark);
    const act2 = modal.handleKey(.{ .code = .{ .char = '2' } });
    switch (act2) {
        .submit => |s| try std.testing.expectEqualStrings("allow_session", s.decision),
        else => return error.TestUnexpectedResult,
    }
}
