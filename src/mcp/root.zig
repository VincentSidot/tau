//! Minimal JSON-RPC 2.0 MCP (Model Context Protocol) stdio client (`M4`).
//! Connects `tau` to external knowledge/tool servers such as `kerr` over
//! newline-delimited JSON on stdin/stdout with zero external dependencies.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");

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

/// One resource advertised by an MCP server via `resources/list` (`#110`).
pub const ResourceInfo = struct {
    uri: []u8,
    name: []u8,
    title: ?[]u8 = null,
    description: ?[]u8 = null,
    last_modified: ?[]u8 = null,

    /// Releases owned strings.
    pub fn deinit(self: *ResourceInfo, gpa: Allocator) void {
        gpa.free(self.uri);
        gpa.free(self.name);
        if (self.title) |t| gpa.free(t);
        if (self.description) |d| gpa.free(d);
        if (self.last_modified) |lm| gpa.free(lm);
    }

    /// Returns the preferred human title (`title`, falling back to `description`, else `null`).
    pub fn displayTitle(self: *const ResourceInfo) ?[]const u8 {
        if (self.title) |t| {
            if (std.mem.trim(u8, t, " \t\r\n").len > 0) return t;
        }
        if (self.description) |d| {
            if (std.mem.trim(u8, d, " \t\r\n").len > 0) return d;
        }
        return null;
    }
};

/// Optional per-call metadata and revision tracking parameters (`#62`).
pub const CallOptions = struct {
    /// Optional raw JSON object attached as `params._meta` on `tools/call`.
    meta_json: ?[]const u8 = null,
    /// Optional key inspected inside `result._meta` for instruction revision tracking
    /// (e.g. `"kerr/instructions_rev"`). When `null`, matches `"*/instructions_rev"`.
    instructions_rev_key: ?[]const u8 = null,
};

/// Multimodal response returned by `Client.callToolMultimodal`.
pub const CallResult = struct {
    output: []u8,
    images: [][]u8 = &.{},
    /// True when the MCP server flagged a tool-level error via `result.isError: true` (`#58`).
    is_error: bool = false,
    /// Optional `result._meta["<server>/instructions_rev"]` returned by the server (`#62`).
    instructions_rev: ?[]u8 = null,

    /// Releases owned text output, image URIs, and optional `instructions_rev`.
    pub fn deinit(self: *CallResult, gpa: Allocator) void {
        gpa.free(self.output);
        for (self.images) |img| gpa.free(img);
        if (self.images.len > 0) gpa.free(self.images);
        if (self.instructions_rev) |rev| gpa.free(rev);
    }
};

