//! Core `eval` tool bridge connecting `src/lisp/` to `VoidFS`, staleness-aware `ValueStore`,
//! `ToolGate` (`allowed_tools`, `tool_mode`, `hooks.zon`, `:dry-run`), `McpBridge`,
//! first-class `ImageRef` media capture / `(img/view ...)`, and auto-spill `*1..*3` (`#22`).

const std = @import("std");
const protocol = @import("protocol");
const llm = @import("llm");
const tools = @import("tools");
const lisp = @import("lisp");
const voidfs = @import("voidfs");
const core = @import("root.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const eval_agents = @import("eval_agents.zig");
const eval_autonomy = @import("eval_autonomy.zig");
const eval_media = @import("eval_media.zig");
const eval_host = @import("eval_host.zig");
const eval_ctx = @import("eval_ctx.zig");

const McpBridge = core.mcp_bridge_mod.McpBridge;
const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;

/// Outputs larger than this threshold auto-spill into `*1` with a compact shape + preview.
pub const auto_spill_bytes: usize = 4 * 1024;
/// Hard cap on images explicitly attached to a single `eval` return via `(img/view ...)`.
pub const max_viewed_images: usize = 4;

/// Context for one `eval` tool invocation inside `Engine.runTurn`.
pub const EvalContext = struct {
    engine: *core.Engine,
    gpa: Allocator,
    cfg: *const tools.config.LoadedConfig,
    mcp_bridge: *McpBridge,
    vfs: *voidfs.VoidFS,
    session_id: []const u8,
    session_cwd: []const u8,
    agent_id: []const u8 = "main",
    turn_num: u32 = 1,
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    user_goal: []const u8 = "",
    sink: ?core.EventSink = null,
    client: llm.Client,
    cancel_flag: *const std.atomic.Value(bool),
    /// Active cron job ID when executing inside a `:mode :eval` cron tick (`#29`).
    cron_job_id: ?[]const u8 = null,
    /// Optional wake message accumulator populated by `(cron/wake "...")` (`#29`).
    cron_wake_out: ?*std.ArrayList(u8) = null,
    /// Optional staged compaction slot populated by `(ctx/compact {...})` and committed post-batch (`#36`).
    pending_compact: ?*?eval_ctx.PendingCompact = null,
    /// Per-turn interactive approval waiting policy (`#44`).
    approval_policy: core.judge_mod.ApprovalPolicy = .{},
};

const EvalArgs = struct {
    code: ?[]const u8 = null,
    file: ?[]const u8 = null,
    blobs: ?std.json.Value = null,
    dry_run: ?bool = null,
    budget: ?struct {
        max_steps: ?u64 = null,
        timeout_ms: ?u64 = null,
        max_mem_bytes: ?usize = null,
        max_calls: ?u32 = null,
        max_depth: ?u16 = null,
    } = null,
};

const BridgeState = struct {
    ctx: EvalContext,
    dry_run: bool,
    now_ms: i64,
    next_media_seq: u32 = 1,
    next_sh_seq: u32 = 0,
    /// Warnings collected when reading `STALE` or `MAYBE_STALE` bindings.
    stale_warnings: std.ArrayList([]u8) = .empty,
    /// `data:<mime>;base64,...` URIs explicitly requested via `(img/view ...)`.
    viewed_images: std.ArrayList([]u8) = .empty,
    /// Most recent provenance observed during this eval (attached to `(def ...)` / `*1`).
    last_prov: voidfs.store.Provenance = .literal,
    last_prov_storage: std.heap.ArenaAllocator,
    read_deps: std.ArrayList([]u8) = .empty,

    fn deinit(self: *BridgeState) void {
        for (self.stale_warnings.items) |w| self.ctx.gpa.free(w);
        self.stale_warnings.deinit(self.ctx.gpa);
        for (self.viewed_images.items) |im| self.ctx.gpa.free(im);
        self.viewed_images.deinit(self.ctx.gpa);
        for (self.read_deps.items) |d| self.ctx.gpa.free(d);
        self.read_deps.deinit(self.ctx.gpa);
        self.last_prov_storage.deinit();
    }

    fn setProv(self: *BridgeState, prov: voidfs.store.Provenance) void {
        self.last_prov = prov;
    }

    fn hostBridge(self: *BridgeState) lisp.HostBridge {
        return .{
            .ctx = self,
            .callHostFn = callHostErased,
            .lookupPersistentFn = lookupPersistentErased,
            .commitDefFn = commitDefErased,
            .undefFn = undefErased,
            .loadSourceFn = loadSourceErased,
        };
    }

    fn lookupPersistentErased(raw: *anyopaque, aa: Allocator, name: []const u8) Allocator.Error!?Value {
        const self: *BridgeState = @ptrCast(@alignCast(raw));
        const hit = try self.ctx.vfs.getAgentValueClone(aa, self.ctx.agent_id, name, self.now_ms) orelse return null;
        // Track read dependency for derived provenance propagation.
        self.recordReadDep(name);
        if (hit.meta.freshness != .fresh) {
            const w = try self.ctx.gpa.print("[warn: read {s} binding '{s}' ({s}, cached at turn {d})]", .{
                hit.meta.freshness.label(),
                hit.meta.name,
                hit.meta.stale_reason,
                hit.meta.created_turn,
            });
            errdefer self.ctx.gpa.free(w);
            try self.stale_warnings.append(self.ctx.gpa, w);
        }
        return hit.value;
    }

    fn commitDefErased(raw: *anyopaque, name: []const u8, v: Value, opts: lisp.DefOptions) EvalError!void {
        const self: *BridgeState = @ptrCast(@alignCast(raw));
        const prov: voidfs.store.Provenance = if (self.last_prov != .literal)
            self.last_prov
        else if (self.read_deps.items.len > 0)
            .{ .derived = .{ .deps = self.read_deps.items } }
        else
            .literal;
        self.ctx.vfs.putAgentValue(
            self.ctx.agent_id,
            name,
            v,
            self.ctx.turn_num,
            self.now_ms,
            opts.ttl_ms,
            prov,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotPersistable => error.NotPersistable,
            error.QuotaExceeded => error.BudgetMemExceeded,
        };
        self.last_prov = .literal;
    }

    fn undefErased(raw: *anyopaque, name: []const u8) void {
        const self: *BridgeState = @ptrCast(@alignCast(raw));
        self.ctx.vfs.removeAgentValue(self.ctx.agent_id, name);
    }

    fn loadSourceErased(raw: *anyopaque, aa: Allocator, path: []const u8) EvalError![]const u8 {
        const self: *BridgeState = @ptrCast(@alignCast(raw));
        const text = self.ctx.vfs.readAlloc(self.ctx.agent_id, path, null, null, self.now_ms) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.HostError,
            };
        };
        defer self.ctx.gpa.free(text);
        return try aa.dupe(u8, text);
    }

    fn recordReadDep(self: *BridgeState, name: []const u8) void {
        for (self.read_deps.items) |d| {
            if (std.mem.eql(u8, d, name)) return;
        }
        const dup = self.ctx.gpa.dupe(u8, name) catch return;
        self.read_deps.append(self.ctx.gpa, dup) catch self.ctx.gpa.free(dup);
    }

    fn callHostErased(
        raw: *anyopaque,
        aa: Allocator,
        name: []const u8,
        args: []const Value,
        remaining_ms: u64,
        err_buf: *[256]u8,
        err_len: *usize,
    ) EvalError!Value {
        const self: *BridgeState = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, name, "help")) return try voidfs.bridge.handleHelp(aa, args);
        if (std.mem.eql(u8, name, "env")) return try voidfs.bridge.handleEnv(self.ctx.vfs, self.ctx.gpa, self.ctx.agent_id, self.now_ms, aa);
        if (std.mem.eql(u8, name, "meta")) return try voidfs.bridge.handleMeta(self.ctx.vfs, self.ctx.agent_id, self.now_ms, aa, args);
        if (std.mem.eql(u8, name, "fresh?")) return try voidfs.bridge.handleFresh(self.ctx.vfs, self.ctx.gpa, self.ctx.agent_id, self.now_ms, args);
        if (std.mem.eql(u8, name, "sh")) return try eval_host.handleSh(self.ctx, aa, args, self.dry_run, &self.next_sh_seq, self.last_prov_storage.allocator(), &self.last_prov);
        if (std.mem.startsWith(u8, name, "fs/")) return try eval_host.handleFs(self.ctx, aa, name, args, self.dry_run, self.last_prov_storage.allocator(), &self.last_prov);
        if (std.mem.eql(u8, name, "tool/call")) return try self.handleToolCall(aa, args);
        if (std.mem.startsWith(u8, name, "mcp/")) return try self.handleMcp(aa, name, args);
        if (std.mem.startsWith(u8, name, "void/")) return try voidfs.bridge.handleVoid(self.ctx.vfs, self.ctx.gpa, self.ctx.agent_id, self.now_ms, aa, name, args);
        if (std.mem.startsWith(u8, name, "img/")) return try self.handleImg(aa, name, args);
        if (std.mem.startsWith(u8, name, "history/")) return try self.handleHistory(aa, name, args);
        if (std.mem.startsWith(u8, name, "agent/")) return try eval_agents.handleAgent(self.ctx, aa, name, args, remaining_ms, self.now_ms);
        if (std.mem.startsWith(u8, name, "sys/")) return try eval_agents.handleSys(self.ctx, aa, name, args);
        if (std.mem.startsWith(u8, name, "loop/")) return try eval_autonomy.handleLoop(self.ctx, aa, name, args);
        if (std.mem.startsWith(u8, name, "cron/")) return try eval_autonomy.handleCron(self.ctx, aa, name, args);
        if (std.mem.startsWith(u8, name, "ctx/")) return try eval_ctx.handleCtx(self.ctx, aa, name, args);
        if (std.mem.eql(u8, name, "vram/workflow")) return try eval_media.handleVramWorkflow(self.ctx, aa, args);
        const w = std.mem.print(err_buf, "unknown host function '{s}'; see (help)", .{name}) catch err_buf[0..0];
        err_len.* = w.len;
        return error.UnboundSymbol;
    }

    fn handleToolCall(self: *BridgeState, aa: Allocator, args: []const Value) EvalError!Value {
        if (args.len != 2 or args[0] != .string or args[1] != .map) {
            return makeResultErr(aa, "tool/call expects (tool/call \"name\" {:arg ...})");
        }
        const tname = args[0].string;
        // Block recursive eval inside eval.
        if (std.mem.eql(u8, tname, "eval")) {
            return makeResultErr(aa, "permission denied: recursive eval is forbidden");
        }
        if (!tool_dispatch.isToolAllowed(self.ctx.tool_mode, self.ctx.allowed_tools, tname)) {
            if (eval_host.isEvalHostToolAllowed(self.ctx.tool_mode, self.ctx.allowed_tools, tname)) {
                return makeResultErr(aa, "permission denied: tool/call blocked in eval-only mode — use (sh cmd), (fs/read path), (fs/write path content), (fs/edit path old new), (fs/glob pat), or (fs/grep pat)");
            }
            return makeResultErr(aa, "permission denied: tool blocked by allowed_tools/tool_mode");
        }
        var args_json_buf: std.ArrayList(u8) = .empty;
        errdefer args_json_buf.deinit(aa);
        try lisp.value.toJson(aa, args[1], &args_json_buf);
        const args_json = args_json_buf.items;

        if (self.dry_run and isMutativeTool(tname, args[1])) {
            var entries: []const lisp.value.MapEntry = &.{};
            entries = try lisp.value.mapAssoc(aa, entries, "ok", .{ .bool = true });
            entries = try lisp.value.mapAssoc(aa, entries, "dry_run", .{ .bool = true });
            entries = try lisp.value.mapAssoc(aa, entries, "tool", .{ .string = try aa.dupe(u8, tname) });
            entries = try lisp.value.mapAssoc(aa, entries, "args", args[1]);
            entries = try lisp.value.mapAssoc(aa, entries, "preview", .{ .string = try aa.print("dry-run skipped mutative tool '{s}'", .{tname}) });
            return .{ .map = entries };
        }

        var tr = try tool_dispatch.executeToolGuarded(
            self.ctx.engine,
            self.ctx.gpa,
            self.ctx.cfg,
            self.ctx.session_id,
            self.ctx.session_cwd,
            tname,
            args_json,
            self.ctx.client,
        );
        defer tr.deinit(self.ctx.gpa);

        // Track provenance for automatic staleness detection on subsequent edits/bash.
        if (tr.exit_code == 0) {
            if (std.mem.eql(u8, tname, "read")) {
                if (lisp.value.mapGet(args[1].map, "path")) |pv| {
                    if (pv == .string) {
                        const pdup = self.last_prov_storage.allocator().dupe(u8, pv.string) catch "";
                        if (voidfs.isVoidPath(pv.string)) {
                            self.setProv(.{ .void_path = .{ .path = pdup, .rev = 0 } });
                        } else {
                            self.setProv(.{ .file = .{ .path = pdup } });
                        }
                    }
                }
            } else if (std.mem.eql(u8, tname, "bash")) {
                const cmd = if (lisp.value.mapGet(args[1].map, "cmd")) |cv| (if (cv == .string) cv.string else "") else "";
                const cdup = self.last_prov_storage.allocator().dupe(u8, cmd) catch "";
                self.setProv(.{ .bash = .{ .cmd = cdup } });
            }
        }

        var entries: []const lisp.value.MapEntry = &.{};
        entries = try lisp.value.mapAssoc(aa, entries, "ok", .{ .bool = tr.exit_code == 0 });
        entries = try lisp.value.mapAssoc(aa, entries, "exit_code", .{ .int = tr.exit_code });
        entries = try lisp.value.mapAssoc(aa, entries, "output", .{ .string = try aa.dupe(u8, tr.output) });
        return .{ .map = entries };
    }

    fn handleMcp(self: *BridgeState, aa: Allocator, name: []const u8, args: []const Value) EvalError!Value {
        if (std.mem.eql(u8, name, "mcp/servers")) {
            var seen: std.ArrayList([]const u8) = .empty;
            errdefer seen.deinit(aa);
            for (self.ctx.mcp_bridge.entries.items) |e| {
                const srv = extractMcpServer(e.exposed_name);
                var dup = false;
                for (seen.items) |s| if (std.mem.eql(u8, s, srv)) {
                    dup = true;
                    break;
                };
                if (!dup) try seen.append(aa, try aa.dupe(u8, srv));
            }
            const out = try aa.alloc(Value, seen.items.len);
            for (seen.items, 0..) |s, i| out[i] = .{ .string = s };
            return .{ .vec = out };
        }
        if (std.mem.eql(u8, name, "mcp/tools")) {
            if (args.len != 1 or args[0] != .string) return makeResultErr(aa, "mcp/tools expects (mcp/tools \"server\")");
            const prefix = try aa.print("mcp_{s}_", .{args[0].string});
            var list: std.ArrayList(Value) = .empty;
            errdefer list.deinit(aa);
            for (self.ctx.mcp_bridge.entries.items) |e| {
                if (!std.mem.startsWith(u8, e.exposed_name, prefix)) continue;
                var m: []const lisp.value.MapEntry = &.{};
                m = try lisp.value.mapAssoc(aa, m, "name", .{ .string = try aa.dupe(u8, e.remote_name) });
                m = try lisp.value.mapAssoc(aa, m, "description", .{ .string = try aa.dupe(u8, e.description) });
                try list.append(aa, .{ .map = m });
            }
            return .{ .vec = try list.toOwnedSlice(aa) };
        }
        if (std.mem.eql(u8, name, "mcp/schema")) {
            if (args.len != 2 or args[0] != .string or args[1] != .string) return makeResultErr(aa, "mcp/schema expects (mcp/schema \"srv\" \"tool\")");
            const exposed = try aa.print("mcp_{s}_{s}", .{ args[0].string, args[1].string });
            for (self.ctx.mcp_bridge.entries.items) |e| {
                if (std.mem.eql(u8, e.exposed_name, exposed)) {
                    return lisp.value.fromJson(aa, e.schema_json) catch .{ .string = try aa.dupe(u8, e.schema_json) };
                }
            }
            return .nil;
        }
        if (std.mem.eql(u8, name, "mcp/call")) {
            return try self.execSingleMcpCall(aa, args);
        }
        if (std.mem.eql(u8, name, "mcp/batch")) {
            if (args.len != 1 or args[0] != .vec) {
                return makeResultErr(aa, "mcp/batch expects (mcp/batch [{:server \"s\" :tool \"t\" :args {...}} ...])");
            }
            const items = args[0].vec;
            const out = try aa.alloc(Value, items.len);
            for (items, 0..) |item, i| {
                if (self.ctx.cancel_flag.load(.acquire)) return error.Cancelled;
                if (item == .vec and item.vec.len == 3) {
                    out[i] = try self.execSingleMcpCall(aa, item.vec);
                } else if (item == .map) {
                    const sv = lisp.value.mapGet(item.map, "server") orelse {
                        out[i] = try makeResultErr(aa, "mcp/batch item missing :server");
                        continue;
                    };
                    const tv = lisp.value.mapGet(item.map, "tool") orelse {
                        out[i] = try makeResultErr(aa, "mcp/batch item missing :tool");
                        continue;
                    };
                    const av = lisp.value.mapGet(item.map, "args") orelse Value{ .map = &.{} };
                    const call_args = [_]Value{ sv, tv, av };
                    out[i] = try self.execSingleMcpCall(aa, &call_args);
                } else {
                    out[i] = try makeResultErr(aa, "mcp/batch item must be {:server :tool :args} or [srv tool args]");
                }
            }
            return .{ .vec = out };
        }
        return makeResultErr(aa, "unknown mcp/* function; see (help :mcp)");
    }

    fn execSingleMcpCall(self: *BridgeState, aa: Allocator, args: []const Value) EvalError!Value {
        if (args.len != 3 or args[0] != .string or args[1] != .string or args[2] != .map) {
            return makeResultErr(aa, "mcp/call expects (mcp/call \"srv\" \"tool\" {:arg ...})");
        }
        const srv = args[0].string;
        const tool = args[1].string;
        const exposed = try aa.print("mcp_{s}_{s}", .{ srv, tool });
        if (!tool_dispatch.isToolAllowed(self.ctx.tool_mode, self.ctx.allowed_tools, exposed)) {
            return makeResultErr(aa, "permission denied: MCP tool blocked by allowed_tools/tool_mode");
        }
        if (self.dry_run) {
            var m: []const lisp.value.MapEntry = &.{};
            m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
            m = try lisp.value.mapAssoc(aa, m, "dry_run", .{ .bool = true });
            m = try lisp.value.mapAssoc(aa, m, "tool", .{ .string = exposed });
            return .{ .map = m };
        }
        var jbuf: std.ArrayList(u8) = .empty;
        errdefer jbuf.deinit(aa);
        try lisp.value.toJson(aa, args[2], &jbuf);
        if (try self.ctx.engine.tools_reg.checkPreToolHooks(self.ctx.gpa, self.ctx.cfg, self.ctx.session_id, self.ctx.session_cwd, exposed, jbuf.items)) |reason| {
            defer self.ctx.gpa.free(reason);
            return makeResultErr(aa, try aa.dupe(u8, reason));
        }
        var tr = try self.ctx.mcp_bridge.call(self.ctx.gpa, exposed, jbuf.items);
        defer tr.deinit(self.ctx.gpa);

        self.ctx.vfs.notifyMcpServerCalled(srv);
        const sdup = self.last_prov_storage.allocator().dupe(u8, srv) catch "";
        const tdup = self.last_prov_storage.allocator().dupe(u8, tool) catch "";
        self.setProv(.{ .mcp = .{ .server = sdup, .tool = tdup } });

        var img_refs: std.ArrayList(Value) = .empty;
        errdefer img_refs.deinit(aa);
        for (tr.images) |uri| {
            if (try self.captureDataUriAsImageRef(aa, uri)) |ref| {
                try img_refs.append(aa, .{ .image = ref });
            }
        }

        const data_val = lisp.value.fromJson(aa, tr.output) catch Value{ .string = try aa.dupe(u8, tr.output) };
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = tr.exit_code == 0 });
        m = try lisp.value.mapAssoc(aa, m, "data", data_val);
        if (img_refs.items.len > 0) {
            m = try lisp.value.mapAssoc(aa, m, "images", .{ .vec = try img_refs.toOwnedSlice(aa) });
        }
        if (tr.exit_code != 0) {
            m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = try aa.dupe(u8, tr.output) });
        }
        return .{ .map = m };
    }

    fn handleImg(self: *BridgeState, aa: Allocator, name: []const u8, args: []const Value) EvalError!Value {
        if (std.mem.eql(u8, name, "img/info")) {
            if (args.len != 1 or args[0] != .image) return makeResultErr(aa, "img/info expects an ImageRef");
            const im = args[0].image;
            var m: []const lisp.value.MapEntry = &.{};
            m = try lisp.value.mapAssoc(aa, m, "id", .{ .string = im.id });
            m = try lisp.value.mapAssoc(aa, m, "path", .{ .string = im.path });
            m = try lisp.value.mapAssoc(aa, m, "mime", .{ .string = im.mime });
            m = try lisp.value.mapAssoc(aa, m, "w", .{ .int = @intCast(im.width) });
            m = try lisp.value.mapAssoc(aa, m, "h", .{ .int = @intCast(im.height) });
            m = try lisp.value.mapAssoc(aa, m, "bytes", .{ .int = @intCast(im.bytes) });
            return .{ .map = m };
        }
        if (std.mem.eql(u8, name, "img/save")) {
            if (args.len != 2 or args[0] != .image or args[1] != .string) return makeResultErr(aa, "img/save expects (img/save img dst_path)");
            const ref = self.ctx.vfs.shareMediaPath(aa, args[0].image.path, args[1].string) catch |err| {
                return makeResultErr(aa, try aa.print("img/save failed: {t}", .{err}));
            };
            return .{ .image = ref };
        }
        if (std.mem.eql(u8, name, "img/view")) {
            if (args.len != 1) return makeResultErr(aa, "img/view expects an ImageRef or [ImageRef...]");
            if (args[0] == .image) {
                const ok = try self.attachViewedImage(args[0].image);
                return .{ .bool = ok };
            }
            if (args[0] == .vec) {
                var added: i64 = 0;
                for (args[0].vec) |item| {
                    if (item == .image and try self.attachViewedImage(item.image)) added += 1;
                }
                return .{ .int = added };
            }
            return makeResultErr(aa, "img/view expects an ImageRef or vector of ImageRefs");
        }
        if (std.mem.eql(u8, name, "img/load")) {
            if (args.len != 1 or args[0] != .string) return makeResultErr(aa, "img/load expects (img/load path)");
            const p = args[0].string;
            if (voidfs.isVoidPath(p)) {
                const norm = voidfs.normalizePath(self.ctx.gpa, p) catch return makeResultErr(aa, "invalid /void/ path");
                defer self.ctx.gpa.free(norm);
                const ref = self.ctx.vfs.shareMediaPath(aa, norm, norm) catch return makeResultErr(aa, "image not found in /void/ media");
                return .{ .image = ref };
            }
            const full = if (p.len > 0 and p[0] == '/')
                try self.ctx.gpa.dupe(u8, p)
            else
                try self.ctx.gpa.print("{s}/{s}", .{ self.ctx.session_cwd, p });
            defer self.ctx.gpa.free(full);
            const raw = std.Io.Dir.cwd().readFileAlloc(self.ctx.engine.tools_reg.io, full, self.ctx.gpa, .limited(8 << 20)) catch |err| {
                return makeResultErr(aa, try aa.print("img/load cannot read '{s}': {t}", .{ p, err }));
            };
            defer self.ctx.gpa.free(raw);
            const fname = try self.ctx.gpa.print("load_{d}.png", .{self.next_media_seq});
            defer self.ctx.gpa.free(fname);
            self.next_media_seq += 1;
            const ref = self.ctx.vfs.storeAgentMedia(aa, self.ctx.agent_id, fname, null, raw) catch |err| {
                return makeResultErr(aa, try aa.print("img/load store failed: {t}", .{err}));
            };
            return .{ .image = ref };
        }
        if (std.mem.eql(u8, name, "img/generate")) return try eval_media.handleGenerate(self.ctx, aa, args, &self.next_media_seq);
        if (std.mem.eql(u8, name, "img/edit")) return try eval_media.handleEdit(self.ctx, aa, args, &self.next_media_seq);
        if (std.mem.eql(u8, name, "img/score")) return try eval_media.handleScore(self.ctx, aa, args);
        return makeResultErr(aa, "unknown img/* function; see (help :img)");
    }

    fn handleHistory(self: *BridgeState, aa: Allocator, name: []const u8, args: []const Value) EvalError!Value {
        // Read strictly through `Store` so plain, encrypted (`.jsonl.enc`), and `--private`
        // sessions all work identically (`#51`).
        var all = self.ctx.engine.store.loadAllNodes(self.ctx.session_id) catch |err| {
            return makeResultErr(aa, try aa.print("{s} failed: {t}", .{ name, err }));
        };
        defer all.deinit();

        if (std.mem.eql(u8, name, "history/get")) {
            if (args.len != 1 or args[0] != .string) return makeResultErr(aa, "history/get expects (history/get \"n1\")");
            for (all.nodes) |n| {
                if (std.mem.eql(u8, n.id, args[0].string)) {
                    const txt = n.content orelse "";
                    const clip = txt[0..@min(txt.len, 32 * 1024)];
                    return .{ .string = try aa.dupe(u8, clip) };
                }
            }
            return makeResultErr(aa, "history/get failed: NodeNotFound");
        }
        if (std.mem.eql(u8, name, "history/search")) {
            if (args.len < 1 or args[0] != .string) return makeResultErr(aa, "history/search expects (history/search \"query\" [opts])");
            var limit: usize = 20;
            if (args.len >= 2 and args[1] == .map) {
                if (lisp.value.mapGet(args[1].map, "limit")) |lv| {
                    if (lv == .int and lv.int > 0) limit = @intCast(@min(lv.int, 100));
                }
            }
            var q_fold = try core.search.foldText(aa, args[0].string);
            defer q_fold.deinit(aa);
            var hits: std.ArrayList(Value) = .empty;
            errdefer hits.deinit(aa);
            for (all.nodes) |n| {
                if (hits.items.len >= limit) break;
                const txt = n.content orelse continue;
                var t_fold = try core.search.foldText(aa, txt);
                defer t_fold.deinit(aa);
                const pos = std.mem.find(u8, t_fold.buf, q_fold.buf) orelse continue;
                const orig_p = if (pos < t_fold.orig_off.len) t_fold.orig_off[pos] else 0;
                const s_start = if (orig_p > 40) orig_p - 40 else 0;
                const s_end = @min(txt.len, s_start + 160);
                var m: []const lisp.value.MapEntry = &.{};
                m = try lisp.value.mapAssoc(aa, m, "id", .{ .string = try aa.dupe(u8, n.id) });
                m = try lisp.value.mapAssoc(aa, m, "kind", .{ .keyword = @tagName(n.kind) });
                m = try lisp.value.mapAssoc(aa, m, "snippet", .{ .string = try aa.dupe(u8, txt[s_start..s_end]) });
                m = try lisp.value.mapAssoc(aa, m, "bytes", .{ .int = @intCast(txt.len) });
                try hits.append(aa, .{ .map = m });
            }
            return .{ .vec = try hits.toOwnedSlice(aa) };
        }
        return makeResultErr(aa, "unknown history/* function; see (help :history)");
    }

    fn captureDataUriAsImageRef(self: *BridgeState, aa: Allocator, uri: []const u8) Allocator.Error!?lisp.ImageRef {
        const comma = std.mem.findScalar(u8, uri, ',') orelse return null;
        const header = uri[0..comma];
        const b64 = uri[comma + 1 ..];
        const mime = if (std.mem.startsWith(u8, header, "data:")) blk: {
            const semi = std.mem.findScalar(u8, header, ';') orelse header.len;
            break :blk header["data:".len..semi];
        } else "image/png";
        const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return null;
        const bytes = try self.ctx.gpa.alloc(u8, dec_len);
        defer self.ctx.gpa.free(bytes);
        std.base64.standard.Decoder.decode(bytes, b64) catch return null;

        const fname = try self.ctx.gpa.print("mcp_{d}.png", .{self.next_media_seq});
        defer self.ctx.gpa.free(fname);
        self.next_media_seq += 1;
        return self.ctx.vfs.storeAgentMedia(aa, self.ctx.agent_id, fname, mime, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    fn attachViewedImage(self: *BridgeState, ref: lisp.ImageRef) Allocator.Error!bool {
        if (self.viewed_images.items.len >= max_viewed_images) return false;
        const payload = try self.ctx.vfs.copyMediaBytes(self.ctx.gpa, ref.path) orelse return false;
        defer self.ctx.gpa.free(payload.mime);
        defer self.ctx.gpa.free(payload.data);

        const enc_len = std.base64.standard.Encoder.calcSize(payload.data.len);
        const b64 = try self.ctx.gpa.alloc(u8, enc_len);
        defer self.ctx.gpa.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, payload.data);

        const uri = try self.ctx.gpa.print("data:{s};base64,{s}", .{ payload.mime, b64 });
        errdefer self.ctx.gpa.free(uri);
        try self.viewed_images.append(self.ctx.gpa, uri);
        return true;
    }
};

