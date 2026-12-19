//! Generic Claude-Code-style inline prompt attachments (`[Image #N]` and
//! `[Pasted text #N +Kchars]`) and floating `AttachmentPopover` preview widget
//! (renders Kitty Graphics images or truncated pasted-text previews on cursor
//! focus or mouse hover).

const std = @import("std");
const style = @import("../style.zig");
const unicode = @import("../unicode.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");
const graphics = @import("../graphics.zig");

const Allocator = std.mem.Allocator;

/// Payload owned by one inline prompt attachment chip.
pub const AttachmentKind = union(enum) {
    /// Pasted or staged PNG image (displayed via Kitty Graphics or info card).
    image: ImageData,
    /// Collapsed long pasted text block.
    pasted_text: PastedTextData,

    /// Metadata and raw PNG payload of an inline image chip.
    pub const ImageData = struct {
        png_bytes: []u8,
        px_w: u32,
        px_h: u32,
        label: []u8,
        kitty_image_id: u32 = 0,
    };

    /// Full content and metrics of a collapsed long paste chip.
    pub const PastedTextData = struct {
        text: []u8,
        char_count: usize,
        line_count: usize,
    };
};

/// One inline prompt attachment referenced inside an `Editor` by its exact `token`
/// (e.g. `"[Image #1]"` or `"[Pasted text #1 +1240 chars]"`).
pub const Attachment = struct {
    id: u32,
    /// Inline chip token inserted into the editor text buffer.
    token: []u8,
    kind: AttachmentKind,

    /// Releases all owned token and payload buffers.
    pub fn deinit(self: *Attachment, gpa: Allocator) void {
        gpa.free(self.token);
        switch (self.kind) {
            .image => |img| {
                gpa.free(img.png_bytes);
                gpa.free(img.label);
            },
            .pasted_text => |pt| gpa.free(pt.text),
        }
    }
};

/// Byte range of a matched attachment chip inside an editor's text buffer.
pub const ChipSpan = struct {
    start: usize,
    end: usize,
    attachment_id: u32,
};

/// Screen-space bounding box of a rendered chip (used for zero-alloc mouse hover hit-testing).
pub const ChipHit = struct {
    rect: buffer.Rect,
    attachment_id: u32,
};

