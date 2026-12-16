//! Pure CLI argument parser for `tau` (split from `src/cli/root.zig` to keep
//! every file concise and easily testable).

const std = @import("std");

/// Common client connection options shared across CLI subcommands.
pub const ConnOpts = struct {
    socket: ?[]const u8 = null,
    host: ?[]const u8 = null,
    no_daemon: bool = false,
    neutrino_url: ?[]const u8 = null,
    data_dir: ?[]const u8 = null,
    log_level: ?[]const u8 = null,
    json: bool = false,
};

/// Parsed CLI subcommand and flags.
pub const Command = union(enum) {
    help,
    version,
    daemon: struct {
        socket: ?[]const u8 = null,
        listen: ?[]const u8 = null,
        data_dir: ?[]const u8 = null,
        neutrino_url: []const u8 = "http://127.0.0.1:8081",
        default_model: []const u8 = "qwen4-35b-a3b",
        log_level: ?[]const u8 = null,
    },
    health: ConnOpts,
    tools: struct {
        conn: ConnOpts = .{},
        cwd: ?[]const u8 = null,
    },
    vram: struct {
        conn: ConnOpts = .{},
        free_mib: ?u64 = null,
        ceiling_mib: ?u64 = null,
        auto_vram: ?bool = null,
    },
    ls: ConnOpts,
    new_session: struct {
        conn: ConnOpts = .{},
        cwd: ?[]const u8 = null,
        system: ?[]const u8 = null,
        persona: ?[]const u8 = null,
        model: ?[]const u8 = null,
        quiet: bool = false,
    },
    tree: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
    },
    show: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        node_id: []const u8,
    },
    fork: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        name: ?[]const u8 = null,
    },
    distill: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        task: []const u8,
        image_path: ?[]const u8 = null,
        allowed_tools_csv: ?[]const u8 = null,
        reasoning_effort: ?[]const u8 = null,
    },
    compact: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        instructions: ?[]const u8 = null,
    },
    rollback: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        node_id: []const u8,
    },
    rm: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
    },
    cancel: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
    },
    heard: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        heard_bytes: usize,
        node_id: ?[]const u8 = null,
        branch: ?[]const u8 = null,
    },
    tasks: struct {
        conn: ConnOpts = .{},
        session_id: ?[]const u8 = null,
    },
    task: struct {
        conn: ConnOpts = .{},
        task_id: []const u8,
    },
    task_cancel: struct {
        conn: ConnOpts = .{},
        task_id: []const u8,
    },
    events: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        after: u64 = 0,
        wait_ms: u64 = 5000,
    },
    send: struct {
        conn: ConnOpts = .{},
        session_id: []const u8,
        branch: ?[]const u8 = null,
        message: ?[]const u8 = null,
        image_path: ?[]const u8 = null,
        tool_mode: ?[]const u8 = null,
        allowed_tools_csv: ?[]const u8 = null,
        reasoning_effort: ?[]const u8 = null,
        max_steps: ?u32 = null,
    },
    voice: struct {
        conn: ConnOpts = .{},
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
    },
    chat: struct {
        conn: ConnOpts = .{},
        session_id: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        branch: ?[]const u8 = null,
        system: ?[]const u8 = null,
        persona: ?[]const u8 = null,
        model: ?[]const u8 = null,
        reasoning: ?[]const u8 = null,
        tool_mode: ?[]const u8 = null,
        allowed_tools_csv: ?[]const u8 = null,
        show_thoughts: bool = false,
    },
    imagine: struct {
        conn: ConnOpts = .{},
        session_id: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        request: []const u8,
        edit_image: ?[]const u8 = null,
        ref_image: ?[]const u8 = null,
        model: ?[]const u8 = null,
        max_steps: u32 = 16,
    },
};

/// Errors returned while parsing CLI arguments.
pub const ParseError = error{
    UnknownCommand,
    UnknownFlag,
    MissingValue,
    MissingSessionId,
    InvalidNumber,
};

