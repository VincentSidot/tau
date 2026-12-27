//! Shared `VoidFS` <-> `lisp` host-bridge helpers reused by both `core/eval_bridge.zig`
//! (agent `eval` tool) and standalone `apps/tau-lang/` (zero logic duplication).

const std = @import("std");
const lisp = @import("lisp");
const root = @import("root.zig");

const Allocator = std.mem.Allocator;
const Value = lisp.Value;
const EvalError = lisp.EvalError;
const VoidFS = root.VoidFS;

/// Reads a static `/void/manual/<topic>` help page for `(help)` / `(help :topic)`.
pub fn handleHelp(aa: Allocator, args: []const Value) EvalError!Value {
    const topic = if (args.len >= 1) (args[0].asKey() orelse "index") else "index";
    const text = root.manual.readTopic(topic) orelse (root.manual.readTopic("index") orelse "");
    return .{ .string = try aa.dupe(u8, text) };
}

/// Reads `/void/self/env` summary for `(env)`.
pub fn handleEnv(vfs: *VoidFS, gpa: Allocator, agent_id: []const u8, now_ms: i64, aa: Allocator) EvalError!Value {
    const text = vfs.readAlloc(agent_id, "/void/self/env", null, null, now_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .string = "" },
    };
    defer gpa.free(text);
    return .{ .string = try aa.dupe(u8, text) };
}

/// Returns all persistent binding names (`def`, `defn!`, `defmacro!`, `*1..*3`) for `agent_id` in `aa`.
pub fn listBindingNamesAlloc(vfs: *VoidFS, agent_id: []const u8, aa: Allocator) Allocator.Error![]const []const u8 {
    vfs.mu.lockUncancelable(vfs.io);
    defer vfs.mu.unlock(vfs.io);
    for (vfs.agents.items) |*a| {
        if (std.mem.eql(u8, a.id, agent_id)) {
            const out = try aa.alloc([]const u8, a.values.entries.items.len);
            for (a.values.entries.items, 0..) |e, i| {
                out[i] = try aa.dupe(u8, e.name);
            }
            return out;
        }
    }
    return &.{};
}

/// Returns freshness/provenance metadata map for `(meta 'sym)`.
pub fn handleMeta(vfs: *VoidFS, agent_id: []const u8, now_ms: i64, aa: Allocator, args: []const Value) EvalError!Value {
    if (args.len != 1) return error.ArityError;
    const sym = switch (args[0]) {
        .symbol => |s| s,
        .string => |s| s,
        .keyword => |k| k,
        else => return error.TypeError,
    };
    const hit = try vfs.getAgentValueClone(aa, agent_id, sym, now_ms) orelse return .nil;
    var entries: []const lisp.value.MapEntry = &.{};
    entries = try lisp.value.mapAssoc(aa, entries, "name", .{ .string = hit.meta.name });
    entries = try lisp.value.mapAssoc(aa, entries, "bytes", .{ .int = @intCast(hit.meta.approx_bytes) });
    entries = try lisp.value.mapAssoc(aa, entries, "turn", .{ .int = @intCast(hit.meta.created_turn) });
    entries = try lisp.value.mapAssoc(aa, entries, "fresh", .{ .bool = hit.meta.freshness == .fresh });
    entries = try lisp.value.mapAssoc(aa, entries, "status", .{ .keyword = hit.meta.freshness.label() });
    if (hit.meta.stale_reason.len > 0) {
        entries = try lisp.value.mapAssoc(aa, entries, "reason", .{ .string = hit.meta.stale_reason });
    }
    return .{ .map = entries };
}

/// Returns boolean freshness status for `(fresh? 'sym)`.
pub fn handleFresh(vfs: *VoidFS, gpa: Allocator, agent_id: []const u8, now_ms: i64, args: []const Value) EvalError!Value {
    if (args.len != 1) return error.ArityError;
    const sym = switch (args[0]) {
        .symbol => |s| s,
        .string => |s| s,
        .keyword => |k| k,
        else => return error.TypeError,
    };
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const hit = try vfs.getAgentValueClone(scratch.allocator(), agent_id, sym, now_ms) orelse return .{ .bool = false };
    return .{ .bool = hit.meta.freshness == .fresh };
}

