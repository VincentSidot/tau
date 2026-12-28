//! Interactive slash command parser and handlers for `tau chat`
//! (extracted from `src/cli/chat.zig`).

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const tui = @import("tui");
const render = @import("render.zig");
const chat = @import("chat.zig");
const chat_models = @import("chat_models.zig");
const chat_autonomy = @import("chat_autonomy.zig");

const ansi = tui.ansi;
const ChatState = chat.ChatState;

/// Parsed interactive slash command.
pub const SlashCommand = union(enum) {
    help,
    quit,
    thoughts,
    reasoning: ?[]const u8,
    tools,
    allow: ?[]const u8,
    imagine,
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
    model: ?[]const u8,
    loop: ?[]const u8,
    cron: ?[]const u8,
    void_cmd: ?[]const u8,
    perms: ?[]const u8,
    afk: ?[]const u8,
    guard: ?[]const u8,
    usage,
    agents,
    tasks,
    title: ?[]const u8,
    mode_cmd: ?[]const u8,
    profile_cmd: ?[]const u8,
    search: ?[]const u8,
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
    if (std.mem.eql(u8, cmd, "model") or std.mem.eql(u8, cmd, "models")) return .{ .model = arg };
    if (std.mem.eql(u8, cmd, "loop")) return .{ .loop = arg };
    if (std.mem.eql(u8, cmd, "cron") or std.mem.eql(u8, cmd, "crons")) return .{ .cron = arg };
    if (std.mem.eql(u8, cmd, "void")) return .{ .void_cmd = arg };
    if (std.mem.eql(u8, cmd, "perms") or std.mem.eql(u8, cmd, "permissions")) return .{ .perms = arg };
    if (std.mem.eql(u8, cmd, "afk")) return .{ .afk = arg };
    if (std.mem.eql(u8, cmd, "guard")) return .{ .guard = arg };
    if (std.mem.eql(u8, cmd, "usage") or std.mem.eql(u8, cmd, "stats")) return .usage;
    if (std.mem.eql(u8, cmd, "agents") or std.mem.eql(u8, cmd, "agent")) return .agents;
    if (std.mem.eql(u8, cmd, "tasks")) return .tasks;
    if (std.mem.eql(u8, cmd, "title") or std.mem.eql(u8, cmd, "rename")) return .{ .title = arg };
    if (std.mem.eql(u8, cmd, "mode") or std.mem.eql(u8, cmd, "modes")) return .{ .mode_cmd = arg };
    if (std.mem.eql(u8, cmd, "profile") or std.mem.eql(u8, cmd, "profiles")) return .{ .profile_cmd = arg };
    if (std.mem.eql(u8, cmd, "search")) return .{ .search = arg };
    if (std.mem.eql(u8, cmd, "new")) return .new_session;
    if (std.mem.eql(u8, cmd, "imagine")) return .imagine;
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

/// Executes one slash command against `st`. Returns `false` to exit the REPL.
pub fn handleSlash(st: *ChatState, cmd: SlashCommand) bool {
    switch (cmd) {
        .quit => return false,
        .help => render.writeStdout(st.io, chat_help_text),
        .thoughts => handleThoughts(st),
        .reasoning => |arg_opt| handleReasoning(st, arg_opt),
        .tools => handleTools(st),
        .allow => |arg_opt| handleAllow(st, arg_opt),
        .imagine => render.writeStderr(st.io, "pictures are drawn in the full screen interface: tau chat in a terminal, then /imagine\n"),
        .image => |img| handleImage(st, img.path, img.prompt),
        .fork => |name_opt| handleFork(st, name_opt),
        .branch => |name_opt| handleBranch(st, name_opt),
        .distill => |task_opt| {
            const task = task_opt orelse {
                render.writeStderr(st.io, "usage: /distill <task>\n");
                return true;
            };
            runDistillCmd(st, task);
        },
        .compact => |instr_opt| handleCompact(st, instr_opt),
        .tree => handleTree(st),
        .rollback => |node_opt| handleRollback(st, node_opt),
        .vram => |arg_opt| handleVram(st, arg_opt),
        .model => |arg_opt| handleModelRepl(st, arg_opt),
        .loop => |arg_opt| chat_autonomy.handleLoopRepl(st, arg_opt),
        .cron => |arg_opt| chat_autonomy.handleCronRepl(st, arg_opt),
        .void_cmd => |arg_opt| handleVoidRepl(st, arg_opt),
        .perms => |arg_opt| handlePermsRepl(st, arg_opt),
        .afk => |arg_opt| handlePermsRepl(st, arg_opt),
        .guard => |arg_opt| handlePermsRepl(st, arg_opt),
        .usage => handleUsageRepl(st),
        .agents => handleTasks(st),
        .tasks => handleTasks(st),
        .title => |arg_opt| handleTitleRepl(st, arg_opt),
        .mode_cmd => |arg_opt| handleModeOrProfileRepl(st, true, arg_opt),
        .profile_cmd => |arg_opt| handleModeOrProfileRepl(st, false, arg_opt),
        .search => |arg_opt| handleSearchRepl(st, arg_opt),
        .new_session => handleNewSession(st),
        .unknown => |name| {
            var buf: [160]u8 = undefined;
            const msg = std.mem.print(&buf, "{s}unknown command '/{s}' (try /help){s}\n", .{
                ansi.yellow, name, ansi.reset,
            }) catch "unknown command\n";
            render.writeStdout(st.io, msg);
        },
    }
    return true;
}

fn handleModeOrProfileRepl(st: *ChatState, is_mode: bool, arg_opt: ?[]const u8) void {
    if (arg_opt) |val| {
        const path = st.gpa.print("/sessions/{s}", .{st.session_id}) catch return;
        defer st.gpa.free(path);
        const body = (if (is_mode)
            std.json.Stringify.valueAlloc(st.gpa, .{ .mode = val }, .{})
        else
            std.json.Stringify.valueAlloc(st.gpa, .{ .profile = val }, .{})) catch return;
        defer st.gpa.free(body);
        var resp = http.requestJson(st.gpa, st.io, st.endpoint, "PATCH", path, body) catch |err| {
            chat.reportErr(st.io, err);
            return;
        };
        defer resp.deinit(st.gpa);
        render.writeStdout(st.io, resp.body);
        render.writeStdout(st.io, "\n");
        return;
    }
    const list_path = if (is_mode)
        st.gpa.dupe(u8, "/modes") catch return
    else
        st.gpa.print("/profiles/{s}", .{st.model orelse "default"}) catch return;
    defer st.gpa.free(list_path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", list_path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    render.writeStdout(st.io, resp.body);
    render.writeStdout(st.io, "\n");
}

fn handleSearchRepl(st: *ChatState, arg_opt: ?[]const u8) void {
    const q = arg_opt orelse {
        render.writeStderr(st.io, "usage: /search <words>\n");
        return;
    };
    const enc = protocol.urlEncode(st.gpa, q) catch return;
    defer st.gpa.free(enc);
    const path = st.gpa.print("/search?q={s}", .{enc}) catch return;
    defer st.gpa.free(path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    if (resp.status != 200) {
        render.writeStderr(st.io, resp.body);
        render.writeStderr(st.io, "\n");
        return;
    }
    const formatted = render.formatSearchResults(st.gpa, resp.body) catch return;
    defer st.gpa.free(formatted);
    render.writeStdout(st.io, formatted);
    render.writeStdout(st.io, "\n");
}

fn handleTitleRepl(st: *ChatState, arg_opt: ?[]const u8) void {
    const new_title = arg_opt orelse {
        render.writeStderr(st.io, "usage: /title <new title>\n");
        return;
    };
    const path = st.gpa.print("/sessions/{s}", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    const body = std.json.Stringify.valueAlloc(st.gpa, .{ .title = new_title }, .{}) catch return;
    defer st.gpa.free(body);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "PATCH", path, body) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    render.writeStdout(st.io, if (resp.status == 200) "title updated\n" else "failed to update title\n");
}

fn handleUsageRepl(st: *ChatState) void {
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", "/llm/telemetry", null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    render.writeStdout(st.io, resp.body);
    render.writeStdout(st.io, "\n");
}

fn handleModelRepl(st: *ChatState, arg_opt: ?[]const u8) void {
    switch (chat_models.parseModelSlashArg(arg_opt)) {
        .open_picker => _ = chat_models.runCliModels(st.gpa, st.io, st.endpoint, .list, null, st.session_id, false, false),
        .load => |l| _ = chat_models.runCliModels(st.gpa, st.io, st.endpoint, .use, l.model, st.session_id, l.force, false),
        .unload => |u| _ = chat_models.runCliModels(st.gpa, st.io, st.endpoint, .unload, null, st.session_id, u.force, false),
    }
}

fn handleVoidRepl(st: *ChatState, arg_opt: ?[]const u8) void {
    _ = arg_opt;
    const path = st.gpa.print("/sessions/{s}/void", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    render.writeStdout(st.io, resp.body);
    render.writeStdout(st.io, "\n");
}

fn handlePermsRepl(st: *ChatState, arg_opt: ?[]const u8) void {
    _ = arg_opt;
    const path = st.gpa.print("/sessions/{s}/permissions", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    render.writeStdout(st.io, resp.body);
    render.writeStdout(st.io, "\n");
}

fn handleThoughts(st: *ChatState) void {
    st.show_thoughts = !st.show_thoughts;
    var buf: [64]u8 = undefined;
    const msg = std.mem.print(&buf, "{s}thoughts: {s}{s}\n", .{
        ansi.dim, if (st.show_thoughts) "on" else "off", ansi.reset,
    }) catch "\n";
    render.writeStdout(st.io, msg);
}

fn handleReasoning(st: *ChatState, arg_opt: ?[]const u8) void {
    const val = arg_opt orelse {
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "{s}reasoning={s} (use: /reasoning off|low|medium|high|xhigh|default){s}\n", .{
            ansi.dim, st.reasoning orelse "default", ansi.reset,
        }) catch "\n";
        render.writeStdout(st.io, msg);
        return;
    };
    const next: ?[]const u8 = if (std.mem.eql(u8, val, "default") or std.mem.eql(u8, val, "auto")) null else val;
    st.setOwnedOpt(&st.reasoning, next) catch return;
    var buf: [96]u8 = undefined;
    const msg = std.mem.print(&buf, "{s}reasoning set to {s} (KV prefix preserved){s}\n", .{
        ansi.dim, st.reasoning orelse "default", ansi.reset,
    }) catch "\n";
    render.writeStdout(st.io, msg);
}

fn handleTools(st: *ChatState) void {
    const enc = protocol.urlEncode(st.gpa, st.cwd) catch return;
    defer st.gpa.free(enc);
    const path = st.gpa.print("/tools?cwd={s}", .{enc}) catch return;
    defer st.gpa.free(path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    if (resp.status == 200) {
        render.printToolsTable(st.gpa, st.io, resp.body);
    } else {
        render.writeStderr(st.io, resp.body);
        render.writeStderr(st.io, "\n");
    }
}

fn handleAllow(st: *ChatState, arg_opt: ?[]const u8) void {
    const val = arg_opt orelse {
        var buf: [128]u8 = undefined;
        const cur = if (st.tool_mode) |m| m else if (st.allowed_tools_csv) |a| a else "all";
        const msg = std.mem.print(&buf, "{s}tools={s} (use: /allow all | /allow none | /allow read,edit){s}\n", .{
            ansi.dim, cur, ansi.reset,
        }) catch "\n";
        render.writeStdout(st.io, msg);
        return;
    };
    if (std.mem.eql(u8, val, "all")) {
        st.setOwnedOpt(&st.tool_mode, null) catch return;
        st.setOwnedOpt(&st.allowed_tools_csv, null) catch return;
    } else if (std.mem.eql(u8, val, "none")) {
        st.setOwnedOpt(&st.tool_mode, "none") catch return;
        st.setOwnedOpt(&st.allowed_tools_csv, null) catch return;
    } else {
        st.setOwnedOpt(&st.tool_mode, null) catch return;
        st.setOwnedOpt(&st.allowed_tools_csv, val) catch return;
    }
    var buf: [128]u8 = undefined;
    const cur = if (st.tool_mode) |m| m else if (st.allowed_tools_csv) |a| a else "all";
    const msg = std.mem.print(&buf, "{s}tools set to {s} (KV prefix preserved){s}\n", .{
        ansi.dim, cur, ansi.reset,
    }) catch "\n";
    render.writeStdout(st.io, msg);
}

fn handleImage(st: *ChatState, path: []const u8, prompt_opt: ?[]const u8) void {
    if (prompt_opt) |p| {
        chat.sendTurn(st, p, path);
    } else {
        st.setOwnedOpt(&st.staged_image, path) catch return;
        var buf: [256]u8 = undefined;
        const msg = std.mem.print(&buf, "{s}staged image: {s} (will attach to next message){s}\n", .{
            ansi.dim, path, ansi.reset,
        }) catch "\n";
        render.writeStdout(st.io, msg);
    }
}

fn handleFork(st: *ChatState, name_opt: ?[]const u8) void {
    const path = st.gpa.print("/sessions/{s}/fork", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    const body = std.json.Stringify.valueAlloc(st.gpa, protocol.ForkRequest{ .name = name_opt }, .{
        .emit_null_optional_fields = false,
    }) catch return;
    defer st.gpa.free(body);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    if (resp.status != 200) {
        render.writeStderr(st.io, resp.body);
        render.writeStderr(st.io, "\n");
        return;
    }
    const parsed = std.json.parseFromSlice(protocol.ForkResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    st.setBranch(parsed.value.branch) catch return;
    var buf: [160]u8 = undefined;
    const msg = std.mem.print(&buf, "{s}forked & switched to branch '{s}' (head={s}){s}\n", .{
        ansi.green, parsed.value.branch, parsed.value.head, ansi.reset,
    }) catch "\n";
    render.writeStdout(st.io, msg);
}

fn handleBranch(st: *ChatState, name_opt: ?[]const u8) void {
    if (name_opt) |name| {
        st.setBranch(name) catch return;
        var buf: [128]u8 = undefined;
        const msg = std.mem.print(&buf, "{s}switched to branch '{s}'{s}\n", .{
            ansi.dim, st.branch, ansi.reset,
        }) catch "\n";
        render.writeStdout(st.io, msg);
        return;
    }
    const path = st.gpa.print("/sessions/{s}", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    var buf: [160]u8 = undefined;
    for (parsed.value.branches) |br| {
        const mark: []const u8 = if (std.mem.eql(u8, br.name, st.branch)) "*" else " ";
        const line = std.mem.print(&buf, "{s} {s}\thead={s}\n", .{ mark, br.name, br.head }) catch continue;
        render.writeStdout(st.io, line);
    }
}

fn handleCompact(st: *ChatState, instr_opt: ?[]const u8) void {
    const path = st.gpa.print("/sessions/{s}/compact", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    const body = std.json.Stringify.valueAlloc(st.gpa, protocol.CompactRequest{ .instructions = instr_opt }, .{
        .emit_null_optional_fields = false,
    }) catch return;
    defer st.gpa.free(body);
    render.writeStdout(st.io, ansi.dim ++ "compacting..." ++ ansi.reset ++ "\n");
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    if (resp.status != 200) {
        render.writeStderr(st.io, resp.body);
        render.writeStderr(st.io, "\n");
        return;
    }
    const parsed = std.json.parseFromSlice(protocol.CompactResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    var buf: [256]u8 = undefined;
    const hdr = std.mem.print(&buf, "{s}compacted head={s} ns:{s}->{s} evicted={}{s}\n", .{
        ansi.green, parsed.value.head, parsed.value.old_namespace, parsed.value.new_namespace, parsed.value.evicted_cache, ansi.reset,
    }) catch "\n";
    render.writeStdout(st.io, hdr);
    render.writeStdout(st.io, parsed.value.summary);
    render.writeStdout(st.io, "\n");
}

fn handleTree(st: *ChatState) void {
    const path = st.gpa.print("/sessions/{s}", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    const parsed = std.json.parseFromSlice(protocol.SessionDetailResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    var buf: [320]u8 = undefined;
    for (parsed.value.nodes) |n| {
        const mark: []const u8 = if (std.mem.eql(u8, n.id, parsed.value.summary.head)) "*" else " ";
        const parent = n.parent orelse "-";
        const raw = n.content orelse n.tool_name orelse "";
        const preview = chat.firstLineClip(raw, 60);
        const line = std.mem.print(&buf, "{s} {s}\t<- {s}\t[{s}]\t{s}\n", .{
            mark, n.id, parent, @tagName(n.kind), preview,
        }) catch continue;
        render.writeStdout(st.io, line);
    }
}

fn handleRollback(st: *ChatState, node_opt: ?[]const u8) void {
    const nid = node_opt orelse {
        render.writeStderr(st.io, "usage: /rollback <node_id>\n");
        return;
    };
    const path = st.gpa.print("/sessions/{s}/rollback", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    const body = std.json.Stringify.valueAlloc(st.gpa, protocol.RollbackRequest{ .node_id = nid }, .{}) catch return;
    defer st.gpa.free(body);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    render.writeStdout(st.io, resp.body);
    render.writeStdout(st.io, "\n");
}

fn handleVram(st: *ChatState, arg_opt: ?[]const u8) void {
    var body_owned: ?[]u8 = null;
    defer if (body_owned) |b| st.gpa.free(b);
    var method: []const u8 = "GET";
    if (arg_opt) |raw| {
        const mib = std.fmt.parseInt(u64, raw, 10) catch {
            render.writeStderr(st.io, "usage: /vram [<ceiling_mib>]\n");
            return;
        };
        const Payload = struct { vram_ceiling_mib: u64 };
        body_owned = std.json.Stringify.valueAlloc(st.gpa, Payload{ .vram_ceiling_mib = mib }, .{}) catch return;
        method = "POST";
    }
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, method, "/vram", body_owned) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    render.writeStdout(st.io, resp.body);
    render.writeStdout(st.io, "\n");
}

fn handleTasks(st: *ChatState) void {
    const path = st.gpa.print("/tasks?session_id={s}", .{st.session_id}) catch return;
    defer st.gpa.free(path);
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "GET", path, null) catch |err| {
        chat.reportErr(st.io, err);
        return;
    };
    defer resp.deinit(st.gpa);
    const parsed = std.json.parseFromSlice(protocol.TasksListResponse, st.gpa, resp.body, .{ .ignore_unknown_fields = true }) catch {
        render.writeStdout(st.io, resp.body);
        render.writeStdout(st.io, "\n");
        return;
    };
    defer parsed.deinit();
    if (parsed.value.tasks.len == 0) {
        render.writeStdout(st.io, ansi.dim ++ "(no background tasks)" ++ ansi.reset ++ "\n");
        return;
    }
    var buf: [320]u8 = undefined;
    for (parsed.value.tasks) |t| {
        const line = std.mem.print(&buf, "{s}\t[{s}]\tsteps={d}\t{s}\n", .{
            t.id, @tagName(t.status), t.steps, chat.firstLineClip(t.goal, 60),
        }) catch continue;
        render.writeStdout(st.io, line);
    }
}

fn handleNewSession(st: *ChatState) void {
    const created = chat.createSession(st.gpa, st.io, st.endpoint, st.cwd, st.system, st.persona, st.model, st.private, st.plain, st.desktop_mode != null) orelse return;
    defer {
        st.gpa.free(created.id);
        st.gpa.free(created.branch);
    }
    st.setSession(created.id, created.branch) catch return;
    st.setOwnedOpt(&st.staged_image, null) catch return;
    var buf: [160]u8 = undefined;
    const msg = std.mem.print(&buf, "{s}started fresh session {s}{s}\n", .{
        ansi.green, st.session_id, ansi.reset,
    }) catch "\n";
    render.writeStdout(st.io, msg);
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
    render.writeStdout(st.io, ansi.dim ++ "distilling in isolated fork..." ++ ansi.reset ++ "\n");
    var resp = http.requestJson(st.gpa, st.io, st.endpoint, "POST", path, body) catch |err| {
        chat.reportErr(st.io, err);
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
        ansi.magenta, parsed.value.steps, parsed.value.head, ansi.reset,
    }) catch "";
    render.writeStdout(st.io, hdr);
    render.writeStdout(st.io, parsed.value.summary);
    render.writeStdout(st.io, "\n\n");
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
    \\  /model [<id>|unload]       list Neutrino presets, hot-swap model, or unload VRAM
    \\  /loop [--max N] <goal>     run autonomous goal loop until (loop/done) (or /loop stop|status)
    \\  /cron [pause|resume|cancel] inspect or control persistent session cron jobs
    \\  /usage                     open session token, cache & dynamic VRAM popup
    \\  /agents                    toggle live agent inspector (Alt+A)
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
    try std.testing.expectEqual(SlashCommand.usage, parseSlashCommand("/usage").?);
    try std.testing.expectEqual(SlashCommand.usage, parseSlashCommand("/stats").?);
    try std.testing.expectEqual(SlashCommand.agents, parseSlashCommand("/agents").?);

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

    const m0 = parseSlashCommand("/model").?;
    try std.testing.expect(m0.model == null);
    const m1 = parseSlashCommand("/model qwen4-35b-a3b").?;
    try std.testing.expectEqualStrings("qwen4-35b-a3b", m1.model.?);
    const m2 = parseSlashCommand("/models unload --force").?;
    try std.testing.expectEqualStrings("unload --force", m2.model.?);
    const l1 = parseSlashCommand("/loop --max 10 Finish tests").?;
    try std.testing.expectEqualStrings("--max 10 Finish tests", l1.loop.?);
    const c1 = parseSlashCommand("/cron pause watch-1").?;
    try std.testing.expectEqualStrings("pause watch-1", c1.cron.?);
}
