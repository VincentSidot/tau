//! Hybrid pure-Zig + optional external (`typst` / `latex+dvipng`) LaTeX-to-PNG
//! math renderer and bounded LRU cache for Kitty Graphics terminals.
//!
//! - **Zero required dependencies**: delegates to `math_pixel.zig` + `math_font.zig`
//!   for instant (`< 1 ms`) anti-aliased 2D TeX PNGs.
//! - **Optional external upgrade**: when `typst` or `latex`+`dvipng` is found on
//!   `$PATH` (or injected via `ExternalProvider` in mock tests), automatically
//!   upgrades to publication-grade PNG output with transparent fallback to pure-Zig.

const std = @import("std");
const builtin = @import("builtin");
const buffer = @import("../buffer.zig");
const clipboard = @import("../clipboard.zig");
const graphics = @import("../graphics.zig");
const font = @import("math_font.zig");
const pixel = @import("math_pixel.zig");

const Allocator = std.mem.Allocator;

/// Re-exported visual style configuration for math PNG rasterization.
pub const RenderStyle = pixel.RenderStyle;
/// Re-exported pure-Zig rasterization result.
pub const PureZigPng = pixel.PureZigPng;
/// Re-exported zero-dependency pure-Zig math-to-PNG renderer.
pub const renderPureZigPngAlloc = pixel.renderPureZigPngAlloc;

/// Active display mode for math blocks (`Alt+M` cycles through these).
pub const MathRenderMode = enum {
    /// Crisp PNG image overlay (`z=1` over hidden copyable LaTeX cells) when Kitty Graphics is active.
    png_hd,
    /// Pure-Zig 2D Unicode box-drawn math (`math.zig`).
    unicode_2d,
    /// Raw LaTeX source text (directly selectable character-by-character).
    latex_raw,

    /// Advances to the next mode in the cycle (`png_hd -> unicode_2d -> latex_raw -> png_hd`).
    pub fn next(self: MathRenderMode) MathRenderMode {
        return switch (self) {
            .png_hd => .unicode_2d,
            .unicode_2d => .latex_raw,
            .latex_raw => .png_hd,
        };
    }

    /// Short status-bar badge label.
    pub fn label(self: MathRenderMode) []const u8 {
        return switch (self) {
            .png_hd => "math:PNG",
            .unicode_2d => "math:2D",
            .latex_raw => "math:raw",
        };
    }
};

/// Which PNG generation backend produced a cached math image.
pub const BackendUsed = enum {
    pure_zig,
    external_typst,
    external_latex,
};

/// Backend selection policy for `MathPngCache`.
pub const BackendPreference = enum {
    /// Prefer detected external renderer (`typst` / `latex+dvipng`), fallback to pure-Zig.
    auto,
    /// Always use the zero-dependency pure-Zig vector rasterizer.
    pure_zig,
};

/// Result returned by an external PNG renderer hook (`typst` / `latex+dvipng` / mock).
pub const ExternalResult = struct {
    png_bytes: []u8,
    px_w: u32,
    px_h: u32,
    backend: BackendUsed,
};

/// Pluggable external math-to-PNG provider (supports mock injection in tests).
pub const ExternalProvider = struct {
    ctx: ?*anyopaque = null,
    renderFn: *const fn (
        ctx: ?*anyopaque,
        gpa: Allocator,
        io: std.Io,
        latex: []const u8,
        st: RenderStyle,
    ) ?ExternalResult = defaultExternalRender,

    /// Default provider that auto-detects `typst` or `latex`+`dvipng` on `$PATH`.
    pub const system: ExternalProvider = .{};

    /// Disabled provider (always uses pure-Zig without probing host binaries).
    pub const disabled: ExternalProvider = .{ .renderFn = noopExternalRender };
};

/// Cached PNG artifact ready for Kitty upload or clipboard export.
pub const CachedMath = struct {
    occupied: bool = false,
    hash: u64 = 0,
    png_bytes: []u8 = &.{},
    px_w: u32 = 0,
    px_h: u32 = 0,
    image_id: u32 = 0,
    uploaded: bool = false,
    backend: BackendUsed = .pure_zig,
    last_used: u64 = 0,
};

