//! Turns the blocks of an answer into the few readable steps the person sees, with the same
//! words as tau studio (`web/lib/steps.ts`). Pure: no I/O, no drawing.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_entry = @import("chat_entry.zig");

const Allocator = std.mem.Allocator;
const EntryBlock = chat_entry.EntryBlock;
const Hue = tui.style.Hue;
const State = tui.widgets.horizon.State;

/// What a step is about.
pub const Kind = enum {
    think,
    read,
    run,
    edit,
    draw,
    agent,
    ask,
    write,
    note,

    /// Its color; `null` for what the person said.
    pub fn hue(self: Kind) ?Hue {
        return switch (self) {
            .think => .think,
            .read => .read,
            .run => .run,
            .edit, .draw => .edit,
            .agent => .agent,
            .ask => .ask,
            .write => .write,
            .note => null,
        };
    }

    /// The word next to the strip while it lasts.
    pub fn word(self: Kind) []const u8 {
        return switch (self) {
            .think => "THINK",
            .read => "READ",
            .run => "RUN",
            .edit => "EDIT",
            .draw => "DRAW",
            .agent => "SPLIT",
            .ask => "ASK",
            .write => "WRITE",
            .note => "",
        };
    }

    /// What the line of the mark does meanwhile.
    pub fn state(self: Kind) State {
        return switch (self) {
            .think => .think,
            .read => .read,
            .run, .agent => .run,
            .edit, .draw, .write => .write,
            .ask => .ask,
            .note => .rest,
        };
    }

    /// The kind the daemon gave to an action or to a point of a timeline.
    pub fn of(step: protocol.StepKind) Kind {
        return switch (step) {
            .think => .think,
            .read, .search, .web => .read,
            .edit => .edit,
            .image => .draw,
            .agent => .agent,
            .ask => .ask,
            .answer => .write,
            .run, .other => .run,
        };
    }
};

/// One step: some neighboring blocks told in one sentence.
pub const Step = struct {
    kind: Kind,
    /// Blocks it covers: `from` up to, not including, `to`.
    from: usize,
    to: usize,
    title_at: usize = 0,
    title_len: usize = 0,
    ms: u64 = 0,
    live: bool = false,
    bad: bool = false,
};