/// Parses `argv` (excluding `argv[0]`) into a `Command`.
pub fn parseArgs(args: []const []const u8) ParseError!Command {
    if (args.len == 0) return .help;
    const sub = args[0];

    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) return .help;
    if (std.mem.eql(u8, sub, "--version") or std.mem.eql(u8, sub, "-V") or std.mem.eql(u8, sub, "version")) return .version;

    if (std.mem.eql(u8, sub, "daemon")) return parseDaemonArgs(args[1..]);
    if (std.mem.eql(u8, sub, "health")) return .{ .health = try parseSimpleConn(args[1..]) };
    if (std.mem.eql(u8, sub, "tools")) return parseToolsArgs(args[1..]);
    if (std.mem.eql(u8, sub, "vram")) return parseVramArgs(args[1..]);
    if (std.mem.eql(u8, sub, "ls")) return .{ .ls = try parseSimpleConn(args[1..]) };
    if (std.mem.eql(u8, sub, "new")) return parseNewArgs(args[1..]);
    if (std.mem.eql(u8, sub, "tree")) return parseSessionOnlyArgs(args[1..], .tree);
    if (std.mem.eql(u8, sub, "show")) return parseNodePairArgs(args[1..], .show);
    if (std.mem.eql(u8, sub, "rm")) return parseSessionOnlyArgs(args[1..], .rm);
    if (std.mem.eql(u8, sub, "cancel")) return parseSessionOnlyArgs(args[1..], .cancel);
    if (std.mem.eql(u8, sub, "heard")) return parseHeardArgs(args[1..]);
    if (std.mem.eql(u8, sub, "tasks")) return parseTasksArgs(args[1..]);
    if (std.mem.eql(u8, sub, "task")) return parseTaskIdArgs(args[1..], false);
    if (std.mem.eql(u8, sub, "task-cancel")) return parseTaskIdArgs(args[1..], true);
    if (std.mem.eql(u8, sub, "events")) return parseEventsArgs(args[1..]);
    if (std.mem.eql(u8, sub, "fork")) return parseForkArgs(args[1..]);
    if (std.mem.eql(u8, sub, "distill")) return parseDistillArgs(args[1..]);
    if (std.mem.eql(u8, sub, "compact")) return parseCompactArgs(args[1..]);
    if (std.mem.eql(u8, sub, "rollback")) return parseNodePairArgs(args[1..], .rollback);
    if (std.mem.eql(u8, sub, "send")) return parseSendArgs(args[1..]);
    if (std.mem.eql(u8, sub, "voice")) return parseVoiceArgs(args[1..]);
    if (std.mem.eql(u8, sub, "chat")) return parseChatArgs(args[1..]);
    if (std.mem.eql(u8, sub, "imagine")) return parseImagineArgs(args[1..]);

    return error.UnknownCommand;
}

fn parseDaemonArgs(rest: []const []const u8) ParseError!Command {
    var socket: ?[]const u8 = null;
    var listen: ?[]const u8 = null;
    var data_dir: ?[]const u8 = null;
    var neutrino_url: []const u8 = "http://127.0.0.1:8081";
    var default_model: []const u8 = "qwen4-35b-a3b";
    var log_level: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const f = rest[i];
        if (std.mem.eql(u8, f, "--socket")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            socket = rest[i];
        } else if (std.mem.eql(u8, f, "--listen")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            listen = rest[i];
        } else if (std.mem.eql(u8, f, "--data-dir")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            data_dir = rest[i];
        } else if (std.mem.eql(u8, f, "--neutrino")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            neutrino_url = rest[i];
        } else if (std.mem.eql(u8, f, "--model")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            default_model = rest[i];
        } else if (std.mem.eql(u8, f, "--log-level")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            log_level = rest[i];
        } else if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
            return .help;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .daemon = .{
        .socket = socket,
        .listen = listen,
        .data_dir = data_dir,
        .neutrino_url = neutrino_url,
        .default_model = default_model,
        .log_level = log_level,
    } };
}

fn tryParseConnFlag(args: []const []const u8, idx: *usize, conn: *ConnOpts) ParseError!bool {
    const f = args[idx.*];
    if (std.mem.eql(u8, f, "--socket")) {
        idx.* += 1;
        if (idx.* >= args.len) return error.MissingValue;
        conn.socket = args[idx.*];
        return true;
    }
    if (std.mem.eql(u8, f, "--host")) {
        idx.* += 1;
        if (idx.* >= args.len) return error.MissingValue;
        conn.host = args[idx.*];
        return true;
    }
    if (std.mem.eql(u8, f, "--no-daemon") or std.mem.eql(u8, f, "--standalone")) {
        conn.no_daemon = true;
        return true;
    }
    if (std.mem.eql(u8, f, "--neutrino")) {
        idx.* += 1;
        if (idx.* >= args.len) return error.MissingValue;
        conn.neutrino_url = args[idx.*];
        return true;
    }
    if (std.mem.eql(u8, f, "--data-dir")) {
        idx.* += 1;
        if (idx.* >= args.len) return error.MissingValue;
        conn.data_dir = args[idx.*];
        return true;
    }
    if (std.mem.eql(u8, f, "--log-level")) {
        idx.* += 1;
        if (idx.* >= args.len) return error.MissingValue;
        conn.log_level = args[idx.*];
        return true;
    }
    if (std.mem.eql(u8, f, "--json")) {
        conn.json = true;
        return true;
    }
    return false;
}

