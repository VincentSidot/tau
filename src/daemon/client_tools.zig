//! Daemon-side pending registry and payload parser for frontend `client_tools`
//! (HTTP/1.1 + SSE `tool_call_request` + `POST /sessions/:id/tool_result`, zero WebSocket).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const core = @import("core");

const Allocator = std.mem.Allocator;

/// Result of submitting a frontend tool callback on `POST /sessions/:id/tool_result`.
pub const SubmitStatus = enum {
    delivered,
    not_found,
    already_resolved,
    out_of_memory,
};

/// Heartbeat callback invoked every ~2 s while a turn waits on a frontend tool call
/// (detects SSE disconnect / `POLLHUP` and sends SSE `: ping\n\n` keepalive).
pub const Heartbeat = struct {
    ctx: *anyopaque,
    pingFn: *const fn (ctx: *anyopaque) void,
};

const PendingEntry = struct {
    session_id: []u8,
    call_id: []u8,
    resolved: bool = false,
    output: []u8 = &.{},
    images: [][]u8 = &.{},
    exit_code: i32 = 0,

    fn deinit(self: *PendingEntry, gpa: Allocator) void {
        gpa.free(self.session_id);
        gpa.free(self.call_id);
        if (self.output.len > 0) gpa.free(self.output);
        for (self.images) |img| gpa.free(img);
        if (self.images.len > 0) gpa.free(self.images);
    }
};

