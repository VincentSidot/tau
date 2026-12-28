//! Mock-only headless tests for `tau chat` raw-mode TUI (`ChatTuiModel`):
//! `/slash` autocomplete, `Ctrl+V` PNG clipboard paste, cursor & mouse-hover
//! `AttachmentPopover` previews, long bracketed-paste collapsing & expansion,
//! inline Kitty images in the conversation feed, Markdown tables, and compact resize.

const std = @import("std");
const tui = @import("tui");
const chat = @import("chat.zig");
const chat_tui = @import("chat_tui.zig");

const Allocator = std.mem.Allocator;

fn mockPngClipboard(_: ?*anyopaque, gpa: Allocator, _: std.Io) tui.clipboard.ClipboardContent {
    const png = [_]u8{
        0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
        0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x02, 0x00, // 512
        0x00, 0x00, 0x01, 0x00, // 256
    };
    const dup = gpa.dupe(u8, &png) catch return .empty;
    return .{ .image_png = .{ .bytes = dup, .px_w = 512, .px_h = 256 } };
}

fn makeMockState(gpa: Allocator, io: std.Io, session_id: []const u8) !chat.ChatState {
    return .{
        .gpa = gpa,
        .io = io,
        .endpoint = .{ .unix = "/tmp/mock.sock" },
        .cwd = ".",
        .system = null,
        .persona = null,
        .model = null,
        .session_id = try gpa.dupe(u8, session_id),
        .branch = try gpa.dupe(u8, "main"),
    };
}

/// The whole screen as text, one line per row.
fn page(gpa: Allocator, harness: anytype) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (0..harness.screen.rows) |y| {
        const row = try harness.rowTextAlloc(@intCast(y));
        defer gpa.free(row);
        try out.appendSlice(gpa, row);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn expectOnPage(gpa: Allocator, harness: anytype, words: []const []const u8) !void {
    const text = try page(gpa, harness);
    defer gpa.free(text);
    for (words) |w| {
        if (std.mem.find(u8, text, w) != null) continue;
        // Shows the whole page next to the words it should hold.
        try std.testing.expectEqualStrings(w, text);
    }
}

fn expectNotOnPage(gpa: Allocator, harness: anytype, word: []const u8) !void {
    const text = try page(gpa, harness);
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, word) == null);
}

test "ChatTuiModel handles /slash autocomplete, Markdown tables, thoughts, and tiny resize" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = try makeMockState(gpa, io, "s-mock-chat");
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 90, 24, true);
    defer harness.deinit();
    harness.start();

    // 1. Typing `/th` opens fuzzy slash autocomplete popup; Tab completes `/thoughts`.
    _ = try harness.feedBytes("/th");
    try std.testing.expect(model.autocomplete_open);
    _ = try harness.feedBytes("\t\r");
    try std.testing.expect(state.show_thoughts);

    // 2. Submit a message and stream mock assistant thought + Markdown table + tool events.
    _ = try harness.feedBytes("hello tau\r");
    _ = try harness.send(.{ .custom = .{ .reasoning_delta = try gpa.dupe(u8, "planning step") } });
    _ = try harness.send(.{ .custom = .{ .tool_start = try .init(gpa, "c1", "read", "{\"path\":\"src/tui/root.zig\"}", .read) } });
    _ = try harness.send(.{ .custom = .{ .tool_end = .{ .call_id = try gpa.dupe(u8, "c1"), .output = try gpa.dupe(u8, "ok"), .exit_code = 0 } } });
    _ = try harness.send(.{ .custom = .{ .text_delta = try gpa.dupe(
        u8,
        "# Done\n| Module | Status |\n|---|---|\n| tui | ready |\n- [x] Built `src/tui`",
    ) } });
    _ = try harness.send(.{ .custom = .{ .turn_finished = false } });

    try expectOnPage(gpa, &harness, &.{ "Done", "planning step", "Read root.zig", "Module   Status" });

    // 3. Resize to ultra-compact 36x9 terminal: must degrade gracefully without panic!
    _ = try harness.send(.{ .resize = .{ .cols = 36, .rows = 9 } });
    try expectOnPage(gpa, &harness, &.{ "hello tau", "Say something" });
    _ = try harness.send(.{ .resize = .{ .cols = 20, .rows = 4 } });
    _ = try harness.send(.{ .resize = .{ .cols = 36, .rows = 9 } });

    // 4. Ctrl+C quits cleanly when idle.
    _ = try harness.feedBytes("\x03");
    try std.testing.expect(harness.should_quit);
}