/// Stores inline image and collapsed long-paste attachments owned by an `Editor`.
pub const AttachmentStore = struct {
    items: std.ArrayList(Attachment) = .empty,
    next_image_num: u32 = 1,
    next_paste_num: u32 = 1,
    next_id: u32 = 1,

    /// Releases all stored attachments.
    pub fn deinit(self: *AttachmentStore, gpa: Allocator) void {
        for (self.items.items) |*a| a.deinit(gpa);
        self.items.deinit(gpa);
    }

    /// Clears all attachments and resets numbering (called when the composer is cleared/submitted).
    pub fn clear(self: *AttachmentStore, gpa: Allocator) void {
        for (self.items.items) |*a| a.deinit(gpa);
        self.items.clearRetainingCapacity();
        self.next_image_num = 1;
        self.next_paste_num = 1;
    }

    /// Registers a validated PNG image attachment and returns its `[Image #N]` entry.
    pub fn addImage(
        self: *AttachmentStore,
        gpa: Allocator,
        png_bytes: []const u8,
        px_w: u32,
        px_h: u32,
        label: []const u8,
    ) Allocator.Error!*Attachment {
        const num = self.next_image_num;
        const id = self.next_id;

        const token = try gpa.print("[Image #{d}]", .{num});
        errdefer gpa.free(token);
        const owned_png = try gpa.dupe(u8, png_bytes);
        errdefer gpa.free(owned_png);
        const owned_lbl = try gpa.dupe(u8, if (label.len > 0) label else token);
        errdefer gpa.free(owned_lbl);

        try self.items.append(gpa, .{
            .id = id,
            .token = token,
            .kind = .{ .image = .{
                .png_bytes = owned_png,
                .px_w = px_w,
                .px_h = px_h,
                .label = owned_lbl,
            } },
        });
        self.next_image_num += 1;
        self.next_id += 1;
        return &self.items.items[self.items.items.len - 1];
    }

    /// Registers a long pasted text block and returns its `[Pasted text #N +Kchars]` entry.
    pub fn addPastedText(self: *AttachmentStore, gpa: Allocator, text: []const u8) Allocator.Error!*Attachment {
        const num = self.next_paste_num;
        const id = self.next_id;

        var lines: usize = 1;
        for (text) |b| {
            if (b == '\n') lines += 1;
        }
        const chars = unicode.displayWidth(text);
        const token = try gpa.print("[Pasted text #{d} +{d} chars]", .{ num, chars });
        errdefer gpa.free(token);
        const owned_txt = try gpa.dupe(u8, text);
        errdefer gpa.free(owned_txt);

        try self.items.append(gpa, .{
            .id = id,
            .token = token,
            .kind = .{ .pasted_text = .{
                .text = owned_txt,
                .char_count = chars,
                .line_count = lines,
            } },
        });
        self.next_paste_num += 1;
        self.next_id += 1;
        return &self.items.items[self.items.items.len - 1];
    }

    /// Looks up an attachment by its unique `id`.
    pub fn getById(self: *const AttachmentStore, id: u32) ?*const Attachment {
        for (self.items.items) |*a| {
            if (a.id == id) return a;
        }
        return null;
    }

    /// Mutable lookup by `id` (e.g. to cache its uploaded Kitty `image_id`).
    pub fn getByIdMut(self: *AttachmentStore, id: u32) ?*Attachment {
        for (self.items.items) |*a| {
            if (a.id == id) return a;
        }
        return null;
    }

    /// Finds the chip span in `text` that contains or touches `cursor` (inclusive of
    /// start..end so placing cursor on or right at the edge triggers preview).
    pub fn chipAtCursor(self: *const AttachmentStore, text: []const u8, cursor: usize) ?ChipSpan {
        for (self.items.items) |a| {
            var pos: usize = 0;
            while (std.mem.findPos(u8, text, pos, a.token)) |idx| {
                const end = idx + a.token.len;
                if (cursor >= idx and cursor <= end) {
                    return .{ .start = idx, .end = end, .attachment_id = a.id };
                }
                pos = end;
            }
        }
        return null;
    }

    /// Returns the chip span starting strictly at `byte_pos`, if any.
    pub fn chipStartingAt(self: *const AttachmentStore, text: []const u8, byte_pos: usize) ?ChipSpan {
        if (byte_pos >= text.len) return null;
        for (self.items.items) |a| {
            if (std.mem.startsWith(u8, text[byte_pos..], a.token)) {
                return .{ .start = byte_pos, .end = byte_pos + a.token.len, .attachment_id = a.id };
            }
        }
        return null;
    }

    /// Drops any attachment whose `token` is no longer present in `text`.
    pub fn pruneUnused(self: *AttachmentStore, gpa: Allocator, text: []const u8) void {
        var i: usize = 0;
        while (i < self.items.items.len) {
            if (std.mem.find(u8, text, self.items.items[i].token) == null) {
                var removed = self.items.orderedRemove(i);
                removed.deinit(gpa);
            } else {
                i += 1;
            }
        }
    }

    /// Expands every `[Pasted text #N ...]` chip in `text` back to its full pasted text.
    /// `[Image #N]` chips remain readable labels (and attached images are retrieved separately).
    pub fn expandTextAlloc(self: *const AttachmentStore, gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        var i: usize = 0;
        while (i < text.len) {
            if (self.chipStartingAt(text, i)) |span| {
                if (self.getById(span.attachment_id)) |att| {
                    switch (att.kind) {
                        .pasted_text => |pt| {
                            try out.appendSlice(gpa, pt.text);
                            i = span.end;
                            continue;
                        },
                        .image => {
                            try out.appendSlice(gpa, att.token);
                            i = span.end;
                            continue;
                        },
                    }
                }
            }
            try out.append(gpa, text[i]);
            i += 1;
        }
        return out.toOwnedSlice(gpa);
    }

    /// Lazily uploads an image attachment's PNG payload into `screen` via `cache` (idempotent).
    pub fn ensureKittyUploaded(
        att: *Attachment,
        screen: *buffer.Screen,
        cache: anytype,
    ) Allocator.Error!u32 {
        switch (att.kind) {
            .image => |*img| {
                const hash = std.hash.Wyhash.hash(0, img.png_bytes);
                const slot = cache.acquire(hash, .png, img.px_w, img.px_h);
                if (slot.evicted_id) |ev| {
                    try screen.queueImageDelete(ev);
                }
                if (slot.needs_upload and screen.kitty_graphics) {
                    try screen.queueImageUploadDirect(slot.image_id, .png, img.px_w, img.px_h, img.png_bytes);
                }
                img.kitty_image_id = slot.image_id;
                return slot.image_id;
            },
            .pasted_text => return 0,
        }
    }
};

