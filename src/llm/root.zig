//! HTTP/SSE client for `neutrino-serve` (with OpenAI fallback) and deterministic
//! `MockClient` for unit-testing `core/` without GPU or network.

const std = @import("std");
const protocol = @import("protocol");
/// OpenAI/neutrino SSE line parser and chunk accumulator.
pub const sse = @import("sse.zig");

const Allocator = std.mem.Allocator;

/// Re-exported streaming callback type.
pub const DeltaSink = sse.DeltaSink;
/// Re-exported completed assistant message type.
pub const CompletionResult = sse.CompletionResult;

/// Capabilities discovered from the upstream inference server (`GET /health`).
pub const Capabilities = struct {
    neutrino_native: bool = false,
    sessions: bool = false,
    vision: bool = false,
    elastic_vram: bool = false,
};

/// One tool schema passed to `/v1/chat/completions`.
pub const ToolSchema = struct {
    name: []const u8,
    description: []const u8,
    parameters_json: []const u8,
};

/// Chat completion request submitted by `core.AgentLoop`.
pub const ChatRequest = struct {
    model: []const u8,
    nodes: []const protocol.SessionNode,
    tools: []const ToolSchema = &.{},
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    reasoning_effort: ?[]const u8 = null,
    cache_namespace: ?[]const u8 = null,
    cache_policy: ?[]const u8 = null,
    temperature: f32 = 0.0,
    max_tokens: u32 = 4096,
};

/// Errors returned by an LLM client implementation.
pub const Error = error{
    OutOfMemory,
    InvalidUrl,
    ConnectionFailed,
    HttpError,
    Cancelled,
    IoFailed,
    NoMockReply,
};

