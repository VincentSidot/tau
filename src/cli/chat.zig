//! Minimal interactive streaming REPL (`tau chat`) talking to `tau daemon`.
//! Keeps native terminal scrollback/copy-paste, supports `Ctrl+C` live turn
//! cancellation, and exposes neutrino-first controls via slash commands.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http");
const render = @import("render.zig");

const log = std.log.scoped(.chat);
const Allocator = std.mem.Allocator;

const ansi_reset = "\x1b[0m";
const ansi_bold = "\x1b[1m";
const ansi_dim = "\x1b[2m";
const ansi_dim_italic = "\x1b[2;3m";
const ansi_red = "\x1b[31m";
const ansi_green = "\x1b[32m";
const ansi_yellow = "\x1b[33m";
const ansi_cyan = "\x1b[36m";
const ansi_magenta = "\x1b[35m";

/// Startup options for `tau chat`.
pub const ChatOptions = struct {
    endpoint: protocol.Endpoint,
    session_id: ?[]const u8 = null,
    cwd: []const u8 = ".",
    branch: ?[]const u8 = null,
    system: ?[]const u8 = null,
    persona: ?[]const u8 = null,
    model: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_mode: ?[]const u8 = null,
    allowed_tools_csv: ?[]const u8 = null,
    show_thoughts: bool = false,
};

/// Parsed interactive slash command.
pub const SlashCommand = union(enum) {
    help,
    quit,
    thoughts,
    reasoning: ?[]const u8,
    tools,
    allow: ?[]const u8,
    image: struct {
        path: []const u8,
        prompt: ?[]const u8 = null,
    },
    fork: ?[]const u8,
    branch: ?[]const u8,
    distill: ?[]const u8,
    compact: ?[]const u8,
    tree,
    rollback: ?[]const u8,
    vram: ?[]const u8,
    tasks,
    new_session,
    unknown: []const u8,
};

/// Parses a line starting with `/` into a `SlashCommand`.
/// Returns `null` for non-slash lines.
pub fn parseSlashCommand(line: []const u8) ?SlashCommand {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '/') return null;

    const rest_raw = trimmed[1..];
    const sp = std.mem.findAny(u8, rest_raw, " \t");
    const cmd = if (sp) |idx| rest_raw[0..idx] else rest_raw;
    const arg_raw = if (sp) |idx| std.mem.trim(u8, rest_raw[idx + 1 ..], " \t") else "";
    const arg: ?[]const u8 = if (arg_raw.len > 0) arg_raw else null;

    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "?")) return .help;
    if (std.mem.eql(u8, cmd, "quit") or std.mem.eql(u8, cmd, "exit") or std.mem.eql(u8, cmd, "q")) return .quit;
    if (std.mem.eql(u8, cmd, "thoughts") or std.mem.eql(u8, cmd, "think")) return .thoughts;
    if (std.mem.eql(u8, cmd, "reasoning") or std.mem.eql(u8, cmd, "r")) return .{ .reasoning = arg };
    if (std.mem.eql(u8, cmd, "tools")) return .tools;
    if (std.mem.eql(u8, cmd, "allow")) return .{ .allow = arg };
    if (std.mem.eql(u8, cmd, "fork")) return .{ .fork = arg };
    if (std.mem.eql(u8, cmd, "branch") or std.mem.eql(u8, cmd, "b")) return .{ .branch = arg };
    if (std.mem.eql(u8, cmd, "distill")) return .{ .distill = arg };
    if (std.mem.eql(u8, cmd, "compact")) return .{ .compact = arg };
    if (std.mem.eql(u8, cmd, "tree")) return .tree;
    if (std.mem.eql(u8, cmd, "rollback")) return .{ .rollback = arg };
    if (std.mem.eql(u8, cmd, "vram")) return .{ .vram = arg };
    if (std.mem.eql(u8, cmd, "tasks")) return .tasks;
    if (std.mem.eql(u8, cmd, "new")) return .new_session;
    if (std.mem.eql(u8, cmd, "image") or std.mem.eql(u8, cmd, "img")) {
        const a = arg orelse return .{ .unknown = trimmed };
        const p_sp = std.mem.findAny(u8, a, " \t");
        if (p_sp) |idx| {
            const p = a[0..idx];
            const rem = std.mem.trim(u8, a[idx + 1 ..], " \t");
            return .{ .image = .{ .path = p, .prompt = if (rem.len > 0) rem else null } };
        }
        return .{ .image = .{ .path = a, .prompt = null } };
    }
    return .{ .unknown = cmd };
}

/// Signal-safe `SIGINT` flag so `Ctrl+C` cancels an active turn without killing `tau chat`.
const sigint_guard = struct {
    var tripped = std.atomic.Value(bool).init(false);

    fn install() void {
        tripped.store(false, .release);
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const act = std.posix.Sigaction{
                .handler = .{ .handler = handleSigint },
                .mask = std.posix.sigemptyset(),
                .flags = 0, // No SA_RESTART so stdin read() wakes up on Ctrl+C.
            };
            std.posix.sigaction(std.posix.SIG.INT, &act, null);
        }
    }

    fn handleSigint(_: std.posix.SIG) callconv(.c) void {
        tripped.store(true, .release);
    }

    fn consume() bool {
        return tripped.swap(false, .acq_rel);
    }
};