/// Floating preview card widget rendering either a Kitty Graphics preview for
/// `[Image #N]` or a bordered multi-line text excerpt for `[Pasted text #N]`.
pub const AttachmentPopover = struct {
    attachment: *const Attachment,
    cell_metrics: graphics.CellMetrics = .{},
    kitty_graphics: bool = false,
    placement_id: u32 = 9001,
    max_cols: u16 = 56,
    max_rows: u16 = 14,

    /// Computes exact content-driven popup dimensions (respecting image aspect ratio).
    pub fn measure(self: *const AttachmentPopover, avail: layout.SizeLimits) layout.SizeHint {
        const cap_w = @min(avail.max_w, self.max_cols);
        const cap_h = @min(avail.max_h, self.max_rows);
        if (cap_w < 12 or cap_h < 4) return .{ .collapsible = true };

        switch (self.attachment.kind) {
            .image => |img| {
                const fitted = graphics.computeAspectCells(
                    img.px_w,
                    img.px_h,
                    cap_w -| 2,
                    cap_h -| 2,
                    self.cell_metrics,
                    .contain,
                );
                const w: u16 = @max(@as(u16, 22), @min(cap_w, fitted.cols +| 2));
                const h: u16 = @max(@as(u16, 5), @min(cap_h, fitted.rows +| 2));
                return .{
                    .min = .{ .w = 18, .h = 5 },
                    .preferred = .{ .w = w, .h = h },
                    .max = .{ .w = cap_w, .h = cap_h },
                    .priority = 170,
                    .collapsible = true,
                };
            },
            .pasted_text => |pt| {
                const vis_lines: u16 = @intCast(@min(pt.line_count, cap_h -| 2));
                const h: u16 = @max(@as(u16, 4), @min(cap_h, vis_lines +| 2));
                return .{
                    .min = .{ .w = 24, .h = 4 },
                    .preferred = .{ .w = cap_w, .h = h },
                    .max = .{ .w = cap_w, .h = cap_h },
                    .priority = 170,
                    .collapsible = true,
                };
            },
        }
    }

    /// Renders the floating preview card (with Kitty Graphics placement or text excerpt).
    pub fn render(self: *const AttachmentPopover, surf: buffer.Surface, theme: style.Theme) void {
        if (surf.width() < 6 or surf.height() < 3) return;
        const full: buffer.Rect = .{ .x = 0, .y = 0, .w = surf.width(), .h = surf.height() };
        surf.occludeImages(full);
        surf.fill(full, ' ', theme.panel_bg);

        var title_buf: [96]u8 = undefined;
        switch (self.attachment.kind) {
            .image => |img| {
                const title = std.mem.print(&title_buf, "{s} · {d}x{d}", .{
                    self.attachment.token, img.px_w, img.px_h,
                }) catch self.attachment.token;
                surf.drawBox(full, .rounded, theme.border_focus, title, theme.accent);

                const inner = surf.sub(full.inner());
                if (inner.width() == 0 or inner.height() == 0) return;

                if (self.kitty_graphics and img.kitty_image_id > 0) {
                    const fitted = graphics.computeAspectCells(
                        img.px_w,
                        img.px_h,
                        inner.width(),
                        inner.height(),
                        self.cell_metrics,
                        .contain,
                    );
                    const img_r: buffer.Rect = .{
                        .x = (inner.width() -| fitted.cols) / 2,
                        .y = (inner.height() -| fitted.rows) / 2,
                        .w = @max(@as(u16, 1), fitted.cols),
                        .h = @max(@as(u16, 1), fitted.rows),
                    };
                    inner.drawImage(img_r, img.kitty_image_id, self.placement_id, .{}, 10);
                } else {
                    _ = inner.putText(1, 0, img.label, theme.text);
                    const hint = std.mem.print(&title_buf, "PNG {d}x{d} px ({d} KiB)", .{
                        img.px_w, img.px_h, @max(@as(usize, 1), img.png_bytes.len / 1024),
                    }) catch "";
                    if (inner.height() > 1) _ = inner.putText(1, 1, hint, theme.muted);
                }
            },
            .pasted_text => |pt| {
                const title = std.mem.print(&title_buf, "Pasted · {d} lines · {d} chars", .{
                    pt.line_count, pt.char_count,
                }) catch self.attachment.token;
                surf.drawBox(full, .rounded, theme.border_focus, title, theme.accent);

                const inner = surf.sub(full.inner());
                if (inner.width() == 0 or inner.height() == 0) return;

                var line_it = std.mem.splitScalar(u8, pt.text, '\n');
                var y: u16 = 0;
                const max_rows = inner.height();
                while (line_it.next()) |ln| {
                    if (y + 1 == max_rows and pt.line_count > max_rows) {
                        const rem = pt.line_count - y;
                        const more = std.mem.print(&title_buf, "… (+{d} more lines)", .{rem}) catch "…";
                        _ = inner.putText(0, y, more, theme.muted);
                        break;
                    }
                    const cut = unicode.truncateToWidth(ln, inner.width());
                    _ = inner.putText(0, y, cut.slice, theme.text);
                    y += 1;
                    if (y >= max_rows) break;
                }
            },
        }
    }
};

