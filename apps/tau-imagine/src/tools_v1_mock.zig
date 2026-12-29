//! In-memory mock `Backend` shared by unit tests across `tools_v1`, `tools_director`,
//! `tools_v2`, and `imagine_*_test.zig` (split out from `tools_v1.zig` for file-size budget).

const std = @import("std");
const protocol = @import("protocol");
const dc = @import("daemon_client.zig");

const Allocator = std.mem.Allocator;

/// Scripted `/complete` reply with optional token count and `finish_reason` (`#116`).
pub const MockCompleteReply = struct {
    content: []const u8,
    completion_tokens: u32 = 0,
    finish_reason: ?[]const u8 = "stop",
};

/// In-memory mock `Backend` shared by unit tests across `tau-imagine`.
pub const MockBackend = struct {
    gpa: Allocator,
    png_b64: []const u8 = "",
    complete_reply: []const u8 = "{\"accepted\":true,\"verdicts\":[{\"id\":\"c1\",\"pass\":true,\"note\":\"ok\",\"bbox\":null}],\"summary\":\"good\",\"recommended_op\":\"accept\"}",
    /// Optional forced raw JSON response for `postImage` (e.g. simulating Neutrino errors or streamed output).
    image_raw_override: ?[]const u8 = null,
    /// Optional per-call scripted raw JSON overrides (`null` entry falls through to normal PNG reply, `#101`).
    image_raw_queue: []const ?[]const u8 = &.{},
    image_queue_pos: usize = 0,
    /// Optional forced `BackendError` for `postImage` (e.g. simulating OOM/VRAM failure on final promote).
    image_err: ?dc.BackendError = null,
    /// When `true`, `postImage` rejects any edit whose `(width, height)` differs from `require_edit_w x require_edit_h`
    /// with `RegionSizeMismatch` (`#74`).
    require_edit_w: ?u32 = null,
    require_edit_h: ?u32 = null,
    /// When `true`, `postImage` omits `"model"` from its JSON response (simulating streamed Neutrino without model, `#72.3`).
    omit_model_in_resp: bool = false,
    /// Optional scripted per-call replies for `complete` (falls back to `complete_reply` when exhausted).
    complete_queue: []const []const u8 = &.{},
    complete_queue_pos: usize = 0,
    /// Optional scripted per-call detailed replies with `completion_tokens` & `finish_reason` (`#116`).
    complete_meta_queue: []const MockCompleteReply = &.{},
    complete_meta_pos: usize = 0,
    /// Optional live model currently bound to the thread (`GET /sessions/:id?summary=1`, `#111`).
    session_model: ?[]const u8 = null,
    /// Optional per-model vision override (`GET /models`, `#111`).
    model_vision: ?bool = null,
    /// Last `.model` received by `complete()` (`#111`).
    last_complete_model: ?[]u8 = null,
    /// Last `.system` received by `complete()`.
    last_complete_system: ?[]u8 = null,
    /// Last `.prompt` received by `complete()`.
    last_complete_prompt: ?[]u8 = null,
    /// Last `.response_format_json` received by `complete()`.
    last_complete_response_format: ?[]u8 = null,
    /// Last `.max_tokens` received by `complete()`.
    last_complete_max_tokens: ?u32 = null,
    /// Last `.thinking_budget_tokens` received by `complete()` (`#123`).
    last_complete_thinking_budget: ?u32 = null,
    /// Last `.images` URIs received by `complete()` (`#115`).
    last_complete_images: [][]u8 = &.{},
    complete_calls: u32 = 0,
    image_calls: u32 = 0,
    last_image_body: ?[]u8 = null,
    files: std.StringHashMapUnmanaged([]u8) = .empty,

    /// Releases all stored in-memory artifacts.
    pub fn deinit(self: *MockBackend) void {
        if (self.last_image_body) |b| self.gpa.free(b);
        if (self.last_complete_model) |m| self.gpa.free(m);
        if (self.last_complete_system) |s| self.gpa.free(s);
        if (self.last_complete_prompt) |p| self.gpa.free(p);
        if (self.last_complete_response_format) |rf| self.gpa.free(rf);
        for (self.last_complete_images) |im| self.gpa.free(im);
        if (self.last_complete_images.len > 0) self.gpa.free(self.last_complete_images);
        var it = self.files.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            self.gpa.free(e.value_ptr.*);
        }
        self.files.deinit(self.gpa);
    }

    /// Returns a `dc.Backend` handle backed by this mock.
    pub fn backend(self: *MockBackend) dc.Backend {
        return .{
            .ctx = self,
            .postImageFn = postImageImpl,
            .postVisionScoreFn = postVisionScoreImpl,
            .completeFn = completeImpl,
            .completeDetailedFn = completeDetailedImpl,
            .putArtifactFn = putArtifactImpl,
            .getArtifactFn = getArtifactImpl,
            .listArtifactsFn = listArtifactsImpl,
            .getSessionModelFn = getSessionModelImpl,
            .getModelVisionFn = getModelVisionImpl,
        };
    }

    fn postImageImpl(ctx: *anyopaque, gpa: Allocator, is_edit: bool, body: []const u8) dc.BackendError![]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.image_calls += 1;
        if (self.last_image_body) |old| self.gpa.free(old);
        self.last_image_body = try self.gpa.dupe(u8, body);
        if (self.image_err) |e| return e;
        if (self.image_queue_pos < self.image_raw_queue.len) {
            const scripted = self.image_raw_queue[self.image_queue_pos];
            self.image_queue_pos += 1;
            if (scripted) |raw| return gpa.dupe(u8, raw);
        }
        if (self.image_raw_override) |raw| return gpa.dupe(u8, raw);

        var echo_seed: i64 = 42;
        var req_w: u32 = 4;
        var req_h: u32 = 4;
        var req_n: u32 = 1;
        if (std.json.parseFromSlice(
            struct { seed: ?i64 = null, width: ?u32 = null, height: ?u32 = null, n: ?u32 = null },
            gpa,
            body,
            .{ .ignore_unknown_fields = true },
        ) catch null) |p| {
            defer p.deinit();
            if (p.value.seed) |sd| echo_seed = sd;
            if (p.value.width) |w| req_w = w;
            if (p.value.height) |h| req_h = h;
            if (p.value.n) |n| req_n = @max(1, n);
        }
        if (is_edit) {
            if (self.require_edit_w) |ew| {
                if (self.require_edit_h) |eh| {
                    if (req_w != ew or req_h != eh) {
                        return gpa.dupe(u8, "{\"type\":\"error\",\"message\":\"image generation failed: RegionSizeMismatch\"}");
                    }
                }
            }
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.append(gpa, '{');
        if (!self.omit_model_in_resp) {
            try out.appendSlice(gpa, "\"model\":\"qwen-image-2.1-turbo\",");
        }
        try out.print(gpa, "\"width\":{d},\"height\":{d},\"seed\":{d},\"data\":[", .{ req_w, req_h, echo_seed });
        for (0..req_n) |i| {
            if (i > 0) try out.append(gpa, ',');
            try out.print(gpa, "{{\"b64_json\":\"{s}\",\"seed\":{d}}}", .{ self.png_b64, echo_seed + @as(i64, @intCast(i)) });
        }
        try out.appendSlice(gpa, "]}");
        return out.toOwnedSlice(gpa);
    }

    fn postVisionScoreImpl(_: *anyopaque, gpa: Allocator, _: []const u8) dc.BackendError![]u8 {
        return try gpa.dupe(u8, "{\"scores\":[0.98]}");
    }

    fn completeImpl(ctx: *anyopaque, gpa: Allocator, req: protocol.CompleteRequest) dc.BackendError![]u8 {
        const rep = try completeDetailedImpl(ctx, gpa, req);
        if (rep.finish_reason) |fr| gpa.free(fr);
        return rep.content;
    }

    fn completeDetailedImpl(ctx: *anyopaque, gpa: Allocator, req: protocol.CompleteRequest) dc.BackendError!dc.CompleteReply {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.complete_calls += 1;
        if (self.last_complete_model) |old| self.gpa.free(old);
        self.last_complete_model = if (req.model) |m| try self.gpa.dupe(u8, m) else null;
        if (self.last_complete_system) |old| self.gpa.free(old);
        self.last_complete_system = if (req.system) |s| try self.gpa.dupe(u8, s) else null;
        if (self.last_complete_prompt) |old| self.gpa.free(old);
        self.last_complete_prompt = try self.gpa.dupe(u8, req.prompt);
        if (self.last_complete_response_format) |old| self.gpa.free(old);
        self.last_complete_response_format = if (req.response_format_json) |rf| try self.gpa.dupe(u8, rf) else null;
        self.last_complete_max_tokens = req.max_tokens;
        self.last_complete_thinking_budget = req.thinking_budget_tokens;
        for (self.last_complete_images) |im| self.gpa.free(im);
        if (self.last_complete_images.len > 0) self.gpa.free(self.last_complete_images);
        if (req.images.len > 0) {
            const imgs = try self.gpa.alloc([]u8, req.images.len);
            for (req.images, 0..) |u, i| imgs[i] = try self.gpa.dupe(u8, u);
            self.last_complete_images = imgs;
        } else {
            self.last_complete_images = &.{};
        }
        if (self.complete_meta_pos < self.complete_meta_queue.len) {
            const item = self.complete_meta_queue[self.complete_meta_pos];
            self.complete_meta_pos += 1;
            const content = try gpa.dupe(u8, item.content);
            errdefer gpa.free(content);
            const fr = if (item.finish_reason) |r| try gpa.dupe(u8, r) else null;
            return .{ .content = content, .completion_tokens = item.completion_tokens, .finish_reason = fr };
        }
        if (self.complete_queue_pos < self.complete_queue.len) {
            const reply = self.complete_queue[self.complete_queue_pos];
            self.complete_queue_pos += 1;
            return .{ .content = try gpa.dupe(u8, reply) };
        }
        return .{ .content = try gpa.dupe(u8, self.complete_reply) };
    }

    fn getSessionModelImpl(ctx: *anyopaque, gpa: Allocator, _: []const u8) dc.BackendError!?[]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.session_model) |m| {
            if (m.len > 0) return try gpa.dupe(u8, m);
        }
        return null;
    }

    fn getModelVisionImpl(ctx: *anyopaque, _: Allocator, _: []const u8) dc.BackendError!?bool {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        return self.model_vision;
    }

    fn putArtifactImpl(ctx: *anyopaque, _: Allocator, _: []const u8, rel: []const u8, bytes: []const u8) dc.BackendError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        const val = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(val);
        if (self.files.getPtr(rel)) |existing| {
            self.gpa.free(existing.*);
            existing.* = val;
            return;
        }
        const key = try self.gpa.dupe(u8, rel);
        errdefer self.gpa.free(key);
        try self.files.put(self.gpa, key, val);
    }

    fn getArtifactImpl(ctx: *anyopaque, gpa: Allocator, _: []const u8, rel: []const u8) dc.BackendError![]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        const data = self.files.get(rel) orelse return error.NotFound;
        return try gpa.dupe(u8, data);
    }

    fn listArtifactsImpl(ctx: *anyopaque, gpa: Allocator, _: []const u8) dc.BackendError![]u8 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        var iters: u32 = 0;
        var crops: u32 = 0;
        var ver_keys: std.ArrayList([]const u8) = .empty;
        defer ver_keys.deinit(gpa);
        var aud_keys: std.ArrayList([]const u8) = .empty;
        defer aud_keys.deinit(gpa);
        var it = self.files.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, "iters/") and std.mem.endsWith(u8, k.*, ".png")) iters += 1;
            if (std.mem.startsWith(u8, k.*, "crops/") and std.mem.endsWith(u8, k.*, ".png")) crops += 1;
            if (std.mem.startsWith(u8, k.*, "iters/") and std.mem.endsWith(u8, k.*, ".json")) try ver_keys.append(gpa, k.*);
            if (std.mem.startsWith(u8, k.*, "audits/") and std.mem.endsWith(u8, k.*, ".json")) try aud_keys.append(gpa, k.*);
        }
        const sort_asc = struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        };
        std.mem.sort([]const u8, ver_keys.items, {}, sort_asc.lessThan);
        std.mem.sort([]const u8, aud_keys.items, {}, sort_asc.lessThan);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, "{\"iters\":[");
        for (0..iters) |i| {
            if (i > 0) try out.append(gpa, ',');
            try out.print(gpa, "{{\"n\":{d}}}", .{i + 1});
        }
        try out.appendSlice(gpa, "],\"crops\":[");
        for (0..crops) |i| {
            if (i > 0) try out.append(gpa, ',');
            try out.print(gpa, "\"c{d}.png\"", .{i + 1});
        }
        try out.appendSlice(gpa, "],\"refs\":[],\"plan\":");
        try out.appendSlice(gpa, self.files.get("plan.json") orelse "null");
        try out.appendSlice(gpa, ",\"left_defects\":");
        try out.appendSlice(gpa, self.files.get("left_defects.json") orelse "{\"v\":1,\"ids\":[]}");
        try out.appendSlice(gpa, ",\"versions\":[");
        for (ver_keys.items, 0..) |k, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, self.files.get(k).?);
        }
        try out.appendSlice(gpa, "],\"audits\":[");
        for (aud_keys.items, 0..) |k, i| {
            if (i > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, self.files.get(k).?);
        }
        try out.appendSlice(gpa, "]}");
        return out.toOwnedSlice(gpa);
    }
};