/// Result of acquiring a cached math PNG entry.
pub const AcquireResult = struct {
    entry: *CachedMath,
    /// Non-null when an older Kitty image was evicted from the LRU ring.
    evicted_image_id: ?u32 = null,
};

/// Fixed-capacity per-block display mode overrides (clicking `[Unicode]` on one equation).
pub const BlockModeOverrides = struct {
    /// Maximum number of per-block display mode overrides retained concurrently.
    pub const max_overrides: usize = 32;

    const Slot = struct {
        used: bool = false,
        hash: u64 = 0,
        mode: MathRenderMode = .png_hd,
    };

    slots: [max_overrides]Slot = @splat(.{}),
    cursor: usize = 0,

    /// Returns the effective mode for `block_hash`, falling back to `default_mode`.
    pub fn resolve(self: *const BlockModeOverrides, block_hash: u64, default_mode: MathRenderMode) MathRenderMode {
        for (self.slots) |s| {
            if (s.used and s.hash == block_hash) return s.mode;
        }
        return default_mode;
    }

    /// Cycles the mode override for `block_hash` starting from `default_mode`.
    pub fn cycle(self: *BlockModeOverrides, block_hash: u64, default_mode: MathRenderMode) MathRenderMode {
        for (&self.slots) |*s| {
            if (s.used and s.hash == block_hash) {
                s.mode = s.mode.next();
                return s.mode;
            }
        }
        const next_m = default_mode.next();
        self.slots[self.cursor] = .{ .used = true, .hash = block_hash, .mode = next_m };
        self.cursor = (self.cursor + 1) % max_overrides;
        return next_m;
    }

    /// Clears all per-block overrides (e.g. when the user presses global `Alt+M`).
    pub fn clear(self: *BlockModeOverrides) void {
        self.slots = @splat(.{});
        self.cursor = 0;
    }
};

