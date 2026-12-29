//! Pure CLI argument parser for `tau` (split from `src/cli/root.zig` to keep
//! every file concise and easily testable).

const std = @import("std");
const protocol = @import("protocol");
const Speaking = @import("talk_choices.zig").Asked;
/// Vault CLI subcommand options and runner (`#32`).
pub const vault_cmd = @import("vault_cmd.zig");

/// Action selector for `tau models`.
pub const ModelAction = enum { list, use, unload };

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
        neutrino_url: []const u8 = protocol.default_neutrino_url,
        default_model: []const u8 = "qwen4-35b-a3b",
        log_level: ?[]const u8 = null,
    },
    health: ConnOpts,
    models: struct {
        conn: ConnOpts = .{},
        action: ModelAction = .list,
        model_id: ?[]const u8 = null,
        force: bool = false,
    },
    tools: struct {
        conn: ConnOpts = .{},
        cwd: ?[]const u8 = null,
    },
    skills: struct {
        conn: ConnOpts = .{},
        cwd: ?[]const u8 = null,
        show_name: ?[]const u8 = null,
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
        private: bool = false,
        plain: bool = false,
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
        private: bool = false,
        plain: bool = false,
        desktop_mode: ?protocol.desktop.DesktopMode = null,
        desktop_socket: ?[]const u8 = null,
        /// It starts with a conversation.
        talk: ?Speaking = null,
    },
    vault: struct {
        conn: ConnOpts = .{},
        opts: vault_cmd.VaultOptions = .{},
    },
    watch: struct {
        conn: ConnOpts = .{},
        session_id: ?[]const u8 = null,
        interval_ms: u64 = 800,
    },
    modes: ConnOpts,
    profiles: struct {
        conn: ConnOpts = .{},
        model: []const u8,
    },
    crons: ConnOpts,
    search: struct {
        conn: ConnOpts = .{},
        query: []const u8,
        project: ?[]const u8 = null,
        kind: ?[]const u8 = null,
        limit: ?usize = null,
        regex: bool = false,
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
    if (std.mem.eql(u8, sub, "models")) return parseModelsArgs(args[1..]);
    if (std.mem.eql(u8, sub, "tools")) return parseToolsArgs(args[1..]);
    if (std.mem.eql(u8, sub, "skills")) return parseSkillsArgs(args[1..]);
    if (std.mem.eql(u8, sub, "vram")) return parseVramArgs(args[1..]);
    if (std.mem.eql(u8, sub, "ls") or std.mem.eql(u8, sub, "sessions")) return .{ .ls = try parseSimpleConn(args[1..]) };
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
    if (std.mem.eql(u8, sub, "chat")) return parseChatArgs(args[1..]);
    if (std.mem.eql(u8, sub, "vault")) return parseVaultArgs(args[1..]);
    if (std.mem.eql(u8, sub, "watch")) return parseWatchArgs(args[1..]);
    if (std.mem.eql(u8, sub, "modes")) return .{ .modes = try parseSimpleConn(args[1..]) };
    if (std.mem.eql(u8, sub, "profiles")) return parseProfilesArgs(args[1..]);
    if (std.mem.eql(u8, sub, "crons")) return .{ .crons = try parseSimpleConn(args[1..]) };
    if (std.mem.eql(u8, sub, "search")) return parseSearchArgs(args[1..]);

    return error.UnknownCommand;
}

fn nextVal(rest: []const []const u8, idx: *usize) ParseError![]const u8 {
    idx.* += 1;
    if (idx.* >= rest.len) return error.MissingValue;
    return rest[idx.*];
}

