//! Interactive `/loop` (`#28`) and `/cron` (`#29`) command parsers, daemon HTTP
//! helpers, live telemetry badge fetchers, and TUI dispatchers for `tau chat`.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const chat = @import("chat.zig");
const render = @import("render.zig");
const chat_stream = @import("chat_stream.zig");
const chat_tui = @import("chat_tui.zig");

const autonomy = protocol.autonomy;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.chat);

/// Parsed `/loop ...` slash command intent (`#28`).
pub const LoopSlashAction = union(enum) {
    status,
    stop,
    start: struct {
        goal: []const u8,
        max_iters: ?u32 = null,
        delay_sec: ?u32 = null,
        verify_cmd: ?[]const u8 = null,
    },
};

/// Parsed `/cron ...` slash command intent (`#29`).
pub const CronSlashAction = union(enum) {
    list,
    pause: []const u8,
    resume_job: []const u8,
    cancel: []const u8,
    info: []const u8,
};

/// Parses `/loop [--max N] [--every <Ns|Nm>] [--verify "<cmd>"] <goal>` or `status` / `stop`.
pub fn parseLoopSlashArg(arg_opt: ?[]const u8) LoopSlashAction {
    const raw = std.mem.trim(u8, arg_opt orelse "", " \t\r\n");
    if (raw.len == 0 or std.mem.eql(u8, raw, "status")) return .status;
    if (std.mem.eql(u8, raw, "stop") or std.mem.eql(u8, raw, "cancel")) return .stop;

    var max_iters: ?u32 = null;
    var delay_sec: ?u32 = null;
    var verify_cmd: ?[]const u8 = null;
    var pos: usize = 0;

    while (pos < raw.len) {
        while (pos < raw.len and (raw[pos] == ' ' or raw[pos] == '\t')) : (pos += 1) {}
        if (pos >= raw.len) break;
        if (!std.mem.startsWith(u8, raw[pos..], "--")) break;

        const flag_end = nextWs(raw, pos);
        const flag = raw[pos..flag_end];
        pos = skipWs(raw, flag_end);
        if (pos >= raw.len) break;

        if (std.mem.eql(u8, flag, "--max") or std.mem.eql(u8, flag, "--max-iters")) {
            const val_end = nextWs(raw, pos);
            max_iters = std.fmt.parseInt(u32, raw[pos..val_end], 10) catch null;
            pos = val_end;
        } else if (std.mem.eql(u8, flag, "--every") or std.mem.eql(u8, flag, "--delay")) {
            const val_end = nextWs(raw, pos);
            delay_sec = parseDurationSec(raw[pos..val_end]);
            pos = val_end;
        } else if (std.mem.eql(u8, flag, "--verify")) {
            const extracted = parsePossiblyQuoted(raw, pos);
            verify_cmd = extracted.slice;
            pos = extracted.next_pos;
        } else {
            break;
        }
    }

    const goal = std.mem.trim(u8, raw[pos..], " \t\r\n");
    if (goal.len == 0) return .status;
    return .{ .start = .{
        .goal = goal,
        .max_iters = max_iters,
        .delay_sec = delay_sec,
        .verify_cmd = verify_cmd,
    } };
}

/// Parses `/cron [list | pause <id> | resume <id> | cancel <id> | info <id>]`.
pub fn parseCronSlashArg(arg_opt: ?[]const u8) CronSlashAction {
    const raw = std.mem.trim(u8, arg_opt orelse "", " \t\r\n");
    if (raw.len == 0 or std.mem.eql(u8, raw, "list") or std.mem.eql(u8, raw, "ls")) return .list;
    var it = std.mem.tokenizeAny(u8, raw, " \t");
    const sub = it.next() orelse return .list;
    const id = it.next() orelse return .list;
    if (std.mem.eql(u8, sub, "pause")) return .{ .pause = id };
    if (std.mem.eql(u8, sub, "resume")) return .{ .resume_job = id };
    if (std.mem.eql(u8, sub, "cancel") or std.mem.eql(u8, sub, "rm") or std.mem.eql(u8, sub, "delete")) return .{ .cancel = id };
    if (std.mem.eql(u8, sub, "info") or std.mem.eql(u8, sub, "get") or std.mem.eql(u8, sub, "show")) return .{ .info = id };
    return .list;
}

