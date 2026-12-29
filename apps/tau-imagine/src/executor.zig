//! Unified `client_tools` dispatcher and session creation payload builder for `tau-imagine`.

const std = @import("std");
const protocol = @import("protocol");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const director = @import("tools_director.zig");
const v2 = @import("tools_v2.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.imagine);

const QueuedToolCall = struct {
    call_id: []u8,
    name: []u8,
    arguments: []u8,

    fn deinit(self: *QueuedToolCall, gpa: Allocator) void {
        gpa.free(self.call_id);
        gpa.free(self.name);
        gpa.free(self.arguments);
    }
};

/// Dedicated single-thread FIFO worker executing `tau-imagine` `client_tools`
/// off the SSE reader thread so live `image_stage`, `image_step`, `steer_applied`,
/// and `error`/cancel events stream immediately without ever blocking behind a drawing (`#71`).
pub const ToolWorker = struct {
    gpa: Allocator,
    io: std.Io,
    tool_ctx: *v1.ToolContext,
    sid: []const u8,
    submit_ctx: *anyopaque,
    submitToolResultFn: *const fn (ctx: *anyopaque, gpa: Allocator, sid: []const u8, req: protocol.ToolResultRequest) bool,
    on_start_ctx: ?*anyopaque = null,
    onToolStartFn: ?*const fn (ctx: *anyopaque, name: []const u8) void = null,
    cancel_ctx: ?*anyopaque = null,
    cancelActiveFn: ?*const fn (ctx: *anyopaque) void = null,

    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    idle_cond: std.Io.Condition = .init,
    queue: std.ArrayList(QueuedToolCall) = .empty,
    q_head: usize = 0,
    running_call: bool = false,
    stopping: bool = false,
    cancelled: std.atomic.Value(bool) = .init(false),
    tools_executed: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    /// Starts the single background FIFO worker thread.
    pub fn start(self: *ToolWorker) void {
        if (self.thread != null) return;
        self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            log.warn("failed to spawn ToolWorker thread (falling back inline): {t}", .{err});
            return;
        };
    }

    /// Enqueues a tool call to run in FIFO order without blocking the SSE reader.
    pub fn enqueue(self: *ToolWorker, call_id: []const u8, name: []const u8, arguments: []const u8) void {
        if (self.cancelled.load(.acquire)) return;
        if (self.thread == null) {
            self.runOne(call_id, name, arguments);
            return;
        }
        const cid_dup = self.gpa.dupe(u8, call_id) catch return;
        errdefer self.gpa.free(cid_dup);
        const name_dup = self.gpa.dupe(u8, name) catch {
            self.gpa.free(cid_dup);
            return;
        };
        const args_dup = self.gpa.dupe(u8, arguments) catch {
            self.gpa.free(cid_dup);
            self.gpa.free(name_dup);
            return;
        };

        self.mu.lockUncancelable(self.io);
        if (self.stopping or self.cancelled.load(.acquire)) {
            self.mu.unlock(self.io);
            self.gpa.free(cid_dup);
            self.gpa.free(name_dup);
            self.gpa.free(args_dup);
            return;
        }
        self.queue.append(self.gpa, .{
            .call_id = cid_dup,
            .name = name_dup,
            .arguments = args_dup,
        }) catch {
            self.mu.unlock(self.io);
            self.gpa.free(cid_dup);
            self.gpa.free(name_dup);
            self.gpa.free(args_dup);
            return;
        };
        self.cond.signal(self.io);
        self.mu.unlock(self.io);
    }

    /// Immediately cancels pending and active tool work without blocking the SSE reader (`#71.3`).
    pub fn cancelNow(self: *ToolWorker) void {
        self.cancelled.store(true, .release);
        if (self.cancelActiveFn) |cb| {
            if (self.cancel_ctx) |cctx| cb(cctx);
        }
        self.mu.lockUncancelable(self.io);
        while (self.q_head < self.queue.items.len) : (self.q_head += 1) {
            self.queue.items[self.q_head].deinit(self.gpa);
        }
        self.queue.clearRetainingCapacity();
        self.q_head = 0;
        self.cond.broadcast(self.io);
        self.idle_cond.broadcast(self.io);
        self.mu.unlock(self.io);
    }

    /// Waits until all queued and currently running tools complete (skipped when cancelled, `#71.5`).
    pub fn waitForIdle(self: *ToolWorker) void {
        if (self.thread == null or self.cancelled.load(.acquire)) return;
        self.mu.lockUncancelable(self.io);
        while (!self.cancelled.load(.acquire) and (self.running_call or self.q_head < self.queue.items.len)) {
            self.idle_cond.waitUncancelable(self.io, &self.mu);
        }
        self.mu.unlock(self.io);
    }

    /// Signals shutdown, joins the worker thread cleanly, and frees queue memory.
    pub fn finishAndJoin(self: *ToolWorker) void {
        self.mu.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        self.mu.unlock(self.io);

        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        while (self.q_head < self.queue.items.len) : (self.q_head += 1) {
            self.queue.items[self.q_head].deinit(self.gpa);
        }
        self.queue.deinit(self.gpa);
        self.queue = .empty;
        self.q_head = 0;
    }

    fn workerMain(self: *ToolWorker) void {
        while (true) {
            self.mu.lockUncancelable(self.io);
            while (self.q_head >= self.queue.items.len and !self.stopping and !self.cancelled.load(.acquire)) {
                self.cond.waitUncancelable(self.io, &self.mu);
            }
            if (self.cancelled.load(.acquire)) {
                while (self.q_head < self.queue.items.len) : (self.q_head += 1) {
                    self.queue.items[self.q_head].deinit(self.gpa);
                }
                self.queue.clearRetainingCapacity();
                self.q_head = 0;
                self.running_call = false;
                self.idle_cond.broadcast(self.io);
                self.mu.unlock(self.io);
                return;
            }
            if (self.q_head >= self.queue.items.len and self.stopping) {
                self.running_call = false;
                self.idle_cond.broadcast(self.io);
                self.mu.unlock(self.io);
                return;
            }
            var item = self.queue.items[self.q_head];
            self.q_head += 1;
            if (self.q_head == self.queue.items.len) {
                self.queue.clearRetainingCapacity();
                self.q_head = 0;
            }
            self.running_call = true;
            self.mu.unlock(self.io);

            defer item.deinit(self.gpa);
            self.runOne(item.call_id, item.name, item.arguments);

            self.mu.lockUncancelable(self.io);
            self.running_call = false;
            if (self.q_head >= self.queue.items.len) {
                self.idle_cond.broadcast(self.io);
            }
            self.mu.unlock(self.io);
        }
    }

    fn runOne(self: *ToolWorker, call_id: []const u8, name: []const u8, arguments: []const u8) void {
        if (self.cancelled.load(.acquire)) return;
        if (self.onToolStartFn) |cb| {
            if (self.on_start_ctx) |sctx| cb(sctx, name);
        }
        _ = self.tools_executed.fetchAdd(1, .acq_rel);
        self.tool_ctx.call_id = call_id;
        defer self.tool_ctx.call_id = null;

        var out = dispatchTool(self.gpa, self.tool_ctx, name, arguments) catch |err| {
            log.warn("client_tool '{s}' error: {t}", .{ name, err });
            if (!self.cancelled.load(.acquire)) {
                _ = self.submitToolResultFn(self.submit_ctx, self.gpa, self.sid, .{
                    .call_id = call_id,
                    .output = "error: internal studio tool execution failure",
                    .exit_code = 1,
                });
            }
            return;
        };
        defer out.deinit(self.gpa);

        // Never submit a result for a call that was cancelled while drawing (`#71.3`).
        if (self.cancelled.load(.acquire)) return;
        const imgs_const: []const []const u8 = @ptrCast(out.images);
        _ = self.submitToolResultFn(self.submit_ctx, self.gpa, self.sid, .{
            .call_id = call_id,
            .output = out.output,
            .images = imgs_const,
            .exit_code = out.exit_code,
        });
    }
};

