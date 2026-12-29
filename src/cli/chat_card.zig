//! Who sits on the card, who waits in the memory and who sleeps on the disk. The arbiter of neutrino
//! measures and decides; this reads it once a second (`GET /vram/status`), puts it in words, and
//! passes on what one asks of it (`POST /vram/policy`). The names, the colors and the sentences are
//! those of tau studio.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_stream = @import("chat_stream.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const squares = tui.widgets.squares;
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));

/// Under this one is not there: 0.05 GB.
const trace_mib = 51;
/// The model grows and shrinks all the time: only this much of it is told.
const tide_mib = 768;

/// Those that go together.
pub const Group = enum {
    chat,
    senses,
    pictures,
    search,
    other,

    /// Its title in the list.
    pub fn title(self: Group) []const u8 {
        return switch (self) {
            .chat => "Behind the chat",
            .senses => "Senses",
            .pictures => "Pictures",
            .search => "Search",
            .other => "Other",
        };
    }
};

const Known = struct { id: []const u8, group: Group, name: []const u8, hint: []const u8, of: squares.Owner };

/// Everyone who has a name, in the order they are shown.
const known = [_]Known{
    .{ .id = "llm.moe", .group = .chat, .name = "What the model knows", .hint = "Shrinks and grows to leave room", .of = .{ .seat = .knows, .letter = 'K' } },
    .{ .id = "llm.dense", .group = .chat, .name = "The model's core", .hint = "Always there while it is loaded", .of = .{ .seat = .core, .letter = 'M' } },
    .{ .id = "llm.kv_hot", .group = .chat, .name = "This conversation", .hint = "Read once, then kept close", .of = .{ .seat = .thread, .letter = 'C' } },
    .{ .id = "vision.vit", .group = .senses, .name = "Eyes", .hint = "Looks at pictures and pages", .of = .{ .seat = .eyes, .letter = 'E' } },
    .{ .id = "audio.stt", .group = .senses, .name = "Ears", .hint = "Writes down what you say", .of = .{ .seat = .ears, .letter = 'A' } },
    .{ .id = "audio.tts", .group = .senses, .name = "Voice", .hint = "Reads answers aloud", .of = .{ .seat = .voice, .letter = 'V' } },
    .{ .id = "audio.jev", .group = .senses, .name = "Tone", .hint = "Hears how you say it", .of = .{ .seat = .tone, .letter = 'T' } },
    .{ .id = "image.te", .group = .pictures, .name = "Reader", .hint = "Understands your request", .of = .{ .seat = .reader, .letter = 'R' } },
    .{ .id = "image.dit", .group = .pictures, .name = "Painter", .hint = "Draws, step by step", .of = .{ .seat = .painter, .letter = 'P' } },
    .{ .id = "image.vae", .group = .pictures, .name = "Print", .hint = "Turns the drawing into pixels", .of = .{ .seat = .print, .letter = 'I' } },
    .{ .id = "rag.embed", .group = .search, .name = "Search", .hint = "Finds things in your files", .of = .{ .seat = .search, .letter = 'S' } },
    .{ .id = "rag.rerank", .group = .search, .name = "Sorting", .hint = "Puts the best first", .of = .{ .seat = .sorting, .letter = 'O' } },
};

/// What the model does is told in its color.
pub const model_owner = known[0].of;

/// Where someone is.
pub const Place = enum { card, leaving, memory, disk };

/// When someone may be on the card.
pub const Mode = enum {
    auto,
    pinned,
    ephemeral,
    off,

    /// Its name and what it means.
    pub fn words(self: Mode) [2][]const u8 {
        return switch (self) {
            .auto => .{ "When needed", "Comes in, leaves after a quiet while" },
            .pinned => .{ "Always on the card", "Never asked to leave" },
            .ephemeral => .{ "In and out", "Leaves as soon as it is done" },
            .off => .{ "Never", "Whatever needs it will say so" },
        };
    }
};