/// Populates `snap.loop_iter`, `snap.loop_max`, and `snap.active_crons` from daemon HTTP (best-effort).
pub fn fetchAutonomyStatsInto(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []const u8,
    snap: *chat_stream.TelemetrySnapshot,
) void {
    const lpath = gpa.print("/sessions/{s}/loop", .{session_id}) catch return;
    defer gpa.free(lpath);
    if (http.requestJson(gpa, io, endpoint, "GET", lpath, null)) |*resp_c| {
        var resp = resp_c.*;
        defer resp.deinit(gpa);
        if (resp.status == 200) {
            if (std.json.parseFromSlice(autonomy.LoopStateResponse, gpa, resp.body, .{ .ignore_unknown_fields = true })) |p| {
                defer p.deinit();
                if (p.value.status == .running) {
                    snap.loop_iter = p.value.iter;
                    snap.loop_max = p.value.max_iters;
                }
            } else |err| {
                log.debug("loop telemetry parse skipped: {t}", .{err});
            }
        }
    } else |err| {
        log.debug("loop telemetry fetch skipped: {t}", .{err});
    }

    const cpath = gpa.print("/sessions/{s}/crons", .{session_id}) catch return;
    defer gpa.free(cpath);
    if (http.requestJson(gpa, io, endpoint, "GET", cpath, null)) |*resp_c| {
        var resp = resp_c.*;
        defer resp.deinit(gpa);
        if (resp.status == 200) {
            if (std.json.parseFromSlice(autonomy.CronListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true })) |p| {
                defer p.deinit();
                var active: u32 = 0;
                for (p.value.jobs) |j| {
                    if (j.status == .active) active += 1;
                }
                snap.active_crons = active;
            } else |err| {
                log.debug("cron telemetry parse skipped: {t}", .{err});
            }
        }
    } else |err| {
        log.debug("cron telemetry fetch skipped: {t}", .{err});
    }
}

