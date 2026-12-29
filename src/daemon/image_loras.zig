//! Daemon-owned curated image LoRA choices (`~/.config/tau/image-loras.zon`) and
//! HTTP CRUD routes (`GET /image-loras[?all=1]`, `PUT|DELETE /image-loras/:id`, `#69`).
//!
//! Neutrino owns the facts (`fits`, `trained_on`, `size_mib`, file `triggers`, `strength` range);
//! `tau daemon` owns the user's curation (`offered`, `title`, narrowed `models`, custom `triggers`,
//! default `strength`, `about`, `by_itself`) so `tau-studio`, the TUI, and `tau-imagine` all see
//! the exact same opt-in list with hot reload and zero restart.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const llm = @import("llm");
const daemon_mod = @import("root.zig");
const routes = @import("routes.zig");
const ranges = @import("image_loras_ranges.zig");

const log = std.log.scoped(.routes);
const Allocator = std.mem.Allocator;

const zon_header_comment =
    \\// Managed by tau daemon (`PUT|DELETE /image-loras/:id`).
    \\// Hand edits are supported and reloaded automatically without restarting tau,
    \\// but API writes rewrite this file whole and may discard hand-written comments.
    \\
;

/// Optional denoising steps range required by a LoRA (`min == max` for a fixed value, `#92`).
pub const StepsRange = struct {
    min: u32,
    max: u32,
    usual: ?u32 = null,
};

/// Optional CFG / guidance range required by a LoRA (`min == max` for a fixed value, `#92`).
pub const GuidanceRange = struct {
    min: f32,
    max: f32,
    usual: ?f32 = null,
};

/// One user-curated LoRA entry stored in `~/.config/tau/image-loras.zon` (`#69`, `#92`).
pub const UserLoraEntry = struct {
    id: []const u8,
    offered: bool = false,
    title: ?[]const u8 = null,
    models: ?[]const []const u8 = null,
    triggers: ?[]const []const u8 = null,
    strength: ?f32 = null,
    about: ?[]const u8 = null,
    by_itself: bool = false,
    steps: ?StepsRange = null,
    guidance: ?GuidanceRange = null,
};

const RawStepsRange = struct {
    min: i64 = 0,
    max: i64 = 0,
    usual: ?i64 = null,
};

const RawGuidanceRange = struct {
    min: f64 = 0.0,
    max: f64 = 0.0,
    usual: ?f64 = null,
};

const RawUserLoraEntry = struct {
    id: []const u8,
    offered: bool = false,
    title: ?[]const u8 = null,
    models: ?[]const []const u8 = null,
    triggers: ?[]const []const u8 = null,
    strength: ?f32 = null,
    about: ?[]const u8 = null,
    by_itself: bool = false,
    steps: ?RawStepsRange = null,
    guidance: ?RawGuidanceRange = null,
};

const ImageLorasZonFile = struct {
    loras: []const RawUserLoraEntry = &.{},
};

/// Neutrino-supplied facts for one LoRA file (`GET /v1/images/loras`).
pub const NeutrinoLora = struct {
    id: []const u8,
    title: []const u8,
    fits: []const []const u8 = &.{},
    trained_on: ?[]const u8 = null,
    trained_as: ?[]const u8 = null,
    file: ?[]const u8 = null,
    size_mib: ?u64 = null,
    triggers: []const []const u8 = &.{},
    strength_default: f32 = 1.0,
    strength_min: f32 = 0.0,
    strength_max: f32 = 1.5,
    /// Optional raw JSON object from Neutrino `"suggests"` (`#92`, shown only, never auto-applied).
    suggests_json: ?[]const u8 = null,
};

/// Strength bounds returned on `/image-loras` JSON entries.
pub const StrengthInfo = struct {
    default: f32 = 1.0,
    min: f32 = 0.0,
    max: f32 = 1.5,
};

