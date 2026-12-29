//! When the films of tau play in `tau chat`: on the whole window the first time in a run, when
//! nobody is writing, then in the empty rows above the line. They never hide a word that came
//! since, and any key ends them.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_tui = @import("chat_tui.zig");
const Sound = @import("sound.zig").Sound;

const Allocator = std.mem.Allocator;
const Model = chat_tui.ChatTuiModel;
const films = tui.widgets.films;
/// Which film.
pub const Name = films.Name;

/// Time without a key after which nobody is writing.
const calm_ms = 2000;
/// A turn at least this long ends with a film.
pub const long_turn_ms = 30_000;
/// Rows a film needs in the conversation.
pub const band_rows = 8;
/// Columns it needs there.
pub const band_cols = 76;

const Playing = struct {
    name: Name,
    frame: u16 = 0,
    whole: bool,
};

/// What plays, and what already played since tau chat opened.
pub const Player = struct {
    films: films.Films = .{},
    playing: ?Playing = null,
    seen: std.EnumSet(Name) = .empty,
    /// Size of the window at the last frame.
    cols: u16 = 80,
    rows: u16 = 24,
    model_buf: [20]u8 = undefined,
    parts_buf: [40]films.Part = undefined,
    story: films.Story = .{},

    /// Releases the frames and the picture.
    pub fn deinit(self: *Player, gpa: Allocator) void {
        self.films.deinit(gpa);
        self.dropPicture(gpa);
    }

    fn dropPicture(self: *Player, gpa: Allocator) void {
        if (self.story.picture) |*p| p.deinit(gpa);
        self.story.picture = null;
    }

    /// Whether a film has the whole window.
    pub fn isWhole(self: *const Player) bool {
        const p = self.playing orelse return false;
        return p.whole and self.cols >= 80 and self.rows >= 24;
    }

    /// Whether a film plays among the words.
    pub fn inBand(self: *const Player) bool {
        const p = self.playing orelse return false;
        return !p.whole;
    }

    /// Draws the frame that is due.
    pub fn render(self: *Player, gpa: Allocator, surf: tui.buffer.Surface, theme: tui.style.Theme) void {
        const p = self.playing orelse return;
        self.films.render(gpa, surf, theme, p.name, p.frame, self.story, p.whole);
    }

    fn next(self: *Player) bool {
        const p = if (self.playing) |*p| p else return false;
        p.frame += 1;
        if (p.frame >= films.length(p.name)) self.playing = null;
        return true;
    }
};

/// The next frame, and its sound when it is the one that starts it. Returns `false` when nothing plays.
pub fn tick(m: *Model) bool {
    if (!m.films.next()) return false;
    sound(m);
    return true;
}

/// Starts the sound of the film on the frame it belongs to: the music with the first one, the
/// short sounds on the first cut. Among the words it is half as loud.
fn sound(m: *Model) void {
    const p = m.films.playing orelse return;
    const s = soundOf(p.name);
    if (p.frame != if (isShort(s)) films.firstCut(p.name) else 0) return;
    if (m.hears()) m.speaker.play(s, if (p.whole) 1 else 0.5);
}

fn isShort(s: Sound) bool {
    return s == .ask or s == .halt;
}

fn soundOf(name: Name) Sound {
    return switch (name) {
        inline else => |n| @field(Sound, @tagName(n)),
    };
}

/// The film leaves before its end, and so does its sound.
pub fn stop(m: *Model) void {
    if (m.films.playing == null) return;
    m.films.playing = null;
    m.speaker.hush(true);
}

/// Starts a film, if this is a moment for it.
pub fn play(m: *Model, name: Name) void {
    const f = &m.films;
    const env = m.state.term_env;
    if (m.dictate.isOn() or m.talking.isOn()) return;
    if (m.motion != .all or env.remote or env.no_color or !m.focus) {
        if (isShort(soundOf(name))) m.hear(soundOf(name));
        return;
    }
    if (f.playing) |p| {
        // What needs the person goes first.
        const urgent = p.name == .ask or p.name == .halt;
        if (urgent and name != .ask and name != .halt) return;
    }
    const writing = m.editor.slice().len > 0 or m.palette.open or m.sessions.open or m.model_ui.list.open;
    const calm = !writing and m.look.at == null and (name == .opening or m.now_ms - m.last_key_ms >= calm_ms);
    const whole = calm and !f.seen.contains(name);
    f.seen.insert(name);
    if (!whole and name == .picture) return m.hear(.land);
    f.playing = .{ .name = name, .whole = whole };
    sound(m);
}

