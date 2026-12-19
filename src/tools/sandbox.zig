//! Kernel-first shell sandbox policy, sanitized environment builder, and
//! platform dispatcher (Linux UserNS + bind-RO + Landlock; macOS Seatbelt).
//!
//! Pure Zig (`std` only, zero libc, zero root privileges). See
//! `docs/RFC-shell-sandbox.md` §2 for the security model and contracts.

const std = @import("std");
const builtin = @import("builtin");

/// Linux kernel-first enforcement backend (UserNS + bind-RO + Landlock + rlimits).
pub const linux = @import("sandbox_linux.zig");
/// macOS Seatbelt (SBPL) profile generator and `sandbox-exec` runner.
pub const macos = @import("sandbox_macos.zig");

const Allocator = std.mem.Allocator;

/// Explicit error set for sandbox setup and execution failures.
pub const Error = error{
    /// Memory allocation failed.
    OutOfMemory,
    /// Configured `policy.cwd` does not exist or cannot be opened.
    InvalidCwd,
    /// Creating stdout, stderr, or status pipes failed.
    PipeFailed,
    /// Forking the sandboxed child process failed.
    ForkFailed,
    /// Spawning the host shell or sandbox wrapper failed.
    SpawnFailed,
    /// Reading child output or performing sandbox I/O failed.
    IoFailed,
};

/// Sandbox isolation profile controlling filesystem and network policy.
pub const SandboxProfile = enum {
    /// Default daily profile: RW `<cwd>` (except control-plane) + tmp, RO system, net OFF.
    workspace,
    /// Restricted profile for sub-agents/untrusted code: RO `<cwd>`, RW tmp only, net OFF.
    strict,
    /// Unsandboxed opt-in: preserves `setpgid`, timeout, and output bounds only.
    off,

    /// Returns the canonical lowercase profile name for diagnostics and logs.
    pub fn name(self: SandboxProfile) []const u8 {
        return switch (self) {
            .workspace => "workspace",
            .strict => "strict",
            .off => "off",
        };
    }
};

/// Abstract, OS-neutral shell sandbox policy compiled natively per platform.
pub const SandboxPolicy = struct {
    /// Enforcement profile (`.workspace`, `.strict`, or `.off`).
    profile: SandboxProfile = .workspace,
    /// Working directory for the shell invocation.
    cwd: []const u8,
    /// Per-session isolated temporary directory (e.g. `/tmp/tau-sb-<sid>`).
    tmp_dir: []const u8,
    /// Extra read-only + exec paths (e.g. toolchains or project RO grants).
    fs_ro: []const []const u8 = &.{},
    /// Extra read-write paths explicitly granted to this session.
    fs_rw: []const []const u8 = &.{},
    /// Whether outbound/inbound network access is permitted.
    net_allow: bool = false,
    /// Extra environment variable names to copy verbatim from `source_env`.
    env_allow: []const []const u8 = &.{},
    /// Path to `tau daemon` Unix socket (kept inaccessible inside the sandbox).
    daemon_socket_path: ?[]const u8 = null,
    /// Path to the JSONL session store directory (kept inaccessible inside the sandbox).
    store_dir: ?[]const u8 = null,
    /// Advisory process cap (see Linux backend notes on per-UID `RLIMIT_NPROC`).
    max_procs: u64 = 64,
    /// Maximum single file size written by the child (`RLIMIT_FSIZE`, bytes).
    max_fsize_bytes: u64 = 64 << 20,
    /// Maximum CPU seconds consumed by the child (`RLIMIT_CPU`, seconds).
    max_cpu_sec: u64 = 60,
    /// When true, allow RW access to host `<home>/.cache/zig` to share compiler cache.
    toolchain_cache_rw: bool = false,
    /// Optional host home directory used for Seatbelt secret denies and shared toolchain cache.
    home_dir: ?[]const u8 = null,
    /// Optional host environment map used as the filtered input to `buildSanitizedEnv`.
    source_env: ?*const std.process.Environ.Map = null,
};

/// Kernel enforcement telemetry reported back from the sandboxed child.
pub const EnforcementReport = struct {
    /// True when Linux `CLONE_NEWUSER | CLONE_NEWNS` succeeded.
    user_ns_active: bool = false,
    /// True when control-plane bind-RO mounts succeeded (or none were present in userns).
    mount_ro_active: bool = false,
    /// True when Linux `CLONE_NEWNET` isolated the network namespace.
    net_ns_active: bool = false,
    /// Active Linux Landlock ABI version (`0` when unavailable or `.off`).
    landlock_abi: u32 = 0,
    /// True when macOS `sandbox-exec` Seatbelt profile was applied.
    seatbelt_active: bool = false,
    /// Static reason tag when a kernel mechanism degraded gracefully (e.g. `"unshare_eperm"`).
    degraded_reason: ?[]const u8 = null,
};