/// Generic vtable interface implemented by `HttpClient` and `MockClient`.
pub const Client = struct {
    ctx: *anyopaque,
    completeStreamFn: *const fn (
        ctx: *anyopaque,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult,
    evictNamespaceFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, namespace: []const u8) bool = null,
    setVramFreeMibFn: ?*const fn (ctx: *anyopaque, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool = null,

    /// Executes a streaming chat completion.
    pub fn completeStream(
        self: Client,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult {
        return self.completeStreamFn(self.ctx, gpa, req, sink, cancel_flag);
    }

    /// Best-effort cache namespace purge (`DELETE /v1/cache/namespace/:ns`).
    pub fn evictNamespace(self: Client, gpa: Allocator, namespace: []const u8) bool {
        if (self.evictNamespaceFn) |f| return f(self.ctx, gpa, namespace);
        return false;
    }

    /// Best-effort elastic VRAM budget handoff (`POST /v1/vram/budget`).
    pub fn setVramFreeMib(self: Client, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool {
        if (self.setVramFreeMibFn) |f| return f(self.ctx, gpa, free_mib, auto_vram);
        return false;
    }
};

/// Streaming HTTP/1.1 + SSE client targeting `neutrino-serve` (or any OpenAI server).
pub const HttpClient = struct {
    io: std.Io,
    base_url: []const u8,

    /// Creates an HTTP client targeting `base_url` (e.g. `"http://127.0.0.1:8081"`).
    pub fn init(io: std.Io, base_url: []const u8) HttpClient {
        return .{ .io = io, .base_url = base_url };
    }

    /// Returns the generic `Client` handle backed by this `HttpClient`.
    pub fn client(self: *HttpClient) Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStreamErased,
            .evictNamespaceFn = evictNamespaceErased,
            .setVramFreeMibFn = setVramFreeMibErased,
        };
    }

    fn completeStreamErased(
        ctx: *anyopaque,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return self.completeStream(gpa, req, sink, cancel_flag);
    }

    fn evictNamespaceErased(ctx: *anyopaque, gpa: Allocator, namespace: []const u8) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return self.evictNamespace(gpa, namespace);
    }

    fn setVramFreeMibErased(ctx: *anyopaque, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool {
        const self: *HttpClient = @ptrCast(@alignCast(ctx));
        return self.setVramFreeMib(gpa, free_mib, auto_vram);
    }

    /// Calls `DELETE /v1/cache/namespace/<namespace>` on `neutrino-serve`.
    pub fn evictNamespace(self: *HttpClient, gpa: Allocator, namespace: []const u8) bool {
        const path = gpa.print("/v1/cache/namespace/{s}", .{namespace}) catch return false;
        defer gpa.free(path);
        return self.simpleControlRequest("DELETE", path, null);
    }

    /// Calls `POST /v1/vram/budget` on `neutrino-serve` for GPU tool VRAM handoff.
    pub fn setVramFreeMib(self: *HttpClient, gpa: Allocator, free_mib: ?u64, auto_vram: bool) bool {
        var buf: [128]u8 = undefined;
        const body = if (free_mib) |m|
            std.mem.print(&buf, "{{\"free_mib\":{d},\"auto_vram\":{}}}", .{ m, auto_vram }) catch return false
        else
            std.mem.print(&buf, "{{\"auto_vram\":{}}}", .{auto_vram}) catch return false;
        _ = gpa;
        return self.simpleControlRequest("POST", "/v1/vram/budget", body);
    }

    /// Proxies `GET /v1/vram/budget` or `POST /v1/vram/budget` to `neutrino-serve`
    /// and returns the raw JSON body (caller frees).
    pub fn proxyVramBudget(self: *HttpClient, gpa: Allocator, post_body: ?[]const u8) Error![]u8 {
        const hp = protocol.parseHostPort(self.base_url) catch return error.InvalidUrl;
        const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
        const stream = addr.connect(self.io, .{ .mode = .stream }) catch return error.ConnectionFailed;
        defer stream.close(self.io);

        const method: []const u8 = if (post_body != null) "POST" else "GET";
        const body = post_body orelse "";
        var wbuf: [1024]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);
        var hbuf: [512]u8 = undefined;
        const hdr = if (post_body != null)
            std.mem.print(
                &hbuf,
                "{s} /v1/vram/budget HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{ method, hp.host, hp.port, body.len },
            ) catch return error.IoFailed
        else
            std.mem.print(
                &hbuf,
                "{s} /v1/vram/budget HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
                .{ method, hp.host, hp.port },
            ) catch return error.IoFailed;
        sw.interface.writeAll(hdr) catch return error.IoFailed;
        if (body.len > 0) sw.interface.writeAll(body) catch return error.IoFailed;
        sw.interface.flush() catch return error.IoFailed;

        var rbuf: [4096]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        const raw = sr.interface.allocRemaining(gpa, .limited(256 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(raw);

        const sep = std.mem.find(u8, raw, "\r\n\r\n") orelse return error.HttpError;
        const line_end = std.mem.find(u8, raw[0..sep], "\r\n") orelse sep;
        const st = parseHttpStatus(raw[0..line_end]) orelse return error.HttpError;
        if (st < 200 or st >= 300) return error.HttpError;
        return gpa.dupe(u8, raw[sep + 4 ..]);
    }

    fn simpleControlRequest(self: *HttpClient, method: []const u8, path: []const u8, body_opt: ?[]const u8) bool {
        const hp = protocol.parseHostPort(self.base_url) catch return false;
        const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return false;
        const stream = addr.connect(self.io, .{ .mode = .stream }) catch return false;
        defer stream.close(self.io);

        const body = body_opt orelse "";
        var wbuf: [1024]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);
        var hbuf: [512]u8 = undefined;
        const hdr = if (body_opt != null)
            std.mem.print(
                &hbuf,
                "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{ method, path, hp.host, hp.port, body.len },
            ) catch return false
        else
            std.mem.print(
                &hbuf,
                "{s} {s} HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n",
                .{ method, path, hp.host, hp.port },
            ) catch return false;
        sw.interface.writeAll(hdr) catch return false;
        if (body.len > 0) sw.interface.writeAll(body) catch return false;
        sw.interface.flush() catch return false;

        var rbuf: [1024]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var line_buf: [128]u8 = undefined;
        var n: usize = 0;
        while (n < line_buf.len) {
            const b = sr.interface.takeByte() catch break;
            if (b == '\n') break;
            if (b != '\r') {
                line_buf[n] = b;
                n += 1;
            }
        }
        const st = parseHttpStatus(line_buf[0..n]) orelse return false;
        return st >= 200 and st < 300;
    }

    /// Streams `POST /v1/chat/completions` and accumulates the full assistant turn.
    pub fn completeStream(
        self: *HttpClient,
        gpa: Allocator,
        req: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult {
        if (cancel_flag.load(.acquire)) return error.Cancelled;

        const hp = protocol.parseHostPort(self.base_url) catch return error.InvalidUrl;
        const addr = std.Io.net.IpAddress.parse(hp.host, hp.port) catch return error.InvalidUrl;
        const stream = addr.connect(self.io, .{ .mode = .stream }) catch return error.ConnectionFailed;
        defer stream.close(self.io);

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        try encodeChatRequestBody(gpa, &body, req);

        var wbuf: [4096]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);
        var hdr_buf: [512]u8 = undefined;
        const hdr = std.mem.print(
            &hdr_buf,
            "POST /v1/chat/completions HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nAccept: text/event-stream\r\nConnection: close\r\n\r\n",
            .{ hp.host, hp.port, body.items.len },
        ) catch return error.IoFailed;
        sw.interface.writeAll(hdr) catch return error.IoFailed;
        sw.interface.writeAll(body.items) catch return error.IoFailed;
        sw.interface.flush() catch return error.IoFailed;

        var rbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);

        // Read HTTP status line and response headers.
        const status_line = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(status_line);
        const status = parseHttpStatus(status_line) orelse return error.HttpError;

        var is_chunked = false;
        while (true) {
            const hline = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IoFailed,
            };
            defer gpa.free(hline);
            if (hline.len == 0) break;
            if (std.ascii.startsWithIgnoreCase(hline, "transfer-encoding:") and
                std.ascii.findIgnoreCase(hline, "chunked") != null)
            {
                is_chunked = true;
            }
        }
        if (status < 200 or status >= 300) {
            const snippet = sr.interface.allocRemaining(gpa, .limited(512)) catch null;
            if (snippet) |s| {
                defer gpa.free(s);
                std.log.warn("upstream LLM HTTP {d}: {s}", .{ status, std.mem.trim(u8, s, " \t\r\n") });
            } else {
                std.log.warn("upstream LLM HTTP {d}", .{status});
            }
            return error.HttpError;
        }

        var acc = sse.StreamAccumulator.init(gpa);
        defer acc.deinit();

        if (is_chunked) {
            try readChunkedSse(gpa, &sr.interface, &acc, sink, cancel_flag);
        } else {
            while (!cancel_flag.load(.acquire)) {
                const line = readLineAlloc(gpa, &sr.interface) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.IoFailed,
                };
                defer gpa.free(line);
                if (try acc.feedLine(line, sink)) break;
            }
        }
        if (cancel_flag.load(.acquire)) return error.Cancelled;
        return acc.finish();
    }
};