/// Who comes first, in one choice.
pub const Preset = enum {
    auto,
    voice,
    code,
    image,

    /// Its name and what it means.
    pub fn words(self: Preset) [2][]const u8 {
        return switch (self) {
            .auto => .{ "Auto", "Everyone comes when needed" },
            .voice => .{ "Voice", "Ears and voice stay close, answers start sooner" },
            .code => .{ "Code", "The chat model keeps the card" },
            .image => .{ "Pictures", "The painter comes first" },
        };
    }
};

/// A short text with its own room.
pub const Id = struct {
    buf: [64]u8 = undefined,
    len: u8 = 0,

    fn of(words: []const u8) Id {
        var out: Id = .{};
        const cut = protocol.truncateUtf8(words, out.buf.len);
        @memcpy(out.buf[0..cut.len], cut);
        out.len = @intCast(cut.len);
        return out;
    }

    /// The text.
    pub fn text(self: *const Id) []const u8 {
        return self.buf[0..self.len];
    }
};

/// One who can sit on the card.
pub const Slot = struct {
    id: Id,
    /// Its place in `known`; past the end, it has no name here.
    rank: usize,
    vram_mib: u64 = 0,
    ram_mib: u64 = 0,
    place: Place = .disk,
    mode: Mode = .auto,
    busy: bool = false,
    /// Milliseconds before it leaves; 0 when nobody knows.
    leaves_ms: u64 = 0,

    /// What it is called: its id when it has no name.
    pub fn name(self: *const Slot) []const u8 {
        return if (self.rank < known.len) known[self.rank].name else self.id.text();
    }

    /// What it does.
    pub fn hint(self: *const Slot) []const u8 {
        return if (self.rank < known.len) known[self.rank].hint else "";
    }

    /// Those it goes with.
    pub fn group(self: *const Slot) Group {
        return if (self.rank < known.len) known[self.rank].group else .other;
    }

    /// Its color.
    pub fn of(self: *const Slot) squares.Owner {
        return if (self.rank < known.len) known[self.rank].of else .{ .letter = '?' };
    }

    /// It has a share of the card that one can see.
    pub fn isHere(self: *const Slot) bool {
        return self.vram_mib >= trace_mib;
    }

    /// What it keeps in the memory of the computer. What is on the disk keeps nothing there, even
    /// when it has a place of its own.
    pub fn inMemory(self: *const Slot) u64 {
        return if (self.place == .disk) 0 else self.ram_mib;
    }

    /// Where it is, in words.
    pub fn where(self: *const Slot, buf: []u8) []const u8 {
        if (self.mode == .off) return "Off";
        if (self.busy) return "Working";
        return switch (self.place) {
            .card => "On the card",
            .memory => "In memory",
            .disk => "On disk",
            .leaving => {
                if (self.leaves_ms == 0) return "May leave";
                const s = (self.leaves_ms + 999) / 1000;
                return std.mem.print(buf, "Leaves in {d}:{d:0>2}", .{ s / 60, s % 60 }) catch "May leave";
            },
        };
    }
};

/// Most who are shown.
const max_slots = squares.max_parts - 1;

/// Room for the parts of a memory.
pub const Parts = [squares.max_parts]squares.Part;

/// The card and the memory at one moment.
pub const Look = struct {
    used_mib: u64 = 0,
    total_mib: u64 = 0,
    /// What the other programs of the computer have.
    other_mib: u64 = 0,
    ram_used_mib: u64 = 0,
    ram_total_mib: u64 = 0,
    /// The limit, and how far it can go up; 0 when it is not told.
    limit_mib: u64 = 0,
    top_mib: u64 = 0,
    /// Empty when no model is loaded, or on its way.
    active: Id = .{},
    loading: Id = .{},
    slots_buf: [max_slots]Slot = undefined,
    len: usize = 0,

    /// Everyone, in the order they are shown.
    pub fn slots(self: *const Look) []const Slot {
        return self.slots_buf[0..self.len];
    }

    /// The card: the other programs, then everyone. The slot `i` is the part `i + 1`.
    pub fn card(self: *const Look, buf: *Parts) []const squares.Part {
        buf[0] = .{ .amount = self.other_mib };
        for (self.slots(), buf[1..][0..self.len]) |*s, *p| p.* = .{ .of = s.of(), .amount = s.vram_mib, .busy = s.busy, .leaving = s.place == .leaving };
        return buf[0 .. self.len + 1];
    }

    /// The memory of the computer: everyone, then all the rest. The slot `i` is the part `i`.
    pub fn memory(self: *const Look, buf: *Parts) []const squares.Part {
        var ours: u64 = 0;
        for (self.slots(), buf[0..self.len]) |*s, *p| {
            p.* = .{ .of = s.of(), .amount = s.inMemory(), .seen = true };
            ours += p.amount;
        }
        buf[self.len] = .{ .amount = self.ram_used_mib -| ours };
        return buf[0 .. self.len + 1];
    }

    /// The lowest and the highest limit one can ask for, both on a step.
    pub fn bounds(self: *const Look) struct { u64, u64 } {
        const top = if (self.top_mib > 0) self.top_mib else self.total_mib;
        const high = top / step_mib * step_mib;
        return .{ @min(high, @min(12 * 1024, self.total_mib / 2048 * 1024)), high };
    }
};