/// Executes any of the 15 `tau-imagine` `client_tools` and returns an owned `ToolOutput`.
pub fn dispatchTool(
    gpa: Allocator,
    ctx: *v1.ToolContext,
    name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!art.ToolOutput {
    if (std.mem.eql(u8, name, "generate_image") or
        std.mem.eql(u8, name, "edit_image") or
        std.mem.eql(u8, name, "inspect_region") or
        std.mem.eql(u8, name, "compare_images"))
    {
        return v1.execute(gpa, ctx, name, arguments_json);
    }
    if (std.mem.eql(u8, name, "set_plan") or
        std.mem.eql(u8, name, "leave_defect") or
        std.mem.eql(u8, name, "audit_image") or
        std.mem.eql(u8, name, "refine_image") or
        std.mem.eql(u8, name, "search_reference") or
        std.mem.eql(u8, name, "finish_imagine"))
    {
        return director.execute(gpa, ctx, name, arguments_json);
    }
    if (std.mem.eql(u8, name, "compose_layers") or
        std.mem.eql(u8, name, "extract_layout_json") or
        std.mem.eql(u8, name, "merge_candidates") or
        std.mem.eql(u8, name, "lock_asset") or
        std.mem.eql(u8, name, "taste_memory"))
    {
        return v2.execute(gpa, ctx, name, arguments_json);
    }
    return .{ .output = try gpa.print("error: unknown tau-imagine tool '{s}'", .{name}), .exit_code = 1 };
}

/// Options forwarded by `tau-imagine` when creating a daemon session (`POST /sessions`, `#91`).
pub const CreateSessionOpts = struct {
    cwd: ?[]const u8 = ".",
    system_prompt: []const u8,
    model: ?[]const u8 = null,
    private: bool = false,
    plain: bool = false,
    persona: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    profile_specified: bool = false,
    skills: []const []const u8 = &.{},
};

/// Builds a `POST /sessions` JSON payload registering all 15 `tau-imagine` `client_tools`
/// on `tau daemon` (with `timeout_ms: 0` so long multi-seed generations never expire).
pub fn buildCreateSessionBody(
    gpa: Allocator,
    cwd: []const u8,
    system_prompt: []const u8,
    model: ?[]const u8,
) Allocator.Error![]u8 {
    return buildCreateSessionBodyOpts(gpa, .{
        .cwd = cwd,
        .system_prompt = system_prompt,
        .model = model,
    });
}

/// Builds a `POST /sessions` JSON payload preserving privacy/profile/persona fields (`#91`).
pub fn buildCreateSessionBodyOpts(gpa: Allocator, opts: CreateSessionOpts) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "{\"system\":");
    try protocol.appendJsonString(gpa, &out, opts.system_prompt);
    if (opts.cwd) |c| {
        if (c.len > 0) {
            try out.appendSlice(gpa, ",\"cwd\":");
            try protocol.appendJsonString(gpa, &out, c);
        }
    }
    if (opts.model) |m| {
        if (m.len > 0) {
            try out.appendSlice(gpa, ",\"model\":");
            try protocol.appendJsonString(gpa, &out, m);
        }
    }
    if (opts.private) try out.appendSlice(gpa, ",\"private\":true");
    if (opts.plain) try out.appendSlice(gpa, ",\"plain\":true");
    if (opts.persona) |p| {
        if (p.len > 0) {
            try out.appendSlice(gpa, ",\"persona\":");
            try protocol.appendJsonString(gpa, &out, p);
        }
    }
    if (opts.profile_specified) {
        try out.appendSlice(gpa, ",\"profile\":");
        if (opts.profile) |pr| {
            try protocol.appendJsonString(gpa, &out, pr);
        } else {
            try out.appendSlice(gpa, "null");
        }
    }
    if (opts.skills.len > 0) {
        try out.appendSlice(gpa, ",\"skills\":[");
        for (opts.skills, 0..) |sk, si| {
            if (si > 0) try out.append(gpa, ',');
            try protocol.appendJsonString(gpa, &out, sk);
        }
        try out.append(gpa, ']');
    }
    try out.appendSlice(gpa, ",\"client_tools\":[");
    for (art.client_tool_defs, 0..) |ct, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"name\":");
        try protocol.appendJsonString(gpa, &out, ct.name);
        try out.appendSlice(gpa, ",\"description\":");
        try protocol.appendJsonString(gpa, &out, ct.description);
        try out.print(gpa, ",\"parameters\":{s},\"timeout_ms\":{d}", .{ ct.parameters_json, ct.timeout_ms });
        if (ct.step) |st| {
            try out.appendSlice(gpa, ",\"step\":");
            try protocol.appendJsonString(gpa, &out, st);
        }
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "]}");
    return out.toOwnedSlice(gpa);
}