/// A key while a film has the window ends it. Returns `true` when the key was only for that:
/// a question nobody saw yet must not be answered.
pub fn endByKey(m: *Model) bool {
    if (!m.films.isWhole()) return false;
    const name = m.films.playing.?.name;
    stop(m);
    return name == .ask;
}

/// A model came in.
pub fn modelIn(m: *Model, name: []const u8) void {
    const f = &m.films;
    const short = protocol.fmt.shortModelName(name);
    const n = @min(short.len, f.model_buf.len);
    for (f.model_buf[0..n], short[0..n]) |*c, s| c.* = std.ascii.toUpper(s);
    f.story.model = f.model_buf[0..n];
    play(m, .model);
}

/// Agents left: `n` work now.
pub fn agentsOut(m: *Model, n: usize) void {
    m.films.story.agents = @intCast(@min(n, 99));
    play(m, .split);
}

/// A long turn ended well.
pub fn turnDone(m: *Model) void {
    const f = &m.films;
    var n: usize = 0;
    const steps = m.reel.turn.steps.items;
    for (steps[steps.len -| f.parts_buf.len..]) |s| {
        f.parts_buf[n] = .{ .hue = s.kind.hue() orelse continue, .ms = s.ms };
        n += 1;
    }
    f.story.parts = f.parts_buf[0..n];
    play(m, .done);
}

/// A drawing is ready.
pub fn pictureReady(m: *Model, img: protocol.png.RgbImage) void {
    const f = &m.films;
    if (f.playing) |p| if (p.name == .picture) return;
    const own = m.gpa.dupe(u8, img.pixels) catch return;
    f.dropPicture(m.gpa);
    f.story.picture = .{ .width = img.width, .height = img.height, .pixels = own };
    play(m, .picture);
}

test "a film has the window the first time, then only empty rows, and a key ends it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-films");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    play(&model, .opening);
    _ = try harness.send(.{ .tick = 1 });
    try std.testing.expect(model.films.isWhole());
    try mock.expectNotOnPage(gpa, &harness, "Start a thread");
    // The key ends the film and is not lost.
    _ = try harness.feedBytes("h");
    try std.testing.expectEqualStrings("h", model.editor.slice());
    try mock.expectOnPage(gpa, &harness, &.{"Start a thread"});

    // The second time it stays above the line, and never over words.
    _ = try harness.feedBytes("ello\r");
    model.last_key_ms = -100_000;
    modelIn(&model, "Local-8B");
    _ = try harness.render();
    try std.testing.expect(model.films.isWhole());
    try mock.expectNotOnPage(gpa, &harness, "hello");
    while (model.films.playing != null) _ = try harness.send(.{ .tick = 1 });
    modelIn(&model, "Local-8B");
    for (0..22) |_| _ = try harness.send(.{ .tick = 1 });
    try mock.expectOnPage(gpa, &harness, &.{ "hello", "LOCAL-8B  LOCAL-8B", "Say something" });

    // A question behind a film is never answered by the key that ends it.
    model.last_key_ms = -100_000;
    _ = try harness.send(.{ .custom = .{ .approval_required = .{
        .approval_id = try gpa.dupe(u8, "a-1"),
        .cmd = try gpa.dupe(u8, "make"),
        .needs = try gpa.dupe(u8, ""),
        .reason = try gpa.dupe(u8, ""),
        .judge_verdict = try gpa.dupe(u8, ""),
        .timeout_ms = 60_000,
    } } });
    try std.testing.expect(model.films.isWhole());
    _ = try harness.feedBytes("1");
    try std.testing.expect(model.approval_modal.open and !model.films.isWhole());
    try mock.expectOnPage(gpa, &harness, &.{"Run this?"});

    // Less movement, no film.
    model.motion = .small;
    model.films.playing = null;
    play(&model, .halt);
    try std.testing.expectEqual(null, model.films.playing);
}