/// How much one key moves the limit: half a GB.
pub const step_mib = 512;

/// Why nothing is known.
pub const Lost = enum {
    tau,
    neutrino,
    nobody,

    /// The same in words.
    pub fn words(self: Lost) []const u8 {
        return switch (self) {
            .tau => "tau does not answer",
            .neutrino => "neutrino does not answer",
            .nobody => "This neutrino does not say who is on the card",
        };
    }
};

/// What one asks of the arbiter.
pub const Change = union(enum) {
    mode: struct { slot: Slot, mode: Mode },
    preset: Preset,
    /// The limit, in MiB.
    limit: u64,

    /// The body of the request.
    pub fn write(self: *const Change, buf: []u8) std.Io.Writer.Error![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        switch (self.*) {
            .mode => |*c| try w.print("{{\"modes\":{{{f}:\"{t}\"}}}}", .{ std.json.fmt(c.slot.id.text(), .{}), c.mode }),
            .preset => |p| try w.print("{{\"preset\":\"{t}\"}}", .{p}),
            .limit => |mib| try w.print("{{\"ceiling_mib\":{d}}}", .{mib}),
        }
        return w.buffered();
    }
};

/// What comes back from tau.
pub const Told = union(enum) {
    /// On its own: it is larger than all the other events.
    look: *Look,
    lost: Lost,
    /// A change was made, or `why` it was not.
    changed: struct { what: Change, why: ?[]const u8 = null },

    /// Releases the look.
    pub fn deinit(self: *Told, gpa: Allocator) void {
        if (self.* == .look) gpa.destroy(self.look);
    }
};

/// One thing that moved.
pub const Line = struct { of: squares.Owner, text: Id };

