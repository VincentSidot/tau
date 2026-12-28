//! Minimal JSON-RPC 2.0 MCP (Model Context Protocol) stdio client (`M4`).
//! Connects `tau` to external knowledge/tool servers such as `kerr` over
//! newline-delimited JSON on stdin/stdout with zero external dependencies.

const std = @import("std");

const log = std.log.scoped(.mcp);
const Allocator = std.mem.Allocator;

/// One tool advertised by an MCP server via `tools/list`.
pub const ToolInfo = struct {
    name: []u8,
    description: []u8,
    input_schema_json: []u8,

    /// Releases owned strings.
    pub fn deinit(self: *ToolInfo, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.input_schema_json);
    }
};

/// Multimodal response returned by `Client.callToolMultimodal`.
pub const CallResult = struct {
    output: []u8,
    images: [][]u8 = &.{},
    /// True when the MCP server flagged a tool-level error via `result.isError: true` (`#58`).
    is_error: bool = false,

    /// Releases owned text output and any `data:<mime>;base64,...` image URIs.
    pub fn deinit(self: *CallResult, gpa: Allocator) void {
        gpa.free(self.output);
        for (self.images) |img| gpa.free(img);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

/// Errors returned by the MCP stdio bridge.
pub const Error = error{
    OutOfMemory,
    SpawnFailed,
    IoFailed,
    ProtocolError,
    ServerError,
};

/// Active stdio MCP client bound to one child server process.
pub const Client = struct {
    gpa: Allocator,
    io: std.Io,
    child: std.process.Child,
    next_id: u32 = 1,
    /// Buffered stdout reader state (avoids 1-byte read syscalls on large MCP responses).
    read_buf: [4096]u8 = undefined,
    read_pos: usize = 0,
    read_end: usize = 0,
    /// Optional server-provided instructions (e.g. `kerr` essential knowledge).
    instructions: ?[]u8 = null,

    /// Spawns `argv` in `cwd` and completes the MCP `initialize` handshake.
    pub fn connect(gpa: Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8) Error!Client {
        var child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return error.SpawnFailed;
        errdefer child.kill(io);

        var c: Client = .{
            .gpa = gpa,
            .io = io,
            .child = child,
        };
        errdefer c.deinit();

        const init_params =
            \\{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"tau","version":"0.2.0"}}
        ;
        const resp_line = try c.rpc("initialize", init_params);
        defer gpa.free(resp_line);

        const parsed = std.json.parseFromSlice(std.json.Value, gpa, resp_line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProtocolError,
        };
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("result")) |res| {
                if (res == .object) {
                    if (res.object.get("instructions")) |iv| {
                        if (iv == .string and iv.string.len > 0) {
                            c.instructions = try gpa.dupe(u8, iv.string);
                        }
                    }
                }
            }
        }

        // Send notifications/initialized (no response expected).
        try c.writeLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        return c;
    }

    /// Terminates the MCP child process and frees cached instructions.
    pub fn deinit(self: *Client) void {
        if (self.instructions) |inst| {
            self.gpa.free(inst);
            self.instructions = null;
        }
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        self.child.kill(self.io);
    }

    /// Fetches available tools via `tools/list`. Caller owns slice and each `ToolInfo`.
    pub fn listTools(self: *Client) Error![]ToolInfo {
        const resp_line = try self.rpc("tools/list", "{}");
        defer self.gpa.free(resp_line);

        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProtocolError,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.ProtocolError;
        const res = parsed.value.object.get("result") orelse return error.ProtocolError;
        if (res != .object) return error.ProtocolError;
        const tools_val = res.object.get("tools") orelse return try self.gpa.alloc(ToolInfo, 0);
        if (tools_val != .array) return error.ProtocolError;

        var out: std.ArrayList(ToolInfo) = .empty;
        errdefer {
            for (out.items) |*t| t.deinit(self.gpa);
            out.deinit(self.gpa);
        }

        for (tools_val.array.items) |item| {
            if (item != .object) continue;
            const name_v = item.object.get("name") orelse continue;
            if (name_v != .string or name_v.string.len == 0) continue;
            const desc_s: []const u8 = if (item.object.get("description")) |dv|
                (if (dv == .string) dv.string else "")
            else
                "";
            const schema_json: []u8 = if (item.object.get("inputSchema")) |sv|
                try std.json.Stringify.valueAlloc(self.gpa, sv, .{})
            else
                try self.gpa.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
            errdefer self.gpa.free(schema_json);

            const name_c = try self.gpa.dupe(u8, name_v.string);
            errdefer self.gpa.free(name_c);
            const desc_c = try self.gpa.dupe(u8, desc_s);
            errdefer self.gpa.free(desc_c);
            try out.append(self.gpa, .{
                .name = name_c,
                .description = desc_c,
                .input_schema_json = schema_json,
            });
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// Invokes `tools/call` for `tool_name` with raw JSON object `arguments_json`
    /// and returns concatenated text content (caller frees).
    pub fn callTool(self: *Client, tool_name: []const u8, arguments_json: []const u8) Error![]u8 {
        const res = try self.callToolMultimodal(tool_name, arguments_json);
        for (res.images) |img| self.gpa.free(img);
        if (res.images.len > 0) self.gpa.free(res.images);
        return res.output;
    }

    /// Invokes `tools/call` and extracts both text blocks and MCP `type: "image"` blocks
    /// (converted to `data:<mimeType>;base64,<data>` URIs for VLM tool nodes).
    pub fn callToolMultimodal(self: *Client, tool_name: []const u8, arguments_json: []const u8) Error!CallResult {
        const args_slice = if (std.mem.trim(u8, arguments_json, " \t\r\n").len > 0) arguments_json else "{}";
        const name_json = try std.json.Stringify.valueAlloc(self.gpa, tool_name, .{});
        defer self.gpa.free(name_json);
        const params = try self.gpa.print("{{\"name\":{s},\"arguments\":{s}}}", .{ name_json, args_slice });
        defer self.gpa.free(params);

        const resp_line = try self.rpc("tools/call", params);
        defer self.gpa.free(resp_line);

        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProtocolError,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.ProtocolError;
        if (parsed.value.object.get("error")) |ev| {
            if (ev == .object) {
                if (ev.object.get("message")) |mv| {
                    if (mv == .string) log.warn("mcp tools/call error: {s}", .{mv.string});
                }
            }
            return error.ServerError;
        }
        const res = parsed.value.object.get("result") orelse return error.ProtocolError;
        if (res != .object) return error.ProtocolError;

        const is_error: bool = if (res.object.get("isError")) |ie|
            (ie == .bool and ie.bool)
        else
            false;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        var imgs: std.ArrayList([]u8) = .empty;
        errdefer {
            for (imgs.items) |im| self.gpa.free(im);
            imgs.deinit(self.gpa);
        }
        if (res.object.get("content")) |cv| {
            if (cv == .array) {
                for (cv.array.items) |part| {
                    if (part != .object) continue;
                    const ptype = if (part.object.get("type")) |tv|
                        (if (tv == .string) tv.string else "")
                    else
                        "";
                    if (std.mem.eql(u8, ptype, "image")) {
                        if (part.object.get("data")) |dv| {
                            if (dv == .string and dv.string.len > 0) {
                                const mime = if (part.object.get("mimeType")) |mv|
                                    (if (mv == .string and mv.string.len > 0) mv.string else "image/png")
                                else
                                    "image/png";
                                const uri = if (std.mem.startsWith(u8, dv.string, "data:"))
                                    try self.gpa.dupe(u8, dv.string)
                                else
                                    try self.gpa.print("data:{s};base64,{s}", .{ mime, dv.string });
                                errdefer self.gpa.free(uri);
                                try imgs.append(self.gpa, uri);
                            }
                        }
                        continue;
                    }
                    if (part.object.get("text")) |tv| {
                        if (tv == .string and tv.string.len > 0) {
                            if (out.items.len > 0) try out.append(self.gpa, '\n');
                            try out.appendSlice(self.gpa, tv.string);
                        }
                    }
                }
            }
        }
        const text_owned = try out.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(text_owned);
        return .{
            .output = text_owned,
            .images = try imgs.toOwnedSlice(self.gpa),
            .is_error = is_error,
        };
    }

    fn rpc(self: *Client, method: []const u8, params_json: []const u8) Error![]u8 {
        const id = self.next_id;
        self.next_id += 1;

        const req = try self.gpa.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
            .{ id, method, params_json },
        );
        defer self.gpa.free(req);
        try self.writeLine(req);

        // Read lines until we get the response carrying our matching `id`.
        var guard: usize = 0;
        while (guard < 64) : (guard += 1) {
            const line = try self.readLine();
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) {
                self.gpa.free(line);
                continue;
            }
            const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, trimmed, .{}) catch {
                self.gpa.free(line);
                continue;
            };
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("id")) |idv| {
                    if (idv == .integer and idv.integer == id) return line;
                }
            }
            self.gpa.free(line);
        }
        return error.ProtocolError;
    }

    fn writeLine(self: *Client, line: []const u8) Error!void {
        const stdin_f = self.child.stdin orelse return error.IoFailed;
        var wbuf: [4096]u8 = undefined;
        var sw = stdin_f.writer(self.io, &wbuf);
        sw.interface.writeAll(line) catch return error.IoFailed;
        sw.interface.writeAll("\n") catch return error.IoFailed;
        sw.interface.flush() catch return error.IoFailed;
    }

    fn readLine(self: *Client) Error![]u8 {
        const stdout_f = self.child.stdout orelse return error.IoFailed;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        while (true) {
            if (self.read_pos >= self.read_end) {
                const n = stdout_f.readStreaming(self.io, &.{&self.read_buf}) catch return error.IoFailed;
                if (n == 0) {
                    if (out.items.len == 0) return error.IoFailed;
                    break;
                }
                self.read_pos = 0;
                self.read_end = n;
            }
            const chunk = self.read_buf[self.read_pos..self.read_end];
            if (std.mem.findScalar(u8, chunk, '\n')) |nl| {
                const seg = chunk[0..nl];
                const trimmed = if (seg.len > 0 and seg[seg.len - 1] == '\r') seg[0 .. seg.len - 1] else seg;
                try out.appendSlice(self.gpa, trimmed);
                self.read_pos += nl + 1;
                break;
            }
            try out.appendSlice(self.gpa, chunk);
            self.read_pos = self.read_end;
            if (out.items.len > 4 << 20) return error.ProtocolError;
        }
        return out.toOwnedSlice(self.gpa);
    }
};