// ---- Unit tests ------------------------------------------------------------

test "AttachmentStore expands pasted chips, detects cursor chips, and renders Kitty/text popovers" {
    const gpa = std.testing.allocator;
    var store: AttachmentStore = .{};
    defer store.deinit(gpa);

    const png = [_]u8{
        0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
        0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x02, 0x00, // 512
        0x00, 0x00, 0x01, 0x00, // 256
    };
    const img_att = try store.addImage(gpa, &png, 512, 256, "clip.png");
    try std.testing.expectEqualStrings("[Image #1]", img_att.token);

    const pt_att = try store.addPastedText(gpa, "line 1\nline 2\nline 3");
    try std.testing.expect(std.mem.startsWith(u8, pt_att.token, "[Pasted text #1 +"));

    const prompt = try std.mem.concat(gpa, u8, &.{ "look at ", img_att.token, " and ", pt_att.token });
    defer gpa.free(prompt);

    const hit = store.chipAtCursor(prompt, 10).?;
    try std.testing.expectEqual(img_att.id, hit.attachment_id);

    const expanded = try store.expandTextAlloc(gpa, prompt);
    defer gpa.free(expanded);
    try std.testing.expect(std.mem.find(u8, expanded, "line 1\nline 2\nline 3") != null);
    try std.testing.expect(std.mem.find(u8, expanded, "[Image #1]") != null);

    // Verify Kitty preview placement inside AttachmentPopover.
    var screen = buffer.Screen.init(gpa);
    defer screen.deinit();
    screen.kitty_graphics = true;
    try screen.resize(60, 16);
    var cache: graphics.ImageCache(8) = .{};
    const kid = try AttachmentStore.ensureKittyUploaded(img_att, &screen, &cache);
    try std.testing.expect(kid > 0);

    const pop: AttachmentPopover = .{
        .attachment = img_att,
        .kitty_graphics = true,
    };
    screen.beginFrame();
    pop.render(screen.surface().sub(.{ .x = 2, .y = 1, .w = 40, .h = 10 }), style.Theme.dark);
    const frame = try screen.diffToSlice();
    try std.testing.expect(std.mem.find(u8, frame, "a=t,f=100") != null);
    try std.testing.expect(std.mem.find(u8, frame, "a=p,i=1,p=9001") != null);
}
