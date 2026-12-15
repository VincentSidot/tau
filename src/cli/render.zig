//! Output rendering, image base64 encoding, and SSE streaming printer for `tau` CLI.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

/// Writes `bytes` to stdout (flushed).
pub fn writeStdout(io: std.Io, bytes: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

/// Writes `bytes` to stderr (flushed).
pub fn writeStderr(io: std.Io, bytes: []const u8) void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

/// Reads a local PNG/JPEG/BMP image file and encodes it as a `data:<mime>;base64,...` URI.
pub fn encodeImageFileToDataUri(gpa: Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, ReadFailed }![]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    defer gpa.free(raw);

    const mime: []const u8 = if (std.ascii.endsWithIgnoreCase(path, ".png"))
        "image/png"
    else if (std.ascii.endsWithIgnoreCase(path, ".jpg") or std.ascii.endsWithIgnoreCase(path, ".jpeg"))
        "image/jpeg"
    else if (std.ascii.endsWithIgnoreCase(path, ".bmp"))
        "image/bmp"
    else
        "application/octet-stream";

    const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
    const prefix = try gpa.print("data:{s};base64,", .{mime});
    defer gpa.free(prefix);

    const out = try gpa.alloc(u8, prefix.len + enc_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], raw);
    return out;
}

/// Renders a `GET /tools` JSON body in human-readable tabular form.
pub fn printToolsTable(gpa: Allocator, io: std.Io, body: []const u8) void {
    const parsed = std.json.parseFromSlice(protocol.ToolsResponse, gpa, body, .{ .ignore_unknown_fields = true }) catch {
        writeStdout(io, body);
        writeStdout(io, "\n");
        return;
    };
    defer parsed.deinit();
    var line_buf: [320]u8 = undefined;
    for (parsed.value.tools) |t| {
        const line = if (t.gpu_vram_mib > 0)
            std.mem.print(&line_buf, "{s}\t[{s} gpu={d}MiB]\t{s}\n", .{ t.name, t.source, t.gpu_vram_mib, t.description }) catch continue
        else
            std.mem.print(&line_buf, "{s}\t[{s}]\t{s}\n", .{ t.name, t.source, t.description }) catch continue;
        writeStdout(io, line);
    }
}

/// Renders one full node from `GET /sessions/:id` matching `node_id`. Returns `true` if found.
pub fn printNodeDetail(gpa: Allocator, io: std.Io, body: []const u8, node_id: []const u8, as_json: bool) bool {
    const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, body, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();

    for (parsed.value.nodes) |n| {
        if (!std.mem.eql(u8, n.id, node_id)) continue;
        if (as_json) {
            const enc = std.json.Stringify.valueAlloc(gpa, n, .{ .emit_null_optional_fields = false }) catch return false;
            defer gpa.free(enc);
            writeStdout(io, enc);
            writeStdout(io, "\n");
            return true;
        }
        var hbuf: [256]u8 = undefined;
        const hdr = std.mem.print(&hbuf, "node={s} parent={s} kind={s}\n", .{
            n.id, n.parent orelse "-", @tagName(n.kind),
        }) catch "node\n";
        writeStdout(io, hdr);
        if (n.reasoning) |r| {
            writeStdout(io, "--- reasoning ---\n");
            writeStdout(io, r);
            writeStdout(io, "\n");
        }
        if (n.tool_calls.len > 0) {
            writeStdout(io, "--- tool_calls ---\n");
            for (n.tool_calls) |tc| {
                const line = gpa.print("{s}({s}) [id={s}]\n", .{ tc.name, tc.arguments, tc.id }) catch continue;
                defer gpa.free(line);
                writeStdout(io, line);
            }
        }
        if (n.content) |c| {
            writeStdout(io, "--- content ---\n");
            writeStdout(io, c);
            writeStdout(io, "\n");
        }
        return true;
    }
    return false;
}

/// Live SSE `TurnEvent` printer used by `tau send`.
pub const SseRenderer = struct {
    gpa: Allocator,
    io: std.Io,
    json: bool,
    had_error: bool = false,
    in_delta: bool = false,

    /// Callback wired into `http.postSse`.
    pub fn onLine(ctx: *anyopaque, json_line: []const u8) void {
        const self: *SseRenderer = @ptrCast(@alignCast(ctx));
        if (self.json) {
            writeStdout(self.io, json_line);
            writeStdout(self.io, "\n");
            return;
        }
        const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const ev = parsed.value;
        switch (ev.type) {
            .reasoning => {},
            .delta => {
                if (ev.text) |t| {
                    writeStdout(self.io, t);
                    self.in_delta = true;
                }
            },
            .tool_start, .tool_call_request => {
                if (self.in_delta) {
                    writeStdout(self.io, "\n");
                    self.in_delta = false;
                }
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(&buf, "[tool:{s}] {s}\n", .{ ev.name orelse "?", ev.arguments orelse "" }) catch "[tool]\n";
                writeStderr(self.io, msg);
            },
            .usage => {},
            .tool_end => {
                var buf: [128]u8 = undefined;
                const msg = std.mem.print(&buf, "[tool:{s} exit={d}]\n", .{ ev.name orelse "?", ev.exit_code orelse 0 }) catch "[tool done]\n";
                writeStderr(self.io, msg);
            },
            .turn_done => {
                if (self.in_delta) writeStdout(self.io, "\n");
                var buf: [160]u8 = undefined;
                const msg = std.mem.print(&buf, "[done head={s} steps={d} prompt={d} cached={d} gen={d}]\n", .{
                    ev.head orelse "?",
                    ev.steps orelse 0,
                    ev.prompt_tokens orelse 0,
                    ev.cached_tokens orelse 0,
                    ev.completion_tokens orelse 0,
                }) catch "[done]\n";
                writeStderr(self.io, msg);
            },
            .task_progress => {
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(&buf, "[task:{s} progress] {s}\n", .{
                    ev.task_id orelse "?",
                    ev.text orelse ev.message orelse "",
                }) catch "[task progress]\n";
                writeStderr(self.io, msg);
            },
            .task_done => {
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(&buf, "[task:{s} status={s}] {s}\n", .{
                    ev.task_id orelse "?",
                    ev.status orelse "done",
                    ev.text orelse ev.message orelse "",
                }) catch "[task done]\n";
                writeStderr(self.io, msg);
            },
            .@"error" => {
                self.had_error = true;
                writeStderr(self.io, "tau: error: ");
                writeStderr(self.io, ev.message orelse "unknown error");
                writeStderr(self.io, "\n");
            },
        }
    }
};
