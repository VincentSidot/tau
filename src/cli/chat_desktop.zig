//! Thin client-side IPC bridge connecting `tau chat --desktop` to the local
//! `tau-desktop` service (`$XDG_RUNTIME_DIR/tau-desktop.sock`) and relaying
//! `tool_call_request` results back to `tau daemon` (`POST /sessions/:id/tool_result`).
//! Keeps `src/` 100% Wayland-free and `tau daemon` remote-ready (`#41`).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");

const log = std.log.scoped(.chat);
const Allocator = std.mem.Allocator;

/// Maximum JSON response size from `tau-desktop` `/exec` (32 MiB for high-DPI PNG data URI).
const max_desktop_resp_bytes: usize = 32 << 20;

/// Checks `GET /health` on `tau-desktop.sock`, returning `true` if reachable and healthy.
pub fn checkHealth(gpa: Allocator, io: std.Io, socket_path: []const u8) bool {
    var resp = http.requestJson(gpa, io, .{ .unix = socket_path }, "GET", "/health", null) catch return false;
    defer resp.deinit(gpa);
    return resp.status == 200;
}

/// Fires a non-fatal `POST /abort` to trip `tau-desktop`'s kill-switch immediately (`< 1 ms`).
pub fn abortDesktop(gpa: Allocator, io: std.Io, socket_path: []const u8) void {
    var resp = http.requestJson(gpa, io, .{ .unix = socket_path }, "POST", "/abort", "{}") catch |err| {
        log.debug("desktop abort skipped: {t}", .{err});
        return;
    };
    resp.deinit(gpa);
}

/// Handles an incoming SSE `tool_call_request` for `"desktop"` by forwarding
/// `args_json` to local `tau-desktop.sock` (`POST /exec`) and posting the output +
/// screenshot directly to `tau daemon` (`POST /sessions/:id/tool_result`).
/// Always posts a tool result (including clear error text if `tau-desktop` is unreachable)
/// so the daemon never stalls waiting for a timeout.
pub fn handleToolCallRequest(
    gpa: Allocator,
    io: std.Io,
    daemon_endpoint: protocol.Endpoint,
    session_id: []const u8,
    desktop_socket: []const u8,
    call_id: []const u8,
    tool_name: []const u8,
    args_json: []const u8,
) void {
    if (!std.mem.eql(u8, tool_name, "desktop")) return;

    const req_body = if (args_json.len > 0) args_json else "{\"actions\":[{\"type\":\"screenshot\"}]}";

    var exec_resp = http.requestJsonLimited(
        gpa,
        io,
        .{ .unix = desktop_socket },
        "POST",
        "/exec",
        req_body,
        max_desktop_resp_bytes,
    ) catch |err| {
        var msg_buf: [256]u8 = undefined;
        const msg = std.mem.print(
            &msg_buf,
            "{{\"ok\":false,\"error\":\"tau-desktop not reachable at {s} ({t}); start it with: tau-desktop serve\"}}",
            .{ desktop_socket, err },
        ) catch "{\"ok\":false,\"error\":\"tau-desktop not reachable\"}";
        submitToolResult(gpa, io, daemon_endpoint, session_id, .{
            .call_id = call_id,
            .output = msg,
            .exit_code = 1,
        });
        return;
    };
    defer exec_resp.deinit(gpa);

    if (exec_resp.status != 200) {
        submitToolResult(gpa, io, daemon_endpoint, session_id, .{
            .call_id = call_id,
            .output = exec_resp.body,
            .exit_code = 1,
        });
        return;
    }

    const parsed = std.json.parseFromSlice(protocol.desktop.ExecResponse, gpa, exec_resp.body, .{
        .ignore_unknown_fields = true,
    }) catch {
        submitToolResult(gpa, io, daemon_endpoint, session_id, .{
            .call_id = call_id,
            .output = "{\"ok\":false,\"error\":\"malformed tau-desktop response\"}",
            .exit_code = 1,
        });
        return;
    };
    defer parsed.deinit();

    submitToolResult(gpa, io, daemon_endpoint, session_id, .{
        .call_id = call_id,
        .output = parsed.value.output,
        .images = parsed.value.images,
        .exit_code = parsed.value.exit_code,
    });
}

/// Posts a frontend `client_tool` result to `tau daemon` (`POST /sessions/:id/tool_result`).
pub fn submitToolResult(
    gpa: Allocator,
    io: std.Io,
    daemon_endpoint: protocol.Endpoint,
    session_id: []const u8,
    req: protocol.ToolResultRequest,
) void {
    const path = gpa.print("/sessions/{s}/tool_result", .{session_id}) catch return;
    defer gpa.free(path);
    const body = std.json.Stringify.valueAlloc(gpa, req, .{ .emit_null_optional_fields = false }) catch return;
    defer gpa.free(body);
    var resp = http.requestJson(gpa, io, daemon_endpoint, "POST", path, body) catch |err| {
        log.warn("failed to submit desktop tool_result: {t}", .{err});
        return;
    };
    resp.deinit(gpa);
}

test "checkHealth returns false cleanly when socket does not exist" {
    try std.testing.expect(!checkHealth(std.testing.allocator, std.testing.io, "/tmp/nonexistent-tau-desktop-xyz.sock"));
}
