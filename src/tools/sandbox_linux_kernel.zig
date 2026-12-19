//! Linux kernel sandbox primitives executed in the forked child prior to `execve`.
//!
//! Pure Zig syscalls (zero libc, zero root, zero heap allocations):
//! 1. User + Mount (+ optional Net) namespaces with bind-RO control-plane mounts
//! 2. Landlock LSM (ABI v1..v6 FS + ABI v4+ TCP net + ABI v6+ IPC/signal scope)
//! 3. Clamped `RLIMIT_FSIZE` and `RLIMIT_CPU` resource limits

const std = @import("std");
const builtin = @import("builtin");
const sandbox = @import("sandbox.zig");

const linux = std.os.linux;

/// Pre-allocated child execution plan passed across `fork()` (read-only in child).
pub const ChildPlan = struct {
    /// Active sandbox profile.
    profile: sandbox.SandboxProfile,
    /// Whether network access is permitted.
    net_allow: bool,
    /// File size cap (`RLIMIT_FSIZE`, bytes).
    max_fsize_bytes: u64,
    /// CPU time cap (`RLIMIT_CPU`, seconds).
    max_cpu_sec: u64,
    /// NUL-terminated shell command string.
    cmd_z: [*:0]const u8,
    /// Optional NUL-terminated working directory.
    cwd_z: ?[*:0]const u8,
    /// Null-terminated POSIX `envp` block built from `buildSanitizedEnv`.
    envp: [*:null]const ?[*:0]const u8,
    /// Control-plane paths (`.tau`, `.git/hooks`, `.git/config`) locked RO via bind-mount.
    control_plane_paths: []const [*:0]const u8,
    /// Paths granted read-write access under Landlock.
    rw_paths: []const [*:0]const u8,
    /// Paths granted read-only + exec access under Landlock.
    ro_paths: []const [*:0]const u8,
    /// Real UID captured prior to `unshare(CLONE_NEWUSER)`.
    uid: linux.uid_t,
    /// Real GID captured prior to `unshare(CLONE_NEWUSER)`.
    gid: linux.gid_t,
};

/// Fixed-size binary report written over the CLOEXEC status pipe right before `execve`.
pub const ChildReport = extern struct {
    /// Non-zero when `CLONE_NEWUSER | CLONE_NEWNS` succeeded.
    user_ns_active: u8 = 0,
    /// Non-zero when all existing control-plane paths were bind-mounted RO.
    mount_ro_active: u8 = 0,
    /// Non-zero when `CLONE_NEWNET` isolated the network stack.
    net_ns_active: u8 = 0,
    /// Graceful degradation code (`0`=none, `1`=unshare, `2`=landlock, `3`=both).
    degraded_code: u8 = 0,
    /// Active Landlock ABI version (`0` if unavailable or profile `.off`).
    landlock_abi: u32 = 0,
};

const ll_create_ruleset_version: u32 = 1 << 0;
const ll_rule_path_beneath: u32 = 1;

const fs_execute: u64 = 1 << 0;
const fs_write_file: u64 = 1 << 1;
const fs_read_file: u64 = 1 << 2;
const fs_read_dir: u64 = 1 << 3;
const fs_remove_dir: u64 = 1 << 4;
const fs_remove_file: u64 = 1 << 5;
const fs_make_char: u64 = 1 << 6;
const fs_make_dir: u64 = 1 << 7;
const fs_make_reg: u64 = 1 << 8;
const fs_make_sock: u64 = 1 << 9;
const fs_make_fifo: u64 = 1 << 10;
const fs_make_block: u64 = 1 << 11;
const fs_make_sym: u64 = 1 << 12;
const fs_refer: u64 = 1 << 13;
const fs_truncate: u64 = 1 << 14;
const fs_ioctl_dev: u64 = 1 << 15;

const fs_abi_v1: u64 = fs_execute | fs_write_file | fs_read_file | fs_read_dir |
    fs_remove_dir | fs_remove_file | fs_make_char | fs_make_dir | fs_make_reg |
    fs_make_sock | fs_make_fifo | fs_make_block | fs_make_sym;
const fs_file_only_mask: u64 = fs_execute | fs_write_file | fs_read_file | fs_truncate | fs_ioctl_dev;
const fs_ro_dir_mask: u64 = fs_read_file | fs_read_dir | fs_execute;
const fs_ro_file_mask: u64 = fs_read_file | fs_execute;

const net_bind_tcp: u64 = 1 << 0;
const net_connect_tcp: u64 = 1 << 1;
const scope_abstract_unix: u64 = 1 << 0;
const scope_signal: u64 = 1 << 1;

const RulesetAttr = extern struct {
    handled_access_fs: u64,
    handled_access_net: u64,
    scoped: u64,
};

const PathBeneathAttr = extern struct {
    allowed_access: u64 align(1),
    parent_fd: i32 align(1),
};

const MountAttr = extern struct {
    attr_set: u64,
    attr_clr: u64,
    propagation: u64,
    userns_fd: u64,
};

