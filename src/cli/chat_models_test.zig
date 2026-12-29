//! The space of the models, used as one does: at several sizes, with the keys and the mouse, and
//! when nobody answers.

const std = @import("std");
const tui = @import("tui");
const chat_card = @import("chat_card.zig");
const chat_models = @import("chat_models.zig");
const chat_models_space = @import("chat_models_space.zig");
const chat_spaces = @import("chat_spaces.zig");
const chat_tui = @import("chat_tui.zig");
const mock = @import("chat_tui_test.zig");

const Model = chat_tui.ChatTuiModel;
const Harness = tui.app.TestHarness(Model);
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const up = "\x1b[A";
const down = "\x1b[B";
const right = "\x1b[C";
const left = "\x1b[D";
const enter = "\r";
const open_it = "\x18l";

const list =
    \\{"active_model":"qwen4-35b-a3b","models":[
    \\{"id":"nemochonk-nano-95b-a7b-g8i8","max_model_len":1048576,"vision":true,"description":"Mistral Large 5 Nano 95B-A7B g8i8 (2.06 bpw, 138-190 tok/s)"},
    \\{"id":"nemochonk-nano-95b-a7b","description":"Mistral Large 5 Nano 95B-A7B native"},
    \\{"id":"qwen4-35b-a3b","description":"Qwen4-35B-A3B"},
    \\{"id":"qwen4-35b-a3b-heretic","description":"Qwen4-35B-A3B"},
    \\{"id":"muse-glimmer-1.5-30b","description":"Muse-Glimmer-1.5-30B (QAT INT4)"}]}
;

/// Everything a test needs, with the space closed.
const Stage = struct {
    state: @import("chat.zig").ChatState,
    model: Model,
    harness: Harness,

    fn init(self: *Stage, cols: u16, rows: u16) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        self.state = try mock.makeMockState(gpa, io, "s-mock-models");
        errdefer self.state.deinit();
        self.model = .init(gpa, &self.state);
        errdefer self.model.deinit(io);
        self.model.enable_network = false;
        self.harness = try .init(gpa, io, &self.model, cols, rows, false);
        self.harness.start();
    }

    fn deinit(self: *Stage) void {
        self.harness.deinit();
        self.model.deinit(std.testing.io);
        self.state.deinit();
    }

    fn look(self: *Stage, moe: u32, tts: u32, dit: u32) !void {
        const gpa = std.testing.allocator;
        const own = try gpa.create(chat_card.Look);
        errdefer gpa.destroy(own);
        own.* = try chat_card.sample(gpa, moe, tts, dit);
        if (self.model.model_ui.activeModelSlice()) |id| own.active = try activeAs(id);
        _ = try self.harness.send(.{ .custom = .{ .card = .{ .look = own } } });
    }

    fn activeAs(id: []const u8) !@TypeOf(@as(chat_card.Look, .{}).active) {
        var out: @TypeOf(@as(chat_card.Look, .{}).active) = .{};
        if (std.mem.eql(u8, id, "none")) return out;
        @memcpy(out.buf[0..id.len], id);
        out.len = @intCast(id.len);
        return out;
    }

    /// Opens the space over what is on the page, with the models and a look.
    fn open(self: *Stage) !void {
        try self.keys(&.{open_it});
        _ = try self.harness.send(.{ .custom = .{ .models_snapshot = chat_models.parseModelsSnapshot(std.testing.allocator, list).? } });
        try self.look(12_000, 0, 0);
    }

    fn keys(self: *Stage, all: []const []const u8) !void {
        for (all) |k| _ = try self.harness.feedBytes(k);
        _ = try self.harness.render();
    }

    fn sees(self: *Stage, words: []const []const u8) !void {
        try mock.expectOnPage(std.testing.allocator, &self.harness, words);
    }

    fn misses(self: *Stage, words: []const u8) !void {
        try mock.expectNotOnPage(std.testing.allocator, &self.harness, words);
    }

    /// Column and row of the first `words` on the page.
    fn find(self: *Stage, words: []const u8) !struct { u16, u16 } {
        const gpa = std.testing.allocator;
        _ = try self.harness.render();
        for (0..self.harness.screen.surface().height()) |y| {
            const row = try self.harness.screen.frontRowTextAlloc(gpa, @intCast(y));
            defer gpa.free(row);
            if (std.mem.find(u8, row, words)) |at| return .{ @intCast(tui.unicode.displayWidth(row[0..at])), @intCast(y) };
        }
        return error.NotOnPage;
    }

    fn press(self: *Stage, col: u16, row: u16) !void {
        _ = try self.harness.send(.{ .mouse = .{ .kind = .press, .button = .left, .col = col, .row = row } });
        _ = try self.harness.render();
    }

    fn chosen(self: *Stage) []const u8 {
        return switch (chat_models_space.rowAt(&self.model, self.model.models.row).?) {
            .family => |f| f.name,
            .slot => |s| s.name(),
        };
    }
};