const ChatState = struct {
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    cwd: []const u8,
    system: ?[]const u8,
    persona: ?[]const u8,
    model: ?[]const u8,

    session_id: []u8,
    branch: []u8,
    reasoning: ?[]u8 = null,
    tool_mode: ?[]u8 = null,
    allowed_tools_csv: ?[]u8 = null,
    staged_image: ?[]u8 = null,
    show_thoughts: bool = false,
    event_cursor: u64 = 0,

    fn deinit(self: *ChatState) void {
        self.gpa.free(self.session_id);
        self.gpa.free(self.branch);
        if (self.reasoning) |r| self.gpa.free(r);
        if (self.tool_mode) |m| self.gpa.free(m);
        if (self.allowed_tools_csv) |a| self.gpa.free(a);
        if (self.staged_image) |img| self.gpa.free(img);
    }

    fn setOwnedOpt(self: *ChatState, slot: *?[]u8, val: ?[]const u8) Allocator.Error!void {
        if (slot.*) |old| {
            self.gpa.free(old);
            slot.* = null;
        }
        if (val) |v| {
            slot.* = try self.gpa.dupe(u8, v);
        }
    }

    fn setBranch(self: *ChatState, name: []const u8) Allocator.Error!void {
        const dup = try self.gpa.dupe(u8, name);
        self.gpa.free(self.branch);
        self.branch = dup;
    }

    fn setSession(self: *ChatState, sid: []const u8, branch_name: []const u8) Allocator.Error!void {
        const sid_dup = try self.gpa.dupe(u8, sid);
        errdefer self.gpa.free(sid_dup);
        const br_dup = try self.gpa.dupe(u8, branch_name);
        self.gpa.free(self.session_id);
        self.gpa.free(self.branch);
        self.session_id = sid_dup;
        self.branch = br_dup;
        self.event_cursor = 0;
    }
};

/// Launches the interactive `tau chat` REPL and returns a POSIX exit code.
pub fn run(gpa: Allocator, io: std.Io, opts: ChatOptions) u8 {
    sigint_guard.install();

    var state = initState(gpa, io, opts) orelse return 1;
    defer state.deinit();

    printBanner(&state);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    while (true) {
        pollPendingEvents(&state);
        printPrompt(&state);

        line_buf.clearRetainingCapacity();
        const read_status = readUserMessage(gpa, io, &line_buf);
        switch (read_status) {
            .eof => {
                render.writeStdout(io, "\n");
                break;
            },
            .interrupted => {
                render.writeStdout(io, "\n");
                continue;
            },
            .ok => {},
        }

        const msg = std.mem.trim(u8, line_buf.items, " \t\r\n");
        if (msg.len == 0) continue;

        if (parseSlashCommand(msg)) |cmd| {
            if (!handleSlash(&state, cmd)) break;
            continue;
        }

        sendTurn(&state, msg, null);
    }

    var buf: [160]u8 = undefined;
    const bye = std.mem.print(&buf, "{s}resume with: tau chat -s {s}{s}\n", .{
        ansi_dim, state.session_id, ansi_reset,
    }) catch "\n";
    render.writeStdout(io, bye);
    return 0;
}

fn initState(gpa: Allocator, io: std.Io, opts: ChatOptions) ?ChatState {
    var sid: []u8 = undefined;
    var branch: []u8 = undefined;
    var resumed_nodes: u32 = 0;
    var resumed = false;

    if (opts.session_id) |existing_id| {
        const path = gpa.print("/sessions/{s}", .{existing_id}) catch return null;
        defer gpa.free(path);
        var resp = http.requestJson(gpa, io, opts.endpoint, "GET", path, null) catch |err| {
            reportErr(io, err);
            return null;
        };
        defer resp.deinit(gpa);
        if (resp.status != 200) {
            render.writeStderr(io, "tau chat: session not found: ");
            render.writeStderr(io, existing_id);
            render.writeStderr(io, "\n");
            return null;
        }
        const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
            render.writeStderr(io, "tau chat: malformed session response\n");
            return null;
        };
        defer parsed.deinit();
        sid = gpa.dupe(u8, parsed.value.summary.id) catch return null;
        branch = gpa.dupe(u8, opts.branch orelse parsed.value.summary.branch) catch {
            gpa.free(sid);
            return null;
        };
        resumed_nodes = parsed.value.summary.node_count;
        resumed = true;
    } else {
        const created = createSession(gpa, io, opts.endpoint, opts.cwd, opts.system, opts.persona, opts.model) orelse return null;
        sid = created.id;
        branch = if (opts.branch) |b| blk: {
            gpa.free(created.branch);
            break :blk gpa.dupe(u8, b) catch {
                gpa.free(sid);
                return null;
            };
        } else created.branch;
    }

    var st: ChatState = .{
        .gpa = gpa,
        .io = io,
        .endpoint = opts.endpoint,
        .cwd = opts.cwd,
        .system = opts.system,
        .persona = opts.persona,
        .model = opts.model,
        .session_id = sid,
        .branch = branch,
        .show_thoughts = opts.show_thoughts,
    };
    st.setOwnedOpt(&st.reasoning, opts.reasoning) catch {
        st.deinit();
        return null;
    };
    st.setOwnedOpt(&st.tool_mode, opts.tool_mode) catch {
        st.deinit();
        return null;
    };
    st.setOwnedOpt(&st.allowed_tools_csv, opts.allowed_tools_csv) catch {
        st.deinit();
        return null;
    };
    if (resumed) {
        var buf: [160]u8 = undefined;
        const msg = std.mem.print(&buf, "{s}resumed session {s} ({d} nodes){s}\n", .{
            ansi_dim, st.session_id, resumed_nodes, ansi_reset,
        }) catch "";
        render.writeStdout(io, msg);
    }
    return st;
}

const CreatedSession = struct {
    id: []u8,
    branch: []u8,
};