/// Bounded LRU cache of rendered math PNGs with dedicated Kitty `image_id` namespace (`>= 10000`).
pub const MathPngCache = struct {
    /// Maximum number of rendered math PNGs kept in the LRU cache.
    pub const max_entries: usize = 32;
    /// Starting Kitty `image_id` reserved for math PNG placements (avoids colliding with user images).
    pub const first_kitty_image_id: u32 = 10_000;

    entries: [max_entries]CachedMath = @splat(.{}),
    pending_evictions: [8]u32 = @splat(0),
    pending_eviction_count: u8 = 0,
    next_id: u32 = first_kitty_image_id,
    clock: u64 = 0,
    preference: BackendPreference = .auto,
    external: ExternalProvider = .system,
    detected_tool: DetectedTool = .unknown,
    overrides: BlockModeOverrides = .{},

    /// Releases all cached PNG buffers.
    pub fn deinit(self: *MathPngCache, gpa: Allocator) void {
        for (&self.entries) |*e| {
            if (e.occupied and e.png_bytes.len > 0) {
                gpa.free(e.png_bytes);
            }
            e.* = .{};
        }
    }

    /// Resets upload flags so cached PNGs are re-uploaded after terminal reconnect/resize.
    pub fn invalidateUploads(self: *MathPngCache) void {
        for (&self.entries) |*e| {
            if (e.occupied) e.uploaded = false;
        }
    }

    /// Marks specific Kitty `image_id`s as needing re-upload if they reappear in viewport
    /// (defends against emulators like Ghostty freeing image data when its last placement vanishes).
    pub fn markVanished(self: *MathPngCache, vanished_ids: []const u32) void {
        for (vanished_ids) |vid| {
            for (&self.entries) |*e| {
                if (e.occupied and e.image_id == vid) e.uploaded = false;
            }
        }
    }

    /// The terminal was cleared: it has none of them any more.
    pub fn forgetUploads(self: *MathPngCache) void {
        for (&self.entries) |*e| e.uploaded = false;
    }

    /// Queues Kitty image deletions and direct PNG uploads onto `screen` for any
    /// newly rasterized or evicted math entries (0 work when cache is warm).
    pub fn flushUploads(self: *MathPngCache, screen: *buffer.Screen) Allocator.Error!void {
        if (!screen.kitty_graphics) {
            self.pending_eviction_count = 0;
            return;
        }
        for (self.pending_evictions[0..self.pending_eviction_count]) |ev_id| {
            try screen.queueImageDelete(ev_id);
        }
        self.pending_eviction_count = 0;
        for (&self.entries) |*e| {
            if (e.occupied and !e.uploaded and e.png_bytes.len > 0 and screen.hasBackPlacementForImage(e.image_id)) {
                try screen.queueImageUploadDirect(e.image_id, .png, e.px_w, e.px_h, e.png_bytes);
                e.uploaded = true;
            }
        }
    }

    /// Returns an existing cached PNG or renders a new one (external if available, else pure-Zig).
    pub fn acquire(
        self: *MathPngCache,
        gpa: Allocator,
        io: std.Io,
        latex: []const u8,
        st: RenderStyle,
    ) font.PngEncodeError!AcquireResult {
        self.clock += 1;
        const key = st.cacheKey(latex);

        for (&self.entries) |*e| {
            if (e.occupied and e.hash == key) {
                e.last_used = self.clock;
                return .{ .entry = e };
            }
        }

        var png_bytes: []u8 = undefined;
        var px_w: u32 = 0;
        var px_h: u32 = 0;
        var backend: BackendUsed = .pure_zig;

        var used_ext = false;
        if (self.preference == .auto) {
            if (self.tryExternal(gpa, io, latex, st)) |ext| {
                png_bytes = ext.png_bytes;
                px_w = ext.px_w;
                px_h = ext.px_h;
                backend = ext.backend;
                used_ext = true;
            }
        }
        if (!used_ext) {
            const rendered = try pixel.renderPureZigPngAlloc(gpa, latex, st);
            png_bytes = rendered.png_bytes;
            px_w = rendered.px_w;
            px_h = rendered.px_h;
            backend = .pure_zig;
        }
        errdefer gpa.free(png_bytes);

        var target_idx: usize = 0;
        var oldest_ts: u64 = std.math.maxInt(u64);
        var found_free = false;
        for (self.entries, 0..) |e, i| {
            if (!e.occupied) {
                target_idx = i;
                found_free = true;
                break;
            }
            if (e.last_used < oldest_ts) {
                oldest_ts = e.last_used;
                target_idx = i;
            }
        }

        var evicted: ?u32 = null;
        if (!found_free and self.entries[target_idx].occupied) {
            evicted = self.entries[target_idx].image_id;
            if (self.pending_eviction_count < self.pending_evictions.len) {
                self.pending_evictions[self.pending_eviction_count] = self.entries[target_idx].image_id;
                self.pending_eviction_count += 1;
            }
            if (self.entries[target_idx].png_bytes.len > 0) {
                gpa.free(self.entries[target_idx].png_bytes);
            }
        }

        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id < first_kitty_image_id) self.next_id = first_kitty_image_id;

        self.entries[target_idx] = .{
            .occupied = true,
            .hash = key,
            .png_bytes = png_bytes,
            .px_w = px_w,
            .px_h = px_h,
            .image_id = id,
            .uploaded = false,
            .backend = backend,
            .last_used = self.clock,
        };
        return .{ .entry = &self.entries[target_idx], .evicted_image_id = evicted };
    }

    /// Renders a fresh **transparent** high-DPI PNG suitable for clipboard copy into external apps.
    pub fn renderTransparentPngAlloc(
        self: *MathPngCache,
        gpa: Allocator,
        io: std.Io,
        latex: []const u8,
    ) font.PngEncodeError![]u8 {
        const st: RenderStyle = .{
            .bg = font.Rgba.transparent,
            .fg = font.Rgba.ink_light,
            .accent = font.Rgba.accent_cyan,
            .base_font_px = 32.0,
            .transparent = true,
            .draw_left_bar = false,
        };
        if (self.preference == .auto) {
            if (self.tryExternal(gpa, io, latex, st)) |ext| {
                return ext.png_bytes;
            }
        }
        const res = try pixel.renderPureZigPngAlloc(gpa, latex, st);
        return res.png_bytes;
    }

    fn tryExternal(self: *MathPngCache, gpa: Allocator, io: std.Io, latex: []const u8, st: RenderStyle) ?ExternalResult {
        if (self.external.renderFn != defaultExternalRender) {
            return self.external.renderFn(self.external.ctx, gpa, io, latex, st);
        }
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return null;
        if (latex.len == 0 or latex.len > 4096) return null;
        if (self.detected_tool == .unknown) {
            self.detected_tool = probeExternalTools(io);
        }
        return switch (self.detected_tool) {
            .typst => tryRenderTypst(gpa, io, latex, st),
            .latex_dvipng => tryRenderLatexDvipng(gpa, io, latex, st),
            .unknown, .none => null,
        };
    }
};

