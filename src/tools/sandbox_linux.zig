//! Linux kernel-first shell sandbox process runner (pure Zig syscalls, zero libc).
//!
//! Coordinates pre-fork plan preparation, `pipe2`/`fork`/`setpgid`/`PR_SET_PDEATHSIG`,
//! delegates kernel enforcement (UserNS + bind-RO + Landlock + rlimits) to
//! `sandbox_linux_kernel.zig`, polls stdout/stderr/status with strict bounds and
//! timeout, and reaps the child after killing `-pgid` on timeout/truncation.

const std = @import("std");
const builtin = @import("builtin");
const sandbox = @import("sandbox.zig");
const kernel = @import("sandbox_linux_kernel.zig");

const log = std.log.scoped(.sandbox);
const Allocator = std.mem.Allocator;

/// Runs `/bin/sh -c <cmd>` inside the Linux kernel sandbox for `policy`.
///
/// Handles pipe setup, `fork`, process-group isolation, `PR_SET_PDEATHSIG`,
/// resource limits, UserNS + bind-RO control-plane mounts, Landlock LSM,
/// bounded stdout/stderr capture with timeout, and `kill(-pgid, SIGKILL)` on
/// timeout so no orphan grandchildren survive.
pub fn runShell(
    gpa: Allocator,
    io: std.Io,
    policy: sandbox.SandboxPolicy,
    cmd: []const u8,
    timeout_ms: u64,
    max_output_bytes: usize,
) sandbox.Error!sandbox.SandboxResult {
    if (comptime builtin.os.tag != .linux) return error.SpawnFailed;
    return linux_impl.runShell(gpa, io, policy, cmd, timeout_ms, max_output_bytes);
}

