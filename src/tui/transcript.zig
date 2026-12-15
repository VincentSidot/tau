//! Shared `TranscriptItem` model and zero-steady-state-allocation `TuiRenderer`
//! used by both `tau voice` and `tau chat`.

const std = @import("std");
const ansi = @import("ansi.zig");
const term = @import("term.zig");

const Allocator = std.mem.Allocator;

/// One conversation item rendered in a scrollable transcript viewport.
pub const TranscriptItem = struct {
    role: Role,
    text: std.ArrayList(u8) = .empty,
    thoughts: std.ArrayList(u8) = .empty,
    tools_note: std.ArrayList(u8) = .empty,
    /// Optional UTF-8 byte offset where the user barged in (`null` = heard in full).
    cut_bytes: ?usize = null,
    /// Captured audio duration (ms) for user voice turns.
    voice_ms: u64 = 0,
    /// STT latency (ms) for user turns.
    stt_ms: ?u64 = null,
    /// True when a live desktop screenshot was attached to this user turn.
    has_screen: bool = false,
    /// Optional inline vocal mood label (e.g. `"neutral"`, `"frustrated"`, `"positive"`).
    mood_buf: [24]u8 = @splat(0),
    mood_len: usize = 0,
    /// Confidence in `[0..100]` for `mood_buf` (0 = unavailable).
    mood_pct: u8 = 0,
    /// True when `mood_buf` is a non-neutral cue injected into the LLM prompt.
    mood_active: bool = false,
    /// LLM time-to-first-token (ms) for assistant turns.
    ttft_ms: ?u64 = null,
    /// End-to-end time-to-first-audio (ms) for assistant turns.
    ttfa_ms: ?u64 = null,
    /// Time from LLM request start to first speakable chunk emitted by splitter (ms).
    first_chunk_ms: ?u64 = null,
    /// Byte length of chunk #0 sent to TTS.
    chunk0_bytes: usize = 0,
    /// Time chunk #0 waited in `tts_queue` before `ttsWorkerMain` dequeued it (ms).
    tts_queue_wait_ms: ?u64 = null,
    /// Time spent spawning `pw-cat --playback` on the critical path (ms).
    player_spawn_ms: ?u64 = null,
    /// Time from `POST /v1/audio/speech` send to first PCM byte received (ms).
    tts_http_first_byte_ms: ?u64 = null,
    /// Prompt tokens reported by `.turn_done`.
    prompt_tokens: u32 = 0,
    /// KV prefix cache hit tokens reported by `.turn_done`.
    cached_tokens: u32 = 0,
    /// Total PCM bytes streamed for this assistant turn.
    pcm_bytes: u64 = 0,

    /// Sender role of a transcript entry.
    pub const Role = enum {
        user,
        assistant,
        system,
    };

    /// Releases all owned text buffers.
    pub fn deinit(self: *TranscriptItem, gpa: Allocator) void {
        self.text.deinit(gpa);
        self.thoughts.deinit(gpa);
        self.tools_note.deinit(gpa);
    }
};