fn readChunkedSse(
    gpa: Allocator,
    reader: *std.Io.Reader,
    acc: *sse.StreamAccumulator,
    sink: ?DeltaSink,
    cancel_flag: *const std.atomic.Value(bool),
) Error!void {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    while (!cancel_flag.load(.acquire)) {
        const size_line = readLineAlloc(gpa, reader) catch |err| switch (err) {
            error.EndOfStream => break,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.IoFailed,
        };
        defer gpa.free(size_line);
        const semi = std.mem.findScalar(u8, size_line, ';') orelse size_line.len;
        const hex = std.mem.trim(u8, size_line[0..semi], " \t\r");
        if (hex.len == 0) continue;
        const chunk_len = std.fmt.parseInt(usize, hex, 16) catch return error.IoFailed;
        if (chunk_len == 0) break;

        var rem = chunk_len;
        var tmp: [4096]u8 = undefined;
        while (rem > 0) {
            const want = @min(rem, tmp.len);
            reader.readSliceAll(tmp[0..want]) catch return error.IoFailed;
            rem -= want;
            var start: usize = 0;
            for (tmp[0..want], 0..) |b, idx| {
                if (b == '\n') {
                    try line_buf.appendSlice(gpa, tmp[start..idx]);
                    const done = try acc.feedLine(line_buf.items, sink);
                    line_buf.clearRetainingCapacity();
                    if (done) return;
                    start = idx + 1;
                }
            }
            if (start < want) {
                try line_buf.appendSlice(gpa, tmp[start..want]);
            }
        }
        // Consume trailing CRLF after chunk payload.
        var crlf: [2]u8 = undefined;
        reader.readSliceAll(&crlf) catch return error.IoFailed;
    }
    if (line_buf.items.len > 0) {
        _ = try acc.feedLine(line_buf.items, sink);
    }
}