/// What is known of the card, and what it was.
pub const Card = struct {
    look: ?Look = null,
    lost: ?Lost = null,
    history: squares.History = .{},
    lines: [5]Line = undefined,
    lines_len: usize = 0,
    /// A look is on its way since `asked_ms`.
    asking: bool = false,
    asked_ms: ?i64 = null,

    /// What moved, the last one first.
    pub fn moved(self: *const Card) []const Line {
        return self.lines[0..self.lines_len];
    }

    /// Tells that something moved.
    pub fn say(self: *Card, of: squares.Owner, comptime fmt: []const u8, args: anytype) void {
        var buf: [96]u8 = undefined;
        const text = std.mem.print(&buf, fmt, args) catch return;
        self.lines_len = @min(self.lines_len + 1, self.lines.len);
        std.mem.copyBackwards(Line, self.lines[1..self.lines_len], self.lines[0 .. self.lines_len - 1]);
        self.lines[0] = .{ .of = of, .text = .of(text) };
    }

    /// Forgets what was seen: it is no more the last minute.
    pub fn forget(self: *Card) void {
        self.history = .{};
        self.lines_len = 0;
        self.look = null;
    }

    /// Keeps a new look. `answering`: the model writes for someone now.
    pub fn take(self: *Card, new: Look, answering: bool) void {
        var look = new;
        for (look.slots_buf[0..look.len]) |*s| {
            if (s.group() == .chat and s.vram_mib > 0 and answering) s.busy = true;
        }
        if (self.look) |*old| self.tell(old, &look);
        self.lost = null;
        self.look = look;
        var buf: Parts = undefined;
        self.history.push(look.card(&buf));
    }

    /// What changed since the last look, in words.
    fn tell(self: *Card, old: *const Look, now: *const Look) void {
        for (now.slots()) |*s| {
            const was = for (old.slots()) |*o| {
                if (std.mem.eql(u8, o.id.text(), s.id.text())) break o;
            } else continue;
            const here = s.isHere();
            const before = was.isHere();
            if (s.group() == .chat) {
                if (s.rank != 0 or !here or !before) continue;
                if (was.vram_mib > s.vram_mib + tide_mib) self.say(s.of(), "The model gives {d:.1} GB back", .{gib(was.vram_mib - s.vram_mib)});
                if (s.vram_mib > was.vram_mib + tide_mib) self.say(s.of(), "The model takes {d:.1} GB more", .{gib(s.vram_mib - was.vram_mib)});
            } else if (here and !before) {
                self.say(s.of(), "{s} came in from {s}", .{ s.name(), if (was.place == .memory) "memory" else "the disk" });
            } else if (!here and before) {
                if (s.place == .memory) self.say(s.of(), "{s} went back to memory", .{s.name()}) else self.say(s.of(), "{s} left the card", .{s.name()});
            } else if (s.busy and !was.busy) self.say(s.of(), "{s} is working", .{s.name()});
        }
    }

    /// A change was made: it is told, and shown before the next look.
    pub fn changed(self: *Card, what: *const Change) void {
        switch (what.*) {
            .mode => |*c| {
                const s = &c.slot;
                switch (c.mode) {
                    .pinned => self.say(s.of(), "{s} stays on the card", .{s.name()}),
                    .off => self.say(s.of(), "{s} is turned off", .{s.name()}),
                    .auto => self.say(s.of(), "{s}: when needed", .{s.name()}),
                    .ephemeral => self.say(s.of(), "{s}: in and out", .{s.name()}),
                }
                if (self.look) |*look| for (look.slots_buf[0..look.len]) |*o| {
                    if (std.mem.eql(u8, o.id.text(), s.id.text())) o.mode = c.mode;
                };
            },
            .preset => |p| self.say(.{}, "{s}", .{p.words()[1]}),
            .limit => |mib| {
                self.say(.{}, "The card fills up to {d} GB", .{gib(mib)});
                if (self.look) |*look| look.limit_mib = mib;
            },
        }
    }
};

/// MiB as GB.
pub fn gib(mib: u64) f64 {
    return @as(f64, @floatFromInt(mib)) / 1024.0;
}

/// A size in words, empty when there is nothing to speak of.
pub fn sizeText(buf: []u8, mib: u64) []const u8 {
    if (mib < trace_mib) return "";
    return (if (mib < 1024) std.mem.print(buf, "{d} MB", .{mib}) else std.mem.print(buf, "{d:.1} GB", .{gib(mib)})) catch "";
}

// ---- what neutrino answers

const Resource = struct {
    id: []const u8,
    registered: ?bool = null,
    state: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    vram_mib: ?u64 = null,
    pinned_mib: ?u64 = null,
    active_leases: ?u64 = null,
    expires_in_ms: ?f64 = null,
};

const Status = struct {
    card_used_mib: ?u64 = null,
    card_total_mib: ?u64 = null,
    other_vram_mib: ?u64 = null,
    ram_used_mib: ?u64 = null,
    ram_total_mib: ?u64 = null,
    vram_ceiling_mib: ?u64 = null,
    hard_ceiling_mib: ?u64 = null,
    active_model: ?[]const u8 = null,
    loading_model: ?[]const u8 = null,
    resources: ?[]const Resource = null,
};

const states: std.StaticStringMap(Place) = .initComptime(.{
    .{ "gpu_resident", .card },
    .{ "reclaimable", .leaving },
    .{ "pinned_host", .memory },
    .{ "cold", .disk },
});