test "ChatTuiModel supports Ctrl+V PNG paste, hover/cursor popovers, long-paste chip, and feed images" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = try makeMockState(gpa, io, "s-mock-clip");
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    model.editor.clipboard_provider = .{ .readFn = mockPngClipboard };

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 100, 28, true);
    defer harness.deinit();
    harness.start();

    // 1. Ctrl+V (`0x16`) pastes mock PNG -> `[Image #1]` chip inserted!
    _ = try harness.feedBytes("\x16");
    try std.testing.expect(std.mem.find(u8, model.editor.slice(), "[Image #1]") != null);

    // 2. Move cursor back onto `[Image #1]` -> Kitty preview popover (`p=9001`) renders above composer!
    const pop_frame = try harness.feedBytes("\x1b[D\x1b[D");
    try std.testing.expect(std.mem.find(u8, pop_frame, "a=p,i=1,p=9001") != null);
    // Re-rendering without change must emit 0 redundant Kitty placements.
    const dup_frame = try harness.render();
    try std.testing.expect(std.mem.find(u8, dup_frame, "a=p") == null);

    // 3. Move cursor away + paste a long bracketed paste -> collapses into `[Pasted text #1 +...]`!
    _ = try harness.feedBytes("\x1b[F"); // End
    _ = try harness.feedBytes("\x1b[200~line1\nline2\nline3\nline4\nline5\nline6\x1b[201~");
    try std.testing.expect(std.mem.find(u8, model.editor.slice(), "[Pasted text #1 +") != null);

    // 4. Hover mouse over `[Image #1]` hitbox while cursor is at end -> pops up `[Image #1]` Kitty preview!
    try std.testing.expect(model.editor.chip_hit_count >= 2);
    const img_hit = model.editor.chip_hits[0];
    const hover_frame = try harness.send(.{ .mouse = .{
        .kind = .move,
        .button = .none,
        .col = img_hit.rect.x + 1,
        .row = img_hit.rect.y,
    } });
    try std.testing.expect(std.mem.find(u8, hover_frame, "a=p,i=1,p=9001") != null);

    // 5. Submit (`Enter`): pasted text expands AND `[Image #1]` renders inline in the conversation feed!
    const submit_frame = try harness.feedBytes("\r");
    try std.testing.expect(model.entries.items.len >= 1);
    const user_entry = model.entries.items[0];
    try std.testing.expect(std.mem.find(u8, user_entry.text.items, "line1\nline2\nline3\nline4\nline5\nline6") != null);
    try std.testing.expectEqual(@as(usize, 1), user_entry.images.items.len);
    // Feed placement (`p=1`) emitted directly in ScrollView!
    try std.testing.expect(std.mem.find(u8, submit_frame, "a=p,i=1,p=1") != null);
}

test "ChatTuiModel renders inline and 2D display LaTeX math in assistant stream" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = try makeMockState(gpa, io, "s-mock-math");
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 90, 24, false);
    defer harness.deinit();
    harness.start();

    _ = try harness.feedBytes("show attention\r");
    _ = try harness.send(.{ .custom = .{ .text_delta = try gpa.dupe(
        u8,
        "By $E = mc^2$ and:\n$$\n\\frac{QK^T}{\\sqrt{d_k}}\n$$",
    ) } });
    _ = try harness.send(.{ .custom = .{ .turn_finished = false } });

    var found_inline = false;
    var found_bar = false;
    var found_sqrt = false;
    for (0..24) |y| {
        const line = try harness.rowTextAlloc(@intCast(y));
        defer gpa.free(line);
        if (std.mem.find(u8, line, "E = mc²") != null) found_inline = true;
        if (std.mem.find(u8, line, "─────") != null) found_bar = true;
        if (std.mem.find(u8, line, "╲╱") != null) found_sqrt = true;
    }
    try std.testing.expect(found_inline);
    try std.testing.expect(found_bar);
    try std.testing.expect(found_sqrt);
}

