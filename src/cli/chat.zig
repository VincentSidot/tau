//! Minimal interactive streaming REPL (`tau chat`) talking to `tau daemon`.
//! Keeps native terminal scrollback/copy-paste, supports `Ctrl+C` live turn
//! cancellation, and exposes neutrino-first controls via slash commands.

const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const render = @import("render.zig");
const Doors = @import("doors.zig").Doors;
const chat_lend = @import("chat_lend.zig");
const chat_sessions = @import("chat_sessions.zig");
const Speaking = @import("talk_choices.zig").Asked;
/// Thin client-side IPC bridge to `tau-desktop` (`#41`).
pub const chat_desktop = @import("chat_desktop.zig");
/// Raw-mode interactive TUI frontend for `tau chat`.
pub const chat_tui = @import("chat_tui.zig");
/// Interactive slash command parser and handlers.
pub const slash = @import("slash.zig");
/// Re-exported parsed slash command type.
pub const SlashCommand = slash.SlashCommand;
/// Re-exported slash command parser.
pub const parseSlashCommand = slash.parseSlashCommand;

const log = std.log.scoped(.chat);
const Allocator = std.mem.Allocator;
const ansi = tui.ansi;

/// Startup options for `tau chat`.
pub const ChatOptions = struct {
    endpoint: protocol.Endpoint,
    session_id: ?[]const u8 = null,
    cwd: []const u8 = ".",
    /// The folder was asked for: without it nothing is started somewhere else.
    cwd_chosen: bool = false,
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
    doors: Doors = .{},
    lend: chat_lend.Env = .{},
    term_env: tui.term.TermEnv = .{},
    /// It starts with a conversation.
    talk: ?Speaking = null,
    /// Where the choices of a conversation are kept.
    choices: ?[]const u8 = null,
};

/// Signal-safe `SIGINT` flag so `Ctrl+C` cancels an active turn without killing `tau chat`.
const sigint_guard = struct {
    // zlinter-disable-next-line no_global_vars - POSIX signal handler requires async-signal-safe static atomic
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

/// Mutable interactive REPL session state shared with `slash.zig`.
pub const ChatState = struct {
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    /// Where the command was started, or the folder it was given.
    cwd: []const u8,
    /// The folder of this session as the daemon has it, and the one chosen for the next threads.
    session_cwd: ?[]u8 = null,
    chosen_cwd: ?[]u8 = null,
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
    private: bool = false,
    plain: bool = false,
    /// This window made the session.
    fresh: bool = false,
    desktop_mode: ?protocol.desktop.DesktopMode = null,
    desktop_socket: ?[]u8 = null,
    event_cursor: u64 = 0,
    term_env: tui.term.TermEnv = .{},
    doors: Doors = .{},
    lend: chat_lend.Env = .{},
    talk: ?Speaking = null,
    choices: ?[]const u8 = null,
    /// The session is one of tau-imagine: it gets what is said, and draws.
    draws: bool = false,

    /// Releases all owned session/option strings.
    pub fn deinit(self: *ChatState) void {
        self.gpa.free(self.session_id);
        self.gpa.free(self.branch);
        if (self.reasoning) |r| self.gpa.free(r);
        if (self.tool_mode) |m| self.gpa.free(m);
        if (self.allowed_tools_csv) |a| self.gpa.free(a);
        if (self.staged_image) |img| self.gpa.free(img);
        if (self.session_cwd) |c| self.gpa.free(c);
        if (self.chosen_cwd) |c| self.gpa.free(c);
        if (self.desktop_socket) |ds| self.gpa.free(ds);
    }

    /// Where tau works in this session.
    pub fn folder(self: *const ChatState) []const u8 {
        return self.session_cwd orelse self.newFolder();
    }

    /// Where the next thread will work.
    pub fn newFolder(self: *const ChatState) []const u8 {
        return self.chosen_cwd orelse self.cwd;
    }

    /// Replaces an optional owned string field with a duplicate of `val`.
    pub fn setOwnedOpt(self: *ChatState, slot: *?[]u8, val: ?[]const u8) Allocator.Error!void {
        if (slot.*) |old| {
            self.gpa.free(old);
            slot.* = null;
        }
        if (val) |v| {
            slot.* = try self.gpa.dupe(u8, v);
        }
    }

    /// Updates the active branch name.
    pub fn setBranch(self: *ChatState, name: []const u8) Allocator.Error!void {
        const dup = try self.gpa.dupe(u8, name);
        self.gpa.free(self.branch);
        self.branch = dup;
    }

    /// Switches to a new session ID, branch and folder, resetting the async event cursor.
    pub fn setSession(self: *ChatState, sid: []const u8, branch_name: []const u8, cwd: ?[]const u8) Allocator.Error!void {
        const sid_dup = try self.gpa.dupe(u8, sid);
        errdefer self.gpa.free(sid_dup);
        const br_dup = try self.gpa.dupe(u8, branch_name);
        errdefer self.gpa.free(br_dup);
        try self.setOwnedOpt(&self.session_cwd, cwd);
        self.gpa.free(self.session_id);
        self.gpa.free(self.branch);
        self.session_id = sid_dup;
        self.branch = br_dup;
        self.event_cursor = 0;
        self.fresh = false;
        self.draws = false;
    }
};

/// Launches the interactive `tau chat` frontend (raw-mode TUI on a TTY,
/// line-oriented REPL fallback when piped) and returns a POSIX exit code.
pub fn run(gpa: Allocator, io: std.Io, opts: ChatOptions) u8 {
    const is_tty = std.Io.File.stdin().isTty(io) catch false;
    if (opts.talk) |t| {
        if (!is_tty) {
            render.writeStderr(io, "tau chat: a conversation needs a terminal\n");
            return 2;
        }
        if (t.voice) |v| if (!hasVoice(gpa, io, opts.endpoint, v)) return 2;
    }
    var state = initState(gpa, io, opts) orelse return 1;
    defer state.deinit();

    // One who presses ctrl+c twice to leave would stop it before a private session is forgotten.
    sigint_guard.install();
    if (is_tty) {
        const rc = chat_tui.runInteractive(&state);
        finishSession(&state);
        return rc;
    }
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

        if (slash.parseSlashCommand(msg)) |cmd| {
            if (!slash.handleSlash(&state, cmd)) break;
            continue;
        }

        sendTurn(&state, msg, null);
    }

    finishSession(&state);
    return 0;
}