/// Merges an incoming `POST /modes/imagine/warm` JSON payload (`cwd`, `model`, `private`,
/// `reasoning_effort`) with `tau-imagine`'s canonical stable system prefix and 15 `client_tools` (`#125`).
pub fn buildImagineWarmBody(gpa: Allocator, raw_body: []const u8) (Allocator.Error || error{InvalidJson})![]u8 {
    var warm_req: protocol.modes.ModeWarmRequest = .{};
    var parsed_opt: ?std.json.Parsed(protocol.modes.ModeWarmRequest) = null;
    defer if (parsed_opt) |p| p.deinit();
    if (std.mem.trim(u8, raw_body, " \t\r\n").len > 0) {
        const p = std.json.parseFromSlice(protocol.modes.ModeWarmRequest, gpa, raw_body, .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidJson;
        parsed_opt = p;
        warm_req = p.value;
    }
    warm_req.system = art.stable_system_prefix;
    warm_req.client_tools = &art.client_tool_defs;
    return std.json.Stringify.valueAlloc(gpa, warm_req, .{ .emit_null_optional_fields = false });
}

/// Computes the default client-side taste memory directory (`$XDG_DATA_HOME/tau-imagine`
/// or `$HOME/.local/share/tau-imagine`, falling back to `/tmp/tau-imagine`).
pub fn defaultTasteDir(gpa: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error![]u8 {
    if (environ_map.get("XDG_DATA_HOME")) |dh| {
        if (dh.len > 0) return gpa.print("{s}/tau-imagine", .{dh});
    }
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) return gpa.print("{s}/.local/share/tau-imagine", .{home});
    }
    return gpa.dupe(u8, "/tmp/tau-imagine");
}