/// Executes `/loop ...` inside interactive raw-mode `tau chat`.
pub fn handleLoopTui(
    model: *chat_tui.ChatTuiModel,
    arg_opt: ?[]const u8,
    ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
) Allocator.Error!void {
    switch (parseLoopSlashArg(arg_opt)) {
        .status => {
            if (!model.enable_network) {
                try model.pushSystem("loop: idle (mock mode)");
                return;
            }
            const msg = try formatLoopStatusAlloc(model.gpa, ctx.io, model.state.endpoint, model.state.session_id);
            defer model.gpa.free(msg);
            try model.pushSystem(msg);
        },
        .stop => {
            if (model.enable_network) {
                const path = try model.gpa.print("/sessions/{s}/loop", .{model.state.session_id});
                defer model.gpa.free(path);
                if (http.requestJson(model.gpa, ctx.io, model.state.endpoint, "DELETE", path, null)) |*r_c| {
                    var r = r_c.*;
                    r.deinit(model.gpa);
                } else |err| {
                    log.warn("/loop stop DELETE failed: {t}", .{err});
                }
            }
            if (model.streaming) model.cancelActiveTurn(ctx.io, true);
            model.telemetry.loop_iter = 0;
            model.telemetry.loop_max = 0;
            model.setToast(.warning, "loop stopped");
        },
        .start => |st| {
            if (model.streaming) {
                model.setToast(.warning, "turn/loop already active — wait or run /loop stop");
                return;
            }
            var user_entry: chat_stream.ChatEntry = .{ .role = .user };
            errdefer user_entry.deinit(model.gpa);
            try user_entry.text.print(model.gpa, "/loop {s}", .{st.goal});
            try model.entries.append(model.gpa, user_entry);
            try model.entries.append(model.gpa, .{ .role = .assistant });
            model.agents.beginMainTurn(st.goal);
            model.scroll.scrollToBottom();
            model.doc_version +%= 1;

            if (!model.enable_network) {
                model.setToast(.info, "loop queued (mock mode)");
                return;
            }

            const body = try std.json.Stringify.valueAlloc(model.gpa, autonomy.LoopStartRequest{
                .goal = st.goal,
                .max_iters = st.max_iters,
                .delay_sec = st.delay_sec,
                .verify_cmd = st.verify_cmd,
                .branch = model.state.branch,
                .reasoning_effort = model.state.reasoning,
                .tool_mode = model.state.tool_mode,
            }, .{ .emit_null_optional_fields = false });
            errdefer model.gpa.free(body);

            const path = try model.gpa.print("/sessions/{s}/loop", .{model.state.session_id});
            errdefer model.gpa.free(path);

            model.turn_cancel.store(false, .release);
            model.streaming = true;
            model.telemetry.loop_iter = 1;
            model.telemetry.loop_max = st.max_iters orelse 25;
            const desktop_bridge: ?chat_stream.DesktopBridge = if (model.state.desktop_socket) |ds| .{
                .session_id = model.state.session_id,
                .desktop_socket = ds,
            } else null;
            model.turn_future = ctx.io.concurrent(chat_stream.sseTurnWorker, .{
                model.gpa,
                ctx.io,
                model.state.endpoint,
                null,
                path,
                body,
                &model.turn_cancel,
                ctx.queue,
                desktop_bridge,
                .on_its_way,
            }) catch {
                model.gpa.free(path);
                model.gpa.free(body);
                model.streaming = false;
                model.setToast(.err, "concurrency unavailable for /loop");
                return;
            };
            model.setToast(.info, "loop started (Esc or /loop stop to halt)");
        },
    }
}

/// Executes `/cron ...` inside interactive raw-mode `tau chat`.
pub fn handleCronTui(
    model: *chat_tui.ChatTuiModel,
    arg_opt: ?[]const u8,
    ctx: *tui.app.Context(chat_stream.ChatAsyncEvent),
) Allocator.Error!void {
    if (!model.enable_network) {
        try model.pushSystem("crons: (mock mode)");
        return;
    }
    const res = try execCronActionAlloc(model.gpa, ctx.io, model.state.endpoint, model.state.session_id, parseCronSlashArg(arg_opt));
    defer model.gpa.free(res.body);
    try model.pushSystem(res.body);
    model.setToast(if (res.ok) .info else .err, res.toast);
}

/// Executes `/loop ...` in piped non-TUI REPL mode.
pub fn handleLoopRepl(st: *chat.ChatState, arg_opt: ?[]const u8) void {
    switch (parseLoopSlashArg(arg_opt)) {
        .status => {
            const msg = formatLoopStatusAlloc(st.gpa, st.io, st.endpoint, st.session_id) catch return;
            defer st.gpa.free(msg);
            render.writeStdout(st.io, msg);
            render.writeStdout(st.io, "\n");
        },
        .stop => {
            const path = st.gpa.print("/sessions/{s}/loop", .{st.session_id}) catch return;
            defer st.gpa.free(path);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "DELETE", path, null) catch return;
            defer resp.deinit(st.gpa);
            render.writeStdout(st.io, "loop stop requested\n");
        },
        .start => |act| {
            const path = st.gpa.print("/sessions/{s}/loop", .{st.session_id}) catch return;
            defer st.gpa.free(path);
            const body = std.json.Stringify.valueAlloc(st.gpa, autonomy.LoopStartRequest{
                .goal = act.goal,
                .max_iters = act.max_iters,
                .delay_sec = act.delay_sec,
                .verify_cmd = act.verify_cmd,
                .branch = st.branch,
                .reasoning_effort = st.reasoning,
            }, .{ .emit_null_optional_fields = false }) catch return;
            defer st.gpa.free(body);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch return;
            defer resp.deinit(st.gpa);
            render.writeStdout(st.io, resp.body);
            render.writeStdout(st.io, "\n");
        },
    }
}