comptime {
    if (builtin.os.tag == .linux) {
        std.debug.assert(@sizeOf(PathBeneathAttr) == 12);
        std.debug.assert(@sizeOf(MountAttr) == 32);
        std.debug.assert(@sizeOf(ChildReport) == 8);
    }
}

/// Applies all Linux kernel sandbox layers inside the child in strict order:
/// UserNS + bind-RO control-plane mounts -> Landlock LSM -> rlimits.
pub fn applyAll(plan: ChildPlan, report: *ChildReport) void {
    if (comptime builtin.os.tag != .linux) return;
    applyNamespacesAndMounts(plan, report);
    applyLandlock(plan, report);
    applyResourceLimits(plan);
}

/// Maps a compact `ChildReport.degraded_code` to a static diagnostic string.
pub fn degradedReason(code: u8) ?[]const u8 {
    return switch (code) {
        1 => "unshare_eperm",
        2 => "landlock_unavailable",
        3 => "unshare_and_landlock_unavailable",
        else => null,
    };
}

fn applyNamespacesAndMounts(plan: ChildPlan, report: *ChildReport) void {
    var net_unshared = false;
    const base_flags: usize = linux.CLONE.NEWUSER | linux.CLONE.NEWNS;
    var unshare_ok = false;

    if (!plan.net_allow) {
        const rc = linux.unshare(base_flags | linux.CLONE.NEWNET);
        if (linux.errno(rc) == .SUCCESS) {
            unshare_ok = true;
            net_unshared = true;
        }
    }
    if (!unshare_ok) {
        const rc = linux.unshare(base_flags);
        if (linux.errno(rc) == .SUCCESS) {
            unshare_ok = true;
        }
    }
    if (!unshare_ok) {
        report.degraded_code = 1;
        return;
    }

    report.user_ns_active = 1;
    if (net_unshared) report.net_ns_active = 1;

    _ = writeProcFile("/proc/self/setgroups", "deny");
    var map_buf: [64]u8 = undefined;
    if (std.mem.print(&map_buf, "{d} {d} 1\n", .{ plan.uid, plan.uid })) |s| {
        _ = writeProcFile("/proc/self/uid_map", s);
    } else |_| {
        return;
    }
    if (std.mem.print(&map_buf, "{d} {d} 1\n", .{ plan.gid, plan.gid })) |s| {
        _ = writeProcFile("/proc/self/gid_map", s);
    } else |_| {
        return;
    }

    // Prevent mount events from propagating outside the child mount namespace.
    _ = linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0);

    // Lock control-plane paths (`.tau`, `.git/hooks`, `.git/config`) read-only.
    var all_locked = true;
    for (plan.control_plane_paths) |path_z| {
        if (!pathExists(path_z)) continue;
        if (!bindMountReadOnly(path_z)) {
            all_locked = false;
        }
    }
    if (all_locked) report.mount_ro_active = 1;
}

fn bindMountReadOnly(path_z: [*:0]const u8) bool {
    const bind_rc = linux.mount(path_z, path_z, null, linux.MS.BIND, 0);
    if (linux.errno(bind_rc) != .SUCCESS) return false;

    // Preferred on Linux >= 5.12: `mount_setattr` toggles RDONLY without
    // disturbing locked parent mount flags (`nosuid`, `nodev`, `relatime`).
    var attr: MountAttr = .{
        .attr_set = 1, // MOUNT_ATTR_RDONLY
        .attr_clr = 0,
        .propagation = 0,
        .userns_fd = 0,
    };
    const sa_rc = mountSetAttr(linux.AT.FDCWD, path_z, 0, &attr, @sizeOf(MountAttr));
    if (linux.errno(sa_rc) == .SUCCESS) return true;

    // Fallback for kernels < 5.12 without `mount_setattr`.
    const ro_flags: u32 = linux.MS.BIND | linux.MS.REMOUNT | linux.MS.RDONLY;
    if (linux.errno(linux.mount(null, path_z, null, ro_flags, 0)) == .SUCCESS) {
        return true;
    }
    const safe_flags = ro_flags | linux.MS.NOSUID | linux.MS.NODEV | linux.MS.NOEXEC | linux.MS.RELATIME;
    return linux.errno(linux.mount(null, path_z, null, safe_flags, 0)) == .SUCCESS;
}

