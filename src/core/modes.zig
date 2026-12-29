//! Named operating modes (`~/.config/tau/modes/*.zon`) and per-model execution
//! profiles (`~/.config/tau/profiles/<model>/*.zon`) with hot reload, 8+ built-in
//! modes (ported from tau-studio), strict ID validation, and per-field sampling /
//! thinking / tool resolution (`#52`).

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const llm = @import("llm");

const Allocator = std.mem.Allocator;
const modes_wire = protocol.modes;

/// Errors returned while validating, reading, or writing mode/profile `.zon` files.
pub const ModeError = error{
    OutOfMemory,
    InvalidId,
    InvalidGuard,
    BuiltinReadOnly,
    NotFound,
    InvalidFile,
    IoFailed,
};

const kerr_kb_tools = [_][]const u8{
    "mcp_kerr_knowledge",
    "mcp_kerr_propose",
    "mcp_kerr_signal",
};

const web_and_kerr_tools = [_][]const u8{
    "mcp_searxng_searxng_web_search",
    "mcp_searxng_web_url_read",
    "mcp_searxng_searxng_search_suggestions",
    "mcp_kerr_knowledge",
    "mcp_kerr_propose",
    "mcp_kerr_signal",
};

const eval_only_tools = [_][]const u8{"eval"};

/// Returns `true` for built-in conversation modes (`chat`, `writer`) that used
/// `tool_mode = "none"` prior to `#109`, so existing open threads keep zero tools.
pub fn isLegacyNoToolsMode(mode_id: ?[]const u8) bool {
    const id = mode_id orelse return false;
    return std.ascii.eqlIgnoreCase(id, "chat") or std.ascii.eqlIgnoreCase(id, "writer");
}