fn createSession(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    cwd: []const u8,
    system: ?[]const u8,
    persona: ?[]const u8,
    model: ?[]const u8,
) ?CreatedSession {
    const body = std.json.Stringify.valueAlloc(gpa, protocol.CreateSessionRequest{
        .cwd = cwd,
        .system = system,
        .persona = persona,
        .model = model,
    }, .{ .emit_null_optional_fields = false }) catch return null;
    defer gpa.free(body);

    var resp = http.requestJson(gpa, io, endpoint, "POST", "/sessions", body) catch |err| {
        reportErr(io, err);
        return null;
    };
    defer resp.deinit(gpa);
    if (resp.status != 200 and resp.status != 201) {
        render.writeStderr(io, "tau chat: failed to create session: ");
        render.writeStderr(io, resp.body);
        render.writeStderr(io, "\n");
        return null;
    }
    const parsed = std.json.parseFromSlice(protocol.SessionSummary, gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStderr(io, "tau chat: malformed create-session response\n");
        return null;
    };
    defer parsed.deinit();
    const id = gpa.dupe(u8, parsed.value.id) catch return null;
    const br = gpa.dupe(u8, parsed.value.branch) catch {
        gpa.free(id);
        return null;
    };
    return .{ .id = id, .branch = br };
}

fn printBanner(st: *const ChatState) void {
    var buf: [512]u8 = undefined;
    const r_lbl = st.reasoning orelse "default";
    const t_lbl = if (st.tool_mode) |m| m else if (st.allowed_tools_csv) |a| a else "all";
    const line = std.mem.print(
        &buf,
        "{s}{s}tau chat{s} · session={s} · branch={s} · cwd={s}\n{s}reasoning={s} · tools={s} · thoughts={s} · /help for commands · Ctrl+C cancels turn · Ctrl+D quits{s}\n\n",
        .{
            ansi_bold,
            ansi_cyan,
            ansi_reset,
            st.session_id,
            st.branch,
            st.cwd,
            ansi_dim,
            r_lbl,
            t_lbl,
            if (st.show_thoughts) "on" else "off",
            ansi_reset,
        },
    ) catch "tau chat\n\n";
    render.writeStdout(st.io, line);
}

fn printPrompt(st: *const ChatState) void {
    var buf: [256]u8 = undefined;
    var fbs: std.ArrayList(u8) = .empty;
    defer fbs.deinit(st.gpa);

    fbs.appendSlice(st.gpa, st.branch) catch return;
    if (st.reasoning) |r| {
        fbs.appendSlice(st.gpa, "·") catch return;
        fbs.appendSlice(st.gpa, r) catch return;
    }
    if (st.tool_mode) |m| {
        fbs.appendSlice(st.gpa, "·tools:") catch return;
        fbs.appendSlice(st.gpa, m) catch return;
    } else if (st.allowed_tools_csv) |a| {
        fbs.appendSlice(st.gpa, "·") catch return;
        fbs.appendSlice(st.gpa, a) catch return;
    }
    if (st.staged_image != null) {
        fbs.appendSlice(st.gpa, "·img") catch return;
    }

    const prompt = std.mem.print(&buf, "{s}{s}tau{s} {s}[{s}]{s} › ", .{
        ansi_bold, ansi_cyan, ansi_reset, ansi_dim, fbs.items, ansi_reset,
    }) catch "tau › ";
    render.writeStdout(st.io, prompt);
}

const ReadStatus = enum { ok, eof, interrupted };

/// Reads a user message from stdin; trailing `\` continues onto the next line.
fn readUserMessage(gpa: Allocator, io: std.Io, out: *std.ArrayList(u8)) ReadStatus {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);

    while (true) {
        line.clearRetainingCapacity();
        const st = readSingleLine(gpa, &line);
        switch (st) {
            .eof => return if (out.items.len > 0) .ok else .eof,
            .interrupted => {
                out.clearRetainingCapacity();
                return .interrupted;
            },
            .ok => {},
        }
        if (line.items.len > 0 and line.items[line.items.len - 1] == '\\') {
            out.appendSlice(gpa, line.items[0 .. line.items.len - 1]) catch return .eof;
            out.append(gpa, '\n') catch return .eof;
            render.writeStdout(io, ansi_dim ++ "... › " ++ ansi_reset);
            continue;
        }
        out.appendSlice(gpa, line.items) catch return .eof;
        return .ok;
    }
}

fn readSingleLine(gpa: Allocator, out: *std.ArrayList(u8)) ReadStatus {
    var ch: [1]u8 = undefined;
    while (true) {
        if (sigint_guard.consume()) return .interrupted;
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const rc = std.posix.system.read(0, &ch, 1);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return if (out.items.len > 0) .ok else .eof;
                    if (ch[0] == '\n') return .ok;
                    if (ch[0] != '\r') out.append(gpa, ch[0]) catch return .eof;
                },
                .INTR => {
                    _ = sigint_guard.consume();
                    return .interrupted;
                },
                else => return .eof,
            }
        } else {
            return .eof;
        }
    }
}