fn applyLandlock(plan: ChildPlan, report: *ChildReport) void {
    const abi_rc = landlockCreateRuleset(null, 0, ll_create_ruleset_version);
    if (linux.errno(abi_rc) != .SUCCESS or abi_rc == 0) {
        report.degraded_code = if (report.degraded_code == 1) 3 else 2;
        return;
    }
    const abi: u32 = @intCast(@min(abi_rc, 64));

    var handled_fs: u64 = fs_abi_v1;
    if (abi >= 2) handled_fs |= fs_refer;
    if (abi >= 3) handled_fs |= fs_truncate;
    if (abi >= 5) handled_fs |= fs_ioctl_dev;

    const handled_net: u64 = if (abi >= 4 and !plan.net_allow)
        (net_bind_tcp | net_connect_tcp)
    else
        0;
    const scoped: u64 = if (abi >= 6)
        (scope_abstract_unix | scope_signal)
    else
        0;

    const attr_size: usize = if (abi < 4) 8 else if (abi < 6) 16 else 24;
    var attr: RulesetAttr = .{
        .handled_access_fs = handled_fs,
        .handled_access_net = handled_net,
        .scoped = scoped,
    };

    const rs_rc = landlockCreateRuleset(&attr, attr_size, 0);
    if (linux.errno(rs_rc) != .SUCCESS) {
        report.degraded_code = if (report.degraded_code == 1) 3 else 2;
        return;
    }
    const ruleset_fd: linux.fd_t = @intCast(rs_rc);
    defer _ = linux.close(ruleset_fd);

    for (plan.rw_paths) |p| {
        addLandlockPathRule(ruleset_fd, p, handled_fs, handled_fs & fs_file_only_mask);
    }
    for (plan.ro_paths) |p| {
        addLandlockPathRule(ruleset_fd, p, handled_fs & fs_ro_dir_mask, handled_fs & fs_ro_file_mask);
    }

    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) {
        return;
    }
    if (linux.errno(landlockRestrictSelf(ruleset_fd, 0)) == .SUCCESS) {
        report.landlock_abi = abi;
    }
}

fn addLandlockPathRule(
    ruleset_fd: linux.fd_t,
    path_z: [*:0]const u8,
    dir_access: u64,
    file_access: u64,
) void {
    const fd_rc = linux.open(path_z, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var stx: linux.Statx = std.mem.zeroes(linux.Statx);
    const st_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stx);
    const is_dir = (linux.errno(st_rc) == .SUCCESS) and
        ((@as(u32, stx.mode) & linux.S.IFMT) == linux.S.IFDIR);

    const access = if (is_dir) dir_access else file_access;
    if (access == 0) return;

    const rule: PathBeneathAttr = .{
        .allowed_access = access,
        .parent_fd = fd,
    };
    _ = landlockAddRule(ruleset_fd, ll_rule_path_beneath, &rule, 0);
}

/// Applies `RLIMIT_FSIZE` and `RLIMIT_CPU` clamped to the current hard limits.
///
/// Note on `RLIMIT_NPROC`: on Linux, `RLIMIT_NPROC` counts all threads and
/// processes owned by the real UID across the entire host (not per-sandbox).
/// Lowering it to 64 breaks `/bin/sh` with `EAGAIN` on hosts where the user
/// already runs >64 threads. Runaway forks are instead bounded by
/// `setpgid(0, 0)` + timeout + `kill(-pgid, SIGKILL)`.
fn applyResourceLimits(plan: ChildPlan) void {
    if (plan.max_fsize_bytes > 0) {
        setClampedLimit(.FSIZE, plan.max_fsize_bytes);
    }
    if (plan.max_cpu_sec > 0) {
        setClampedLimit(.CPU, plan.max_cpu_sec);
    }
}

fn setClampedLimit(resource: linux.rlimit_resource, desired: u64) void {
    var cur: linux.rlimit = .{ .cur = 0, .max = 0 };
    if (linux.errno(linux.getrlimit(resource, &cur)) != .SUCCESS) return;
    const limit: linux.rlim_t = @min(@as(linux.rlim_t, @intCast(desired)), cur.max);
    const next: linux.rlimit = .{ .cur = limit, .max = limit };
    _ = linux.setrlimit(resource, &next);
}

fn pathExists(path_z: [*:0]const u8) bool {
    const rc = linux.open(path_z, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    _ = linux.close(@intCast(rc));
    return true;
}

fn writeProcFile(path_z: [*:0]const u8, contents: []const u8) bool {
    const fd_rc = linux.open(path_z, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return false;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    const wrc = linux.write(fd, contents.ptr, contents.len);
    return linux.errno(wrc) == .SUCCESS;
}

fn landlockCreateRuleset(attr: ?*const RulesetAttr, size: usize, flags: u32) usize {
    return linux.syscall3(.landlock_create_ruleset, @intFromPtr(attr), size, flags);
}

fn landlockAddRule(ruleset_fd: linux.fd_t, rule_type: u32, rule_attr: *const anyopaque, flags: u32) usize {
    return linux.syscall4(
        .landlock_add_rule,
        @as(u32, @bitCast(ruleset_fd)),
        rule_type,
        @intFromPtr(rule_attr),
        flags,
    );
}

fn landlockRestrictSelf(ruleset_fd: linux.fd_t, flags: u32) usize {
    return linux.syscall2(.landlock_restrict_self, @as(u32, @bitCast(ruleset_fd)), flags);
}

fn mountSetAttr(
    dirfd: linux.fd_t,
    path: [*:0]const u8,
    flags: u32,
    attr: *const MountAttr,
    size: usize,
) usize {
    return linux.syscall5(
        .mount_setattr,
        @as(u32, @bitCast(dirfd)),
        @intFromPtr(path),
        flags,
        @intFromPtr(attr),
        size,
    );
}
