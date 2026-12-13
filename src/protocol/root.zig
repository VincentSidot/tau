//! Shared wire protocol types and endpoint parsing between `tau` CLI and `tau daemon`.
//! Pure data definitions with zero business logic.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Current semantic version of `tau`.
pub const version: []const u8 = "0.1.0";

/// Default position-0 system prompt (immutable for a session's lifetime so KV stays 100% cached).
pub const default_system_prompt: []const u8 =
    \\You are tau, a concise, accurate software engineering assistant.
    \\Use the provided tools (read, edit, bash) to inspect and modify files when needed.
    \\Be direct and verify your work before answering.
;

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

/// One tool call emitted by the assistant and stored in session history.
pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
};

/// Kind of immutable node stored in a session's JSONL tree.
pub const NodeKind = enum {
    meta,
    system,
    user,
    assistant,
    tool,
    compact,
};

/// One append-only node in `~/.local/share/tau/sessions/<id>.jsonl`.
pub const SessionNode = struct {
    id: []const u8,
    parent: ?[]const u8 = null,
    ts: i64 = 0,
    kind: NodeKind,
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    call_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    exit_code: ?i32 = null,
    cwd: ?[]const u8 = null,
    model: ?[]const u8 = null,
    neutrino_ns: ?[]const u8 = null,
};

/// Mutable branch/head pointers stored atomically in `<id>.refs.json`.
pub const SessionRefs = struct {
    head: []const u8,
    pinned: []const u8,
    next_seq: u32,
    cwd: []const u8,
    model: []const u8,
    neutrino_ns: []const u8,
    created_ts: i64,
};

/// Summary entry returned by `POST /sessions` and `GET /sessions`.
pub const SessionSummary = struct {
    id: []const u8,
    cwd: []const u8,
    model: []const u8,
    head: []const u8,
    node_count: u32,
    created_ts: i64,
};

/// Response returned by `GET /sessions`.
pub const SessionsListResponse = struct {
    sessions: []const SessionSummary,
};

/// Response returned by `GET /sessions/:id`.
pub const SessionDetailResponse = struct {
    summary: SessionSummary,
    nodes: []const SessionNode,
};

/// Request body for `POST /sessions`.
pub const CreateSessionRequest = struct {
    cwd: []const u8,
    system: ?[]const u8 = null,
    model: ?[]const u8 = null,
};

/// Request body for `POST /sessions/:id/turns`.
pub const TurnRequest = struct {
    content: []const u8,
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    max_steps: ?u32 = null,
};

/// Request body for `POST /sessions/:id/rollback`.
pub const RollbackRequest = struct {
    node_id: []const u8,
};

/// Response body for `POST /sessions/:id/rollback`.
pub const RollbackResponse = struct {
    id: []const u8,
    head: []const u8,
};

/// Response body for `DELETE /sessions/:id` and `POST /sessions/:id/cancel`.
pub const OkResponse = struct {
    ok: bool = true,
};

/// Tagged JSON event streamed over SSE on `POST /sessions/:id/turns`.
pub const TurnEvent = struct {
    type: EventKind,
    text: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
    output: ?[]const u8 = null,
    exit_code: ?i32 = null,
    head: ?[]const u8 = null,
    steps: ?u32 = null,
    prompt_tokens: ?u32 = null,
    completion_tokens: ?u32 = null,
    cached_tokens: ?u32 = null,
    message: ?[]const u8 = null,
};

/// Discriminator for `TurnEvent` SSE payloads.
pub const EventKind = enum {
    reasoning,
    delta,
    tool_start,
    tool_end,
    turn_done,
    @"error",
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

test "SessionNode and TurnEvent round-trip through JSON" {
    const gpa = std.testing.allocator;
    const calls = [_]ToolCall{.{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"build.zig\"}" }};
    const node: SessionNode = .{
        .id = "n3",
        .parent = "n2",
        .ts = 1765620007,
        .kind = .assistant,
        .tool_calls = &calls,
    };
    const encoded = try std.json.Stringify.valueAlloc(gpa, node, .{ .emit_null_optional_fields = false });
    defer gpa.free(encoded);

    const parsed = try std.json.parseFromSlice(SessionNode, gpa, encoded, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("n3", parsed.value.id);
    try std.testing.expectEqual(NodeKind.assistant, parsed.value.kind);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.tool_calls.len);
    try std.testing.expectEqualStrings("read", parsed.value.tool_calls[0].name);

    const ev: TurnEvent = .{ .type = .delta, .text = "bonjour" };
    const ev_json = try std.json.Stringify.valueAlloc(gpa, ev, .{ .emit_null_optional_fields = false });
    defer gpa.free(ev_json);
    const ev_p = try std.json.parseFromSlice(TurnEvent, gpa, ev_json, .{ .ignore_unknown_fields = true });
    defer ev_p.deinit();
    try std.testing.expectEqual(EventKind.delta, ev_p.value.type);
    try std.testing.expectEqualStrings("bonjour", ev_p.value.text.?);
}