/// Dispatches `GET /image-loras[?all=1]`, `PUT /image-loras/:id`, and `DELETE /image-loras/:id`.
pub fn dispatch(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    method: std.http.Method,
    path: []const u8,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!bool {
    if (std.mem.eql(u8, path, "/image-loras")) {
        if (method != .GET) {
            try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
            return true;
        }
        try handleList(d, req, query);
        return true;
    }
    if (!std.mem.startsWith(u8, path, "/image-loras/")) return false;

    const raw_id = path["/image-loras/".len..];
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const id = protocol.urlDecode(a, raw_id) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid percent-encoding in LoRA id");
        return true;
    };
    if (!isValidLoraId(id)) {
        try routes.respondError(d.gpa, req, .bad_request, "invalid LoRA id");
        return true;
    }

    if (method == .PUT) {
        try handlePut(d, req, id);
        return true;
    }
    if (method == .DELETE) {
        try handleDelete(d, req, id);
        return true;
    }
    try routes.respondError(d.gpa, req, .method_not_allowed, "method not allowed");
    return true;
}

fn isValidLoraId(id: []const u8) bool {
    if (id.len == 0 or id.len > 512) return false;
    if (std.mem.find(u8, id, "..") != null) return false;
    for (id) |ch| {
        if (ch == 0 or ch == '\r' or ch == '\n') return false;
    }
    return true;
}

fn resolveConfigPath(a: Allocator, d: *const daemon_mod.Daemon) Allocator.Error!?[]u8 {
    const gdir = d.config.global_config_dir orelse return null;
    if (gdir.len == 0) return null;
    return try a.print("{s}/image-loras.zon", .{gdir});
}

fn fetchNeutrinoLoras(a: Allocator, d: *const daemon_mod.Daemon) Allocator.Error![]NeutrinoLora {
    if (d.config.image_loras_json_override) |raw| {
        return parseNeutrinoLoras(a, raw);
    }
    var resp = llm.image_api.proxyGetRaw(d.io, d.config.neutrino_url, a, "/v1/images/loras", 8 << 20) catch |err| {
        log.debug("fetchNeutrinoLoras upstream unavailable: {t}", .{err});
        return &.{};
    };
    defer resp.deinit(a);
    if (resp.status < 200 or resp.status >= 300) return &.{};
    return parseNeutrinoLoras(a, resp.body);
}

/// Parses Neutrino's `GET /v1/images/loras` JSON payload into `NeutrinoLora` facts.
pub fn parseNeutrinoLoras(a: Allocator, raw_json: []const u8) Allocator.Error![]NeutrinoLora {
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw_json, .{}) catch return &.{};
    defer parsed.deinit();
    const items: []const std.json.Value = if (parsed.value == .array)
        parsed.value.array.items
    else if (parsed.value == .object) blk: {
        const lv = parsed.value.object.get("loras") orelse return &.{};
        if (lv != .array) return &.{};
        break :blk lv.array.items;
    } else return &.{};

    var out: std.ArrayList(NeutrinoLora) = .empty;
    errdefer out.deinit(a);
    for (items) |entry| {
        if (entry != .object) continue;
        const o = entry.object;
        const id_s = if (o.get("id")) |v| (if (v == .string) v.string else "") else "";
        if (id_s.len == 0) continue;
        const title_s = if (o.get("title")) |v| (if (v == .string and v.string.len > 0) v.string else id_s) else id_s;
        const trained_on: ?[]const u8 = if (o.get("trained_on")) |v|
            (if (v == .string and v.string.len > 0) try a.dupe(u8, v.string) else null)
        else
            null;
        const trained_as: ?[]const u8 = if (o.get("trained_as")) |v|
            (if (v == .string and v.string.len > 0) try a.dupe(u8, v.string) else null)
        else
            null;
        const file_path: ?[]const u8 = if (o.get("file")) |v|
            (if (v == .string and v.string.len > 0) try a.dupe(u8, v.string) else null)
        else
            null;
        const size_mib: ?u64 = if (o.get("size_mib")) |v| switch (v) {
            .integer => |n| if (n >= 0) @intCast(n) else null,
            else => null,
        } else null;

        var s_def: f32 = 1.0;
        var s_min: f32 = 0.0;
        var s_max: f32 = 1.5;
        if (o.get("strength")) |sv| {
            if (sv == .object) {
                if (sv.object.get("default")) |dv| s_def = jsonFloat(dv, s_def);
                if (sv.object.get("min")) |mv| s_min = jsonFloat(mv, s_min);
                if (sv.object.get("max")) |xv| s_max = jsonFloat(xv, s_max);
            } else {
                s_def = jsonFloat(sv, s_def);
            }
        }
        const fits = if (o.get("models")) |mv|
            (if (mv == .array) try dupJsonStrings(a, mv.array.items) else &.{})
        else
            &.{};
        const triggers = if (o.get("triggers")) |tv|
            (if (tv == .array) try dupJsonStrings(a, tv.array.items) else &.{})
        else
            &.{};
        const suggests_json: ?[]const u8 = if (o.get("suggests")) |sv|
            (if (sv == .object) try std.json.Stringify.valueAlloc(a, sv, .{}) else null)
        else
            null;

        try out.append(a, .{
            .id = try a.dupe(u8, id_s),
            .title = try a.dupe(u8, title_s),
            .fits = fits,
            .trained_on = trained_on,
            .trained_as = trained_as,
            .file = file_path,
            .size_mib = size_mib,
            .triggers = triggers,
            .strength_default = s_def,
            .strength_min = s_min,
            .strength_max = s_max,
            .suggests_json = suggests_json,
        });
    }
    return out.toOwnedSlice(a);
}

