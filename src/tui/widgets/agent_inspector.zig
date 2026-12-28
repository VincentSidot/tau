//! The agents beside the conversation (`tau chat`) or on their own (`tau watch`): who works, how
//! far they are, their last words, and the line where one talks to them.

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

/// The agents of a session: who they are, how far they went, and the end of what they say.
pub const AgentInspector = struct {
    agents: []const AgentView = &.{},
    selected_idx: usize = 0,
    focused: bool = false,
    zoomed: bool = false,
    /// Beside the conversation: a thin line separates them.
    side: bool = false,
    steer_active: bool = false,
    steer_text: []const u8 = "",
    /// Said in the corner, usually how to close it.
    aside: []const u8 = "",
    /// The keys that work here, on the last row.
    keys: []const u8 = "m talks to it   x stops it   f large",

    /// Two columns of forty when there is room, else a few rows.
    pub fn measure(self: *const AgentInspector, avail: layout.SizeLimits) layout.SizeHint {
        const whole = self.zoomed;
        const pref_w: u16 = if (whole) avail.max_w else @min(avail.max_w, @max(@as(u16, 40), (avail.max_w * 38) / 100));
        const pref_h: u16 = if (whole) avail.max_h else @min(avail.max_h, @max(@as(u16, 9), (avail.max_h * 42) / 100));
        return .{
            .min = .{ .w = @min(avail.max_w, 32), .h = @min(avail.max_h, 7) },
            .preferred = .{ .w = pref_w, .h = pref_h },
            .max = .{ .w = if (whole) avail.max_w else @min(avail.max_w, 72), .h = if (whole) avail.max_h else @min(avail.max_h, 24) },
            .priority = 180,
        };
    }

    /// Draws every agent, the chosen one with its last actions and words.
    pub fn render(self: *const AgentInspector, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() < 16 or surf.height() < 5) return;
        const full: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.occludeImages(full);
        surf.fill(full, ' ', theme.panel_bg);
        if (self.side) surf.drawVLine(0, 0, surf.height(), '│', theme.border);
        const x0: u16 = if (self.side) 3 else layout.text_x;
        const edge = if (self.side) surf.width() - 1 else layout.readingEdge(surf.width());
        const page = surf.sub(.{ .x = x0, .y = 0, .w = edge -| x0, .h = surf.height() });
        const w = page.width();
        if (w < 10) return;

        var buf: [256]u8 = undefined;
        const n = self.agents.len;
        const count = std.mem.print(&buf, "{d} agent{s}", .{ n, if (n == 1) "" else "s" }) catch "agents";
        const title_w = page.putText(0, 0, count, theme.muted);
        putRight(page, 0, unicode.truncateToWidth(self.aside, w -| (title_w + 2)).slice, theme.muted);
        page_keys: {
            const y = surf.height() - 1;
            if (self.steer_active and n > 0) {
                const who = self.agents[@min(self.selected_idx, n - 1)].id;
                const label = std.mem.print(&buf, "To {s}: ", .{who}) catch "To it: ";
                const lw = page.putText(0, y - 1, label, theme.muted);
                const tw = page.putText(lw, y - 1, lastCols(self.steer_text, w -| (lw + 1)), theme.text);
                page.fill(.{ .x = lw + tw, .y = y - 1, .w = 1, .h = 1 }, ' ', theme.fill(.write));
                _ = page.putText(0, y, "enter sends   esc goes back", theme.muted);
                break :page_keys;
            }
            const keys = if (self.focused) self.keys else "tab goes there";
            _ = page.putText(0, y, unicode.truncateToWidth(keys, w).slice, theme.muted);
        }
        if (n == 0) {
            _ = page.putText(0, 2, unicode.truncateToWidth("tau works alone for now", w).slice, theme.muted);
            return;
        }

        const sel = @min(self.selected_idx, n - 1);
        const end = surf.height() - 2 - @intFromBool(self.steer_active);
        var y: u16 = if (surf.height() >= 12) 2 else 1;
        // The others get three rows, or one when the chosen one would lose its place.
        const others = n - 1;
        const tall = others * 3 + 8 <= end -| y;
        const per: u16 = if (tall) 3 else 1;
        const fit = (end -| (y + 5)) / per;
        const first = if (self.zoomed) sel else if (sel > fit) sel - fit else 0;
        for (self.agents[first..], first..) |a, i| {
            if (y >= end or (self.zoomed and i != sel)) break;
            const on = i == sel;
            if (on and self.focused) surf.fill(.{ .x = x0 - 2, .y = y, .w = 1, .h = @min(2, end - y) }, ' ', theme.fill(.write));
            headline(page, theme, y, a, on);
            y += 1;
            if (!tall and !on) continue;
            if (y < end) progress(page, theme, y, a);
            y += 1;
            if (on) {
                const below: u16 = if (self.zoomed) 0 else @intCast(@min((n - i - 1) * per, end -| (y + 3)));
                y = details(page, theme, y, end - below, a);
            }
            y += 1;
        }
    }
};

