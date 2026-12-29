//! Composable zero-vtable widget suite for `src/tui/`.
//! Every widget implements `measure(avail: SizeLimits) SizeHint` (2-pass
//! intrinsic sizing) and `render(surf: Surface, theme: Theme) void`, verified
//! at compile time by `verifyWidget(W)`.

const std = @import("std");
const style = @import("../style.zig");
const buffer = @import("../buffer.zig");
const layout = @import("../layout.zig");

/// Multiline UTF-8 text composer with auto-grow `measure()`, word navigation, and history.
pub const editor = @import("editor.zig");
/// Which parts of a text were dictated.
pub const passages = @import("passages.zig");
/// The face of tau while one talks with it.
pub const face = @import("face.zig");
/// Where each sign of a text falls in a box.
pub const flow = @import("flow.zig");
/// Virtualized scrollable viewport with styled runs, scrollbar, and smooth Kitty image scroll cropping.
pub const scroll_view = @import("scroll_view.zig");
/// One picture alone, and the gestures on it.
pub const lens = @import("lens.zig");
/// Where pictures go, and which are on the screen.
pub const gallery = @import("gallery.zig");
/// Streaming-friendly Markdown, fenced code block, and diff renderer into `ScrollView`.
pub const markdown = @import("markdown.zig");
/// Zero-allocation syntax highlighter (`clojure`/`lisp`/`edn`, `zig`, `python`, `rust`, `js`, `json`, `sh`, `diff`).
pub const syntax = @import("syntax.zig");
/// Pure-Zig 2D Unicode TeX math renderer (`$...$` inline and `$$...$$` display blocks).
pub const math = @import("math.zig");
/// Pure-Zig anti-aliased vector math stroke font and RGBA8 PNG encoder.
pub const math_font = @import("math_font.zig");
/// Hybrid pure-Zig + optional external (`typst` / `latex+dvipng`) math-to-PNG engine & LRU cache.
pub const math_png = @import("math_png.zig");
/// Fuzzy-filterable selection popup/palette widget (`/slash`, `@file`, pickers).
pub const select = @import("select.zig");
/// The horizon line: the mark of tau, light enough to live behind the words.
pub const horizon = @import("horizon.zig");
/// The one list of the interface.
pub const drawer = @import("drawer.zig");
/// The list that opens under a word one can change.
pub const dropdown = @import("dropdown.zig");
/// Large words and corners of the start screen.
pub const headline = @import("headline.zig");
/// Short films made of characters.
pub const films = @import("films.zig");
/// Telemetry & chrome widgets (`StatusBar`, adaptive `StackedBar`, `VuMeter`, `Spinner`).
pub const bars = @import("bars.zig");
/// A memory as small squares, colored by who uses it, and its last minute.
pub const squares = @import("squares.zig");
/// Centered `/usage` session metrics & dynamic VRAM/RAM telemetry modal popup.
pub const usage_modal = @import("usage_modal.zig");
/// Live agent activity strip (`IDLE`/`THINKING`/`GENERATING`/`TOOL CALL`) and adaptive `AgentInspector` panel.
pub const agent_inspector = @import("agent_inspector.zig");
/// Inline prompt attachment chips (`[Image #N]`, `[Pasted text #N +Kchars]`) and `AttachmentPopover`.
pub const attachments = @import("attachments.zig");
/// Searchable list of every command (`Ctrl+P`).
pub const command_palette = @import("command_palette.zig");
/// Asks before a command leaves the sandbox (`1..5` + why not, `#26`).
pub const approval_modal = @import("approval_modal.zig");

/// Re-exported `Editor` widget.
pub const Editor = editor.Editor;
/// Re-exported `ScrollView` widget.
pub const ScrollView = scroll_view.ScrollView;
/// Re-exported `SelectList` widget.
pub const SelectList = select.SelectList;
/// Re-exported `StatusBar` widget.
pub const StatusBar = bars.StatusBar;
/// Re-exported `StackedBar` widget.
pub const StackedBar = bars.StackedBar;
/// Re-exported `VuMeter` widget.
pub const VuMeter = bars.VuMeter;
/// Re-exported `Spinner` widget.
pub const Spinner = bars.Spinner;
/// Re-exported `UsageModal` popup widget.
pub const UsageModal = usage_modal.UsageModal;
/// Re-exported `ApprovalModal` popup widget (`#26`).
pub const ApprovalModal = approval_modal.ApprovalModal;
/// Re-exported `AgentInspector` side/stacked/zoom panel widget.
pub const AgentInspector = agent_inspector.AgentInspector;
/// Re-exported `AttachmentPopover` preview widget.
pub const AttachmentPopover = attachments.AttachmentPopover;
/// Re-exported `CommandPalette` popup widget.
pub const CommandPalette = command_palette.CommandPalette;