fn jsonFloat(v: std.json.Value, fallback: f32) f32 {
    return switch (v) {
        .float => |f| @floatCast(f),
        .integer => |n| @floatFromInt(n),
        else => fallback,
    };
}

fn dupJsonStrings(a: Allocator, items: []const std.json.Value) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    for (items) |it| {
        if (it == .string and it.string.len > 0) {
            try list.append(a, try a.dupe(u8, it.string));
        }
    }
    return list.toOwnedSlice(a);
}

fn loadUserEntries(a: Allocator, io: std.Io, path_opt: ?[]const u8) Allocator.Error![]UserLoraEntry {
    const path = path_opt orelse return &.{};
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("failed reading {s}: {t}", .{ path, err });
            return &.{};
        },
    };
    const z = try a.allocSentinel(u8, bytes.len, 0);
    @memcpy(z, bytes);
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(ImageLorasZonFile, .{
        .gpa = a,
        .arena = a,
        .source = z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| {
        log.warn("invalid ZON in {s}: {t}", .{ path, err });
        return &.{};
    };
    var out = try a.alloc(UserLoraEntry, parsed.loras.len);
    for (parsed.loras, 0..) |raw, idx| {
        var valid_steps: ?StepsRange = null;
        if (raw.steps) |rs| {
            if (rs.min >= 1 and rs.max >= rs.min and rs.max <= 1000 and
                (rs.usual == null or (rs.usual.? >= rs.min and rs.usual.? <= rs.max)))
            {
                valid_steps = .{
                    .min = @intCast(rs.min),
                    .max = @intCast(rs.max),
                    .usual = if (rs.usual) |u| @intCast(u) else null,
                };
            } else {
                log.warn("ignoring invalid steps range for LoRA '{s}' in {s}", .{ raw.id, path });
            }
        }
        var valid_guidance: ?GuidanceRange = null;
        if (raw.guidance) |rg| {
            const ok_bounds = std.math.isFinite(rg.min) and std.math.isFinite(rg.max) and
                rg.min >= 0.0 and rg.max >= rg.min and rg.max <= 100.0;
            const ok_usual = if (rg.usual) |u|
                (std.math.isFinite(u) and u >= rg.min and u <= rg.max)
            else
                true;
            if (ok_bounds and ok_usual) {
                valid_guidance = .{
                    .min = @floatCast(rg.min),
                    .max = @floatCast(rg.max),
                    .usual = if (rg.usual) |u| @floatCast(u) else null,
                };
            } else {
                log.warn("ignoring invalid guidance range for LoRA '{s}' in {s}", .{ raw.id, path });
            }
        }
        out[idx] = .{
            .id = raw.id,
            .offered = raw.offered,
            .title = raw.title,
            .models = raw.models,
            .triggers = raw.triggers,
            .strength = raw.strength,
            .about = raw.about,
            .by_itself = raw.by_itself,
            .steps = valid_steps,
            .guidance = valid_guidance,
        };
    }
    return out;
}

fn saveUserEntriesAtomic(a: Allocator, io: std.Io, gdir: []const u8, path: []const u8, entries: []const UserLoraEntry) (Allocator.Error || error{IoFailed})!void {
    std.Io.Dir.cwd().createDirPath(io, gdir) catch return error.IoFailed;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    try buf.appendSlice(a, zon_header_comment);
    try buf.appendSlice(a, ".{\n    .loras = .{\n");
    for (entries) |e| {
        try buf.appendSlice(a, "        .{\n");
        try buf.appendSlice(a, "            .id = ");
        try protocol.appendJsonString(a, &buf, e.id);
        try buf.appendSlice(a, ",\n");
        try buf.print(a, "            .offered = {},\n", .{e.offered});
        if (e.title) |t| {
            try buf.appendSlice(a, "            .title = ");
            try protocol.appendJsonString(a, &buf, t);
            try buf.appendSlice(a, ",\n");
        }
        if (e.models) |ms| {
            try buf.appendSlice(a, "            .models = .{");
            for (ms, 0..) |m, mi| {
                if (mi > 0) try buf.appendSlice(a, ", ");
                try protocol.appendJsonString(a, &buf, m);
            }
            try buf.appendSlice(a, "},\n");
        }
        if (e.triggers) |ts| {
            try buf.appendSlice(a, "            .triggers = .{");
            for (ts, 0..) |t, ti| {
                if (ti > 0) try buf.appendSlice(a, ", ");
                try protocol.appendJsonString(a, &buf, t);
            }
            try buf.appendSlice(a, "},\n");
        }
        if (e.strength) |st| {
            try buf.print(a, "            .strength = {d:.3},\n", .{st});
        }
        if (e.about) |ab| {
            try buf.appendSlice(a, "            .about = ");
            try protocol.appendJsonString(a, &buf, ab);
            try buf.appendSlice(a, ",\n");
        }
        try buf.print(a, "            .by_itself = {},\n", .{e.by_itself});
        if (e.steps) |sr| {
            try buf.print(a, "            .steps = .{{ .min = {d}, .max = {d}", .{ sr.min, sr.max });
            if (sr.usual) |u| try buf.print(a, ", .usual = {d}", .{u});
            try buf.appendSlice(a, " },\n");
        }
        if (e.guidance) |gr| {
            try buf.print(a, "            .guidance = .{{ .min = {d}, .max = {d}", .{ gr.min, gr.max });
            if (gr.usual) |u| try buf.print(a, ", .usual = {d}", .{u});
            try buf.appendSlice(a, " },\n");
        }
        try buf.appendSlice(a, "        },\n");
    }
    try buf.appendSlice(a, "    },\n}\n");

    const tmp = try a.print("{s}.tmp", .{path});
    const f = std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch return error.IoFailed;
    var wbuf: [4096]u8 = undefined;
    var fw = f.writer(io, &wbuf);
    fw.interface.writeAll(buf.items) catch {
        f.close(io);
        return error.IoFailed;
    };
    fw.interface.flush() catch {
        f.close(io);
        return error.IoFailed;
    };
    f.close(io);
    std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io) catch return error.IoFailed;
    if (comptime builtin.os.tag == .linux) {
        if (path.len < 511) {
            var zbuf: [512]u8 = undefined;
            @memcpy(zbuf[0..path.len], path);
            zbuf[path.len] = 0;
            const zptr: [*:0]const u8 = @ptrCast(zbuf[0..path.len]);
            _ = std.os.linux.chmod(zptr, 0o600);
        }
    }
}