fn headline(page: buffer.Surface, theme: style.Theme, y: u16, a: AgentView, on: bool) void {
    var buf: [24]u8 = undefined;
    const time = if (a.elapsed_s >= 60)
        std.mem.print(&buf, "{d}:{d:0>2}", .{ @divFloor(a.elapsed_s, 60), @as(u64, @intCast(@mod(a.elapsed_s, 60))) }) catch ""
    else if (a.elapsed_s > 0) std.mem.print(&buf, "{d} s", .{a.elapsed_s}) catch "" else "";
    const room = page.width() -| (@as(u16, @intCast(time.len)) + 2);
    const x = page.putText(0, y, unicode.truncateToWidth(a.id, room).slice, if (on) theme.accent else theme.text) + 2;
    var line_buf: [512]u8 = undefined;
    _ = page.putText(x, y, unicode.truncateToWidth(oneLine(&line_buf, a.goal), room -| x).slice, theme.soft);
    putRight(page, y, time, theme.muted);
}

/// A thin strip as long as the way done, in the color of what the agent does.
fn progress(page: buffer.Surface, theme: style.Theme, y: u16, a: AgentView) void {
    const hue: style.Hue = switch (a.status) {
        .running => switch (a.phase) {
            .idle, .thinking => .think,
            .tool_call => .run,
            .generating => .write,
        },
        .done => .done,
        .failed => .bad,
        .cancelled => .run,
    };
    const room = @min(page.width(), 40);
    const all: u32 = @max(a.max_steps, 1);
    const part = if (a.status == .done) all else @min(@max(a.steps, 1), all);
    page.drawHLine(0, y, @intCast(@max(1, room * part / all)), '▄', theme.half(hue));
}

/// How far it is, its last actions, its last words. Returns the first free row.
fn details(page: buffer.Surface, theme: style.Theme, y0: u16, end: u16, a: AgentView) u16 {
    var y = y0;
    const w = page.width();
    var buf: [256]u8 = undefined;
    if (y < end) {
        const s: []const u8 = switch (a.status) {
            .running => if (a.max_steps > 0)
                std.mem.print(&buf, "step {d} of {d}{s}", .{ a.steps, a.max_steps, thinks(a.reasoning_effort) }) catch ""
            else
                doing(a.phase),
            .done => "done",
            .failed => "it failed",
            .cancelled => "stopped",
        };
        _ = page.putText(0, y, unicode.truncateToWidth(s, w).slice, theme.soft);
        if (a.pending_messages > 0) putRight(page, y, "it has not read you yet", theme.muted);
        y += 1;
    }
    const acts = a.recent_actions[a.recent_actions.len -| 3..];
    for (acts) |act| {
        if (y + 1 >= end) break;
        var one: [512]u8 = undefined;
        _ = page.putText(0, y, unicode.truncateToWidth(oneLine(&one, act), w).slice, theme.muted);
        y += 1;
    }
    if (a.reports.len > 0 and y + 1 < end) {
        var one: [512]u8 = undefined;
        _ = page.putText(0, y, unicode.truncateToWidth(oneLine(&one, a.reports[a.reports.len - 1]), w).slice, theme.soft);
        y += 1;
    }
    const words = if (a.live_trace.len > 0) a.live_trace else if (a.summary.len > 0) a.summary else a.err_msg;
    if (y < end and words.len > 0) {
        const bad = a.live_trace.len == 0 and a.summary.len == 0;
        y += renderWrappedTail(page, y, end, words, if (bad) theme.ink(.bad) else theme.muted);
    }
    return y;
}

