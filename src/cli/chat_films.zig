//! When the films of tau play in `tau chat`: on the whole window the first time in a run, when
//! nobody is writing, then in the empty rows above the line. They never hide a word that came
//! since, and any key ends them.

const std = @import("std");
const protocol = @import("protocol");
const tui = @import("tui");
const chat_tui = @import("chat_tui.zig");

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

    /// The next frame. Returns `false` when nothing plays.
    pub fn tick(self: *Player) bool {
        const p = if (self.playing) |*p| p else return false;
        p.frame += 1;
        if (p.frame >= films.length(p.name)) self.playing = null;
        return true;
    }
};

/// Starts a film, if this is a moment for it.
pub fn play(m: *Model, name: Name) void {
    const f = &m.films;
    const env = m.state.term_env;
    if (m.motion != .all or env.remote or env.no_color or !m.focus) return;
    if (f.playing) |p| {
        // What needs the person goes first.
        const urgent = p.name == .ask or p.name == .halt;
        if (urgent and name != .ask and name != .halt) return;
    }
    const writing = m.editor.slice().len > 0 or m.palette.open or m.sessions.open or m.model_ui.modal.open;
    const calm = !writing and (name == .opening or m.now_ms - m.last_key_ms >= calm_ms);
    const whole = calm and !f.seen.contains(name);
    f.seen.insert(name);
    if (!whole and name == .picture) return;
    f.playing = .{ .name = name, .whole = whole };
}

/// A key while a film has the window ends it. Returns `true` when the key was only for that:
/// a question nobody saw yet must not be answered.
pub fn endByKey(m: *Model) bool {
    if (!m.films.isWhole()) return false;
    const name = m.films.playing.?.name;
    m.films.playing = null;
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