fn readLineAlloc(gpa: Allocator, reader: *std.Io.Reader) (Allocator.Error || error{ EndOfStream, ReadFailed })![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (true) {
        const b = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => {
                if (out.items.len == 0) return error.EndOfStream;
                break;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        if (b == '\n') break;
        if (b != '\r') try out.append(gpa, b);
    }
    return out.toOwnedSlice(gpa);
}

fn parseHttpStatus(line: []const u8) ?u16 {
    const sp1 = std.mem.findScalar(u8, line, ' ') orelse return null;
    const rest = line[sp1 + 1 ..];
    const sp2 = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseInt(u16, rest[0..sp2], 10) catch null;
}

/// Encodes `ChatRequest` as an OpenAI + neutrino JSON body.
pub fn encodeChatRequestBody(gpa: Allocator, out: *std.ArrayList(u8), req: ChatRequest) Allocator.Error!void {
    try out.appendSlice(gpa, "{\"model\":");
    try sse.appendJsonString(gpa, out, req.model);
    try out.appendSlice(gpa, ",\"stream\":true,\"temperature\":");
    try out.print(gpa, "{d:.3}", .{req.temperature});
    try out.print(gpa, ",\"max_tokens\":{d}", .{req.max_tokens});

    if (req.reasoning_effort) |re| {
        try out.appendSlice(gpa, ",\"reasoning_effort\":");
        try sse.appendJsonString(gpa, out, re);
    }
    if (req.cache_namespace) |ns| {
        try out.appendSlice(gpa, ",\"cache_namespace\":");
        try sse.appendJsonString(gpa, out, ns);
    }
    if (req.cache_policy) |cp| {
        try out.appendSlice(gpa, ",\"cache_policy\":");
        try sse.appendJsonString(gpa, out, cp);
    }
    if (req.tool_mode) |tm| {
        try out.appendSlice(gpa, ",\"tool_mode\":");
        try sse.appendJsonString(gpa, out, tm);
    }
    if (req.allowed_tools) |at| {
        try out.appendSlice(gpa, ",\"allowed_tools\":[");
        for (at, 0..) |name, i| {
            if (i > 0) try out.append(gpa, ',');
            try sse.appendJsonString(gpa, out, name);
        }
        try out.append(gpa, ']');
    }

    if (req.tools.len > 0) {
        try out.appendSlice(gpa, ",\"tools\":[");
        for (req.tools, 0..) |t, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, "{\"type\":\"function\",\"function\":{\"name\":");
            try sse.appendJsonString(gpa, out, t.name);
            try out.appendSlice(gpa, ",\"description\":");
            try sse.appendJsonString(gpa, out, t.description);
            try out.appendSlice(gpa, ",\"parameters\":");
            try out.appendSlice(gpa, t.parameters_json);
            try out.appendSlice(gpa, "}}");
        }
        try out.append(gpa, ']');
    }

    try out.appendSlice(gpa, ",\"messages\":[");
    var first_msg = true;
    for (req.nodes) |node| {
        if (node.kind == .meta) continue;
        if (!first_msg) try out.append(gpa, ',');
        first_msg = false;
        switch (node.kind) {
            .meta => unreachable,
            .system => {
                try out.appendSlice(gpa, "{\"role\":\"system\",\"content\":");
                try sse.appendJsonString(gpa, out, node.content orelse "");
                try out.append(gpa, '}');
            },
            .user => {
                try out.appendSlice(gpa, "{\"role\":\"user\",\"content\":");
                if (node.images.len > 0) {
                    try out.append(gpa, '[');
                    for (node.images, 0..) |uri, ii| {
                        if (ii > 0) try out.append(gpa, ',');
                        try out.appendSlice(gpa, "{\"type\":\"image_url\",\"image_url\":{\"url\":");
                        try sse.appendJsonString(gpa, out, uri);
                        try out.appendSlice(gpa, "}}");
                    }
                    if (node.content) |txt| {
                        if (txt.len > 0) {
                            try out.appendSlice(gpa, ",{\"type\":\"text\",\"text\":");
                            try sse.appendJsonString(gpa, out, txt);
                            try out.append(gpa, '}');
                        }
                    }
                    try out.append(gpa, ']');
                } else {
                    try sse.appendJsonString(gpa, out, node.content orelse "");
                }
                try out.append(gpa, '}');
            },
            .compact => {
                try out.appendSlice(gpa, "{\"role\":\"user\",\"content\":");
                try sse.appendJsonString(gpa, out, node.content orelse "");
                try out.append(gpa, '}');
            },
            .assistant => {
                try out.appendSlice(gpa, "{\"role\":\"assistant\",\"content\":");
                if (node.content) |c| {
                    try sse.appendJsonString(gpa, out, c);
                } else {
                    try out.appendSlice(gpa, "null");
                }
                if (node.tool_calls.len > 0) {
                    try out.appendSlice(gpa, ",\"tool_calls\":[");
                    for (node.tool_calls, 0..) |tc, ci| {
                        if (ci > 0) try out.append(gpa, ',');
                        try out.appendSlice(gpa, "{\"id\":");
                        try sse.appendJsonString(gpa, out, tc.id);
                        try out.appendSlice(gpa, ",\"type\":\"function\",\"function\":{\"name\":");
                        try sse.appendJsonString(gpa, out, tc.name);
                        try out.appendSlice(gpa, ",\"arguments\":");
                        try sse.appendJsonString(gpa, out, tc.arguments);
                        try out.appendSlice(gpa, "}}");
                    }
                    try out.append(gpa, ']');
                }
                try out.append(gpa, '}');
            },
            .tool => {
                try out.appendSlice(gpa, "{\"role\":\"tool\",\"tool_call_id\":");
                try sse.appendJsonString(gpa, out, node.call_id orelse "");
                try out.appendSlice(gpa, ",\"content\":");
                try sse.appendJsonString(gpa, out, node.content orelse "");
                try out.append(gpa, '}');
            },
        }
    }
    try out.appendSlice(gpa, "]}");
}