fn handleSlash(st: *ChatState, cmd: SlashCommand) bool {
    switch (cmd) {
        .quit => return false,
        .help => {
            render.writeStdout(st.io, chat_help_text);
            return true;
        },
        .thoughts => {
            st.show_thoughts = !st.show_thoughts;
            var buf: [64]u8 = undefined;
            const msg = std.mem.print(&buf, "{s}thoughts: {s}{s}\n", .{
                ansi_dim, if (st.show_thoughts) "on" else "off", ansi_reset,
            }) catch "\n";
            render.writeStdout(st.io, msg);
            return true;
        },
        .reasoning => |arg_opt| {
            const val = arg_opt orelse {
                var buf: [96]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}reasoning={s} (use: /reasoning off|low|medium|high|xhigh|default){s}\n", .{
                    ansi_dim, st.reasoning orelse "default", ansi_reset,
                }) catch "\n";
                render.writeStdout(st.io, msg);
                return true;
            };
            const next: ?[]const u8 = if (std.mem.eql(u8, val, "default") or std.mem.eql(u8, val, "auto")) null else val;
            st.setOwnedOpt(&st.reasoning, next) catch return true;
            var buf: [96]u8 = undefined;
            const msg = std.mem.print(&buf, "{s}reasoning set to {s} (KV prefix preserved){s}\n", .{
                ansi_dim, st.reasoning orelse "default", ansi_reset,
            }) catch "\n";
            render.writeStdout(st.io, msg);
            return true;
        },
        .tools => {
            const enc = protocol.urlEncode(st.gpa, st.cwd) catch return true;
            defer st.gpa.free(enc);
            const path = st.gpa.print("/tools?cwd={s}", .{enc}) catch return true;
            defer st.gpa.free(path);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            if (resp.status == 200) {
                render.printToolsTable(st.gpa, st.io, resp.body);
            } else {
                render.writeStderr(st.io, resp.body);
                render.writeStderr(st.io, "\n");
            }
            return true;
        },
        .allow => |arg_opt| {
            const val = arg_opt orelse {
                var buf: [128]u8 = undefined;
                const cur = if (st.tool_mode) |m| m else if (st.allowed_tools_csv) |a| a else "all";
                const msg = std.mem.print(&buf, "{s}tools={s} (use: /allow all | /allow none | /allow read,edit){s}\n", .{
                    ansi_dim, cur, ansi_reset,
                }) catch "\n";
                render.writeStdout(st.io, msg);
                return true;
            };
            if (std.mem.eql(u8, val, "all")) {
                st.setOwnedOpt(&st.tool_mode, null) catch return true;
                st.setOwnedOpt(&st.allowed_tools_csv, null) catch return true;
            } else if (std.mem.eql(u8, val, "none")) {
                st.setOwnedOpt(&st.tool_mode, "none") catch return true;
                st.setOwnedOpt(&st.allowed_tools_csv, null) catch return true;
            } else {
                st.setOwnedOpt(&st.tool_mode, null) catch return true;
                st.setOwnedOpt(&st.allowed_tools_csv, val) catch return true;
            }
            var buf: [128]u8 = undefined;
            const cur = if (st.tool_mode) |m| m else if (st.allowed_tools_csv) |a| a else "all";
            const msg = std.mem.print(&buf, "{s}tools set to {s} (KV prefix preserved){s}\n", .{
                ansi_dim, cur, ansi_reset,
            }) catch "\n";
            render.writeStdout(st.io, msg);
            return true;
        },
        .image => |img| {
            if (img.prompt) |p| {
                sendTurn(st, p, img.path);
            } else {
                st.setOwnedOpt(&st.staged_image, img.path) catch return true;
                var buf: [256]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}staged image: {s} (will attach to next message){s}\n", .{
                    ansi_dim, img.path, ansi_reset,
                }) catch "\n";
                render.writeStdout(st.io, msg);
            }
            return true;
        },
        .fork => |name_opt| {
            const path = st.gpa.print("/sessions/{s}/fork", .{st.session_id}) catch return true;
            defer st.gpa.free(path);
            const body = std.json.Stringify.valueAlloc(st.gpa, protocol.ForkRequest{ .name = name_opt }, .{
                .emit_null_optional_fields = false,
            }) catch return true;
            defer st.gpa.free(body);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            if (resp.status != 200) {
                render.writeStderr(st.io, resp.body);
                render.writeStderr(st.io, "\n");
                return true;
            }
            const parsed = std.json.parseFromSlice(protocol.ForkResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return true;
            defer parsed.deinit();
            st.setBranch(parsed.value.branch) catch return true;
            var buf: [160]u8 = undefined;
            const msg = std.mem.print(&buf, "{s}forked & switched to branch '{s}' (head={s}){s}\n", .{
                ansi_green, parsed.value.branch, parsed.value.head, ansi_reset,
            }) catch "\n";
            render.writeStdout(st.io, msg);
            return true;
        },
        .branch => |name_opt| {
            if (name_opt) |name| {
                st.setBranch(name) catch return true;
                var buf: [128]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}switched to branch '{s}'{s}\n", .{
                    ansi_dim, st.branch, ansi_reset,
                }) catch "\n";
                render.writeStdout(st.io, msg);
                return true;
            }
            const path = st.gpa.print("/sessions/{s}", .{st.session_id}) catch return true;
            defer st.gpa.free(path);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return true;
            defer parsed.deinit();
            var buf: [160]u8 = undefined;
            for (parsed.value.branches) |br| {
                const mark: []const u8 = if (std.mem.eql(u8, br.name, st.branch)) "*" else " ";
                const line = std.mem.print(&buf, "{s} {s}\thead={s}\n", .{ mark, br.name, br.head }) catch continue;
                render.writeStdout(st.io, line);
            }
            return true;
        },
        .distill => |task_opt| {
            const task = task_opt orelse {
                render.writeStderr(st.io, "usage: /distill <task>\n");
                return true;
            };
            runDistillCmd(st, task);
            return true;
        },
        .compact => |instr_opt| {
            const path = st.gpa.print("/sessions/{s}/compact", .{st.session_id}) catch return true;
            defer st.gpa.free(path);
            const body = std.json.Stringify.valueAlloc(st.gpa, protocol.CompactRequest{ .instructions = instr_opt }, .{
                .emit_null_optional_fields = false,
            }) catch return true;
            defer st.gpa.free(body);
            render.writeStdout(st.io, ansi_dim ++ "compacting..." ++ ansi_reset ++ "\n");
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            if (resp.status != 200) {
                render.writeStderr(st.io, resp.body);
                render.writeStderr(st.io, "\n");
                return true;
            }
            const parsed = std.json.parseFromSlice(protocol.CompactResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return true;
            defer parsed.deinit();
            var buf: [256]u8 = undefined;
            const hdr = std.mem.print(&buf, "{s}compacted head={s} ns:{s}->{s} evicted={}{s}\n", .{
                ansi_green, parsed.value.head, parsed.value.old_namespace, parsed.value.new_namespace, parsed.value.evicted_cache, ansi_reset,
            }) catch "\n";
            render.writeStdout(st.io, hdr);
            render.writeStdout(st.io, parsed.value.summary);
            render.writeStdout(st.io, "\n");
            return true;
        },
        .tree => {
            const path = st.gpa.print("/sessions/{s}", .{st.session_id}) catch return true;
            defer st.gpa.free(path);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return true;
            defer parsed.deinit();
            var buf: [320]u8 = undefined;
            for (parsed.value.nodes) |n| {
                const mark: []const u8 = if (std.mem.eql(u8, n.id, parsed.value.summary.head)) "*" else " ";
                const parent = n.parent orelse "-";
                const raw = n.content orelse n.tool_name orelse "";
                const preview = firstLineClip(raw, 60);
                const line = std.mem.print(&buf, "{s} {s}\t<- {s}\t[{s}]\t{s}\n", .{
                    mark, n.id, parent, @tagName(n.kind), preview,
                }) catch continue;
                render.writeStdout(st.io, line);
            }
            return true;
        },
        .rollback => |node_opt| {
            const nid = node_opt orelse {
                render.writeStderr(st.io, "usage: /rollback <node_id>\n");
                return true;
            };
            const path = st.gpa.print("/sessions/{s}/rollback", .{st.session_id}) catch return true;
            defer st.gpa.free(path);
            const body = std.json.Stringify.valueAlloc(st.gpa, protocol.RollbackRequest{ .node_id = nid }, .{}) catch return true;
            defer st.gpa.free(body);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            render.writeStdout(st.io, resp.body);
            render.writeStdout(st.io, "\n");
            return true;
        },
        .vram => |arg_opt| {
            var body_owned: ?[]u8 = null;
            defer if (body_owned) |b| st.gpa.free(b);
            var method: []const u8 = "GET";
            if (arg_opt) |raw| {
                const mib = std.fmt.parseInt(u64, raw, 10) catch {
                    render.writeStderr(st.io, "usage: /vram [<ceiling_mib>]\n");
                    return true;
                };
                const Payload = struct { vram_ceiling_mib: u64 };
                body_owned = std.json.Stringify.valueAlloc(st.gpa, Payload{ .vram_ceiling_mib = mib }, .{}) catch return true;
                method = "POST";
            }
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, method, "/vram", body_owned) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            render.writeStdout(st.io, resp.body);
            render.writeStdout(st.io, "\n");
            return true;
        },
        .tasks => {
            const path = st.gpa.print("/tasks?session={s}", .{st.session_id}) catch return true;
            defer st.gpa.free(path);
            var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
                reportErr(st.io, err);
                return true;
            };
            defer resp.deinit(st.gpa);
            const parsed = std.json.parseFromSlice(protocol.TasksListResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
                render.writeStdout(st.io, resp.body);
                render.writeStdout(st.io, "\n");
                return true;
            };
            defer parsed.deinit();
            if (parsed.value.tasks.len == 0) {
                render.writeStdout(st.io, ansi_dim ++ "(no background tasks)" ++ ansi_reset ++ "\n");
                return true;
            }
            var buf: [320]u8 = undefined;
            for (parsed.value.tasks) |t| {
                const line = std.mem.print(&buf, "{s}\t[{s}]\tsteps={d}\t{s}\n", .{
                    t.id, @tagName(t.status), t.steps, firstLineClip(t.goal, 60),
                }) catch continue;
                render.writeStdout(st.io, line);
            }
            return true;
        },
        .new_session => {
            const created = createSession(st.gpa, st.io, st.endpoint, st.cwd, st.system, st.persona, st.model) orelse return true;
            defer {
                st.gpa.free(created.id);
                st.gpa.free(created.branch);
            }
            st.setSession(created.id, created.branch) catch return true;
            st.setOwnedOpt(&st.staged_image, null) catch return true;
            var buf: [160]u8 = undefined;
            const msg = std.mem.print(&buf, "{s}started fresh session {s}{s}\n", .{
                ansi_green, st.session_id, ansi_reset,
            }) catch "\n";
            render.writeStdout(st.io, msg);
            return true;
        },
        .unknown => |name| {
            var buf: [160]u8 = undefined;
            const msg = std.mem.print(&buf, "{s}unknown command '/{s}' (try /help){s}\n", .{
                ansi_yellow, name, ansi_reset,
            }) catch "unknown command\n";
            render.writeStdout(st.io, msg);
            return true;
        },
    }
}