/// The steps of one answer. Its memory is kept from one turn to the next.
pub const Turn = struct {
    steps: std.ArrayList(Step) = .empty,
    words: std.ArrayList(u8) = .empty,
    /// The block that is the answer itself, once there is one.
    answer: ?usize = null,
    ms: u64 = 0,

    /// Releases the memory.
    pub fn deinit(self: *Turn, gpa: Allocator) void {
        self.steps.deinit(gpa);
        self.words.deinit(gpa);
    }

    /// The sentence of a step.
    pub fn title(self: *const Turn, s: Step) []const u8 {
        return self.words.items[s.title_at..][0..s.title_len];
    }

    /// The step under way.
    pub fn current(self: *const Turn) ?Step {
        if (self.steps.items.len == 0) return null;
        const s = self.steps.items[self.steps.items.len - 1];
        return if (s.live) s else null;
    }

    /// A thought up to this long explains the action that follows, and folds into it.
    const short_thought = 260;

    /// Reads `blocks` again. `live`: the turn is not over.
    pub fn build(self: *Turn, gpa: Allocator, blocks: []const EntryBlock, live: bool, now_ms: i64) Allocator.Error!void {
        self.steps.clearRetainingCapacity();
        self.words.clearRetainingCapacity();
        self.answer = null;
        self.ms = 0;

        var last_work: ?usize = null;
        for (blocks, 0..) |*b, i| {
            self.ms += b.elapsed(now_ms);
            if (b.kind != .text and b.kind != .note) last_work = i;
        }
        for (blocks, 0..) |*b, i| {
            if (b.kind == .text and (last_work == null or i > last_work.?) and !isBlank(b.body.items)) {
                self.answer = i;
                break;
            }
        }

        var why: ?usize = null;
        for (blocks, 0..) |*b, i| {
            if (self.answer) |a| if (i >= a) break;
            const kind: Kind = switch (b.kind) {
                .thought => blk: {
                    if (isBlank(b.body.items)) continue;
                    if (b.body.items.len <= short_thought and i + 1 < blocks.len and blocks[i + 1].kind == .tool) {
                        why = i;
                        continue;
                    }
                    break :blk .think;
                },
                .tool => .of(b.call.?.step),
                .text => if (isBlank(b.body.items)) continue else .write,
                .ask => .ask,
                .note => .note,
            };
            const from = why orelse i;
            why = null;
            if (b.kind == .tool and self.steps.items.len > 0) {
                const prev = &self.steps.items[self.steps.items.len - 1];
                const before = &blocks[prev.to - 1];
                // Drawing, checking and retouching are each worth a step.
                const alike = before.kind == .tool and (kind != .draw or before.call.?.act == b.call.?.act);
                if (prev.kind == kind and alike and prev.to == from) {
                    prev.to = i + 1;
                    continue;
                }
            }
            try self.steps.append(gpa, .{ .kind = kind, .from = from, .to = i + 1 });
        }

        for (self.steps.items, 0..) |*s, i| {
            const own = blocks[s.from..s.to];
            var open = false;
            for (own) |*b| {
                s.ms += b.elapsed(now_ms);
                open = open or b.since_ms != null;
            }
            const last = i + 1 == self.steps.items.len and self.answer == null;
            s.live = live and last and s.kind != .note and open;
            s.title_at = self.words.items.len;
            const asked = live and s.to < blocks.len and blocks[s.to].kind == .ask and blocks[s.to].decision == .waiting;
            if (asked and own[own.len - 1].kind == .tool) {
                const target = own[own.len - 1].call.?.target;
                try self.words.appendSlice(gpa, if (target.len > 0) "Wants to run " else "Wants more than it may do");
                try appendClipped(gpa, &self.words, target, 160);
            } else try self.tell(gpa, s, own);
            s.title_len = self.words.items.len - s.title_at;
        }
    }

    fn tell(self: *Turn, gpa: Allocator, s: *Step, own: []const EntryBlock) Allocator.Error!void {
        const tail = &own[own.len - 1];
        switch (tail.kind) {
            .thought => {
                if (s.live) return self.words.appendSlice(gpa, "Thinking");
                try appendSentence(gpa, &self.words, tail.body.items, 160);
                if (self.words.items.len == s.title_at) try self.words.appendSlice(gpa, "Thought");
            },
            .text => try appendSentence(gpa, &self.words, tail.body.items, 160),
            .note => try appendClipped(gpa, &self.words, tail.body.items, 200),
            .ask => try self.words.appendSlice(gpa, switch (tail.decision) {
                .waiting => "Waiting for you",
                .once => "You allowed it, once",
                .session => "You allowed it, for this session",
                .project => "You allowed it, for this project",
                .late => "No answer in time, so it was refused",
                .refused => if (isBlank(tail.body.items)) "You refused, tau does without" else "You refused: ",
            }),
            .tool => {
                try appendPhrase(gpa, &self.words, own, s.live);
                const code = tail.call.?.exit_code orelse 0;
                // Only the last try counts: a failure tau got past is not worth an alarm.
                s.bad = !s.live and code != 0;
                if (!s.live and !s.bad and tail.call.?.act == .check) {
                    if (std.mem.find(u8, tail.body.items, "\"accepted\":true") != null) try self.words.appendSlice(gpa, ", all good");
                    if (std.mem.find(u8, tail.body.items, "\"accepted\":false") != null) try self.words.appendSlice(gpa, ", something is wrong");
                }
                if (s.bad) try self.words.appendSlice(gpa, if (countCalls(own) == 1) ", which failed" else ", the last one failed");
            },
        }
        if (tail.kind == .ask and tail.decision == .refused) try appendClipped(gpa, &self.words, tail.body.items, 70);
    }
};

fn countCalls(own: []const EntryBlock) usize {
    var n: usize = 0;
    for (own) |b| n += @intFromBool(b.kind == .tool);
    return n;
}

fn isBlank(s: []const u8) bool {
    return std.mem.trim(u8, s, " \t\r\n").len == 0;
}

/// Two tenses of one phrase, for one and for several.
const Phrase = struct {
    act: chat_entry.Act,
    now: []const u8,
    past: []const u8,
    /// How to finish it: with the file, a count of things, or nothing.
    end: union(enum) { files, target, count: struct { one: []const u8, many: []const u8 }, none },
};