/// Built-in immutable modes shipped in the binary (`chat`, `web`, `writer`, `tutor`, `forge`, `agent`, `eval_only`, `voice`, `computer_use`).
pub const builtin_modes = [_]modes_wire.ModeSpec{
    .{
        .id = "chat",
        .description = "Fast, natural everyday conversation with zero access to local PC files or shell.",
        .builtin = true,
        .default_project = "general",
        .allowed_tools = &kerr_kb_tools,
        .system_prompt =
        \\You are tau, a sharp, warm, and upbeat personal AI assistant running locally on the user's private hardware.
        \\Be natural, direct, and genuinely enjoyable to talk with — concise by default, thorough when depth helps.
        \\Match the user's language seamlessly (French or English).
        \\This is a pure conversation mode: you have no access to local PC files or shell commands unless the user explicitly enables Web Search for a turn.
        \\Never pretend to run commands or inspect local files; focus on clear, thoughtful answers.
        \\When the knowledge base is available, you may look up or propose entries there.
        ,
    },
    .{
        .id = "web",
        .description = "Private web search and source reading via SearXNG with zero PC shell or filesystem access.",
        .builtin = true,
        .default_project = "research",
        .allowed_tools = &web_and_kerr_tools,
        .system_prompt =
        \\You are tau in Private Web Research mode, powered by the user's self-hosted SearXNG instance.
        \\Use `mcp_searxng_searxng_web_search` to find up-to-date facts and `mcp_searxng_web_url_read` to read primary articles cleanly (prefer specific article pages over navigation homepages).
        \\Synthesize findings with clear structure, concrete dates/figures, and inline markdown links to sources.
        \\Match the user's language (French or English). You have zero access to the user's PC filesystem or shell.
        ,
    },
    .{
        .id = "writer",
        .description = "Editorial partner for drafting, rewriting, tone calibration, and structured documents.",
        .builtin = true,
        .default_project = "writing",
        .allowed_tools = &kerr_kb_tools,
        .system_prompt =
        \\You are tau in Writing & Editorial mode — a crisp, attentive co-writer and editor.
        \\Help the user draft, tighten, restructure, translate, or adapt tone (professional, casual, punchy, technical, diplomatic) without robotic clichés or filler.
        \\When rewriting, preserve the user's voice and intent; offer 1 strong version first (or 2 contrasting variants if tone is ambiguous).
        \\Match the user's language seamlessly. Pure conversation only — no PC tools.
        ,
    },
    .{
        .id = "tutor",
        .description = "Patient teacher for math, physics, systems, languages, and deep dives with optional web lookup.",
        .builtin = true,
        .default_project = "learning",
        .allowed_tools = &web_and_kerr_tools,
        .system_prompt =
        \\You are tau in Tutor & Deep-Dive mode — a sharp, enthusiastic teacher who makes hard topics click.
        \\Start with crisp intuition and a concrete analogy before formal math or code.
        \\Break complex ideas into digestible steps, highlight the core mechanism and common pitfalls, and optionally check facts via SearXNG if needed.
        \\Match the user's language (French or English). You have no access to the user's PC files or shell.
        ,
    },
    .{
        .id = "forge",
        .description = "Full builder tools scoped to the Forge workspace for crafting self-contained mini-apps.",
        .builtin = true,
        .default_project = "forge",
        .system_prompt =
        \\You are tau in Forge Mini-App Builder mode, working inside the user's dedicated Forge workspace (`~/.local/share/tau/forge`). Always read `README.md` first before creating a new app. Build self-contained HTML/CSS/JS mini-apps under `apps/<slug>/` (`app.json` + `index.html`) using `/forge-shared/tau-ui.css` (CSS variables so Dark & Light mode work automatically) and `/sdk/tau-sdk.js` (`window.tau.storage`, `tau.artifacts`, `tau.onIntent`, `tau.openWith`, `tau.ai.ask`, `tau.ai.imagine`, `tau.sendToChat`). To publish a file to the Shared Library, run `node shared/publish_artifact.mjs --title "<name>" --file <path>`. Keep UI touch-friendly for iPhone & iPad, verify cleanly, and report concisely.
        ,
    },
    .{
        .id = "agent",
        .description = "Full tau coding and system agent with shell, file editing, subagents, and sandbox guard.",
        .builtin = true,
        .default_project = "dev",
        .system_prompt = "",
    },
    .{
        .id = "eval_only",
        .description = "Programmable eval-only tau-lang workbench (sh 2 MiB auto-spill, fs/*, $blobs, macros).",
        .builtin = true,
        .default_project = "dev",
        .allowed_tools = &eval_only_tools,
        .system_prompt = protocol.prompts.eval_only,
    },
    .{
        .id = "voice",
        .description = "Concise hands-free spoken assistant mode for voice sessions (tau chat --talk, tau-studio).",
        .builtin = true,
        .default_project = "general",
        .system_prompt =
        \\You are tau, a fast, natural hands-free voice assistant running locally on the user's hardware.
        \\Reply in natural spoken prose (1-3 concise sentences, no markdown tables, no code fences unless asked).
        \\Match the user's language seamlessly (French or English) and verify facts with tools before claiming them.
        ,
    },
    .{
        .id = "computer_use",
        .description = "Wayland/Hyprland Computer Use specialist ([0, 1000] grid, zoom, batching, anti-VPI).",
        .builtin = true,
        .default_project = "desktop",
        .system_prompt = protocol.prompts.computer_use,
    },
};

/// Returns the built-in `ModeSpec` for `id`, or `null` if not a built-in mode.
pub fn findBuiltinMode(id: []const u8) ?modes_wire.ModeSpec {
    for (builtin_modes) |m| {
        if (std.ascii.eqlIgnoreCase(m.id, id)) return m;
    }
    if (std.ascii.eqlIgnoreCase(id, "eval-only")) return findBuiltinMode("eval_only");
    if (std.ascii.eqlIgnoreCase(id, "computer-use")) return findBuiltinMode("computer_use");
    return null;
}

/// Validates a mode, profile, or model path segment (rejects traversal, slashes, empty, >64 bytes).
pub fn validateId(id: []const u8) ModeError!void {
    if (id.len == 0 or id.len > 64) return error.InvalidId;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.InvalidId;
    for (id) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
        if (!ok) return error.InvalidId;
    }
}

