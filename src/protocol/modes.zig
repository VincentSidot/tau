//! Shared wire types for named modes (`~/.config/tau/modes/*.zon`) and
//! per-model profiles (`~/.config/tau/profiles/<model>/*.zon`) (`#52`).

const std = @import("std");

/// Named per-model execution profile storing ONLY fields explicitly overridden by the user.
pub const ProfileSpec = struct {
    id: []const u8,
    model: []const u8 = "",
    description: []const u8 = "",
    reasoning_effort: ?[]const u8 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_tokens: ?u32 = null,
    /// Optional VRAM budget (MiB) applied via `/v1/vram/budget` on model load/swap.
    vram_mib: ?u64 = null,
    /// Optional guard policy (`ask|auto|strict`; never widens beyond `permissions.zon`).
    guard: ?[]const u8 = null,

    /// Custom JSON serializer printing `f32` overrides as the shortest decimal round-tripping
    /// to the same `f32` (e.g. `0.3`, never `0.30000001192092896`, `#73.8`).
    pub fn jsonStringify(self: ProfileSpec, jw: *std.json.Stringify) std.Io.Writer.Error!void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("model");
        try jw.write(self.model);
        try jw.objectField("description");
        try jw.write(self.description);
        if (self.reasoning_effort) |v| {
            try jw.objectField("reasoning_effort");
            try jw.write(v);
        }
        if (self.temperature) |v| {
            try jw.objectField("temperature");
            try writeShortestF32(jw, v);
        }
        if (self.top_p) |v| {
            try jw.objectField("top_p");
            try writeShortestF32(jw, v);
        }
        if (self.top_k) |v| {
            try jw.objectField("top_k");
            try jw.write(v);
        }
        if (self.min_p) |v| {
            try jw.objectField("min_p");
            try writeShortestF32(jw, v);
        }
        if (self.max_tokens) |v| {
            try jw.objectField("max_tokens");
            try jw.write(v);
        }
        if (self.vram_mib) |v| {
            try jw.objectField("vram_mib");
            try jw.write(v);
        }
        if (self.guard) |v| {
            try jw.objectField("guard");
            try jw.write(v);
        }
        try jw.endObject();
    }
};

fn writeShortestF32(jw: *std.json.Stringify, val: f32) std.Io.Writer.Error!void {
    var buf: [64]u8 = undefined;
    const s = std.mem.print(&buf, "{d}", .{val}) catch "0";
    try jw.beginWriteRaw();
    try jw.writer.writeAll(s);
    jw.endWriteRaw();
}

/// Advised default sampling/thinking parameters fetched from Neutrino (`neutrino#173`),
/// returned alongside user profile overrides so clients can display "changed" and "reset".
pub const ProfileAdvised = struct {
    reasoning_effort: ?[]const u8 = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    min_p: ?f32 = null,
    max_tokens: ?u32 = null,
    available: bool = false,
};

/// Named operating mode: instructions, tool restrictions, skills, and optional default model/profile.
pub const ModeSpec = struct {
    id: []const u8,
    description: []const u8 = "",
    builtin: bool = false,
    /// Immutable position-0 system prompt applied at session creation (`empty` = default tau prompt).
    system_prompt: []const u8 = "",
    /// Optional `tool_mode` (`"auto"` | `"none"` | `"required"`).
    tool_mode: ?[]const u8 = null,
    /// Optional `allowed_tools` whitelist (`null` = unrestricted).
    allowed_tools: ?[]const []const u8 = null,
    /// Optional list of Agent Skill names composed into position-0 prompt at creation (or injected on switch).
    skills: []const []const u8 = &.{},
    /// Optional default model ID for this mode.
    model: ?[]const u8 = null,
    /// Optional default profile ID (resolved under `model`).
    profile: ?[]const u8 = null,
    /// Optional default project tag when creating a session in this mode.
    default_project: ?[]const u8 = null,
    /// Optional default working folder for sessions created in this mode (`#87`).
    cwd: ?[]const u8 = null,
};

/// Response body for `GET /modes`.
pub const ModesListResponse = struct {
    modes: []const ModeSpec = &.{},
    errors: []const []const u8 = &.{},
};

/// Response body for `GET /profiles/:model`.
pub const ProfilesListResponse = struct {
    model: []const u8,
    advised: ProfileAdvised = .{},
    profiles: []const ProfileSpec = &.{},
    errors: []const []const u8 = &.{},
};

/// Request body for `PUT /modes/:id`.
pub const ModePutRequest = struct {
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

/// Request body for `PUT /profiles/:model/:id`.
pub const ProfilePutRequest = struct {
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

/// Optional request body for `POST /modes/:id/warm` (`#122`).
/// Native daemon modes (`chat`, `code`, `forge`, ...) require no body; vertical apps
/// (`tau-imagine`, `tau-desktop`) can supply their own rules `system` and `client_tools`.
pub const ModeWarmRequest = struct {
    cwd: ?[]const u8 = null,
    model: ?[]const u8 = null,
    system: ?[]const u8 = null,
    client_tools: []const @import("root.zig").ClientToolDef = &.{},
    reasoning_effort: ?[]const u8 = null,
    private: bool = false,
};

/// Immediate non-blocking response for `POST /modes/:id/warm` (`#122`).
pub const ModeWarmResponse = struct {
    ok: bool = true,
    /// `"queued" | "already_warm" | "skipped_busy" | "skipped_no_model"`
    status: []const u8,
    mode: []const u8,
    model: ?[]const u8 = null,
    fingerprint: ?[]const u8 = null,
};