fn parseDaemonArgs(rest: []const []const u8) ParseError!Command {
    var socket: ?[]const u8 = null;
    var listen: ?[]const u8 = null;
    var data_dir: ?[]const u8 = null;
    var neutrino_url: []const u8 = protocol.default_neutrino_url;
    var default_model: []const u8 = "qwen4-35b-a3b";
    var log_level: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const f = rest[i];
        if (std.mem.eql(u8, f, "--socket")) {
            socket = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--listen")) {
            listen = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--data-dir")) {
            data_dir = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--neutrino")) {
            neutrino_url = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--model")) {
            default_model = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--log-level")) {
            log_level = try nextVal(rest, &i);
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
        conn.socket = try nextVal(args, idx);
        return true;
    }
    if (std.mem.eql(u8, f, "--host")) {
        conn.host = try nextVal(args, idx);
        return true;
    }
    if (std.mem.eql(u8, f, "--no-daemon") or std.mem.eql(u8, f, "--standalone")) {
        conn.no_daemon = true;
        return true;
    }
    if (std.mem.eql(u8, f, "--neutrino")) {
        conn.neutrino_url = try nextVal(args, idx);
        return true;
    }
    if (std.mem.eql(u8, f, "--data-dir")) {
        conn.data_dir = try nextVal(args, idx);
        return true;
    }
    if (std.mem.eql(u8, f, "--log-level")) {
        conn.log_level = try nextVal(args, idx);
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
    var private = false;
    var plain = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--cwd")) {
            cwd = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--system")) {
            system = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--persona")) {
            persona = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--model")) {
            model = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--quiet") or std.mem.eql(u8, f, "-q")) {
            quiet = true;
        } else if (std.mem.eql(u8, f, "--private") or std.mem.eql(u8, f, "-p")) {
            private = true;
        } else if (std.mem.eql(u8, f, "--plain")) {
            plain = true;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .new_session = .{ .conn = conn, .cwd = cwd, .system = system, .persona = persona, .model = model, .quiet = quiet, .private = private, .plain = plain } };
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
            sid = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--image")) {
            image_path = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--allowed-tools")) {
            allowed_csv = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--reasoning")) {
            reasoning = try nextVal(rest, &i);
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

fn parseSkillsArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var cwd: ?[]const u8 = null;
    var show_name: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--cwd")) {
            cwd = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "show")) {
            show_name = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "list") or std.mem.eql(u8, f, "ls")) {
            continue;
        } else if (f.len > 0 and f[0] != '-' and show_name == null) {
            show_name = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .skills = .{ .conn = conn, .cwd = cwd, .show_name = show_name } };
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
            sid = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--branch") or std.mem.eql(u8, f, "-b")) {
            branch = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--image")) {
            image_path = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--tool-mode")) {
            tool_mode = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--allowed-tools")) {
            allowed_tools_csv = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--reasoning")) {
            reasoning_effort = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--max-steps")) {
            max_steps = std.fmt.parseInt(u32, try nextVal(rest, &i), 10) catch return error.InvalidNumber;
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

fn parseChatArgs(rest: []const []const u8) ParseError!Command {
    var talk: ?Speaking = null;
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
    var private = false;
    var plain = false;
    var desktop_mode: ?protocol.desktop.DesktopMode = null;
    var desktop_socket: ?[]const u8 = null;

    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            sid = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--cwd")) {
            cwd = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "-b") or std.mem.eql(u8, f, "--branch")) {
            branch = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--system")) {
            system = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--persona")) {
            persona = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--model")) {
            model = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--reasoning") or std.mem.eql(u8, f, "--thinking")) {
            reasoning = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--tool-mode")) {
            tool_mode = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--allowed-tools")) {
            allowed_tools_csv = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--desktop")) {
            desktop_mode = .live;
        } else if (std.mem.startsWith(u8, f, "--desktop=")) {
            desktop_mode = protocol.desktop.DesktopMode.parse(f["--desktop=".len..]) orelse return error.UnknownFlag;
        } else if (std.mem.eql(u8, f, "--desktop-socket")) {
            desktop_socket = try nextVal(rest, &i);
            if (desktop_mode == null) desktop_mode = .live;
        } else if (std.mem.eql(u8, f, "--thoughts")) {
            show_thoughts = true;
        } else if (std.mem.eql(u8, f, "--private") or std.mem.eql(u8, f, "-p")) {
            private = true;
        } else if (std.mem.eql(u8, f, "--plain")) {
            plain = true;
        } else if (try Speaking.parse(&talk, rest, &i)) {
            continue;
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
        .private = private,
        .plain = plain,
        .desktop_mode = desktop_mode,
        .desktop_socket = desktop_socket,
        .talk = talk,
    } };
}

fn parseModelsArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var action: ModelAction = .list;
    var model_id: ?[]const u8 = null;
    var force = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--force") or std.mem.eql(u8, f, "-f")) {
            force = true;
        } else if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
            return .help;
        } else if (std.mem.startsWith(u8, f, "-")) {
            return error.UnknownFlag;
        } else if (action == .list and (std.mem.eql(u8, f, "use") or std.mem.eql(u8, f, "load") or std.mem.eql(u8, f, "switch"))) {
            action = .use;
            model_id = try nextVal(rest, &i);
        } else if (action == .list and std.mem.eql(u8, f, "unload")) {
            action = .unload;
        } else if (action == .list and (std.mem.eql(u8, f, "list") or std.mem.eql(u8, f, "ls"))) {
            action = .list;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .models = .{
        .conn = conn,
        .action = action,
        .model_id = model_id,
        .force = force,
    } };
}