test "the card and the list hold in every window, and what has no room leaves in its order" {
    const Want = struct { cols: u16, rows: u16, memory: bool, film: bool, moved: bool };
    for ([_]Want{
        .{ .cols = 170, .rows = 42, .memory = true, .film = true, .moved = true },
        .{ .cols = 170, .rows = 26, .memory = false, .film = true, .moved = true },
        .{ .cols = 170, .rows = 18, .memory = false, .film = false, .moved = true },
        .{ .cols = 90, .rows = 44, .memory = true, .film = true, .moved = false },
        .{ .cols = 90, .rows = 36, .memory = false, .film = true, .moved = false },
        .{ .cols = 80, .rows = 24, .memory = false, .film = false, .moved = false },
        .{ .cols = 60, .rows = 14, .memory = false, .film = false, .moved = false },
    }) |want| for ([_]bool{ false, true }) |thread| {
        errdefer std.log.err("{d}x{d}, over a thread: {}", .{ want.cols, want.rows, thread });
        var s: Stage = undefined;
        try s.init(want.cols, want.rows);
        defer s.deinit();
        if (thread) try s.model.pushSystem("said before");
        try s.open();
        try s.sees(&.{ "of 24 GB on the card", "22.0 GB ▲", "Chat model", "Qwen4 35B-A3B" });
        try s.misses("said before");
        const parts = [_]struct { []const u8, bool }{ .{ "GB in memory", want.memory }, .{ "The last minute", want.film }, .{ "What just moved", want.moved } };
        for (parts) |p| if (p[1]) try s.sees(&.{p[0]}) else try s.misses(p[0]);
        // The list goes to its end, and the chosen row is always on the screen.
        for (0..chat_models_space.count(&s.model)) |_| {
            _ = try s.find(s.chosen());
            try s.keys(&.{down});
        }
        try s.keys(&.{ up, "\x1b" });
        try expect(!s.model.models.open);
        if (thread) try s.sees(&.{"said before"});
    };
    // Nothing breaks in the smallest ones.
    for ([_][2]u16{ .{ 24, 6 }, .{ 30, 8 }, .{ 40, 10 }, .{ 116, 9 }, .{ 150, 7 } }) |size| {
        var s: Stage = undefined;
        try s.init(size[0], size[1]);
        defer s.deinit();
        try s.open();
        for (0..14) |_| try s.keys(&.{ down, "p", "\x1b" });
    }
}

test "left and right pick a version, enter loads it, and the one in use is not loaded again" {
    var s: Stage = undefined;
    try s.init(130, 40);
    defer s.deinit();
    try s.open();
    const m = &s.model;
    // It opens on the one that answers.
    try expectEqualStrings("Qwen4", s.chosen());
    try s.sees(&.{ "■ original   heretic", "enter loads it", "← → version" });
    try s.keys(&.{enter});
    try s.sees(&.{"This one answers already"});
    try s.keys(&.{ right, enter });
    try expectEqualStrings("qwen4-35b-a3b-heretic", chat_models_space.active(m));
    try s.sees(&.{ "original   ■ heretic", "Bringing in Qwen4" });
    // It turns around, and another family starts on its first one.
    try s.keys(&.{right});
    try expectEqual(0, m.models.version.?);
    try s.keys(&.{ left, up });
    try s.sees(&.{"138 to 190 tokens a second, sees pictures, remembers 1.0M tokens"});
    try s.keys(&.{enter});
    try expectEqualStrings("nemochonk-nano-95b-a7b-g8i8", chat_models_space.active(m));
    // f stays until it is pressed again, and u frees the card.
    try s.keys(&.{"f"});
    try expect(m.models.force);
    try s.sees(&.{ "even if busy", "f only if idle" });
    try s.keys(&.{"u"});
    try expectEqualStrings("", chat_models_space.active(m));
    try s.misses("u frees it");
    try expect(m.models.open);
    // One on its way says so, and nothing else is loaded meanwhile.
    m.model_ui.setLoading("qwen4-35b-a3b-heretic", m.now_ms - 12_000);
    try s.keys(&.{enter});
    try s.sees(&.{ "heretic, coming in, 12 s", "One is on its way already" });
}

