//! What the model does right now, in plain words, with how far it is: the same words as tau studio
//! (`web/lib/doing.ts`). Only what tau said, or what is known here, is told.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_steps = @import("chat_steps.zig");
const chat_tui = @import("chat_tui.zig");
const chat_reel = @import("chat_reel.zig");

const Model = chat_tui.ChatTuiModel;
const Step = chat_steps.Step;

/// A stage of the work, as tau names it.
pub const Stage = enum { queued, room, load, restore, vision, prefill, decode, save, tools, compact, context, other };

/// How far the model is with it. `total` is 0 when nobody knows how much there is.
pub const Work = struct {
    stage: Stage,
    done: f64 = 0,
    total: f64 = 0,
    tps: f64 = 0,
    /// What it is about: the name of a server of tools.
    detail_buf: [48]u8 = undefined,
    detail_len: usize = 0,
    /// Since when it lasts already, when tau says it.
    stage_ms: ?i64 = null,
    /// When it began, on the clock of the page.
    at_ms: i64 = 0,

    /// Reads a `progress` event. `null` when it says nothing that can be told.
    pub fn of(e: protocol.TurnEvent) ?Work {
        const done = e.done orelse e.prefill_done orelse 0;
        const stage: Stage = if (e.stage) |s| std.meta.stringToEnum(Stage, s) orelse .other else blk: {
            // A tau from before the stages: only a reading that moves says something.
            if (e.phase) |phase| if (std.mem.eql(u8, phase, "prefilling") and done > 0) break :blk .prefill;
            return null;
        };
        var out: Work = .{
            .stage = stage,
            .done = @floatFromInt(done),
            .total = @floatFromInt(e.total orelse e.prefill_total orelse 0),
            .tps = e.tps orelse e.live_tps orelse 0,
            .stage_ms = if (e.stage_ms) |ms| std.math.lossyCast(i64, ms) else null,
        };
        const said = tui.unicode.truncateToWidth(e.detail orelse "", 40).slice;
        if (said.len <= out.detail_buf.len) {
            @memcpy(out.detail_buf[0..said.len], said);
            out.detail_len = said.len;
        }
        return out;
    }

    /// Sets when it began, now that it comes after `was`.
    pub fn follow(self: *Work, was: ?Work, now_ms: i64) void {
        self.at_ms = if (self.stage_ms) |ms| now_ms - ms else if (was != null and was.?.stage == self.stage) was.?.at_ms else now_ms;
    }

    fn part(self: *const Work) ?f64 {
        return if (self.total > 0 and self.done > 0) @min(1, self.done / self.total) else null;
    }
};

/// What it is like, for its color and for the line of the mark.
pub const Kind = enum {
    wake,
    think,
    read,
    run,
    edit,
    agent,
    ask,
    write,
    lost,

    fn of(k: chat_steps.Kind) Kind {
        return switch (k) {
            .think => .think,
            .read => .read,
            .run => .run,
            .edit, .draw => .edit,
            .agent => .agent,
            .ask => .ask,
            .write, .note => .write,
        };
    }

    /// Its color.
    pub fn hue(self: Kind) tui.style.Hue {
        return switch (self) {
            .wake, .write => .write,
            .think => .think,
            .read => .read,
            .run => .run,
            .edit => .edit,
            .agent => .agent,
            .ask => .ask,
            .lost => .bad,
        };
    }

    /// What the line of the mark does meanwhile.
    pub fn state(self: Kind) tui.widgets.horizon.State {
        return switch (self) {
            .wake, .think => .think,
            .read => .read,
            .run, .agent => .run,
            .edit, .write => .write,
            .ask => .ask,
            .lost => .failed,
        };
    }
};