/// Dispatches all `void/*` primitives (`void/tree`, `ls`, `read`, `write`, `append`, `patch`, `rm`, `grep`).
pub fn handleVoid(
    vfs: *VoidFS,
    gpa: Allocator,
    agent_id: []const u8,
    now_ms: i64,
    aa: Allocator,
    name: []const u8,
    args: []const Value,
) EvalError!Value {
    if (std.mem.eql(u8, name, "void/tree")) {
        const txt = vfs.readAlloc(agent_id, "/void", null, null, now_ms) catch |err| return mapVoidErr(aa, err);
        defer gpa.free(txt);
        return .{ .string = try aa.dupe(u8, txt) };
    }
    if (std.mem.eql(u8, name, "void/ls")) {
        const path = if (args.len >= 1 and args[0] == .string) args[0].string else "/void/self/scratch";
        const txt = vfs.readAlloc(agent_id, path, null, null, now_ms) catch |err| return mapVoidErr(aa, err);
        defer gpa.free(txt);
        return .{ .string = try aa.dupe(u8, txt) };
    }
    if (std.mem.eql(u8, name, "void/read")) {
        if (args.len < 1 or args[0] != .string) return makeResultErr(aa, "void/read expects (void/read path)");
        const txt = vfs.readAlloc(agent_id, args[0].string, null, null, now_ms) catch |err| return mapVoidErr(aa, err);
        defer gpa.free(txt);
        if (std.mem.endsWith(u8, args[0].string, ".json")) {
            return lisp.value.fromJson(aa, txt) catch Value{ .string = try aa.dupe(u8, txt) };
        }
        return .{ .string = try aa.dupe(u8, txt) };
    }
    if (std.mem.eql(u8, name, "void/write")) {
        if (args.len != 2 or args[0] != .string) return makeResultErr(aa, "void/write expects (void/write path val)");
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(aa);
        if (args[1] == .string) {
            try buf.appendSlice(aa, args[1].string);
        } else {
            try lisp.value.formatEdn(aa, args[1], &buf, 256 * 1024);
        }
        var w = vfs.editAlloc(agent_id, args[0].string, "", buf.items) catch |err| return mapVoidErr(aa, err);
        defer w.deinit(gpa);
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "path", .{ .string = try aa.dupe(u8, w.normalized_path) });
        m = try lisp.value.mapAssoc(aa, m, "rev", .{ .int = @intCast(w.rev) });
        return .{ .map = m };
    }
    if (std.mem.eql(u8, name, "void/append")) {
        if (args.len != 2 or args[0] != .string or args[1] != .string) return makeResultErr(aa, "void/append expects (void/append path line)");
        var w = vfs.editAlloc(agent_id, args[0].string, "", args[1].string) catch |err| return mapVoidErr(aa, err);
        defer w.deinit(gpa);
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "rev", .{ .int = @intCast(w.rev) });
        return .{ .map = m };
    }
    if (std.mem.eql(u8, name, "void/patch")) {
        if (args.len != 3 or args[0] != .string or args[1] != .string or args[2] != .string) {
            return makeResultErr(aa, "void/patch expects (void/patch path old new)");
        }
        var w = vfs.editAlloc(agent_id, args[0].string, args[1].string, args[2].string) catch |err| return mapVoidErr(aa, err);
        defer w.deinit(gpa);
        var m: []const lisp.value.MapEntry = &.{};
        m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = true });
        m = try lisp.value.mapAssoc(aa, m, "rev", .{ .int = @intCast(w.rev) });
        return .{ .map = m };
    }
    if (std.mem.eql(u8, name, "void/rm")) {
        if (args.len != 1 or args[0] != .string) return makeResultErr(aa, "void/rm expects (void/rm path)");
        const removed = vfs.remove(agent_id, args[0].string) catch |err| return mapVoidErr(aa, err);
        return .{ .bool = removed };
    }
    if (std.mem.eql(u8, name, "void/grep")) {
        if (args.len < 1 or args[0] != .string) return makeResultErr(aa, "void/grep expects (void/grep pattern [path])");
        const prefix = if (args.len >= 2 and args[1] == .string) args[1].string else "/void/self/scratch";
        const txt = vfs.grepAlloc(agent_id, args[0].string, prefix, 64) catch |err| return mapVoidErr(aa, err);
        defer gpa.free(txt);
        return .{ .string = try aa.dupe(u8, txt) };
    }
    return makeResultErr(aa, "unknown void/* function; see (help :void)");
}

fn makeResultErr(aa: Allocator, msg: []const u8) EvalError!Value {
    var m: []const lisp.value.MapEntry = &.{};
    m = try lisp.value.mapAssoc(aa, m, "ok", .{ .bool = false });
    m = try lisp.value.mapAssoc(aa, m, "error", .{ .string = msg });
    return .{ .map = m };
}

fn mapVoidErr(aa: Allocator, err: root.Error) EvalError!Value {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return makeResultErr(aa, try aa.print("void error: {t}", .{err}));
}