/// Result returned by executing one sandboxed shell command.
pub const SandboxResult = struct {
    /// Combined bounded stdout + `[stderr]` output (caller owns).
    output: []u8,
    /// Process exit status (`124` on timeout, `128 + sig` on signal termination).
    exit_code: i32,
    /// True if the command exceeded `timeout_ms` and its process group was killed.
    timed_out: bool = false,
    /// True if output exceeded `max_output_bytes` and was truncated.
    truncated: bool = false,
    /// True if output matched a kernel sandbox denial and was annotated.
    sandbox_blocked: bool = false,
    /// Active kernel enforcement mechanisms observed for this run.
    enforcement: EnforcementReport = .{ .user_ns_active = false },

    /// Releases the owned output buffer.
    pub fn deinit(self: *SandboxResult, gpa: Allocator) void {
        gpa.free(self.output);
        self.* = undefined;
    }
};

/// Default PATH injected when `source_env` is absent or lacks `PATH`.
pub const default_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

const secret_suffixes = [_][]const u8{
    "_KEY",
    "_TOKEN",
    "_SECRET",
    "_PASSWORD",
    "_PASSWD",
    "_CREDENTIAL",
    "_CREDENTIALS",
    "_AUTH",
    "_AUTH_TOKEN",
    "_PRIVATE_KEY",
    "_ACCESS_KEY",
    "_API_KEY",
};

const secret_prefixes = [_][]const u8{
    "AWS_",
    "OPENAI_",
    "ANTHROPIC_",
    "GITHUB_",
    "GH_",
    "GEMINI_",
    "GOOGLE_API_",
    "AZURE_",
    "GCP_",
    "HUGGINGFACE_",
    "HF_",
    "STRIPE_",
    "TWILIO_",
    "SLACK_",
    "DISCORD_",
    "TELEGRAM_",
    "DOCKER_AUTH",
    "TAU_API_",
};

const secret_exact = [_][]const u8{
    "TOKEN",
    "SECRET",
    "PASSWORD",
    "PASSWD",
    "API_KEY",
    "AUTH_TOKEN",
    "PRIVATE_KEY",
    "DATABASE_URL",
    "KUBECONFIG",
    "SSH_AUTH_SOCK",
    "GPG_AGENT_INFO",
};

const safe_baseline_keys = [_][]const u8{
    "PATH",
    "LANG",
    "TERM",
    "LC_ALL",
    "LC_CTYPE",
    "TZ",
    "NO_COLOR",
    "COLORTERM",
};

/// Returns true if `key` matches any known credential/secret environment pattern.
pub fn isSecretEnvKey(key: []const u8) bool {
    for (secret_exact) |pat| {
        if (eqlAsciiIgnoreCase(key, pat)) return true;
    }
    for (secret_prefixes) |pre| {
        if (startsWithAsciiIgnoreCase(key, pre)) return true;
    }
    for (secret_suffixes) |suf| {
        if (endsWithAsciiIgnoreCase(key, suf)) return true;
    }
    return false;
}

