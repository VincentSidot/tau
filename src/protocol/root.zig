//! Shared wire protocol types and endpoint parsing between `tau` CLI and `tau daemon`.
//! Pure data definitions with zero business logic.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Current semantic version of `tau`.
pub const version: []const u8 = "0.1.0";

/// Parsed TCP `host:port` endpoint.
pub const HostPort = struct {
    host: []const u8,
    port: u16,
};

/// Transport endpoint for talking to `tau daemon` (Unix domain socket or TCP).
pub const Endpoint = union(enum) {
    unix: []const u8,
    tcp: HostPort,
};

/// Payload returned by `GET /health`.
pub const HealthResponse = struct {
    status: []const u8,
    version: []const u8,
    neutrino_url: []const u8,
    sessions: u32,
    tools: u32,
};

/// Summary entry returned by `GET /tools`.
pub const ToolSummary = struct {
    name: []const u8,
    description: []const u8,
    source: []const u8,
};

/// Payload returned by `GET /tools`.
pub const ToolsResponse = struct {
    tools: []const ToolSummary,
};

/// Standard JSON error envelope returned by daemon HTTP endpoints.
pub const ErrorResponse = struct {
    @"error": []const u8,
};

/// Errors returned when parsing transport addresses.
pub const AddressError = error{
    InvalidAddress,
    InvalidPort,
};

/// Parses `"host:port"` or `"http://host:port"` into a `HostPort`.
pub fn parseHostPort(raw: []const u8) AddressError!HostPort {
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

test "parseHostPort handles host:port and http URLs" {
    const a = try parseHostPort("127.0.0.1:7420");
    try std.testing.expectEqualStrings("127.0.0.1", a.host);
    try std.testing.expectEqual(@as(u16, 7420), a.port);

    const b = try parseHostPort("http://localhost:8081/v1");
    try std.testing.expectEqualStrings("localhost", b.host);
    try std.testing.expectEqual(@as(u16, 8081), b.port);

    try std.testing.expectError(error.InvalidAddress, parseHostPort("localhost"));
    try std.testing.expectError(error.InvalidPort, parseHostPort("localhost:0"));
    try std.testing.expectError(error.InvalidPort, parseHostPort("localhost:abc"));
}

test "HealthResponse round-trips through JSON" {
    const gpa = std.testing.allocator;
    const resp: HealthResponse = .{
        .status = "ok",
        .version = version,
        .neutrino_url = "http://127.0.0.1:8081",
        .sessions = 2,
        .tools = 4,
    };
    const encoded = try std.json.Stringify.valueAlloc(gpa, resp, .{});
    defer gpa.free(encoded);

    const parsed = try std.json.parseFromSlice(HealthResponse, gpa, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ok", parsed.value.status);
    try std.testing.expectEqual(@as(u32, 4), parsed.value.tools);
}