// ---- Optional external tool upgrade (`typst` / `latex+dvipng`) -------------

const DetectedTool = enum(u8) { unknown, none, typst, latex_dvipng };

fn noopExternalRender(_: ?*anyopaque, _: Allocator, _: std.Io, _: []const u8, _: RenderStyle) ?ExternalResult {
    return null;
}

fn defaultExternalRender(_: ?*anyopaque, gpa: Allocator, io: std.Io, latex: []const u8, st: RenderStyle) ?ExternalResult {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return null;
    if (latex.len == 0 or latex.len > 4096) return null;
    return switch (probeExternalTools(io)) {
        .typst => tryRenderTypst(gpa, io, latex, st),
        .latex_dvipng => tryRenderLatexDvipng(gpa, io, latex, st),
        .unknown, .none => null,
    };
}

fn probeExternalTools(io: std.Io) DetectedTool {
    if (clipboard.executableInPath(io, "typst")) return .typst;
    if (clipboard.executableInPath(io, "latex") and clipboard.executableInPath(io, "dvipng")) {
        return .latex_dvipng;
    }
    return .none;
}

fn tryRenderTypst(gpa: Allocator, io: std.Io, latex: []const u8, st: RenderStyle) ?ExternalResult {
    if (std.mem.find(u8, latex, "\\begin{") != null) return null;
    var typ_src: std.ArrayList(u8) = .empty;
    defer typ_src.deinit(gpa);

    if (st.transparent) {
        typ_src.print(gpa, "#set page(width: auto, height: auto, margin: 6pt, fill: none)\n", .{}) catch return null;
    } else {
        typ_src.print(gpa, "#set page(width: auto, height: auto, margin: 8pt, fill: rgb({d},{d},{d}))\n", .{
            st.bg.r, st.bg.g, st.bg.b,
        }) catch return null;
    }
    typ_src.print(gpa, "#set text(size: 16pt, fill: rgb({d},{d},{d}))\n$ ", .{
        st.fg.r, st.fg.g, st.fg.b,
    }) catch return null;
    appendLatexToTypst(gpa, &typ_src, latex) catch return null;
    typ_src.appendSlice(gpa, " $\n") catch return null;

    var out_path_buf: [64]u8 = undefined;
    const out_path = std.mem.print(&out_path_buf, "/tmp/tau-math-{x}.png", .{st.cacheKey(latex)}) catch return null;

    var child = std.process.spawn(io, .{
        .argv = &.{ "typst", "compile", "-", out_path, "--format", "png", "--ppi", "192" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return null;
    if (child.stdin) |stdin_f| {
        stdin_f.writeStreamingAll(io, typ_src.items) catch {
            stdin_f.close(io);
            _ = child.wait(io) catch return null;
            return null;
        };
        stdin_f.close(io);
        child.stdin = null;
    }
    const term = child.wait(io) catch return null;
    const ok = switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return null;
    return readAndDeletePng(gpa, io, out_path, .external_typst);
}

fn tryRenderLatexDvipng(gpa: Allocator, io: std.Io, latex: []const u8, st: RenderStyle) ?ExternalResult {
    const key = st.cacheKey(latex);
    var tex_path_buf: [64]u8 = undefined;
    var dvi_path_buf: [64]u8 = undefined;
    var png_path_buf: [64]u8 = undefined;
    const tex_path = std.mem.print(&tex_path_buf, "/tmp/tau-math-{x}.tex", .{key}) catch return null;
    const dvi_path = std.mem.print(&dvi_path_buf, "/tmp/tau-math-{x}.dvi", .{key}) catch return null;
    const png_path = std.mem.print(&png_path_buf, "/tmp/tau-math-{x}.png", .{key}) catch return null;

    var tex_doc: std.ArrayList(u8) = .empty;
    defer tex_doc.deinit(gpa);
    tex_doc.print(
        gpa,
        "\\documentclass[12pt]{{article}}\\usepackage{{amsmath,amssymb}}\\pagestyle{{empty}}\\begin{{document}}\\[{s}\\]\\end{{document}}\n",
        .{latex},
    ) catch return null;

    const tf = std.Io.Dir.createFileAbsolute(io, tex_path, .{ .truncate = true }) catch return null;
    tf.writeStreamingAll(io, tex_doc.items) catch {
        tf.close(io);
        return null;
    };
    tf.close(io);
    defer std.Io.Dir.deleteFileAbsolute(io, tex_path) catch |err| {
        std.log.scoped(.tui).debug("math tex cleanup ignored: {t}", .{err});
    };

    if (!runQuiet(io, &.{ "latex", "-interaction=nonstopmode", "-output-directory=/tmp", tex_path })) return null;
    defer std.Io.Dir.deleteFileAbsolute(io, dvi_path) catch |err| {
        std.log.scoped(.tui).debug("math dvi cleanup ignored: {t}", .{err});
    };

    var bg_arg_buf: [48]u8 = undefined;
    var fg_arg_buf: [48]u8 = undefined;
    const bg_arg = if (st.transparent)
        "Transparent"
    else
        std.mem.print(&bg_arg_buf, "rgb {d:.3} {d:.3} {d:.3}", .{
            @as(f32, @floatFromInt(st.bg.r)) / 255.0,
            @as(f32, @floatFromInt(st.bg.g)) / 255.0,
            @as(f32, @floatFromInt(st.bg.b)) / 255.0,
        }) catch "Transparent";
    const fg_arg = std.mem.print(&fg_arg_buf, "rgb {d:.3} {d:.3} {d:.3}", .{
        @as(f32, @floatFromInt(st.fg.r)) / 255.0,
        @as(f32, @floatFromInt(st.fg.g)) / 255.0,
        @as(f32, @floatFromInt(st.fg.b)) / 255.0,
    }) catch "rgb 0.93 0.94 0.97";

    if (!runQuiet(io, &.{ "dvipng", "-D", "192", "-T", "tight", "-bg", bg_arg, "-fg", fg_arg, "-o", png_path, dvi_path })) {
        return null;
    }
    return readAndDeletePng(gpa, io, png_path, .external_latex);
}

fn runQuiet(io: std.Io, argv: []const []const u8) bool {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
}

fn readAndDeletePng(gpa: Allocator, io: std.Io, abs_path: []const u8, backend: BackendUsed) ?ExternalResult {
    defer std.Io.Dir.deleteFileAbsolute(io, abs_path) catch |err| {
        std.log.scoped(.tui).debug("math png cleanup ignored: {t}", .{err});
    };
    const f = std.Io.Dir.openFileAbsolute(io, abs_path, .{}) catch return null;
    defer f.close(io);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (buf.items.len < 4 * 1024 * 1024) {
        const n = f.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) break;
        buf.appendSlice(gpa, chunk[0..n]) catch return null;
    }
    const info = graphics.parsePngInfo(buf.items) catch {
        buf.deinit(gpa);
        return null;
    };
    const owned = buf.toOwnedSlice(gpa) catch return null;
    return .{ .png_bytes = owned, .px_w = info.width, .px_h = info.height, .backend = backend };
}

fn appendLatexToTypst(gpa: Allocator, out: *std.ArrayList(u8), latex: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < latex.len) {
        if (std.mem.startsWith(u8, latex[i..], "\\frac")) {
            i += 5;
            const n = pixel.readLatexArg(latex, &i);
            const d = pixel.readLatexArg(latex, &i);
            try out.append(gpa, '(');
            try appendLatexToTypst(gpa, out, n);
            try out.appendSlice(gpa, ")/(");
            try appendLatexToTypst(gpa, out, d);
            try out.append(gpa, ')');
            continue;
        }
        if (std.mem.startsWith(u8, latex[i..], "\\sqrt")) {
            i += 5;
            const a = pixel.readLatexArg(latex, &i);
            try out.appendSlice(gpa, "sqrt(");
            try appendLatexToTypst(gpa, out, a);
            try out.append(gpa, ')');
            continue;
        }
        if (std.mem.startsWith(u8, latex[i..], "\\text")) {
            i += 5;
            const a = pixel.readLatexArg(latex, &i);
            try out.append(gpa, '"');
            try out.appendSlice(gpa, a);
            try out.append(gpa, '"');
            continue;
        }
        if (latex[i] == '\\') {
            i += 1;
            const s = i;
            while (i < latex.len and std.ascii.isAlphabetic(latex[i])) : (i += 1) {}
            const cmd = latex[s..i];
            if (std.mem.eql(u8, cmd, "left") or std.mem.eql(u8, cmd, "right")) continue;
            if (std.mem.eql(u8, cmd, "infty")) {
                try out.appendSlice(gpa, "infinity ");
            } else {
                try out.appendSlice(gpa, cmd);
                try out.append(gpa, ' ');
            }
            continue;
        }
        if (latex[i] == '{') {
            try out.append(gpa, '(');
            i += 1;
            continue;
        }
        if (latex[i] == '}') {
            try out.append(gpa, ')');
            i += 1;
            continue;
        }
        try out.append(gpa, latex[i]);
        i += 1;
    }
}

// ---- Unit tests ------------------------------------------------------------

test "renderPureZigPngAlloc generates valid PNGs for Attention, integral, and matrix" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "\\text{Attention}(Q,K,V) = \\text{softmax}\\left(\\frac{QK^T}{\\sqrt{d_k}}\\right)V",
        "\\int_{0}^{\\infty} e^{-x} dx = 1",
        "\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}",
    };
    for (cases) |expr| {
        const res = try renderPureZigPngAlloc(gpa, expr, .{});
        defer gpa.free(res.png_bytes);
        const info = try graphics.parsePngInfo(res.png_bytes);
        try std.testing.expectEqual(res.px_w, info.width);
        try std.testing.expectEqual(res.px_h, info.height);
        try std.testing.expect(res.px_w >= 40 and res.px_h >= 28);
    }
}