/// Builds a fresh sanitized environment map for child shells.
///
/// Raw host `environ` is never inherited wholesale: secret patterns are
/// excluded, a clean baseline (`PATH`, `LANG`, `TERM`, `HOME`, `TMPDIR`,
/// `ZIG_GLOBAL_CACHE_DIR`, `XDG_CACHE_HOME`) is injected, and only keys
/// explicitly listed in `policy.env_allow` are copied from `source_env`.
pub fn buildSanitizedEnv(
    gpa: Allocator,
    source_env: ?*const std.process.Environ.Map,
    policy: SandboxPolicy,
) Allocator.Error!std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();

    // Copy safe non-secret baseline keys from host environment when available.
    if (source_env) |src| {
        for (safe_baseline_keys) |key| {
            if (isSecretEnvKey(key)) continue;
            if (src.get(key)) |val| {
                try env.put(key, val);
            }
        }
    }

    // Ensure core baseline keys always have clean values.
    if (!env.contains("PATH")) try env.put("PATH", default_path);
    if (!env.contains("LANG")) try env.put("LANG", "C.UTF-8");
    if (!env.contains("TERM")) try env.put("TERM", "xterm-256color");

    // Isolate HOME, TMPDIR, and toolchain caches inside `policy.tmp_dir` so tools
    // never trip on blocked `~/.cache` writes unless `toolchain_cache_rw` is set.
    const tmp = if (policy.tmp_dir.len > 0) policy.tmp_dir else "/tmp";
    if (policy.profile == .off) {
        const host_home = policy.home_dir orelse if (source_env) |s| s.get("HOME") else null;
        try env.put("HOME", host_home orelse tmp);
    } else {
        try env.put("HOME", tmp);
    }
    try env.put("TMPDIR", tmp);

    const zig_cache = blk: {
        if (policy.toolchain_cache_rw) {
            if (resolveHomeDir(policy, source_env)) |home| {
                break :blk try joinPathAlloc(gpa, home, ".cache/zig");
            }
        }
        break :blk try joinPathAlloc(gpa, tmp, "zig-cache");
    };
    defer gpa.free(zig_cache);
    try env.put("ZIG_GLOBAL_CACHE_DIR", zig_cache);

    const xdg_cache = try joinPathAlloc(gpa, tmp, "cache");
    defer gpa.free(xdg_cache);
    try env.put("XDG_CACHE_HOME", xdg_cache);

    // Copy explicitly allowlisted keys from `source_env` (still rejecting secrets
    // only if not explicitly requested: explicit `env_allow` honors user intent).
    if (source_env) |src| {
        for (policy.env_allow) |key| {
            if (!std.process.Environ.Map.validateKeyForPut(key)) continue;
            if (src.get(key)) |val| {
                try env.put(key, val);
            }
        }
    }

    return env;
}

/// Generates a macOS Seatbelt (SBPL) profile string from `policy`.
/// Available on all host OSes for deterministic cross-platform testing.
pub fn generateSeatbeltProfileAlloc(gpa: Allocator, policy: SandboxPolicy) Allocator.Error![]u8 {
    return macos.generateSeatbeltProfileAlloc(gpa, policy);
}

/// Runs `/bin/sh -c <cmd>` under the native OS sandbox for `policy`, with
/// process-group isolation, bounded output, timeout enforcement, and sandbox
/// denial annotation.
pub fn runShell(
    gpa: Allocator,
    io: std.Io,
    policy: SandboxPolicy,
    cmd: []const u8,
    timeout_ms: u64,
    max_output_bytes: usize,
) Error!SandboxResult {
    return switch (builtin.os.tag) {
        .linux => linux.runShell(gpa, io, policy, cmd, timeout_ms, max_output_bytes),
        .macos => macos.runShell(gpa, io, policy, cmd, timeout_ms, max_output_bytes),
        else => error.SpawnFailed,
    };
}

/// Appends a concise sandbox hint to `out` when `profile != .off`, `exit_code != 0`,
/// and `out` contains a kernel permission/network denial signature.
pub fn maybeAnnotateOutput(
    gpa: Allocator,
    profile: SandboxProfile,
    exit_code: i32,
    out: *std.ArrayList(u8),
) Allocator.Error!bool {
    if (profile == .off or exit_code == 0) return false;
    const markers = [_][]const u8{
        "Permission denied",
        "Read-only file system",
        "Operation not permitted",
        "Network is unreachable",
        "Cannot assign requested address",
        "Address family not supported",
    };
    var matched = false;
    for (markers) |m| {
        if (std.mem.find(u8, out.items, m) != null) {
            matched = true;
            break;
        }
    }
    if (!matched) return false;

    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
        try out.append(gpa, '\n');
    }
    try out.print(
        gpa,
        "[sandbox: policy '{s}' blocked a restricted path or network access — see /void/self/permissions]\n",
        .{profile.name()},
    );
    return true;
}

/// Joins `base` and `rel` with a single `/` separator (caller owns result).
pub fn joinPathAlloc(gpa: Allocator, base: []const u8, rel: []const u8) Allocator.Error![]u8 {
    if (base.len == 0) return gpa.dupe(u8, rel);
    if (base[base.len - 1] == '/') return gpa.print("{s}{s}", .{ base, rel });
    return gpa.print("{s}/{s}", .{ base, rel });
}

/// Resolves the host home directory from `policy.home_dir` or `source_env`.
pub fn resolveHomeDir(policy: SandboxPolicy, source_env: ?*const std.process.Environ.Map) ?[]const u8 {
    if (policy.home_dir) |h| {
        if (h.len > 0) return h;
    }
    if (source_env) |src| {
        if (src.get("HOME")) |h| {
            if (h.len > 0) return h;
        }
    }
    return null;
}

fn eqlAsciiIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toUpper(ca) != std.ascii.toUpper(cb)) return false;
    }
    return true;
}

