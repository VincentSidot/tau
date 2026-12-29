//! Zero-C-dependency live desktop screen capture for a spoken turn (`tau chat`, `tau-assistant`).
//!
//! Captures the active monitor as a compact JPEG (`<= 1280 px` / half scale,
//! including mouse cursor) and returns a `data:image/jpeg;base64,...` URI ready
//! for `TurnRequest.images`:
//! - Linux (Hyprland / Wayland): `hyprctl activeworkspace -j` + `grim -t jpeg -q 80 -s 0.5 -c`
//! - macOS: built-in `screencapture -x -C -t jpg` + `sips -Z 1280`

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.voice);
const Allocator = std.mem.Allocator;

/// Maximum captured JPEG size accepted into memory (8 MiB).
const max_capture_bytes: usize = 8 << 20;

/// Errors returned while capturing the desktop screen.
pub const ScreenError = error{
    CaptureFailed,
    UnsupportedPlatform,
    OutOfMemory,
};

/// Captures the active desktop monitor (with cursor) as a `data:image/jpeg;base64,...` URI.
/// Caller owns the returned slice.
pub fn captureDesktopDataUri(gpa: Allocator, io: std.Io) ScreenError![]u8 {
    const jpeg = try captureDesktopJpeg(gpa, io);
    defer gpa.free(jpeg);
    return encodeJpegDataUri(gpa, jpeg);
}

/// Encodes raw JPEG bytes into a `data:image/jpeg;base64,...` data URI.
pub fn encodeJpegDataUri(gpa: Allocator, jpeg: []const u8) Allocator.Error![]u8 {
    const prefix = "data:image/jpeg;base64,";
    const b64_len = std.base64.standard.Encoder.calcSize(jpeg.len);
    const out = try gpa.alloc(u8, prefix.len + b64_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], jpeg);
    return out;
}

/// Parses `"monitor": "<name>"` from `hyprctl activeworkspace -j` output.
pub fn parseHyprMonitorJson(gpa: Allocator, raw_json: []const u8) Allocator.Error!?[]u8 {
    const Workspace = struct {
        monitor: ?[]const u8 = null,
    };
    const parsed = std.json.parseFromSlice(Workspace, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const mon = parsed.value.monitor orelse return null;
    const trimmed = std.mem.trim(u8, mon, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try gpa.dupe(u8, trimmed);
}

fn captureDesktopJpeg(gpa: Allocator, io: std.Io) ScreenError![]u8 {
    if (comptime builtin.os.tag == .linux) {
        return captureLinuxWayland(gpa, io);
    }
    if (comptime builtin.os.tag == .macos) {
        return captureMacos(gpa, io);
    }
    return error.UnsupportedPlatform;
}

fn captureLinuxWayland(gpa: Allocator, io: std.Io) ScreenError![]u8 {
    // Prefer active Hyprland monitor so multi-monitor desktops stay compact & crisp.
    var active_mon: ?[]u8 = null;
    defer if (active_mon) |m| gpa.free(m);

    if (std.process.run(gpa, io, .{
        .argv = &.{ "hyprctl", "activeworkspace", "-j" },
        .stdout_limit = .limited(64 << 10),
        .stderr_limit = .limited(4 << 10),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(1500), .clock = .awake } },
    })) |hres| {
        defer gpa.free(hres.stdout);
        defer gpa.free(hres.stderr);
        if (hres.term == .exited and hres.term.exited == 0) {
            active_mon = try parseHyprMonitorJson(gpa, hres.stdout);
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    if (active_mon) |mon| {
        if (runGrim(gpa, io, &.{ "grim", "-t", "jpeg", "-q", "80", "-s", "0.35", "-c", "-o", mon, "-" })) |jpg| {
            return jpg;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    }
    return runGrim(gpa, io, &.{ "grim", "-t", "jpeg", "-q", "80", "-s", "0.35", "-c", "-" });
}

fn runGrim(gpa: Allocator, io: std.Io, argv: []const []const u8) ScreenError![]u8 {
    const res = std.process.run(gpa, io, .{
        .argv = argv,
        .stdout_limit = .limited(max_capture_bytes),
        .stderr_limit = .limited(16 << 10),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(4000), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CaptureFailed,
    };
    defer gpa.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0 or res.stdout.len < 4) {
        gpa.free(res.stdout);
        return error.CaptureFailed;
    }
    return res.stdout;
}

fn captureMacos(gpa: Allocator, io: std.Io) ScreenError![]u8 {
    const ts = std.Io.Clock.awake.now(io).nanoseconds;
    var path_buf: [96]u8 = undefined;
    const tmp_path = std.mem.print(&path_buf, "/tmp/tau-screen-{d}.jpg", .{ts}) catch return error.CaptureFailed;
    defer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch |err| {
        log.warn("failed cleaning temp screenshot {s}: {t}", .{ tmp_path, err });
    };

    const cap = std.process.run(gpa, io, .{
        .argv = &.{ "screencapture", "-x", "-C", "-t", "jpg", tmp_path },
        .stdout_limit = .limited(4 << 10),
        .stderr_limit = .limited(8 << 10),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(4000), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CaptureFailed,
    };
    gpa.free(cap.stdout);
    gpa.free(cap.stderr);
    if (cap.term != .exited or cap.term.exited != 0) return error.CaptureFailed;

    // Best-effort resize to <= 896 px wide using macOS built-in `sips`.
    if (std.process.run(gpa, io, .{
        .argv = &.{ "sips", "-Z", "896", "-s", "formatOptions", "80", tmp_path },
        .stdout_limit = .limited(4 << 10),
        .stderr_limit = .limited(4 << 10),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(3000), .clock = .awake } },
    })) |sres| {
        gpa.free(sres.stdout);
        gpa.free(sres.stderr);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    return std.Io.Dir.cwd().readFileAlloc(io, tmp_path, gpa, .limited(max_capture_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CaptureFailed,
    };
}

test "encodeJpegDataUri encodes valid data URI prefix and base64 payload" {
    const gpa = std.testing.allocator;
    const uri = try encodeJpegDataUri(gpa, "\xff\xd8\xff\xe0");
    defer gpa.free(uri);
    try std.testing.expect(std.mem.startsWith(u8, uri, "data:image/jpeg;base64,"));
    try std.testing.expectEqualStrings("data:image/jpeg;base64,/9j/4A==", uri);
}

test "parseHyprMonitorJson extracts active monitor name" {
    const gpa = std.testing.allocator;
    const mon = (try parseHyprMonitorJson(gpa, "{\"id\":2,\"name\":\"2\",\"monitor\":\"DP-1\"}")).?;
    defer gpa.free(mon);
    try std.testing.expectEqualStrings("DP-1", mon);

    const missing = try parseHyprMonitorJson(gpa, "{\"id\":1}");
    try std.testing.expect(missing == null);
}