/// Thread-safe waiter registry pairing SSE `tool_call_request` calls with
/// incoming `POST /sessions/:id/tool_result` callbacks.
pub const PendingClientCalls = struct {
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    entries: std.ArrayList(PendingEntry) = .empty,

    /// Frees any remaining entries (called on daemon shutdown).
    pub fn deinit(self: *PendingClientCalls, gpa: Allocator) void {
        for (self.entries.items) |*e| e.deinit(gpa);
        self.entries.deinit(gpa);
    }

    /// Pre-registers `(session_id, call_id)` before emitting `tool_call_request`.
    pub fn register(
        self: *PendingClientCalls,
        gpa: Allocator,
        io: std.Io,
        session_id: []const u8,
        call_id: []const u8,
    ) Allocator.Error!void {
        const sid_copy = try gpa.dupe(u8, session_id);
        errdefer gpa.free(sid_copy);
        const cid_copy = try gpa.dupe(u8, call_id);
        errdefer gpa.free(cid_copy);

        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        try self.entries.append(gpa, .{
            .session_id = sid_copy,
            .call_id = cid_copy,
        });
    }

    /// Delivers a frontend tool result from `POST /sessions/:id/tool_result` and wakes waiters.
    pub fn submit(
        self: *PendingClientCalls,
        gpa: Allocator,
        io: std.Io,
        session_id: []const u8,
        req: protocol.ToolResultRequest,
    ) SubmitStatus {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        for (self.entries.items) |*e| {
            if (!std.mem.eql(u8, e.session_id, session_id)) continue;
            if (!std.mem.eql(u8, e.call_id, req.call_id)) continue;
            if (e.resolved) return .already_resolved;

            const out_copy: []u8 = if (req.output.len > 0)
                gpa.dupe(u8, req.output) catch return .out_of_memory
            else
                &.{};
            errdefer if (out_copy.len > 0) gpa.free(out_copy);

            var imgs_copy: [][]u8 = &.{};
            if (req.images.len > 0) {
                imgs_copy = gpa.alloc([]u8, req.images.len) catch return .out_of_memory;
                var filled: usize = 0;
                errdefer {
                    for (imgs_copy[0..filled]) |img| gpa.free(img);
                    gpa.free(imgs_copy);
                }
                for (req.images, 0..) |uri, i| {
                    imgs_copy[i] = gpa.dupe(u8, uri) catch return .out_of_memory;
                    filled = i + 1;
                }
            }

            e.output = out_copy;
            e.images = imgs_copy;
            e.exit_code = req.exit_code;
            e.resolved = true;
            self.cond.broadcast(io);
            return .delivered;
        }
        return .not_found;
    }

    /// Wakes all awaiting client tool calls immediately (e.g. on `POST /sessions/:id/cancel`).
    pub fn wakeAll(self: *PendingClientCalls, io: std.Io) void {
        self.mu.lockUncancelable(io);
        self.cond.broadcast(io);
        self.mu.unlock(io);
    }

    /// Removes and frees any remaining entries for `session_id` when a turn finishes.
    pub fn clearSession(self: *PendingClientCalls, gpa: Allocator, io: std.Io, session_id: []const u8) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (std.mem.eql(u8, self.entries.items[i].session_id, session_id)) {
                var removed = self.entries.swapRemove(i);
                removed.deinit(gpa);
            } else {
                i += 1;
            }
        }
    }

    /// Returns `true` if `(session_id, call_id)` is currently registered and still unanswered (`#47`).
    pub fn isPending(self: *PendingClientCalls, io: std.Io, session_id: []const u8, call_id: []const u8) bool {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        if (self.findIndexLocked(session_id, call_id)) |idx| {
            return !self.entries.items[idx].resolved;
        }
        return false;
    }

    /// Blocks until `(session_id, call_id)` resolves, times out (`timeout_ms > 0`),
    /// or `cancel_flag` trips (including SSE disconnect via `heartbeat`).
    pub fn awaitResult(
        self: *PendingClientCalls,
        gpa: Allocator,
        io: std.Io,
        session_id: []const u8,
        call_id: []const u8,
        timeout_ms: u32,
        cancel_flag: *const std.atomic.Value(bool),
        heartbeat: ?Heartbeat,
    ) Allocator.Error!core.ClientToolOutput {
        return self.awaitResultWithGrace(gpa, io, session_id, call_id, timeout_ms, cancel_flag, heartbeat, null, 0);
    }

    /// Blocks until `(session_id, call_id)` resolves, times out, or `cancel_flag` trips.
    /// When `timeout_ms == 0` and `active_subs` is provided, if zero subscribers are attached
    /// continuously for `no_sub_grace_ms` (default 15 s when 0 -> disabled), fails cleanly
    /// with exit code 124 instead of hanging forever (`#47`).
    pub fn awaitResultWithGrace(
        self: *PendingClientCalls,
        gpa: Allocator,
        io: std.Io,
        session_id: []const u8,
        call_id: []const u8,
        timeout_ms: u32,
        cancel_flag: *const std.atomic.Value(bool),
        heartbeat: ?Heartbeat,
        active_subs: ?*const std.atomic.Value(u32),
        no_sub_grace_ms: u32,
    ) Allocator.Error!core.ClientToolOutput {
        const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
        var last_ping_ns = start_ns;
        var no_sub_since_ns: ?i96 = null;
        const heartbeat_interval_ns: i96 = 2 * std.time.ns_per_s;
        const timeout_ns: i96 = @as(i96, timeout_ms) * std.time.ns_per_ms;
        const grace_ns: i96 = @as(i96, no_sub_grace_ms) * std.time.ns_per_ms;

        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        while (true) {
            if (self.findIndexLocked(session_id, call_id)) |idx| {
                if (self.entries.items[idx].resolved) {
                    const entry = self.entries.swapRemove(idx);
                    const out_slice = if (entry.output.len > 0) entry.output else try gpa.dupe(u8, "");
                    const imgs_slice = entry.images;
                    const code = entry.exit_code;
                    gpa.free(entry.session_id);
                    gpa.free(entry.call_id);
                    return .{
                        .output = out_slice,
                        .images = imgs_slice,
                        .exit_code = code,
                    };
                }
            } else {
                return .{
                    .output = try gpa.dupe(u8, "error: client tool call registration missing"),
                    .exit_code = 1,
                };
            }

            if (cancel_flag.load(.acquire)) {
                self.removeLocked(gpa, session_id, call_id);
                return .{
                    .output = try gpa.dupe(u8, "error: client tool call cancelled or client disconnected"),
                    .exit_code = 130,
                };
            }

            const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
            if (timeout_ms > 0 and now_ns - start_ns >= timeout_ns) {
                self.removeLocked(gpa, session_id, call_id);
                return .{
                    .output = try gpa.print("error: client tool timed out after {d}ms", .{timeout_ms}),
                    .exit_code = 124,
                };
            }

            // `#47`: `timeout_ms == 0` must not hang forever when no client subscriber is attached.
            if (timeout_ms == 0 and no_sub_grace_ms > 0) {
                if (active_subs) |subs| {
                    if (subs.load(.acquire) == 0) {
                        const since = no_sub_since_ns orelse blk: {
                            no_sub_since_ns = now_ns;
                            break :blk now_ns;
                        };
                        if (now_ns - since >= grace_ns) {
                            self.removeLocked(gpa, session_id, call_id);
                            return .{
                                .output = try gpa.print("error: client tool timed out after {d}ms with no attached subscriber", .{no_sub_grace_ms}),
                                .exit_code = 124,
                            };
                        }
                    } else {
                        no_sub_since_ns = null;
                    }
                }
            }

            if (heartbeat) |hb| {
                if (now_ns - last_ping_ns >= heartbeat_interval_ns) {
                    last_ping_ns = now_ns;
                    self.mu.unlock(io);
                    hb.pingFn(hb.ctx);
                    self.mu.lockUncancelable(io);
                    continue;
                }
            }

            var wait_ms: i64 = 100;
            if (timeout_ms > 0) {
                const rem_ns = timeout_ns - (now_ns - start_ns);
                if (rem_ns <= 0) continue;
                const rem_ms: i64 = @intCast(@max(@as(i96, 1), @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
                wait_ms = @min(wait_ms, rem_ms);
            } else if (no_sub_grace_ms > 0 and no_sub_since_ns != null) {
                const rem_ns = grace_ns - (now_ns - no_sub_since_ns.?);
                if (rem_ns <= 0) continue;
                const rem_ms: i64 = @intCast(@max(@as(i96, 1), @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
                wait_ms = @min(wait_ms, rem_ms);
            }

            self.cond.waitTimeout(io, &self.mu, .{
                .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {},
            };
        }
    }

    fn findIndexLocked(self: *const PendingClientCalls, session_id: []const u8, call_id: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.session_id, session_id) and std.mem.eql(u8, e.call_id, call_id)) {
                return i;
            }
        }
        return null;
    }

    fn removeLocked(self: *PendingClientCalls, gpa: Allocator, session_id: []const u8, call_id: []const u8) void {
        if (self.findIndexLocked(session_id, call_id)) |idx| {
            var removed = self.entries.swapRemove(idx);
            removed.deinit(gpa);
        }
    }
};

/// Non-blocking POSIX check returning `true` when the client SSE socket has hung up.
pub fn isPeerDisconnected(fd: std.posix.fd_t) bool {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return false;
    var pfd = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.ERR | std.posix.POLL.HUP,
        .revents = 0,
    }};
    const ready = std.posix.poll(&pfd, 0) catch return false;
    if (ready == 0) return false;
    return (pfd[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0;
}

/// Arena-owned parsed `POST /sessions` payload supporting `client_tools[*].parameters`
/// as either a native JSON object or a raw JSON string.
pub const ParsedCreateSession = struct {
    arena: std.heap.ArenaAllocator,
    cwd: ?[]const u8 = null,
    system: ?[]const u8 = null,
    persona: ?[]const u8 = null,
    model: ?[]const u8 = null,
    private: bool = false,
    plain: bool = false,
    skills: []const []const u8 = &.{},
    client_tools: []protocol.ClientToolDef = &.{},
    mode: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    /// True when `"profile"` was explicitly present in JSON (distinguishes explicit `null` from omitted, `#73.3`).
    profile_specified: bool = false,

    /// Releases all parsed strings and tool definitions.
    pub fn deinit(self: *ParsedCreateSession) void {
        self.arena.deinit();
    }
};

/// Parses a `POST /sessions` JSON payload including optional `client_tools`.
pub fn parseCreateSessionPayload(gpa: Allocator, body: []const u8) error{ InvalidJson, OutOfMemory }!ParsedCreateSession {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return error.InvalidJson;
    if (parsed.value != .object) return error.InvalidJson;
    const obj = parsed.value.object;

    var res: ParsedCreateSession = .{
        .arena = arena,
    };
    if (obj.get("cwd")) |v| switch (v) {
        .string => |s| res.cwd = if (s.len > 0) s else null,
        .null => {},
        else => return error.InvalidJson,
    };
    if (obj.get("system")) |v| switch (v) {
        .string => |s| res.system = s,
        .null => {},
        else => return error.InvalidJson,
    };
    if (obj.get("persona")) |v| switch (v) {
        .string => |s| res.persona = s,
        .null => {},
        else => return error.InvalidJson,
    };
    if (obj.get("model")) |v| switch (v) {
        .string => |s| res.model = s,
        .null => {},
        else => return error.InvalidJson,
    };
    if (obj.get("private")) |v| switch (v) {
        .bool => |b| res.private = b,
        .null => {},
        else => return error.InvalidJson,
    };
    if (obj.get("plain")) |v| switch (v) {
        .bool => |b| res.plain = b,
        .null => {},
        else => return error.InvalidJson,
    };
    if (obj.get("mode")) |v| switch (v) {
        .string => |s| res.mode = s,
        .null => {},
        else => return error.InvalidJson,
    };
    if (obj.get("profile")) |v| {
        res.profile_specified = true;
        switch (v) {
            .string => |s| res.profile = if (s.len > 0) s else null,
            .null => res.profile = null,
            else => return error.InvalidJson,
        }
    }
    if (obj.get("skills")) |sv| {
        if (sv != .null) {
            if (sv != .array) return error.InvalidJson;
            const s_list = try a.alloc([]const u8, sv.array.items.len);
            for (sv.array.items, 0..) |item, i| {
                if (item != .string) return error.InvalidJson;
                s_list[i] = item.string;
            }
            res.skills = s_list;
        }
    }

    if (obj.get("client_tools")) |ct_val| {
        if (ct_val != .null) {
            if (ct_val != .array) return error.InvalidJson;
            const list = try a.alloc(protocol.ClientToolDef, ct_val.array.items.len);
            for (ct_val.array.items, 0..) |item, i| {
                if (item != .object) return error.InvalidJson;
                const to = item.object;
                const name_v = to.get("name") orelse return error.InvalidJson;
                const desc_v = to.get("description") orelse return error.InvalidJson;
                if (name_v != .string or desc_v != .string) return error.InvalidJson;

                var params_json: []const u8 = "{\"type\":\"object\",\"properties\":{}}";
                if (to.get("parameters") orelse to.get("parameters_json")) |pv| {
                    switch (pv) {
                        .object => {
                            params_json = try std.json.Stringify.valueAlloc(a, pv, .{});
                        },
                        .string => |s| {
                            // Verify string is valid JSON object schema.
                            const chk = std.json.parseFromSlice(std.json.Value, a, s, .{}) catch return error.InvalidJson;
                            if (chk.value != .object) return error.InvalidJson;
                            params_json = s;
                        },
                        .null => {},
                        else => return error.InvalidJson,
                    }
                }

                var timeout_ms: u32 = protocol.default_client_tool_timeout_ms;
                if (to.get("timeout_ms")) |tv| switch (tv) {
                    .integer => |iv| {
                        if (iv < 0 or iv > std.math.maxInt(u32)) return error.InvalidJson;
                        timeout_ms = @intCast(iv);
                    },
                    .null => {},
                    else => return error.InvalidJson,
                };

                var step_opt: ?[]const u8 = null;
                if (to.get("step")) |sv| switch (sv) {
                    .string => |s| {
                        if (protocol.StepKind.parse(s) == null) return error.InvalidJson;
                        step_opt = s;
                    },
                    .null => {},
                    else => return error.InvalidJson,
                };

                list[i] = .{
                    .name = name_v.string,
                    .description = desc_v.string,
                    .parameters_json = params_json,
                    .timeout_ms = timeout_ms,
                    .step = step_opt,
                };
            }
            res.client_tools = list;
        }
    }

    res.arena = arena;
    return res;
}

test "PendingClientCalls handles delivery, duplicate submit, timeout (124), cancel (130) & images" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var pending: PendingClientCalls = .{};
    defer pending.deinit(gpa);

    // 1. Register + submit with multimodal images -> awaitResult returns output & images cleanly.
    try pending.register(gpa, io, "s-1", "c-1");
    const imgs = [_][]const u8{"data:image/png;base64,AAAA"};
    try std.testing.expectEqual(SubmitStatus.delivered, pending.submit(gpa, io, "s-1", .{
        .call_id = "c-1",
        .output = "Route 101",
        .images = &imgs,
        .exit_code = 0,
    }));
    // Duplicate submission must be rejected as already_resolved; unknown call as not_found.
    try std.testing.expectEqual(SubmitStatus.already_resolved, pending.submit(gpa, io, "s-1", .{ .call_id = "c-1", .output = "dup" }));
    try std.testing.expectEqual(SubmitStatus.not_found, pending.submit(gpa, io, "s-1", .{ .call_id = "missing", .output = "x" }));

    var cancel = std.atomic.Value(bool).init(false);
    var res1 = try pending.awaitResult(gpa, io, "s-1", "c-1", 1000, &cancel, null);
    defer res1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res1.exit_code);
    try std.testing.expectEqualStrings("Route 101", res1.output);
    try std.testing.expectEqual(@as(usize, 1), res1.images.len);
    try std.testing.expectEqualStrings("data:image/png;base64,AAAA", res1.images[0]);

    // 2. Timeout path -> synthetic exit_code 124.
    try pending.register(gpa, io, "s-1", "c-timeout");
    var res_to = try pending.awaitResult(gpa, io, "s-1", "c-timeout", 15, &cancel, null);
    defer res_to.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 124), res_to.exit_code);

    // 3. Cancel path -> synthetic exit_code 130.
    try pending.register(gpa, io, "s-1", "c-cancel");
    cancel.store(true, .release);
    var res_cancel = try pending.awaitResult(gpa, io, "s-1", "c-cancel", 5000, &cancel, null);
    defer res_cancel.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 130), res_cancel.exit_code);

    // 4. clearSession cleans up orphaned pending calls with zero leaks.
    try pending.register(gpa, io, "s-2", "c-orphan");
    pending.clearSession(gpa, io, "s-2");
    try std.testing.expectEqual(SubmitStatus.not_found, pending.submit(gpa, io, "s-2", .{ .call_id = "c-orphan", .output = "" }));
}