/// Validates at `comptime` that `Widget` exposes the 2-pass widget contract:
/// `measure(self, SizeLimits) SizeHint` and `render(self, Surface, Theme) void`.
pub fn verifyWidget(Widget: type) void {
    if (!@hasDecl(Widget, "measure")) {
        @compileError("tui.widgets: widget '" ++ @typeName(Widget) ++ "' must declare `pub fn measure(self, layout.SizeLimits) layout.SizeHint`");
    }
    if (!@hasDecl(Widget, "render")) {
        @compileError("tui.widgets: widget '" ++ @typeName(Widget) ++ "' must declare `pub fn render(self, buffer.Surface, style.Theme) void`");
    }
}

/// Comptime-generated cyclic focus ring over a fixed enum of focusable regions.
pub fn FocusGroup(ZoneEnum: type) type {
    const info = @typeInfo(ZoneEnum).@"enum";
    const count = info.field_names.len;
    if (count == 0) @compileError("tui.widgets.FocusGroup requires a non-empty enum");

    return struct {
        index: usize = 0,

        const Self = @This();

        /// Returns the currently focused zone.
        pub fn current(self: Self) ZoneEnum {
            inline for (info.field_names, 0..) |name, i| {
                if (self.index == i) return @field(ZoneEnum, name);
            }
            return @field(ZoneEnum, info.field_names[0]);
        }

        /// Returns `true` if `zone` currently holds focus.
        pub fn is(self: Self, zone: ZoneEnum) bool {
            return self.current() == zone;
        }

        /// Sets focus directly to `zone`.
        pub fn set(self: *Self, zone: ZoneEnum) void {
            inline for (info.field_names, 0..) |name, i| {
                if (zone == @field(ZoneEnum, name)) {
                    self.index = i;
                    return;
                }
            }
        }

        /// Advances focus to the next zone in the ring.
        pub fn next(self: *Self) void {
            self.index = (self.index + 1) % count;
        }

        /// Moves focus to the previous zone in the ring.
        pub fn prev(self: *Self) void {
            self.index = if (self.index == 0) count - 1 else self.index - 1;
        }
    };
}

/// Transient single-line status banner (`info` / `warning` / `err`).
pub const Toast = struct {
    text: []const u8 = "",
    level: Level = .info,

    /// Visual severity tier.
    pub const Level = enum {
        info,
        success,
        warning,
        err,
    };

    /// Returns a 0-height hint when empty, or 1-row collapsible hint when active.
    pub fn measure(self: *const Toast, avail: layout.SizeLimits) layout.SizeHint {
        if (self.text.len == 0) return .{};
        return .{
            .min = .{ .w = @min(avail.max_w, 12), .h = 1 },
            .preferred = .{ .w = avail.max_w, .h = 1 },
            .max = .{ .w = avail.max_w, .h = 1 },
            .priority = 110,
            .collapsible = true,
        };
    }

    /// Renders the toast message onto row 0 of `surf`.
    pub fn render(self: *const Toast, surf: buffer.Surface, theme: style.Theme) void {
        if (self.text.len == 0 or surf.height() == 0) return;
        const st = switch (self.level) {
            .info => theme.info,
            .success => theme.success,
            .warning => theme.warning,
            .err => theme.err,
        };
        _ = surf.putText(1, 0, self.text, st);
    }
};

test {
    comptime {
        verifyWidget(Editor);
        verifyWidget(ScrollView);
        verifyWidget(SelectList);
        verifyWidget(StatusBar);
        verifyWidget(StackedBar);
        verifyWidget(squares.Squares);
        verifyWidget(squares.Film);
        verifyWidget(VuMeter);
        verifyWidget(Toast);
        verifyWidget(UsageModal);
        verifyWidget(ApprovalModal);
        verifyWidget(CommandPalette);
        verifyWidget(AgentInspector);
        verifyWidget(AttachmentPopover);
    }
    _ = editor;
    _ = scroll_view;
    _ = markdown;
    _ = syntax;
    _ = math;
    _ = math_font;
    _ = math_png;
    _ = select;
    _ = drawer;
    _ = dropdown;
    _ = films;
    _ = headline;
    _ = bars;
    _ = squares;
    _ = usage_modal;
    _ = agent_inspector;
    _ = attachments;
    _ = command_palette;
    _ = approval_modal;
    _ = passages;
    _ = flow;
    _ = face;
    _ = @import("ear.zig");
    _ = @import("cloud.zig");
    _ = horizon;
    _ = @import("film_kit.zig");
}

test "FocusGroup cycles cleanly across enum zones" {
    const Zone = enum { transcript, composer, sidebar };
    var fg: FocusGroup(Zone) = .{};
    try std.testing.expect(fg.is(.transcript));
    fg.next();
    try std.testing.expect(fg.is(.composer));
    fg.next();
    try std.testing.expect(fg.is(.sidebar));
    fg.next();
    try std.testing.expect(fg.is(.transcript));
    fg.prev();
    try std.testing.expect(fg.is(.sidebar));
}
