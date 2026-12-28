//! Dictation in the line where one writes: space is held, the words appear at the cursor, and
//! nothing leaves before enter. The keys are here, the microphone in `dictation.zig`.

const std = @import("std");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");
const chat_tui_keys = @import("chat_tui_keys.zig");
const dictation = @import("dictation.zig");

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const KeyEvent = tui.input.KeyEvent;
const Passage = tui.widgets.passages.Passage;
const log = std.log.scoped(.dictation);

/// Spaces that follow each other faster than this come from a key that is held: no hand does it.
const held_gap_ms = 90;
/// Quick spaces it takes, and the time they take at least: a burst that was late is no hold.
const held_count = 3;
const held_ms = 40;
/// A space so long before the first quick one began the hold: keyboards wait before they repeat.
const first_gap_ms = 1000;
/// Without key releases, the space was let go when it stayed silent for four of its usual gaps,
/// between these two.
const let_go_ms = .{ 200, 450 };
/// The longest wait of a keyboard before it repeats a key.
const key_held_ms = 700;
/// Words that take longer than this are late.
const slow_ms = 3000;

/// What the line does with a voice.
pub const Dictate = struct {
    phase: enum { off, listening, writing } = .off,
    /// What opened the microphone, and so what closes it.
    by: enum { hold, repeats, key } = .hold,
    live: ?*dictation.Dictation = null,
    /// Number of the dictation under way: what comes from another is not for it.
    id: u32 = 0,
    since_ms: i64 = 0,
    /// The hold is over for the line, not for the finger.
    still_held: bool = false,
    /// This terminal tells when a key is let go. Then a key pressed twice in between is held, however
    /// the terminal says it: Ghostty under GTK sends a new press for each repeat.
    releases: bool = false,
    /// Space was written, and was not let go since. The same for the other key.
    down: bool = false,
    key_down: bool = false,
    /// Spaces in a row: how many quick ones, since when, whether one came before them, and the last.
    quick: u32 = 0,
    quick_ms: i64 = 0,
    led: bool = false,
    space_ms: ?i64 = null,
    /// Slowest repeat of the hold.
    gap_ms: i64 = 0,
    /// Keys that came while the last words were written down.
    later: [24]KeyEvent = undefined,
    later_len: usize = 0,
    /// When the last words came, or the microphone was closed.
    words_ms: i64 = 0,
    /// What went wrong, once the dictation is over.
    why_buf: [120]u8 = undefined,

    /// Whether the microphone is open or its last words are still to come.
    pub fn isOn(self: *const Dictate) bool {
        return self.phase != .off;
    }
};

fn isSpace(k: KeyEvent) bool {
    return k.code == .char and k.code.char == ' ' and k.mods.eql(.none);
}

/// Keys while a dictation is on, before anything else sees them. Returns `true` for those it took.
pub fn first(m: *Model, k: KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    const d = &m.dictate;
    const space = isSpace(k);
    if (k.kind == .release) {
        d.releases = true;
        if (space) {
            d.down = false;
            d.still_held = false;
        }
        if (k.code == .char and k.code.char == 'n') d.key_down = false;
    }
    if (d.phase != .listening) {
        if (d.still_held and space and k.kind != .release) {
            const held = k.kind == .repeat or (k.is_kitty and d.releases) or m.now_ms - (d.space_ms orelse m.now_ms) <= let_go_ms[1];
            d.space_ms = m.now_ms;
            if (held) return true;
        }
        if (space or k.kind == .press) d.still_held = false;
    }
    switch (d.phase) {
        .off => return false,
        .listening => {
            if (space and d.by != .key) {
                if (k.kind == .release) {
                    finish(m, ctx);
                } else {
                    d.gap_ms = @max(d.gap_ms, m.now_ms - (d.space_ms orelse m.now_ms));
                    d.space_ms = m.now_ms;
                }
                return true;
            }
            if (k.kind != .press) return true;
            if (d.by == .key and k.code == .char and k.code.char == 'n' and k.mods.ctrl) {
                // The finger is still on the key that opened it.
                const held = if (d.releases and k.is_kitty) d.key_down else m.now_ms - (d.space_ms orelse 0) <= key_held_ms;
                d.space_ms = m.now_ms;
                if (held) return true;
            }
            d.still_held = d.by != .key;
            if (k.code == .escape or k.isCtrlC()) try drop(m, ctx) else finish(m, ctx);
        },
        .writing => {
            if (k.kind == .release) return true;
            if (k.code == .escape or k.isCtrlC()) {
                try drop(m, ctx);
            } else if (k.code != .enter and d.later_len < d.later.len) {
                // Enter is not kept: nobody has read these words yet.
                d.later[d.later_len] = k;
                d.later_len += 1;
            }
        },
    }
    return true;
}