test "parseCreateSessionPayload parses object/string schemas, timeout_ms & rejects invalid payloads" {
    const gpa = std.testing.allocator;

    const valid_json =
        \\{"cwd":"/tmp","model":"qwen4","client_tools":[
        \\  {"name":"emu_step","description":"Step game","parameters":{"type":"object","properties":{"btn":{"type":"string"}}},"timeout_ms":0},
        \\  {"name":"ui_toast","description":"Toast","parameters_json":"{\"type\":\"object\"}","timeout_ms":4500}
        \\]}
    ;
    var parsed = try parseCreateSessionPayload(gpa, valid_json);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("/tmp", parsed.cwd.?);
    try std.testing.expectEqualStrings("qwen4", parsed.model.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.client_tools.len);
    try std.testing.expectEqualStrings("emu_step", parsed.client_tools[0].name);
    try std.testing.expectEqual(@as(u32, 0), parsed.client_tools[0].timeout_ms);
    try std.testing.expectEqual(@as(u32, 4500), parsed.client_tools[1].timeout_ms);

    try std.testing.expectError(error.InvalidJson, parseCreateSessionPayload(gpa, "not json"));
    try std.testing.expectError(error.InvalidJson, parseCreateSessionPayload(gpa, "{\"client_tools\":[{\"name\":\"x\"}]}"));
    try std.testing.expectError(error.InvalidJson, parseCreateSessionPayload(gpa, "{\"client_tools\":[{\"name\":\"x\",\"description\":\"d\",\"timeout_ms\":-1}]}"));
}
