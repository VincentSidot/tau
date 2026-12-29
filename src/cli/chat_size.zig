//! How large a picture is drawn. Nothing chosen is the size of the picture it starts from, or one
//! megapixel; else a number of megapixels, among those the card can hold now.

const std = @import("std");
const tui = @import("tui");
const chat_imagine = @import("chat_imagine.zig");
const chat_kit = @import("chat_kit.zig");

const Option = tui.widgets.dropdown.Option;
const ImagineUi = chat_imagine.ImagineUi;

/// The largest one that is offered, in megapixels.
pub const most = 4;

/// Width and height of the format `shape`, an index in `chat_imagine.shapes`, at `mp` megapixels:
/// steps of 16, and at 4 the sizes the models are made for. The same as in tau studio.
pub fn pixels(shape: u8, mp: u8) [2]u32 {
    const s = chat_imagine.shapes[shape];
    var out: [2]u32 = undefined;
    for (&out, [_]f64{ s.w, s.h }) |*o, side| o.* = @as(u32, @intFromFloat(@round(side * @sqrt(@as(f64, @floatFromInt(mp))) / 16))) * 16;
    return out;
}

/// The model can draw this format at this size now.
pub fn can(p: chat_kit.Painter, shape: u8, mp: u8) bool {
    const w, const h = pixels(shape, mp);
    return mp <= @max(1, p.sizes.max_pixels_now >> 20) and @max(w, h) <= p.sizes.max_side;
}

fn fits(ui: *const ImagineUi, mp: u8) bool {
    for (ui.kit.painters()) |p| if (ui.kit.isAble(p) and can(p, ui.shape, mp)) return true;
    return false;
}

/// The size one chose, as long as it can be drawn. `null`: the usual one.
pub fn chosen(ui: *const ImagineUi) ?u8 {
    return if (ui.size > 1 and !fits(ui, ui.size) or ui.size == 0) null else ui.size;
}

/// Whether there is something to choose: more than one megapixel can be drawn.
pub fn isOffered(ui: *const ImagineUi) bool {
    return fits(ui, 2);
}

/// `at 2 megapixels`, for the sentence.
pub fn words(ui: *const ImagineUi, buf: []u8) []const u8 {
    const n = chosen(ui) orelse return "at the usual size";
    return std.mem.print(buf, "at {d} megapixel{s}", .{ n, if (n == 1) "" else "s" }) catch "at your size";
}

/// The list under it: the usual size, then each number of megapixels.
pub fn choices(ui: *const ImagineUi, text: []u8, o: []Option) []Option {
    const now = chosen(ui);
    o[0] = .{ .name = "the usual size", .hint = "the one of your picture, or 1 megapixel", .on = now == null };
    var w: std.Io.Writer = .fixed(text);
    for (1..most + 1) |i| {
        const mp: u8 = @intCast(i);
        const ok = mp == 1 or fits(ui, mp);
        const wide, const high = pixels(ui.shape, mp);
        const from = w.end;
        w.print("{d} megapixel{s}", .{ mp, if (mp == 1) "" else "s" }) catch return o[0..i];
        const mid = w.end;
        if (ok and ui.shape > 0) w.print("{d} by {d}", .{ wide, high }) catch return o[0..i];
        const hint: []const u8 = if (!ok) "no room for it now" else if (ui.shape > 0) w.buffered()[mid..] else if (mp == 1) "the fastest" else if (mp == most) "the finest" else "";
        o[i] = .{ .name = w.buffered()[from..mid], .hint = hint, .on = now == mp, .no = !ok };
    }
    return o[0 .. most + 1];
}

test "a size is offered in the format one chose, and only when a model can draw it now" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual([2]u32{ 2752, 1536 }, pixels(4, 4));
    try std.testing.expectEqual([2]u32{ 1024, 1024 }, pixels(0, 1));

    var ui: ImagineUi = .{};
    defer ui.kit.deinit();
    try std.testing.expect(!isOffered(&ui));
    const says =
        \\{"image":{"enabled":true,"models":[{"id":"fast-one","sizes":{"max_side":2400,"max_pixels_now":3300000}},{"id":"fine-one","sizes":{"max_side":4096,"max_pixels_now":2200000}}]}}
    ;
    ui.kit.apply(.read(gpa, says, "{}"));
    try std.testing.expect(isOffered(&ui));
    var text: [512]u8 = undefined;
    var o: [most + 1]Option = undefined;
    try std.testing.expectEqualStrings("at the usual size", words(&ui, &text));
    ui.size = 3;
    try std.testing.expectEqualStrings("at 3 megapixels", words(&ui, &text));
    try std.testing.expect(choices(&ui, &text, &o)[4].no and !o[3].no and o[3].on);

    // As wide as this, only two megapixels hold on a side: the usual size comes back by itself.
    ui.shape = 4;
    _ = choices(&ui, &text, &o);
    try std.testing.expectEqualStrings("1952 by 1088", o[2].hint);
    try std.testing.expectEqualStrings("2384 by 1328", o[3].hint);
    ui.size = 4;
    try std.testing.expectEqual(null, chosen(&ui));

    // What tau-imagine is told: nothing for a picture one brought, a number for a new one.
    for ([_]struct { u8, bool, []const u8 }{
        .{ 0, true, "\"megapixels\":null,\"model\":\"auto\"" },
        .{ 0, false, "\"megapixels\":1,\"model\":\"auto\"" },
        .{ 3, true, "\"megapixels\":3,\"model\":\"fast-one\"" },
    }) |c| {
        ui.size = c[0];
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try ui.orders(gpa, &out, c[1]);
        errdefer std.debug.print("{s}\n", .{out.items});
        try std.testing.expect(std.mem.find(u8, out.items, c[2]) != null);
    }
}
