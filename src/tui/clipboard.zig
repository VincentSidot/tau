//! Zero-C-dependency portable clipboard reader and writer over `std.Io`
//! supporting PNG images (`wl-paste`/`wl-copy`, `xclip`, macOS `pngpaste`/
//! `osascript`) and UTF-8 text (`pbpaste`/`pbcopy`), with pluggable provider
//! hooks for deterministic mock-only tests.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Maximum clipboard PNG payload accepted (16 MiB).
pub const max_image_bytes: usize = 16 * 1024 * 1024;
/// Maximum clipboard UTF-8 text payload accepted (2 MiB).
pub const max_text_bytes: usize = 2 * 1024 * 1024;

/// Payload read from the system clipboard (caller owns slices and frees via `deinit`).
pub const ClipboardContent = union(enum) {
    /// Validated PNG image bytes + dimensions read from `IHDR`.
    image_png: struct {
        bytes: []u8,
        px_w: u32,
        px_h: u32,
    },
    /// Plain UTF-8 text.
    text: []u8,
    /// Clipboard is empty or no supported clipboard tool is installed.
    empty,

    /// Frees any owned payload memory.
    pub fn deinit(self: *ClipboardContent, gpa: Allocator) void {
        switch (self.*) {
            .image_png => |img| gpa.free(img.bytes),
            .text => |t| gpa.free(t),
            .empty => {},
        }
        self.* = .empty;
    }
};

/// Pluggable clipboard reader/writer hook so tests can inject synthetic PNGs
/// or inspect copied text/PNG bytes without touching the host OS clipboard.
pub const Provider = struct {
    ctx: ?*anyopaque = null,
    readFn: *const fn (ctx: ?*anyopaque, gpa: Allocator, io: std.Io) ClipboardContent = defaultRead,
    writeTextFn: *const fn (ctx: ?*anyopaque, io: std.Io, text: []const u8) bool = defaultWriteText,
    writePngFn: *const fn (ctx: ?*anyopaque, io: std.Io, png_bytes: []const u8) bool = defaultWritePng,

    /// Default OS clipboard provider.
    pub const system: Provider = .{};

    /// Reads the current clipboard payload (image preferred over text).
    pub fn read(self: Provider, gpa: Allocator, io: std.Io) ClipboardContent {
        return self.readFn(self.ctx, gpa, io);
    }

    /// Writes UTF-8 `text` to the clipboard, returning `true` on success.
    pub fn writeText(self: Provider, io: std.Io, text: []const u8) bool {
        return self.writeTextFn(self.ctx, io, text);
    }

    /// Writes `image/png` bytes to the clipboard, returning `true` on success.
    pub fn writePng(self: Provider, io: std.Io, png_bytes: []const u8) bool {
        return self.writePngFn(self.ctx, io, png_bytes);
    }
};

/// Reads an image (PNG preferred) or UTF-8 text from the host OS clipboard using `std.Io`.
pub fn readSystem(gpa: Allocator, io: std.Io) ClipboardContent {
    return defaultRead(null, gpa, io);
}

/// Writes UTF-8 `text` to the host OS clipboard using `std.Io`.
pub fn writeTextSystem(io: std.Io, text: []const u8) bool {
    return defaultWriteText(null, io, text);
}

/// Writes raw PNG image bytes (`image/png`) to the host OS clipboard using `std.Io`.
pub fn writePngSystem(io: std.Io, png_bytes: []const u8) bool {
    return defaultWritePng(null, io, png_bytes);
}

