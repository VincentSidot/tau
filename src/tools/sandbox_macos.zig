//! macOS Seatbelt (SBPL) profile generator and `sandbox-exec` shell runner.
//!
//! `generateSeatbeltProfileAlloc` is platform-independent so unit tests verify
//! the exact generated SBPL policy on both Linux and macOS.

const std = @import("std");
const builtin = @import("builtin");
const sandbox = @import("sandbox.zig");

const log = std.log.scoped(.sandbox);
const Allocator = std.mem.Allocator;

const macos_ro_dirs = [_][]const u8{
    "/usr",
    "/bin",
    "/sbin",
    "/System",
    "/Library",
    "/private/etc",
    "/etc",
    "/private/var/select",
    "/opt/homebrew",
};

const macos_ro_literals = [_][]const u8{
    "/dev/zero",
    "/dev/urandom",
    "/dev/random",
};

/// Generates an Apple Seatbelt Profile Language (SBPL) policy string from `policy`.
///
/// SBPL evaluates matching rules with last-match precedence, so broad allows are
/// emitted first and explicit control-plane / secret denies are emitted last.
pub fn generateSeatbeltProfileAlloc(
    gpa: Allocator,
    policy: sandbox.SandboxPolicy,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa,
        \\(version 1)
        \\(deny default)
        \\(allow process-exec* process-fork)
        \\(allow signal (target self))
        \\(allow sysctl-read)
        \\(allow mach-lookup)
        \\(allow file-read-metadata)
        \\
    );

    // Read-only system hierarchies and character devices.
    for (macos_ro_dirs) |dir_path| {
        try appendPathRule(gpa, &out, "allow file-read*", "subpath", dir_path);
    }
    for (macos_ro_literals) |lit_path| {
        try appendPathRule(gpa, &out, "allow file-read*", "literal", lit_path);
    }
    for (policy.fs_ro) |ro_path| {
        if (ro_path.len == 0) continue;
        try appendPathRule(gpa, &out, "allow file-read*", "subpath", ro_path);
    }

    // Workspace directory: RW in `.workspace`, RO in `.strict`.
    if (policy.cwd.len > 0) {
        switch (policy.profile) {
            .workspace => try appendPathRule(gpa, &out, "allow file-read* file-write*", "subpath", policy.cwd),
            .strict => try appendPathRule(gpa, &out, "allow file-read*", "subpath", policy.cwd),
            .off => try appendPathRule(gpa, &out, "allow file-read* file-write*", "subpath", policy.cwd),
        }
    }

    // Session temp directory, `/dev/null`, and explicitly granted RW paths.
    if (policy.tmp_dir.len > 0) {
        try appendPathRule(gpa, &out, "allow file-read* file-write*", "subpath", policy.tmp_dir);
    }
    try appendPathRule(gpa, &out, "allow file-read* file-write*", "literal", "/dev/null");
    for (policy.fs_rw) |rw_path| {
        if (rw_path.len == 0) continue;
        try appendPathRule(gpa, &out, "allow file-read* file-write*", "subpath", rw_path);
    }

    const host_home = sandbox.resolveHomeDir(policy, policy.source_env);
    if (policy.toolchain_cache_rw) {
        if (host_home) |home| {
            const zig_cache = try sandbox.joinPathAlloc(gpa, home, ".cache/zig");
            defer gpa.free(zig_cache);
            try appendPathRule(gpa, &out, "allow file-read* file-write*", "subpath", zig_cache);
        }
    }

    // Explicit control-plane write denies (must follow workspace RW allow).
    if (policy.cwd.len > 0) {
        const tau_dir = try sandbox.joinPathAlloc(gpa, policy.cwd, ".tau");
        defer gpa.free(tau_dir);
        const git_hooks = try sandbox.joinPathAlloc(gpa, policy.cwd, ".git/hooks");
        defer gpa.free(git_hooks);
        const git_config = try sandbox.joinPathAlloc(gpa, policy.cwd, ".git/config");
        defer gpa.free(git_config);

        try appendPathRule(gpa, &out, "deny file-write*", "subpath", tau_dir);
        try appendPathRule(gpa, &out, "deny file-write*", "subpath", git_hooks);
        try appendPathRule(gpa, &out, "deny file-write*", "literal", git_config);
    }

    // Explicit secret & daemon control-plane denies.
    if (host_home) |home| {
        const secret_subs = [_][]const u8{ ".ssh", ".aws", ".gnupg" };
        for (secret_subs) |sub| {
            const secret_path = try sandbox.joinPathAlloc(gpa, home, sub);
            defer gpa.free(secret_path);
            try appendPathRule(gpa, &out, "deny file-read* file-write*", "subpath", secret_path);
        }
    }
    try out.appendSlice(
        gpa,
        "(deny file-read* file-write* (regex #\"^/Users/[^/]+/\\.(ssh|aws|gnupg)(/|$)\"))\n",
    );

    if (policy.daemon_socket_path) |sock| {
        if (sock.len > 0) {
            try appendPathRule(gpa, &out, "deny file-read* file-write*", "literal", sock);
        }
    }
    if (policy.store_dir) |store| {
        if (store.len > 0) {
            try appendPathRule(gpa, &out, "deny file-read* file-write*", "subpath", store);
        }
    }

    // Network policy.
    if (policy.net_allow) {
        try out.appendSlice(gpa, "(allow network*)\n");
    } else {
        try out.appendSlice(gpa, "(deny network*)\n");
    }

    return out.toOwnedSlice(gpa);
}