/// Errors returned by the MCP stdio bridge.
pub const Error = error{
    OutOfMemory,
    SpawnFailed,
    IoFailed,
    Timeout,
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
    /// Optional deadline (monotonic ns) enforced by `readLine` during bounded startup (`#86`).
    read_deadline_ns: ?i96 = null,
    /// Optional server-provided instructions (e.g. `kerr` essential knowledge).
    instructions: ?[]u8 = null,
    /// Optional instruction revision from `initialize` `result._meta` (`#62`).
    instructions_rev: ?[]u8 = null,
    /// Optional server title from `initialize` `result.serverInfo.title` (`#86`).
    server_title: ?[]u8 = null,
    /// Optional server description from `initialize` `result.serverInfo.description` (`#86`).
    server_description: ?[]u8 = null,
    /// Set to `true` when `notifications/tools/list_changed` is observed from the server (`#62`).
    tools_list_changed: bool = false,
    /// Set to `true` when `initialize` advertises `capabilities.resources.subscribe == true` (`#110`).
    resources_subscribe: bool = false,
    /// Set to `true` when `notifications/resources/updated` is observed (`#110`).
    resources_updated: bool = false,
    /// Set to `true` when `notifications/resources/list_changed` is observed (`#110`).
    resources_list_changed: bool = false,

    /// Spawns `argv` in `cwd` and completes the MCP `initialize` handshake.
    pub fn connect(gpa: Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8) Error!Client {
        return connectWithTimeout(gpa, io, argv, cwd, null);
    }

    /// Spawns `argv` in `cwd` and completes `initialize`, aborting with `error.Timeout`
    /// if `timeout_ms` elapses before the handshake finishes (`#86`).
    pub fn connectWithTimeout(
        gpa: Allocator,
        io: std.Io,
        argv: []const []const u8,
        cwd: []const u8,
        timeout_ms: ?u64,
    ) Error!Client {
        const child = std.process.spawn(io, .{
            .argv = argv,
            .cwd = if (cwd.len > 0) .{ .path = cwd } else .inherit,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return error.SpawnFailed;

        const deadline_ns: ?i96 = if (timeout_ms) |ms|
            std.Io.Clock.awake.now(io).nanoseconds + @as(i96, @intCast(ms)) * std.time.ns_per_ms
        else
            null;

        var c: Client = .{
            .gpa = gpa,
            .io = io,
            .child = child,
            .read_deadline_ns = deadline_ns,
        };
        errdefer c.deinit();

        const init_params =
            "{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"tau\",\"version\":\"" ++
            protocol.version ++
            "\"}}";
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
                    if (res.object.get("serverInfo")) |siv| {
                        if (siv == .object) {
                            if (siv.object.get("title")) |tv| {
                                if (tv == .string and tv.string.len > 0) c.server_title = try gpa.dupe(u8, tv.string);
                            }
                            if (siv.object.get("description")) |dv| {
                                if (dv == .string and dv.string.len > 0) c.server_description = try gpa.dupe(u8, dv.string);
                            }
                        }
                    }
                    if (res.object.get("capabilities")) |cap_v| {
                        if (cap_v == .object) {
                            if (cap_v.object.get("resources")) |res_cap| {
                                if (res_cap == .object) {
                                    if (res_cap.object.get("subscribe")) |sub_v| {
                                        if (sub_v == .bool and sub_v.bool) c.resources_subscribe = true;
                                    }
                                }
                            }
                        }
                    }
                    c.instructions_rev = try extractInstructionsRev(gpa, res.object, null);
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
        if (self.instructions_rev) |rev| {
            self.gpa.free(rev);
            self.instructions_rev = null;
        }
        if (self.server_title) |t| {
            self.gpa.free(t);
            self.server_title = null;
        }
        if (self.server_description) |d| {
            self.gpa.free(d);
            self.server_description = null;
        }
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        self.child.kill(self.io);
    }

    /// Returns and clears whether the server emitted `notifications/tools/list_changed` (`#62`).
    pub fn takeToolsListChanged(self: *Client) bool {
        const changed = self.tools_list_changed;
        self.tools_list_changed = false;
        return changed;
    }

    /// Returns and clears whether the server emitted `notifications/resources/updated` (`#110`).
    pub fn takeResourcesUpdated(self: *Client) bool {
        const changed = self.resources_updated;
        self.resources_updated = false;
        return changed;
    }

    /// Returns and clears whether the server emitted `notifications/resources/list_changed` (`#110`).
    pub fn takeResourcesListChanged(self: *Client) bool {
        const changed = self.resources_list_changed;
        self.resources_list_changed = false;
        return changed;
    }

    /// Returns and clears whether any resource change notification arrived (`#110`).
    pub fn takeResourcesChanged(self: *Client) bool {
        const u = self.takeResourcesUpdated();
        const l = self.takeResourcesListChanged();
        return u or l;
    }

    /// Non-blocking check for any asynchronous JSON-RPC notifications already queued on
    /// stdout (e.g. `notifications/tools/list_changed` pushed while idle, `#62`).
    pub fn pollNotifications(self: *Client) void {
        if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return;
        const stdout_f = self.child.stdout orelse return;
        var guard: usize = 0;
        while (guard < 64) : (guard += 1) {
            if (std.mem.findScalar(u8, self.read_buf[self.read_pos..self.read_end], '\n')) |nl| {
                const seg = self.read_buf[self.read_pos .. self.read_pos + nl];
                self.read_pos += nl + 1;
                const trimmed = std.mem.trim(u8, seg, " \t\r");
                if (trimmed.len > 0) self.handleNotificationLine(trimmed);
                continue;
            }
            var pfd = [_]std.posix.pollfd{.{
                .fd = stdout_f.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, 0) catch return;
            if (ready <= 0 or (pfd[0].revents & std.posix.POLL.IN) == 0) return;

            if (self.read_pos > 0 and self.read_pos < self.read_end) {
                const rem = self.read_end - self.read_pos;
                std.mem.copyForwards(u8, self.read_buf[0..rem], self.read_buf[self.read_pos..self.read_end]);
                self.read_pos = 0;
                self.read_end = rem;
            } else if (self.read_pos >= self.read_end) {
                self.read_pos = 0;
                self.read_end = 0;
            }
            if (self.read_end >= self.read_buf.len) return;
            const n = stdout_f.readStreaming(self.io, &.{self.read_buf[self.read_end..]}) catch return;
            if (n == 0) return;
            self.read_end += n;
        }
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

    /// Fetches available resources via `resources/list` (following optional `nextCursor`
    /// pagination up to 16 pages, `#110`). Caller owns slice and each `ResourceInfo`.
    pub fn listResources(self: *Client) Error![]ResourceInfo {
        var out: std.ArrayList(ResourceInfo) = .empty;
        errdefer {
            for (out.items) |*r| r.deinit(self.gpa);
            out.deinit(self.gpa);
        }

        var cursor: ?[]u8 = null;
        defer if (cursor) |cur| self.gpa.free(cur);

        var page: usize = 0;
        while (page < 16) : (page += 1) {
            const params = if (cursor) |cur| blk: {
                const cur_json = try std.json.Stringify.valueAlloc(self.gpa, cur, .{});
                defer self.gpa.free(cur_json);
                break :blk try self.gpa.print("{{\"cursor\":{s}}}", .{cur_json});
            } else try self.gpa.dupe(u8, "{}");
            defer self.gpa.free(params);

            const resp_line = try self.rpc("resources/list", params);
            defer self.gpa.free(resp_line);

            const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_line, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.ProtocolError,
            };
            defer parsed.deinit();
            if (parsed.value != .object) return error.ProtocolError;
            if (parsed.value.object.get("error") != null) return error.ServerError;
            const res = parsed.value.object.get("result") orelse return error.ProtocolError;
            if (res != .object) return error.ProtocolError;

            if (res.object.get("resources")) |res_val| {
                if (res_val != .array) return error.ProtocolError;
                for (res_val.array.items) |item| {
                    if (item != .object) continue;
                    const uri_v = item.object.get("uri") orelse continue;
                    if (uri_v != .string or uri_v.string.len == 0) continue;

                    const name_s: []const u8 = if (item.object.get("name")) |nv|
                        (if (nv == .string and nv.string.len > 0) nv.string else uri_v.string)
                    else
                        uri_v.string;

                    const title_c: ?[]u8 = if (item.object.get("title")) |tv|
                        (if (tv == .string and tv.string.len > 0) try self.gpa.dupe(u8, tv.string) else null)
                    else
                        null;
                    errdefer if (title_c) |t| self.gpa.free(t);

                    const desc_c: ?[]u8 = if (item.object.get("description")) |dv|
                        (if (dv == .string and dv.string.len > 0) try self.gpa.dupe(u8, dv.string) else null)
                    else
                        null;
                    errdefer if (desc_c) |d| self.gpa.free(d);

                    const lm_c = try extractResourceLastModified(self.gpa, item.object);
                    errdefer if (lm_c) |lm| self.gpa.free(lm);

                    const uri_c = try self.gpa.dupe(u8, uri_v.string);
                    errdefer self.gpa.free(uri_c);
                    const name_c = try self.gpa.dupe(u8, name_s);
                    errdefer self.gpa.free(name_c);

                    try out.append(self.gpa, .{
                        .uri = uri_c,
                        .name = name_c,
                        .title = title_c,
                        .description = desc_c,
                        .last_modified = lm_c,
                    });
                }
            }

            if (cursor) |old| {
                self.gpa.free(old);
                cursor = null;
            }
            if (res.object.get("nextCursor")) |nc| {
                if (nc == .string and nc.string.len > 0) {
                    cursor = try self.gpa.dupe(u8, nc.string);
                    continue;
                }
            }
            break;
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// Subscribes to change notifications for `uri` via `resources/subscribe` (`#110`).
    pub fn subscribeResource(self: *Client, uri: []const u8) Error!void {
        const uri_json = try std.json.Stringify.valueAlloc(self.gpa, uri, .{});
        defer self.gpa.free(uri_json);
        const params = try self.gpa.print("{{\"uri\":{s}}}", .{uri_json});
        defer self.gpa.free(params);

        const resp_line = try self.rpc("resources/subscribe", params);
        defer self.gpa.free(resp_line);

        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, resp_line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProtocolError,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.ProtocolError;
        if (parsed.value.object.get("error") != null) return error.ServerError;
    }

    /// Invokes `tools/call` for `tool_name` with raw JSON object `arguments_json`
    /// and returns concatenated text content (caller frees).
    pub fn callTool(self: *Client, tool_name: []const u8, arguments_json: []const u8) Error![]u8 {
        const res = try self.callToolMultimodal(tool_name, arguments_json);
        for (res.images) |img| self.gpa.free(img);
        if (res.images.len > 0) self.gpa.free(res.images);
        if (res.instructions_rev) |rev| self.gpa.free(rev);
        return res.output;
    }

    /// Invokes `tools/call` and extracts both text blocks and MCP `type: "image"` blocks
    /// (converted to `data:<mimeType>;base64,<data>` URIs for VLM tool nodes).
    pub fn callToolMultimodal(self: *Client, tool_name: []const u8, arguments_json: []const u8) Error!CallResult {
        return self.callToolWithOptions(tool_name, arguments_json, .{});
    }

    /// Invokes `tools/call` with optional `params._meta` and `result._meta` revision extraction (`#62`).
    pub fn callToolWithOptions(
        self: *Client,
        tool_name: []const u8,
        arguments_json: []const u8,
        options: CallOptions,
    ) Error!CallResult {
        const args_slice = if (std.mem.trim(u8, arguments_json, " \t\r\n").len > 0) arguments_json else "{}";
        const name_json = try std.json.Stringify.valueAlloc(self.gpa, tool_name, .{});
        defer self.gpa.free(name_json);
        const params = if (options.meta_json) |mj|
            (if (mj.len > 0)
                try self.gpa.print("{{\"name\":{s},\"arguments\":{s},\"_meta\":{s}}}", .{ name_json, args_slice, mj })
            else
                try self.gpa.print("{{\"name\":{s},\"arguments\":{s}}}", .{ name_json, args_slice }))
        else
            try self.gpa.print("{{\"name\":{s},\"arguments\":{s}}}", .{ name_json, args_slice });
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
        const instructions_rev = try extractInstructionsRev(self.gpa, res.object, options.instructions_rev_key);
        errdefer if (instructions_rev) |rev| self.gpa.free(rev);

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
            .instructions_rev = instructions_rev,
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
                } else {
                    self.recordNotification(parsed.value.object);
                }
            }
            self.gpa.free(line);
        }
        return error.ProtocolError;
    }

    fn handleNotificationLine(self: *Client, trimmed: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.gpa, trimmed, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value == .object and parsed.value.object.get("id") == null) {
            self.recordNotification(parsed.value.object);
        }
    }

    fn recordNotification(self: *Client, obj: std.json.ObjectMap) void {
        const mv = obj.get("method") orelse return;
        if (mv != .string) return;
        if (std.mem.eql(u8, mv.string, "notifications/tools/list_changed")) {
            self.tools_list_changed = true;
        } else if (std.mem.eql(u8, mv.string, "notifications/resources/updated")) {
            self.resources_updated = true;
        } else if (std.mem.eql(u8, mv.string, "notifications/resources/list_changed")) {
            self.resources_list_changed = true;
        }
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
                if (self.read_deadline_ns) |dl| {
                    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
                        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
                        if (now >= dl) return error.Timeout;
                        const rem_ms: i32 = @intCast(@min(@as(i96, std.math.maxInt(i32)), @divTrunc(dl - now + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
                        var pfds = [_]std.posix.pollfd{.{
                            .fd = stdout_f.handle,
                            .events = std.posix.POLL.IN,
                            .revents = 0,
                        }};
                        const prc = std.posix.poll(&pfds, @max(rem_ms, 1)) catch return error.IoFailed;
                        if (prc == 0) return error.Timeout;
                    }
                }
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

fn extractInstructionsRev(
    gpa: Allocator,
    result_obj: std.json.ObjectMap,
    expected_key: ?[]const u8,
) Allocator.Error!?[]u8 {
    const meta_val = result_obj.get("_meta") orelse return null;
    if (meta_val != .object) return null;

    if (expected_key) |k| {
        const val = meta_val.object.get(k) orelse return null;
        return formatRevValue(gpa, val);
    }
    var it = meta_val.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "instructions_rev") or std.mem.endsWith(u8, key, "/instructions_rev")) {
            return formatRevValue(gpa, entry.value_ptr.*);
        }
    }
    return null;
}

fn extractResourceLastModified(gpa: Allocator, obj: std.json.ObjectMap) Allocator.Error!?[]u8 {
    if (obj.get("annotations")) |ann| {
        if (ann == .object) {
            if (ann.object.get("lastModified")) |v| {
                if (try formatRevValue(gpa, v)) |s| return s;
            }
            if (ann.object.get("last_modified")) |v| {
                if (try formatRevValue(gpa, v)) |s| return s;
            }
        }
    }
    if (obj.get("lastModified")) |v| {
        if (try formatRevValue(gpa, v)) |s| return s;
    }
    if (obj.get("last_modified")) |v| {
        if (try formatRevValue(gpa, v)) |s| return s;
    }
    return null;
}

fn formatRevValue(gpa: Allocator, val: std.json.Value) Allocator.Error!?[]u8 {
    return switch (val) {
        .string => |s| if (s.len > 0) try gpa.dupe(u8, s) else null,
        .integer => |n| try gpa.print("{d}", .{n}),
        .number_string => |s| if (s.len > 0) try gpa.dupe(u8, s) else null,
        .float => |f| try gpa.print("{d}", .{f}),
        else => null,
    };
}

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

test "MCP Client sends clientInfo/version, params._meta, reads instructions_rev and list_changed (#62)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      case "$line" in
        \\        *'"clientInfo":{"name":"tau","version":"'*)
        \\          printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","instructions":"v1","_meta":{"kerr/instructions_rev":"1"}}}\n'
        \\          ;;
        \\        *)
        \\          printf '{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"missing clientInfo"}}\n'
        \\          ;;
        \\      esac
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      printf '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}\n'
        \\      case "$line" in
        \\        *'"_meta":{"kerr/source":{"kind":"tau-session","id":"s-1","model":"qwen4"}}'*)
        \\          printf '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"meta-ok"}],"_meta":{"kerr/instructions_rev":2}}}\n'
        \\          ;;
        \\        *)
        \\          printf '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"no-meta"}]}}\n'
        \\          ;;
        \\      esac
        \\      ;;
        \\  esac
        \\done
    ;

    var client = try Client.connect(gpa, io, &.{ "/bin/sh", "-c", mock_script }, "/tmp");
    defer client.deinit();
    try std.testing.expectEqualStrings("v1", client.instructions.?);
    try std.testing.expectEqualStrings("1", client.instructions_rev.?);
    try std.testing.expect(!client.takeToolsListChanged());

    var res = try client.callToolWithOptions("propose", "{}", .{
        .meta_json = "{\"kerr/source\":{\"kind\":\"tau-session\",\"id\":\"s-1\",\"model\":\"qwen4\"}}",
        .instructions_rev_key = "kerr/instructions_rev",
    });
    defer res.deinit(gpa);
    try std.testing.expectEqualStrings("meta-ok", res.output);
    try std.testing.expectEqualStrings("2", res.instructions_rev.?);
    try std.testing.expect(client.takeToolsListChanged());
    try std.testing.expect(!client.takeToolsListChanged());
}