/// All that is known around.
pub const Around = struct {
    work: ?Work = null,
    /// The last step of the turn and its sentence, and when its last action began.
    step: ?Step = null,
    title: []const u8 = "",
    step_ms: i64 = 0,
    /// When the answer began.
    answer_ms: ?i64 = null,
    asked: bool = false,
    lost: bool = false,
    /// Pictures sent with the words.
    pics: usize = 0,
    /// Something was said before: the thread is read again.
    again: bool = true,
    /// The drawing under way, in words.
    drawn: []const u8 = "",
    /// When the wait began.
    since_ms: i64 = 0,
};

/// One line: what it does, how far, since when.
pub const Doing = struct {
    text: []const u8,
    far_buf: [96]u8 = undefined,
    far_len: usize = 0,
    text_buf: [64]u8 = undefined,
    kind: Kind,
    since_ms: i64,

    fn far(self: *Doing, comptime fmt: []const u8, args: anytype) void {
        self.far_len = (std.mem.print(&self.far_buf, fmt, args) catch return).len;
    }

    /// How far it is; nothing when nobody knows.
    pub fn farSlice(self: *const Doing) []const u8 {
        return self.far_buf[0..self.far_len];
    }
};

/// Fills `out` with what goes on.
pub fn tell(a: Around, out: *Doing) void {
    out.* = .{ .text = "", .kind = .read, .since_ms = a.since_ms };
    const begun = a.step != null and a.step.?.kind != .note;
    const thought = begun and a.step.?.kind == .think;
    const words: []const u8 = if (!begun) "Reading what you said" else if (thought) "Preparing the next step" else "Reading the result";
    if (a.lost) {
        out.text = "Reaching tau again";
        out.kind = .lost;
        return;
    }
    if (a.asked) {
        out.text = "Waiting for you";
        out.kind = .ask;
        out.since_ms = a.step_ms;
        return;
    }
    if (a.work) |*w| if (w.stage != .decode and w.stage != .other) {
        out.since_ms = w.at_ms;
        const pct = if (w.part()) |p| p * 100 else null;
        switch (w.stage) {
            .queued => if (w.done > 0) out.far("{d} before you", .{w.done}),
            .vision => if (w.total > 1) out.far("{d} of {d}", .{ @min(w.total, w.done + 1), w.total }),
            .prefill => if (pct) |p| {
                const left = if (w.tps > 1) @ceil((w.total - w.done) / w.tps) else 0;
                if (left > 1) out.far("{d:.0} %, {d} s left", .{ p, left }) else out.far("{d:.0} %", .{p});
            },
            else => if (pct) |p| out.far("{d:.0} %", .{p}),
        }
        out.kind = if (w.stage == .vision or w.stage == .prefill) .read else .wake;
        out.text = switch (w.stage) {
            .queued => "In line",
            .room => "Making room on the card",
            .load => "Loading the model",
            .restore => "Bringing the thread back",
            .compact => "Summing up the thread",
            .context => "Getting ready",
            .save => "Putting the thread away",
            .vision => picture(@max(a.pics, std.math.lossyCast(usize, w.total))),
            .prefill => if (!begun and a.again and w.total > 4000) "Rereading the thread" else words,
            .tools => if (w.detail_len > 0) std.mem.print(&out.text_buf, "Starting {s}", .{w.detail_buf[0..w.detail_len]}) catch "Starting the tools" else "Starting the tools",
            .decode, .other => words,
        };
        return;
    };
    const tps = if (a.work) |w| (if (w.stage == .decode and w.tps >= 1) w.tps else 0) else 0;
    if (a.answer_ms) |at| {
        out.text = "Writing";
        out.kind = .write;
        out.since_ms = at;
        if (tps > 0) out.far("{d:.0} tokens/s", .{tps});
        return;
    }
    if (a.step) |s| if (s.live) {
        out.text = a.title;
        out.kind = .of(s.kind);
        out.since_ms = a.step_ms;
        if (a.drawn.len > 0) out.far("{s}", .{a.drawn}) else if (s.kind == .think and tps > 0) out.far("{d:.0} tokens/s", .{tps});
        return;
    };
    if (a.work) |w| if (!begun and w.stage == .decode) {
        // It has read all of it, and its first word is on its way.
        out.text = "Thinking";
        out.kind = .think;
        out.since_ms = w.at_ms;
        return;
    };
    out.text = if (!begun and a.pics > 0) picture(a.pics) else words;
    out.kind = if (thought) .think else .read;
}