test "ChatTuiModel renders Kitty z=1 math PNG over copyable LaTeX, hover copy buttons, and Alt+M cycle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const ClipCapture = struct {
        gpa: Allocator,
        last_text: []u8 = &.{},
        last_png: []u8 = &.{},

        fn deinit(self: *@This()) void {
            if (self.last_text.len > 0) self.gpa.free(self.last_text);
            if (self.last_png.len > 0) self.gpa.free(self.last_png);
        }

        fn writeText(ctx: ?*anyopaque, _: std.Io, text: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.last_text.len > 0) self.gpa.free(self.last_text);
            self.last_text = self.gpa.dupe(u8, text) catch return false;
            return true;
        }

        fn writePng(ctx: ?*anyopaque, _: std.Io, png_bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.last_png.len > 0) self.gpa.free(self.last_png);
            self.last_png = self.gpa.dupe(u8, png_bytes) catch return false;
            return true;
        }
    };

    var clip: ClipCapture = .{ .gpa = gpa };
    defer clip.deinit();

    var state = try makeMockState(gpa, io, "s-mock-math-png");
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    model.math_cache.external = .disabled;
    model.editor.clipboard_provider = .{
        .ctx = &clip,
        .writeTextFn = ClipCapture.writeText,
        .writePngFn = ClipCapture.writePng,
    };

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 100, 28, true);
    defer harness.deinit();
    harness.start();

    // 1. Stream display formula -> Kitty PNG uploaded (`a=t,f=100`) and overlaid at `z=1`!
    _ = try harness.feedBytes("formula\r");
    const png_frame = try harness.send(.{ .custom = .{ .text_delta = try gpa.dupe(
        u8,
        "$$\n\\frac{QK^T}{\\sqrt{d_k}}\n$$",
    ) } });
    try std.testing.expect(std.mem.find(u8, png_frame, "a=t,f=100") != null);
    try std.testing.expect(std.mem.find(u8, png_frame, ",z=1") != null);
    _ = try harness.send(.{ .custom = .{ .turn_finished = false } });

    // Underlying cells beneath the z=1 PNG still contain the full copyable LaTeX source
    // (wrapped strictly inside the PNG column bounds so nothing leaks outside the image)!
    var joined_rows: std.ArrayList(u8) = .empty;
    defer joined_rows.deinit(gpa);
    for (0..28) |y| {
        const row = try harness.rowTextAlloc(@intCast(y));
        defer gpa.free(row);
        try joined_rows.appendSlice(gpa, std.mem.trim(u8, row, " "));
    }
    try std.testing.expect(std.mem.find(u8, joined_rows.items, "\\frac{QK^T}{\\sqrt{d_k}}") != null);

    // 2. Hover mouse over the math block -> the action row lights up!
    try std.testing.expect(model.scroll.math_hit_count >= 1);
    const hit = model.scroll.math_hits[0];
    _ = try harness.send(.{ .mouse = .{
        .kind = .move,
        .button = .none,
        .col = hit.btn_latex.x + 1,
        .row = hit.btn_latex.y,
    } });
    const footer_row = try harness.rowTextAlloc(hit.btn_latex.y);
    defer gpa.free(footer_row);
    try std.testing.expect(std.mem.find(u8, footer_row, "copy latex") != null);
    try std.testing.expect(std.mem.find(u8, footer_row, "copy picture") != null);
    try std.testing.expect(std.mem.find(u8, footer_row, "text") != null);

    // 3. Click `copy latex` -> emits OSC 52 AND writes exact LaTeX to clipboard provider!
    const copy_latex_frame = try harness.send(.{ .mouse = .{
        .kind = .press,
        .button = .left,
        .col = hit.btn_latex.x + 1,
        .row = hit.btn_latex.y,
    } });
    try std.testing.expect(std.mem.find(u8, copy_latex_frame, "\x1b]52;c;") != null);
    try std.testing.expectEqualStrings("\\frac{QK^T}{\\sqrt{d_k}}", clip.last_text);

    // 4. Click `copy picture` -> renders transparent high-DPI PNG and writes valid PNG to clipboard!
    _ = try harness.send(.{ .mouse = .{
        .kind = .press,
        .button = .left,
        .col = hit.btn_png.x + 1,
        .row = hit.btn_png.y,
    } });
    const info = try tui.graphics.parsePngInfo(clip.last_png);
    try std.testing.expect(info.width >= 40 and info.height >= 28);

    // 5. Press `Alt+M` (`\x1bm`) -> cycles `png_hd` -> `unicode_2d` -> `latex_raw` -> `png_hd`!
    _ = try harness.feedBytes("\x1bm");
    try std.testing.expectEqual(tui.widgets.math_png.MathRenderMode.unicode_2d, model.math_mode);
    var found_2d_bar = false;
    for (0..28) |y| {
        const row = try harness.rowTextAlloc(@intCast(y));
        defer gpa.free(row);
        if (std.mem.find(u8, row, "─────") != null) found_2d_bar = true;
    }
    try std.testing.expect(found_2d_bar);

    _ = try harness.feedBytes("\x1bm");
    try std.testing.expectEqual(tui.widgets.math_png.MathRenderMode.latex_raw, model.math_mode);
    _ = try harness.feedBytes("\x1bm");
    try std.testing.expectEqual(tui.widgets.math_png.MathRenderMode.png_hd, model.math_mode);

    // 6. Opening `/slash` autocomplete overlapping the math PNG must occlude the Kitty
    //    placement (`a=d,d=i`) so the PNG never draws on top of the popup menu, and
    //    closing with `Esc` re-uploads (`a=t,f=100`, defending against Ghostty 1.4 eviction)
    //    and restores the placement cleanly!
    _ = try harness.send(.{ .resize = .{ .cols = 100, .rows = 16 } });
    const popup_frame = try harness.feedBytes("/");
    try std.testing.expect(model.autocomplete_open);
    try std.testing.expect(std.mem.find(u8, popup_frame, "a=d,d=i") != null);
    const closed_frame = try harness.feedBytes("\x1b");
    try std.testing.expect(!model.autocomplete_open);
    try std.testing.expect(std.mem.find(u8, closed_frame, "a=t,f=100") != null);
    try std.testing.expect(std.mem.find(u8, closed_frame, ",z=1") != null);

    // 7. Scrolling while a math PNG remains visible must move it in-place with `a=p`
    //    and NEVER emit `a=d,d=i` first (which would make Ghostty evict the image).
    _ = try harness.send(.{ .resize = .{ .cols = 100, .rows = 18 } });
    _ = try harness.feedBytes("\x15more text\r");
    _ = try harness.send(.{ .custom = .{ .text_delta = try gpa.dupe(u8, "line1\n\nline2\n\nline3") } });
    _ = try harness.send(.{ .custom = .{ .turn_finished = false } });
    const scroll_frame = try harness.send(.{ .mouse = .{ .kind = .scroll, .button = .wheel_up, .col = 10, .row = 5 } });
    try std.testing.expect(std.mem.find(u8, scroll_frame, ",z=1") != null);
    try std.testing.expect(std.mem.find(u8, scroll_frame, "a=d,d=i") == null);
}

test "ChatTuiModel handles AZERTY Shift+: -> '/' without PUA glyphs and renders the state of the card" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = try makeMockState(gpa, io, "s-mock-azerty");
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 110, 24, true);
    defer harness.deinit();
    harness.start();

    // 1. AZERTY Shift press (`57441`), Shift+: (`58:47;2;47u` -> `/`), Shift release (`57441;2:3u`):
    //    editor must contain ONLY `/` (zero PUA replacement glyphs) and open `/slash` autocomplete!
    _ = try harness.feedBytes("\x1b[57441;2u\x1b[58:47;2;47u\x1b[57441;2:3u");
    try std.testing.expectEqualStrings("/", model.editor.slice());
    try std.testing.expect(model.autocomplete_open);

    // 2. Inject mock daemon telemetry + turn usage -> the first row names the model and the agents, the last one the room left.
    var snap: @import("chat_stream.zig").TelemetrySnapshot = .{
        .max_ctx = 128_000,
        .decode_tps = 64.5,
        .active_slots = 1,
        .running_tasks = 2,
        .upstream_ok = true,
    };
    snap.setModel("NemoChonk-Nano-95B");
    _ = try harness.send(.{ .custom = .{ .telemetry = snap } });
    _ = try harness.send(.{ .custom = .{ .turn_usage = .{
        .prompt_tokens = 4000,
        .completion_tokens = 200,
        .decode_tps = 64.5,
    } } });

    // Said on the page of a thread, not on its first screen.
    try model.pushSystem("said");
    _ = try harness.render();
    try expectOnPage(gpa, &harness, &.{ "NemoChonk-Nano-95B", "4.2k of 128k", "2 agents" });
}