/// A key that goes to the line: a space that is held opens the microphone, all others are written.
/// Returns `true` when the key must not be written.
pub fn hold(m: *Model, k: KeyEvent, ctx: *Ctx) Allocator.Error!bool {
    const d = &m.dictate;
    if (!isSpace(k)) {
        d.space_ms = null;
        return false;
    }
    const was = d.space_ms;
    d.space_ms = m.now_ms;
    const again = d.down;
    d.down = k.is_kitty and (again or k.kind == .press);
    if (k.kind == .repeat or (again and d.releases)) return if (again) begin(m, .hold, 1, ctx) else true;
    const gap = if (was) |w| m.now_ms - w else first_gap_ms + 1;
    if (gap > held_gap_ms) {
        d.quick = 1;
        d.quick_ms = m.now_ms;
        d.led = gap <= first_gap_ms;
        return false;
    }
    d.quick += 1;
    if (d.quick < held_count or m.now_ms - d.quick_ms < held_ms) return false;
    d.gap_ms = gap;
    return begin(m, .repeats, d.quick - 1 + @intFromBool(d.led), ctx);
}

/// The key that opens the microphone, where holding one does not work. Any key closes it.
pub fn toggle(m: *Model, ctx: *Ctx) Allocator.Error!void {
    m.dictate.key_down = true;
    m.dictate.space_ms = m.now_ms;
    _ = try begin(m, .key, 0, ctx);
}

/// Opens the microphone. `written` spaces of the hold are in the line: they leave it.
fn begin(m: *Model, by: @FieldType(Dictate, "by"), written: usize, ctx: *Ctx) Allocator.Error!bool {
    const d = &m.dictate;
    m.editor.takeBackSpaces(written);
    // Whatever comes of it, the finger writes no space until it is lifted.
    d.still_held = by != .key;
    if (m.state.term_env.remote) {
        m.setToast(.info, "The microphone is on your side of the link, not here");
        ctx.markDirty();
        return true;
    }
    m.editor.openSpeech();
    m.autocomplete_open = false;
    m.toast_len = 0;
    m.speaker.hush(false);
    d.phase = .listening;
    d.by = by;
    d.id +%= 1;
    d.since_ms = m.now_ms;
    d.words_ms = m.now_ms;
    d.later_len = 0;
    ctx.markDirty();
    if (!m.enable_network) return true;
    d.live = dictation.Dictation.start(m.gpa, ctx.io, m.state.endpoint, ctx.queue, d.id) catch |err| {
        log.warn("no dictation: {t}", .{err});
        m.setToast(.err, "The microphone could not be opened");
        try drop(m, ctx);
        return true;
    };
    return true;
}

/// Closes the microphone; the last words are still to come.
fn finish(m: *Model, ctx: *Ctx) void {
    m.dictate.phase = .writing;
    m.dictate.words_ms = m.now_ms;
    if (m.dictate.live) |l| l.finish();
    ctx.markDirty();
}

/// Closes the microphone and gives the line back as it was.
fn drop(m: *Model, ctx: *Ctx) Allocator.Error!void {
    close(m);
    try m.editor.closeSpeech(m.gpa, false);
    ctx.markDirty();
}

/// Ends the dictation under way, if there is one, without a word.
pub fn close(m: *Model) void {
    m.dictate.phase = .off;
    if (m.dictate.live) |l| l.drop();
    m.dictate.live = null;
}

/// The window has the keys no more: neither will it have the release.
pub fn blur(m: *Model, ctx: *Ctx) void {
    m.dictate.down = false;
    m.dictate.key_down = false;
    m.dictate.still_held = false;
    if (m.dictate.phase == .listening and m.dictate.by != .key) finish(m, ctx);
}

/// Time goes by: a space that stopped repeating was let go.
pub fn clock(m: *Model, ctx: *Ctx) void {
    const d = &m.dictate;
    if (d.phase == .off) return;
    ctx.markDirty();
    if (d.phase != .listening) return;
    if (d.by != .repeats) return;
    const wait = std.math.clamp(4 * d.gap_ms, let_go_ms[0], let_go_ms[1]);
    if (m.now_ms - (d.space_ms orelse 0) <= wait) return;
    d.still_held = false;
    finish(m, ctx);
}