fn parseSimpleConn(rest: []const []const u8) ParseError!ConnOpts {
    var conn: ConnOpts = .{};
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        return error.UnknownFlag;
    }
    return conn;
}

fn parseNewArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var cwd: ?[]const u8 = null;
    var system: ?[]const u8 = null;
    var persona: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var quiet = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--cwd")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            cwd = rest[i];
        } else if (std.mem.eql(u8, f, "--system")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            system = rest[i];
        } else if (std.mem.eql(u8, f, "--persona")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            persona = rest[i];
        } else if (std.mem.eql(u8, f, "--model")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            model = rest[i];
        } else if (std.mem.eql(u8, f, "--quiet") or std.mem.eql(u8, f, "-q")) {
            quiet = true;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .new_session = .{ .conn = conn, .cwd = cwd, .system = system, .persona = persona, .model = model, .quiet = quiet } };
}

fn parseSessionOnlyArgs(rest: []const []const u8, kind: enum { tree, rm, cancel }) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (f.len > 0 and f[0] != '-' and sid == null) {
            sid = f;
        } else {
            return error.UnknownFlag;
        }
    }
    const session_id = sid orelse return error.MissingSessionId;
    return switch (kind) {
        .tree => .{ .tree = .{ .conn = conn, .session_id = session_id } },
        .rm => .{ .rm = .{ .conn = conn, .session_id = session_id } },
        .cancel => .{ .cancel = .{ .conn = conn, .session_id = session_id } },
    };
}

fn parseForkArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--name") or std.mem.eql(u8, f, "-n")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            name = rest[i];
        } else if (f.len > 0 and f[0] != '-' and name == null) {
            name = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .fork = .{ .conn = conn, .session_id = sid orelse return error.MissingSessionId, .name = name } };
}

fn parseDistillArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var task: ?[]const u8 = null;
    var image_path: ?[]const u8 = null;
    var allowed_csv: ?[]const u8 = null;
    var reasoning: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--image")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            image_path = rest[i];
        } else if (std.mem.eql(u8, f, "--allowed-tools")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            allowed_csv = rest[i];
        } else if (std.mem.eql(u8, f, "--reasoning")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            reasoning = rest[i];
        } else if (f.len > 0 and f[0] != '-' and task == null) {
            task = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .distill = .{
        .conn = conn,
        .session_id = sid orelse return error.MissingSessionId,
        .task = task orelse return error.MissingValue,
        .image_path = image_path,
        .allowed_tools_csv = allowed_csv,
        .reasoning_effort = reasoning,
    } };
}

fn parseCompactArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var instructions: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (f.len > 0 and f[0] != '-' and instructions == null) {
            instructions = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .compact = .{ .conn = conn, .session_id = sid orelse return error.MissingSessionId, .instructions = instructions } };
}

fn parseToolsArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var cwd: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        if (std.mem.eql(u8, rest[i], "--cwd")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            cwd = rest[i];
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .tools = .{ .conn = conn, .cwd = cwd } };
}

fn parseVramArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var free_mib: ?u64 = null;
    var ceiling_mib: ?u64 = null;
    var auto_vram: ?bool = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--free")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            free_mib = std.fmt.parseInt(u64, rest[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--ceiling")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            ceiling_mib = std.fmt.parseInt(u64, rest[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--auto")) {
            auto_vram = true;
        } else if (std.mem.eql(u8, f, "--no-auto")) {
            auto_vram = false;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .vram = .{ .conn = conn, .free_mib = free_mib, .ceiling_mib = ceiling_mib, .auto_vram = auto_vram } };
}

