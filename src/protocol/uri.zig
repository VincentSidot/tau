//! Endpoint parsing, XDG path resolution, URL percent-coding, UTF-8 clamping,
//! and RFC 8259 JSON string escaping shared across `tau` modules.

const std = @import("std");
const protocol = @import("root.zig");

const Allocator = std.mem.Allocator;

/// Errors returned when parsing transport addresses.
pub const AddressError = error{
    InvalidAddress,
    InvalidPort,
};

/// Parses `"host:port"` or `"http://host:port"` into a `protocol.HostPort`.
pub fn parseHostPort(raw: []const u8) AddressError!protocol.HostPort {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "http://")) {
        s = s["http://".len..];
    } else if (std.mem.startsWith(u8, s, "https://")) {
        s = s["https://".len..];
    }
    if (std.mem.findScalar(u8, s, '/')) |slash| {
        s = s[0..slash];
    }
    const colon = std.mem.findScalarLast(u8, s, ':') orelse return error.InvalidAddress;
    const host = s[0..colon];
    const port_str = s[colon + 1 ..];
    if (host.len == 0 or port_str.len == 0) return error.InvalidAddress;
    const port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidPort;
    if (port == 0) return error.InvalidPort;
    return .{ .host = host, .port = port };
}

/// Computes the default Unix socket path (`$XDG_RUNTIME_DIR/tau/taud.sock`,
/// falling back to `/tmp/tau-taud.sock`). Caller owns returned slice.
pub fn defaultSocketPath(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_RUNTIME_DIR")) |runtime_dir| {
        if (runtime_dir.len > 0) {
            return gpa.print("{s}/tau/taud.sock", .{runtime_dir});
        }
    }
    return gpa.dupe(u8, "/tmp/tau-taud.sock");
}

/// Owned daemon `Endpoint` resolved from CLI flags and environment variables
/// (`--socket` / `TAU_SOCKET` -> Unix socket, `--host` / `TAU_HOST` -> TCP, else default socket).
pub const OwnedEndpoint = struct {
    endpoint: protocol.Endpoint,
    owned_path: ?[]u8 = null,

    /// Releases any allocated default socket path.
    pub fn deinit(self: *OwnedEndpoint, gpa: Allocator) void {
        if (self.owned_path) |p| gpa.free(p);
    }
};

/// Resolves a `tau daemon` endpoint for external `tau-xxx` client apps.
pub fn resolveDaemonEndpoint(
    gpa: Allocator,
    environ_map: *const std.process.Environ.Map,
    socket_opt: ?[]const u8,
    host_opt: ?[]const u8,
) (Allocator.Error || AddressError)!OwnedEndpoint {
    if (socket_opt) |s| return .{ .endpoint = .{ .unix = s } };
    if (host_opt orelse environ_map.get("TAU_HOST")) |raw_h| {
        if (raw_h.len > 0) {
            const hp = try parseHostPort(raw_h);
            return .{ .endpoint = .{ .tcp = hp } };
        }
    }
    if (environ_map.get("TAU_SOCKET")) |env_sock| {
        if (env_sock.len > 0) return .{ .endpoint = .{ .unix = env_sock } };
    }
    const sock = try defaultSocketPath(gpa, environ_map);
    return .{ .endpoint = .{ .unix = sock }, .owned_path = sock };
}

/// Computes the default session store directory (`$XDG_DATA_HOME/tau/sessions`
/// or `$HOME/.local/share/tau/sessions`, falling back to `/tmp/tau-sessions`).
pub fn defaultSessionsDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_DATA_HOME")) |data_home| {
        if (data_home.len > 0) {
            return gpa.print("{s}/tau/sessions", .{data_home});
        }
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            return gpa.print("{s}/.local/share/tau/sessions", .{home});
        }
    }
    return gpa.dupe(u8, "/tmp/tau-sessions");
}

/// Computes the default global user config directory (`$XDG_CONFIG_HOME/tau` or `$HOME/.config/tau`).
pub fn defaultConfigDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_CONFIG_HOME")) |cfg_home| {
        if (cfg_home.len > 0) {
            return gpa.print("{s}/tau", .{cfg_home});
        }
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            return gpa.print("{s}/.config/tau", .{home});
        }
    }
    return gpa.dupe(u8, "/tmp/tau-config");
}

/// Percent-encodes a query parameter value (RFC 3986 unreserved characters kept raw).
pub fn urlEncode(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);
    const hex = "0123456789ABCDEF";
    for (raw) |c| {
        const unreserved = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '-' or c == '_' or c == '.' or c == '~' or c == '/';
        if (unreserved) {
            try out.append(gpa, c);
        } else {
            try out.append(gpa, '%');
            try out.append(gpa, hex[c >> 4]);
            try out.append(gpa, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Clamps `byte_offset` down to the nearest valid UTF-8 codepoint boundary `<= text.len`.
pub fn clampUtf8Boundary(text: []const u8, byte_offset: usize) usize {
    if (byte_offset >= text.len) return text.len;
    var i = byte_offset;
    while (i > 0 and (text[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

/// Decodes a percent-encoded query parameter value.
pub fn urlDecode(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                try out.append(gpa, (@as(u8, hi.?) << 4) | @as(u8, lo.?));
                i += 3;
                continue;
            }
        } else if (raw[i] == '+') {
            try out.append(gpa, ' ');
            i += 1;
            continue;
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Appends `s` as a valid RFC 8259 JSON string literal (including quotes).
pub fn appendJsonString(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try out.print(gpa, "\\u{x:0>4}", .{c}),
            else => try out.append(gpa, c),
        }
    }
    try out.append(gpa, '"');
}