test "enter gives someone a mode, but not to those behind the chat" {
    var s: Stage = undefined;
    try s.init(100, 40);
    defer s.deinit();
    try s.open();
    const m = &s.model;
    try s.keys(&.{ down, down });
    try expectEqualStrings("What the model knows", s.chosen());
    try s.keys(&.{enter});
    try expect(!m.models.menu.open);
    try s.keys(&.{ down, down, down });
    try expectEqualStrings("Voice", s.chosen());
    try s.sees(&.{ "Reads answers aloud", "pinned, In memory", "Voice, not on the card" });
    try s.keys(&.{enter});
    try s.sees(&.{ "When needed", "Comes in, leaves after a quiet while", "■ Always on the card", "In and out", "Whatever needs it will say so" });
    // esc closes the list alone.
    try s.keys(&.{"\x1b"});
    try expect(m.models.open and !m.models.menu.open);
    try s.keys(&.{ enter, down, down, enter });
    try expectEqual(chat_card.Mode.off, chat_models_space.slots(m)[3].mode);
    try s.sees(&.{"Voice is turned off"});
    try s.keys(&.{ "p", down, enter });
    try expectEqual(chat_card.Preset.voice, m.models.preset.?);
    try s.sees(&.{"Ears and voice stay close"});
}

test "the limit moves by half a GB, inside its bounds, and is sent once the key rests" {
    var s: Stage = undefined;
    try s.init(100, 40);
    defer s.deinit();
    try s.open();
    const m = &s.model;
    try s.sees(&.{"limit 22.0 GB ▲"});
    try s.keys(&.{ "-", "-", "-" });
    try s.sees(&.{"limit 20.5 GB ▲"});
    try expectEqual(22_528, m.models.card.look.?.limit_mib);
    m.models.limit.?.ms -= 600;
    _ = try s.harness.send(.{ .tick = 1 });
    try expectEqual(20_992, m.models.card.look.?.limit_mib);
    try expectEqual(null, m.models.limit);
    try s.sees(&.{"The card fills up to 20.5 GB"});
    for (0..20) |_| try s.keys(&.{"+"});
    try expectEqual(23_552, m.models.limitNow());
    for (0..40) |_| try s.keys(&.{"-"});
    try expectEqual(11 * 1024, m.models.limitNow());
    // What was asked is sent even when one leaves.
    try s.keys(&.{"\x1b"});
    m.models.limit.?.ms -= 600;
    _ = try s.harness.send(.{ .tick = 1 });
    try expectEqual(null, m.models.limit);
}

test "a row keeps its place when someone comes in above it, and its squares are the bright ones" {
    var s: Stage = undefined;
    try s.init(100, 40);
    defer s.deinit();
    try s.open();
    const m = &s.model;
    const count = chat_models_space.count(m);
    try s.look(3_000, 700, 9_600);
    try s.keys(&.{ "\x1b[F", up });
    try expectEqualStrings("Painter", s.chosen());
    try s.sees(&.{ "Painter, 9.4 GB", "Painter came in from the disk" });
    const x, const y = try s.find("Painter, 9.4 GB");
    const theme: tui.style.Theme = .dark;
    // The first squares are those of the other apps, now dim; the tenth column is its own.
    try expect(!s.harness.screen.frontCellAt(x - 2, y - 4).style.fg.eql(theme.muted.fg));
    try expect(s.harness.screen.frontCellAt(x - 2 + 10 * 3, y - 2).style.fg.eql(theme.seat(.painter).bg));
    // The model leaves: two rows less above, the same one is chosen.
    var gone = m.models.card.look.?;
    gone.len -= 2;
    std.mem.copyForwards(chat_card.Slot, gone.slots_buf[0..gone.len], m.models.card.look.?.slots_buf[2..][0..gone.len]);
    const own = try std.testing.allocator.create(chat_card.Look);
    own.* = gone;
    _ = try s.harness.send(.{ .custom = .{ .card = .{ .look = own } } });
    try expectEqual(count - 2, chat_models_space.count(m));
    try expectEqualStrings("Painter", s.chosen());
}