fn slotOf(r: *const Resource) Slot {
    const rank = for (known, 0..) |k, i| {
        if (std.mem.eql(u8, k.id, r.id)) break i;
    } else known.len;
    const vram = r.vram_mib orelse 0;
    const place = states.get(r.state orelse "") orelse if (vram > 0) Place.card else .disk;
    const leaves = r.expires_in_ms orelse 0;
    return .{
        .id = .of(r.id),
        .rank = rank,
        .vram_mib = vram,
        .ram_mib = r.pinned_mib orelse 0,
        .place = if (place == .card and leaves > 0) .leaving else place,
        .mode = std.meta.stringToEnum(Mode, r.mode orelse "") orelse .auto,
        .busy = (r.active_leases orelse 0) > 0,
        .leaves_ms = std.math.lossyCast(u64, leaves),
    };
}

fn isBefore(_: void, a: Slot, b: Slot) bool {
    return a.rank < b.rank;
}

/// Reads the answer to `GET /vram/status`. `null` when it is something else.
pub fn read(gpa: Allocator, body: []const u8) ?Look {
    const parsed = std.json.parseFromSlice(Status, gpa, body, .{ .ignore_unknown_fields = true }) catch |err| {
        log.debug("the card is not understood: {t}", .{err});
        return null;
    };
    defer parsed.deinit();
    const s = &parsed.value;
    var look: Look = .{
        .used_mib = s.card_used_mib orelse 0,
        .total_mib = s.card_total_mib orelse 0,
        .ram_used_mib = s.ram_used_mib orelse 0,
        .ram_total_mib = s.ram_total_mib orelse 0,
        .limit_mib = s.vram_ceiling_mib orelse 0,
        .top_mib = s.hard_ceiling_mib orelse 0,
        .active = .of(s.active_model orelse ""),
        .loading = .of(s.loading_model orelse ""),
    };
    var ours: u64 = 0;
    for (s.resources orelse &.{}) |*r| {
        const slot = slotOf(r);
        if (r.registered != true and slot.vram_mib == 0 and slot.ram_mib == 0) continue;
        if (look.len == max_slots) break;
        ours +|= slot.vram_mib;
        look.slots_buf[look.len] = slot;
        look.len += 1;
    }
    std.sort.insertion(Slot, look.slots_buf[0..look.len], {}, isBefore);
    look.other_mib = s.other_vram_mib orelse look.used_mib -| ours;
    return if (look.total_mib == 0 and look.len == 0) null else look;
}

/// Looks at the card once, away from the thread of the interface.
pub fn lookAsync(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, queue: *Queue) void {
    var told = lookOnce(gpa, io, endpoint);
    queue.putOne(io, .{ .custom = .{ .card = told } }) catch told.deinit(gpa);
}

fn lookOnce(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint) Told {
    var resp = http.requestJson(gpa, io, endpoint, "GET", "/vram/status", null) catch |err| {
        log.debug("the card was not seen: {t}", .{err});
        return .{ .lost = .tau };
    };
    defer resp.deinit(gpa);
    if (resp.status != 200) return .{ .lost = if (resp.status == 404) .nobody else .neutrino };
    const look = read(gpa, resp.body) orelse return .{ .lost = .nobody };
    const own = gpa.create(Look) catch return .{ .lost = .tau };
    own.* = look;
    return .{ .look = own };
}

/// Asks for a change, and says how it went.
pub fn changeAsync(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, what: Change, queue: *Queue) void {
    var buf: [256]u8 = undefined;
    const why: ?[]const u8 = why: {
        const body = what.write(&buf) catch break :why "This cannot be asked";
        var resp = http.requestJson(gpa, io, endpoint, "POST", "/vram/policy", body) catch break :why Lost.tau.words();
        defer resp.deinit(gpa);
        if (resp.status >= 200 and resp.status < 300) break :why null;
        log.warn("the card was not changed: HTTP {d}", .{resp.status});
        break :why if (resp.status >= 500) Lost.neutrino.words() else "neutrino refused it";
    };
    queue.putOne(io, .{ .custom = .{ .card = .{ .changed = .{ .what = what, .why = why } } } }) catch return;
}