/// Persistent full-screen viewport renderer.
///
/// Reuses its output buffer, contiguous line byte pool, span table, and scratch
/// buffer across frames via `.clearRetainingCapacity()`, performing **0 steady-state
/// heap allocations** after warmup at 30–40 FPS.
pub const TuiRenderer = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    line_buf: std.ArrayList(u8) = .empty,
    line_spans: std.ArrayList(ansi.LineSpan) = .empty,
    scratch: std.ArrayList(u8) = .empty,
    last_version: u64 = 0,
    last_cols: u16 = 0,
    last_rows: u16 = 0,
    has_rendered: bool = false,

    /// Initializes an empty `TuiRenderer` backed by `gpa`.
    pub fn init(gpa: Allocator) TuiRenderer {
        return .{ .gpa = gpa };
    }

    /// Releases all retained frame buffers.
    pub fn deinit(self: *TuiRenderer) void {
        self.out.deinit(self.gpa);
        self.line_buf.deinit(self.gpa);
        self.line_spans.deinit(self.gpa);
        self.scratch.deinit(self.gpa);
    }

    /// Returns `true` when the frame version or viewport geometry has changed since
    /// the last rendered frame (allows idle ticks to skip rendering completely).
    pub fn isDirty(self: *const TuiRenderer, version: u64, cols: u16, rows: u16) bool {
        if (!self.has_rendered) return true;
        return self.last_version != version or self.last_cols != cols or self.last_rows != rows;
    }

    /// Records that `(version, cols, rows)` has been rendered.
    pub fn markRendered(self: *TuiRenderer, version: u64, cols: u16, rows: u16) void {
        self.has_rendered = true;
        self.last_version = version;
        self.last_cols = cols;
        self.last_rows = rows;
    }

    /// Renders a complete frame (header + scrollable wrapped transcript + footer)
    /// into `self.out` and returns the slice ready to write to `stdout`.
    pub fn renderFrameToSlice(
        self: *TuiRenderer,
        cols: u16,
        rows: u16,
        header_lines: usize,
        footer_lines: usize,
        header_bytes: []const u8,
        footer_bytes: []const u8,
        items: []const TranscriptItem,
        show_thoughts: bool,
        scroll_offset: usize,
    ) Allocator.Error![]const u8 {
        const inner_w: usize = if (cols > 4) cols - 4 else 20;
        const body_rows: usize = if (rows > header_lines + footer_lines) rows - header_lines - footer_lines else 4;

        self.out.clearRetainingCapacity();
        self.line_buf.clearRetainingCapacity();
        self.line_spans.clearRetainingCapacity();

        try self.out.ensureTotalCapacity(self.gpa, @as(usize, cols) * @as(usize, rows) * 2);

        try self.out.appendSlice(self.gpa, ansi.home_reset);
        try self.out.appendSlice(self.gpa, header_bytes);

        try self.layoutTranscript(items, inner_w, show_thoughts);

        const total_lines = self.line_spans.items.len;
        const max_scroll = if (total_lines > body_rows) total_lines - body_rows else 0;
        const clamped_scroll = @min(scroll_offset, max_scroll);
        const start_line = max_scroll - clamped_scroll;
        const end_line = @min(total_lines, start_line + body_rows);

        var rendered_rows: usize = 0;
        for (self.line_spans.items[start_line..end_line]) |span| {
            try self.out.appendSlice(self.gpa, span.slice(self.line_buf.items));
            try self.out.appendSlice(self.gpa, ansi.clear_eol ++ "\r\n");
            rendered_rows += 1;
        }
        while (rendered_rows < body_rows) : (rendered_rows += 1) {
            try self.out.appendSlice(self.gpa, ansi.clear_eol ++ "\r\n");
        }

        try self.out.appendSlice(self.gpa, footer_bytes);
        return self.out.items;
    }

    /// Renders a complete frame and writes it atomically to `stdout`.
    pub fn renderFrameToStdout(
        self: *TuiRenderer,
        cols: u16,
        rows: u16,
        header_lines: usize,
        footer_lines: usize,
        header_bytes: []const u8,
        footer_bytes: []const u8,
        items: []const TranscriptItem,
        show_thoughts: bool,
        scroll_offset: usize,
    ) Allocator.Error!void {
        const bytes = try self.renderFrameToSlice(
            cols,
            rows,
            header_lines,
            footer_lines,
            header_bytes,
            footer_bytes,
            items,
            show_thoughts,
            scroll_offset,
        );
        term.writeStdoutAll(bytes);
    }

    fn layoutTranscript(
        self: *TuiRenderer,
        items: []const TranscriptItem,
        inner_w: usize,
        show_thoughts: bool,
    ) Allocator.Error!void {
        for (items) |item| {
            switch (item.role) {
                .user => {
                    const hdr_start: u32 = @intCast(self.line_buf.items.len);
                    if (item.voice_ms > 0) {
                        const sec = @as(f64, @floatFromInt(item.voice_ms)) / 1000.0;
                        const eye = if (item.has_screen) " 👁" else "";
                        if (item.mood_len > 0 and item.mood_active) {
                            try self.line_buf.print(
                                self.gpa,
                                ansi.bold_blue ++ "you" ++ ansi.reset ++ " " ++ ansi.dim ++ "(voice {d:.1}s{s} · " ++ ansi.bold_yellow ++ "{s} {d}%" ++ ansi.reset_dim ++ ")" ++ ansi.reset,
                                .{ sec, eye, item.mood_buf[0..item.mood_len], item.mood_pct },
                            );
                        } else {
                            try self.line_buf.print(
                                self.gpa,
                                ansi.bold_blue ++ "you" ++ ansi.reset ++ " " ++ ansi.dim ++ "(voice {d:.1}s{s})" ++ ansi.reset,
                                .{ sec, eye },
                            );
                        }
                    } else if (item.has_screen) {
                        try self.line_buf.appendSlice(self.gpa, ansi.bold_blue ++ "you" ++ ansi.reset ++ " " ++ ansi.dim ++ "(👁)" ++ ansi.reset);
                    } else {
                        try self.line_buf.appendSlice(self.gpa, ansi.bold_blue ++ "you" ++ ansi.reset);
                    }
                    try self.line_spans.append(self.gpa, .{
                        .start = hdr_start,
                        .len = @intCast(self.line_buf.items.len - hdr_start),
                    });

                    try ansi.appendWrappedSpans(self.gpa, &self.line_buf, &self.line_spans, item.text.items, inner_w, "  ", "", "");
                    if (item.stt_ms) |ms| {
                        const stt_start: u32 = @intCast(self.line_buf.items.len);
                        if (item.mood_len > 0) {
                            try self.line_buf.print(
                                self.gpa,
                                "  " ++ ansi.dim ++ "stt {d} ms · mood:{s} ({d}%)" ++ ansi.reset,
                                .{ ms, item.mood_buf[0..item.mood_len], item.mood_pct },
                            );
                        } else {
                            try self.line_buf.print(self.gpa, "  " ++ ansi.dim ++ "stt {d} ms" ++ ansi.reset, .{ms});
                        }
                        try self.line_spans.append(self.gpa, .{
                            .start = stt_start,
                            .len = @intCast(self.line_buf.items.len - stt_start),
                        });
                    }
                    try ansi.pushSpanLine(self.gpa, &self.line_buf, &self.line_spans, "");
                },
                .assistant => {
                    try ansi.pushSpanLine(self.gpa, &self.line_buf, &self.line_spans, ansi.bold_green ++ "tau" ++ ansi.reset);
                    if (item.thoughts.items.len > 0) {
                        const th_start: u32 = @intCast(self.line_buf.items.len);
                        try self.line_buf.print(self.gpa, "  " ++ ansi.dim ++ "thoughts · {d} bytes" ++ ansi.reset, .{item.thoughts.items.len});
                        try self.line_spans.append(self.gpa, .{
                            .start = th_start,
                            .len = @intCast(self.line_buf.items.len - th_start),
                        });
                        if (show_thoughts) {
                            try ansi.appendWrappedSpans(self.gpa, &self.line_buf, &self.line_spans, item.thoughts.items, inner_w, "  ", ansi.dim_italic, ansi.reset);
                        }
                    }
                    if (item.tools_note.items.len > 0) {
                        try ansi.appendWrappedSpans(self.gpa, &self.line_buf, &self.line_spans, item.tools_note.items, inner_w, "  ", ansi.yellow, ansi.reset);
                    }
                    if (item.cut_bytes) |cut| {
                        const safe_cut = @min(cut, item.text.items.len);
                        self.scratch.clearRetainingCapacity();
                        try self.scratch.appendSlice(self.gpa, item.text.items[0..safe_cut]);
                        try self.scratch.appendSlice(self.gpa, " " ++ ansi.bold_yellow ++ "✂" ++ ansi.reset ++ ansi.dim_strike);
                        try self.scratch.appendSlice(self.gpa, item.text.items[safe_cut..]);
                        try self.scratch.appendSlice(self.gpa, ansi.reset);
                        try ansi.appendWrappedSpans(self.gpa, &self.line_buf, &self.line_spans, self.scratch.items, inner_w + 24, "  ", "", "");
                    } else if (item.text.items.len > 0) {
                        try ansi.appendWrappedSpans(self.gpa, &self.line_buf, &self.line_spans, item.text.items, inner_w, "  ", "", "");
                    }
                    if (item.ttft_ms != null or item.ttfa_ms != null) {
                        const t_start: u32 = @intCast(self.line_buf.items.len);
                        try self.line_buf.appendSlice(self.gpa, "  " ++ ansi.dim);
                        if (item.ttft_ms) |ttft| try self.line_buf.print(self.gpa, "ttft {d} ms", .{ttft});
                        if (item.ttft_ms != null and item.ttfa_ms != null) try self.line_buf.appendSlice(self.gpa, " · ");
                        if (item.ttfa_ms) |ttfa| try self.line_buf.print(self.gpa, "ttfa {d} ms", .{ttfa});
                        try self.line_buf.appendSlice(self.gpa, ansi.reset);
                        try self.line_spans.append(self.gpa, .{
                            .start = t_start,
                            .len = @intCast(self.line_buf.items.len - t_start),
                        });
                    }
                    try ansi.pushSpanLine(self.gpa, &self.line_buf, &self.line_spans, "");
                },
                .system => {
                    try ansi.appendWrappedSpans(self.gpa, &self.line_buf, &self.line_spans, item.text.items, inner_w, "  ", ansi.yellow, ansi.reset);
                    try ansi.pushSpanLine(self.gpa, &self.line_buf, &self.line_spans, "");
                },
            }
        }
    }
};