const phrases = [_]Phrase{
    .{ .act = .know, .now = "looking in what it knows", .past = "looked in what it knows", .end = .none },
    .{ .act = .learn, .now = "writing down what it learned", .past = "proposed something to keep", .end = .none },
    .{ .act = .change, .now = "changing", .past = "changed", .end = .files },
    .{ .act = .read, .now = "reading", .past = "read", .end = .files },
    .{ .act = .look, .now = "looking through the files", .past = "looked through the files", .end = .none },
    .{ .act = .web, .now = "searching the web", .past = "searched the web", .end = .none },
    .{ .act = .page, .now = "reading", .past = "read", .end = .{ .count = .{ .one = "a page", .many = "pages" } } },
    .{ .act = .send_out, .now = "sending out", .past = "sent out", .end = .{ .count = .{ .one = "an agent", .many = "agents" } } },
    .{ .act = .check_on, .now = "checking on the agents", .past = "checked on the agents", .end = .none },
    .{ .act = .explore, .now = "exploring on the side", .past = "explored on the side", .end = .none },
    .{ .act = .draw, .now = "drawing", .past = "drew", .end = .{ .count = .{ .one = "a picture", .many = "pictures" } } },
    .{ .act = .plan, .now = "listing what must be true", .past = "listed what must be true", .end = .none },
    .{ .act = .retouch, .now = "retouching the picture", .past = "retouched the picture", .end = .none },
    .{ .act = .polish, .now = "polishing the picture", .past = "polished the picture", .end = .none },
    .{ .act = .blend, .now = "bringing pictures together", .past = "brought pictures together", .end = .none },
    .{ .act = .check, .now = "checking the picture", .past = "checked the picture", .end = .none },
    .{ .act = .compare, .now = "comparing the pictures", .past = "compared the pictures", .end = .none },
    .{ .act = .refer, .now = "looking for references", .past = "looked for references", .end = .none },
    .{ .act = .keep, .now = "keeping the best one", .past = "kept the best one", .end = .none },
    .{ .act = .view, .now = "looking at the picture", .past = "looked at the picture", .end = .none },
    .{ .act = .scratch, .now = "working in the scratchpad", .past = "worked in the scratchpad", .end = .none },
    .{ .act = .command, .now = "running", .past = "ran", .end = .target },
};

/// One bit of a sentence for each sort of action, joined with commas.
fn appendPhrase(gpa: Allocator, out: *std.ArrayList(u8), own: []const EntryBlock, live: bool) Allocator.Error!void {
    const start = out.items.len;
    for (phrases) |p| {
        var n: usize = 0;
        var first: ?chat_entry.ToolCall = null;
        var names: usize = 0;
        for (own, 0..) |b, i| {
            const call = b.call orelse continue;
            if (call.act != p.act) continue;
            n += 1;
            if (first == null) first = call;
            const seen = for (own[0..i]) |o| {
                const c = o.call orelse continue;
                if (c.act == p.act and std.mem.eql(u8, c.target, call.target)) break true;
            } else false;
            if (!seen) names += 1;
        }
        if (n == 0) continue;
        if (out.items.len > start) try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, if (live) p.now else p.past);
        switch (p.end) {
            .none => {},
            .files => if (names == 1 and first.?.target.len > 0) {
                try out.append(gpa, ' ');
                try appendClipped(gpa, out, baseName(first.?.target), 60);
            } else try out.print(gpa, " {d} files", .{names}),
            .target => if (n > 1) {
                try out.print(gpa, " {d} commands", .{n});
            } else if (first.?.target.len > 0) {
                try out.append(gpa, ' ');
                try appendClipped(gpa, out, first.?.target, 60);
            } else try out.appendSlice(gpa, " a command"),
            .count => |c| if (n == 1) try out.print(gpa, " {s}", .{c.one}) else try out.print(gpa, " {d} {s}", .{ n, c.many }),
        }
    }

    // What has no phrase of its own is told by its name.
    var others: usize = 0;
    var name: []const u8 = "";
    for (own) |b| {
        const call = b.call orelse continue;
        if (call.act != .other or std.mem.eql(u8, call.name, name)) continue;
        others += 1;
        name = call.name;
    }
    if (others > 0) {
        if (out.items.len > start) try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, if (live) "using " else "used ");
        if (others == 1) {
            const plain = if (std.mem.startsWith(u8, name, "mcp_")) name["mcp_".len..] else name;
            for (plain) |c| try out.append(gpa, if (c == '_') ' ' else c);
        } else try out.print(gpa, "{d} tools", .{others});
    }
    if (out.items.len > start) out.items[start] = std.ascii.toUpper(out.items[start]);
}

fn baseName(path: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, path, "/");
    const cut = std.mem.findScalarLast(u8, t, '/') orelse return t;
    return t[cut + 1 ..];
}

/// Appends `s` on one line, cut at a word when longer than `max` bytes.
fn appendClipped(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8, max: usize) Allocator.Error!void {
    const start = out.items.len;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |w| {
        const used = out.items.len - start;
        if (used + w.len + 1 > max) {
            if (used == 0) try out.appendSlice(gpa, protocol.truncateUtf8(w, max -| 3));
            try out.appendSlice(gpa, "…");
            return;
        }
        if (used > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, w);
    }
}

