//! Standalone `tau-assistant` binary — voice & hands-free multimodal assistant
//! built on top of `tau daemon` (`tau#17`).
//!
//! Imports ONLY `protocol`, `http`, and `tui` (zero AI backend or `tau` engine
//! internals). All LLM, Vision, STT, TTS, and Jev audio-decision calls flow
//! through `tau daemon`.

const std = @import("std");
const protocol = @import("protocol");
const voice = @import("root.zig");

/// Compile-time logging hook routed through `protocol.logging` (`TAU_LOG` / `--log-level`).
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = protocol.logging.logFn,
};

/// Parsed command-line options for `tau-assistant`.
pub const CliOpts = struct {
    show_help: bool = false,
    show_version: bool = false,
    socket: ?[]const u8 = null,
    host: ?[]const u8 = null,
    log_level: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    persona: ?[]const u8 = null,
    voice: []const u8 = "amy",
    lang: []const u8 = "fr",
    speed: f32 = 1.0,
    thinking: []const u8 = "off",
    toggle: bool = false,
    once: bool = false,
    bench_text: ?[]const u8 = null,
    bench_wav: ?[]const u8 = null,
    no_play: bool = false,
    vision: bool = false,
    hands_free: bool = false,
};

/// Errors returned while parsing `tau-assistant` CLI flags.
pub const ParseError = error{
    UnknownFlag,
    MissingValue,
    InvalidNumber,
};

/// Parses `argv` (excluding `argv[0]`) into `CliOpts`.
pub fn parseArgs(args: []const []const u8) ParseError!CliOpts {
    var opt: CliOpts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const f = args[i];
        if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
            opt.show_help = true;
            return opt;
        } else if (std.mem.eql(u8, f, "--version") or std.mem.eql(u8, f, "-V")) {
            opt.show_version = true;
            return opt;
        } else if (std.mem.eql(u8, f, "--socket")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.socket = args[i];
        } else if (std.mem.eql(u8, f, "--host")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.host = args[i];
        } else if (std.mem.eql(u8, f, "--log-level")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.log_level = args[i];
        } else if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.session_id = args[i];
        } else if (std.mem.eql(u8, f, "--cwd")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.cwd = args[i];
        } else if (std.mem.eql(u8, f, "--persona")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.persona = args[i];
        } else if (std.mem.eql(u8, f, "--voice")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.voice = args[i];
        } else if (std.mem.eql(u8, f, "--lang")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.lang = args[i];
        } else if (std.mem.eql(u8, f, "--speed")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.speed = std.fmt.parseFloat(f32, args[i]) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--thinking") or std.mem.eql(u8, f, "--reasoning")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.thinking = args[i];
        } else if (std.mem.eql(u8, f, "--toggle")) {
            opt.toggle = true;
        } else if (std.mem.eql(u8, f, "--once")) {
            opt.once = true;
        } else if (std.mem.eql(u8, f, "--bench-text")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.bench_text = args[i];
        } else if (std.mem.eql(u8, f, "--bench-wav")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opt.bench_wav = args[i];
        } else if (std.mem.eql(u8, f, "--no-play")) {
            opt.no_play = true;
        } else if (std.mem.eql(u8, f, "--vision") or std.mem.eql(u8, f, "--screen")) {
            opt.vision = true;
        } else if (std.mem.eql(u8, f, "--hands-free") or std.mem.eql(u8, f, "--auto-mic")) {
            opt.hands_free = true;
        } else {
            return error.UnknownFlag;
        }
    }
    return opt;
}

