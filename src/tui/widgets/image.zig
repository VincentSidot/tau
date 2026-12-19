//! Aspect-ratio-aware `ImageView` widget supporting native Kitty Graphics
//! protocol placements with automatic half-block (`▀`) TrueColor or bordered
//! metadata card fallback on non-Kitty terminals.

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const graphics = @import("../graphics.zig");

/// Self-measuring image widget preserving pixel aspect ratio via `IOCGWINSZ` cell metrics.
pub const ImageView = struct {
    image_id: u32 = 0,
    placement_id: u32 = 1,
    px_w: u32 = 0,
    px_h: u32 = 0,
    fit: graphics.FitMode = .contain,
    cell_metrics: graphics.CellMetrics = .{},
    kitty_graphics: bool = false,
    max_rows: u16 = 16,
    label: []const u8 = "image",
    /// Optional RGB/RGBA pixel buffer used for TrueColor half-block (`▀`) fallback when `!kitty_graphics`.
    fallback_pixels: ?[]const u8 = null,
    fallback_channels: u8 = 3,

    /// Computes exact pixel-aspect-ratio cell demand inside `avail`, collapsible on tiny viewports.
    pub fn measure(self: *const ImageView, avail: layout.SizeLimits) layout.SizeHint {
        if (self.px_w == 0 or self.px_h == 0 or avail.max_w < 6 or avail.max_h < 3) {
            return .{ .collapsible = true, .priority = 40 };
        }
        const fitted = graphics.computeAspectCells(
            self.px_w,
            self.px_h,
            avail.max_w,
            @min(avail.max_h, self.max_rows),
            self.cell_metrics,
            self.fit,
        );
        return .{
            .min = .{ .w = @min(fitted.cols, 8), .h = @min(fitted.rows, 3) },
            .preferred = .{ .w = fitted.cols, .h = fitted.rows },
            .max = .{ .w = avail.max_w, .h = self.max_rows },
            .flex = 0,
            .priority = 60,
            .collapsible = true,
        };
    }

    /// Renders via Kitty Graphics when available, else half-block `▀`, else a bordered info card.
    pub fn render(self: *const ImageView, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() == 0 or surf.height() == 0) return;

        const fitted = graphics.computeAspectCells(
            self.px_w,
            self.px_h,
            surf.width(),
            surf.height(),
            self.cell_metrics,
            self.fit,
        );
        const target: buffer.Rect = .{
            .x = 0,
            .y = 0,
            .w = @max(@as(u16, 1), fitted.cols),
            .h = @max(@as(u16, 1), fitted.rows),
        };

        if (self.kitty_graphics and self.image_id > 0) {
            surf.drawImage(target, self.image_id, self.placement_id, .{}, 0);
            return;
        }

        if (self.fallback_pixels) |px| {
            surf.drawHalfBlockImage(target, px, self.px_w, self.px_h, self.fallback_channels);
            return;
        }

        // Bordered metadata fallback card.
        const box_rect: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        if (box_rect.w >= 4 and box_rect.h >= 3) {
            surf.drawBox(box_rect, .rounded, theme.border, self.label, theme.accent_soft);
            var info_buf: [48]u8 = undefined;
            const dims = std.mem.print(&info_buf, "{d}x{d} px", .{ self.px_w, self.px_h }) catch "";
            _ = surf.putText(2, 1, dims, theme.muted);
        } else {
            _ = surf.putText(0, 0, self.label, theme.accent_soft);
        }
    }
};

// ---- Unit tests ------------------------------------------------------------

test "ImageView measures exact pixel aspect ratio and renders Kitty or half-block fallback" {
    const gpa = std.testing.allocator;
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.kitty_graphics = true;
    try screen.resize(40, 12);

    const view: ImageView = .{
        .image_id = 5,
        .placement_id = 1,
        .px_w = 512,
        .px_h = 256,
        .cell_metrics = .{ .cell_px_w = 8, .cell_px_h = 16 },
        .kitty_graphics = true,
    };
    const hint = view.measure(.{ .max_w = 40, .max_h = 12 });
    try std.testing.expectEqual(@as(u16, 40), hint.preferred.w);
    try std.testing.expectEqual(@as(u16, 10), hint.preferred.h);

    screen.beginFrame();
    view.render(screen.surface(), style.Theme.dark);
    const out = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, out, "a=p,i=5,p=1,c=40,r=10") != null);

    // Non-Kitty half-block fallback renders `▀` with RGB fg/bg.
    const rgb = [_]u8{ 255, 0, 0, 0, 255, 0 }; // 1x2 red-over-green
    const fb: ImageView = .{
        .px_w = 1,
        .px_h = 2,
        .kitty_graphics = false,
        .fallback_pixels = &rgb,
        .fallback_channels = 3,
    };
    screen.kitty_graphics = false;
    screen.beginFrame();
    fb.render(screen.surface().sub(.{ .x = 0, .y = 0, .w = 4, .h = 1 }), style.Theme.dark);
    _ = try screen.diffToSlice();
    try std.testing.expectEqual(@as(u21, '▀'), screen.frontCellAt(0, 0).glyph);
}