test "ChatTuiModel /usage opens the figures of the session and of the card, and Esc closes them" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = try makeMockState(gpa, io, "s-mock-usage");
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 100, 26, false);
    defer harness.deinit();
    harness.start();

    var snap: @import("chat_stream.zig").TelemetrySnapshot = .{
        .max_ctx = 128_000,
        .kv_used_tokens = 5000,
        .kv_total_tokens = 128_000,
        .shared_prefix_pages = 8,
        .decode_tps = 72.4,
        .prefill_tps = 1850.0,
        .active_slots = 1,
        .max_slots = 4,
        .running_tasks = 2,
        .vram_used_mib = 19_200,
        .vram_total_mib = 24_576,
        .vram_ceiling_mib = 22_000,
        .moe_vram_mib = 11_000,
        .moe_host_mib = 12_000,
        .moe_resident_pct = 68.0,
        .moe_hit_rate = 0.92,
        .kv_vram_mib = 2_200,
        .ram_used_mib = 32_768,
        .ram_total_mib = 65_536,
        .upstream_ok = true,
    };
    snap.setModel("Qwen4-35B-A3B");
    snap.setMoePolicy("lru");
    _ = try harness.send(.{ .custom = .{ .telemetry = snap } });
    _ = try harness.send(.{ .custom = .{ .turn_usage = .{
        .prompt_tokens = 5000,
        .cached_tokens = 3500,
        .completion_tokens = 600,
        .steps = 3,
        .dt_ms = 1400,
        .decode_tps = 72.4,
        .is_final = true,
    } } });

    // Submit `/usage` -> the figures open above the line.
    _ = try harness.feedBytes("/usage\r");
    try std.testing.expect(model.usage_modal_open);
    try std.testing.expect(!model.usage_modal_rect.isEmpty());

    try expectOnPage(gpa, &harness, &.{ "Qwen4-35B-A3B", "1.5k new of 5.0k, 70% known already", "18.8 of 24.0 GB", "2 agents" });

    // Pressing `q` closes the modal cleanly without leaking into the editor!
    _ = try harness.feedBytes("q");
    try std.testing.expect(!model.usage_modal_open);
    try std.testing.expectEqualStrings("", model.editor.slice());

    // Prefix `/us` + Enter while streaming completes `/usage` and opens modal immediately!
    model.streaming = true;
    _ = try harness.feedBytes("/us\r");
    try std.testing.expect(model.usage_modal_open);
    _ = try harness.feedBytes("\x1b");
    try std.testing.expect(!model.usage_modal_open);
}

test "ChatTuiModel shows the agents beside or above the thread" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const protocol = @import("protocol");
    const chat_agents = @import("chat_agents.zig");

    var state = try makeMockState(gpa, io, "s-mock-agents");
    state.show_thoughts = true;
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;

    // 1. Wide terminal (130x26): side-by-side drawer!
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 130, 26, false);
    defer harness.deinit();
    harness.start();

    // Inject mock running sub-agent snapshot with live THINKING trace.
    var arena = std.heap.ArenaAllocator.init(gpa);
    const a = arena.allocator();
    const tasks = try a.alloc(protocol.TaskInfo, 1);
    const acts = try a.alloc([]const u8, 1);
    acts[0] = try a.dupe(u8, "read(src/llm/sse.zig)");
    tasks[0] = .{
        .id = try a.dupe(u8, "t-1"),
        .session_id = try a.dupe(u8, "s-mock-agents"),
        .goal = try a.dupe(u8, "Audit leaks in sse.zig"),
        .status = .running,
        .phase = .thinking,
        .reasoning_effort = try a.dupe(u8, "high"),
        .steps = 2,
        .max_steps = 8,
        .tool_calls_executed = 1,
        .elapsed_s = 11,
        .current_activity = try a.dupe(u8, "step 2/8 (high)"),
        .live_trace = try a.dupe(u8, "Inspecting ArenaAllocator reset path in sse.zig"),
        .recent_actions = acts,
    };
    _ = try harness.send(.{ .custom = .{ .tasks_snapshot = .{ .arena = arena, .tasks = tasks } } });

    // 2. Press `Alt+A` (`\x1ba`): opens side-by-side Agent Inspector right drawer (`panel_rect.x > 0`)!
    _ = try harness.feedBytes("\x1ba");
    try std.testing.expect(model.agents.open);
    const wide_split = model.agents.computeBodyRects(.{ .x = 0, .y = 2, .w = 130, .h = 20 });
    try std.testing.expect(wide_split.panel_rect.x > wide_split.chat_rect.x);
    try std.testing.expect(!wide_split.is_modal);
    try expectOnPage(gpa, &harness, &.{ "1 agent", "│", "Audit leaks in sse.zig", "step 2 of 8, thinks a lot", "Inspecting ArenaAllocator" });

    // 3. Resize to narrow terminal (90x24): inspector stacks cleanly ABOVE main chat (`panel_rect.y < chat_rect.y`)!
    _ = try harness.send(.{ .resize = .{ .cols = 90, .rows = 24 } });
    const narrow_split = model.agents.computeBodyRects(.{ .x = 0, .y = 2, .w = 90, .h = 18 });
    try std.testing.expectEqual(@as(u16, 2), narrow_split.panel_rect.y);
    try std.testing.expect(narrow_split.chat_rect.y > narrow_split.panel_rect.y);
    try std.testing.expect(!narrow_split.is_modal);

    // 4. Press `m` -> inline Steer prompt opens for `t-1`, type text + Enter -> submits steer cleanly!
    _ = try harness.feedBytes("mfocus on OOM\r");
    try std.testing.expect(!model.agents.steer_active);
    try std.testing.expect(std.mem.find(u8, model.toast_buf[0..model.toast_len], "hear it at its next step") != null);

    // 5. Press `Enter` -> Zoom full-screen, `Esc` -> unzoom, `Esc` -> close!
    _ = try harness.feedBytes("\r");
    try std.testing.expect(model.agents.zoomed);
    _ = try harness.feedBytes("\x1b");
    try std.testing.expect(!model.agents.zoomed and model.agents.open);
    _ = try harness.feedBytes("\x1b");
    try std.testing.expect(!model.agents.open);
    _ = chat_agents;
}