fn picture(n: usize) []const u8 {
    return if (n > 1) "Reading your pictures" else "Reading your picture";
}

/// What goes on in the turn on the page.
pub fn now(m: *const Model, out: *Doing) void {
    var buf: [96]u8 = undefined;
    var a: Around = .{
        .work = m.work,
        .asked = m.approval_modal.open,
        .lost = m.link_lost,
        .since_ms = m.still_ms,
        .step_ms = m.still_ms,
        .drawn = if (m.drawing) |d| d.words(&buf) else "",
    };
    const all = m.entries.items;
    a.again = for (all[0..all.len -| 2]) |*e| {
        if (e.role == .user) break true;
    } else false;
    if (all.len >= 2 and all[all.len - 2].role == .user) a.pics = all[all.len - 2].images.items.len;
    const turn = &m.reel.turn;
    if (all.len > 0 and all[all.len - 1].role == .assistant) {
        const blocks = all[all.len - 1].blocks.items;
        if (turn.answer) |i| if (i < blocks.len) {
            a.answer_ms = blocks[i].since_ms orelse m.still_ms;
        };
        if (turn.steps.items.len > 0) {
            const s = turn.steps.items[turn.steps.items.len - 1];
            a.step = s;
            a.title = turn.title(s);
            if (s.to > 0 and s.to <= blocks.len) a.step_ms = blocks[s.to - 1].since_ms orelse m.still_ms;
        }
    }
    tell(a, out);
}

/// Draws it on the first row of `surf`, its square at the left and its clock at the right. The words
/// begin at `text_x`, whatever they are.
pub fn render(surf: tui.buffer.Surface, theme: tui.style.Theme, text_x: u16, d: *const Doing, now_ms: i64) void {
    const w = surf.width();
    if (w < 20 or surf.height() == 0) return;
    var buf: [16]u8 = undefined;
    const time = chat_reel.clock(&buf, @intCast(@max(0, now_ms - d.since_ms)));
    const end = w - @as(u16, @intCast(time.len));
    _ = surf.putText(end, 0, time, theme.soft);
    surf.fill(.{ .x = 0, .y = 0, .w = 2, .h = 1 }, ' ', theme.fill(d.kind.hue()));
    const room = end -| (text_x + 2);
    const x = text_x + surf.putText(text_x, 0, tui.unicode.truncateToWidth(d.text, room).slice, theme.text) + 2;
    if (x + 4 < end) _ = surf.putText(x, 0, tui.unicode.truncateToWidth(d.farSlice(), end - x - 2).slice, theme.muted);
}

fn told(gpa: std.mem.Allocator, line: []const u8) ?Work {
    const all = gpa.print("{{\"type\":\"progress\",{s}", .{line[1..]}) catch return null;
    defer gpa.free(all);
    const p = std.json.parseFromSlice(protocol.TurnEvent, gpa, all, .{ .ignore_unknown_fields = true }) catch return null;
    defer p.deinit();
    return .of(p.value);
}

fn expectTold(a: Around, text: []const u8, far: []const u8, kind: Kind) !void {
    var d: Doing = undefined;
    tell(a, &d);
    try std.testing.expectEqualStrings(text, d.text);
    try std.testing.expectEqualStrings(far, d.farSlice());
    try std.testing.expectEqual(kind, d.kind);
}