// ---- Unit tests ------------------------------------------------------------

const CountingAllocator = struct {
    backing: Allocator,
    alloc_calls: usize = 0,
    resize_calls: usize = 0,
    remap_calls: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.alloc_calls += 1;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resize_calls += 1;
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remap_calls += 1;
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "TuiRenderer performs zero steady-state heap allocations after warmup" {
    const gpa = std.testing.allocator;

    var items = [_]TranscriptItem{
        .{ .role = .user, .voice_ms = 1400, .stt_ms = 142, .has_screen = true },
        .{ .role = .assistant, .ttft_ms = 85, .ttfa_ms = 210, .cut_bytes = 12 },
        .{ .role = .system },
    };
    defer for (&items) |*it| it.deinit(gpa);
    try items[0].text.appendSlice(gpa, "Can you inspect the voice VAD gate threshold in the repository?");
    try items[1].thoughts.appendSlice(gpa, "Checking src/voice/audio.zig for ContinuousRing parameters.");
    try items[1].tools_note.appendSlice(gpa, "⚡ delegate_async");
    try items[1].text.appendSlice(gpa, "Sure thing, I found the exact constant right inside audio.zig.");
    try items[2].text.appendSlice(gpa, "[task t-1 done] verified");

    var counter: CountingAllocator = .{ .backing = gpa };
    var renderer = TuiRenderer.init(counter.allocator());
    defer renderer.deinit();

    // Frame 1: warmup allocates backing buffers.
    const f1 = try renderer.renderFrameToSlice(100, 30, 4, 2, "HEADER\r\n", "FOOTER", &items, true, 0);
    try std.testing.expect(std.mem.find(u8, f1, "Sure thing,") != null);
    try std.testing.expect(std.mem.find(u8, f1, "✂") != null);

    // Reset counters and render 40 subsequent frames: must incur 0 heap allocations.
    counter.alloc_calls = 0;
    counter.resize_calls = 0;
    counter.remap_calls = 0;

    for (0..40) |tick| {
        const scroll: usize = tick % 3;
        const show_th = (tick % 2) == 0;
        const frame = try renderer.renderFrameToSlice(100, 30, 4, 2, "HEADER\r\n", "FOOTER", &items, show_th, scroll);
        try std.testing.expect(frame.len > 0);
    }

    try std.testing.expectEqual(@as(usize, 0), counter.alloc_calls);
    try std.testing.expectEqual(@as(usize, 0), counter.resize_calls);
    try std.testing.expectEqual(@as(usize, 0), counter.remap_calls);
}