test "populateHistoryFromDetail restores active branch turns, thoughts, tools, and ignores other branches" {
    const gpa = std.testing.allocator;
    const protocol = @import("protocol");
    const chat_agents = @import("chat_agents.zig");
    const chat_stream = @import("chat_stream.zig");

    const tcs = [_]protocol.ToolCall{.{ .id = "c1", .name = "read", .arguments = "{\"path\":\"README.md\"}" }};
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n0", .parent = null, .kind = .system, .content = "sys prompt" },
        .{ .id = "n1", .parent = "n0", .kind = .user, .content = "hello resumed session" },
        .{ .id = "n2", .parent = "n1", .kind = .assistant, .reasoning = "checking readme", .tool_calls = &tcs },
        .{ .id = "n3", .parent = "n2", .kind = .tool, .tool_name = "read", .exit_code = 0, .content = "ok" },
        .{ .id = "n4", .parent = "n3", .kind = .assistant, .content = "Here is $E = mc^2$." },
        // Orphaned / alternate branch node must NOT appear on `main`!
        .{ .id = "n5", .parent = "n1", .kind = .assistant, .content = "other branch reply" },
    };
    const branches = [_]protocol.BranchRef{
        .{ .name = "main", .head = "n4" },
        .{ .name = "alt", .head = "n5" },
    };
    const detail: protocol.SessionDetailResponse = .{
        .summary = .{ .id = "s-resume", .cwd = ".", .model = "nemochonk", .head = "n4", .branch = "main", .node_count = 6, .created_ts = 0 },
        .branches = &branches,
        .nodes = &nodes,
    };

    var entries: std.ArrayList(chat_stream.ChatEntry) = .empty;
    defer {
        for (entries.items) |*e| e.deinit(gpa);
        entries.deinit(gpa);
    }
    try chat_agents.populateHistoryFromDetail(gpa, detail, "main", &entries);
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expectEqual(chat_stream.ChatEntry.Role.user, entries.items[0].role);
    try std.testing.expectEqualStrings("hello resumed session", entries.items[0].text.items);
    try std.testing.expectEqual(chat_stream.ChatEntry.Role.assistant, entries.items[1].role);
    try std.testing.expectEqual(@as(usize, 3), entries.items[1].blocks.items.len);
    try std.testing.expectEqual(chat_stream.EntryBlock.Kind.thought, entries.items[1].blocks.items[0].kind);
    try std.testing.expect(std.mem.find(u8, entries.items[1].blocks.items[0].body.items, "checking readme") != null);
    try std.testing.expectEqual(chat_stream.EntryBlock.Kind.tool, entries.items[1].blocks.items[1].kind);
    const call = entries.items[1].blocks.items[1].call.?;
    try std.testing.expectEqualStrings("read", call.name);
    try std.testing.expectEqual(@as(?i32, 0), call.exit_code);
    try std.testing.expectEqualStrings("ok", entries.items[1].blocks.items[1].body.items);
    try std.testing.expectEqual(chat_stream.EntryBlock.Kind.text, entries.items[1].blocks.items[2].kind);
    try std.testing.expectEqualStrings("Here is $E = mc^2$.", entries.items[1].blocks.items[2].body.items);
}

test "a thread starts with a sentence that is changed in place" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try makeMockState(gpa, io, "s-mock-start");
    defer state.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.render();
    try expectOnPage(gpa, &harness, &.{ "Start a thread", "uses every tool, asks first, thinks as much as needed", "keeps this thread.", "Write the first line" });

    // Tab goes from one to the next, up and down change it.
    _ = try harness.feedBytes("\t\x1b[B");
    try expectOnPage(gpa, &harness, &.{"[only reads files]"});
    try std.testing.expectEqualStrings("read", state.allowed_tools_csv.?);
    _ = try harness.feedBytes("\t\x1b[A\x1b[C\x1b[B\t\x1b[B");
    try std.testing.expectEqualStrings("disabled", model.sandbox_badge.guardSlice());
    try std.testing.expectEqualStrings("off", state.reasoning.?);
    try std.testing.expect(state.private);
    try expectOnPage(gpa, &harness, &.{ "never asks", "thinks not at all", "keeps nothing" });

    // The lists open under the line; the first words go to the page.
    _ = try harness.feedBytes("\x10");
    try expectOnPage(gpa, &harness, &.{ "Any command", "Start a thread", "Everything" });
    _ = try harness.feedBytes("\x1b");
    _ = try harness.feedBytes("hello\r");
    try expectNotOnPage(gpa, &harness, "Start a thread");
    try expectOnPage(gpa, &harness, &.{ "hello", "no guard" });
}