fn findUserEntry(entries: []const UserLoraEntry, id: []const u8) ?UserLoraEntry {
    for (entries) |e| {
        if (std.mem.eql(u8, e.id, id)) return e;
    }
    return null;
}

fn findNeutrinoLora(list: []const NeutrinoLora, id: []const u8) ?NeutrinoLora {
    for (list) |l| {
        if (std.mem.eql(u8, l.id, id)) return l;
    }
    return null;
}

fn isInStrings(list: []const []const u8, needle: []const u8) bool {
    for (list) |s| {
        if (std.mem.eql(u8, s, needle)) return true;
    }
    return false;
}

fn appendMergedLoraJson(
    a: Allocator,
    out: *std.ArrayList(u8),
    nf_opt: ?NeutrinoLora,
    ue_opt: ?UserLoraEntry,
    include_catalogue_fields: bool,
) Allocator.Error!void {
    const id = if (nf_opt) |nf| nf.id else ue_opt.?.id;
    const missing = nf_opt == null;
    const offered = if (ue_opt) |ue| ue.offered else false;
    const by_itself = if (ue_opt) |ue| ue.by_itself else false;
    const title: []const u8 = if (ue_opt) |ue|
        (if (ue.title) |t| (if (t.len > 0) t else (if (nf_opt) |nf| nf.title else id)) else (if (nf_opt) |nf| nf.title else id))
    else
        (if (nf_opt) |nf| nf.title else id);
    const fits: []const []const u8 = if (nf_opt) |nf| nf.fits else &.{};
    const models: []const []const u8 = if (ue_opt) |ue| (ue.models orelse fits) else fits;
    const triggers: []const []const u8 = if (ue_opt) |ue|
        (ue.triggers orelse (if (nf_opt) |nf| nf.triggers else &.{}))
    else
        (if (nf_opt) |nf| nf.triggers else &.{});
    const s_min: f32 = if (nf_opt) |nf| nf.strength_min else 0.0;
    const s_max: f32 = if (nf_opt) |nf| nf.strength_max else 1.5;
    const s_def: f32 = if (ue_opt) |ue|
        (ue.strength orelse (if (nf_opt) |nf| nf.strength_default else 1.0))
    else
        (if (nf_opt) |nf| nf.strength_default else 1.0);
    const about: ?[]const u8 = if (ue_opt) |ue| ue.about else null;

    try out.appendSlice(a, "{\"id\":");
    try protocol.appendJsonString(a, out, id);
    try out.appendSlice(a, ",\"title\":");
    try protocol.appendJsonString(a, out, title);
    try out.appendSlice(a, ",\"models\":[");
    for (models, 0..) |m, i| {
        if (i > 0) try out.append(a, ',');
        try protocol.appendJsonString(a, out, m);
    }
    try out.appendSlice(a, "],\"triggers\":[");
    for (triggers, 0..) |t, i| {
        if (i > 0) try out.append(a, ',');
        try protocol.appendJsonString(a, out, t);
    }
    try out.print(a, "],\"strength\":{{\"default\":{d:.3},\"min\":{d:.3},\"max\":{d:.3}}},\"about\":", .{ s_def, s_min, s_max });
    if (about) |ab| {
        try protocol.appendJsonString(a, out, ab);
    } else {
        try out.appendSlice(a, "null");
    }
    try out.print(a, ",\"by_itself\":{},\"offered\":{},\"missing\":{}", .{ by_itself, offered, missing });
    if (ue_opt) |ue| {
        if (ue.steps) |sr| {
            try out.print(a, ",\"steps\":{{\"min\":{d},\"max\":{d}", .{ sr.min, sr.max });
            if (sr.usual) |u| try out.print(a, ",\"usual\":{d}", .{u});
            try out.append(a, '}');
        }
        if (ue.guidance) |gr| {
            try out.print(a, ",\"guidance\":{{\"min\":{d},\"max\":{d}", .{ gr.min, gr.max });
            if (gr.usual) |u| try out.print(a, ",\"usual\":{d}", .{u});
            try out.append(a, '}');
        }
    }
    if (nf_opt) |nf| {
        if (nf.suggests_json) |sj| {
            try out.appendSlice(a, ",\"suggests\":");
            try out.appendSlice(a, sj);
        }
    }

    if (include_catalogue_fields) {
        try out.appendSlice(a, ",\"fits\":[");
        for (fits, 0..) |m, i| {
            if (i > 0) try out.append(a, ',');
            try protocol.appendJsonString(a, out, m);
        }
        try out.appendSlice(a, "],\"trained_on\":");
        if (nf_opt) |nf| {
            if (nf.trained_on) |tr| {
                try protocol.appendJsonString(a, out, tr);
            } else {
                try out.appendSlice(a, "null");
            }
            try out.appendSlice(a, ",\"size_mib\":");
            if (nf.size_mib) |sm| {
                try out.print(a, "{d}", .{sm});
            } else {
                try out.appendSlice(a, "null");
            }
            // `#75`: Pass on `file` and `trained_as` ONLY in `?all=1` and ONLY when Neutrino sends them.
            if (nf.file) |fp| {
                try out.appendSlice(a, ",\"file\":");
                try protocol.appendJsonString(a, out, fp);
            }
            if (nf.trained_as) |ta| {
                try out.appendSlice(a, ",\"trained_as\":");
                try protocol.appendJsonString(a, out, ta);
            }
        } else {
            try out.appendSlice(a, "null,\"size_mib\":null");
        }
    }
    try out.append(a, '}');
}