/// Whether the daemon has the voice `name`; says which ones it has when it does not.
fn hasVoice(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, name: []const u8) bool {
    const Known = struct { voices: []const struct { id: []const u8 } = &.{} };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // What is wrong with the daemon is said by what comes next.
    const known = http.getLeaky(Known, arena.allocator(), io, endpoint, "/voices") catch return true;
    for (known.voices) |v| if (std.mem.eql(u8, v.id, name)) return true;
    render.writeStderr(io, "tau chat: no voice has this name, there is:");
    for (known.voices) |v| {
        render.writeStderr(io, " ");
        render.writeStderr(io, v.id);
    }
    render.writeStderr(io, "\n");
    return false;
}

/// Nothing was said in the session, from here or from another window, and nobody named it.
fn isUntouched(st: *const ChatState) bool {
    const Said = struct { summary: struct { node_count: u32, title: ?[]const u8 = null } };
    var arena: std.heap.ArenaAllocator = .init(st.gpa);
    defer arena.deinit();
    const path = arena.allocator().print("/sessions/{s}", .{st.session_id}) catch return false;
    const said = http.getLeaky(Said, arena.allocator(), st.io, st.endpoint, path) catch return false;
    return said.summary.node_count < chat_sessions.first_nodes and said.summary.title == null;
}

/// Says how to come back, or has tau forget a session that is private or that was never used.
fn finishSession(st: *const ChatState) void {
    const private = st.private or protocol.isPrivateSessionId(st.session_id);
    if (private or (st.fresh and isUntouched(st))) {
        var path_buf: [128]u8 = undefined;
        if (std.mem.print(&path_buf, "/sessions/{s}", .{st.session_id})) |path| {
            if (http.requestJson(st.gpa, st.io, st.endpoint, "DELETE", path, null)) |*r_const| {
                var r = r_const.*;
                r.deinit(st.gpa);
            } else |err| log.debug("session cleanup skipped: {t}", .{err});
        } else |err| log.debug("session path format skipped: {t}", .{err});
        if (private) render.writeStdout(st.io, ansi.dim ++ "private session discarded (nothing saved)" ++ ansi.reset ++ "\n");
        return;
    }
    var buf: [160]u8 = undefined;
    const bye = std.mem.print(&buf, "{s}resume with: tau chat -s {s}{s}\n", .{ ansi.dim, st.session_id, ansi.reset }) catch "\n";
    render.writeStdout(st.io, bye);
}

