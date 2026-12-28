//! Atomic disk persistence helpers (`<sessions_dir>/<sid>.crons.json`) for
//! `CronScheduler` (`#29`). Private sessions (`p-*`) are never written to disk.

const std = @import("std");
const protocol = @import("protocol");
const scheduler = @import("scheduler.zig");

const autonomy = protocol.autonomy;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.core);

/// Formats `/void/self/cron` read-only summary for `session_id` (caller holds `sched.mu`).
pub fn formatVoidSummary(gpa: Allocator, jobs: []const scheduler.CronJob, session_id: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var count: usize = 0;
    for (jobs) |j| {
        if (std.mem.eql(u8, j.session_id, session_id)) count += 1;
    }
    try out.print(gpa, "jobs: {d}\n", .{count});
    for (jobs) |j| {
        if (!std.mem.eql(u8, j.session_id, session_id)) continue;
        try out.print(gpa, "- {s} [{s}] mode={s} trigger={s} iter={d}/{d} state={s}\n", .{
            j.id, j.status.label(), j.mode.label(), j.trigger_kind.label(), j.iter, j.max_iters, j.state_edn,
        });
    }
    return out.toOwnedSlice(gpa);
}

/// Atomically writes `body` to `<sessions_dir>/<session_id>.crons.json` via `.tmp` + rename.
pub fn writeSessionCronsAtomic(gpa: Allocator, io: std.Io, sessions_dir: []const u8, session_id: []const u8, body: []const u8) void {
    if (protocol.isPrivateSessionId(session_id)) return;
    const final_path = gpa.print("{s}/{s}.crons.json", .{ sessions_dir, session_id }) catch return;
    defer gpa.free(final_path);
    const tmp_path = gpa.print("{s}.tmp", .{final_path}) catch return;
    defer gpa.free(tmp_path);
    {
        var f = std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true }) catch |err| {
            log.warn("cron persist create failed ({s}): {t}", .{ tmp_path, err });
            return;
        };
        defer f.close(io);
        var wbuf: [1024]u8 = undefined;
        var w = f.writer(io, &wbuf);
        w.interface.writeAll(body) catch return;
        w.interface.writeAll("\n") catch return;
        w.interface.flush() catch return;
    }
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io) catch |err| {
        log.warn("cron persist rename failed ({s}): {t}", .{ final_path, err });
    };
}

/// Deletes `<sessions_dir>/<session_id>.crons.json` on session removal.
pub fn deleteSessionCronsFile(gpa: Allocator, io: std.Io, sessions_dir: []const u8, session_id: []const u8) void {
    if (protocol.isPrivateSessionId(session_id)) return;
    const path = gpa.print("{s}/{s}.crons.json", .{ sessions_dir, session_id }) catch return;
    defer gpa.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
        log.debug("cron file delete skipped for {s}: {t}", .{ session_id, err });
    };
}

/// Scans `sessions_dir` for `*.crons.json` files and imports all persisted non-private jobs into `sched`.
pub fn loadAllFromDisk(sched: *scheduler.CronScheduler) void {
    var dir = std.Io.Dir.cwd().openDir(sched.io, sched.sessions_dir, .{ .iterate = true }) catch return;
    defer dir.close(sched.io);
    var it = dir.iterate();
    while (it.next(sched.io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".crons.json")) continue;
        const path = sched.gpa.print("{s}/{s}", .{ sched.sessions_dir, entry.name }) catch continue;
        defer sched.gpa.free(path);
        const raw = std.Io.Dir.cwd().readFileAlloc(sched.io, path, sched.gpa, .limited(2 << 20)) catch continue;
        defer sched.gpa.free(raw);
        importSessionJson(sched, raw) catch |err| {
            log.warn("failed loading cron file {s}: {t}", .{ entry.name, err });
        };
    }
}

fn importSessionJson(sched: *scheduler.CronScheduler, raw: []const u8) !void {
    const parsed = try std.json.parseFromSlice(autonomy.CronListResponse, sched.gpa, raw, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(sched.io).nanoseconds, std.time.ns_per_ms));
    sched.mu.lockUncancelable(sched.io);
    defer sched.mu.unlock(sched.io);
    for (parsed.value.jobs) |v| {
        if (protocol.isPrivateSessionId(v.session_id)) continue;
        if (sched.hasJobLocked(v.session_id, v.id)) continue;
        var job = try cloneViewToJob(sched.gpa, v);
        errdefer job.deinit(sched.gpa);
        if (job.status == .active and job.trigger_kind != .turns and job.next_run_ms <= 0) {
            job.next_run_ms = job.computeNextRunMs(now_ms);
        }
        try sched.jobs.append(sched.gpa, job);
    }
}

fn cloneViewToJob(gpa: Allocator, v: autonomy.CronJobView) Allocator.Error!scheduler.CronJob {
    var hist: std.ArrayList(scheduler.RunRecordOwned) = .empty;
    errdefer {
        for (hist.items) |*h| h.deinit(gpa);
        hist.deinit(gpa);
    }
    for (v.history) |h| {
        if (hist.items.len >= scheduler.max_history_per_job) break;
        const sum_dup = try gpa.dupe(u8, h.summary);
        errdefer gpa.free(sum_dup);
        const err_dup: ?[]u8 = if (h.@"error") |e| try gpa.dupe(u8, e) else null;
        errdefer if (err_dup) |ed| gpa.free(ed);
        try hist.append(gpa, .{
            .iter = h.iter,
            .ts = h.ts,
            .duration_ms = h.duration_ms,
            .ok = h.ok,
            .woke = h.woke,
            .summary = sum_dup,
            .error_msg = err_dup,
        });
    }
    const id_dup = try gpa.dupe(u8, v.id);
    errdefer gpa.free(id_dup);
    const sid_dup = try gpa.dupe(u8, v.session_id);
    errdefer gpa.free(sid_dup);
    const cron_dup = try gpa.dupe(u8, v.cron_expr);
    errdefer gpa.free(cron_dup);
    const code_dup = try gpa.dupe(u8, v.code);
    errdefer gpa.free(code_dup);
    const prompt_dup = try gpa.dupe(u8, v.prompt);
    errdefer gpa.free(prompt_dup);
    const re_dup = if (v.reasoning_effort) |r| try gpa.dupe(u8, r) else null;
    errdefer if (re_dup) |r| gpa.free(r);
    const st_dup = try gpa.dupe(u8, v.state_edn);
    errdefer gpa.free(st_dup);

    return .{
        .id = id_dup,
        .session_id = sid_dup,
        .status = v.status,
        .trigger_kind = v.trigger_kind,
        .every_sec = v.every_sec,
        .in_sec = v.in_sec,
        .cron_str = cron_dup,
        .every_turns = v.every_turns,
        .mode = v.mode,
        .target = v.target,
        .on_busy = v.on_busy,
        .max_iters = v.max_iters,
        .iter = v.iter,
        .consecutive_errors = v.consecutive_errors,
        .next_run_ms = v.next_run_ms,
        .last_run_ms = v.last_run_ms,
        .turns_since_run = v.turns_since_run,
        .code = code_dup,
        .prompt = prompt_dup,
        .reasoning_effort = re_dup,
        .state_edn = st_dup,
        .created_ts = v.created_ts,
        .history = hist,
    };
}