const linux_impl = if (builtin.os.tag == .linux) struct {
    const linux = std.os.linux;

    const default_ro_paths = [_][*:0]const u8{
        "/usr",
        "/bin",
        "/sbin",
        "/lib",
        "/lib64",
        "/etc",
        "/dev/zero",
        "/dev/urandom",
        "/dev/random",
        "/proc/self",
    };

    fn runShell(
        gpa: Allocator,
        io: std.Io,
        policy: sandbox.SandboxPolicy,
        cmd: []const u8,
        timeout_ms: u64,
        max_output_bytes: usize,
    ) sandbox.Error!sandbox.SandboxResult {
        if (policy.cwd.len > 0) {
            if (std.Io.Dir.cwd().openDir(io, policy.cwd, .{})) |dir_handle| {
                dir_handle.close(io);
            } else |err| {
                log.warn("invalid sandbox cwd '{s}': {t}", .{ policy.cwd, err });
                return error.InvalidCwd;
            }
        }

        if (policy.tmp_dir.len > 0) {
            ensureTmpDirs(gpa, io, policy.tmp_dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
        }

        // Pre-allocate all child strings and environment BEFORE `fork()` so the
        // child never touches the allocator post-fork.
        var env_map = try sandbox.buildSanitizedEnv(gpa, policy.source_env, policy);
        defer env_map.deinit();
        const env_block = try env_map.createPosixBlock(gpa, .{});
        defer env_block.deinit(gpa);

        var prep_arena = std.heap.ArenaAllocator.init(gpa);
        defer prep_arena.deinit();
        const plan = try prepareChildPlan(prep_arena.allocator(), policy, cmd, env_block.slice.ptr);

        var stdout_pipe: [2]linux.fd_t = undefined;
        var stderr_pipe: [2]linux.fd_t = undefined;
        var status_pipe: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&stdout_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
            return error.PipeFailed;
        }
        errdefer closeFdPair(stdout_pipe);
        if (linux.errno(linux.pipe2(&stderr_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
            return error.PipeFailed;
        }
        errdefer closeFdPair(stderr_pipe);
        if (linux.errno(linux.pipe2(&status_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
            return error.PipeFailed;
        }
        errdefer closeFdPair(status_pipe);

        const fork_rc = linux.fork();
        if (linux.errno(fork_rc) != .SUCCESS) {
            return error.ForkFailed;
        }
        if (fork_rc == 0) {
            childExec(plan, stdout_pipe, stderr_pipe, status_pipe);
        }

        // Parent path: close child write ends immediately.
        const child_pid: linux.pid_t = @intCast(fork_rc);
        _ = linux.close(stdout_pipe[1]);
        _ = linux.close(stderr_pipe[1]);
        _ = linux.close(status_pipe[1]);
        // Race-avoidance: also put child in its own process group from parent.
        _ = linux.setpgid(child_pid, child_pid);

        return collectChildOutput(
            gpa,
            io,
            child_pid,
            policy.profile,
            stdout_pipe[0],
            stderr_pipe[0],
            status_pipe[0],
            timeout_ms,
            max_output_bytes,
        );
    }

    fn prepareChildPlan(
        arena: Allocator,
        policy: sandbox.SandboxPolicy,
        cmd: []const u8,
        envp: [*:null]const ?[*:0]const u8,
    ) Allocator.Error!kernel.ChildPlan {
        const cmd_z = try arena.dupeSentinel(u8, cmd, 0);
        const cwd_z: ?[*:0]const u8 = if (policy.cwd.len > 0)
            (try arena.dupeSentinel(u8, policy.cwd, 0)).ptr
        else
            null;

        var cp_list: std.ArrayList([*:0]const u8) = .empty;
        errdefer cp_list.deinit(arena);
        if (policy.cwd.len > 0) {
            const rels = [_][]const u8{ ".tau", ".git/hooks", ".git/config" };
            for (rels) |rel| {
                const joined = try sandbox.joinPathAlloc(arena, policy.cwd, rel);
                const z = try arena.dupeSentinel(u8, joined, 0);
                try cp_list.append(arena, z.ptr);
            }
        }

        var rw_list: std.ArrayList([*:0]const u8) = .empty;
        errdefer rw_list.deinit(arena);
        if (policy.profile == .workspace and policy.cwd.len > 0) {
            try rw_list.append(arena, (try arena.dupeSentinel(u8, policy.cwd, 0)).ptr);
        }
        if (policy.tmp_dir.len > 0) {
            try rw_list.append(arena, (try arena.dupeSentinel(u8, policy.tmp_dir, 0)).ptr);
        }
        try rw_list.append(arena, "/dev/null");
        for (policy.fs_rw) |p| {
            if (p.len > 0) try rw_list.append(arena, (try arena.dupeSentinel(u8, p, 0)).ptr);
        }
        if (policy.toolchain_cache_rw) {
            if (sandbox.resolveHomeDir(policy, policy.source_env)) |home| {
                const zig_cache = try sandbox.joinPathAlloc(arena, home, ".cache/zig");
                try rw_list.append(arena, (try arena.dupeSentinel(u8, zig_cache, 0)).ptr);
            }
        }

        var ro_list: std.ArrayList([*:0]const u8) = .empty;
        errdefer ro_list.deinit(arena);
        if (policy.profile == .strict and policy.cwd.len > 0) {
            try ro_list.append(arena, (try arena.dupeSentinel(u8, policy.cwd, 0)).ptr);
        }
        for (default_ro_paths) |p| {
            try ro_list.append(arena, p);
        }
        for (policy.fs_ro) |p| {
            if (p.len > 0) try ro_list.append(arena, (try arena.dupeSentinel(u8, p, 0)).ptr);
        }

        return .{
            .profile = policy.profile,
            .net_allow = policy.net_allow,
            .max_fsize_bytes = policy.max_fsize_bytes,
            .max_cpu_sec = policy.max_cpu_sec,
            .cmd_z = cmd_z.ptr,
            .cwd_z = cwd_z,
            .envp = envp,
            .control_plane_paths = cp_list.items,
            .rw_paths = rw_list.items,
            .ro_paths = ro_list.items,
            .uid = linux.getuid(),
            .gid = linux.getgid(),
        };
    }

    fn childExec(
        plan: kernel.ChildPlan,
        stdout_pipe: [2]linux.fd_t,
        stderr_pipe: [2]linux.fd_t,
        status_pipe: [2]linux.fd_t,
    ) noreturn {
        _ = linux.close(stdout_pipe[0]);
        _ = linux.close(stderr_pipe[0]);
        _ = linux.close(status_pipe[0]);

        // Process group leader + die with parent.
        _ = linux.setpgid(0, 0);
        _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);

        // Wire stdio: stdin <- /dev/null, stdout/stderr -> pipes.
        const devnull_rc = linux.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(devnull_rc) == .SUCCESS) {
            const devnull: linux.fd_t = @intCast(devnull_rc);
            _ = linux.dup2(devnull, 0);
            if (devnull > 2) _ = linux.close(devnull);
        }
        _ = linux.dup2(stdout_pipe[1], 1);
        _ = linux.dup2(stderr_pipe[1], 2);
        if (stdout_pipe[1] > 2) _ = linux.close(stdout_pipe[1]);
        if (stderr_pipe[1] > 2) _ = linux.close(stderr_pipe[1]);

        if (plan.cwd_z) |cwd_z| {
            if (linux.errno(linux.chdir(cwd_z)) != .SUCCESS) {
                linux.exit_group(126);
            }
        }

        var report: kernel.ChildReport = .{};
        if (plan.profile != .off) {
            kernel.applyAll(plan, &report);
        }

        const report_bytes = std.mem.asBytes(&report);
        _ = linux.write(status_pipe[1], report_bytes.ptr, report_bytes.len);

        const sh_path: [*:0]const u8 = "/bin/sh";
        const arg_c: [*:0]const u8 = "-c";
        const argv = [_:null]?[*:0]const u8{ sh_path, arg_c, plan.cmd_z };
        _ = linux.execve(sh_path, &argv, plan.envp);
        linux.exit_group(127);
    }

    fn collectChildOutput(
        gpa: Allocator,
        io: std.Io,
        child_pid: linux.pid_t,
        profile: sandbox.SandboxProfile,
        stdout_fd_init: linux.fd_t,
        stderr_fd_init: linux.fd_t,
        status_fd_init: linux.fd_t,
        timeout_ms: u64,
        max_output_bytes: usize,
    ) sandbox.Error!sandbox.SandboxResult {
        var fds = [3]linux.fd_t{ stdout_fd_init, stderr_fd_init, status_fd_init };
        defer {
            for (fds) |fd| {
                if (fd >= 0) _ = linux.close(fd);
            }
        }

        var stdout_buf: std.ArrayList(u8) = .empty;
        defer stdout_buf.deinit(gpa);
        var stderr_buf: std.ArrayList(u8) = .empty;
        defer stderr_buf.deinit(gpa);

        var status_raw: [@sizeOf(kernel.ChildReport)]u8 = @splat(0);
        var status_len: usize = 0;

        const eff_timeout_ms: i64 = @intCast(@min(@max(timeout_ms, 50), 300_000));
        const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
        const deadline_ns = start_ns + @as(i96, eff_timeout_ms) * std.time.ns_per_ms;

        var timed_out = false;
        var truncated = false;
        var scratch: [4096]u8 = undefined;

        while (fds[0] >= 0 or fds[1] >= 0 or fds[2] >= 0) {
            const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
            const rem_ns = deadline_ns - now_ns;
            if (rem_ns <= 0) {
                timed_out = true;
                killProcessGroup(child_pid);
                break;
            }
            const rem_ms: i32 = @intCast(@min(@max(@divTrunc(rem_ns, std.time.ns_per_ms), 1), 500));

            var pfds: [3]linux.pollfd = undefined;
            var map_idx: [3]usize = undefined;
            var nfds: usize = 0;
            for (fds, 0..) |fd, i| {
                if (fd >= 0) {
                    pfds[nfds] = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
                    map_idx[nfds] = i;
                    nfds += 1;
                }
            }

            const prc = linux.poll(&pfds, nfds, rem_ms);
            const perr = linux.errno(prc);
            if (perr == .INTR) continue;
            if (perr != .SUCCESS) break;
            if (prc == 0) continue;

            for (0..nfds) |slot| {
                const idx = map_idx[slot];
                const rev = pfds[slot].revents;
                if (rev == 0) continue;

                if ((rev & linux.POLL.IN) != 0) {
                    const rrc = linux.read(fds[idx], &scratch, scratch.len);
                    const rerr = linux.errno(rrc);
                    if (rerr == .INTR) continue;
                    if (rerr != .SUCCESS or rrc == 0) {
                        _ = linux.close(fds[idx]);
                        fds[idx] = -1;
                        continue;
                    }
                    const chunk = scratch[0..rrc];
                    if (idx == 2) {
                        const copy_n = @min(chunk.len, status_raw.len - status_len);
                        @memcpy(status_raw[status_len .. status_len + copy_n], chunk[0..copy_n]);
                        status_len += copy_n;
                    } else {
                        const target = if (idx == 0) &stdout_buf else &stderr_buf;
                        try target.appendSlice(gpa, chunk);
                        if (stdout_buf.items.len + stderr_buf.items.len > max_output_bytes) {
                            truncated = true;
                            killProcessGroup(child_pid);
                            break;
                        }
                    }
                } else if ((rev & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0) {
                    _ = linux.close(fds[idx]);
                    fds[idx] = -1;
                }
            }
            if (truncated) break;
        }

        // Reap child cleanly so zero zombies ever remain.
        if (timed_out or truncated) killProcessGroup(child_pid);
        var wait_status: i32 = 0;
        while (true) {
            const wrc = linux.waitpid(child_pid, &wait_status, 0);
            if (linux.errno(wrc) == .INTR) continue;
            break;
        }
        if (timed_out or truncated) killProcessGroup(child_pid);

        const status_u32: u32 = @bitCast(wait_status);
        const exit_code: i32 = if (timed_out)
            124
        else if (truncated)
            1
        else if (linux.W.IFEXITED(status_u32))
            @intCast(linux.W.EXITSTATUS(status_u32))
        else if (linux.W.IFSIGNALED(status_u32))
            128 + @as(i32, @intCast(@backingInt(linux.W.TERMSIG(status_u32))))
        else
            1;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        if (timed_out) {
            try out.print(gpa, "error: command timed out after {d} ms\n", .{eff_timeout_ms});
        } else {
            const s_len = @min(stdout_buf.items.len, max_output_bytes);
            if (s_len > 0) try out.appendSlice(gpa, stdout_buf.items[0..s_len]);
            if (stderr_buf.items.len > 0 and out.items.len < max_output_bytes) {
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                    try out.append(gpa, '\n');
                }
                const rem = max_output_bytes - out.items.len;
                const prefix = "[stderr]\n";
                if (rem > prefix.len) {
                    try out.appendSlice(gpa, prefix);
                    const e_rem = rem - prefix.len;
                    try out.appendSlice(gpa, stderr_buf.items[0..@min(stderr_buf.items.len, e_rem)]);
                }
            }
            if (truncated) {
                try out.appendSlice(gpa, "\n... (truncated at output limit)\n");
            }
        }

        const blocked = try sandbox.maybeAnnotateOutput(gpa, profile, exit_code, &out);
        const rep: kernel.ChildReport = if (status_len == @sizeOf(kernel.ChildReport))
            std.mem.bytesToValue(kernel.ChildReport, &status_raw)
        else
            .{};

        return .{
            .output = try out.toOwnedSlice(gpa),
            .exit_code = exit_code,
            .timed_out = timed_out,
            .truncated = truncated,
            .sandbox_blocked = blocked,
            .enforcement = .{
                .user_ns_active = rep.user_ns_active != 0,
                .mount_ro_active = rep.mount_ro_active != 0,
                .net_ns_active = rep.net_ns_active != 0,
                .landlock_abi = rep.landlock_abi,
                .degraded_reason = kernel.degradedReason(rep.degraded_code),
            },
        };
    }

    fn killProcessGroup(child_pid: linux.pid_t) void {
        if (child_pid <= 0) return;
        _ = linux.kill(-child_pid, .KILL);
        _ = linux.kill(child_pid, .KILL);
    }

    fn closeFdPair(pair: [2]linux.fd_t) void {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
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
} else struct {
    fn runShell(
        _: Allocator,
        _: std.Io,
        _: sandbox.SandboxPolicy,
        _: []const u8,
        _: u64,
        _: usize,
    ) sandbox.Error!sandbox.SandboxResult {
        return error.SpawnFailed;
    }
};

fn testWriteFile(io: std.Io, path: []const u8, body: []const u8) !void {
    var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    var buf: [512]u8 = undefined;
    var wr = f.writer(io, &buf);
    try wr.interface.writeAll(body);
    try wr.interface.flush();
}

test "Linux sandbox enforces off, workspace, strict, control-plane RO, env, and timeouts" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const base = "/tmp/tau-sandbox-linux-test";
    const cwd_dir = base ++ "/ws";
    const tmp_dir = base ++ "/tmp";
    const outside_dir = base ++ "/outside";

    std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        log.debug("pre-clean {s}: {t}", .{ base, err });
    };
    try std.Io.Dir.cwd().createDirPath(io, cwd_dir ++ "/.tau");
    try std.Io.Dir.cwd().createDirPath(io, cwd_dir ++ "/.git/hooks");
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    try std.Io.Dir.cwd().createDirPath(io, outside_dir);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch |err| {
        log.warn("cleanup {s} failed: {t}", .{ base, err });
    };

    try testWriteFile(io, cwd_dir ++ "/.git/config", "[core]\n\trepositoryformatversion = 0\n");
    try testWriteFile(io, cwd_dir ++ "/.tau/hooks.zon", ".{}\n");
    try testWriteFile(io, outside_dir ++ "/secret.txt", "TOP_SECRET_VALUE\n");

    // 1. Profile `.off`: runs cleanly and strips secrets from source_env.
    var src_env = std.process.Environ.Map.init(gpa);
    defer src_env.deinit();
    try src_env.put("OPENAI_API_KEY", "sk-must-not-leak");
    try src_env.put("ALLOW_ME", "visible-value");

    var r_off = try runShell(gpa, io, .{
        .profile = .off,
        .cwd = cwd_dir,
        .tmp_dir = tmp_dir,
        .env_allow = &.{"ALLOW_ME"},
        .source_env = &src_env,
    }, "echo hello; echo \"K=$OPENAI_API_KEY A=$ALLOW_ME Z=$ZIG_GLOBAL_CACHE_DIR\"", 5_000, 16 * 1024);
    defer r_off.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_off.exit_code);
    try std.testing.expect(std.mem.find(u8, r_off.output, "hello\n") != null);
    try std.testing.expect(std.mem.find(u8, r_off.output, "sk-must-not-leak") == null);
    try std.testing.expect(std.mem.find(u8, r_off.output, "A=visible-value") != null);
    try std.testing.expect(std.mem.find(u8, r_off.output, "Z=" ++ tmp_dir ++ "/zig-cache") != null);

    // 2. Profile `.workspace`: RW in cwd, `/dev/null` RW, `/dev/urandom` RO.
    var r_ws = try runShell(gpa, io, .{
        .profile = .workspace,
        .cwd = cwd_dir,
        .tmp_dir = tmp_dir,
    }, "echo ok > ok.txt && head -c 4 /dev/urandom > /dev/null && cat ok.txt", 5_000, 16 * 1024);
    defer r_ws.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_ws.exit_code);
    try std.testing.expectEqualStrings("ok\n", r_ws.output);
    try std.testing.expect(r_ws.enforcement.landlock_abi > 0 or r_ws.enforcement.degraded_reason != null);

    // 3. Control-plane paths (`.git/config`, `.tau/hooks.zon`) are RO when userns+mount is active.
    if (r_ws.enforcement.user_ns_active and r_ws.enforcement.mount_ro_active) {
        var r_git = try runShell(gpa, io, .{
            .profile = .workspace,
            .cwd = cwd_dir,
            .tmp_dir = tmp_dir,
        }, "echo pwned >> .git/config", 5_000, 16 * 1024);
        defer r_git.deinit(gpa);
        try std.testing.expect(r_git.exit_code != 0);
        try std.testing.expect(r_git.sandbox_blocked);

        var r_tau = try runShell(gpa, io, .{
            .profile = .workspace,
            .cwd = cwd_dir,
            .tmp_dir = tmp_dir,
        }, "echo pwned > .tau/hooks.zon", 5_000, 16 * 1024);
        defer r_tau.deinit(gpa);
        try std.testing.expect(r_tau.exit_code != 0);
        try std.testing.expect(r_tau.sandbox_blocked);
    }

    // 4. Outside path read is blocked when Landlock is active.
    if (r_ws.enforcement.landlock_abi > 0) {
        var r_out = try runShell(gpa, io, .{
            .profile = .workspace,
            .cwd = cwd_dir,
            .tmp_dir = tmp_dir,
        }, "cat " ++ outside_dir ++ "/secret.txt", 5_000, 16 * 1024);
        defer r_out.deinit(gpa);
        try std.testing.expect(r_out.exit_code != 0);
        try std.testing.expect(std.mem.find(u8, r_out.output, "TOP_SECRET_VALUE") == null);
        try std.testing.expect(r_out.sandbox_blocked);
    }

    // 5. Profile `.strict`: cannot write to cwd, CAN write to tmp_dir.
    var r_strict_tmp = try runShell(gpa, io, .{
        .profile = .strict,
        .cwd = cwd_dir,
        .tmp_dir = tmp_dir,
    }, "echo fine > \"$TMPDIR/ok.txt\" && cat \"$TMPDIR/ok.txt\"", 5_000, 16 * 1024);
    defer r_strict_tmp.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_strict_tmp.exit_code);
    try std.testing.expectEqualStrings("fine\n", r_strict_tmp.output);

    if (r_strict_tmp.enforcement.landlock_abi > 0) {
        var r_strict_cwd = try runShell(gpa, io, .{
            .profile = .strict,
            .cwd = cwd_dir,
            .tmp_dir = tmp_dir,
        }, "echo nope > nope.txt", 5_000, 16 * 1024);
        defer r_strict_cwd.deinit(gpa);
        try std.testing.expect(r_strict_cwd.exit_code != 0);
        try std.testing.expect(r_strict_cwd.sandbox_blocked);
    }

    // 6. Missing cwd returns `error.InvalidCwd` cleanly without spawning.
    try std.testing.expectError(error.InvalidCwd, runShell(gpa, io, .{
        .profile = .workspace,
        .cwd = "/nonexistent/tau-sandbox-missing-dir",
        .tmp_dir = tmp_dir,
    }, "echo hi", 1_000, 4096));

    // 7. Output cap truncates runaway output cleanly.
    var r_trunc = try runShell(gpa, io, .{
        .profile = .off,
        .cwd = cwd_dir,
        .tmp_dir = tmp_dir,
    }, "head -c 2048 /dev/zero | tr '\\0' 'x'", 5_000, 128);
    defer r_trunc.deinit(gpa);
    try std.testing.expect(r_trunc.truncated);
    try std.testing.expect(std.mem.find(u8, r_trunc.output, "truncated") != null);

    // 8. Timeout kills entire process group (including background grandchildren).
    var r_timeout = try runShell(gpa, io, .{
        .profile = .off,
        .cwd = cwd_dir,
        .tmp_dir = tmp_dir,
    }, "sleep 10 & sleep 10", 150, 16 * 1024);
    defer r_timeout.deinit(gpa);
    try std.testing.expect(r_timeout.timed_out);
    try std.testing.expectEqual(@as(i32, 124), r_timeout.exit_code);
}