test "old threads are picked up from the start and found by a word" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const chat_sessions = @import("chat_sessions.zig");
    var state = try makeMockState(gpa, io, "s-mock-past");
    defer state.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 120, 34, false);
    defer harness.deinit();
    harness.start();
    const ribbon = [_]tui.widgets.drawer.Ribbon{ .{ .hue = .read, .cells = 4 }, .{ .hue = .run, .cells = 8 } };
    const items = [_]chat_sessions.Item{
        .{ .id = "s-1", .name = "Fans that hunt", .detail = "house", .ts = 1, .ribbon = &ribbon },
        .{ .id = "s-2", .name = "A slow build", .detail = "builder", .ts = 1 },
        .{ .id = "s-3", .name = "Notes on tides", .ts = 1 },
        .{ .id = "s-4", .name = "Bread, again", .ts = 1 },
    };
    _ = try harness.send(.{ .custom = .{ .sessions = .{ .arena = .init(gpa), .items = &items } } });
    try expectOnPage(gpa, &harness, &.{ "Pick up", "Fans that hunt", "▄▄▄▄", "Notes on tides", "1 more" });
    try expectNotOnPage(gpa, &harness, "Bread");
    _ = try harness.feedBytes("\x1b[B\x1b[B");
    try std.testing.expectEqual(1, model.picked.past);
    _ = try harness.feedBytes("\x18osl");
    try expectOnPage(gpa, &harness, &.{ "Sessions", "1 of 4", "A slow build", "enter opens it" });
    try expectNotOnPage(gpa, &harness, "Fans that hunt");
    _ = try harness.feedBytes("\x1b");
    try std.testing.expect(!model.sessions.open);
}

test "the first row says who decides and how much tau thinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var state = try makeMockState(gpa, io, "s-mock-effort");
    defer state.deinit();
    state.private = true;
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 120, 20, false);
    defer harness.deinit();
    harness.start();
    try model.pushSystem("said");
    _ = try harness.send(.{ .tick = 1 });
    // What is usual is not said; a private session always is.
    try expectOnPage(gpa, &harness, &.{ "New thread", "private", "no model" });

    // Shift+Tab goes through ask, auto, strict, off. The toast leaves first.
    const quiet = struct {
        fn wait(m: *chat_tui.ChatTuiModel) void {
            m.toast_len = 0;
        }
    };
    _ = try harness.feedBytes("\x1b[Z");
    quiet.wait(&model);
    _ = try harness.render();
    try expectOnPage(gpa, &harness, &.{"a judge decides"});
    _ = try harness.feedBytes("\x1b[Z\x1b[Z");
    quiet.wait(&model);
    _ = try harness.render();
    try expectOnPage(gpa, &harness, &.{"no guard"});

    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'r' }, .mods = .{ .alt = true } } });
    try expectOnPage(gpa, &harness, &.{"Thinks: low"});
    quiet.wait(&model);
    _ = try harness.send(.{ .resize = .{ .cols = 90, .rows = 20 } });
    try expectOnPage(gpa, &harness, &.{ "no guard", "low" });
}

test "while tau works a strip tells what it reads, does and writes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var state = try makeMockState(gpa, io, "s-mock-prefill");
    defer state.deinit();

    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 120, 20, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("Analyze this\r");
    model.streaming = true;
    _ = try harness.render();
    try expectOnPage(gpa, &harness, &.{ "SENT", "0:00", "Steer it, or wait", "esc stops it" });

    _ = try harness.send(.{ .custom = .{ .live_progress = .{
        .phase = .prefilling,
        .prefill_done = 12288,
        .prefill_total = 40419,
        .live_tps = 1097.14,
    } } });
    try expectOnPage(gpa, &harness, &.{ "READ", "12k of 40k, 1097 a second" });

    // The end of the reading and the first word both clear it.
    _ = try harness.send(.{ .custom = .{ .live_progress = .{ .phase = .decoding } } });
    try std.testing.expectEqual(@import("protocol").LivePhase.idle, model.agents.live_prefill.phase);
    _ = try harness.send(.{ .custom = .{ .tool_start = try .init(gpa, "c1", "bash", "{\"cmd\":\"make check\"}", .run) } });
    try expectOnPage(gpa, &harness, &.{ "RUN", "Running make check" });
    _ = try harness.send(.{ .custom = .{ .text_delta = try gpa.dupe(u8, "Hello world") } });
    try expectOnPage(gpa, &harness, &.{ "WRITE", "Hello world", "1 step" });
    try expectNotOnPage(gpa, &harness, "READ");

    // Once over, the line at the bottom says it is done, then nothing.
    _ = try harness.send(.{ .custom = .{ .turn_finished = false } });
    try expectNotOnPage(gpa, &harness, "WRITE");
    try std.testing.expectEqual(tui.widgets.horizon.State.done, model.lineState());
}

test "a drawing takes the place of its preview, and a lost picture says so" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const chat_pictures = @import("chat_pictures.zig");
    var state = try makeMockState(gpa, io, "s-mock-draw");
    defer state.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 80, 30, true);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("Draw it\r");
    model.streaming = true;

    var px: [16 * 8 * 3]u8 = @splat(120);
    const file = try @import("protocol").png.encodeRgb(gpa, .{ .width = 16, .height = 8, .pixels = &px });
    defer gpa.free(file);
    _ = try harness.send(.{ .custom = .{ .tool_start = try .init(gpa, "c1", "generate_image", "{}", .image) } });
    _ = try harness.send(.{ .custom = .{ .drawing = .{ .step = 3, .steps = 8 } } });
    try expectOnPage(gpa, &harness, &.{ "DRAW", "step 3 of 8" });
    for (0..2) |i| {
        const frame = try harness.send(.{ .custom = .{ .picture = .{
            .call_id = try gpa.dupe(u8, "c1"),
            .src = try gpa.dupe(u8, ""),
            .picture = try chat_pictures.Picture.fromFile(gpa, file),
        } } });
        try std.testing.expect(std.mem.find(u8, frame, if (i == 0) "a=p,i=20001" else "a=p,i=20002") != null);
        try std.testing.expectEqual(1, model.entries.items[1].images.items.len);
    }

    try model.entries.items[0].awaitImage(gpa, "media:a.webp");
    model.doc_version += 1;
    _ = try harness.render();
    try expectOnPage(gpa, &harness, &.{"A picture is on its way"});
    _ = try harness.send(.{ .custom = .{ .picture = .{ .call_id = try gpa.dupe(u8, ""), .src = try gpa.dupe(u8, "media:a.webp"), .picture = null } } });
    try expectOnPage(gpa, &harness, &.{"A picture that cannot be shown here"});
}