test "MCP Client parses capabilities.resources.subscribe, lists/subscribes resources, and tracks notifications (#110)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05","capabilities":{"resources":{"subscribe":true,"listChanged":true}},"instructions":"Essential rules."}}\n'
        \\      ;;
        \\    *'"method":"resources/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"resources":[{"uri":"kb://entry/eng","name":"engineering-principles","title":"Engineering principles","annotations":{"lastModified":"2026-12-29T10:00:00Z"}},{"uri":"kb://entry/ops","name":"ops-rules","description":"Ops rules","lastModified":"2026-12-29T11:00:00Z"}]}}\n'
        \\      ;;
        \\    *'"method":"resources/subscribe"'*)
        \\      printf '{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"kb://entry/eng"}}\n'
        \\      printf '{"jsonrpc":"2.0","id":3,"result":{}}\n'
        \\      printf '{"jsonrpc":"2.0","method":"notifications/resources/list_changed"}\n'
        \\      ;;
        \\  esac
        \\done
    ;

    var client = try Client.connect(gpa, io, &.{ "/bin/sh", "-c", mock_script }, "/tmp");
    defer client.deinit();
    try std.testing.expect(client.resources_subscribe);

    const res = try client.listResources();
    defer {
        for (res) |*r| r.deinit(gpa);
        gpa.free(res);
    }
    try std.testing.expectEqual(@as(usize, 2), res.len);
    try std.testing.expectEqualStrings("kb://entry/eng", res[0].uri);
    try std.testing.expectEqualStrings("engineering-principles", res[0].name);
    try std.testing.expectEqualStrings("Engineering principles", res[0].displayTitle().?);
    try std.testing.expectEqualStrings("2026-12-29T10:00:00Z", res[0].last_modified.?);
    try std.testing.expectEqualStrings("Ops rules", res[1].displayTitle().?);
    try std.testing.expectEqualStrings("2026-12-29T11:00:00Z", res[1].last_modified.?);

    try client.subscribeResource("kb://entry/eng");
    try std.testing.expect(client.takeResourcesUpdated());
    try std.testing.expect(!client.takeResourcesUpdated());

    // Give child a moment to flush the trailing list_changed notification, then poll.
    try io.sleep(.fromMilliseconds(20), .awake);
    client.pollNotifications();
    try std.testing.expect(client.takeResourcesListChanged());
    try std.testing.expect(!client.takeResourcesChanged());
}
