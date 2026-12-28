//! 3-scope shell permissions (`~/.config/tau/permissions.zon`, `<cwd>/.tau/permissions.zon`,
//! and live RAM session grants), capability matching (`fs:ro:<p>`, `fs:rw:<p>`, `net`, `net:<dom>`,
//! `sandbox:off`), `/void/self/permissions` RO formatter, `SandboxPolicy` projection, and
//! local `approvals.jsonl` audit logger (`#26`, `docs/RFC-shell-sandbox.md`).

const std = @import("std");
const protocol = @import("protocol");
const sandbox = @import("sandbox.zig");

const log = std.log.scoped(.tools);
const Allocator = std.mem.Allocator;

/// Decision policy governing how non-pre-granted shell/file elevations are resolved.
pub const GuardMode = enum {
    /// Ask the user interactively (or deny with `:afk` if user is AFK).
    ask,
    /// Query `neutrino` `POST /v1/judge` first; escalate to user on `UNCERTAIN` or explicit escalation.
    auto,
    /// Automatically deny every non-pre-granted elevation (`:policy`).
    strict,
    /// Disable all permission and sandbox checks (unrestricted host execution).
    disabled,

    /// Parses `"ask"`, `"auto"`, `"strict"`, or `"disabled"`/`"off"` (case-insensitive).
    pub fn parse(raw: []const u8) ?GuardMode {
        if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "strict")) return .strict;
        if (std.ascii.eqlIgnoreCase(raw, "disabled") or std.ascii.eqlIgnoreCase(raw, "off")) return .disabled;
        return null;
    }

    /// Canonical lowercase label for `/void/self/permissions` and status bar badges.
    pub fn label(self: GuardMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .strict => "strict",
            .disabled => "disabled",
        };
    }

    /// Cycles to the next guard mode (`ask -> auto -> strict -> disabled -> ask`).
    pub fn next(self: GuardMode) GuardMode {
        return switch (self) {
            .ask => .auto,
            .auto => .strict,
            .strict => .disabled,
            .disabled => .ask,
        };
    }

    /// Numeric strictness rank: `strict (3) > ask (2) > auto (1) > disabled (0)` (`#57.2`).
    pub fn strictness(self: GuardMode) u8 {
        return switch (self) {
            .strict => 3,
            .ask => 2,
            .auto => 1,
            .disabled => 0,
        };
    }

    /// Parses a profile guard value (`"ask"`, `"auto"`, or `"strict"` only; rejects `"disabled"`, `#57.2`).
    pub fn parseProfileGuard(raw: []const u8) ?GuardMode {
        if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "strict")) return .strict;
        return null;
    }
};

/// Provenance of the effective guard applied to a session (`#57.2`).
pub const GuardSource = enum {
    session,
    profile,
    config,

    /// Wire lowercase label (`"session" | "profile" | "config"`).
    pub fn label(self: GuardSource) []const u8 {
        return switch (self) {
            .session => "session",
            .profile => "profile",
            .config => "config",
        };
    }
};

/// Resolved effective guard and provenance for a session (`#57.2`).
pub const EffectiveGuard = struct {
    guard: GuardMode,
    source: GuardSource,
    /// Non-null when a profile guard was looser than `permissions.zon` and therefore ignored.
    ignored_profile_guard: ?GuardMode = null,
};

/// Computes the effective guard with strict precedence (`#57.2`):
/// 1. Explicit user session choice (`POST /sessions/:id/permissions`), if set;
/// 2. Profile guard, ONLY if as strict or stricter than `config_guard` (`strict > ask > auto > disabled`);
/// 3. `config_guard` from `permissions.zon` (recording `ignored_profile_guard` if profile was looser).
pub fn resolveEffectiveGuard(
    session_guard: ?GuardMode,
    profile_guard: ?GuardMode,
    config_guard: GuardMode,
) EffectiveGuard {
    if (session_guard) |sg| {
        return .{ .guard = sg, .source = .session, .ignored_profile_guard = null };
    }
    if (profile_guard) |pg| {
        if (pg.strictness() >= config_guard.strictness()) {
            return .{ .guard = pg, .source = .profile, .ignored_profile_guard = null };
        }
        return .{ .guard = config_guard, .source = .config, .ignored_profile_guard = pg };
    }
    return .{ .guard = config_guard, .source = .config, .ignored_profile_guard = null };
}

