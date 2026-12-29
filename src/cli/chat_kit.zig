//! What a picture is drawn with: a model, the LoRAs on it, the steps and the guidance. Each model
//! keeps its own LoRAs. tau knows the rules and refuses; here one only sees what goes together.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat_size = @import("chat_size.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);
const Model = chat_tui.ChatTuiModel;
const Ctx = tui.app.Context(chat_stream.ChatAsyncEvent);
const Queue = std.Io.Queue(tui.app.AppEvent(chat_stream.ChatAsyncEvent));
const dropdown = tui.widgets.dropdown;

/// Models shown, at most.
const max_models = 12;
/// LoRAs on one model, at most.
const max_taken = 8;
/// Rows of the list, at most.
pub const max_rows = 96;
/// How long an answer about what can draw is believed.
const fresh_ms = 60_000;

/// From so much to so much, and what is usual.
pub const Span = struct {
    min: f64,
    max: f64,
    usual: ?f64 = null,

    /// What suits both, or nothing.
    fn meet(a: ?Span, b: ?Span) error{Apart}!?Span {
        const x = a orelse return b;
        const y = b orelse return x;
        const lo = @max(x.min, y.min);
        const hi = @min(x.max, y.max);
        if (lo > hi) return error.Apart;
        return .{ .min = lo, .max = hi, .usual = if (y.usual orelse x.usual) |u| std.math.clamp(u, lo, hi) else null };
    }

    fn has(self: Span, n: f64) bool {
        return n >= self.min and n <= self.max;
    }

    /// `4`, or `4 to 8`.
    fn write(self: Span, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}", .{self.min});
        if (self.max > self.min) try w.print(" to {d}", .{self.max});
    }
};

/// How many steps, or how close to the words.
pub const Kind = enum { steps, guidance };

/// `4 to 8 steps, guidance 1`.
fn writeAsks(w: *std.Io.Writer, steps: ?Span, guidance: ?Span) std.Io.Writer.Error!void {
    if (steps) |s| {
        try s.write(w);
        try w.writeAll(if (s.max == 1) " step" else " steps");
    }
    if (guidance) |g| {
        try w.writeAll(if (steps != null) ", guidance " else "guidance ");
        try g.write(w);
    }
}

/// A model that draws, as tau-imagine tells it.
pub const Painter = struct {
    id: []const u8,
    sizes: struct { max_pixels_now: u64 = 0, max_side: u32 = 2048 } = .{},
    default_steps: ?f64 = null,
    steps: ?Limit = null,
    guidance: ?Limit = null,

    const Limit = struct { min: f64 = 1, max: f64 = 100, default: ?f64 = null };

    fn span(self: Painter, k: Kind) Span {
        const said = switch (k) {
            .steps => self.steps,
            .guidance => self.guidance orelse Limit{ .max = 1, .default = 1 },
        } orelse Limit{};
        return .{ .min = said.min, .max = said.max, .usual = said.default orelse if (k == .steps) self.default_steps else 1 };
    }
};

/// A small add-on for a model, as tau tells it.
pub const Lora = struct {
    id: []const u8,
    title: []const u8 = "",
    models: []const []const u8 = &.{},
    strength: struct { default: f64 = 1, min: f64 = 0, max: f64 = 2 } = .{},
    about: ?[]const u8 = null,
    offered: bool = false,
    missing: bool = false,
    steps: ?Span = null,
    guidance: ?Span = null,
    /// What its file or its name says of that: a number, or a span, of each.
    suggests: ?std.json.Value = null,

    fn name(self: *const Lora) []const u8 {
        return if (self.title.len > 0) self.title else self.id;
    }

    fn span(self: *const Lora, k: Kind) ?Span {
        return switch (k) {
            .steps => self.steps,
            .guidance => self.guidance,
        };
    }

    fn isFor(self: *const Lora, model: []const u8) bool {
        for (self.models) |m| if (std.mem.eql(u8, m, model)) return true;
        return false;
    }

    /// Its file, or its name, says what it needs, and nobody did yet.
    fn hasHint(self: *const Lora) bool {
        return self.steps == null and self.guidance == null and (self.said(.steps) != null or self.said(.guidance) != null);
    }

    fn said(self: *const Lora, k: Kind) ?Span {
        const s = self.suggests orelse return null;
        if (s != .object) return null;
        const v = s.object.get(@tagName(k)) orelse return null;
        if (numberOf(v)) |n| return .{ .min = n, .max = n, .usual = n };
        if (v != .object) return null;
        const lo = numberOf(v.object.get("min") orelse .null) orelse return null;
        const hi = numberOf(v.object.get("max") orelse .null) orelse return null;
        return if (lo > hi) null else .{ .min = lo, .max = hi, .usual = numberOf(v.object.get("usual") orelse .null) };
    }

    /// Who says it, for the row that proposes it.
    fn sayer(self: *const Lora) []const u8 {
        const from = if (self.suggests) |s| (if (s == .object) s.object.get("from") else null) else null;
        const whose = if (from) |f| (if (f == .string) f.string else "") else "";
        return if (std.mem.eql(u8, whose, "name")) "its name says " else if (std.mem.eql(u8, whose, "note")) "its note says " else "its file says ";
    }
};