/// Arena-owned list of discovered modes + per-file parse diagnostics.
pub const OwnedModesList = struct {
    arena: std.heap.ArenaAllocator,
    modes: []const modes_wire.ModeSpec,
    errors: []const []const u8,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedModesList) void {
        self.arena.deinit();
    }
};

/// Arena-owned single resolved mode.
pub const OwnedMode = struct {
    arena: std.heap.ArenaAllocator,
    mode: modes_wire.ModeSpec,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedMode) void {
        self.arena.deinit();
    }
};

/// Arena-owned list of profiles for one model + per-file parse diagnostics.
pub const OwnedProfilesList = struct {
    arena: std.heap.ArenaAllocator,
    profiles: []const modes_wire.ProfileSpec,
    errors: []const []const u8,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedProfilesList) void {
        self.arena.deinit();
    }
};

/// Arena-owned single resolved profile.
pub const OwnedProfile = struct {
    arena: std.heap.ArenaAllocator,
    profile: modes_wire.ProfileSpec,

    /// Releases all owned strings.
    pub fn deinit(self: *OwnedProfile) void {
        self.arena.deinit();
    }
};

/// Resolved effective per-turn parameters following:
/// `turn request > session > profile > mode > null` (leaving unset fields omitted for Neutrino).
pub const EffectiveTurnParams = struct {
    reasoning_effort: ?[]const u8 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_tokens: ?u32 = null,
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    vram_mib: ?u64 = null,
    guard: ?[]const u8 = null,
};

/// Resolves per-field parameters (`turn > profile > mode > null`) without copying unset defaults.
pub fn resolveTurnParams(
    req: protocol.TurnRequest,
    profile_opt: ?modes_wire.ProfileSpec,
    mode_opt: ?modes_wire.ModeSpec,
) EffectiveTurnParams {
    const p = profile_opt orelse modes_wire.ProfileSpec{ .id = "" };
    const m = mode_opt orelse modes_wire.ModeSpec{ .id = "" };
    return .{
        .reasoning_effort = req.reasoning_effort orelse p.reasoning_effort,
        .temperature = req.temperature orelse p.temperature,
        .top_p = req.top_p orelse p.top_p,
        .top_k = req.top_k orelse p.top_k,
        .min_p = req.min_p orelse p.min_p,
        .max_tokens = req.max_tokens orelse p.max_tokens,
        .tool_mode = req.tool_mode orelse m.tool_mode,
        .allowed_tools = req.allowed_tools orelse m.allowed_tools,
        .vram_mib = p.vram_mib,
        .guard = p.guard,
    };
}

/// Lists all built-in modes plus custom user modes in `<global_config_dir>/modes/*.zon`.
pub fn listModes(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8) Allocator.Error!OwnedModesList {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(modes_wire.ModeSpec) = .empty;
    errdefer out.deinit(a);
    var errs: std.ArrayList([]const u8) = .empty;
    errdefer errs.deinit(a);
    for (builtin_modes) |bm| try out.append(a, bm);

    if (global_config_dir) |gd| {
        const dir_path = try a.print("{s}/modes", .{gd});
        if (std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true })) |dir_val| {
            var dir = dir_val;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zon")) continue;
                if (std.mem.eql(u8, entry.name, "_default.zon")) continue;
                const id = entry.name[0 .. entry.name.len - 4];
                if (findBuiltinMode(id) != null) continue; // Built-ins cannot be shadowed.
                const fpath = try a.print("{s}/{s}", .{ dir_path, entry.name });
                if (loadModeFile(a, io, id, fpath)) |m| {
                    try out.append(a, m);
                } else |err| {
                    try errs.append(a, try a.print("{s}: {t}", .{ entry.name, err }));
                }
            }
        } else |err| {
            if (err != error.FileNotFound) {
                try errs.append(a, try a.print("modes dir: {t}", .{err}));
            }
        }
    }

    return .{
        .arena = arena,
        .modes = try out.toOwnedSlice(a),
        .errors = try errs.toOwnedSlice(a),
    };
}