/// Executes `/cron ...` in piped non-TUI REPL mode.
pub fn handleCronRepl(st: *chat.ChatState, arg_opt: ?[]const u8) void {
    const res = execCronActionAlloc(st.gpa, st.io, st.endpoint, st.session_id, parseCronSlashArg(arg_opt)) catch return;
    defer st.gpa.free(res.body);
    render.writeStdout(st.io, res.body);
    render.writeStdout(st.io, "\n");
}

fn formatLoopStatusAlloc(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, sid: []const u8) Allocator.Error![]u8 {
    const path = try gpa.print("/sessions/{s}/loop", .{sid});
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch return try gpa.dupe(u8, "loop: unreachable");
    defer resp.deinit(gpa);
    const parsed = std.json.parseFromSlice(autonomy.LoopStateResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        return try gpa.dupe(u8, resp.body);
    };
    defer parsed.deinit();
    const v = parsed.value;
    return try gpa.print("loop [{s}] iter={d}/{d} goal={s}{s}{s}", .{
        v.status.label(),
        v.iter,
        v.max_iters,
        if (v.goal.len > 0) v.goal else "-",
        if (v.summary != null) "\nsummary: " else "",
        v.summary orelse "",
    });
}

fn execCronActionAlloc(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    sid: []const u8,
    act: CronSlashAction,
) Allocator.Error!struct { ok: bool, toast: []const u8, body: []u8 } {
    switch (act) {
        .list => {
            const path = try gpa.print("/sessions/{s}/crons", .{sid});
            defer gpa.free(path);
            var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch {
                return .{ .ok = false, .toast = "cron list failed", .body = try gpa.dupe(u8, "failed to reach daemon /crons") };
            };
            defer resp.deinit(gpa);
            const parsed = std.json.parseFromSlice(autonomy.CronListResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
                return .{ .ok = true, .toast = "crons", .body = try gpa.dupe(u8, resp.body) };
            };
            defer parsed.deinit();
            if (parsed.value.jobs.len == 0) {
                return .{ .ok = true, .toast = "no crons", .body = try gpa.dupe(u8, "No cron jobs on this session. The model can create them via (cron/create {...}) in eval.") };
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.print(gpa, "Cron jobs ({d}):", .{parsed.value.jobs.len});
            for (parsed.value.jobs) |j| {
                try out.print(gpa, "\n  • {s} [{s}] mode={s} trigger={s} iter={d}/{d} state={s}", .{
                    j.id, j.status.label(), j.mode.label(), j.trigger_kind.label(), j.iter, j.max_iters, j.state_edn,
                });
            }
            return .{ .ok = true, .toast = "crons listed", .body = try out.toOwnedSlice(gpa) };
        },
        .pause, .resume_job => |jid| {
            const is_pause = act == .pause;
            const path = try gpa.print("/sessions/{s}/crons/{s}", .{ sid, jid });
            defer gpa.free(path);
            const body_json = if (is_pause) "{\"status\":\"paused\"}" else "{\"status\":\"active\"}";
            var resp = http.requestJson(gpa, io, endpoint, "PATCH", path, body_json) catch {
                return .{ .ok = false, .toast = "cron update failed", .body = try gpa.dupe(u8, "failed to update cron job") };
            };
            defer resp.deinit(gpa);
            const ok = resp.status == 200;
            const label = if (is_pause) "paused" else "resumed";
            return .{
                .ok = ok,
                .toast = if (ok) (if (is_pause) "cron paused" else "cron resumed") else "cron not found",
                .body = try gpa.print("cron {s}: {s}", .{ jid, if (ok) label else resp.body }),
            };
        },
        .cancel => |jid| {
            const path = try gpa.print("/sessions/{s}/crons/{s}", .{ sid, jid });
            defer gpa.free(path);
            var resp = http.requestJson(gpa, io, endpoint, "DELETE", path, null) catch {
                return .{ .ok = false, .toast = "cron cancel failed", .body = try gpa.dupe(u8, "failed to cancel cron job") };
            };
            defer resp.deinit(gpa);
            const ok = resp.status == 200;
            return .{
                .ok = ok,
                .toast = if (ok) "cron cancelled" else "cron not found",
                .body = try gpa.print("cron {s}: {s}", .{ jid, if (ok) "cancelled" else resp.body }),
            };
        },
        .info => |jid| {
            const path = try gpa.print("/sessions/{s}/crons/{s}", .{ sid, jid });
            defer gpa.free(path);
            var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch {
                return .{ .ok = false, .toast = "cron info failed", .body = try gpa.dupe(u8, "failed to fetch cron job") };
            };
            defer resp.deinit(gpa);
            return .{ .ok = resp.status == 200, .toast = "cron info", .body = try gpa.dupe(u8, resp.body) };
        },
    }
}

fn nextWs(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and s[i] != ' ' and s[i] != '\t') : (i += 1) {}
    return i;
}