fn runDistillCmd(st: *ChatState, task: []const u8) void {
    var allowed_list: std.ArrayList([]const u8) = .empty;
    defer allowed_list.deinit(st.gpa);
    if (st.allowed_tools_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |item| {
            const t = std.mem.trim(u8, item, " \t");
            if (t.len > 0) allowed_list.append(st.gpa, t) catch return;
        }
    }
    const body = std.json.Stringify.valueAlloc(st.gpa, protocol.DistillRequest{
        .task = task,
        .allowed_tools = if (st.allowed_tools_csv != null) allowed_list.items else null,
        .reasoning_effort = st.reasoning,
    }, .{ .emit_null_optional_fields = false }) catch return;
    defer st.gpa.free(body);

    const path = st.gpa.print("/sessions/{s}/distill", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    render.writeStdout(st.io, ansi_dim ++ "distilling in isolated fork..." ++ ansi_reset ++ "\n");
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
        reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    if (resp.status != 200) {
        render.writeStderr(st.io, resp.body);
        render.writeStderr(st.io, "\n");
        return;
    }
    const parsed = std.json.parseFromSlice(protocol.DistillResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(st.io, resp.body);
        render.writeStdout(st.io, "\n");
        return;
    };
    defer parsed.deinit();
    var buf: [160]u8 = undefined;
    const hdr = std.mem.print(&buf, "{s}[distill steps={d} head={s}]{s}\n", .{
        ansi_magenta, parsed.value.steps, parsed.value.head, ansi_reset,
    }) catch "";
    render.writeStdout(st.io, hdr);
    render.writeStdout(st.io, parsed.value.summary);
    render.writeStdout(st.io, "\n\n");
}

const ChatSseRenderer = struct {
    gpa: Allocator,
    io: std.Io,
    show_thoughts: bool,
    start_ns: i96,
    in_thought: bool = false,
    thought_indicator_shown: bool = false,
    thought_chars: usize = 0,
    in_delta: bool = false,
    had_error: bool = false,

    fn endThoughtBlock(self: *ChatSseRenderer) void {
        if (self.in_thought) {
            render.writeStdout(self.io, ansi_reset ++ "\n");
            self.in_thought = false;
        } else if (self.thought_indicator_shown) {
            render.writeStdout(self.io, "\r\x1b[2K");
            self.thought_indicator_shown = false;
        }
    }

    fn onLine(ctx: *anyopaque, json_line: []const u8) void {
        const self: *ChatSseRenderer = @ptrCast(@alignCast(ctx));
        const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const ev = parsed.value;
        switch (ev.type) {
            .reasoning => {
                const t = ev.text orelse return;
                self.thought_chars += t.len;
                if (self.show_thoughts) {
                    if (!self.in_thought) {
                        render.writeStdout(self.io, ansi_dim_italic);
                        self.in_thought = true;
                    }
                    render.writeStdout(self.io, t);
                } else if (!self.thought_indicator_shown and !self.in_delta) {
                    render.writeStdout(self.io, ansi_dim ++ "thinking..." ++ ansi_reset);
                    self.thought_indicator_shown = true;
                }
            },
            .delta => {
                const t = ev.text orelse return;
                self.endThoughtBlock();
                render.writeStdout(self.io, t);
                self.in_delta = true;
            },
            .tool_start, .tool_call_request => {
                self.endThoughtBlock();
                if (self.in_delta) {
                    render.writeStdout(self.io, "\n");
                    self.in_delta = false;
                }
                var buf: [320]u8 = undefined;
                const args_preview = firstLineClip(ev.arguments orelse "", 120);
                const msg = std.mem.print(&buf, "{s}{s}▶ {s}{s}{s}({s}){s}\n", .{
                    ansi_bold, ansi_cyan, ev.name orelse "?", ansi_reset, ansi_dim, args_preview, ansi_reset,
                }) catch "[tool]\n";
                render.writeStdout(self.io, msg);
            },
            .usage => {},
            .tool_end => {
                const code = ev.exit_code orelse 0;
                const col = if (code == 0) ansi_green else ansi_red;
                const icon = if (code == 0) "✓" else "✗";
                var buf: [160]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}{s} {s} (exit={d}){s}\n", .{
                    col, icon, ev.name orelse "?", code, ansi_reset,
                }) catch "[tool done]\n";
                render.writeStdout(self.io, msg);
            },
            .turn_done => {
                self.endThoughtBlock();
                if (self.in_delta) render.writeStdout(self.io, "\n");
                const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
                const dt_ms: u64 = if (now_ns > self.start_ns) @intCast(@divTrunc(now_ns - self.start_ns, 1_000_000)) else 0;
                const prompt_toks = ev.prompt_tokens orelse 0;
                const cached_toks = ev.cached_tokens orelse 0;
                const pct: u64 = if (prompt_toks > 0) @min(@as(u64, 100), (cached_toks * 100) / prompt_toks) else 0;
                var buf: [224]u8 = undefined;
                const msg = std.mem.print(
                    &buf,
                    "{s}[head={s} steps={d} prompt={d} cached={d} ({d}%) gen={d} {d}.{d}s]{s}\n\n",
                    .{
                        ansi_dim,
                        ev.head orelse "?",
                        ev.steps orelse 0,
                        prompt_toks,
                        cached_toks,
                        pct,
                        ev.completion_tokens orelse 0,
                        dt_ms / 1000,
                        (dt_ms % 1000) / 100,
                        ansi_reset,
                    },
                ) catch "\n";
                render.writeStdout(self.io, msg);
            },
            .task_done => {
                var buf: [320]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}[task:{s} {s}]{s} {s}\n", .{
                    ansi_magenta,
                    ev.task_id orelse "?",
                    ev.status orelse "done",
                    ansi_reset,
                    firstLineClip(ev.text orelse ev.message orelse "", 180),
                }) catch "[task]\n";
                render.writeStdout(self.io, msg);
            },
            .@"error" => {
                self.endThoughtBlock();
                self.had_error = true;
                var buf: [320]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}error: {s}{s}\n\n", .{
                    ansi_red, ev.message orelse "unknown error", ansi_reset,
                }) catch "error\n";
                render.writeStderr(self.io, msg);
            },
        }
    }
};