fn startsWithAsciiIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return eqlAsciiIgnoreCase(haystack[0..prefix.len], prefix);
}

fn endsWithAsciiIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return eqlAsciiIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

test "buildSanitizedEnv strips secrets, redirects caches, and preserves allowlist" {
    const gpa = std.testing.allocator;
    var src = std.process.Environ.Map.init(gpa);
    defer src.deinit();

    try src.put("PATH", "/usr/bin:/bin");
    try src.put("LANG", "en_US.UTF-8");
    try src.put("TERM", "xterm-kitty");
    try src.put("HOME", "/home/alice");
    try src.put("OPENAI_API_KEY", "sk-secret-123");
    try src.put("AWS_SECRET_ACCESS_KEY", "aws-secret");
    try src.put("GITHUB_TOKEN", "ghp_secret");
    try src.put("GH_TOKEN", "ghp_other");
    try src.put("ANTHROPIC_API_KEY", "sk-ant-123");
    try src.put("DB_PASSWORD", "hunter2");
    try src.put("UNLISTED_RANDOM", "drop-me");
    try src.put("CUSTOM_ALLOW", "keep-me");

    const policy: SandboxPolicy = .{
        .profile = .workspace,
        .cwd = "/tmp/ws",
        .tmp_dir = "/tmp/tau-sb-s1",
        .env_allow = &.{"CUSTOM_ALLOW"},
    };

    var clean = try buildSanitizedEnv(gpa, &src, policy);
    defer clean.deinit();

    // Secrets & unlisted host vars must never leak.
    try std.testing.expect(clean.get("OPENAI_API_KEY") == null);
    try std.testing.expect(clean.get("AWS_SECRET_ACCESS_KEY") == null);
    try std.testing.expect(clean.get("GITHUB_TOKEN") == null);
    try std.testing.expect(clean.get("GH_TOKEN") == null);
    try std.testing.expect(clean.get("ANTHROPIC_API_KEY") == null);
    try std.testing.expect(clean.get("DB_PASSWORD") == null);
    try std.testing.expect(clean.get("UNLISTED_RANDOM") == null);

    // Baseline and redirected cache dirs must be injected.
    try std.testing.expectEqualStrings("/usr/bin:/bin", clean.get("PATH").?);
    try std.testing.expectEqualStrings("en_US.UTF-8", clean.get("LANG").?);
    try std.testing.expectEqualStrings("xterm-kitty", clean.get("TERM").?);
    try std.testing.expectEqualStrings("/tmp/tau-sb-s1", clean.get("HOME").?);
    try std.testing.expectEqualStrings("/tmp/tau-sb-s1", clean.get("TMPDIR").?);
    try std.testing.expectEqualStrings("/tmp/tau-sb-s1/zig-cache", clean.get("ZIG_GLOBAL_CACHE_DIR").?);
    try std.testing.expectEqualStrings("/tmp/tau-sb-s1/cache", clean.get("XDG_CACHE_HOME").?);

    // Explicitly allowlisted key is preserved.
    try std.testing.expectEqualStrings("keep-me", clean.get("CUSTOM_ALLOW").?);
}

test "buildSanitizedEnv supports toolchain_cache_rw with host home_dir" {
    const gpa = std.testing.allocator;
    const policy: SandboxPolicy = .{
        .profile = .workspace,
        .cwd = "/tmp/ws",
        .tmp_dir = "/tmp/tau-sb-s2",
        .toolchain_cache_rw = true,
        .home_dir = "/home/alice",
    };

    var clean = try buildSanitizedEnv(gpa, null, policy);
    defer clean.deinit();

    try std.testing.expectEqualStrings("/home/alice/.cache/zig", clean.get("ZIG_GLOBAL_CACHE_DIR").?);
    try std.testing.expectEqualStrings("/tmp/tau-sb-s2/cache", clean.get("XDG_CACHE_HOME").?);
    try std.testing.expectEqualStrings(default_path, clean.get("PATH").?);
}

test "maybeAnnotateOutput annotates sandbox denials only when active and non-zero" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "/bin/sh: /home/user/.ssh/id_rsa: Permission denied\n");

    try std.testing.expect(!try maybeAnnotateOutput(gpa, .off, 1, &buf));
    try std.testing.expect(!try maybeAnnotateOutput(gpa, .workspace, 0, &buf));
    try std.testing.expect(try maybeAnnotateOutput(gpa, .workspace, 1, &buf));
    try std.testing.expect(std.mem.find(u8, buf.items, "[sandbox: policy 'workspace' blocked") != null);
}

test {
    _ = linux;
    _ = macos;
}