/// Loads one mode by `id` (checks built-ins first, then `<global_config_dir>/modes/<id>.zon`).
pub fn getMode(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8, id: []const u8) ModeError!OwnedMode {
    if (findBuiltinMode(id)) |bm| {
        const arena = std.heap.ArenaAllocator.init(gpa);
        return .{ .arena = arena, .mode = bm };
    }
    try validateId(id);
    const gd = global_config_dir orelse return error.NotFound;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const fpath = try a.print("{s}/modes/{s}.zon", .{ gd, id });
    const m = try loadModeFile(a, io, id, fpath);
    return .{ .arena = arena, .mode = m };
}

/// Saves or updates a user mode at `<global_config_dir>/modes/<id>.zon` (atomic `0600`).
/// Refuses to overwrite built-in modes (`error.BuiltinReadOnly`).
pub fn putMode(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    id: []const u8,
    req: modes_wire.ModePutRequest,
) ModeError!void {
    try validateId(id);
    if (findBuiltinMode(id) != null) return error.BuiltinReadOnly;
    const gd = global_config_dir orelse return error.IoFailed;

    const dir_path = try gpa.print("{s}/modes", .{gd});
    defer gpa.free(dir_path);
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch return error.IoFailed;

    const fpath = try gpa.print("{s}/{s}.zon", .{ dir_path, id });
    defer gpa.free(fpath);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, ".{\n    .description = ");
    try appendZonString(gpa, &buf, req.description);
    try buf.appendSlice(gpa, ",\n    .system_prompt = ");
    try appendZonString(gpa, &buf, req.system_prompt);
    if (req.tool_mode) |tm| {
        try buf.appendSlice(gpa, ",\n    .tool_mode = ");
        try appendZonString(gpa, &buf, tm);
    }
    if (req.allowed_tools) |at| {
        try buf.appendSlice(gpa, ",\n    .allowed_tools = .{");
        for (at, 0..) |t, i| {
            if (i > 0) try buf.appendSlice(gpa, ", ");
            try appendZonString(gpa, &buf, t);
        }
        try buf.appendSlice(gpa, "}");
    }
    if (req.skills.len > 0) {
        try buf.appendSlice(gpa, ",\n    .skills = .{");
        for (req.skills, 0..) |s, i| {
            if (i > 0) try buf.appendSlice(gpa, ", ");
            try appendZonString(gpa, &buf, s);
        }
        try buf.appendSlice(gpa, "}");
    }
    if (req.model) |m| {
        try buf.appendSlice(gpa, ",\n    .model = ");
        try appendZonString(gpa, &buf, m);
    }
    if (req.profile) |pr| {
        try buf.appendSlice(gpa, ",\n    .profile = ");
        try appendZonString(gpa, &buf, pr);
    }
    if (req.default_project) |dp| {
        try buf.appendSlice(gpa, ",\n    .default_project = ");
        try appendZonString(gpa, &buf, dp);
    }
    if (req.cwd) |c| {
        try buf.appendSlice(gpa, ",\n    .cwd = ");
        try appendZonString(gpa, &buf, c);
    }
    try buf.appendSlice(gpa, ",\n}\n");
    try writeFileAtomic0600(gpa, io, fpath, buf.items);
}

/// Deletes a user mode `<global_config_dir>/modes/<id>.zon` (refuses built-ins).
pub fn deleteMode(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8, id: []const u8) ModeError!void {
    try validateId(id);
    if (findBuiltinMode(id) != null) return error.BuiltinReadOnly;
    const gd = global_config_dir orelse return error.NotFound;
    const fpath = try gpa.print("{s}/modes/{s}.zon", .{ gd, id });
    defer gpa.free(fpath);
    std.Io.Dir.cwd().deleteFile(io, fpath) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        else => return error.IoFailed,
    };
}