/// What can be used now. It owns all its texts.
pub const Shelf = struct {
    state: State = .unknown,
    models: ?std.json.Parsed([]const Painter) = null,
    loras: ?std.json.Parsed([]Lora) = null,

    /// Whether a picture can be asked for.
    pub const State = enum { unknown, ready, no_model, away };

    /// Releases all of it.
    pub fn deinit(self: *Shelf) void {
        if (self.models) |p| p.deinit();
        if (self.loras) |p| p.deinit();
        self.* = .{};
    }

    /// Reads what tau-imagine can draw with, and the LoRAs of tau when there are.
    pub fn read(gpa: Allocator, capabilities: []const u8, loras: []const u8) Shelf {
        const Said = struct { image: struct { enabled: bool = false, models: []const Painter = &.{} } = .{} };
        const said = std.json.parseFromSlice(Said, gpa, capabilities, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return .{ .state = .away };
        const image = said.value.image;
        var out: Shelf = .{
            .state = if (image.enabled) .ready else .no_model,
            .models = .{ .arena = said.arena, .value = image.models[0..@min(image.models.len, max_models)] },
        };
        const Kept = struct { loras: []Lora = &.{} };
        if (std.json.parseFromSlice(Kept, gpa, loras, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |p| {
            out.loras = .{ .arena = p.arena, .value = p.value.loras };
        } else |err| log.debug("no LoRA: {t}", .{err});
        return out;
    }
};

/// The name of a model or of a LoRA, kept in place.
const Id = struct {
    buf: [120]u8 = undefined,
    len: u8 = 0,

    fn of(text: []const u8) Id {
        var out: Id = .{};
        // One that was cut would be the name of nothing.
        if (text.len > out.buf.len) return out;
        @memcpy(out.buf[0..text.len], text);
        out.len = @intCast(text.len);
        return out;
    }

    fn slice(self: *const Id) []const u8 {
        return self.buf[0..self.len];
    }
};

/// The LoRAs on one model.
const Set = struct {
    /// Nothing is the model that fits.
    model: Id = .{},
    items: [max_taken]struct { id: Id, strength: f64 } = undefined,
    len: usize = 0,
};

/// A row of the list of models and LoRAs.
pub const Row = union(enum) { model: ?usize, title, lora: usize, hint: usize, more };

/// What was chosen, among what there is.
pub const Kit = struct {
    shelf: Shelf = .{},
    asked_ms: ?i64 = null,
    /// The model; nothing is the one that fits.
    model: Id = .{},
    sets: [max_models + 1]Set = undefined,
    sets_len: usize = 0,
    /// `null`: what suits the model and its LoRAs.
    steps: ?f64 = null,
    guidance: ?f64 = null,
    /// Those that Imagine does not offer are shown too.
    more: bool = false,

    /// Releases what tau said.
    pub fn deinit(self: *Kit) void {
        self.shelf.deinit();
    }

    /// Takes what tau said. A model that left is not kept.
    pub fn apply(self: *Kit, got: Shelf) void {
        self.shelf.deinit();
        self.shelf = got;
        if (got.state == .ready and self.model.len > 0 and self.painterAt(self.model.slice()) == null) self.model = .{};
    }

    /// The models that draw.
    pub fn painters(self: *const Kit) []const Painter {
        return if (self.shelf.models) |p| p.value else &.{};
    }

    fn loras(self: *const Kit) []Lora {
        return if (self.shelf.loras) |p| p.value else &.{};
    }

    fn painterAt(self: *const Kit, id: []const u8) ?usize {
        for (self.painters(), 0..) |p, i| if (std.mem.eql(u8, p.id, id)) return i;
        return null;
    }

    fn set(self: *const Kit) ?*const Set {
        for (self.sets[0..self.sets_len]) |*s| if (std.mem.eql(u8, s.model.slice(), self.model.slice())) return s;
        return null;
    }

    fn setMut(self: *Kit) ?*Set {
        for (self.sets[0..self.sets_len]) |*s| if (std.mem.eql(u8, s.model.slice(), self.model.slice())) return s;
        if (self.sets_len == self.sets.len) return null;
        self.sets[self.sets_len] = .{ .model = self.model };
        self.sets_len += 1;
        return &self.sets[self.sets_len - 1];
    }

    /// It fits the model that was chosen, or one of them.
    fn goes(self: *const Kit, l: *const Lora) bool {
        if (l.missing or l.id.len > 120) return false;
        if (self.model.len > 0) return l.isFor(self.model.slice());
        for (self.painters()) |p| if (l.isFor(p.id)) return true;
        return false;
    }

    /// How strong it is on this model; `null` when it was not taken.
    fn strengthOf(self: *const Kit, l: *const Lora) ?f64 {
        if (!l.offered or !self.goes(l)) return null;
        const s = self.set() orelse return null;
        for (s.items[0..s.len]) |*x| if (std.mem.eql(u8, x.id.slice(), l.id)) return x.strength;
        return null;
    }

    fn countTaken(self: *const Kit) usize {
        var n: usize = 0;
        for (self.loras()) |*l| n += @intFromBool(self.strengthOf(l) != null);
        return n;
    }

    /// What the LoRAs ask for together.
    fn needs(self: *const Kit, k: Kind) ?Span {
        var out: ?Span = null;
        for (self.loras()) |*l| if (self.strengthOf(l) != null) {
            out = Span.meet(out, l.span(k)) catch return null;
        };
        return out;
    }

    /// It can draw with all that was taken.
    pub fn isAble(self: *const Kit, p: Painter) bool {
        if (self.model.len > 0 and !std.mem.eql(u8, p.id, self.model.slice())) return false;
        for (self.loras()) |*l| if (self.strengthOf(l) != null and !l.isFor(p.id)) return false;
        return true;
    }

    /// All that can still be chosen, by one model or another.
    pub fn reach(self: *const Kit, k: Kind) ?Span {
        const asked = self.needs(k);
        var out: ?Span = null;
        for (self.painters()) |p| {
            if (!self.isAble(p)) continue;
            const s = (Span.meet(p.span(k), asked) catch continue) orelse continue;
            out = if (out) |o| .{ .min = @min(o.min, s.min), .max = @max(o.max, s.max), .usual = o.usual } else s;
        }
        return out;
    }

    /// One's own number, as long as it can be used.
    fn own(self: *const Kit, k: Kind) ?f64 {
        const n = switch (k) {
            .steps => self.steps,
            .guidance => self.guidance,
        } orelse return null;
        const r = self.reach(k) orelse return null;
        return if (r.has(n)) n else null;
    }

    /// Why it cannot join those that were taken; nothing when it can.
    fn against(self: *const Kit, l: *const Lora, w: *std.Io.Writer) std.Io.Writer.Error!bool {
        for (self.loras()) |*o| {
            if (o == l or self.strengthOf(o) == null) continue;
            const shares = for (l.models) |m| {
                if (o.isFor(m)) break true;
            } else false;
            if (!shares) {
                try w.print("Not for the same model as {s}", .{o.name()});
                return true;
            }
            const apart = for ([_]Kind{ .steps, .guidance }) |k| {
                _ = Span.meet(l.span(k), o.span(k)) catch break true;
            } else false;
            if (!apart) continue;
            try w.print("Does not go with {s}, which asks for ", .{o.name()});
            try writeAsks(w, o.steps, o.guidance);
            return true;
        }
        return false;
    }

    /// `fine-one and Woodcut`, for the sentence.
    pub fn words(self: *const Kit, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        self.writeWords(&w) catch return "a model";
        return w.buffered();
    }

    fn writeWords(self: *const Kit, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(if (self.model.len > 0) self.model.slice() else "the model that fits");
        const n = self.countTaken();
        if (n > 1) return w.print(" and {d} LoRAs", .{n});
        for (self.loras()) |*l| if (self.strengthOf(l) != null) return w.print(" and {s}", .{tui.unicode.truncateToWidth(l.name(), 28).slice});
    }

    /// `in 4 to 8 steps`, for the sentence.
    pub fn pace(self: *const Kit, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        self.writePace(&w) catch return "in some steps";
        return w.buffered();
    }

    fn writePace(self: *const Kit, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const mine: ?Span = if (self.own(.steps)) |n| .{ .min = n, .max = n } else self.needs(.steps);
        try w.writeAll("in ");
        if (mine) |s| try writeAsks(w, s, null) else try w.writeAll("the usual steps");
        const need = self.needs(.guidance) orelse one;
        const g = self.own(.guidance) orelse need.usual orelse need.min;
        if (g != 1) try w.print(", guidance {d}", .{g});
    }

    /// One's own, or the one that is usual there.
    fn guidanceNow(self: *const Kit) f64 {
        if (self.own(.guidance)) |g| return g;
        const n = self.needs(.guidance) orelse self.reach(.guidance) orelse return 1;
        return n.usual orelse n.min;
    }

    /// The rows of the list, one after the other. `searched`: something is looked for by its name.
    fn rows(self: *const Kit, searched: bool, buf: *[max_rows]Row) []const Row {
        var n: usize = 0;
        const add = struct {
            fn add(b: *[max_rows]Row, len: *usize, r: Row) void {
                // The last row is kept for the one that shows more.
                if (len.* + 1 >= b.len and r != .more) return;
                b[len.*] = r;
                len.* += 1;
            }
        }.add;
        add(buf, &n, .{ .model = null });
        for (0..self.painters().len) |i| add(buf, &n, .{ .model = i });
        const all = self.loras();
        if (all.len == 0) return buf[0..n];
        add(buf, &n, .title);
        for ([_]bool{ true, false }) |offered| {
            if (!offered and !self.more and !searched) break;
            for (all, 0..) |*l, i| if (l.offered == offered and self.goes(l)) {
                add(buf, &n, .{ .lora = i });
                if (l.hasHint() and self.strengthOf(l) != null) add(buf, &n, .{ .hint = i });
            };
        }
        if (self.spare() > 0 and !searched) add(buf, &n, .more);
        return buf[0..n];
    }

    /// How many would fit, that Imagine does not offer.
    fn spare(self: *const Kit) usize {
        var n: usize = 0;
        for (self.loras()) |*l| n += @intFromBool(!l.offered and self.goes(l));
        return n;
    }

    /// The list under the model of the sentence.
    pub fn choices(self: *const Kit, searched: bool, text: []u8, o: []dropdown.Option) dropdown.Choices {
        var buf: [max_rows]Row = undefined;
        const all = self.rows(searched, &buf);
        var w: std.Io.Writer = .fixed(text);
        for (all, 0..) |r, i| o[i] = self.option(r, &w) catch .{ .name = "" };
        return .{ .options = o[0..all.len] };
    }

    fn option(self: *const Kit, r: Row, w: *std.Io.Writer) std.Io.Writer.Error!dropdown.Option {
        const from = w.end;
        switch (r) {
            .model => |m| {
                const p = self.painters()[m orelse return .{ .name = "the model that fits", .hint = "tau chooses for each picture", .on = self.model.len == 0, .stays = true }];
                const s = p.span(.steps);
                if (s.usual) |u| try w.print("{d} steps", .{u});
                if (p.sizes.max_pixels_now > 0) try w.print("{s}up to {d} MP", .{ if (s.usual != null) ", " else "", @max(1, p.sizes.max_pixels_now >> 20) });
                return .{ .name = p.id, .hint = w.buffered()[from..], .on = std.mem.eql(u8, p.id, self.model.slice()), .stays = true };
            },
            .title => {
                const n = self.countTaken();
                const model = if (self.model.len > 0) self.model.slice() else "the model that fits";
                const some = for (self.loras()) |*l| {
                    if (self.goes(l)) break true;
                } else false;
                if (n > 0) try w.print("{d} on {s}", .{ n, model }) else if (some) try w.writeAll("none taken") else try w.print("{s} takes none", .{model});
                return .{ .name = "LoRAs", .hint = w.buffered()[from..], .title = true };
            },
            .lora => |i| {
                const l = &self.loras()[i];
                const strength = self.strengthOf(l);
                if (strength) |s| {
                    try w.print("strength {d:.2}", .{s});
                    if (l.steps != null or l.guidance != null) {
                        try w.writeAll("   ");
                        try writeAsks(w, l.steps, l.guidance);
                    }
                    const hint = w.buffered()[from..];
                    const at = w.end;
                    try w.print("left and right: how strong, {d} to {d}", .{ l.strength.min, l.strength.max });
                    return .{ .name = l.name(), .hint = hint, .note = w.buffered()[at..], .on = true, .many = true, .turns = true };
                }
                const no = try self.against(l, w);
                if (!no and (l.steps != null or l.guidance != null)) {
                    try w.writeAll("needs ");
                    try writeAsks(w, l.steps, l.guidance);
                }
                const hint = w.buffered()[from..];
                return .{ .name = l.name(), .hint = hint, .note = if (no) hint else l.about orelse "", .many = true, .no = no };
            },
            .hint => |i| {
                const l = &self.loras()[i];
                try w.writeAll(l.sayer());
                try writeAsks(w, l.said(.steps), l.said(.guidance));
                return .{ .name = w.buffered()[from..], .hint = "use that", .note = "enter keeps it for this LoRA, in tau", .stays = true };
            },
            .more => {
                if (self.more) return .{ .name = "only those Imagine offers", .stays = true };
                try w.print("{d} more fit{s}", .{ self.spare(), if (self.model.len > 0) " this model" else "" });
                return .{ .name = w.buffered()[from..], .stays = true };
            },
        }
    }

    /// The list under the steps of the sentence.
    pub fn paceChoices(self: *const Kit, text: []u8, o: []dropdown.Option) dropdown.Choices {
        var w: std.Io.Writer = .fixed(text);
        return self.writePaces(&w, o) catch .{ .options = &.{} };
    }

    fn writePaces(self: *const Kit, w: *std.Io.Writer, o: []dropdown.Option) std.Io.Writer.Error!dropdown.Choices {
        var n: usize = 1;
        const asked = [_]?Span{ self.needs(.steps), self.needs(.guidance) };
        if (asked[0] != null or asked[1] != null) {
            try writeAsks(w, asked[0], asked[1]);
            try w.writeAll(if (self.countTaken() > 1) ", for the LoRAs you took" else ", for the LoRA you took");
        } else try w.writeAll("each model has its usual number");
        const now = self.own(.steps);
        const near = self.own(.guidance);
        o[0] = .{ .name = "what suits it", .hint = w.buffered(), .on = now == null and near == null };
        const s = self.reach(.steps) orelse return .{ .options = o[0..1] };
        var some: [3]f64 = undefined;
        for (few(s, &some)) |v| {
            const at = w.end;
            try w.print("{d} step{s}", .{ v, if (v == 1) "" else "s" });
            o[n] = .{ .name = w.buffered()[at..], .hint = if (v == s.min) "the fastest" else if (v == s.max) "the slowest, the finest" else "as usual", .on = now == v };
            n += 1;
        }
        if (self.reach(.guidance)) |g| if (g.max > g.min) {
            const at = w.end;
            try w.print("guidance {d}", .{self.guidanceNow()});
            const end = w.end;
            try w.print("left and right, {d} to {d}. Above 1 it takes twice as long", .{ g.min, g.max });
            o[n] = .{ .name = w.buffered()[at..end], .hint = "higher follows your words more closely", .note = w.buffered()[end..], .on = near != null, .many = true, .turns = true };
            n += 1;
        };
        return .{ .options = o[0..n], .number = if (s.max > s.min) .{ .min = @intFromFloat(s.min), .max = @intFromFloat(s.max) } else null };
    }

    /// Does what was chosen in the list of the steps.
    pub fn takePace(self: *Kit, out: dropdown.Outcome) void {
        const s = self.reach(.steps) orelse return;
        var some: [3]f64 = undefined;
        const fast = few(s, &some);
        switch (out) {
            .number => |n| self.steps = @floatFromInt(n),
            .take => |i| if (i == 0) {
                self.steps = null;
                self.guidance = null;
            } else if (i <= fast.len) {
                self.steps = fast[i - 1];
            } else {
                self.guidance = null;
            },
            .turn => |t| if (self.reach(.guidance)) |g| {
                self.guidance = std.math.clamp(self.guidanceNow() + if (t.more) @as(f64, 0.5) else -0.5, g.min, g.max);
            },
            else => {},
        }
    }

    /// Does what was chosen in the list of models and LoRAs.
    pub fn take(self: *Kit, m: *Model, out: dropdown.Outcome, ctx: *Ctx) Allocator.Error!void {
        var buf: [max_rows]Row = undefined;
        const all = self.rows(m.menu.typed.len > 0, &buf);
        switch (out) {
            .turn => |t| if (t.i < all.len and all[t.i] == .lora) {
                const l = &self.loras()[all[t.i].lora];
                if (self.strengthOf(l) == null) return;
                const s = self.setMut() orelse return;
                for (s.items[0..s.len]) |*x| if (std.mem.eql(u8, x.id.slice(), l.id)) {
                    const to = x.strength + if (t.more) @as(f64, 0.05) else -0.05;
                    x.strength = std.math.clamp(@round(to * 20) / 20, l.strength.min, l.strength.max);
                };
            },
            .take => |i| if (i < all.len) switch (all[i]) {
                .title => {},
                .model => |p| self.model = if (p) |n| .of(self.painters()[n].id) else .{},
                .more => self.more = !self.more,
                .lora => |n| {
                    try self.toggle(m, &self.loras()[n], ctx);
                    // It may have gone up, among those that are offered.
                    if (m.menu.typed.len > 0) return;
                    for (self.rows(false, &buf), 0..) |r, at| if (r == .lora and r.lora == n) {
                        m.menu.selected = at;
                    };
                },
                .hint => |n| {
                    const l = &self.loras()[n];
                    l.steps = l.said(.steps);
                    l.guidance = l.said(.guidance);
                    // Together with the others it may ask for what cannot be: it is put back.
                    var none: std.Io.Writer.Discarding = .init(&.{});
                    if (self.against(l, &none.writer) catch true) {
                        self.leave(l);
                        m.setToast(.info, "With that it does not go with the others");
                    }
                    try tell(m, l, .{ .steps = l.steps, .guidance = l.guidance }, ctx);
                },
            },
            else => {},
        }
    }

    fn leave(self: *Kit, l: *const Lora) void {
        const s = self.setMut() orelse return;
        for (s.items[0..s.len], 0..) |*x, i| if (std.mem.eql(u8, x.id.slice(), l.id)) {
            s.items[i] = s.items[s.len - 1];
            s.len -= 1;
            return;
        };
    }

    fn toggle(self: *Kit, m: *Model, l: *Lora, ctx: *Ctx) Allocator.Error!void {
        if (self.strengthOf(l) != null) return self.leave(l);
        // One that was taken, then not offered any more, may still be there.
        self.leave(l);
        const s = self.setMut() orelse return;
        if (s.len == s.items.len) return m.setToast(.info, "A model takes 8 LoRAs at most here");
        s.items[s.len] = .{ .id = .of(l.id), .strength = l.strength.default };
        s.len += 1;
        if (l.offered) return;
        // One just asked for it: Imagine offers it from now on.
        l.offered = true;
        try tell(m, l, .{ .offered = true }, ctx);
    }

    /// What is told of it to tau-imagine, after the format `shape` and the size, `mp` megapixels.
    pub fn orders(self: *const Kit, gpa: Allocator, out: *std.ArrayList(u8), shape: u8, mp: u8) Allocator.Error!void {
        // Any model will do, unless only some of them can: then it is the first of these.
        var able: ?[]const u8 = null;
        var n: usize = 0;
        for (self.painters()) |p| {
            const can = self.isAble(p) and (mp == 1 or chat_size.can(p, shape, mp)) and for ([_]Kind{ .steps, .guidance }) |k| {
                if (self.own(k)) |v| if (!p.span(k).has(v)) break false;
            } else true;
            if (!can) continue;
            n += 1;
            able = able orelse p.id;
        }
        const model = if (self.model.len > 0) self.model.slice() else if (n > 0 and n < self.painters().len) able.? else "auto";
        try out.appendSlice(gpa, ",\"model\":");
        try protocol.appendJsonString(gpa, out, model);
        try out.appendSlice(gpa, ",\"loras\":[");
        var first = true;
        for (self.loras()) |*l| if (self.strengthOf(l)) |s| {
            try out.appendSlice(gpa, if (first) "{\"id\":" else ",{\"id\":");
            first = false;
            try protocol.appendJsonString(gpa, out, l.id);
            try out.print(gpa, ",\"strength\":{d}}}", .{s});
        };
        try out.print(gpa, "],\"steps\":{?d},\"guidance\":{?d}", .{ self.own(.steps), self.own(.guidance) });
    }
};

const one: Span = .{ .min = 1, .max = 1 };

fn numberOf(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => null,
    };
}

/// The fewest steps, the usual ones and the most, each once.
fn few(s: Span, buf: *[3]f64) []const f64 {
    // What suits it is then the only one.
    if (s.min == s.max) return buf[0..0];
    var n: usize = 0;
    for ([_]?f64{ s.min, s.usual, s.max }) |v| {
        const x = v orelse continue;
        if (n > 0 and buf[n - 1] >= x) continue;
        buf[n] = x;
        n += 1;
    }
    return buf[0..n];
}

/// Asks what can draw, when the start screen shows it and the last answer is old.
pub fn refresh(m: *Model, ctx: *Ctx) void {
    const kit = &m.imagine.kit;
    if (!m.enable_network or !m.imagine.on) return;
    const wait: i64 = if (kit.shelf.state == .ready) fresh_ms else 3000;
    if (kit.asked_ms) |at| if (m.now_ms - at < wait) return;
    kit.asked_ms = m.now_ms;
    ctx.spawn(shelfWorker, .{ m.gpa, ctx.io, m.state.doors.imagine, m.state.endpoint, ctx.queue }) catch |err| log.debug("tau-imagine not asked: {t}", .{err});
}

fn shelfWorker(gpa: Allocator, io: std.Io, door: protocol.Endpoint, endpoint: protocol.Endpoint, queue: *Queue) void {
    const said = ask(gpa, io, door, "/capabilities");
    defer if (said) |s| gpa.free(s);
    const loras = if (said != null) ask(gpa, io, endpoint, "/image-loras?all=1") else null;
    defer if (loras) |s| gpa.free(s);
    var got: Shelf = .read(gpa, said orelse "", loras orelse "");
    queue.putOneUncancelable(io, .{ .custom = .{ .painters = got } }) catch got.deinit();
}

fn ask(gpa: Allocator, io: std.Io, at: protocol.Endpoint, path: []const u8) ?[]u8 {
    var resp = http.requestJson(gpa, io, at, "GET", path, null) catch |err| {
        log.debug("{s} does not answer: {t}", .{ path, err });
        return null;
    };
    defer resp.deinit(gpa);
    return if (resp.status == 200) gpa.dupe(u8, resp.body) catch null else null;
}

/// Something said of a LoRA, for tau to keep.
const Told = struct { steps: ?Span = null, guidance: ?Span = null, offered: ?bool = null };

fn tell(m: *Model, l: *const Lora, told: Told, ctx: *Ctx) Allocator.Error!void {
    if (!m.enable_network) return;
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(m.gpa);
    try path.appendSlice(m.gpa, "/image-loras/");
    for (l.id) |c| if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null) try path.append(m.gpa, c) else try path.print(m.gpa, "%{X:0>2}", .{c});
    const body = try std.json.Stringify.valueAlloc(m.gpa, told, .{ .emit_null_optional_fields = false });
    errdefer m.gpa.free(body);
    const own = try path.toOwnedSlice(m.gpa);
    ctx.spawn(tellWorker, .{ m.gpa, ctx.io, m.state.endpoint, own, body, ctx.queue }) catch {
        m.gpa.free(own);
        m.gpa.free(body);
        m.setToast(.err, "Too much at once, try again");
    };
}

fn tellWorker(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, path: []u8, body: []u8, queue: *Queue) void {
    defer gpa.free(path);
    defer gpa.free(body);
    const why = blk: {
        var resp = http.requestJson(gpa, io, endpoint, "PUT", path, body) catch break :blk gpa.dupe(u8, "The daemon does not answer");
        defer resp.deinit(gpa);
        if (resp.status == 200) return;
        break :blk gpa.dupe(u8, refusal(gpa, resp.body, "tau did not keep it"));
    } catch return;
    queue.putOneUncancelable(io, .{ .custom = .{ .kit_refused = why } }) catch gpa.free(why);
}

/// The reason in an answer that refuses, or `other`.
pub fn refusal(gpa: Allocator, body: []const u8, other: []const u8) []const u8 {
    const p = std.json.parseFromSlice(struct { @"error": []const u8 }, gpa, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch return other;
    defer p.deinit();
    // It is in `body`, unless it had to be unescaped.
    const at = std.mem.find(u8, body, p.value.@"error") orelse return other;
    return body[at..][0..p.value.@"error".len];
}

/// Two models and four LoRAs, as tau and tau-imagine tell them.
const test_capabilities =
    \\{"image":{"enabled":true,"models":[
    \\{"id":"fast-one","default_steps":8,"sizes":{"max_pixels_now":4300800},"steps":{"min":1,"max":50,"default":8}},
    \\{"id":"fine-one","default_steps":30,"sizes":{"max_pixels_now":2097152},"steps":{"min":10,"max":60,"default":30},"guidance":{"min":1,"max":10,"default":4}}]}}
;
const test_loras =
    \\{"loras":[
    \\{"id":"a/turbo","title":"Turbo","models":["fast-one"],"strength":{"default":0.8,"min":0,"max":1.5},"about":"few steps","offered":true,"steps":{"min":4,"max":8,"usual":4},"guidance":{"min":1,"max":1}},
    \\{"id":"a/slow","title":"Slow","models":["fast-one"],"offered":true,"steps":{"min":20,"max":40}},
    \\{"id":"b/wood","title":"Woodcut","models":["fine-one"],"offered":true},
    \\{"id":"b/ink","title":"Ink","models":["fast-one","fine-one"],"offered":false,"suggests":{"steps":8,"guidance":1,"from":"name"}},
    \\{"id":"c/gone","title":"Gone","models":["fast-one"],"offered":true,"missing":true}]}
;

test "a model and its LoRAs are chosen in one list, and tell what does not go together" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const mock = @import("chat_tui_test.zig");
    var state = try mock.makeMockState(gpa, io, "s-mock-kit");
    defer state.deinit();
    var model = Model.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(Model).init(gpa, io, &model, 100, 36, false);
    defer harness.deinit();
    harness.start();
    const ui = &model.imagine;
    const kit = &ui.kit;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    _ = try harness.feedBytes("\x18i");
    _ = try harness.send(.{ .custom = .{ .painters = .read(gpa, test_capabilities, test_loras) } });
    try mock.expectOnPage(gpa, &harness, &.{ "the model that fits", "in the usual steps", "keeps the picture" });
    try kit.orders(gpa, &out, 0, 1);
    try std.testing.expectEqualStrings(",\"model\":\"auto\",\"loras\":[],\"steps\":null,\"guidance\":null", out.items);

    // The list stays while one takes LoRAs; what does not go with them says why, and is not taken.
    _ = try harness.feedBytes("\t\t\t\t\r");
    try mock.expectOnPage(gpa, &harness, &.{ "fast-one", "8 steps, up to 4 MP", "LoRAs", "none taken", "needs 4 to 8 steps, guidance 1", "1 more fit" });
    try mock.expectNotOnPage(gpa, &harness, "Gone");
    _ = try harness.feedBytes("\x1b[B\x1b[B\x1b[B\r");
    try mock.expectOnPage(gpa, &harness, &.{ "strength 0.80", "1 on the model that fits", "Does not go with Turbo, which asks for 4 to 8 steps, guidance 1", "Not for the same model as Turbo", "in 4 to 8 steps" });
    _ = try harness.feedBytes("\x1b[B\r");
    try std.testing.expectEqual(1, kit.countTaken());
    _ = try harness.feedBytes("\x1b[A\x1b[C\x1b[C");
    try mock.expectOnPage(gpa, &harness, &.{ "strength 0.90", "and Turbo" });

    // Only one model can: it is named, the choice stays open.
    kit.steps = 6;
    out.clearRetainingCapacity();
    try kit.orders(gpa, &out, 0, 1);
    try std.testing.expectEqualStrings(",\"model\":\"fast-one\",\"loras\":[{\"id\":\"a/turbo\",\"strength\":0.9}],\"steps\":6,\"guidance\":null", out.items);
    try mock.expectOnPage(gpa, &harness, &.{"the model that fits"});

    // Each model keeps its own, and a number out of reach is not sent.
    _ = try harness.feedBytes("\x1b[A\r");
    try std.testing.expectEqualStrings("fine-one", kit.model.slice());
    try mock.expectOnPage(gpa, &harness, &.{ "none taken", "Woodcut" });
    try std.testing.expectEqual(null, kit.own(.steps));
    _ = try harness.feedBytes("\x1b[A\x1b[A\r");
    try std.testing.expectEqual(1, kit.countTaken());

    // One that Imagine does not offer yet: what its name says is only used when one takes it.
    _ = try harness.feedBytes("\x1b[F\r\r");
    const ink = &kit.loras()[3];
    try mock.expectOnPage(gpa, &harness, &.{ "its name says 8 steps, guidance 1", "use that", "and 2 LoRAs" });
    try std.testing.expect(ink.offered and ink.steps == null);
    _ = try harness.feedBytes("\x1b[B\r");
    try std.testing.expectEqual(8, ink.steps.?.max);
    try mock.expectOnPage(gpa, &harness, &.{ "strength 1.00   8 steps, guidance 1", "in 8 steps" });
}

test "the steps are those that suit, or one's own within what the model takes" {
    var kit: Kit = .{ .shelf = .read(std.testing.allocator, test_capabilities, "") };
    defer kit.deinit();
    var text: [512]u8 = undefined;
    var o: [8]dropdown.Option = undefined;
    try std.testing.expectEqualStrings("in the usual steps", kit.pace(&text));
    kit.model = .of("fine-one");
    const all = kit.paceChoices(&text, &o);
    try std.testing.expectEqualDeep(dropdown.Number{ .min = 10, .max = 60 }, all.number.?);
    try std.testing.expectEqual(5, all.options.len);
    kit.takePace(.{ .number = 24 });
    kit.takePace(.{ .turn = .{ .i = 4, .more = true } });
    kit.takePace(.{ .turn = .{ .i = 4, .more = true } });
    try std.testing.expectEqualStrings("in 24 steps, guidance 5", kit.pace(&text));
    kit.takePace(.{ .take = 0 });
    try std.testing.expectEqualStrings("in the usual steps", kit.pace(&text));
    // Without tau-imagine there is nothing to choose, and what was chosen is not lost.
    kit.apply(.read(std.testing.allocator, "not json", ""));
    try std.testing.expectEqual(.away, kit.shelf.state);
    try std.testing.expectEqual(null, kit.reach(.steps));
    try std.testing.expectEqualStrings("fine-one", kit.model.slice());
}