fn parseNodePairArgs(rest: []const []const u8, kind: enum { rollback, show }) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var node_id: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (f.len > 0 and f[0] != '-' and node_id == null) {
            node_id = f;
        } else {
            return error.UnknownFlag;
        }
    }
    const s = sid orelse return error.MissingSessionId;
    const n = node_id orelse return error.MissingValue;
    return switch (kind) {
        .rollback => .{ .rollback = .{ .conn = conn, .session_id = s, .node_id = n } },
        .show => .{ .show = .{ .conn = conn, .session_id = s, .node_id = n } },
    };
}

fn parseSendArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var message: ?[]const u8 = null;
    var image_path: ?[]const u8 = null;
    var tool_mode: ?[]const u8 = null;
    var allowed_tools_csv: ?[]const u8 = null;
    var reasoning_effort: ?[]const u8 = null;
    var max_steps: ?u32 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--branch") or std.mem.eql(u8, f, "-b")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            branch = rest[i];
        } else if (std.mem.eql(u8, f, "--image")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            image_path = rest[i];
        } else if (std.mem.eql(u8, f, "--tool-mode")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            tool_mode = rest[i];
        } else if (std.mem.eql(u8, f, "--allowed-tools")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            allowed_tools_csv = rest[i];
        } else if (std.mem.eql(u8, f, "--reasoning")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            reasoning_effort = rest[i];
        } else if (std.mem.eql(u8, f, "--max-steps")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            max_steps = std.fmt.parseInt(u32, rest[i], 10) catch return error.InvalidNumber;
        } else if (f.len > 0 and f[0] != '-' and message == null) {
            message = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .send = .{
        .conn = conn,
        .session_id = sid orelse return error.MissingSessionId,
        .branch = branch,
        .message = message,
        .image_path = image_path,
        .tool_mode = tool_mode,
        .allowed_tools_csv = allowed_tools_csv,
        .reasoning_effort = reasoning_effort,
        .max_steps = max_steps,
    } };
}

fn parseHeardArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var heard_bytes: ?usize = null;
    var node_id: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--bytes")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            heard_bytes = std.fmt.parseInt(usize, rest[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--node")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            node_id = rest[i];
        } else if (std.mem.eql(u8, f, "--branch") or std.mem.eql(u8, f, "-b")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            branch = rest[i];
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .heard = .{
        .conn = conn,
        .session_id = sid orelse return error.MissingSessionId,
        .heard_bytes = heard_bytes orelse return error.MissingValue,
        .node_id = node_id,
        .branch = branch,
    } };
}

fn parseTasksArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .tasks = .{ .conn = conn, .session_id = sid } };
}

fn parseTaskIdArgs(rest: []const []const u8, is_cancel: bool) ParseError!Command {
    var conn: ConnOpts = .{};
    var tid: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (f.len > 0 and f[0] != '-' and tid == null) {
            tid = f;
        } else {
            return error.UnknownFlag;
        }
    }
    const id = tid orelse return error.MissingValue;
    return if (is_cancel)
        .{ .task_cancel = .{ .conn = conn, .task_id = id } }
    else
        .{ .task = .{ .conn = conn, .task_id = id } };
}

fn parseEventsArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var after: u64 = 0;
    var wait_ms: u64 = 5000;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--after")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            after = std.fmt.parseInt(u64, rest[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--wait-ms")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            wait_ms = std.fmt.parseInt(u64, rest[i], 10) catch return error.InvalidNumber;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .events = .{
        .conn = conn,
        .session_id = sid orelse return error.MissingSessionId,
        .after = after,
        .wait_ms = wait_ms,
    } };
}