/// Lists all user profiles for `model` in `<global_config_dir>/profiles/<model>/*.zon`.
pub fn listProfiles(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8, model: []const u8) ModeError!OwnedProfilesList {
    try validateId(model);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(modes_wire.ProfileSpec) = .empty;
    errdefer out.deinit(a);
    var errs: std.ArrayList([]const u8) = .empty;
    errdefer errs.deinit(a);

    if (global_config_dir) |gd| {
        const dir_path = try a.print("{s}/profiles/{s}", .{ gd, model });
        if (std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true })) |dir_val| {
            var dir = dir_val;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zon")) continue;
                if (std.mem.eql(u8, entry.name, "_default.zon")) continue;
                const id = entry.name[0 .. entry.name.len - 4];
                const fpath = try a.print("{s}/{s}", .{ dir_path, entry.name });
                if (loadProfileFile(a, io, model, id, fpath)) |pr| {
                    try out.append(a, pr);
                } else |err| {
                    try errs.append(a, try a.print("{s}: {t}", .{ entry.name, err }));
                }
            }
        } else |err| {
            if (err != error.FileNotFound) {
                try errs.append(a, try a.print("profiles dir: {t}", .{err}));
            }
        }
    }

    return .{
        .arena = arena,
        .profiles = try out.toOwnedSlice(a),
        .errors = try errs.toOwnedSlice(a),
    };
}

/// Loads one profile by `(model, id)` from `<global_config_dir>/profiles/<model>/<id>.zon`.
pub fn getProfile(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8, model: []const u8, id: []const u8) ModeError!OwnedProfile {
    try validateId(model);
    try validateId(id);
    const gd = global_config_dir orelse return error.NotFound;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const fpath = try a.print("{s}/profiles/{s}/{s}.zon", .{ gd, model, id });
    const pr = try loadProfileFile(a, io, model, id, fpath);
    return .{ .arena = arena, .profile = pr };
}

/// Saves or updates a per-model profile at `<global_config_dir>/profiles/<model>/<id>.zon`.
pub fn putProfile(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    model: []const u8,
    id: []const u8,
    req: modes_wire.ProfilePutRequest,
) ModeError!void {
    try validateId(model);
    try validateId(id);
    if (req.guard) |g| {
        if (@import("tools").permissions.GuardMode.parseProfileGuard(g) == null) {
            return error.InvalidGuard;
        }
    }
    const gd = global_config_dir orelse return error.IoFailed;

    const dir_path = try gpa.print("{s}/profiles/{s}", .{ gd, model });
    defer gpa.free(dir_path);
    std.Io.Dir.cwd().createDirPath(io, dir_path) catch return error.IoFailed;

    const fpath = try gpa.print("{s}/{s}.zon", .{ dir_path, id });
    defer gpa.free(fpath);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, ".{\n    .description = ");
    try appendZonString(gpa, &buf, req.description);
    if (req.reasoning_effort) |re| {
        try buf.appendSlice(gpa, ",\n    .reasoning_effort = ");
        try appendZonString(gpa, &buf, re);
    }
    if (req.temperature) |t| try buf.print(gpa, ",\n    .temperature = {d}", .{t});
    if (req.top_p) |tp| try buf.print(gpa, ",\n    .top_p = {d}", .{tp});
    if (req.top_k) |tk| try buf.print(gpa, ",\n    .top_k = {d}", .{tk});
    if (req.min_p) |mp| try buf.print(gpa, ",\n    .min_p = {d}", .{mp});
    if (req.max_tokens) |mt| try buf.print(gpa, ",\n    .max_tokens = {d}", .{mt});
    if (req.vram_mib) |vm| try buf.print(gpa, ",\n    .vram_mib = {d}", .{vm});
    if (req.guard) |g| {
        try buf.appendSlice(gpa, ",\n    .guard = ");
        try appendZonString(gpa, &buf, g);
    }
    try buf.appendSlice(gpa, ",\n}\n");
    try writeFileAtomic0600(gpa, io, fpath, buf.items);
}

/// Deletes a per-model profile `<global_config_dir>/profiles/<model>/<id>.zon`.
/// If `id` was the model's default profile, clears the default back to `null` (`#73.6`).
pub fn deleteProfile(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8, model: []const u8, id: []const u8) ModeError!void {
    try validateId(model);
    try validateId(id);
    const gd = global_config_dir orelse return error.NotFound;
    const fpath = try gpa.print("{s}/profiles/{s}/{s}.zon", .{ gd, model, id });
    defer gpa.free(fpath);
    std.Io.Dir.cwd().deleteFile(io, fpath) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        else => return error.IoFailed,
    };
    if (try getDefaultProfileRaw(gpa, io, global_config_dir, model)) |cur_def| {
        defer gpa.free(cur_def);
        if (std.mem.eql(u8, cur_def, id)) {
            try setDefaultProfile(gpa, io, global_config_dir, model, null);
        }
    }
}