/// Words came.
pub fn take(m: *Model, heard: dictation.Heard, ctx: *Ctx) Allocator.Error!void {
    var h = heard;
    defer h.deinit(m.gpa);
    const d = &m.dictate;
    if (d.phase == .off or h.id != d.id) return;
    if (h.text.len > 0) d.words_ms = m.now_ms;
    try m.editor.putSpeech(m.gpa, h.text);
    ctx.markDirty();
    const over = h.over orelse return;
    const why = if (d.live) |l| l.look(&d.why_buf).trouble else null;
    close(m);
    try m.editor.closeSpeech(m.gpa, h.text.len > 0);
    switch (over) {
        .well => if (h.text.len == 0) m.setToast(.info, "Nothing was heard"),
        .no_microphone => m.setToast(.err, dictation.no_microphone),
        .no_sound => m.setToast(.err, why orelse "The microphone gives no sound"),
        .no_answer => m.setToast(.err, why orelse "Not written down: the daemon does not answer"),
    }
    for (d.later[0..d.later_len]) |k| try chat_tui_keys.handleKey(m, k, ctx);
    d.later_len = 0;
}

/// Adds the dictated passages of the message to the `body` of a request, which it takes. The daemon
/// tells the model what to make of them.
pub fn tell(gpa: Allocator, body: []u8, content: []const u8, spoken: []const Passage) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .fromOwnedSlice(body);
    errdefer out.deinit(gpa);
    var n: usize = 0;
    for (spoken) |p| {
        // The spaces around the words are nobody's.
        const words = std.mem.trim(u8, content[p.start..p.end], " \t\r\n");
        if (words.len == 0) continue;
        const start = @intFromPtr(words.ptr) - @intFromPtr(content.ptr);
        if (n == 0) {
            out.items.len -= 1;
            try out.appendSlice(gpa, ",\"dictated\":[");
        } else try out.append(gpa, ',');
        try out.print(gpa, "{{\"start\":{d},\"end\":{d}}}", .{ start, start + words.len });
        n += 1;
    }
    if (n > 0) try out.appendSlice(gpa, "]}");
    return out.toOwnedSlice(gpa);
}

/// What to do now, or what is wrong.
pub const Status = struct { text: []const u8, wrong: bool = false };

/// The words under "Listening" or "Writing", written in `buf` when they are made.
pub fn status(m: *const Model, buf: []u8) Status {
    const d = &m.dictate;
    const now: dictation.Dictation.Look = if (d.live) |l| l.look(buf) else .{ .opened = true };
    if (now.trouble) |t| return .{ .text = t, .wrong = true };
    const since = m.now_ms - d.words_ms;
    switch (d.phase) {
        .off => return .{ .text = "" },
        .writing => {
            if (since < slow_ms) return .{ .text = "the last words are coming   esc drops it" };
            const s = std.mem.print(buf, "It takes long, {d} s: the daemon is loading or busy   esc drops it", .{@divTrunc(since, 1000)}) catch "It takes long";
            return .{ .text = s, .wrong = true };
        },
        .listening => {
            if (!now.opened) return .{ .text = if (m.now_ms - d.since_ms > 150) "one moment, the microphone opens" else "" };
            if (now.waits_ms > slow_ms and since > slow_ms) return .{ .text = "It hears you, the words are late", .wrong = true };
            return .{ .text = if (d.by == .key) "any key ends it   esc drops it" else "let go to end it   esc drops it" };
        },
    }
}

const chat_test = @import("chat_tui_test.zig");

const TestLine = struct {
    gpa: Allocator,
    model: *Model,
    harness: *tui.app.TestHarness(Model),

    fn hears(self: TestLine, text: []const u8, over: ?dictation.End) !void {
        _ = try self.harness.send(.{ .custom = .{ .dictated = .{ .id = self.model.dictate.id, .text = try self.gpa.dupe(u8, text), .over = over } } });
    }

    fn has(self: TestLine, text: []const u8, phase: @FieldType(Dictate, "phase")) !void {
        try std.testing.expectEqualStrings(text, self.model.editor.slice());
        try std.testing.expectEqual(phase, self.model.dictate.phase);
    }
};