/// Executes the `eval` core tool call inside `ctx` and returns a `tools.ToolResult`.
pub fn execEval(ctx: EvalContext, args_json: []const u8) Allocator.Error!tools.ToolResult {
    const parsed = std.json.parseFromSlice(EvalArgs, ctx.gpa, args_json, .{ .ignore_unknown_fields = true }) catch {
        return .{ .output = try ctx.gpa.dupe(u8, "error: invalid arguments for eval (expected {\"code\": \"...\"} or {\"file\": \"/void/...\"})"), .exit_code = 2 };
    };
    defer parsed.deinit();

    const now_ms: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(ctx.engine.tools_reg.io, .real).toNanoseconds(), std.time.ns_per_ms));

    var owned_file_code: ?[]u8 = null;
    defer if (owned_file_code) |fc| ctx.gpa.free(fc);
    const code: []const u8 = if (parsed.value.code) |c|
        c
    else if (parsed.value.file) |f| blk: {
        const loaded = ctx.vfs.readAlloc(ctx.agent_id, f, null, null, now_ms) catch |err| {
            return .{ .output = try ctx.gpa.print("error: cannot load eval file '{s}': {t}", .{ f, err }), .exit_code = 1 };
        };
        owned_file_code = loaded;
        break :blk loaded;
    } else {
        return .{ .output = try ctx.gpa.dupe(u8, "error: eval requires either 'code' or 'file'"), .exit_code = 2 };
    };

    var budget: lisp.EvalBudget = .{};
    if (parsed.value.budget) |b| {
        if (b.max_steps) |v| budget.max_steps = v;
        if (b.timeout_ms) |v| budget.timeout_ms = v;
        if (b.max_mem_bytes) |v| budget.max_mem_bytes = v;
        if (b.max_calls) |v| budget.max_calls = v;
        if (b.max_depth) |v| budget.max_depth = v;
    }

    var state: BridgeState = .{
        .ctx = ctx,
        .dry_run = parsed.value.dry_run orelse false,
        .now_ms = now_ms,
        .last_prov_storage = std.heap.ArenaAllocator.init(ctx.gpa),
    };
    defer state.deinit();

    var blobs_list: std.ArrayList(lisp.BlobEntry) = .empty;
    defer blobs_list.deinit(ctx.gpa);
    if (parsed.value.blobs) |bv| {
        if (bv != .object) {
            return .{ .output = try ctx.gpa.dupe(u8, "error: eval 'blobs' must be a JSON object of string values"), .exit_code = 2 };
        }
        var bit = bv.object.iterator();
        while (bit.next()) |kv| {
            if (kv.value_ptr.* != .string) {
                return .{ .output = try ctx.gpa.print("error: eval blob '{s}' must be a string", .{kv.key_ptr.*}), .exit_code = 2 };
            }
            try blobs_list.append(ctx.gpa, .{ .name = kv.key_ptr.*, .content = kv.value_ptr.string });
        }
    }

    var outcome = try lisp.run(ctx.gpa, ctx.engine.tools_reg.io, code, .{
        .budget = budget,
        .cancel_flag = ctx.cancel_flag,
        .bridge = state.hostBridge(),
        .blobs = blobs_list.items,
    });
    defer outcome.deinit();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ctx.gpa);

    for (state.stale_warnings.items) |w| {
        try out.print(ctx.gpa, "{s}\n", .{w});
    }

    if (!outcome.ok) {
        try out.print(ctx.gpa, "error: eval failed ({s}): {s}\nstats: steps={d} elapsed={d}ms calls={d} peak_mem={d}B", .{
            if (outcome.error_kind) |ek| @errorName(ek) else "unknown",
            outcome.error_message,
            outcome.stats.steps,
            outcome.stats.elapsed_ms,
            outcome.stats.calls,
            outcome.stats.peak_mem_bytes,
        });
        if (outcome.stats.committed_defs.len > 0) {
            try out.appendSlice(ctx.gpa, "\ncommitted defs:");
            for (outcome.stats.committed_defs) |d| try out.print(ctx.gpa, " {s}", .{d});
        }
        return .{
            .output = try out.toOwnedSlice(ctx.gpa),
            .images = try state.viewed_images.toOwnedSlice(ctx.gpa),
            .exit_code = 1,
        };
    }

    // Push non-nil results into *1..*3 history.
    if (outcome.value != .nil) {
        ctx.vfs.pushAgentHistory(ctx.agent_id, outcome.value, ctx.turn_num, now_ms, state.last_prov) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotPersistable, error.QuotaExceeded => {},
        };
    }

    if (outcome.edn.len > auto_spill_bytes) {
        const preview_len = protocol.clampUtf8Boundary(outcome.edn, 320);
        try out.print(ctx.gpa, "[spilled -> *1 | {d} B | shape: {s}]\npreview:\n{s}...\nNext: (eval {{\"code\": \"(->> *1 (take 5))\"}})", .{
            outcome.edn.len,
            outcome.shape,
            outcome.edn[0..preview_len],
        });
    } else {
        try out.appendSlice(ctx.gpa, outcome.edn);
    }

    return .{
        .output = try out.toOwnedSlice(ctx.gpa),
        .images = try state.viewed_images.toOwnedSlice(ctx.gpa),
        .exit_code = 0,
    };
}

fn isMutativeTool(name: []const u8, args_map: Value) bool {
    if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "task_status")) return false;
    if (std.mem.eql(u8, name, "edit")) {
        if (lisp.value.mapGet(args_map.map, "path")) |pv| {
            if (pv == .string and voidfs.isVoidPath(pv.string)) return false;
        }
        return true;
    }
    return true;
}

fn extractMcpServer(exposed_name: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, exposed_name, "mcp_")) return exposed_name;
    const rest = exposed_name["mcp_".len..];
    const idx = std.mem.findScalar(u8, rest, '_') orelse rest.len;
    return rest[0..idx];
}

fn makeResultErr(aa: Allocator, msg: []const u8) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = false });
    m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = msg });
    return .{ .map = m };
}
