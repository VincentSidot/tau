//! Shared client-side Computer Use wire types (`tau-desktop` local IPC and
//! `desktop` `client_tool` schema registered by `tau chat` / `tau-assistant`).
//! Zero Wayland or business logic — pure protocol definitions.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Operating mode requested for a Computer Use session.
pub const DesktopMode = enum {
    /// Live Hyprland desktop control (with hardware/software kill-switch).
    live,
    /// Isolated nested desktop (Pass 2: `labwc` headless `1280x800` + viewer).
    pip,

    /// Parses `"live"` or `"pip"` (case-insensitive), returning `null` if unknown.
    pub fn parse(s: []const u8) ?DesktopMode {
        if (std.ascii.eqlIgnoreCase(s, "live")) return .live;
        if (std.ascii.eqlIgnoreCase(s, "pip")) return .pip;
        return null;
    }
};

/// Default timeout (ms) for one batched `desktop` client-tool call.
pub const default_desktop_timeout_ms: u32 = 30_000;

/// First-class `client_tool` schema for batched GUI actions over normalized `[0, 1000]` coordinates.
pub const desktop_tool_def: protocol.ClientToolDef = .{
    .name = "desktop",
    .description = "Control the local Linux Wayland/Hyprland desktop with a short batched sequence of actions on normalized [0, 1000] screen coordinates, returning the post-action screenshot, changed_pct diff, and active window metadata.",
    .parameters_json =
    \\{"type":"object","properties":{"actions":{"type":"array","minItems":1,"maxItems":16,"description":"Ordered short batch of GUI actions executed locally before taking one verification screenshot.","items":{"type":"object","properties":{"type":{"type":"string","enum":["screenshot","zoom","click","double_click","move","drag","type","key","scroll","wait_ms","windows","focus_window","launch"]},"x":{"type":"integer","minimum":0,"maximum":1000,"description":"Normalized X coordinate (0=left, 1000=right)"},"y":{"type":"integer","minimum":0,"maximum":1000,"description":"Normalized Y coordinate (0=top, 1000=bottom)"},"to_x":{"type":"integer","minimum":0,"maximum":1000,"description":"Drag target X"},"to_y":{"type":"integer","minimum":0,"maximum":1000,"description":"Drag target Y"},"bbox":{"type":"array","items":{"type":"integer","minimum":0,"maximum":1000},"minItems":4,"maxItems":4,"description":"Normalized zoom box [x_min, y_min, x_max, y_max]"},"button":{"type":"string","enum":["left","right","middle"],"description":"Mouse button (default left)"},"text":{"type":"string","description":"UTF-8 text to type (supports French AZERTY accents natively)"},"combo":{"type":"string","description":"Key or shortcut combo (e.g. Return, Escape, Tab, Ctrl+c, Alt+Tab, Super+2)"},"dx":{"type":"integer","description":"Horizontal scroll steps"},"dy":{"type":"integer","description":"Vertical scroll steps (positive=down, negative=up)"},"ms":{"type":"integer","minimum":0,"maximum":5000,"description":"Explicit wait in ms"},"match":{"type":"string","description":"Hyprland window matcher for focus_window (title:..., class:..., address:0x...)"},"cmd":{"type":"string","description":"Command to launch via Hyprland dispatch exec"}},"required":["type"]}},"settle_ms":{"type":"integer","minimum":0,"maximum":5000,"description":"Wait time in ms after mutating actions before capturing screenshot (default 200)"},"include_screenshot":{"type":"boolean","description":"Attach post-action screenshot PNG (default true)"},"max_width":{"type":"integer","minimum":128,"maximum":3840,"description":"Downscale screenshot width cap (default 1280)"}},"required":["actions"]}
    ,
    .timeout_ms = default_desktop_timeout_ms,
};

/// Response payload returned by `GET /health` on `tau-desktop.sock`.
pub const HealthResponse = struct {
    ok: bool = false,
    mode: []const u8 = "live",
    wayland_ok: bool = false,
    hyprland_ok: bool = false,
    killswitch: []const u8 = "software_only",
    monitor: []const u8 = "",
    width: i32 = 0,
    height: i32 = 0,
};

/// Response payload returned by `POST /exec` on `tau-desktop.sock`.
pub const ExecResponse = struct {
    output: []const u8 = "",
    images: []const []const u8 = &.{},
    exit_code: i32 = 0,
};

/// Resolves the default `tau-desktop` Unix socket path:
/// `$TAU_DESKTOP_SOCKET` > `$XDG_RUNTIME_DIR/tau-desktop.sock` > `/tmp/tau-desktop-<uid>.sock`.
pub fn defaultSocketPathAlloc(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("TAU_DESKTOP_SOCKET")) |s| {
        if (s.len > 0) return gpa.dupe(u8, s);
    }
    if (environ_map.get("XDG_RUNTIME_DIR")) |rt| {
        if (rt.len > 0) {
            const trimmed = std.mem.trimEnd(u8, rt, "/");
            return gpa.print("{s}/tau-desktop.sock", .{trimmed});
        }
    }
    if (comptime builtin.os.tag == .linux) {
        return gpa.print("/tmp/tau-desktop-{d}.sock", .{std.os.linux.getuid()});
    }
    return gpa.dupe(u8, "/tmp/tau-desktop.sock");
}

test "desktop protocol schema parses as valid JSON object and DesktopMode parses cleanly" {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, desktop_tool_def.parameters_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expectEqualStrings("desktop", desktop_tool_def.name);
    try std.testing.expectEqual(DesktopMode.live, DesktopMode.parse("LIVE").?);
    try std.testing.expectEqual(DesktopMode.pip, DesktopMode.parse("pip").?);
    try std.testing.expect(DesktopMode.parse("unknown") == null);
}