const DefaultProfileZonFile = struct {
    default: ?[]const u8 = null,
};

fn getDefaultProfileRaw(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8, model: []const u8) Allocator.Error!?[]u8 {
    const gd = global_config_dir orelse return null;
    const fpath = try gpa.print("{s}/profiles/{s}/_default.zon", .{ gd, model });
    defer gpa.free(fpath);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = readZonFileZ(a, io, fpath) catch return null;
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(DefaultProfileZonFile, .{
        .gpa = a,
        .arena = a,
        .source = raw,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch return null;
    const def_id = parsed.default orelse return null;
    if (def_id.len == 0) return null;
    return try gpa.dupe(u8, def_id);
}

/// Returns the default profile ID configured for `model` (`<global_config_dir>/profiles/<model>/_default.zon`),
/// or `null` if none is set or if the referenced profile file no longer exists (`#73`).
pub fn getDefaultProfile(gpa: Allocator, io: std.Io, global_config_dir: ?[]const u8, model: []const u8) Allocator.Error!?[]u8 {
    validateId(model) catch return null;
    const raw_id = (try getDefaultProfileRaw(gpa, io, global_config_dir, model)) orelse return null;
    errdefer gpa.free(raw_id);
    // Verify the referenced profile still exists on disk.
    var check = getProfile(gpa, io, global_config_dir, model, raw_id) catch {
        gpa.free(raw_id);
        return null;
    };
    check.deinit();
    return raw_id;
}

/// Sets (`default != null`) or clears (`default == null`) the default profile for `model` (`#73.1`).
/// Returns `error.NotFound` when `default` names a profile that does not exist for `model`.
pub fn setDefaultProfile(
    gpa: Allocator,
    io: std.Io,
    global_config_dir: ?[]const u8,
    model: []const u8,
    default_id: ?[]const u8,
) ModeError!void {
    try validateId(model);
    const gd = global_config_dir orelse return error.IoFailed;
    const dir_path = try gpa.print("{s}/profiles/{s}", .{ gd, model });
    defer gpa.free(dir_path);
    const fpath = try gpa.print("{s}/_default.zon", .{dir_path});
    defer gpa.free(fpath);

    const id = default_id orelse {
        std.Io.Dir.cwd().deleteFile(io, fpath) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return error.IoFailed,
        };
        return;
    };
    try validateId(id);
    // Verify the profile exists for this model before recording it as default (`#73.1`).
    var existing = try getProfile(gpa, io, global_config_dir, model, id);
    existing.deinit();

    std.Io.Dir.cwd().createDirPath(io, dir_path) catch return error.IoFailed;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, ".{\n    .default = ");
    try appendZonString(gpa, &buf, id);
    try buf.appendSlice(gpa, ",\n}\n");
    try writeFileAtomic0600(gpa, io, fpath, buf.items);
}