const TurnWorkerCtx = struct {
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    path: []const u8,
    body: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    done_flag: *std.atomic.Value(bool),
    renderer: *ChatSseRenderer,
    err_out: ?http.ClientError = null,
};

fn turnWorkerMain(ctx: *TurnWorkerCtx) void {
    defer ctx.done_flag.store(true, .release);
    http.postSseCancelable(
        ctx.gpa,
        ctx.io,
        ctx.endpoint,
        ctx.path,
        ctx.body,
        ctx.cancel_flag,
        .{ .ctx = ctx.renderer, .onJsonLineFn = ChatSseRenderer.onLine },
    ) catch |err| {
        ctx.err_out = err;
    };
}

fn sendTurn(st: *ChatState, content: []const u8, inline_image: ?[]const u8) void {
    sendTurnWithSource(st, content, inline_image, null, null);
}

fn sendTurnWithSource(
    st: *ChatState,
    content: []const u8,
    inline_image: ?[]const u8,
    source: ?[]const u8,
    task_id: ?[]const u8,
) void {
    var owned_img: ?[]u8 = null;
    defer if (owned_img) |im| st.gpa.free(im);
    var imgs_slice: []const []const u8 = &.{};
    var img_arr: [1][]const u8 = undefined;

    const effective_img = inline_image orelse st.staged_image;
    if (effective_img) |img_path| {
        owned_img = render.encodeImageFileToDataUri(st.gpa, st.io, img_path) catch {
            render.writeStderr(st.io, ansi_red ++ "tau chat: failed to read image file: " ++ ansi_reset);
            render.writeStderr(st.io, img_path);
            render.writeStderr(st.io, "\n");
            return;
        };
        img_arr[0] = owned_img.?;
        imgs_slice = &img_arr;
        if (inline_image == null) {
            st.setOwnedOpt(&st.staged_image, null) catch |err| {
                log.warn("clear staged image failed: {t}", .{err});
            };
        }
    }

    var allowed_list: std.ArrayList([]const u8) = .empty;
    defer allowed_list.deinit(st.gpa);
    if (st.allowed_tools_csv) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |item| {
            const t = std.mem.trim(u8, item, " \t");
            if (t.len > 0) allowed_list.append(st.gpa, t) catch return;
        }
    }

    const body = std.json.Stringify.valueAlloc(st.gpa, protocol.TurnRequest{
        .content = content,
        .images = imgs_slice,
        .branch = st.branch,
        .tool_mode = st.tool_mode,
        .allowed_tools = if (st.allowed_tools_csv != null) allowed_list.items else null,
        .reasoning_effort = st.reasoning,
        .source = source,
        .task_id = task_id,
    }, .{ .emit_null_optional_fields = false }) catch return;
    defer st.gpa.free(body);

    const path = st.gpa.print("/sessions/{s}/turns", .{st.session_id}) catch return;
    defer st.gpa.free(path);

    _ = sigint_guard.consume();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var done_flag = std.atomic.Value(bool).init(false);
    var renderer: ChatSseRenderer = .{
        .gpa = st.gpa,
        .io = st.io,
        .show_thoughts = st.show_thoughts,
        .start_ns = std.Io.Clock.awake.now(st.io).nanoseconds,
    };
    var ctx: TurnWorkerCtx = .{
        .gpa = st.gpa,
        .io = st.io,
        .endpoint = st.endpoint,
        .path = path,
        .body = body,
        .cancel_flag = &cancel_flag,
        .done_flag = &done_flag,
        .renderer = &renderer,
    };

    const worker = std.Thread.spawn(.{}, turnWorkerMain, .{&ctx}) catch {
        turnWorkerMain(&ctx);
        if (ctx.err_out) |err| reportErr(st.io, err);
        return;
    };

    var cancelled = false;
    while (!done_flag.load(.acquire)) {
        if (sigint_guard.consume() and !cancelled) {
            cancelled = true;
            cancel_flag.store(true, .release);
            sendCancel(st);
        }
        st.io.sleep(.fromMilliseconds(25), .awake) catch break;
    }
    worker.join();

    if (cancelled) {
        renderer.endThoughtBlock();
        render.writeStdout(st.io, "\n" ++ ansi_yellow ++ "[cancelled]" ++ ansi_reset ++ "\n\n");
    } else if (ctx.err_out) |err| {
        renderer.endThoughtBlock();
        reportErr(st.io, err);
    }
}