fn handleList(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    query: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const want_all = if (routes.queryParam(query, "all")) |av|
        std.mem.eql(u8, av, "1") or std.ascii.eqlIgnoreCase(av, "true")
    else
        false;

    const neutrino_loras = try fetchNeutrinoLoras(a, d);
    d.loras_mu.lockUncancelable(d.io);
    const user_entries = loadUserEntries(a, d.io, try resolveConfigPath(a, d)) catch |err| {
        d.loras_mu.unlock(d.io);
        return err;
    };
    d.loras_mu.unlock(d.io);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, "{\"loras\":[");
    var emitted: usize = 0;

    for (neutrino_loras) |nf| {
        const ue = findUserEntry(user_entries, nf.id);
        const offered = if (ue) |u| u.offered else false;
        if (!want_all and !offered) continue;
        if (emitted > 0) try out.append(a, ',');
        try appendMergedLoraJson(a, &out, nf, ue, want_all);
        emitted += 1;
    }

    // Offered user entries whose file is gone stay in `?all=1` with `missing:true` and leave the offered list (`#69.5`).
    if (want_all) {
        for (user_entries) |ue| {
            if (!ue.offered) continue;
            if (findNeutrinoLora(neutrino_loras, ue.id) != null) continue;
            if (emitted > 0) try out.append(a, ',');
            try appendMergedLoraJson(a, &out, null, ue, true);
            emitted += 1;
        }
    }

    try out.appendSlice(a, "]}");
    try req.respond(out.items, .{ .status = .ok, .extra_headers = &routes.json_headers });
}