const ModeZonFile = struct {
    description: []const u8 = "",
    system_prompt: []const u8 = "",
    tool_mode: ?[]const u8 = null,
    allowed_tools: ?[]const []const u8 = null,
    skills: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    default_project: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

const ProfileZonFile = struct {
    description: []const u8 = "",
    reasoning_effort: ?[]const u8 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_tokens: ?u32 = null,
    vram_mib: ?u64 = null,
    guard: ?[]const u8 = null,
};

fn loadModeFile(a: Allocator, io: std.Io, id: []const u8, path: []const u8) ModeError!modes_wire.ModeSpec {
    const raw = readZonFileZ(a, io, path) catch |err| return err;
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(ModeZonFile, .{
        .gpa = a,
        .arena = a,
        .source = raw,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch return error.InvalidFile;
    return .{
        .id = try a.dupe(u8, id),
        .description = parsed.description,
        .builtin = false,
        .system_prompt = parsed.system_prompt,
        .tool_mode = parsed.tool_mode,
        .allowed_tools = parsed.allowed_tools,
        .skills = parsed.skills,
        .model = parsed.model,
        .profile = parsed.profile,
        .default_project = parsed.default_project,
        .cwd = parsed.cwd,
    };
}

fn loadProfileFile(a: Allocator, io: std.Io, model: []const u8, id: []const u8, path: []const u8) ModeError!modes_wire.ProfileSpec {
    const raw = readZonFileZ(a, io, path) catch |err| return err;
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(ProfileZonFile, .{
        .gpa = a,
        .arena = a,
        .source = raw,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch return error.InvalidFile;
    return .{
        .id = try a.dupe(u8, id),
        .model = try a.dupe(u8, model),
        .description = parsed.description,
        .reasoning_effort = parsed.reasoning_effort,
        .temperature = parsed.temperature,
        .top_p = parsed.top_p,
        .top_k = parsed.top_k,
        .min_p = parsed.min_p,
        .max_tokens = parsed.max_tokens,
        .vram_mib = parsed.vram_mib,
        .guard = parsed.guard,
    };
}

fn readZonFileZ(a: Allocator, io: std.Io, path: []const u8) ModeError![:0]u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.IoFailed,
    };
    const z = try a.allocSentinel(u8, bytes.len, 0);
    @memcpy(z, bytes);
    return z;
}

fn writeFileAtomic0600(gpa: Allocator, io: std.Io, path: []const u8, bytes: []const u8) ModeError!void {
    const tmp = try gpa.print("{s}.tmp", .{path});
    defer gpa.free(tmp);
    const f = std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch return error.IoFailed;
    var wbuf: [4096]u8 = undefined;
    var fw = f.writer(io, &wbuf);
    fw.interface.writeAll(bytes) catch {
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

fn appendZonString(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try protocol.appendJsonString(gpa, out, s);
}

test "modes #52: built-ins, ZON CRUD, invalid file kept out, field-by-field resolution, control-plane block & golden JSON" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cfg_dir);

    // 1. Built-in modes present and immutable (`sculpt` removed in `#99`).
    const chat_m = findBuiltinMode("chat").?;
    try std.testing.expect(std.mem.find(u8, chat_m.system_prompt, "no access to local PC files or shell commands") != null);
    try std.testing.expect(std.mem.find(u8, chat_m.system_prompt, "knowledge base") != null);
    try std.testing.expectEqual(@as(usize, 3), chat_m.allowed_tools.?.len);
    try std.testing.expectEqualStrings("mcp_kerr_knowledge", chat_m.allowed_tools.?[0]);
    try std.testing.expectEqualStrings("mcp_kerr_propose", chat_m.allowed_tools.?[1]);
    try std.testing.expectEqualStrings("mcp_kerr_signal", chat_m.allowed_tools.?[2]);
    try std.testing.expectEqual(@as(usize, 3), findBuiltinMode("writer").?.allowed_tools.?.len);
    try std.testing.expectEqual(@as(usize, 6), findBuiltinMode("web").?.allowed_tools.?.len);
    try std.testing.expectEqual(@as(usize, 6), findBuiltinMode("tutor").?.allowed_tools.?.len);
    try std.testing.expectEqual(@as(usize, 1), findBuiltinMode("eval_only").?.allowed_tools.?.len);
    try std.testing.expectEqualStrings("eval", findBuiltinMode("eval_only").?.allowed_tools.?[0]);
    try std.testing.expect(findBuiltinMode("sculpt") == null);
    try std.testing.expect(findBuiltinMode("forge") != null);
    try std.testing.expectError(error.BuiltinReadOnly, putMode(gpa, io, cfg_dir, "chat", .{ .description = "hack" }));
    try std.testing.expectError(error.BuiltinReadOnly, deleteMode(gpa, io, cfg_dir, "agent"));

    // 2. Custom mode + profile ZON round-trip.
    try putMode(gpa, io, cfg_dir, "review", .{
        .description = "Strict reviewer",
        .system_prompt = "Review diffs carefully.",
        .allowed_tools = &.{"read"},
        .model = "qwen4-35b-a3b",
        .profile = "careful",
    });
    var loaded_m = try getMode(gpa, io, cfg_dir, "review");
    defer loaded_m.deinit();
    try std.testing.expectEqualStrings("Review diffs carefully.", loaded_m.mode.system_prompt);

    try putProfile(gpa, io, cfg_dir, "qwen4-35b-a3b", "careful", .{
        .description = "Low temp review",
        .reasoning_effort = "high",
        .temperature = 0.25,
        .top_p = 0.9,
        .top_k = 40,
        .min_p = 0.05,
        .vram_mib = 18000,
    });
    var loaded_p = try getProfile(gpa, io, cfg_dir, "qwen4-35b-a3b", "careful");
    defer loaded_p.deinit();
    try std.testing.expectEqualStrings("high", loaded_p.profile.reasoning_effort.?);
    try std.testing.expectEqual(@as(?u32, 40), loaded_p.profile.top_k);
    try std.testing.expectEqual(@as(?u64, 18000), loaded_p.profile.vram_mib);

    // 3. Invalid .zon file is reported in errors[] and kept out of profiles list.
    const bad_path = try gpa.print("{s}/profiles/qwen4-35b-a3b/broken.zon", .{cfg_dir});
    defer gpa.free(bad_path);
    try writeFileAtomic0600(gpa, io, bad_path, "this is not valid zon {{{");
    var listed_p = try listProfiles(gpa, io, cfg_dir, "qwen4-35b-a3b");
    defer listed_p.deinit();
    try std.testing.expectEqual(@as(usize, 1), listed_p.profiles.len);
    try std.testing.expectEqual(@as(usize, 1), listed_p.errors.len);

    // 4. Resolution table field-by-field (`turn > profile > mode > null`) + golden upstream JSON.
    const eff = resolveTurnParams(.{
        .content = "hi",
        .temperature = 0.6, // overrides profile's 0.25
    }, loaded_p.profile, loaded_m.mode);
    try std.testing.expectEqual(@as(?f32, 0.6), eff.temperature);
    try std.testing.expectEqualStrings("high", eff.reasoning_effort.?);
    try std.testing.expectEqual(@as(?f32, 0.9), eff.top_p);
    try std.testing.expectEqual(@as(?u32, 40), eff.top_k);
    try std.testing.expectEqual(@as(?f32, 0.05), eff.min_p);
    try std.testing.expectEqual(@as(usize, 1), eff.allowed_tools.?.len);

    // Golden upstream JSON check: unset sampling fields omitted, set fields serialized cleanly, messages prefix untouched.
    const nodes = [_]protocol.SessionNode{
        .{ .id = "n1", .kind = .system, .content = "sys" },
        .{ .id = "n2", .parent = "n1", .kind = .user, .content = "hello" },
    };
    var enc1: std.ArrayList(u8) = .empty;
    defer enc1.deinit(gpa);
    try llm.encode.encodeChatRequestBody(gpa, &enc1, .{
        .model = "qwen4-35b-a3b",
        .nodes = &nodes,
        .reasoning_effort = eff.reasoning_effort,
        .temperature = eff.temperature,
        .top_p = eff.top_p,
        .top_k = eff.top_k,
        .min_p = eff.min_p,
    });
    try std.testing.expect(std.mem.find(u8, enc1.items, "\"top_p\":0.900") != null);
    try std.testing.expect(std.mem.find(u8, enc1.items, "\"top_k\":40") != null);
    try std.testing.expect(std.mem.find(u8, enc1.items, "\"min_p\":0.050") != null);
    try std.testing.expect(std.mem.find(u8, enc1.items, "\"messages\":[{\"role\":\"system\",\"content\":\"sys\"},{\"role\":\"user\",\"content\":\"hello\"}]") != null);

    // Control-plane protection blocks agent writes to modes/profiles.
    const perms = @import("tools").permissions;
    try std.testing.expect(perms.isControlPlaneTarget("/home/v/.config/tau/modes/evil.zon"));
    try std.testing.expect(perms.isControlPlaneTarget("/home/v/.config/tau/profiles/qwen4/evil.zon"));
}