test "a permission is asked over the whole width, and the answer stays in the turn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const chat_perms = @import("chat_perms.zig");
    var state = try makeMockState(gpa, io, "s-mock-ask");
    defer state.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 80, 24, false);
    defer harness.deinit();
    harness.start();
    _ = try harness.feedBytes("Fetch it\r");
    model.streaming = true;
    const ask: chat_perms.ApprovalEvent = .{
        .approval_id = try gpa.dupe(u8, "apr-1"),
        .cmd = try gpa.dupe(u8, "curl example.org"),
        .needs = try gpa.dupe(u8, "net:example.org"),
        .reason = try gpa.dupe(u8, "to compare"),
        .judge_verdict = try gpa.dupe(u8, ""),
        .timeout_ms = 112_000,
    };
    _ = try harness.send(.{ .custom = .{ .approval_required = ask } });
    try expectOnPage(gpa, &harness, &.{ "Waiting for you", "Run this?", "refused by itself in 1:52", "curl example.org", "Allow once", "1 to 5, or arrows and enter", "esc refuses" });
    _ = try harness.feedBytes("4");
    _ = try harness.send(.{ .custom = .{ .approval_resolved = .{ .approval_id = try gpa.dupe(u8, "apr-1"), .decision = .refused, .why = try gpa.dupe(u8, "not today") } } });
    try expectOnPage(gpa, &harness, &.{ "You refused: not today", "Steer it, or wait" });

    // A turn that breaks says so in its place, and the line with it.
    _ = try harness.send(.{ .custom = .{ .turn_error = try gpa.dupe(u8, "The model left.") } });
    _ = try harness.send(.{ .custom = .{ .turn_finished = false } });
    try expectOnPage(gpa, &harness, &.{ "It stopped there", "The model left." });
    try std.testing.expectEqual(tui.widgets.horizon.State.failed, model.lineState());
}

test "ChatTuiModel supports Enter steer, inline /queue anywhere, Ctrl+X p promote, Ctrl+X s send-now, and Ctrl+Shift+P palette" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. `/queue` token stripped cleanly at start, middle, or end.
    const q1 = try chat_tui.extractQueueDirective(gpa, "/queue run tests");
    defer gpa.free(q1.cleaned);
    try std.testing.expect(q1.is_queue);
    try std.testing.expectEqualStrings("run tests", q1.cleaned);

    const q2 = try chat_tui.extractQueueDirective(gpa, "check logs /queue please");
    defer gpa.free(q2.cleaned);
    try std.testing.expect(q2.is_queue);
    try std.testing.expectEqualStrings("check logs please", q2.cleaned);

    var state = try makeMockState(gpa, io, "s-steer");
    defer state.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    model.streaming = true;

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 100, 24, false);
    defer harness.deinit();
    harness.start();

    // 2. While streaming, `/queue` anywhere puts message on queue instead of steering.
    try model.editor.setText(gpa, "next task /queue");
    _ = try harness.send(.{ .key = .{ .code = .enter } });
    try std.testing.expectEqual(@as(usize, 1), model.queued_messages.items.len);
    try std.testing.expectEqualStrings("next task", model.queued_messages.items[0].text);
    try std.testing.expect(model.pending_steer == null);

    // 3. `Ctrl+X` then `p` promotes queued item -> pending_steer.
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'x' }, .mods = .{ .ctrl = true } } });
    try std.testing.expect(model.leader_pending);
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'p' } } });
    try std.testing.expect(!model.leader_pending);
    try std.testing.expectEqual(@as(usize, 0), model.queued_messages.items.len);
    try std.testing.expect(model.pending_steer != null);
    try std.testing.expectEqualStrings("next task", model.pending_steer.?.text);

    // 4. `Ctrl+X` then `s` interrupts active turn and immediately launches the steered message.
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'x' }, .mods = .{ .ctrl = true } } });
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 's' } } });
    try std.testing.expect(model.pending_steer == null);
    try std.testing.expect(model.entries.items.len >= 1);
    try std.testing.expectEqualStrings("next task", model.entries.items[0].text.items);

    // 5. `Ctrl+P` (Ghostty-safe) opens every command with its key; `Alt+P` toggles too.
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'p' }, .mods = .{ .ctrl = true } } });
    try std.testing.expect(model.palette.open);
    try expectOnPage(gpa, &harness, &.{ "Everything", "ctrl+x s", "Any command" });
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'p' }, .mods = .{ .alt = true } } });
    try std.testing.expect(!model.palette.open);
}

test "ChatTuiModel executes !cmd inline shell escape and copies fenced output via Ctrl+X c (#37 #38)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var st = try makeMockState(gpa, io, "s-bang");
    defer st.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &st);
    defer model.deinit(io);
    model.enable_network = false;

    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 90, 24, false);
    defer harness.deinit();
    harness.start();

    // Typing `!` changes the sign before the words: this goes to the shell.
    _ = try harness.send(.{ .key = .{ .code = .{ .char = '!' } } });
    try expectOnPage(gpa, &harness, &.{"  $   !"});

    // Submit `!echo bang_line_1 && echo bang_line_2` -> executes locally and renders copyable code block.
    for ("echo bang_line_1 && echo bang_line_2") |c| {
        _ = try harness.send(.{ .key = .{ .code = .{ .char = c } } });
    }
    _ = try harness.send(.{ .key = .{ .code = .enter } });

    try std.testing.expectEqual(@as(usize, 1), model.entries.items.len);
    try std.testing.expectEqual(chat_tui.ChatEntry.Role.shell, model.entries.items[0].role);
    try std.testing.expect(std.mem.find(u8, model.entries.items[0].meta.items, "(exit=0)") != null);
    try std.testing.expect(model.scroll.latestCodeBlock() != null);
    try std.testing.expectEqualStrings("bang_line_1\nbang_line_2", model.scroll.latestCodeBlock().?);

    // `Ctrl+X c` copies the latest code block without touching the mouse (`#37`).
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'x' }, .mods = .{ .ctrl = true } } });
    _ = try harness.send(.{ .key = .{ .code = .{ .char = 'c' } } });
    try std.testing.expect(std.mem.find(u8, model.toast_buf[0..model.toast_len], "Copied, 2 lines") != null);
}