test "buildCreateSessionBody produces valid JSON with all 15 client_tools and non-other step kinds (#83)" {
    const gpa = std.testing.allocator;
    const body = try buildCreateSessionBody(gpa, "/tmp", "sys prompt", null);
    defer gpa.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    const ct = parsed.value.object.get("client_tools").?;
    try std.testing.expectEqual(@as(usize, 15), ct.array.items.len);

    // Every tool tau-imagine declares must declare a valid non-.other StepKind (`#83`).
    for (art.client_tool_defs, 0..) |def, idx| {
        const step_name = def.step orelse return error.TestUnexpectedResult;
        const parsed_kind = protocol.StepKind.parse(step_name) orelse return error.TestUnexpectedResult;
        try std.testing.expect(parsed_kind != .other);
        const wire_step = ct.array.items[idx].object.get("step") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(step_name, wire_step.string);
    }

    // `#91`: buildCreateSessionBodyOpts preserves private/persona/profile fields cleanly.
    const pbody = try buildCreateSessionBodyOpts(gpa, .{
        .cwd = "/tmp",
        .system_prompt = "sys",
        .private = true,
        .persona = "noir",
        .profile = "fast",
        .profile_specified = true,
    });
    defer gpa.free(pbody);
    try std.testing.expect(std.mem.find(u8, pbody, "\"private\":true") != null);
    try std.testing.expect(std.mem.find(u8, pbody, "\"persona\":\"noir\"") != null);
    try std.testing.expect(std.mem.find(u8, pbody, "\"profile\":\"fast\"") != null);
}
