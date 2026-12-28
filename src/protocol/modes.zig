//! Shared wire types for named modes (`~/.config/tau/modes/*.zon`) and
//! per-model profiles (`~/.config/tau/profiles/<model>/*.zon`) (`#52`).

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
};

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