fn parseVoiceArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var persona: ?[]const u8 = null;
    var voice_name: []const u8 = "amy";
    var lang: []const u8 = "fr";
    var speed: f32 = 1.0;
    var thinking: []const u8 = "off";
    var toggle = false;
    var once = false;
    var bench_text: ?[]const u8 = null;
    var bench_wav: ?[]const u8 = null;
    var no_play = false;
    var vision = false;
    var hands_free = false;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--cwd")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            cwd = rest[i];
        } else if (std.mem.eql(u8, f, "--persona")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            persona = rest[i];
        } else if (std.mem.eql(u8, f, "--voice")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            voice_name = rest[i];
        } else if (std.mem.eql(u8, f, "--lang")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            lang = rest[i];
        } else if (std.mem.eql(u8, f, "--speed")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            speed = std.fmt.parseFloat(f32, rest[i]) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--thinking") or std.mem.eql(u8, f, "--reasoning")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            thinking = rest[i];
        } else if (std.mem.eql(u8, f, "--toggle")) {
            toggle = true;
        } else if (std.mem.eql(u8, f, "--once")) {
            once = true;
        } else if (std.mem.eql(u8, f, "--bench-text")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            bench_text = rest[i];
        } else if (std.mem.eql(u8, f, "--bench-wav")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            bench_wav = rest[i];
        } else if (std.mem.eql(u8, f, "--no-play")) {
            no_play = true;
        } else if (std.mem.eql(u8, f, "--vision") or std.mem.eql(u8, f, "--screen")) {
            vision = true;
        } else if (std.mem.eql(u8, f, "--hands-free") or std.mem.eql(u8, f, "--auto-mic")) {
            hands_free = true;
        } else if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
            return .help;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .voice = .{
        .conn = conn,
        .session_id = sid,
        .cwd = cwd,
        .persona = persona,
        .voice = voice_name,
        .lang = lang,
        .speed = speed,
        .thinking = thinking,
        .toggle = toggle,
        .once = once,
        .bench_text = bench_text,
        .bench_wav = bench_wav,
        .no_play = no_play,
        .vision = vision,
        .hands_free = hands_free,
    } };
}

fn parseChatArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var branch: ?[]const u8 = null;
    var system: ?[]const u8 = null;
    var persona: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var reasoning: ?[]const u8 = null;
    var tool_mode: ?[]const u8 = null;
    var allowed_tools_csv: ?[]const u8 = null;
    var show_thoughts = false;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--cwd")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            cwd = rest[i];
        } else if (std.mem.eql(u8, f, "-b") or std.mem.eql(u8, f, "--branch")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            branch = rest[i];
        } else if (std.mem.eql(u8, f, "--system")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            system = rest[i];
        } else if (std.mem.eql(u8, f, "--persona")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            persona = rest[i];
        } else if (std.mem.eql(u8, f, "--model")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            model = rest[i];
        } else if (std.mem.eql(u8, f, "--reasoning") or std.mem.eql(u8, f, "--thinking")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            reasoning = rest[i];
        } else if (std.mem.eql(u8, f, "--tool-mode")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            tool_mode = rest[i];
        } else if (std.mem.eql(u8, f, "--allowed-tools")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            allowed_tools_csv = rest[i];
        } else if (std.mem.eql(u8, f, "--thoughts")) {
            show_thoughts = true;
        } else if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
            return .help;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .chat = .{
        .conn = conn,
        .session_id = sid,
        .cwd = cwd,
        .branch = branch,
        .system = system,
        .persona = persona,
        .model = model,
        .reasoning = reasoning,
        .tool_mode = tool_mode,
        .allowed_tools_csv = allowed_tools_csv,
        .show_thoughts = show_thoughts,
    } };
}