test "daemon-backed slash commands /tasks, /tree, /modes and non-2xx errors against real in-process daemon (#46)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const daemon = @import("daemon");
    const chat_stream = @import("chat_stream.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);
    const sock_path = try gpa.print("{s}/tau.sock", .{tmp_abs});
    defer gpa.free(sock_path);
    const sess_dir = try gpa.print("{s}/sessions", .{tmp_abs});
    defer gpa.free(sess_dir);

    var d = try daemon.Daemon.bind(gpa, io, .{
        .endpoint = .{ .unix = sock_path },
        .sessions_dir = sess_dir,
    });
    defer d.deinit();

    const sid = try d.engine.store.createSession(tmp_abs, "qwen4-35b-a3b", "System prompt");
    defer gpa.free(sid);
    const n2 = try d.engine.store.appendNode(sid, .{ .id = "", .kind = .user, .content = "Hello tree" });
    defer gpa.free(n2);

    const ServerCtx = struct {
        d: *daemon.Daemon,
        fn run(self: @This()) void {
            for (0..4) |_| _ = self.d.serveOne();
        }
    };
    const srv = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .d = &d }});
    defer srv.join();

    var st: chat.ChatState = .{
        .gpa = gpa,
        .io = io,
        .endpoint = .{ .unix = sock_path },
        .cwd = tmp_abs,
        .system = null,
        .persona = null,
        .model = null,
        .session_id = try gpa.dupe(u8, sid),
        .branch = try gpa.dupe(u8, "main"),
    };
    defer st.deinit();

    // 1. /tasks hits GET /tasks?session_id=... and returns formatted output (not 404).
    const tasks_out = try chat_stream.execDaemonSlash(gpa, io, &st, .tasks);
    defer if (tasks_out.system_body) |b| gpa.free(b);
    try std.testing.expect(tasks_out.toast_level != .err);
    try std.testing.expect(tasks_out.system_body != null);
    try std.testing.expect(std.mem.find(u8, tasks_out.system_body.?, "no background tasks") != null);

    // 2. /tree hits GET /sessions/:id and builds formatted branch + node tree with active branch marked.
    const tree_out = try chat_stream.execDaemonSlash(gpa, io, &st, .tree);
    defer if (tree_out.system_body) |b| gpa.free(b);
    try std.testing.expect(tree_out.toast_level != .err);
    try std.testing.expect(tree_out.system_body != null);
    try std.testing.expect(std.mem.find(u8, tree_out.system_body.?, "* main") != null);
    try std.testing.expect(std.mem.find(u8, tree_out.system_body.?, "Hello tree") != null);

    // 3. /modes succeeds cleanly against live daemon.
    const modes_out = try chat_stream.execDaemonSlash(gpa, io, &st, .{ .mode_cmd = null });
    defer if (modes_out.system_body) |b| gpa.free(b);
    try std.testing.expect(modes_out.toast_level != .err);

    // 4. Non-2xx response (missing session on /tree) is surfaced as an error, not a valid tree.
    try st.setSession("s-nonexistent", "main");
    const err_out = try chat_stream.execDaemonSlash(gpa, io, &st, .tree);
    defer if (err_out.system_body) |b| gpa.free(b);
    try std.testing.expectEqual(tui.widgets.Toast.Level.err, err_out.toast_level);
    try std.testing.expect(std.mem.find(u8, err_out.system_body.?, "error (404)") != null);
}

test "a film has the window the first time, then only empty rows, and a key ends it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const chat_films = @import("chat_films.zig");
    var state = try makeMockState(gpa, io, "s-mock-films");
    defer state.deinit();
    var model = chat_tui.ChatTuiModel.init(gpa, &state);
    defer model.deinit(io);
    model.enable_network = false;
    var harness = try tui.app.TestHarness(chat_tui.ChatTuiModel).init(gpa, io, &model, 100, 30, false);
    defer harness.deinit();
    harness.start();
    chat_films.play(&model, .opening);
    _ = try harness.send(.{ .tick = 1 });
    try std.testing.expect(model.films.isWhole());
    try expectNotOnPage(gpa, &harness, "Start a thread");
    // The key ends the film and is not lost.
    _ = try harness.feedBytes("h");
    try std.testing.expectEqualStrings("h", model.editor.slice());
    try expectOnPage(gpa, &harness, &.{"Start a thread"});

    // The second time it stays above the line, and never over words.
    _ = try harness.feedBytes("ello\r");
    model.last_key_ms = -100_000;
    chat_films.modelIn(&model, "Local-8B");
    _ = try harness.render();
    try std.testing.expect(model.films.isWhole());
    try expectNotOnPage(gpa, &harness, "hello");
    while (model.films.playing != null) _ = try harness.send(.{ .tick = 1 });
    chat_films.modelIn(&model, "Local-8B");
    for (0..22) |_| _ = try harness.send(.{ .tick = 1 });
    try expectOnPage(gpa, &harness, &.{ "hello", "LOCAL-8B  LOCAL-8B", "Say something" });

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
    try expectOnPage(gpa, &harness, &.{"Run this?"});

    // Less movement, no film.
    model.motion = .small;
    model.films.playing = null;
    chat_films.play(&model, .halt);
    try std.testing.expectEqual(null, model.films.playing);
}