test "a press takes a version, a row or a square, the wheel walks, and outside it closes" {
    var s: Stage = undefined;
    try s.init(170, 42);
    defer s.deinit();
    try s.open();
    const m = &s.model;
    const x, const y = try s.find("heretic");
    try s.press(x + 2, y);
    try expectEqualStrings("qwen4-35b-a3b-heretic", chat_models_space.active(m));
    const vx, const vy = try s.find("Voice");
    try s.press(vx, vy);
    try expect(m.models.menu.open);
    const nx, const ny = try s.find("In and out");
    try s.press(nx, ny);
    try expectEqual(chat_card.Mode.ephemeral, chat_models_space.slots(m)[3].mode);
    // The third column of squares is the model's.
    const cx, const cy = try s.find("of 24 GB on the card");
    try s.press(cx - 5 + 9, cy + 3);
    try expectEqualStrings("What the model knows", s.chosen());
    _ = try s.harness.send(.{ .mouse = .{ .kind = .scroll, .button = .wheel_down, .col = 3, .row = 3 } });
    try expectEqualStrings("This conversation", s.chosen());
    try s.press(100, 39);
    try expect(!m.models.open);
}

test "when nobody answers it is said, nothing breaks, and the thread is left alone" {
    const gpa = std.testing.allocator;
    var s: Stage = undefined;
    try s.init(80, 24);
    defer s.deinit();
    const m = &s.model;
    try s.keys(&.{open_it});
    try s.sees(&.{ "Asking the card", "Asking tau" });
    try s.keys(&.{ up, down, left, right, enter, "+", "-", "u", "p", "\x1b" });
    _ = try s.harness.send(.{ .custom = .{ .card = .{ .lost = .tau } } });
    _ = try s.harness.send(.{ .custom = .{ .models_snapshot = .{ .arena = .init(gpa), .lost = true } } });
    try s.sees(&.{ "tau does not answer", "Looking again every few seconds" });
    try expectEqual(0, m.entries.items.len);
    _ = try s.harness.send(.{ .custom = .{ .card = .{ .lost = .nobody } } });
    try s.sees(&.{"This neutrino does not say who is on the card"});

    // It is back, then lost again: what was seen stays, without its light.
    try s.open();
    if (!m.models.open) try s.keys(&.{open_it});
    try s.look(12_000, 0, 0);
    try s.misses("Looking again");
    _ = try s.harness.send(.{ .custom = .{ .card = .{ .lost = .neutrino } } });
    _ = try s.harness.send(.{ .custom = .{ .models_snapshot = .{ .arena = .init(gpa), .lost = true } } });
    try s.sees(&.{ "neutrino does not answer", "Qwen4 35B-A3B" });
    // A card without anyone.
    const own = try gpa.create(chat_card.Look);
    own.* = .{ .used_mib = 2000, .total_mib = 24_122, .other_mib = 2000, .limit_mib = 22_528 };
    _ = try s.harness.send(.{ .custom = .{ .card = .{ .look = own } } });
    try s.sees(&.{"This neutrino does not say who is on the card"});
    try s.keys(&.{ "\x1b[F", enter });
    // A change that is refused is said too.
    _ = try s.harness.send(.{ .custom = .{ .card = .{ .changed = .{ .what = .{ .preset = .code }, .why = "neutrino refused it" } } } });
    try s.sees(&.{"neutrino refused it"});
    try expectEqual(null, m.models.preset);
}

test "the list of everything opens over it, and a question of tau comes first" {
    var s: Stage = undefined;
    try s.init(80, 24);
    defer s.deinit();
    try s.open();
    try s.keys(&.{"\x10"});
    try s.sees(&.{ "Everything", "Any command", "of 24 GB on the card" });
    try s.keys(&.{ "\x1b", "\x18" });
    try s.sees(&.{"ctrl+x, then"});
    try s.keys(&.{open_it[1..]});
    try expectEqual(.models, chat_spaces.current(&s.model));
    s.model.approval_modal.open = true;
    try expect(!chat_spaces.isWhole(&s.model));
    _ = try s.harness.render();
    s.model.approval_modal.open = false;
}