test "parseArgs covers fork, distill, compact, and --image" {
    const c1 = try parseArgs(&.{ "fork", "-s", "s-1", "--name", "alt" });
    try std.testing.expectEqualStrings("alt", c1.fork.name.?);

    const c2 = try parseArgs(&.{ "distill", "-s", "s-1", "--image", "shot.png", "Summarize error" });
    try std.testing.expectEqualStrings("shot.png", c2.distill.image_path.?);
    try std.testing.expectEqualStrings("Summarize error", c2.distill.task);

    const c3 = try parseArgs(&.{ "compact", "-s", "s-1" });
    try std.testing.expectEqualStrings("s-1", c3.compact.session_id);

    const c4 = try parseArgs(&.{ "send", "-s", "s-1", "-b", "alt", "--image", "a.jpg", "Describe" });
    try std.testing.expectEqualStrings("alt", c4.send.branch.?);
    try std.testing.expectEqualStrings("a.jpg", c4.send.image_path.?);

    const c5 = try parseArgs(&.{ "show", "-s", "s-1", "n4" });
    try std.testing.expectEqualStrings("n4", c5.show.node_id);

    const c6 = try parseArgs(&.{ "vram", "--free", "4096", "--no-auto" });
    try std.testing.expectEqual(@as(u64, 4096), c6.vram.free_mib.?);
    try std.testing.expectEqual(false, c6.vram.auto_vram.?);

    const c7 = try parseArgs(&.{ "heard", "-s", "s-1", "--bytes", "42", "--node", "n3" });
    try std.testing.expectEqual(@as(usize, 42), c7.heard.heard_bytes);
    try std.testing.expectEqualStrings("n3", c7.heard.node_id.?);

    const c8 = try parseArgs(&.{ "tasks", "-s", "s-1", "--json" });
    try std.testing.expectEqualStrings("s-1", c8.tasks.session_id.?);

    const c9 = try parseArgs(&.{ "task-cancel", "t-1" });
    try std.testing.expectEqualStrings("t-1", c9.task_cancel.task_id);

    const c10 = try parseArgs(&.{ "events", "-s", "s-1", "--wait-ms", "250" });
    try std.testing.expectEqual(@as(u64, 250), c10.events.wait_ms);

    const c11 = try parseArgs(&.{ "voice", "--voice", "gaspard", "--speed", "1.2", "--thinking", "low", "--once" });
    try std.testing.expectEqualStrings("gaspard", c11.voice.voice);
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), c11.voice.speed, 1.0e-5);
    try std.testing.expectEqualStrings("low", c11.voice.thinking);
    try std.testing.expect(c11.voice.once);

    const c12 = try parseArgs(&.{ "chat", "-s", "s-9", "-b", "exp", "--reasoning", "off", "--allowed-tools", "read,edit", "--thoughts" });
    try std.testing.expectEqualStrings("s-9", c12.chat.session_id.?);
    try std.testing.expectEqualStrings("exp", c12.chat.branch.?);
    try std.testing.expectEqualStrings("off", c12.chat.reasoning.?);
    try std.testing.expectEqualStrings("read,edit", c12.chat.allowed_tools_csv.?);
    try std.testing.expect(c12.chat.show_thoughts);

    const c13 = try parseArgs(&.{ "chat", "--no-daemon", "--neutrino", "http://100.64.0.3:8081" });
    try std.testing.expect(c13.chat.conn.no_daemon);
    try std.testing.expectEqualStrings("http://100.64.0.3:8081", c13.chat.conn.neutrino_url.?);

    const c14 = try parseArgs(&.{ "voice", "--standalone", "--voice", "amy", "--log-level", "warn,voice=debug" });
    try std.testing.expect(c14.voice.conn.no_daemon);
    try std.testing.expectEqualStrings("amy", c14.voice.voice);
    try std.testing.expectEqualStrings("warn,voice=debug", c14.voice.conn.log_level.?);

    const c15 = try parseArgs(&.{ "daemon", "--log-level", "debug" });
    try std.testing.expectEqualStrings("debug", c15.daemon.log_level.?);

    const c16 = try parseArgs(&.{ "imagine", "a red mug", "--model", "ideogram-4.6", "--edit", "base.png", "--ref", "r.png", "--steps", "12" });
    try std.testing.expectEqualStrings("a red mug", c16.imagine.request);
    try std.testing.expectEqualStrings("ideogram-4.6", c16.imagine.model.?);
    try std.testing.expectEqualStrings("base.png", c16.imagine.edit_image.?);
    try std.testing.expectEqualStrings("r.png", c16.imagine.ref_image.?);
    try std.testing.expectEqual(@as(u32, 12), c16.imagine.max_steps);
}

fn parseImagineArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var request: ?[]const u8 = null;
    var edit_image: ?[]const u8 = null;
    var ref_image: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var max_steps: u32 = 16;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            sid = rest[i];
        } else if (std.mem.eql(u8, f, "--cwd")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            cwd = rest[i];
        } else if (std.mem.eql(u8, f, "--edit")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            edit_image = rest[i];
        } else if (std.mem.eql(u8, f, "--ref")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            ref_image = rest[i];
        } else if (std.mem.eql(u8, f, "--model")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            model = rest[i];
        } else if (std.mem.eql(u8, f, "--steps") or std.mem.eql(u8, f, "--iters")) {
            i += 1;
            if (i >= rest.len) return error.MissingValue;
            max_steps = std.fmt.parseInt(u32, rest[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.startsWith(u8, f, "-")) {
            return error.UnknownFlag;
        } else if (request == null) {
            request = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .imagine = .{
        .conn = conn,
        .session_id = sid,
        .cwd = cwd,
        .request = request orelse return error.MissingValue,
        .edit_image = edit_image,
        .ref_image = ref_image,
        .model = model,
        .max_steps = max_steps,
    } };
}