/// ZON file schema for `~/.config/tau/permissions.zon` and `<cwd>/.tau/permissions.zon`.
pub const PermissionsFile = struct {
    profile: ?sandbox.SandboxProfile = null,
    guard: ?GuardMode = null,
    afk: ?bool = null,
    allow: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
    human_only: []const []const u8 = &.{},
};

/// Outcome of evaluating a single requested capability string (`need`) against a `PermissionSet`.
pub const NeedDecision = enum {
    /// Already covered by global, project, or session grants.
    allowed,
    /// Explicitly denied by `deny` rules or immutable control-plane protection.
    hard_denied,
    /// Requires human approval (`sandbox:off`, secret stores, or configured `human_only`).
    human_only,
    /// Not yet granted; eligible for `guard` (`ask` / `auto` / `strict`) resolution.
    needs_approval,
};

/// Live 3-scope merged permissions state for one session (`global + project + RAM session`).
pub const PermissionSet = struct {
    profile: sandbox.SandboxProfile = .workspace,
    guard: GuardMode = .ask,
    afk: bool = false,
    global_allow: std.ArrayList([]u8) = .empty,
    project_allow: std.ArrayList([]u8) = .empty,
    session_allow: std.ArrayList([]u8) = .empty,
    deny: std.ArrayList([]u8) = .empty,
    human_only: std.ArrayList([]u8) = .empty,

    /// Initializes default workspace permissions (`profile = .workspace`, `guard = .ask`).
    pub fn initDefault(gpa: Allocator) Allocator.Error!PermissionSet {
        var ps: PermissionSet = .{};
        errdefer ps.deinit(gpa);
        try appendUnique(&ps.human_only, gpa, "sandbox:off");
        return ps;
    }

    /// Loads and merges `~/.config/tau/permissions.zon` and `<project_cwd>/.tau/permissions.zon`.
    pub fn loadMerged(
        gpa: Allocator,
        io: std.Io,
        global_dir: ?[]const u8,
        project_cwd: []const u8,
    ) Allocator.Error!PermissionSet {
        var ps = try initDefault(gpa);
        errdefer ps.deinit(gpa);

        if (global_dir) |gd| {
            if (gd.len > 0) {
                const gpath = try gpa.print("{s}/permissions.zon", .{gd});
                defer gpa.free(gpath);
                try ps.mergeFile(gpa, io, gpath, &ps.global_allow);
            }
        }
        if (project_cwd.len > 0) {
            const ppath = try gpa.print("{s}/.tau/permissions.zon", .{project_cwd});
            defer gpa.free(ppath);
            try ps.mergeFile(gpa, io, ppath, &ps.project_allow);
        }
        return ps;
    }

    /// Releases all owned capability strings and arrays.
    pub fn deinit(self: *PermissionSet, gpa: Allocator) void {
        freeSliceList(&self.global_allow, gpa);
        freeSliceList(&self.project_allow, gpa);
        freeSliceList(&self.session_allow, gpa);
        freeSliceList(&self.deny, gpa);
        freeSliceList(&self.human_only, gpa);
    }

    /// Adds a temporary RAM grant scoped to this session only.
    pub fn grantSession(self: *PermissionSet, gpa: Allocator, cap: []const u8) Allocator.Error!void {
        if (isControlPlaneTarget(cap)) return;
        try appendUnique(&self.session_allow, gpa, cap);
    }

    /// Adds a project-scoped grant in memory and appends it to `<project_cwd>/.tau/permissions.zon`.
    pub fn grantProject(
        self: *PermissionSet,
        gpa: Allocator,
        io: std.Io,
        project_cwd: []const u8,
        cap: []const u8,
    ) Allocator.Error!bool {
        if (isControlPlaneTarget(cap)) return false;
        try appendUnique(&self.project_allow, gpa, cap);
        if (project_cwd.len == 0) return false;
        return writeProjectPermissionsFile(gpa, io, project_cwd, self);
    }

    /// Revokes a RAM session grant (returns true if removed).
    pub fn revokeSession(self: *PermissionSet, gpa: Allocator, cap: []const u8) bool {
        for (self.session_allow.items, 0..) |item, i| {
            if (std.mem.eql(u8, item, cap)) {
                gpa.free(item);
                _ = self.session_allow.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Evaluates one requested capability (`need`) under deny -> human_only -> allow precedence.
    pub fn evaluateNeed(self: *const PermissionSet, need: []const u8) NeedDecision {
        const trimmed = std.mem.trim(u8, need, " \t\r\n");
        if (trimmed.len == 0) return .allowed;
        if (isControlPlaneTarget(trimmed)) return .hard_denied;
        for (self.deny.items) |d| {
            if (matchCapability(d, trimmed)) return .hard_denied;
        }
        for (self.session_allow.items) |g| {
            if (matchCapability(g, trimmed)) return .allowed;
        }
        for (self.project_allow.items) |g| {
            if (matchCapability(g, trimmed)) return .allowed;
        }
        for (self.global_allow.items) |g| {
            if (matchCapability(g, trimmed)) return .allowed;
        }
        if (isSensitiveSecretTarget(trimmed)) return .human_only;
        for (self.human_only.items) |h| {
            if (matchCapability(h, trimmed)) return .human_only;
        }
        return .needs_approval;
    }

    /// Projects active grants plus optional one-shot `extra_needs` into a concrete `SandboxPolicy`.
    /// All slices inside `out_ro` / `out_rw` are allocated from `aa`.
    pub fn buildSandboxPolicy(
        self: *const PermissionSet,
        aa: Allocator,
        cwd: []const u8,
        tmp_dir: []const u8,
        extra_needs: []const []const u8,
    ) Allocator.Error!sandbox.SandboxPolicy {
        var pol: sandbox.SandboxPolicy = .{
            .profile = self.profile,
            .cwd = cwd,
            .tmp_dir = tmp_dir,
        };
        var ro_list: std.ArrayList([]const u8) = .empty;
        errdefer ro_list.deinit(aa);
        var rw_list: std.ArrayList([]const u8) = .empty;
        errdefer rw_list.deinit(aa);

        const lists = [_][]const []const u8{
            self.global_allow.items,
            self.project_allow.items,
            self.session_allow.items,
            extra_needs,
        };
        for (lists) |caps| {
            for (caps) |cap| {
                if (isControlPlaneTarget(cap)) continue;
                if (std.mem.eql(u8, cap, "sandbox:off")) {
                    pol.profile = .off;
                } else if (std.mem.eql(u8, cap, "net") or std.mem.startsWith(u8, cap, "net:")) {
                    pol.net_allow = true;
                } else if (std.mem.startsWith(u8, cap, "fs:ro:")) {
                    const p = cap["fs:ro:".len..];
                    if (p.len > 0) try ro_list.append(aa, try aa.dupe(u8, p));
                } else if (std.mem.startsWith(u8, cap, "fs:rw:")) {
                    const p = cap["fs:rw:".len..];
                    if (p.len > 0) try rw_list.append(aa, try aa.dupe(u8, p));
                }
            }
        }
        pol.fs_ro = try ro_list.toOwnedSlice(aa);
        pol.fs_rw = try rw_list.toOwnedSlice(aa);
        return pol;
    }

    /// Formats the RO summary exposed at `/void/self/permissions` and via `/perms`.
    pub fn formatVoidPermissionsAlloc(self: *const PermissionSet, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.print(gpa, "profile: {s}\nguard: {s}\nafk: {}\n", .{
            self.profile.name(),
            self.guard.label(),
            self.afk,
        });
        try formatCapSection(gpa, &out, "global_allow", self.global_allow.items);
        try formatCapSection(gpa, &out, "project_allow", self.project_allow.items);
        try formatCapSection(gpa, &out, "session_allow", self.session_allow.items);
        try formatCapSection(gpa, &out, "deny", self.deny.items);
        try formatCapSection(gpa, &out, "human_only", self.human_only.items);
        return out.toOwnedSlice(gpa);
    }

    fn mergeFile(
        self: *PermissionSet,
        gpa: Allocator,
        io: std.Io,
        path: []const u8,
        allow_dest: *std.ArrayList([]u8),
    ) Allocator.Error!void {
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer gpa.free(raw);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const src_z = try a.dupeSentinel(u8, raw, 0);
        var diag: std.zon.parse.Diagnostics = undefined;
        const parsed = std.zon.parse.fromSlice(PermissionsFile, .{
            .gpa = gpa,
            .arena = a,
            .source = src_z,
            .diagnostics = &diag,
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                log.warn("ignoring invalid permissions file {s}", .{path});
                return;
            },
        };
        if (parsed.profile) |p| self.profile = p;
        if (parsed.guard) |g| self.guard = g;
        if (parsed.afk) |af| self.afk = af;
        for (parsed.allow) |c| {
            if (!isControlPlaneTarget(c)) try appendUnique(allow_dest, gpa, c);
        }
        for (parsed.deny) |c| try appendUnique(&self.deny, gpa, c);
        for (parsed.human_only) |c| try appendUnique(&self.human_only, gpa, c);
    }
};

/// Returns true if `grant` satisfies `need` (exact match, `net` -> `net:<dom>`,
/// wildcard subdomain `net:*.example.com` -> `net:api.example.com`, or prefix `fs:rw/ro`).
pub fn matchCapability(grant: []const u8, need: []const u8) bool {
    if (std.mem.eql(u8, grant, need)) return true;
    if (std.mem.eql(u8, grant, "net") and std.mem.startsWith(u8, need, "net:")) return true;
    if (std.mem.startsWith(u8, grant, "net:*.") and std.mem.startsWith(u8, need, "net:")) {
        const suffix = grant["net:*".len..]; // e.g. ".github.com"
        const bare = grant["net:*.".len..]; // e.g. "github.com"
        const target = need["net:".len..];
        if (std.ascii.eqlIgnoreCase(target, bare)) return true;
        if (target.len > suffix.len and std.ascii.eqlIgnoreCase(target[target.len - suffix.len ..], suffix)) return true;
    }
    if (std.mem.startsWith(u8, grant, "fs:rw:")) {
        const gpath = grant["fs:rw:".len..];
        if (std.mem.startsWith(u8, need, "fs:rw:")) return pathWithin(gpath, need["fs:rw:".len..]);
        if (std.mem.startsWith(u8, need, "fs:ro:")) return pathWithin(gpath, need["fs:ro:".len..]);
    }
    if (std.mem.startsWith(u8, grant, "fs:ro:") and std.mem.startsWith(u8, need, "fs:ro:")) {
        return pathWithin(grant["fs:ro:".len..], need["fs:ro:".len..]);
    }
    return false;
}

/// Broadens a single nested file capability (`fs:ro:/a/b/c/file.zig` -> `fs:ro:/a/b/c`)
/// for session/project grants so sibling file reads/edits do not repeatedly prompt (`#40`).
/// Never broadens control-plane, sensitive secret targets, or shallow root/home directories.
pub fn broadenNeedForGrant(gpa: Allocator, need: []const u8) Allocator.Error![]u8 {
    if (isControlPlaneTarget(need) or isSensitiveSecretTarget(need)) return gpa.dupe(u8, need);
    const prefix: []const u8 = if (std.mem.startsWith(u8, need, "fs:ro:"))
        "fs:ro:"
    else if (std.mem.startsWith(u8, need, "fs:rw:"))
        "fs:rw:"
    else
        return gpa.dupe(u8, need);

    const raw_path = std.mem.trimEnd(u8, need[prefix.len..], "/");
    if (raw_path.len == 0 or raw_path[0] != '/') return gpa.dupe(u8, need);
    const slash = std.mem.findScalarLast(u8, raw_path, '/') orelse return gpa.dupe(u8, need);
    if (slash == 0) return gpa.dupe(u8, need);
    const base = raw_path[slash + 1 ..];
    const parent = raw_path[0..slash];
    // Only broaden when the leaf looks like a filename (has an extension) and parent is >= 3 segments deep
    // (e.g. `/home/user/project/...`, never `/`, `/etc`, `/home`, or `/home/user`).
    if (std.mem.findScalar(u8, base, '.') == null) return gpa.dupe(u8, need);
    var depth: usize = 0;
    var seg_it = std.mem.splitScalar(u8, parent, '/');
    while (seg_it.next()) |seg| {
        if (seg.len > 0) depth += 1;
    }
    if (depth < 3) return gpa.dupe(u8, need);
    if (isControlPlaneTarget(parent) or isSensitiveSecretTarget(parent)) return gpa.dupe(u8, need);
    return gpa.print("{s}{s}", .{ prefix, parent });
}

/// Returns true if `raw` references immutable control-plane files or git hooks.
pub fn isControlPlaneTarget(raw: []const u8) bool {
    const pats = [_][]const u8{
        ".tau/permissions.zon",
        ".tau/hooks.zon",
        ".tau/mcp.zon",
        ".tau/modes",
        ".tau/profiles",
        ".config/tau/modes",
        ".config/tau/profiles",
        ".config/tau/permissions.zon",
        "taud.sock",
        ".git/hooks",
        ".git/config",
        "core.hooksPath",
        "core.fsmonitor",
    };
    for (pats) |pat| {
        if (containsIgnoreCase(raw, pat)) return true;
    }
    return false;
}

/// Returns true if `raw` touches high-risk credential stores or disables the sandbox.
pub fn isSensitiveSecretTarget(raw: []const u8) bool {
    const pats = [_][]const u8{
        "sandbox:off",
        "/.ssh",
        "~/.ssh",
        "/.aws",
        "~/.aws",
        "/.gnupg",
        "~/.gnupg",
        "id_rsa",
        "id_ed25519",
    };
    for (pats) |pat| {
        if (containsIgnoreCase(raw, pat)) return true;
    }
    return false;
}

/// Audit log record appended to `approvals.jsonl`.
pub const ApprovalLogEntry = struct {
    ts: i64,
    session_id: []const u8,
    cmd: []const u8,
    needs: []const []const u8,
    decision: []const u8,
    decider: []const u8,
    reason: []const u8 = "",
};

/// Appends one JSONL audit entry to `<log_dir>/approvals.jsonl` (best-effort, non-fatal).
/// Skips disk logging entirely for `--private` (`p-...`) sessions.
pub fn appendApprovalLog(gpa: Allocator, io: std.Io, log_dir: []const u8, entry: ApprovalLogEntry) void {
    if (log_dir.len == 0 or protocol.isPrivateSessionId(entry.session_id)) return;
    std.Io.Dir.cwd().createDirPath(io, log_dir) catch return;
    const path = gpa.print("{s}/approvals.jsonl", .{log_dir}) catch return;
    defer gpa.free(path);
    const line = std.json.Stringify.valueAlloc(gpa, entry, .{}) catch return;
    defer gpa.free(line);
    const with_nl = gpa.print("{s}\n", .{line}) catch return;
    defer gpa.free(with_nl);

    const existing = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 << 20)) catch null;
    defer if (existing) |e| gpa.free(e);
    if (existing) |e| {
        const joined = gpa.print("{s}{s}", .{ e, with_nl }) catch return;
        defer gpa.free(joined);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = joined }) catch return;
    } else {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = with_nl }) catch return;
    }
}