/// Scripted reply returned by `MockClient` in unit tests.
pub const MockReply = struct {
    content: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const protocol.ToolCall = &.{},
    prompt_tokens: u32 = 32,
    completion_tokens: u32 = 12,
    cached_tokens: u32 = 16,
};

/// Deterministic in-memory LLM stub for testing `core.AgentLoop`.
pub const MockClient = struct {
    replies: []const MockReply,
    cursor: usize = 0,
    calls_seen: u32 = 0,
    evictions_seen: u32 = 0,
    vram_calls_seen: u32 = 0,

    /// Returns the generic `Client` handle backed by this `MockClient`.
    pub fn client(self: *MockClient) Client {
        return .{
            .ctx = self,
            .completeStreamFn = completeStreamErased,
            .evictNamespaceFn = evictErased,
            .setVramFreeMibFn = vramErased,
        };
    }

    fn evictErased(ctx: *anyopaque, _: Allocator, _: []const u8) bool {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        self.evictions_seen += 1;
        return true;
    }

    fn vramErased(ctx: *anyopaque, _: Allocator, _: ?u64, _: bool) bool {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        self.vram_calls_seen += 1;
        return true;
    }

    fn completeStreamErased(
        ctx: *anyopaque,
        gpa: Allocator,
        _: ChatRequest,
        sink: ?DeltaSink,
        cancel_flag: *const std.atomic.Value(bool),
    ) Error!CompletionResult {
        const self: *MockClient = @ptrCast(@alignCast(ctx));
        if (cancel_flag.load(.acquire)) return error.Cancelled;
        if (self.cursor >= self.replies.len) return error.NoMockReply;
        const r = self.replies[self.cursor];
        self.cursor += 1;
        self.calls_seen += 1;

        if (sink) |s| {
            if (r.reasoning.len > 0) s.onReasoning(r.reasoning);
            if (r.content.len > 0) s.onContent(r.content);
        }

        const out_calls = try gpa.alloc(CompletionResult.OwnedToolCall, r.tool_calls.len);
        errdefer gpa.free(out_calls);
        var built: usize = 0;
        errdefer {
            for (out_calls[0..built]) |*c| c.deinit(gpa);
        }
        for (r.tool_calls, 0..) |tc, i| {
            out_calls[i] = .{
                .id = try gpa.dupe(u8, tc.id),
                .name = try gpa.dupe(u8, tc.name),
                .arguments = try gpa.dupe(u8, tc.arguments),
            };
            built = i + 1;
        }
        return .{
            .content = try gpa.dupe(u8, r.content),
            .reasoning = try gpa.dupe(u8, r.reasoning),
            .tool_calls = out_calls,
            .prompt_tokens = r.prompt_tokens,
            .completion_tokens = r.completion_tokens,
            .cached_tokens = r.cached_tokens,
        };
    }
};

test {
    _ = sse;
}

test "encodeChatRequestBody produces valid JSON with neutrino extensions" {
    const gpa = std.testing.allocator;
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n0", .kind = .meta, .cwd = "/tmp" },
        .{ .id = "n1", .parent = "n0", .kind = .system, .content = "You are tau." },
        .{ .id = "n2", .parent = "n1", .kind = .user, .content = "Hi" },
    };
    const allowed = [_][]const u8{"read"};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encodeChatRequestBody(gpa, &out, .{
        .model = "qwen4-35b-a3b",
        .nodes = &nodes,
        .tool_mode = "required",
        .allowed_tools = &allowed,
        .cache_namespace = "tau-s1",
    });

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.items, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("required", obj.get("tool_mode").?.string);
    try std.testing.expectEqualStrings("tau-s1", obj.get("cache_namespace").?.string);
    try std.testing.expectEqual(@as(usize, 2), obj.get("messages").?.array.items.len);
}