test "MCP stdio Client completes initialize, tools/list, and tools/call against shell mock" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"Kerr KB active."}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"search","description":"Search kerr KB","inputSchema":{"type":"object","properties":{"q":{"type":"string"}}}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"Hit: neutrino-kv-architecture"}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;

    var client = try Client.connect(gpa, io, &.{ "/bin/sh", "-c", mock_script }, "/tmp");
    defer client.deinit();
    try std.testing.expectEqualStrings("Kerr KB active.", client.instructions.?);

    const list = try client.listTools();
    defer {
        for (list) |*t| t.deinit(gpa);
        gpa.free(list);
    }
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqualStrings("search", list[0].name);

    const res = try client.callTool("search", "{\"q\":\"kv\"}");
    defer gpa.free(res);
    try std.testing.expectEqualStrings("Hit: neutrino-kv-architecture", res);
}

test "MCP callToolMultimodal extracts text and image content blocks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"crop ok"},{"type":"image","mimeType":"image/png","data":"AAAA"}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;

    var client = try Client.connect(gpa, io, &.{ "/bin/sh", "-c", mock_script }, "/tmp");
    defer client.deinit();

    var res = try client.callToolMultimodal("crop", "{}");
    defer res.deinit(gpa);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("crop ok", res.output);
    try std.testing.expectEqual(@as(usize, 1), res.images.len);
    try std.testing.expectEqualStrings("data:image/png;base64,AAAA", res.images[0]);
}

test "MCP callToolMultimodal propagates result.isError without protocol error (#58)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[{"type":"text","text":"dlp_violation"}]}}\n'
        \\      ;;
        \\  esac
        \\done
    ;

    var client = try Client.connect(gpa, io, &.{ "/bin/sh", "-c", mock_script }, "/tmp");
    defer client.deinit();

    var res = try client.callToolMultimodal("knowledge", "{}");
    defer res.deinit(gpa);
    try std.testing.expect(res.is_error);
    try std.testing.expectEqualStrings("dlp_violation", res.output);
}