fn writeProjectPermissionsFile(gpa: Allocator, io: std.Io, project_cwd: []const u8, ps: *const PermissionSet) Allocator.Error!bool {
    const tau_dir = try gpa.print("{s}/.tau", .{project_cwd});
    defer gpa.free(tau_dir);
    std.Io.Dir.cwd().createDirPath(io, tau_dir) catch return false;
    const ppath = try gpa.print("{s}/permissions.zon", .{tau_dir});
    defer gpa.free(ppath);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.print(gpa, ".{{\n    .profile = .{s},\n    .guard = .{s},\n    .allow = .{{\n", .{
        ps.profile.name(),
        ps.guard.label(),
    });
    for (ps.project_allow.items) |cap| {
        try out.print(gpa, "        \"{s}\",\n", .{cap});
    }
    try out.appendSlice(gpa, "    },\n}\n");
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ppath, .data = out.items }) catch return false;
    return true;
}

fn pathWithin(base: []const u8, target: []const u8) bool {
    const b = std.mem.trimEnd(u8, base, "/");
    if (b.len == 0) return false;
    if (std.mem.eql(u8, b, target)) return true;
    return std.mem.startsWith(u8, target, b) and target.len > b.len and target[b.len] == '/';
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn appendUnique(list: *std.ArrayList([]u8), gpa: Allocator, item: []const u8) Allocator.Error!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    const dup = try gpa.dupe(u8, item);
    errdefer gpa.free(dup);
    try list.append(gpa, dup);
}