/// Appends the first sentence of some prose, without its markdown.
pub fn appendSentence(gpa: Allocator, out: *std.ArrayList(u8), prose: []const u8, max: usize) Allocator.Error!void {
    var fenced = false;
    var lines = std.mem.splitScalar(u8, prose, '\n');
    const line = while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, l, "```")) {
            fenced = !fenced;
            continue;
        }
        const plain = std.mem.trimStart(u8, l, "#>-*•0123456789. \t");
        if (!fenced and plain.len > 0) break if (std.ascii.isDigit(l[0]) and plain.len + 3 < l.len) l else plain;
    } else return;

    var end = line.len;
    for (line, 0..) |c, i| {
        if ((c == '.' or c == '!' or c == '?') and i + 1 < line.len and line[i + 1] == ' ') {
            end = i + 1;
            break;
        }
    }
    const at = out.items.len;
    try appendClipped(gpa, out, line[0..end], max);
    var w = at;
    for (out.items[at..]) |c| {
        if (c == '*' or c == '`') continue;
        out.items[w] = c;
        w += 1;
    }
    out.shrinkRetainingCapacity(w);
    if (out.items.len > at and out.items[out.items.len - 1] == ':') out.items.len -= 1;
}

/// How many cells each part of a strip gets out of `room`: at least one, and never more in
/// all than there is room for. A short step still shows. Returns how many parts fit.
pub fn share(room: usize, times_ms: []const u64, cells: []u16) usize {
    const n = @min(times_ms.len, cells.len, room);
    if (n == 0) return 0;
    const parts = times_ms[times_ms.len - n ..];
    var total: u64 = 0;
    for (parts) |ms| total += ms + 1500;
    var used: usize = 0;
    for (parts, cells[0..n]) |ms, *c| {
        c.* = @intCast(@max(1, (ms + 1500) * room / total));
        used += c.*;
    }
    while (used > room) : (used -= 1) {
        var widest: usize = 0;
        for (cells[0..n], 0..) |c, i| if (c > cells[widest]) {
            widest = i;
        };
        cells[widest] -= 1;
    }
    return n;
}

test "steps are told as tau studio tells them" {
    const gpa = std.testing.allocator;
    var e: chat_entry.ChatEntry = .{ .role = .assistant };
    defer e.deinit(gpa);
    try e.appendThought(gpa, "The **fans** hunt between two speeds. ", 0);
    for (0..20) |_| try e.appendThought(gpa, "One minute apart. ", 0);
    try e.startTool(gpa, try .init(gpa, "1", "read", "{\"path\":\"a/curve.toml\"}", .read), 4000);
    try e.endTool(gpa, "1", "", 0, 4000);
    try e.appendThought(gpa, "And the code.", 4000);
    try e.startTool(gpa, try .init(gpa, "2", "read", "{\"path\":\"b/fan.c\"}", .read), 5000);
    try e.endTool(gpa, "2", "", 0, 6000);
    try e.startTool(gpa, try .init(gpa, "3", "bash", "{\"cmd\":\"make check\"}", .run), 6000);
    try e.endTool(gpa, "3", "no", 2, 7000);
    try e.startAsk(gpa, 7000);
    try e.endAsk(gpa, .refused, "not now", 9000);
    try e.addNote(gpa, "Only the file.", 9000);
    try e.startTool(gpa, try .init(gpa, "4", "delegate_async", "{}", .agent), 9000);
    try e.startTool(gpa, try .init(gpa, "5", "delegate_async", "{}", .agent), 9000);

    var t: Turn = .{};
    defer t.deinit(gpa);
    try t.build(gpa, e.blocks.items, true, 12_000);
    const want = [_][]const u8{
        "The fans hunt between two speeds.",
        "Read 2 files",
        "Ran make check, which failed",
        "You refused: not now",
        "Only the file.",
        "Sending out 2 agents",
    };
    try std.testing.expectEqual(want.len, t.steps.items.len);
    for (want, t.steps.items) |w, s| try std.testing.expectEqualStrings(w, t.title(s));
    try std.testing.expect(t.current() != null);
    try std.testing.expectEqual(2000, t.steps.items[1].ms);
    try std.testing.expect(t.steps.items[2].bad);

    try e.appendText(gpa, "All done.", 13_000);
    e.settle(14_000);
    try t.build(gpa, e.blocks.items, false, 14_000);
    try std.testing.expectEqual(e.blocks.items.len - 1, t.answer.?);
    try std.testing.expectEqualStrings("Sent out 2 agents", t.title(t.steps.items[5]));
    try std.testing.expect(t.current() == null);
}

test "a strip gives every step a cell and never leaves its room" {
    var cells: [64]u16 = undefined;
    const times = [_]u64{ 0, 100, 90_000, 5, 0 };
    for ([_]usize{ 1, 3, 5, 24, 60 }) |room| {
        const n = share(room, &times, &cells);
        var sum: usize = 0;
        for (cells[0..n]) |c| {
            try std.testing.expect(c > 0);
            sum += c;
        }
        try std.testing.expect(sum <= room);
        try std.testing.expectEqual(@min(room, times.len), n);
    }
}