fn parseVaultArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var opts: vault_cmd.VaultOptions = .{};
    var action_set = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
            return .help;
        } else if (std.mem.eql(u8, f, "--passphrase")) {
            opts.passphrase = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--kek-b64")) {
            opts.kek_b64 = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--slot")) {
            opts.slot_id = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--label")) {
            opts.label = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--os-keyring")) {
            opts.use_os_keyring = true;
        } else if (std.mem.eql(u8, f, "--frozen")) {
            opts.frozen = true;
        } else if (std.mem.eql(u8, f, "--yes")) {
            opts.confirm_yes = true;
        } else if (std.mem.eql(u8, f, "--delete")) {
            opts.delete_orphan = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--ttl")) {
            opts.ttl_seconds = parseDurationSeconds(try nextVal(rest, &i)) orelse return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            opts.session_id = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--kind")) {
            const raw = try nextVal(rest, &i);
            opts.kind = if (std.mem.eql(u8, raw, "passphrase"))
                .passphrase
            else if (std.mem.eql(u8, raw, "os_keyring"))
                .os_keyring
            else if (std.mem.eql(u8, raw, "webauthn_prf"))
                .webauthn_prf
            else
                return error.UnknownFlag;
        } else if (std.mem.startsWith(u8, f, "-")) {
            return error.UnknownFlag;
        } else if (!action_set) {
            action_set = true;
            if (std.mem.eql(u8, f, "status")) {
                opts.action = .status;
            } else if (std.mem.eql(u8, f, "init")) {
                opts.action = .init;
            } else if (std.mem.eql(u8, f, "unlock")) {
                opts.action = .unlock;
            } else if (std.mem.eql(u8, f, "lock")) {
                opts.action = .lock;
            } else if (std.mem.eql(u8, f, "migrate")) {
                opts.action = .migrate;
            } else if (std.mem.eql(u8, f, "add-slot")) {
                opts.action = .add_slot;
            } else if (std.mem.eql(u8, f, "rm-slot")) {
                opts.action = .rm_slot;
            } else if (std.mem.eql(u8, f, "export-session")) {
                opts.action = .export_session;
            } else if (std.mem.eql(u8, f, "grant")) {
                opts.action = .grant;
            } else if (std.mem.eql(u8, f, "grants")) {
                opts.action = .grants;
            } else if (std.mem.eql(u8, f, "revoke")) {
                opts.action = .revoke;
            } else if (std.mem.eql(u8, f, "orphans")) {
                opts.action = .orphans;
            } else {
                return error.UnknownCommand;
            }
        } else if (opts.action == .rm_slot and opts.slot_id == null) {
            opts.slot_id = f;
        } else if (opts.action == .revoke and opts.grant_id == null) {
            opts.grant_id = f;
        } else if ((opts.action == .export_session or opts.action == .grant) and opts.session_id == null) {
            opts.session_id = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .vault = .{ .conn = conn, .opts = opts } };
}

fn parseProfilesArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var model: ?[]const u8 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) return .help;
        if (f.len > 0 and f[0] != '-' and model == null) {
            model = f;
        } else return error.UnknownFlag;
    }
    return .{ .profiles = .{ .conn = conn, .model = model orelse return error.MissingValue } };
}

fn parseSearchArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var query: ?[]const u8 = null;
    var project: ?[]const u8 = null;
    var kind: ?[]const u8 = null;
    var limit: ?usize = null;
    var regex = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) return .help;
        if (std.mem.eql(u8, f, "--project")) {
            project = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--kind")) {
            kind = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--limit")) {
            limit = std.fmt.parseInt(usize, try nextVal(rest, &i), 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--regex")) {
            regex = true;
        } else if (f.len > 0 and f[0] != '-' and query == null) {
            query = f;
        } else return error.UnknownFlag;
    }
    return .{ .search = .{
        .conn = conn,
        .query = query orelse return error.MissingValue,
        .project = project,
        .kind = kind,
        .limit = limit,
        .regex = regex,
    } };
}

fn parseWatchArgs(rest: []const []const u8) ParseError!Command {
    var conn: ConnOpts = .{};
    var sid: ?[]const u8 = null;
    var interval_ms: u64 = 800;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (try tryParseConnFlag(rest, &i, &conn)) continue;
        const f = rest[i];
        if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) return .help;
        if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            sid = try nextVal(rest, &i);
        } else if (std.mem.eql(u8, f, "--interval")) {
            interval_ms = std.fmt.parseInt(u64, try nextVal(rest, &i), 10) catch return error.InvalidNumber;
        } else return error.UnknownFlag;
    }
    return .{ .watch = .{ .conn = conn, .session_id = sid, .interval_ms = interval_ms } };
}

fn parseDurationSeconds(raw: []const u8) ?u64 {
    if (raw.len == 0) return null;
    const last = raw[raw.len - 1];
    const mult: u64 = switch (last) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => 86_400,
        else => 0,
    };
    const num_str = if (mult > 0) raw[0 .. raw.len - 1] else raw;
    const base = std.fmt.parseInt(u64, num_str, 10) catch return null;
    return if (mult > 0) base *| mult else base;
}

test {
    _ = @import("args_test.zig");
}