// ---- Unit tests ------------------------------------------------------------

/// A card with everyone on it, for the tests: `moe`, `tts` and `dit` are their shares in MiB.
pub fn sample(gpa: Allocator, moe: u32, tts: u32, dit: u32) (Allocator.Error || error{NotRead})!Look {
    const body = try gpa.print(
        \\{{"card_used_mib":{d},"card_total_mib":24122,"other_vram_mib":1945,"ram_used_mib":31000,"ram_total_mib":64209,
        \\"vram_ceiling_mib":22528,"hard_ceiling_mib":23552,"active_model":"qwen4-35b-a3b","loading_model":null,"resources":[
        \\{{"id":"rag.embed","registered":true,"state":"cold","mode":"off","vram_mib":0,"pinned_mib":0}},
        \\{{"id":"image.dit","registered":true,"state":"{s}","mode":"ephemeral","vram_mib":{d},"pinned_mib":0,"active_leases":0,"expires_in_ms":null}},
        \\{{"id":"audio.tts","registered":true,"state":"{s}","mode":"pinned","vram_mib":{d},"pinned_mib":708,"expires_in_ms":{s}}},
        \\{{"id":"audio.jev","registered":true,"state":"cold","mode":"auto","vram_mib":0,"pinned_mib":687}},
        \\{{"id":"audio.stt","registered":true,"state":"pinned_host","mode":"auto","vram_mib":0,"pinned_mib":269}},
        \\{{"id":"image.te","registered":false,"state":"cold","mode":"auto","vram_mib":0,"pinned_mib":0}},
        \\{{"id":"llm.kv_hot","registered":true,"state":"gpu_resident","mode":"auto","vram_mib":1500,"pinned_mib":0}},
        \\{{"id":"llm.moe","registered":true,"state":"gpu_resident","mode":"auto","vram_mib":{d},"pinned_mib":0}}]}}
    , .{ 1945 + 1500 + moe + tts + dit, if (dit > 0) "gpu_resident" else "cold", dit, if (tts > 0) "gpu_resident" else "pinned_host", tts, if (tts > 0) "4200" else "null", moe });
    defer gpa.free(body);
    return read(gpa, body) orelse error.NotRead;
}

test "the answer is read in the order of the studio, and what is null or missing is no trouble" {
    const gpa = std.testing.allocator;
    const look = try sample(gpa, 13_000, 700, 0);
    const names = [_][]const u8{ "What the model knows", "This conversation", "Ears", "Voice", "Tone", "Painter", "Search" };
    try std.testing.expectEqual(names.len, look.len);
    for (names, look.slots()) |n, *s| try std.testing.expectEqualStrings(n, s.name());
    try std.testing.expectEqualStrings("qwen4-35b-a3b", look.active.text());
    var buf: [32]u8 = undefined;
    const at = [_][]const u8{ "On the card", "On the card", "In memory", "Leaves in 0:05", "On disk", "On disk", "Off" };
    for (at, look.slots()) |w, *s| try std.testing.expectEqualStrings(w, s.where(&buf));

    const odd = read(gpa,
        \\{"card_used_mib":3000,"card_total_mib":24122,"other_vram_mib":null,"active_model":null,"new":[1],
        \\"resources":[{"id":"new.thing","registered":true,"state":"hot","mode":"later","vram_mib":1000,"pinned_mib":null,"active_leases":null},{"id":"audio.tts"}]}
    ).?;
    try std.testing.expectEqual(1, odd.len);
    try std.testing.expectEqual(2000, odd.other_mib);
    try std.testing.expectEqualStrings("new.thing", odd.slots()[0].name());
    try std.testing.expectEqual(Place.card, odd.slots()[0].place);
    try std.testing.expectEqual(Group.other, odd.slots()[0].group());
    try std.testing.expectEqual(null, read(gpa, "{\"resources\":null}"));
    try std.testing.expectEqual(null, read(gpa, "not json"));
    try std.testing.expectEqual(0, read(gpa, "{\"card_total_mib\":24122}").?.len);
}