fn defaultRead(_: ?*anyopaque, gpa: Allocator, io: std.Io) ClipboardContent {
    if (comptime builtin.os.tag == .linux) {
        // 1. Wayland PNG -> X11 PNG.
        if (tryRunCapture(gpa, io, &.{ "wl-paste", "--no-newline", "--type", "image/png" }, max_image_bytes)) |png| {
            if (protocol.png_meta.parsePngInfo(png)) |info| {
                return .{ .image_png = .{ .bytes = png, .px_w = info.width, .px_h = info.height } };
            } else |_| gpa.free(png);
        }
        if (tryRunCapture(gpa, io, &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" }, max_image_bytes)) |png| {
            if (protocol.png_meta.parsePngInfo(png)) |info| {
                return .{ .image_png = .{ .bytes = png, .px_w = info.width, .px_h = info.height } };
            } else |_| gpa.free(png);
        }
        // 2. Wayland text -> X11 text.
        if (tryRunCapture(gpa, io, &.{ "wl-paste", "--no-newline" }, max_text_bytes)) |txt| {
            if (txt.len > 0) return .{ .text = txt };
            gpa.free(txt);
        }
        if (tryRunCapture(gpa, io, &.{ "xclip", "-selection", "clipboard", "-o" }, max_text_bytes)) |txt| {
            if (txt.len > 0) return .{ .text = txt };
            gpa.free(txt);
        }
        return .empty;
    }

    if (comptime builtin.os.tag == .macos) {
        if (tryRunCapture(gpa, io, &.{ "pngpaste", "-" }, max_image_bytes)) |png| {
            if (protocol.png_meta.parsePngInfo(png)) |info| {
                return .{ .image_png = .{ .bytes = png, .px_w = info.width, .px_h = info.height } };
            } else |_| gpa.free(png);
        }
        if (tryRunCapture(gpa, io, &.{"pbpaste"}, max_text_bytes)) |txt| {
            if (txt.len > 0) return .{ .text = txt };
            gpa.free(txt);
        }
        return .empty;
    }

    return .empty;
}

/// Returns `true` if an executable named `name` exists on the current `$PATH`
/// using pure `access` syscalls (zero `fork`/`execve`, never creates zombie children).
pub fn executableInPath(io: std.Io, name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.findScalar(u8, name, '/') != null) {
        std.Io.Dir.accessAbsolute(io, name, .{ .execute = true }) catch return false;
        return true;
    }

    var env_buf: [8192]u8 = undefined;
    const path_env = readPathEnv(io, &env_buf);
    var it = std.mem.splitScalar(u8, path_env, ':');
    var cand_buf: [512]u8 = undefined;
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = std.mem.print(&cand_buf, "{s}/{s}", .{ dir, name }) catch continue;
        std.Io.Dir.accessAbsolute(io, cand, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

fn readPathEnv(io: std.Io, buf: *[8192]u8) []const u8 {
    if (comptime builtin.os.tag == .linux) {
        const f = std.Io.Dir.openFileAbsolute(io, "/proc/self/environ", .{}) catch {
            return "/usr/local/bin:/usr/bin:/bin";
        };
        defer f.close(io);
        var filled: usize = 0;
        while (filled < buf.len) {
            const n = f.readStreaming(io, &.{buf[filled..]}) catch break;
            if (n == 0) break;
            filled += n;
        }
        var it = std.mem.splitScalar(u8, buf[0..filled], 0);
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry, "PATH=")) {
                return entry["PATH=".len..];
            }
        }
        return "/usr/local/bin:/usr/bin:/bin";
    }
    if (comptime builtin.os.tag == .macos) {
        if (std.c.getenv("PATH")) |p| {
            return std.mem.span(p);
        }
        return "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";
    }
    return "";
}

fn tryRunCapture(gpa: Allocator, io: std.Io, argv: []const []const u8, limit: usize) ?[]u8 {
    if (argv.len == 0 or !executableInPath(io, argv[0])) return null;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (child.stdout) |stdout_file| {
        var buf: [4096]u8 = undefined;
        while (out.items.len < limit) {
            const n = stdout_file.readStreaming(io, &.{&buf}) catch break;
            if (n == 0) break;
            const keep = @min(n, limit - out.items.len);
            out.appendSlice(gpa, buf[0..keep]) catch {
                out.deinit(gpa);
                _ = child.wait(io) catch return null;
                return null;
            };
        }
    }

    const term = child.wait(io) catch {
        out.deinit(gpa);
        return null;
    };
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok or out.items.len == 0) {
        out.deinit(gpa);
        return null;
    }
    return out.toOwnedSlice(gpa) catch {
        out.deinit(gpa);
        return null;
    };
}