fn handlePut(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    id: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError || std.Io.Reader.LimitedAllocError)!void {
    const body = (try routes.readBody(d.gpa, req)) orelse {
        try routes.respondError(d.gpa, req, .payload_too_large, "request body too large");
        return;
    };
    defer d.gpa.free(body);

    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const gdir = d.config.global_config_dir orelse {
        try routes.respondError(d.gpa, req, .internal_server_error, "global config dir not configured");
        return;
    };
    const cfg_path = (try resolveConfigPath(a, d)) orelse {
        try routes.respondError(d.gpa, req, .internal_server_error, "global config dir not configured");
        return;
    };

    var parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch {
        try routes.respondError(d.gpa, req, .bad_request, "invalid JSON payload");
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try routes.respondError(d.gpa, req, .bad_request, "expected JSON object");
        return;
    }
    const obj = parsed.value.object;

    // Reject unknown fields loudly so typos never disappear silently.
    const allowed_keys = [_][]const u8{ "offered", "title", "models", "triggers", "strength", "about", "by_itself", "steps", "guidance" };
    var kit = obj.iterator();
    while (kit.next()) |kv| {
        if (!isInStrings(&allowed_keys, kv.key_ptr.*)) {
            const msg = try a.print("unknown field '{s}' in /image-loras PUT body", .{kv.key_ptr.*});
            try routes.respondError(d.gpa, req, .bad_request, msg);
            return;
        }
    }

    const neutrino_loras = try fetchNeutrinoLoras(a, d);
    const nf_opt = findNeutrinoLora(neutrino_loras, id);

    // Validate `models` strictly against Neutrino `fits` (`#69.4`).
    var req_models: ?[]const []const u8 = null;
    var models_specified = false;
    if (obj.get("models")) |mv| {
        models_specified = true;
        switch (mv) {
            .null => req_models = null,
            .array => |arr| {
                const fits: []const []const u8 = if (nf_opt) |nf| nf.fits else &.{};
                var mlist: std.ArrayList([]const u8) = .empty;
                errdefer mlist.deinit(a);
                for (arr.items) |it| {
                    if (it != .string or it.string.len == 0) {
                        try routes.respondError(d.gpa, req, .bad_request, "models must be an array of non-empty model strings");
                        return;
                    }
                    if (!isInStrings(fits, it.string)) {
                        var msg: std.ArrayList(u8) = .empty;
                        defer msg.deinit(a);
                        try msg.print(a, "model '{s}' does not fit LoRA '{s}' (fits: ", .{ it.string, id });
                        if (fits.len == 0) {
                            try msg.appendSlice(a, "none)");
                        } else {
                            for (fits, 0..) |fm, fi| {
                                if (fi > 0) try msg.appendSlice(a, ", ");
                                try msg.appendSlice(a, fm);
                            }
                            try msg.append(a, ')');
                        }
                        try routes.respondError(d.gpa, req, .bad_request, msg.items);
                        return;
                    }
                    try mlist.append(a, try a.dupe(u8, it.string));
                }
                req_models = try mlist.toOwnedSlice(a);
            },
            else => {
                try routes.respondError(d.gpa, req, .bad_request, "models must be an array of strings or null");
                return;
            },
        }
    }

    d.loras_mu.lockUncancelable(d.io);
    defer d.loras_mu.unlock(d.io);

    const existing = try loadUserEntries(a, d.io, cfg_path);
    var next_entry: UserLoraEntry = findUserEntry(existing, id) orelse .{ .id = id };

    if (obj.get("offered")) |v| {
        if (v != .bool) {
            try routes.respondError(d.gpa, req, .bad_request, "offered must be boolean");
            return;
        }
        next_entry.offered = v.bool;
    }
    if (obj.get("by_itself")) |v| {
        if (v != .bool) {
            try routes.respondError(d.gpa, req, .bad_request, "by_itself must be boolean");
            return;
        }
        next_entry.by_itself = v.bool;
    }
    if (obj.get("title")) |v| switch (v) {
        .null => next_entry.title = null,
        .string => |s| next_entry.title = if (s.len > 0) try a.dupe(u8, s) else null,
        else => {
            try routes.respondError(d.gpa, req, .bad_request, "title must be string or null");
            return;
        },
    };
    if (obj.get("about")) |v| switch (v) {
        .null => next_entry.about = null,
        .string => |s| next_entry.about = if (s.len > 0) try a.dupe(u8, s) else null,
        else => {
            try routes.respondError(d.gpa, req, .bad_request, "about must be string or null");
            return;
        },
    };
    if (models_specified) next_entry.models = req_models;
    if (obj.get("triggers")) |v| switch (v) {
        .null => next_entry.triggers = null,
        .array => |arr| {
            var tlist: std.ArrayList([]const u8) = .empty;
            errdefer tlist.deinit(a);
            for (arr.items) |it| {
                if (it != .string) {
                    try routes.respondError(d.gpa, req, .bad_request, "triggers must be an array of strings");
                    return;
                }
                const tr = std.mem.trim(u8, it.string, " \t\r\n");
                if (tr.len > 0) try tlist.append(a, try a.dupe(u8, tr));
            }
            next_entry.triggers = try tlist.toOwnedSlice(a);
        },
        else => {
            try routes.respondError(d.gpa, req, .bad_request, "triggers must be an array of strings or null");
            return;
        },
    };
    if (obj.get("strength")) |v| switch (v) {
        .null => next_entry.strength = null,
        .float => |f| {
            if (!std.math.isFinite(f) or f < 0.0 or f > 10.0) {
                try routes.respondError(d.gpa, req, .bad_request, "strength must be between 0.0 and 10.0");
                return;
            }
            next_entry.strength = @floatCast(f);
        },
        .integer => |n| {
            if (n < 0 or n > 10) {
                try routes.respondError(d.gpa, req, .bad_request, "strength must be between 0.0 and 10.0");
                return;
            }
            next_entry.strength = @floatFromInt(n);
        },
        else => {
            try routes.respondError(d.gpa, req, .bad_request, "strength must be a number or null");
            return;
        },
    };
    if (obj.get("steps")) |v| {
        const parsed_steps = ranges.parseStepsJson(v) catch |err| {
            const msg = switch (err) {
                error.BadType => "steps must be an object {min, max, usual?} or null",
                error.UnknownKey => "unknown field in steps object (expected min, max, usual)",
                error.OutOfRange => "steps must have 1 <= min <= max and usual within [min, max]",
            };
            try routes.respondError(d.gpa, req, .bad_request, msg);
            return;
        };
        next_entry.steps = parsed_steps;
    }
    if (obj.get("guidance")) |v| {
        const parsed_guidance = ranges.parseGuidanceJson(v) catch |err| {
            const msg = switch (err) {
                error.BadType => "guidance must be an object {min, max, usual?} or null",
                error.UnknownKey => "unknown field in guidance object (expected min, max, usual)",
                error.OutOfRange => "guidance must have finite 0 <= min <= max and usual within [min, max]",
            };
            try routes.respondError(d.gpa, req, .bad_request, msg);
            return;
        };
        next_entry.guidance = parsed_guidance;
    }

    // Validate `steps` / `guidance` against the target model limits from Neutrino capabilities (`#92`).
    if (next_entry.steps != null or next_entry.guidance != null) {
        const eff_models: []const []const u8 = next_entry.models orelse (if (nf_opt) |nf| nf.fits else &.{});
        if (eff_models.len > 0) {
            const mlimits = try ranges.fetchModelParamLimits(a, d);
            if (try ranges.validateRangesAgainstModels(a, next_entry.steps, next_entry.guidance, eff_models, mlimits)) |err_msg| {
                try routes.respondError(d.gpa, req, .bad_request, err_msg);
                return;
            }
        }
    }

    var updated: std.ArrayList(UserLoraEntry) = .empty;
    defer updated.deinit(a);
    var replaced = false;
    for (existing) |e| {
        if (std.mem.eql(u8, e.id, id)) {
            try updated.append(a, next_entry);
            replaced = true;
        } else {
            try updated.append(a, e);
        }
    }
    if (!replaced) try updated.append(a, next_entry);

    saveUserEntriesAtomic(a, d.io, gdir, cfg_path, updated.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IoFailed => {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed to write image-loras.zon");
            return;
        },
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendMergedLoraJson(a, &out, nf_opt, next_entry, true);
    try req.respond(out.items, .{ .status = .ok, .extra_headers = &routes.json_headers });
}

fn handleDelete(
    d: *daemon_mod.Daemon,
    req: *std.http.Server.Request,
    id: []const u8,
) (Allocator.Error || std.http.Server.Request.ExpectContinueError)!void {
    var arena = std.heap.ArenaAllocator.init(d.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const gdir = d.config.global_config_dir orelse {
        try routes.respondError(d.gpa, req, .not_found, "LoRA choice not found");
        return;
    };
    const cfg_path = (try resolveConfigPath(a, d)) orelse {
        try routes.respondError(d.gpa, req, .not_found, "LoRA choice not found");
        return;
    };

    d.loras_mu.lockUncancelable(d.io);
    defer d.loras_mu.unlock(d.io);

    const existing = try loadUserEntries(a, d.io, cfg_path);
    var updated: std.ArrayList(UserLoraEntry) = .empty;
    defer updated.deinit(a);
    var found = false;
    for (existing) |e| {
        if (std.mem.eql(u8, e.id, id)) {
            found = true;
        } else {
            try updated.append(a, e);
        }
    }
    if (!found) {
        try routes.respondError(d.gpa, req, .not_found, "LoRA choice not found");
        return;
    }

    saveUserEntriesAtomic(a, d.io, gdir, cfg_path, updated.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IoFailed => {
            try routes.respondError(d.gpa, req, .internal_server_error, "failed to write image-loras.zon");
            return;
        },
    };
    try routes.respondJson(d.gpa, req, .ok, protocol.OkResponse{});
}

test {
    _ = @import("image_loras_test.zig");
}