fn initState(gpa: Allocator, io: std.Io, opts: ChatOptions) ?ChatState {
    var sid: []u8 = undefined;
    var branch: []u8 = undefined;
    var cwd: []u8 = undefined;
    var resumed_nodes: u32 = 0;
    var resumed = false;

    const effective_persona: ?[]const u8 = opts.persona orelse
        if (opts.desktop_mode != null and opts.system == null) "computer_use" else null;

    if (opts.desktop_socket) |ds| {
        if (!chat_desktop.checkHealth(gpa, io, ds)) {
            render.writeStderr(io, ansi.yellow ++ "warning: tau-desktop is not running at " ++ ansi.reset);
            render.writeStderr(io, ds);
            render.writeStderr(io, ansi.yellow ++ " (start it with: tau-desktop serve)\n" ++ ansi.reset);
        }
    }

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
        cwd = gpa.dupe(u8, parsed.value.summary.cwd) catch {
            gpa.free(sid);
            gpa.free(branch);
            return null;
        };
        resumed_nodes = parsed.value.summary.node_count;
        resumed = true;
    } else {
        const created = createSession(gpa, io, opts.endpoint, if (opts.cwd_chosen or isThere(gpa, io, opts.endpoint, opts.cwd)) opts.cwd else null, opts.system, effective_persona, opts.model, opts.private, opts.plain, opts.desktop_mode != null) orelse return null;
        sid = created.id;
        cwd = created.cwd;
        branch = if (opts.branch) |b| blk: {
            gpa.free(created.branch);
            break :blk gpa.dupe(u8, b) catch {
                gpa.free(sid);
                gpa.free(cwd);
                return null;
            };
        } else created.branch;
    }

    var st: ChatState = .{
        .gpa = gpa,
        .io = io,
        .endpoint = opts.endpoint,
        .cwd = opts.cwd,
        .session_cwd = cwd,
        .system = opts.system,
        .persona = effective_persona,
        .model = opts.model,
        .session_id = sid,
        .branch = branch,
        .show_thoughts = opts.show_thoughts,
        .private = opts.private or protocol.isPrivateSessionId(sid),
        .plain = opts.plain,
        .fresh = !resumed,
        .desktop_mode = opts.desktop_mode,
        .term_env = opts.term_env,
        .doors = opts.doors,
        .lend = opts.lend,
        .talk = opts.talk,
        .choices = opts.choices,
    };
    st.setOwnedOpt(&st.desktop_socket, opts.desktop_socket) catch {
        st.deinit();
        return null;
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
            ansi.dim, st.session_id, resumed_nodes, ansi.reset,
        }) catch "";
        render.writeStdout(io, msg);
    }
    return st;
}

/// Returned session ID and initial branch name when creating a new chat session.
pub const CreatedSession = struct {
    id: []u8,
    branch: []u8,
    /// Its folder, a full path.
    cwd: []u8,

    /// Releases the texts.
    pub fn deinit(self: CreatedSession, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.branch);
        gpa.free(self.cwd);
    }
};

/// The folder is one the daemon can work in. It may run on another computer than this one.
fn isThere(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, cwd: []const u8) bool {
    const enc = protocol.urlEncode(gpa, cwd) catch return true;
    defer gpa.free(enc);
    const path = gpa.print("/folders?path={s}", .{enc}) catch return true;
    defer gpa.free(path);
    var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch return true;
    defer resp.deinit(gpa);
    return resp.status != 400;
}