test "MathPngCache prefers external upgrade when available and falls back to pure-Zig cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_ext = struct {
        fn okRender(_: ?*anyopaque, alloc: Allocator, _: std.Io, _: []const u8, _: RenderStyle) ?ExternalResult {
            const png = [_]u8{
                0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
                0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
                0x00, 0x00, 0x00, 0x64, // 100
                0x00, 0x00, 0x00, 0x32, // 50
            };
            const dup = alloc.dupe(u8, &png) catch return null;
            return .{ .png_bytes = dup, .px_w = 100, .px_h = 50, .backend = .external_typst };
        }
    };

    var cache: MathPngCache = .{ .external = .{ .renderFn = mock_ext.okRender } };
    defer cache.deinit(gpa);

    const r1 = try cache.acquire(gpa, io, "E = mc^2", .{});
    try std.testing.expectEqual(BackendUsed.external_typst, r1.entry.backend);
    try std.testing.expectEqual(@as(u32, 100), r1.entry.px_w);
    const id1 = r1.entry.image_id;

    const r2 = try cache.acquire(gpa, io, "E = mc^2", .{});
    try std.testing.expectEqual(id1, r2.entry.image_id);

    var pure_cache: MathPngCache = .{ .external = .disabled };
    defer pure_cache.deinit(gpa);
    const r3 = try pure_cache.acquire(gpa, io, "\\frac{a+b}{c}", .{});
    try std.testing.expectEqual(BackendUsed.pure_zig, r3.entry.backend);
    const tp = try pure_cache.renderTransparentPngAlloc(gpa, io, "\\frac{a+b}{c}");
    defer gpa.free(tp);
    _ = try graphics.parsePngInfo(tp);
}