fn freeSliceList(list: *std.ArrayList([]u8), gpa: Allocator) void {
    for (list.items) |s| gpa.free(s);
    list.deinit(gpa);
}

fn formatCapSection(gpa: Allocator, out: *std.ArrayList(u8), label: []const u8, items: []const []const u8) Allocator.Error!void {
    try out.print(gpa, "{s}:", .{label});
    if (items.len == 0) {
        try out.appendSlice(gpa, " (none)\n");
        return;
    }
    for (items) |it| try out.print(gpa, " {s}", .{it});
    try out.append(gpa, '\n');
}

test "PermissionSet loads 3 scopes, matches capabilities, protects control plane, and persists project grant" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    const gdir = try gpa.print("{s}/global", .{root});
    defer gpa.free(gdir);
    try std.Io.Dir.cwd().createDirPath(io, gdir);
    const gfile = try gpa.print("{s}/permissions.zon", .{gdir});
    defer gpa.free(gfile);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = gfile,
        .data = ".{ .profile = .workspace, .guard = .auto, .allow = .{ \"fs:ro:/opt/sdk\" }, .deny = .{ \"net:evil.test\" } }\n",
    });

    const pdir = try gpa.print("{s}/proj", .{root});
    defer gpa.free(pdir);
    try std.Io.Dir.cwd().createDirPath(io, pdir);

    var ps = try PermissionSet.loadMerged(gpa, io, gdir, pdir);
    defer ps.deinit(gpa);
    try std.testing.expectEqual(GuardMode.auto, ps.guard);
    try std.testing.expectEqual(NeedDecision.allowed, ps.evaluateNeed("fs:ro:/opt/sdk/include"));
    try std.testing.expectEqual(NeedDecision.hard_denied, ps.evaluateNeed("net:evil.test"));
    try std.testing.expectEqual(NeedDecision.hard_denied, ps.evaluateNeed("fs:rw:.tau/permissions.zon"));
    try std.testing.expectEqual(NeedDecision.human_only, ps.evaluateNeed("sandbox:off"));
    try std.testing.expectEqual(NeedDecision.human_only, ps.evaluateNeed("fs:ro:~/.ssh/id_ed25519"));
    try std.testing.expectEqual(NeedDecision.needs_approval, ps.evaluateNeed("net:github.com"));

    try ps.grantSession(gpa, "net");
    try std.testing.expectEqual(NeedDecision.allowed, ps.evaluateNeed("net:github.com"));
    try std.testing.expect(ps.revokeSession(gpa, "net"));
    try std.testing.expectEqual(NeedDecision.needs_approval, ps.evaluateNeed("net:github.com"));

    // `--private` sessions (`p-...`) must never write to `approvals.jsonl`.
    appendApprovalLog(gpa, io, gdir, .{
        .ts = 1,
        .session_id = "p-123-1",
        .cmd = "echo secret",
        .needs = &.{"net"},
        .decision = "allow_once",
        .decider = "user",
    });
    const priv_log_path = try gpa.print("{s}/approvals.jsonl", .{gdir});
    defer gpa.free(priv_log_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, priv_log_path, .{}));

    try std.testing.expect(try ps.grantProject(gpa, io, pdir, "fs:rw:/tmp/work"));
    var reloaded = try PermissionSet.loadMerged(gpa, io, gdir, pdir);
    defer reloaded.deinit(gpa);
    try std.testing.expectEqual(NeedDecision.allowed, reloaded.evaluateNeed("fs:rw:/tmp/work/out.txt"));

    const text = try reloaded.formatVoidPermissionsAlloc(gpa);
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "guard: auto") != null);
    try std.testing.expect(std.mem.find(u8, text, "fs:rw:/tmp/work") != null);

    appendApprovalLog(gpa, io, pdir, .{
        .ts = 100,
        .session_id = "s-1",
        .cmd = "git fetch",
        .needs = &.{"net:github.com"},
        .decision = "allow_once",
        .decider = "judge",
    });
    const log_path = try gpa.print("{s}/approvals.jsonl", .{pdir});
    defer gpa.free(log_path);
    const logged = try std.Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(4096));
    defer gpa.free(logged);
    try std.testing.expect(std.mem.find(u8, logged, "\"decider\":\"judge\"") != null);
}