fn thinks(effort: []const u8) []const u8 {
    const words = [_][2][]const u8{ .{ "low", ", thinks a little" }, .{ "medium", ", thinks" }, .{ "high", ", thinks a lot" } };
    for (words) |p| {
        if (std.mem.eql(u8, p[0], effort)) return p[1];
    }
    return "";
}

fn doing(phase: AgentPhase) []const u8 {
    return switch (phase) {
        .idle => "waiting",
        .thinking => "thinking",
        .generating => "writing",
        .tool_call => "at work",
    };
}

fn putRight(surf: buffer.Surface, y: u16, text: []const u8, st: style.Style) void {
    const w: u16 = @intCast(@min(unicode.displayWidth(text), surf.width()));
    if (w > 0) _ = surf.putText(surf.width() - w, y, text, st);
}

/// The text on one line, cut to the buffer.
fn oneLine(buf: []u8, text: []const u8) []const u8 {
    const cut = protocol.truncateUtf8(text, buf.len);
    @memcpy(buf[0..cut.len], cut);
    for (buf[0..cut.len]) |*c| {
        if (c.* < ' ') c.* = ' ';
    }
    return buf[0..cut.len];
}

/// The end of a text that is being typed.
fn lastCols(text: []const u8, cols: u16) []const u8 {
    var from: usize = 0;
    while (from < text.len and unicode.displayWidth(text[from..]) > cols) {
        from += std.unicode.utf8ByteSequenceLength(text[from]) catch 1;
    }
    return text[@min(from, text.len)..];
}

/// Draws the end of `src` and returns how many rows it took.
fn renderWrappedTail(surf: buffer.Surface, y0: u16, y1: u16, src: []const u8, st: style.Style) u16 {
    const avail_rows: usize = y1 -| y0;
    if (avail_rows == 0 or surf.width() < 4) return 0;
    const w = surf.width();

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
        _ = surf.putText(0, y0 + @as(u16, @intCast(i)), ring[idx], st);
    }
    return @intCast(show);
}

// ---- Unit tests ------------------------------------------------------------

test "the agents show their way, their last words and what one says to them" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    try screen.resize(84, 22);
    screen.beginFrame();
    const actions = [_][]const u8{ "read(src/llm/sse.zig)", "bash(zig build test)" };
    const agents = [_]AgentView{ .{
        .id = "t-1",
        .goal = "Audit memory leaks in sse.zig",
        .phase = .tool_call,
        .reasoning_effort = "high",
        .steps = 3,
        .max_steps = 12,
        .elapsed_s = 74,
        .live_trace = "All 43 tui tests passed.\nChecking leak counters...",
        .recent_actions = &actions,
    }, .{ .id = "t-2", .goal = "Read the notes", .status = .done, .summary = "Nothing there" } };
    var insp: AgentInspector = .{ .agents = &agents, .focused = true, .steer_active = true, .steer_text = "also check the routes" };
    insp.render(screen.surface(), style.Theme.dark);
    const out = try screen.diffToSlice();
    for ([_][]const u8{ "2 agents", "t-1", "1:14", "step 3 of 12, thinks a lot", "bash(zig build test)", "Checking leak counters...", "also check the routes", "t-2" }) |w| {
        try std.testing.expect(std.mem.find(u8, out, w) != null);
    }

    // On a short pane the chosen one keeps its words.
    try screen.resize(60, 8);
    screen.beginFrame();
    insp.steer_active = false;
    insp.render(screen.surface(), style.Theme.dark);
    const small = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, small, "Checking leak counters...") != null);
}