fn defaultWriteText(_: ?*anyopaque, io: std.Io, text: []const u8) bool {
    if (text.len == 0 or text.len > max_text_bytes) return false;
    if (comptime builtin.os.tag == .linux) {
        if (tryRunFeed(io, &.{"wl-copy"}, text)) return true;
        if (tryRunFeed(io, &.{ "xclip", "-selection", "clipboard", "-i" }, text)) return true;
        return tryRunFeed(io, &.{ "xsel", "--clipboard", "--input" }, text);
    }
    if (comptime builtin.os.tag == .macos) {
        return tryRunFeed(io, &.{"pbcopy"}, text);
    }
    return false;
}

fn defaultWritePng(_: ?*anyopaque, io: std.Io, png_bytes: []const u8) bool {
    if (png_bytes.len == 0 or png_bytes.len > max_image_bytes) return false;
    _ = protocol.png_meta.parsePngInfo(png_bytes) catch return false;
    if (comptime builtin.os.tag == .linux) {
        if (tryRunFeed(io, &.{ "wl-copy", "--type", "image/png" }, png_bytes)) return true;
        return tryRunFeed(io, &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-i" }, png_bytes);
    }
    if (comptime builtin.os.tag == .macos) {
        const tmp_path = "/tmp/tau-clipboard-math.png";
        const file = std.Io.Dir.createFileAbsolute(io, tmp_path, .{ .truncate = true }) catch return false;
        defer file.close(io);
        file.writeStreamingAll(io, png_bytes) catch return false;
        return tryRunFeed(io, &.{
            "osascript",
            "-e",
            "set the clipboard to (read (POSIX file \"/tmp/tau-clipboard-math.png\") as «class PNGf»)",
        }, "");
    }
    return false;
}

fn tryRunFeed(io: std.Io, argv: []const []const u8, payload: []const u8) bool {
    if (argv.len == 0 or !executableInPath(io, argv[0])) return false;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;

    if (child.stdin) |stdin_file| {
        if (payload.len > 0) {
            stdin_file.writeStreamingAll(io, payload) catch {
                stdin_file.close(io);
                _ = child.wait(io) catch return false;
                return false;
            };
        }
        stdin_file.close(io);
        child.stdin = null;
    }

    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

// ---- Unit tests ------------------------------------------------------------

test "ClipboardContent.Provider mock hook injects validated PNG and captures writes" {
    const State = struct {
        last_text: []const u8 = "",
        last_png_len: usize = 0,
    };
    const mock_prov = struct {
        fn read(_: ?*anyopaque, gpa: Allocator, _: std.Io) ClipboardContent {
            const png = [_]u8{
                0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
                0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
                0x00, 0x00, 0x01, 0x40, // 320
                0x00, 0x00, 0x00, 0xf0, // 240
            };
            const dup = gpa.dupe(u8, &png) catch return .empty;
            return .{ .image_png = .{ .bytes = dup, .px_w = 320, .px_h = 240 } };
        }
        fn writeText(ctx: ?*anyopaque, _: std.Io, text: []const u8) bool {
            const st: *State = @ptrCast(@alignCast(ctx.?));
            st.last_text = text;
            return true;
        }
        fn writePng(ctx: ?*anyopaque, _: std.Io, png_bytes: []const u8) bool {
            const st: *State = @ptrCast(@alignCast(ctx.?));
            st.last_png_len = png_bytes.len;
            return true;
        }
    };
    const gpa = std.testing.allocator;
    var st: State = .{};
    const prov: Provider = .{
        .ctx = &st,
        .readFn = mock_prov.read,
        .writeTextFn = mock_prov.writeText,
        .writePngFn = mock_prov.writePng,
    };
    var c = prov.read(gpa, std.testing.io);
    defer c.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 320), c.image_png.px_w);
    try std.testing.expectEqual(@as(u32, 240), c.image_png.px_h);
    try std.testing.expect(prov.writeText(std.testing.io, "\\frac{1}{2}"));
    try std.testing.expectEqualStrings("\\frac{1}{2}", st.last_text);
    try std.testing.expect(prov.writePng(std.testing.io, c.image_png.bytes));
    try std.testing.expectEqual(c.image_png.bytes.len, st.last_png_len);
    // Non-existent command must return false via zero-fork PATH probe.
    try std.testing.expect(!executableInPath(std.testing.io, "tau-definitely-nonexistent-bin-999"));
}