/// Creates a new session on `tau daemon` for `tau chat`.
pub fn createSession(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    cwd: ?[]const u8,
    system: ?[]const u8,
    persona: ?[]const u8,
    model: ?[]const u8,
    private: bool,
    plain: bool,
    desktop_enabled: bool,
) ?CreatedSession {
    const desktop_tools = [_]protocol.ClientToolDef{protocol.desktop.desktop_tool_def};
    const body = std.json.Stringify.valueAlloc(gpa, protocol.CreateSessionRequest{
        .cwd = cwd,
        .system = system,
        .persona = persona,
        .model = model,
        .private = private,
        .plain = plain,
        .client_tools = if (desktop_enabled) &desktop_tools else null,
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
    const where = gpa.dupe(u8, parsed.value.cwd) catch {
        gpa.free(id);
        gpa.free(br);
        return null;
    };
    return .{ .id = id, .branch = br, .cwd = where };
}

fn printBanner(st: *const ChatState) void {
    var buf: [512]u8 = undefined;
    const r_lbl = st.reasoning orelse "default";
    const t_lbl = if (st.tool_mode) |m| m else if (st.allowed_tools_csv) |a| a else "all";
    const priv = if (st.private) " · PRIVATE" else "";
    const line = std.mem.print(&buf, "{s}{s}tau chat{s} · session={s}{s} · branch={s} · cwd={s}\n{s}reasoning={s} · tools={s} · thoughts={s} · /help · Ctrl+C cancel · Ctrl+D quit{s}\n\n", .{
        ansi.bold, ansi.cyan, ansi.reset, st.session_id, priv, st.branch, st.folder(), ansi.dim, r_lbl, t_lbl, if (st.show_thoughts) "on" else "off", ansi.reset,
    }) catch "tau chat\n\n";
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
        ansi.bold, ansi.cyan, ansi.reset, ansi.dim, fbs.items, ansi.reset,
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
            render.writeStdout(io, ansi.dim ++ "... › " ++ ansi.reset);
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

const ChatSseRenderer = struct {
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    session_id: []const u8,
    desktop_socket: ?[]const u8 = null,
    show_thoughts: bool,
    start_ns: i96,
    in_thought: bool = false,
    thought_indicator_shown: bool = false,
    thought_chars: usize = 0,
    in_delta: bool = false,
    had_error: bool = false,

    fn endThoughtBlock(self: *ChatSseRenderer) void {
        if (self.in_thought) {
            render.writeStdout(self.io, ansi.reset ++ "\n");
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
                        render.writeStdout(self.io, ansi.dim_italic);
                        self.in_thought = true;
                    }
                    render.writeStdout(self.io, t);
                } else if (!self.thought_indicator_shown and !self.in_delta) {
                    render.writeStdout(self.io, ansi.dim ++ "thinking..." ++ ansi.reset);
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
                    ansi.bold, ansi.cyan, ev.name orelse "?", ansi.reset, ansi.dim, args_preview, ansi.reset,
                }) catch "[tool]\n";
                render.writeStdout(self.io, msg);
                if (ev.type == .tool_call_request) {
                    if (self.desktop_socket) |ds| {
                        chat_desktop.handleToolCallRequest(
                            self.gpa,
                            self.io,
                            self.endpoint,
                            self.session_id,
                            ds,
                            ev.call_id orelse "",
                            ev.name orelse "",
                            ev.arguments orelse "",
                        );
                    }
                }
            },
            .progress, .steer_applied, .approval_required, .approval_resolved, .resync, .notice, .image_plan, .image_version, .image_audit, .image_kept, .image_stage, .image_step, .image_done, .usage => {},
            .tool_end => {
                const code = ev.exit_code orelse 0;
                const col = if (code == 0) ansi.green else ansi.red;
                const icon = if (code == 0) "✓" else "✗";
                var buf: [160]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}{s} {s} (exit={d}){s}\n", .{
                    col, icon, ev.name orelse "?", code, ansi.reset,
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
                        ansi.dim,
                        ev.head orelse "?",
                        ev.steps orelse 0,
                        prompt_toks,
                        cached_toks,
                        pct,
                        ev.completion_tokens orelse 0,
                        dt_ms / 1000,
                        (dt_ms % 1000) / 100,
                        ansi.reset,
                    },
                ) catch "\n";
                render.writeStdout(self.io, msg);
            },
            .task_progress => {
                var buf: [320]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}[task:{s} progress]{s} {s}\n", .{
                    ansi.cyan,
                    ev.task_id orelse "?",
                    ansi.reset,
                    firstLineClip(ev.text orelse ev.message orelse "", 180),
                }) catch "[task progress]\n";
                render.writeStdout(self.io, msg);
            },
            .task_done => {
                var buf: [320]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}[task:{s} {s}]{s} {s}\n", .{
                    ansi.magenta,
                    ev.task_id orelse "?",
                    ev.status orelse "done",
                    ansi.reset,
                    firstLineClip(ev.text orelse ev.message orelse "", 180),
                }) catch "[task]\n";
                render.writeStdout(self.io, msg);
            },
            .@"error" => {
                self.endThoughtBlock();
                self.had_error = true;
                var buf: [320]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}error: {s}{s}\n\n", .{
                    ansi.red, ev.message orelse "unknown error", ansi.reset,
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