fn appendPathRule(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    action: []const u8,
    matcher: []const u8,
    path: []const u8,
) Allocator.Error!void {
    try out.print(gpa, "({s} ({s} \"", .{ action, matcher });
    for (path) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n', '\r', 0 => {},
            else => try out.append(gpa, ch),
        }
    }
    try out.appendSlice(gpa, "\"))\n");
}

/// Runs `/bin/sh -c <cmd>` on macOS via `/usr/bin/sandbox-exec` (or directly
/// when `policy.profile == .off`) with sanitized environment and bounded I/O.
pub fn runShell(
    gpa: Allocator,
    io: std.Io,
    policy: sandbox.SandboxPolicy,
    cmd: []const u8,
    timeout_ms: u64,
    max_output_bytes: usize,
) sandbox.Error!sandbox.SandboxResult {
    if (comptime builtin.os.tag != .macos) return error.SpawnFailed;

    // Pre-validate working directory before spawning.
    if (policy.cwd.len > 0) {
        if (std.Io.Dir.cwd().openDir(io, policy.cwd, .{})) |dir_handle| {
            dir_handle.close(io);
        } else |err| {
            log.warn("invalid sandbox cwd '{s}': {t}", .{ policy.cwd, err });
            return error.InvalidCwd;
        }
    }

    // Ensure per-session temp and cache directories exist.
    if (policy.tmp_dir.len > 0) {
        ensureTmpDirs(gpa, io, policy.tmp_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    var env_map = try sandbox.buildSanitizedEnv(gpa, policy.source_env, policy);
    defer env_map.deinit();

    const maybe_profile: ?[]u8 = if (policy.profile == .off)
        null
    else
        try generateSeatbeltProfileAlloc(gpa, policy);
    defer if (maybe_profile) |p| gpa.free(p);

    const sandbox_argv = [_][]const u8{
        "/usr/bin/sandbox-exec",
        "-p",
        maybe_profile orelse "",
        "/bin/sh",
        "-c",
        cmd,
    };
    const plain_argv = [_][]const u8{ "/bin/sh", "-c", cmd };
    const argv: []const []const u8 = if (maybe_profile != null) &sandbox_argv else &plain_argv;

    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (policy.cwd.len > 0) .{ .path = policy.cwd } else .inherit,
        .environ_map = &env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| {
        log.warn("macos sandbox spawn failed: {t}", .{err});
        return error.SpawnFailed;
    };
    const child_pgid = child.id;
    defer {
        killProcessGroup(child_pgid);
        child.kill(io);
    }

    const eff_timeout_ms: i64 = @intCast(@min(@max(timeout_ms, 50), 300_000));
    const timeout: std.Io.Timeout = .{
        .duration = .{ .raw = .fromMilliseconds(eff_timeout_ms), .clock = .awake },
    };

    var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
    var mr: std.Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const stdout_r = mr.reader(0);
    const stderr_r = mr.reader(1);
    var timed_out = false;
    var truncated = false;

    while (mr.fill(256, timeout)) |_| {
        if (stdout_r.buffered().len + stderr_r.buffered().len > max_output_bytes) {
            truncated = true;
            killProcessGroup(child_pgid);
            break;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => {
            timed_out = true;
            killProcessGroup(child_pgid);
        },
        else => {},
    }

    const stdout_slice = mr.toOwnedSlice(0) catch return error.OutOfMemory;
    defer gpa.free(stdout_slice);
    const stderr_slice = mr.toOwnedSlice(1) catch return error.OutOfMemory;
    defer gpa.free(stderr_slice);

    const exit_code: i32 = if (timed_out)
        124
    else if (truncated)
        1
    else blk: {
        const term = child.wait(io) catch break :blk 1;
        break :blk switch (term) {
            .exited => |c| @intCast(c),
            .signal => |s| 128 + @as(i32, @intCast(@backingInt(s))),
            .stopped => 128,
            .unknown => 1,
        };
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (timed_out) {
        try out.print(gpa, "error: command timed out after {d} ms\n", .{eff_timeout_ms});
    } else {
        const s_len = @min(stdout_slice.len, max_output_bytes);
        if (s_len > 0) try out.appendSlice(gpa, stdout_slice[0..s_len]);
        if (stderr_slice.len > 0 and out.items.len < max_output_bytes) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                try out.append(gpa, '\n');
            }
            const rem = max_output_bytes - out.items.len;
            const prefix = "[stderr]\n";
            if (rem > prefix.len) {
                try out.appendSlice(gpa, prefix);
                const e_rem = rem - prefix.len;
                try out.appendSlice(gpa, stderr_slice[0..@min(stderr_slice.len, e_rem)]);
            }
        }
        if (truncated) {
            try out.appendSlice(gpa, "\n... (truncated at output limit)\n");
        }
    }

    const blocked = try sandbox.maybeAnnotateOutput(gpa, policy.profile, exit_code, &out);
    return .{
        .output = try out.toOwnedSlice(gpa),
        .exit_code = exit_code,
        .timed_out = timed_out,
        .truncated = truncated,
        .sandbox_blocked = blocked,
        .enforcement = .{
            .seatbelt_active = maybe_profile != null,
        },
    };
}

fn ensureTmpDirs(gpa: Allocator, io: std.Io, tmp_dir: []const u8) Allocator.Error!void {
    const subdirs = [_][]const u8{ "", "zig-cache", "cache" };
    for (subdirs) |sub| {
        const path = if (sub.len == 0)
            try gpa.dupe(u8, tmp_dir)
        else
            try sandbox.joinPathAlloc(gpa, tmp_dir, sub);
        defer gpa.free(path);
        std.Io.Dir.cwd().createDirPath(io, path) catch |err| {
            log.warn("could not create sandbox tmp dir '{s}': {t}", .{ path, err });
        };
    }
}

fn killProcessGroup(maybe_pid: ?std.process.Child.Id) void {
    if (comptime builtin.os.tag != .macos) return;
    const pid = maybe_pid orelse return;
    if (pid <= 0) return;
    std.posix.kill(-pid, .KILL) catch |err| {
        log.debug("killpg({d}) returned {t}", .{ pid, err });
    };
}

test "generateSeatbeltProfileAlloc encodes workspace, control-plane denies, secrets, and network" {
    const gpa = std.testing.allocator;
    const policy: sandbox.SandboxPolicy = .{
        .profile = .workspace,
        .cwd = "/Users/dev/my \"repo\"",
        .tmp_dir = "/tmp/tau-sb-mac1",
        .fs_ro = &.{"/Users/dev/toolchains"},
        .fs_rw = &.{"/Users/dev/out\\dir"},
        .net_allow = false,
        .daemon_socket_path = "/tmp/taud.sock",
        .store_dir = "/Users/dev/.local/share/tau",
        .home_dir = "/Users/dev",
    };

    const sbpl = try generateSeatbeltProfileAlloc(gpa, policy);
    defer gpa.free(sbpl);

    try std.testing.expect(std.mem.find(u8, sbpl, "(version 1)\n(deny default)") != null);
    // Escaped workspace RW rule.
    try std.testing.expect(std.mem.find(u8, sbpl, "(allow file-read* file-write* (subpath \"/Users/dev/my \\\"repo\\\"\"))") != null);
    // Escaped fs_rw backslash.
    try std.testing.expect(std.mem.find(u8, sbpl, "(allow file-read* file-write* (subpath \"/Users/dev/out\\\\dir\"))") != null);
    // Control-plane write denies appear AFTER workspace allow.
    const allow_pos = std.mem.find(u8, sbpl, "(allow file-read* file-write* (subpath \"/Users/dev/my \\\"repo\\\"\"))").?;
    const tau_deny_pos = std.mem.find(u8, sbpl, "(deny file-write* (subpath \"/Users/dev/my \\\"repo\\\"/.tau\"))").?;
    const hooks_deny_pos = std.mem.find(u8, sbpl, "(deny file-write* (subpath \"/Users/dev/my \\\"repo\\\"/.git/hooks\"))").?;
    const cfg_deny_pos = std.mem.find(u8, sbpl, "(deny file-write* (literal \"/Users/dev/my \\\"repo\\\"/.git/config\"))").?;
    try std.testing.expect(tau_deny_pos > allow_pos);
    try std.testing.expect(hooks_deny_pos > allow_pos);
    try std.testing.expect(cfg_deny_pos > allow_pos);

    // Secrets, daemon socket, store dir, and network denied.
    try std.testing.expect(std.mem.find(u8, sbpl, "(deny file-read* file-write* (subpath \"/Users/dev/.ssh\"))") != null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(deny file-read* file-write* (subpath \"/Users/dev/.aws\"))") != null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(deny file-read* file-write* (subpath \"/Users/dev/.gnupg\"))") != null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(deny file-read* file-write* (literal \"/tmp/taud.sock\"))") != null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(deny file-read* file-write* (subpath \"/Users/dev/.local/share/tau\"))") != null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(deny network*)") != null);
}

test "generateSeatbeltProfileAlloc differentiates strict vs net_allow" {
    const gpa = std.testing.allocator;
    const strict_pol: sandbox.SandboxPolicy = .{
        .profile = .strict,
        .cwd = "/Users/dev/project",
        .tmp_dir = "/tmp/tau-sb-strict",
        .net_allow = true,
    };

    const sbpl = try generateSeatbeltProfileAlloc(gpa, strict_pol);
    defer gpa.free(sbpl);

    // Strict mode grants only RO on cwd, RW on tmp_dir, and allows network when requested.
    try std.testing.expect(std.mem.find(u8, sbpl, "(allow file-read* (subpath \"/Users/dev/project\"))") != null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(allow file-read* file-write* (subpath \"/Users/dev/project\"))") == null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(allow file-read* file-write* (subpath \"/tmp/tau-sb-strict\"))") != null);
    try std.testing.expect(std.mem.find(u8, sbpl, "(allow network*)") != null);
}