fn sendCancel(st: *const ChatState) void {
    const path = st.gpa.print("/sessions/{s}/cancel", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    if (http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, "{}")) |*r_const| {
        var r = r_const.*;
        r.deinit(st.gpa);
    } else |err| {
        log.warn("chat cancel notify failed: {t}", .{err});
    }
}

fn pollPendingEvents(st: *ChatState) void {
    const path = st.gpa.print("/sessions/{s}/events?after={d}&wait_ms=0", .{ st.session_id, st.event_cursor }) catch return;
    defer st.gpa.free(path);

    const WakeupItem = struct {
        task_id: []u8,
        content: []u8,

        fn deinit(self: *@This(), gpa: Allocator) void {
            gpa.free(self.task_id);
            gpa.free(self.content);
        }
    };

    const Collector = struct {
        st: *ChatState,
        wakeups: std.ArrayList(WakeupItem) = .empty,

        fn onLine(ctx: *anyopaque, json_line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.st.gpa, json_line, .{ .ignore_unknown_fields = true }) catch return;
            defer parsed.deinit();
            const ev = parsed.value;
            self.st.event_cursor += 1;
            if (ev.type == .task_done) {
                const tid = ev.task_id orelse "task";
                const status = ev.status orelse "done";
                const summary = ev.text orelse ev.message orelse "tâche terminée";
                var buf: [320]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}⚡ [async task:{s} {s}]{s} {s}\n", .{
                    ansi_magenta,
                    tid,
                    status,
                    ansi_reset,
                    firstLineClip(summary, 200),
                }) catch return;
                render.writeStdout(self.st.io, msg);

                const tid_dup = self.st.gpa.dupe(u8, tid) catch return;
                const body = self.st.gpa.print(
                    "[async task {s} ({s}) completed — terminal result; summarize for the user without re-delegating]\n{s}",
                    .{ tid, status, summary },
                ) catch {
                    self.st.gpa.free(tid_dup);
                    return;
                };
                self.wakeups.append(self.st.gpa, .{ .task_id = tid_dup, .content = body }) catch {
                    self.st.gpa.free(tid_dup);
                    self.st.gpa.free(body);
                };
            }
        }
    };
    var col: Collector = .{ .st = st };
    defer {
        for (col.wakeups.items) |*w| w.deinit(st.gpa);
        col.wakeups.deinit(st.gpa);
    }
    http.getSse(st.gpa, st.io, st.endpoint, path, .{
        .ctx = &col,
        .onJsonLineFn = Collector.onLine,
    }) catch |err| {
        log.warn("chat event poll failed: {t}", .{err});
    };

    // Route completed async tasks back to the main model (`#76`) so results persist
    // into session history + KV cache and are synthesized cleanly.
    for (col.wakeups.items) |w| {
        sendTurnWithSource(st, w.content, null, "task", w.task_id);
    }
}