test "a space that is held dictates at the cursor, and nothing is sent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-dictate");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 90, 24, true);
    defer harness.deinit();
    harness.start();
    const line: TestLine = .{ .gpa = gpa, .model = &model, .harness = &harness };
    const down = "\x1b[32;1:1u";
    const again = "\x1b[32;1:2u";
    const up = "\x1b[32;1:3u";

    // A space is a space, at once.
    _ = try harness.feedBytes("open now\x1b[D\x1b[D\x1b[D\x1b[D" ++ down);
    try line.has("open  now", .off);
    _ = try harness.feedBytes(up ++ "\x7f");

    // Held: what it wrote goes, the words come, the release ends it.
    _ = try harness.feedBytes(down ++ again ++ again ++ again);
    try line.has("open now", .listening);
    try chat_test.expectOnPage(gpa, &harness, &.{ " MIC ", "0:00", "let go to end it   esc drops it" });
    try line.hears("the fig", null);
    try line.has("open the fig now", .listening);
    _ = try harness.feedBytes(up);
    try line.has("open the fig now", .writing);
    // Enter does not send words nobody read; a letter waits for its place.
    _ = try harness.feedBytes("\r!");
    try std.testing.expectEqual(0, model.entries.items.len);
    try line.hears("the big file", .well);
    try line.has("open the big file! now", .off);
    try std.testing.expectEqualSlices(Passage, &.{.{ .start = 5, .end = 17 }}, model.editor.spoken.list.items);

    // Escape gives the line back, and the finger that is still down writes nothing.
    _ = try harness.feedBytes(down ++ again ++ again);
    try line.hears("no no", null);
    _ = try harness.feedBytes("\x1b[27;1:1u" ++ again ++ again ++ up);
    try line.has("open the big file! now", .off);
    // Words that are late belong to nobody.
    try line.hears("no no", .well);
    try line.has("open the big file! now", .off);

    // The other key, which any key closes; nothing heard changes nothing.
    _ = try harness.feedBytes("\x0e");
    try line.has("open the big file! now", .listening);
    _ = try harness.feedBytes("x");
    try line.has("open the big file! now", .writing);
    try line.hears("", .well);
    try line.has("open the big file! now", .off);
    try chat_test.expectOnPage(gpa, &harness, &.{"Nothing was heard"});

    // The window goes away: so does the microphone.
    _ = try harness.feedBytes(down ++ again ++ again ++ "\x1b[O");
    try std.testing.expectEqual(.writing, model.dictate.phase);
    try line.hears("", .no_microphone);
    try line.has("open the big file! now", .off);
}

test "without key releases quick spaces are a hold, and their end is the release" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-dictate-old");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 90, 24, true);
    defer harness.deinit();
    harness.start();
    const line: TestLine = .{ .gpa = gpa, .model = &model, .harness = &harness };

    // All at once: something that was late, not a hold.
    _ = try harness.feedBytes("a    ");
    try line.has("a    ", .off);
    _ = try harness.feedBytes("\x15b");
    model.dictate.space_ms = null;
    _ = try harness.feedBytes(" ");
    try line.has("b ", .off);
    // The keyboard waited before it repeated.
    model.dictate.space_ms.? -= 400;
    var n: usize = 0;
    while (model.dictate.phase == .off and n < 50) : (n += 1) {
        try io.sleep(.fromMilliseconds(15), .awake);
        _ = try harness.feedBytes(" ");
    }
    try line.has("b", .listening);
    try line.hears("two", null);
    model.dictate.space_ms.? -= 100;
    _ = try harness.send(.{ .tick = 0 });
    try line.has("b two", .listening);
    model.dictate.space_ms.? -= 400;
    _ = try harness.send(.{ .tick = 0 });
    try line.has("b two", .writing);
    try line.hears("two words", .well);
    try line.has("b two words", .off);

    // At the end of a link the microphone is not the one of the person: spaces stay spaces.
    state.term_env.remote = true;
    _ = try harness.feedBytes("\x1b[32;1:1u\x1b[32;1:2u\x1b[32;1:2u\x1b[32;1:2u");
    try line.has("b two words", .off);
    try chat_test.expectOnPage(gpa, &harness, &.{"not here"});
}