test "what is on the disk takes no square of the memory, even with a place of its own" {
    const look = try sample(std.testing.allocator, 13_000, 0, 0);
    var buf: Parts = undefined;
    const shelf: squares.Squares = .{ .parts = look.memory(&buf), .total = look.ram_total_mib, .cols = 36, .rows = 2, .step = 2, .by_row = true };
    // Ears 269 and Voice 708 have a square each, Tone 687 has none: it is on the disk.
    const want = [_]u16{ 0, 0, 1, 1, 0, 0, 0 };
    for (want, 0..) |n, i| try std.testing.expectEqual(n, shelf.count(i));
    var sum: u16 = 0;
    for (0..look.len + 1) |i| sum += shelf.count(i);
    try std.testing.expectEqual(35, sum);
}

test "what moved is told as in the studio, the last one first, and small tides are not" {
    const gpa = std.testing.allocator;
    var c: Card = .{};
    c.take(try sample(gpa, 13_000, 0, 0), false);
    try std.testing.expectEqual(0, c.moved().len);
    c.take(try sample(gpa, 12_800, 700, 0), false);
    c.take(try sample(gpa, 3_000, 700, 9_600), false);
    c.take(try sample(gpa, 12_800, 0, 0), true);
    const want = [_][]const u8{ "Painter left the card", "Voice went back to memory", "The model takes 9.6 GB more", "Painter came in from the disk", "The model gives 9.6 GB back" };
    try std.testing.expectEqual(want.len, c.moved().len);
    for (want, c.moved()) |w, *l| try std.testing.expectEqualStrings(w, l.text.text());
    try std.testing.expectEqual(4, c.history.len);
    try std.testing.expect(c.look.?.slots()[0].busy and !c.look.?.slots()[3].busy);
    // Someone who starts to work is told too, and one that was there stays quiet.
    var at_work = try sample(gpa, 12_800, 700, 0);
    c.take(at_work, false);
    at_work.slots_buf[3].busy = true;
    c.take(at_work, false);
    try std.testing.expectEqualStrings("Voice is working", c.moved()[0].text.text());
    try std.testing.expectEqualStrings("Voice came in from memory", c.moved()[1].text.text());
}

test "a change is asked in the words of neutrino, told in ours, and the limit has bounds" {
    const gpa = std.testing.allocator;
    var c: Card = .{};
    c.take(try sample(gpa, 13_000, 0, 0), false);
    var buf: [128]u8 = undefined;
    const all = [_]struct { Change, []const u8, []const u8 }{
        .{ .{ .mode = .{ .slot = c.look.?.slots()[3], .mode = .off } }, "{\"modes\":{\"audio.tts\":\"off\"}}", "Voice is turned off" },
        .{ .{ .mode = .{ .slot = c.look.?.slots()[2], .mode = .pinned } }, "{\"modes\":{\"audio.stt\":\"pinned\"}}", "Ears stays on the card" },
        .{ .{ .mode = .{ .slot = c.look.?.slots()[5], .mode = .ephemeral } }, "{\"modes\":{\"image.dit\":\"ephemeral\"}}", "Painter: in and out" },
        .{ .{ .preset = .image }, "{\"preset\":\"image\"}", "The painter comes first" },
        .{ .{ .limit = 22_016 }, "{\"ceiling_mib\":22016}", "The card fills up to 21.5 GB" },
    };
    for (all) |x| {
        try std.testing.expectEqualStrings(x[1], try x[0].write(&buf));
        c.changed(&x[0]);
        try std.testing.expectEqualStrings(x[2], c.moved()[0].text.text());
    }
    const look = &c.look.?;
    try std.testing.expectEqual(Mode.off, look.slots()[3].mode);
    try std.testing.expectEqual(22_016, look.limit_mib);
    // From 12 GB, or half of a small card, to what the card can give.
    const low, const high = look.bounds();
    try std.testing.expectEqual(11 * 1024, low);
    try std.testing.expectEqual(23_552, high);
    const big: Look = .{ .total_mib = 48_000, .top_mib = 47_100 };
    try std.testing.expectEqual(12 * 1024, big.bounds()[0]);
    try std.testing.expectEqual(46_592, big.bounds()[1]);
}