test "a wait is told from the first second, without what nobody said" {
    try expectTold(.{}, "Reading what you said", "", .read);
    try expectTold(.{ .pics = 1 }, "Reading your picture", "", .read);
    try expectTold(.{ .pics = 2 }, "Reading your pictures", "", .read);
    try expectTold(.{ .lost = true }, "Reaching tau again", "", .lost);
    const done: Step = .{ .kind = .run, .from = 0, .to = 1 };
    try expectTold(.{ .step = done, .pics = 1 }, "Reading the result", "", .read);
    try expectTold(.{ .step = .{ .kind = .think, .from = 0, .to = 1 } }, "Preparing the next step", "", .think);
    try expectTold(.{ .step = .{ .kind = .run, .from = 0, .to = 1, .live = true }, .title = "Running make check" }, "Running make check", "", .run);
}

test "each stage tau names has its words, and a number only when there is one" {
    const gpa = std.testing.allocator;
    const Case = struct { []const u8, []const u8, []const u8, Kind };
    for ([_]Case{
        .{ "{\"stage\":\"queued\",\"done\":2}", "In line", "2 before you", .wake },
        .{ "{\"stage\":\"queued\"}", "In line", "", .wake },
        .{ "{\"stage\":\"room\"}", "Making room on the card", "", .wake },
        .{ "{\"stage\":\"load\",\"done\":61,\"total\":100,\"unit\":\"%\"}", "Loading the model", "61 %", .wake },
        .{ "{\"stage\":\"vision\",\"done\":0,\"total\":1}", "Reading your picture", "", .read },
        .{ "{\"stage\":\"vision\",\"done\":1,\"total\":3}", "Reading your pictures", "2 of 3", .read },
        .{ "{\"stage\":\"prefill\",\"done\":0,\"total\":1488}", "Reading what you said", "", .read },
        .{ "{\"stage\":\"prefill\",\"done\":4800,\"total\":10000,\"tps\":1000}", "Rereading the thread", "48 %, 6 s left", .read },
        .{ "{\"stage\":\"compact\"}", "Summing up the thread", "", .wake },
        .{ "{\"stage\":\"tools\",\"detail\":\"files\"}", "Starting files", "", .wake },
        .{ "{\"stage\":\"later\"}", "Reading what you said", "", .read },
        // An older tau: a reading that does not move is not one, and never a load.
        .{ "{\"phase\":\"prefilling\",\"prefill_done\":1200,\"prefill_total\":2400}", "Reading what you said", "50 %", .read },
    }) |c| try expectTold(.{ .work = told(gpa, c[0]).? }, c[1], c[2], c[3]);
    try std.testing.expectEqual(null, told(gpa, "{\"phase\":\"prefilling\",\"prefill_done\":0,\"prefill_total\":0}"));
    try std.testing.expectEqual(null, told(gpa, "{\"phase\":\"decoding\"}"));

    const writes = told(gpa, "{\"stage\":\"decode\",\"tps\":118.4,\"stage_ms\":900}").?;
    try expectTold(.{ .work = writes, .answer_ms = 5 }, "Writing", "118 tokens/s", .write);
    try expectTold(.{ .work = writes, .step = .{ .kind = .think, .from = 0, .to = 1, .live = true }, .title = "Thinking" }, "Thinking", "118 tokens/s", .think);

    // Read, and no word yet. The first message of a thread is not read again.
    try expectTold(.{ .work = writes, .pics = 1 }, "Thinking", "", .think);
    try expectTold(.{ .work = told(gpa, "{\"stage\":\"prefill\",\"total\":9629}").?, .again = false }, "Reading what you said", "", .read);

    // The clock is the one of the stage, not of each event.
    var next = told(gpa, "{\"stage\":\"load\"}").?;
    next.follow(null, 1000);
    var after = next;
    after.follow(next, 3000);
    try std.testing.expectEqual(1000, after.at_ms);
    next = writes;
    next.follow(after, 3000);
    try std.testing.expectEqual(2100, next.at_ms);
}