test "matchCapability supports wildcard subdomains and broadenNeedForGrant safely broadens nested files (#40)" {
    const gpa = std.testing.allocator;

    // Wildcard subdomain matching
    try std.testing.expect(matchCapability("net:*.github.com", "net:api.github.com"));
    try std.testing.expect(matchCapability("net:*.github.com", "net:github.com"));
    try std.testing.expect(!matchCapability("net:*.github.com", "net:evilgithub.com"));
    try std.testing.expect(!matchCapability("net:*.github.com", "net:example.com"));

    // Nested file path broadens to parent dir
    const b1 = try broadenNeedForGrant(gpa, "fs:ro:/home/vsidot/dev/neutrino/src/config.zig");
    defer gpa.free(b1);
    try std.testing.expectEqualStrings("fs:ro:/home/vsidot/dev/neutrino/src", b1);

    // Directory without extension stays unchanged
    const b2 = try broadenNeedForGrant(gpa, "fs:rw:/home/vsidot/dev/neutrino/src");
    defer gpa.free(b2);
    try std.testing.expectEqualStrings("fs:rw:/home/vsidot/dev/neutrino/src", b2);

    // Shallow home/system paths and sensitive secret targets NEVER broaden
    const b3 = try broadenNeedForGrant(gpa, "fs:ro:/home/vsidot/secret.txt");
    defer gpa.free(b3);
    try std.testing.expectEqualStrings("fs:ro:/home/vsidot/secret.txt", b3);

    const b4 = try broadenNeedForGrant(gpa, "fs:ro:/home/vsidot/.ssh/id_ed25519");
    defer gpa.free(b4);
    try std.testing.expectEqualStrings("fs:ro:/home/vsidot/.ssh/id_ed25519", b4);

    const b5 = try broadenNeedForGrant(gpa, "fs:ro:/etc/hosts.allow");
    defer gpa.free(b5);
    try std.testing.expectEqualStrings("fs:ro:/etc/hosts.allow", b5);
}