test "a held space that comes as many presses is a hold, as Ghostty sends it under GTK" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-dictate-ghostty");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 90, 24, true);
    defer harness.deinit();
    harness.start();
    const line: TestLine = .{ .gpa = gpa, .model = &model, .harness = &harness };
    // The bytes of Ghostty 1.4.0, which has no word for a repeat there; with the number lock too.
    const down = "\x1b[32;;32u";
    const up = "\x1b[32;1:3u";

    _ = try harness.feedBytes("\x1b[97;;97u\x1b[97;1:3u\x1b[98;;98u\x1b[98;1:3u\x1b[1;1:1D");
    // Two quick spaces are two spaces, whatever comes between them is short.
    _ = try harness.feedBytes(down ++ up ++ down ++ up);
    try line.has("a  b", .off);
    _ = try harness.feedBytes("\x1b[127u\x1b[127;1:3u\x1b[127u\x1b[127;1:3u");
    // The second press opens the microphone, in the middle of the text.
    _ = try harness.feedBytes(down ++ down);
    try line.has("ab", .listening);
    try chat_test.expectOnPage(gpa, &harness, &.{ " MIC ", "let go to end it" });
    _ = try harness.feedBytes(down ++ down ++ down ++ down);
    try line.has("ab", .listening);
    try line.hears("one two", null);
    _ = try harness.feedBytes(up);
    try line.has("a one two b", .writing);
    try chat_test.expectOnPage(gpa, &harness, &.{" WRITE "});
    try line.hears("one two", .well);
    try line.has("a one two b", .off);

    // Escape, and the finger that stays writes nothing, before the last words or after them.
    _ = try harness.feedBytes(down ++ down ++ down ++ "\x1b[27u" ++ down ++ down ++ down ++ "\x1b[27;1:3u" ++ down ++ up);
    try line.has("a one two b", .off);
    // Another key closes it while space is still down.
    _ = try harness.feedBytes(down ++ down ++ "\x1b[13u" ++ down ++ down);
    try line.has("a one two b", .writing);
    try line.hears("", .well);
    _ = try harness.feedBytes(down ++ down ++ up);
    try line.has("a one two b", .off);
    // The microphone fails while the finger is down.
    _ = try harness.feedBytes("\x1b[32;129;32u\x1b[32;129;32u");
    try line.hears("", .no_microphone);
    _ = try harness.feedBytes(down ++ down ++ up);
    try line.has("a one two b", .off);
    // The release went to another window: the next space is a space.
    _ = try harness.feedBytes(down ++ "\x1b[O\x1b[I" ++ down ++ up ++ "\x1b[127u\x1b[127;1:3u\x1b[127u\x1b[127;1:3u");
    try line.has("a one two b", .off);

    // The other key, held a little: it opens the microphone and does not close it at once.
    const n_down = "\x1b[110;5u";
    _ = try harness.feedBytes(n_down ++ n_down ++ n_down ++ "\x1b[110;5:3u");
    try line.has("a one two b", .listening);
    _ = try harness.feedBytes(n_down);
    try line.has("a one two b", .writing);
    try line.hears("", .well);
}

test "a space held as the first key of all is a hold too" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try chat_test.makeMockState(gpa, io, "s-dictate-first");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 90, 24, true);
    defer harness.deinit();
    harness.start();
    // Nothing was let go yet: this terminal may not tell it, so the pace does.
    _ = try harness.feedBytes("\x1b[32;;32u");
    model.dictate.space_ms.? -= 300;
    var n: usize = 0;
    while (model.dictate.phase == .off and n < 20) : (n += 1) {
        try io.sleep(.fromMilliseconds(30), .awake);
        _ = try harness.feedBytes("\x1b[32;;32u");
    }
    try std.testing.expect(n <= 4);
    try std.testing.expectEqualStrings("", model.editor.slice());
    _ = try harness.feedBytes("\x1b[32;1:3u");
    try std.testing.expectEqual(.writing, model.dictate.phase);
}

test "the daemon is told which words were dictated" {
    const gpa = std.testing.allocator;
    const content = "read é.txt now";
    const plain = try gpa.dupe(u8, "{\"content\":\"read é.txt now\"}");
    const none = try tell(gpa, plain, content, &.{.{ .start = 4, .end = 5 }});
    try std.testing.expectEqualStrings("{\"content\":\"read é.txt now\"}", none);
    const both = try tell(gpa, none, content, &.{ .{ .start = 0, .end = 5 }, .{ .start = 5, .end = 7 } });
    defer gpa.free(both);
    try std.testing.expectEqualStrings("{\"content\":\"read é.txt now\",\"dictated\":[{\"start\":0,\"end\":4},{\"start\":5,\"end\":7}]}", both);
}