fn firstLineClip(raw: []const u8, max_len: usize) []const u8 {
    const nl = std.mem.findAny(u8, raw, "\r\n") orelse raw.len;
    const line = raw[0..nl];
    return line[0..@min(line.len, max_len)];
}

fn reportErr(io: std.Io, err: http.ClientError) void {
    render.writeStderr(io, ansi_red);
    render.writeStderr(io, switch (err) {
        error.DaemonNotRunning => "tau chat: daemon is not running (start with: tau daemon)\n",
        error.SocketPathTooLong => "tau chat: Unix socket path exceeds 108 bytes\n",
        error.InvalidAddress => "tau chat: invalid daemon host address\n",
        error.MalformedResponse => "tau chat: malformed HTTP response from daemon\n",
        error.HttpError => "tau chat: daemon returned an HTTP error\n",
        error.IoFailed => "tau chat: communication error with daemon\n",
        error.OutOfMemory => "tau chat: out of memory\n",
    });
    render.writeStderr(io, ansi_reset);
}

const chat_help_text =
    \\Slash commands:
    \\  /thoughts                  toggle live reasoning trace
    \\  /reasoning <lvl|default>   set reasoning effort (off|low|medium|high|xhigh) without KV reset
    \\  /tools                     list tools registered in daemon
    \\  /allow <all|none|a,b>      mask/unmask tools on the fly without KV reset
    \\  /image <path> [prompt]     attach an image (stages for next turn or sends immediately)
    \\  /fork [name]               fork current head to a new branch & switch to it
    \\  /branch [name]             list branches or switch active branch
    \\  /distill <task>            run an isolated fork_distill exploration
    \\  /compact [instructions]    compact session & evict old KV cache namespace
    \\  /tree                      show session node tree
    \\  /rollback <node_id>        rewind branch head to a previous node
    \\  /vram [ceiling_mib]        inspect VRAM or adjust ceiling
    \\  /tasks                     list async delegate_async tasks
    \\  /new                       start a fresh session
    \\  /quit                      exit (session stays alive in daemon)
    \\
    \\Tips: end a line with '\' for multiline input, Ctrl+C cancels a running turn.
    \\
;

test "parseSlashCommand parses all core commands" {
    try std.testing.expect(parseSlashCommand("hello world") == null);
    try std.testing.expectEqual(SlashCommand.help, parseSlashCommand("/help").?);
    try std.testing.expectEqual(SlashCommand.quit, parseSlashCommand("  /q  ").?);
    try std.testing.expectEqual(SlashCommand.thoughts, parseSlashCommand("/thoughts").?);

    const r = parseSlashCommand("/reasoning off").?;
    try std.testing.expectEqualStrings("off", r.reasoning.?);

    const a = parseSlashCommand("/allow read,edit").?;
    try std.testing.expectEqualStrings("read,edit", a.allow.?);

    const img1 = parseSlashCommand("/image shot.png").?;
    try std.testing.expectEqualStrings("shot.png", img1.image.path);
    try std.testing.expect(img1.image.prompt == null);

    const img2 = parseSlashCommand("/image shot.png Describe this error").?;
    try std.testing.expectEqualStrings("shot.png", img2.image.path);
    try std.testing.expectEqualStrings("Describe this error", img2.image.prompt.?);

    const fk = parseSlashCommand("/fork exp-1").?;
    try std.testing.expectEqualStrings("exp-1", fk.fork.?);

    const dst = parseSlashCommand("/distill find all TODOs").?;
    try std.testing.expectEqualStrings("find all TODOs", dst.distill.?);

    const unk = parseSlashCommand("/bogus 123").?;
    try std.testing.expectEqualStrings("bogus", unk.unknown);
}