fn skipWs(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
    return i;
}

fn parseDurationSec(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;
    const last = raw[raw.len - 1];
    if (last == 's' or last == 'S') {
        return std.fmt.parseInt(u32, raw[0 .. raw.len - 1], 10) catch null;
    }
    if (last == 'm' or last == 'M') {
        const mins = std.fmt.parseInt(u32, raw[0 .. raw.len - 1], 10) catch return null;
        return mins *| 60;
    }
    return std.fmt.parseInt(u32, raw, 10) catch null;
}

fn parsePossiblyQuoted(s: []const u8, start: usize) struct { slice: []const u8, next_pos: usize } {
    if (start < s.len and (s[start] == '"' or s[start] == '\'')) {
        const q = s[start];
        var i = start + 1;
        while (i < s.len and s[i] != q) : (i += 1) {}
        return .{ .slice = s[start + 1 .. i], .next_pos = if (i < s.len) i + 1 else i };
    }
    const end = nextWs(s, start);
    return .{ .slice = s[start..end], .next_pos = end };
}

test "parseLoopSlashArg parses status, stop, flags, quoted --verify, and goal" {
    try std.testing.expectEqual(LoopSlashAction.status, parseLoopSlashArg(null));
    try std.testing.expectEqual(LoopSlashAction.status, parseLoopSlashArg("status"));
    try std.testing.expectEqual(LoopSlashAction.stop, parseLoopSlashArg("stop"));

    const a = parseLoopSlashArg("--max 40 --every 15s --verify \"zig build test\" Fix all tests");
    try std.testing.expectEqual(@as(?u32, 40), a.start.max_iters);
    try std.testing.expectEqual(@as(?u32, 15), a.start.delay_sec);
    try std.testing.expectEqualStrings("zig build test", a.start.verify_cmd.?);
    try std.testing.expectEqualStrings("Fix all tests", a.start.goal);

    const b = parseLoopSlashArg("--every 2m Polish docs");
    try std.testing.expectEqual(@as(?u32, 120), b.start.delay_sec);
    try std.testing.expectEqualStrings("Polish docs", b.start.goal);
}

test "parseCronSlashArg parses list, pause, resume, cancel, and info" {
    try std.testing.expectEqual(CronSlashAction.list, parseCronSlashArg(null));
    try std.testing.expectEqualStrings("watch-1", parseCronSlashArg("pause watch-1").pause);
    try std.testing.expectEqualStrings("watch-1", parseCronSlashArg("resume watch-1").resume_job);
    try std.testing.expectEqualStrings("watch-1", parseCronSlashArg("cancel watch-1").cancel);
    try std.testing.expectEqualStrings("watch-1", parseCronSlashArg("info watch-1").info);
}