/// Sends a user message (with optional image path) to `tau daemon` and streams the reply.
pub fn sendTurn(st: *ChatState, content: []const u8, inline_image: ?[]const u8) void {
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
            render.writeStderr(st.io, ansi.red ++ "tau chat: failed to read image file: " ++ ansi.reset);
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
        .approvals = "deny",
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
        .endpoint = st.endpoint,
        .session_id = st.session_id,
        .desktop_socket = st.desktop_socket,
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
        render.writeStdout(st.io, "\n" ++ ansi.yellow ++ "[cancelled]" ++ ansi.reset ++ "\n\n");
    } else if (ctx.err_out) |err| {
        renderer.endThoughtBlock();
        reportErr(st.io, err);
    }
}

fn sendCancel(st: *const ChatState) void {
    if (st.desktop_socket) |ds| chat_desktop.abortDesktop(st.gpa, st.io, ds);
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
            if (ev.type == .task_progress) {
                const tid = ev.task_id orelse "task";
                const note = ev.text orelse ev.message orelse "";
                if (note.len > 0) {
                    var buf: [320]u8 = undefined;
                    const msg = std.mem.print(&buf, "{s}⏳ [task:{s}]{s} {s}\n", .{
                        ansi.cyan,
                        tid,
                        ansi.reset,
                        firstLineClip(note, 200),
                    }) catch return;
                    render.writeStdout(self.st.io, msg);
                }
            } else if (ev.type == .task_done) {
                const tid = ev.task_id orelse "task";
                const status = ev.status orelse "done";
                const summary = ev.text orelse ev.message orelse "tâche terminée";
                var buf: [320]u8 = undefined;
                const msg = std.mem.print(&buf, "{s}⚡ [async task:{s} {s}]{s} {s}\n", .{
                    ansi.magenta,
                    tid,
                    status,
                    ansi.reset,
                    firstLineClip(summary, 200),
                }) catch return;
                render.writeStdout(self.st.io, msg);

                const tid_dup = self.st.gpa.dupe(u8, tid) catch return;
                const body = protocol.formatAsyncTaskReport(self.st.gpa, tid, status, summary) catch {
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

/// Returns the first line of `raw` clipped to at most `max_len` bytes.
pub fn firstLineClip(raw: []const u8, max_len: usize) []const u8 {
    const nl = std.mem.findAny(u8, raw, "\r\n") orelse raw.len;
    const line = raw[0..nl];
    return line[0..@min(line.len, max_len)];
}

/// Prints a human-readable error line for a daemon HTTP client error.
pub fn reportErr(io: std.Io, err: http.ClientError) void {
    render.writeStderr(io, ansi.red);
    render.writeStderr(io, switch (err) {
        error.DaemonNotRunning => "tau chat: daemon is not running (start with: tau daemon)\n",
        error.SocketPathTooLong => "tau chat: Unix socket path exceeds 108 bytes\n",
        error.InvalidAddress => "tau chat: invalid daemon host address\n",
        error.MalformedResponse => "tau chat: malformed HTTP response from daemon\n",
        error.HttpError => "tau chat: daemon returned an HTTP error\n",
        error.IoFailed => "tau chat: communication error with daemon\n",
        error.OutOfMemory => "tau chat: out of memory\n",
    });
    render.writeStderr(io, ansi.reset);
}

test {
    _ = slash;
    _ = chat_tui;
}
