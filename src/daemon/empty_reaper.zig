//! Automatic cleanup of abandoned empty sessions older than 24 h (`#104`).
//!
//! Deletes any session that:
//! - never had a turn (`next_seq <= 2`, only `.meta` + `.system`),
//! - has no manual title (`title == null`),
//! - has no manual project (`project_source != "manual"`, ignoring mode `default_project`),
//! - is not pinned (`ui_pinned != true`),
//! - has no uploaded picture (neither `<sid>.artifacts` nor `<sid>.media`),
//! - has no scheduled cron job,
//! - has no active turn, open voice WebSocket, or open `/events` stream,
//! - and has been untouched for at least `empty_session_ttl_s` (24 h).
//!
//! Waits while the encrypted vault is locked; runs at daemon start, once every 24 h,
//! and immediately upon vault unlock. Emits `session_deleted` via `deleteSessionInternal`.

const std = @import("std");
const protocol = @import("protocol");
const store = @import("store");
const core = @import("core");
const daemon_mod = @import("root.zig");
const session_routes = @import("session_routes.zig");

const log = std.log.scoped(.daemon);

/// Age threshold (seconds) before an untouched empty session is reaped (24 h, `#104`).
pub const empty_session_ttl_s: i64 = 24 * 3600;

/// Sweeps eligible abandoned empty sessions at `now_unix_sec` (`#104`).
/// Returns `0` without deleting anything when the encrypted vault is locked.
pub fn reapEmptySessionsAt(d: *daemon_mod.Daemon, now_unix_sec: i64) usize {
    if (d.isVaultLocked()) return 0;

    var summaries = d.engine.store.listSessions() catch |err| switch (err) {
        error.VaultLocked => return 0,
        else => {
            log.debug("empty session reap list failed: {t}", .{err});
            return 0;
        },
    };
    defer summaries.deinit();

    var candidates: std.ArrayList([]u8) = .empty;
    defer {
        for (candidates.items) |sid| d.gpa.free(sid);
        candidates.deinit(d.gpa);
    }

    for (summaries.items) |s| {
        if (s.node_count > 2) continue;
        if (s.title != null) continue;
        if (s.pinned) continue;
        const ts = if (s.updated_ts > 0) s.updated_ts else s.created_ts;
        if (now_unix_sec - ts < empty_session_ttl_s) continue;
        const dup = d.gpa.dupe(u8, s.id) catch continue;
        candidates.append(d.gpa, dup) catch {
            d.gpa.free(dup);
            continue;
        };
    }

    var reaped: usize = 0;
    for (candidates.items) |sid| {
        if (!isEligibleForReap(d, sid, now_unix_sec)) continue;
        session_routes.deleteSessionInternal(d, sid) catch |err| {
            log.debug("empty session reap skipped for {s}: {t}", .{ sid, err });
            continue;
        };
        reaped += 1;
    }
    if (reaped > 0) {
        log.info("reaped {d} empty session(s) older than 24h", .{reaped});
    }
    return reaped;
}

/// Full eligibility check for a single candidate `sid` at `now_unix_sec`.
pub fn isEligibleForReap(d: *daemon_mod.Daemon, sid: []const u8, now_unix_sec: i64) bool {
    if (d.isVaultLocked()) return false;
    if (d.isSessionBusy(sid)) return false;
    if (d.voice_hub.hasSession(d.io, sid)) return false;
    if (d.runs.hasSubscribersForSession(sid)) return false;
    if (d.hasSessionEventStream(sid)) return false;
    if (d.engine.crons.hasAnyJob(sid)) return false;
    if (store.artifacts.hasAnyArtifact(&d.engine.store, sid)) return false;
    if (store.media.hasAnyMedia(&d.engine.store, sid)) return false;

    var owned_refs = d.engine.store.loadRefs(sid) catch return false;
    defer owned_refs.deinit();
    const refs = owned_refs.refs;

    if (refs.next_seq > 2) return false;
    if (refs.title != null) return false;
    if (refs.ui_pinned orelse false) return false;
    if (hasManualProject(d, refs)) return false;

    const ts = refs.updated_ts orelse refs.created_ts;
    return now_unix_sec - ts >= empty_session_ttl_s;
}

fn hasManualProject(d: *daemon_mod.Daemon, refs: protocol.SessionRefs) bool {
    const proj = refs.project orelse return false;
    if (refs.project_source) |src| {
        if (std.mem.eql(u8, src, "manual")) return true;
        if (std.mem.eql(u8, src, "mode")) return false;
    }
    // Legacy refs without `project_source`: treat `project` matching the mode's
    // `default_project` as automatic, and any other project as given by hand.
    const mode_id = refs.mode orelse return true;
    var owned_mode = core.modes_mod.getMode(d.gpa, d.io, d.config.global_config_dir, mode_id) catch return true;
    defer owned_mode.deinit();
    const def_proj = owned_mode.mode.default_project orelse return true;
    return !std.mem.eql(u8, proj, def_proj);
}