/// Entry point for the standalone `tau-assistant` binary.
pub fn main(init: std.process.Init) u8 {
    if (init.environ_map.get("TAU_LOG")) |spec| {
        protocol.logging.configure(spec);
    }
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    const cli_args = if (args.len > 1) args[1..] else &[_][]const u8{};
    const opt = parseArgs(cli_args) catch |err| {
        writeStderr(init.io, switch (err) {
            error.UnknownFlag => "tau-assistant: unknown flag (try: tau-assistant --help)\n",
            error.MissingValue => "tau-assistant: missing value for argument\n",
            error.InvalidNumber => "tau-assistant: invalid numeric flag value\n",
        });
        return 2;
    };
    if (opt.log_level) |spec| protocol.logging.configure(spec);

    if (opt.show_help) {
        writeStdout(init.io, usage_text);
        return 0;
    }
    if (opt.show_version) {
        var buf: [64]u8 = undefined;
        const line = std.mem.print(&buf, "tau-assistant {s}\n", .{protocol.version}) catch "tau-assistant\n";
        writeStdout(init.io, line);
        return 0;
    }

    var ep = protocol.resolveDaemonEndpoint(init.gpa, init.environ_map, opt.socket, opt.host) catch {
        writeStderr(init.io, "tau-assistant: invalid --host / TAU_HOST (expected host:port)\n");
        return 2;
    };
    defer ep.deinit(init.gpa);

    var owned_cwd: ?[:0]u8 = null;
    defer if (owned_cwd) |c| init.gpa.free(c);
    const cwd = opt.cwd orelse blk: {
        owned_cwd = std.process.currentPathAlloc(init.io, init.gpa) catch break :blk ".";
        break :blk owned_cwd.?;
    };

    var owned_log_path: ?[]u8 = null;
    defer if (owned_log_path) |p| init.gpa.free(p);
    if (init.environ_map.get("XDG_CACHE_HOME")) |cache| {
        if (cache.len > 0) {
            owned_log_path = init.gpa.print("{s}/tau/assistant.log", .{cache}) catch null;
        }
    } else if (init.environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            owned_log_path = init.gpa.print("{s}/.cache/tau/assistant.log", .{home}) catch null;
        }
    }

    return voice.run(init.gpa, init.io, .{
        .endpoint = ep.endpoint,
        .session_id = opt.session_id,
        .cwd = cwd,
        .persona = opt.persona,
        .voice = opt.voice,
        .lang = opt.lang,
        .speed = opt.speed,
        .thinking = opt.thinking,
        .force_toggle = opt.toggle,
        .once = opt.once,
        .bench_text = opt.bench_text,
        .bench_wav = opt.bench_wav,
        .no_play = opt.no_play,
        .screen_vision = opt.vision,
        .hands_free = opt.hands_free,
        .log_path = owned_log_path,
    });
}

fn writeStdout(io: std.Io, bytes: []const u8) void {
    var buf: [512]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

fn writeStderr(io: std.Io, bytes: []const u8) void {
    var buf: [512]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}

const usage_text =
    \\tau-assistant - voice & hands-free assistant powered by tau daemon
    \\
    \\Usage:
    \\  tau-assistant [options]
    \\
    \\Options:
    \\  --socket <path>        Connect to tau daemon Unix socket (or TAU_SOCKET)
    \\  --host <host:port>     Connect to tau daemon TCP endpoint (or TAU_HOST)
    \\  -s, --session <id>     Resume an existing tau daemon session
    \\  --cwd <dir>            Working directory for a new session
    \\  --persona <text>       Custom voice assistant persona
    \\  --voice <name>         TTS voice name (default: amy)
    \\  --lang <code>          STT/TTS language code (default: fr)
    \\  --speed <float>        TTS playback speed (default: 1.0)
    \\  --thinking <lvl>       Thinking level: off|low|high|auto (default: off)
    \\  --hands-free           Continuous mic with Jev EOU / barge-in
    \\  --vision, --screen     Attach active screen snapshot on each turn
    \\  --toggle               Force toggle push-to-talk mode
    \\  --once                 Exit after a single turn
    \\  --bench-text <text>    Headless text-to-TTS benchmark turn
    \\  --bench-wav <file>     Headless WAV-to-STT-to-TTS benchmark turn
    \\  --no-play              Suppress speaker playback in benchmark mode
    \\  --log-level <spec>     Log filter (e.g. warn,voice=debug)
    \\  -V, --version          Print version
    \\  -h, --help             Show this help
    \\
;

test "tau-assistant parseArgs parses voice, thinking, hands-free & endpoint flags" {
    const o1 = try parseArgs(&.{ "--voice", "gaspard", "--speed", "1.2", "--thinking", "auto", "--hands-free", "--vision", "--once" });
    try std.testing.expectEqualStrings("gaspard", o1.voice);
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), o1.speed, 1.0e-5);
    try std.testing.expectEqualStrings("auto", o1.thinking);
    try std.testing.expect(o1.hands_free);
    try std.testing.expect(o1.vision);
    try std.testing.expect(o1.once);

    const o2 = try parseArgs(&.{ "--host", "127.0.0.1:7420", "--log-level", "warn,voice=debug" });
    try std.testing.expectEqualStrings("127.0.0.1:7420", o2.host.?);
    try std.testing.expectEqualStrings("warn,voice=debug", o2.log_level.?);

    try std.testing.expectError(error.UnknownFlag, parseArgs(&.{"--nope"}));
    try std.testing.expectError(error.MissingValue, parseArgs(&.{"--voice"}));
}
