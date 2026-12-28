//! Gives the terminal back when the program ends without its `defer`s: `SIGTERM`,
//! `SIGHUP`, a memory fault, or a panic. Only async-signal-safe calls are made here.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");

const posix = std.posix;
const has_signals = builtin.os.tag == .linux or builtin.os.tag == .macos;
const caught = [_]posix.SIG{ .TERM, .HUP, .SEGV, .BUS, .ILL, .FPE };

/// Written by `arm` before `armed` is set, then only read.
const state = struct {
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static storage
    var armed = std.atomic.Value(bool).init(false);
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static storage
    var leave: [256]u8 = undefined;
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static storage
    var leave_len: usize = 0;
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static storage
    var termios: posix.termios = undefined;
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static storage
    var previous: [caught.len]posix.Sigaction = undefined;
};

/// Remembers how to leave (`leave_seq`, `orig`) and catches the signals that end the program.
pub fn arm(leave_seq: []const u8, orig: posix.termios) void {
    if (!has_signals or state.armed.load(.acquire)) return;
    const n = @min(leave_seq.len, state.leave.len);
    @memcpy(state.leave[0..n], leave_seq[0..n]);
    state.leave_len = n;
    state.termios = orig;
    state.armed.store(true, .release);
    const act: posix.Sigaction = .{
        .handler = .{ .sigaction = onSignal },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.SIGINFO,
    };
    for (caught, &state.previous) |sig, *old| posix.sigaction(sig, &act, old);
}

/// Forgets the terminal: the normal way out takes over.
pub fn disarm() void {
    if (!has_signals or !state.armed.swap(false, .acq_rel)) return;
    for (caught, &state.previous) |sig, *old| posix.sigaction(sig, old, null);
}

/// Restores the terminal once, whoever asks first. Safe in a signal handler and in a panic.
pub fn restore() void {
    if (!has_signals or !state.armed.swap(false, .acq_rel)) return;
    _ = posix.system.write(1, &state.leave, state.leave_len);
    // zlinter-disable-next-line no_swallow_error - nothing can be reported from a signal handler
    posix.tcsetattr(0, .NOW, state.termios) catch {};
    for (caught, &state.previous) |sig, *old| posix.sigaction(sig, old, null);
}

/// Panic entry for `std.debug.FullPanic`: the message must land on the normal screen.
pub fn panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    if (state.armed.load(.acquire)) {
        restore();
        protocol.logging.leaveTuiMode();
    }
    std.debug.defaultPanic(msg, first_trace_addr);
}

fn onSignal(sig: posix.SIG, info: *const posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    restore();
    // The previous action is back. A real fault happens again by itself, with its address; a
    // signal somebody sent must be sent again.
    if (sig == .TERM or sig == .HUP or info.code <= 0) _ = posix.system.kill(posix.system.getpid(), sig);
}
