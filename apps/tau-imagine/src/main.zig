//! Standalone `tau-imagine` binary — multimodal Art-Director CLI & Studio Web UI
//! built on top of `tau daemon` (`tau#17`).
//!
//! Imports ONLY `protocol` and `http` (zero `neutrino` or `tau` engine internals).
//! Registers its 13 domain tools as `client_tools` on `tau daemon` and executes
//! them locally via `tau daemon`'s generic `/v1/images/*`, `/v1/vision/score`,
//! `/complete`, and `/sessions/:id/artifacts*` primitives.

const std = @import("std");
const protocol = @import("protocol");
const http = @import("http");
const dc = @import("daemon_client.zig");
const art = @import("artifacts.zig");
const v1 = @import("tools_v1.zig");
const dstore = @import("director_store.zig");
const iprefs = @import("image_prefs.zig");
const guides = @import("guides.zig");
const ideo_lint = @import("ideogram_lint.zig");
const pwriter = @import("prompt_writer.zig");
const director = @import("tools_director.zig");
const v2 = @import("tools_v2.zig");
const executor = @import("executor.zig");
const studio = @import("studio.zig");
const sfmt = @import("source_format.zig");

const Allocator = std.mem.Allocator;

/// Compile-time logging hook routed through `protocol.logging` (`TAU_LOG` / `--log-level`).
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = protocol.logging.logFn,
};

/// Sub-actions for `tau-imagine loras` CLI (`#69.8`).
pub const LorasAction = enum { list, offer, hide };

/// Parsed `tau-imagine` command.
pub const Command = union(enum) {
    help,
    version,
    guides: struct {
        check: bool = false,
    },
    loras: struct {
        action: LorasAction = .list,
        id: ?[]const u8 = null,
        all: bool = false,
        json: bool = false,
        socket: ?[]const u8 = null,
        host: ?[]const u8 = null,
        log_level: ?[]const u8 = null,
    },
    studio: struct {
        listen: []const u8 = "127.0.0.1:7430",
        socket: ?[]const u8 = null,
        host: ?[]const u8 = null,
        log_level: ?[]const u8 = null,
    },
    run: struct {
        socket: ?[]const u8 = null,
        host: ?[]const u8 = null,
        log_level: ?[]const u8 = null,
        session_id: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        request: []const u8,
        edit_image: ?[]const u8 = null,
        ref_image: ?[]const u8 = null,
        model: ?[]const u8 = null,
        max_steps: ?u32 = null,
        drafts: ?u32 = null,
        check: ?bool = null,
        rounds_set: bool = false,
        rounds: ?u32 = null,
        json: bool = false,
    },
};

/// Errors returned while parsing `tau-imagine` CLI arguments.
pub const ParseError = error{
    UnknownFlag,
    MissingValue,
    InvalidNumber,
    OutOfRange,
};

/// Parses `argv` (excluding `argv[0]`) into a `Command`.
pub fn parseArgs(args: []const []const u8) ParseError!Command {
    if (args.len == 0) return .help;
    if (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "help")) return .help;
    if (std.mem.eql(u8, args[0], "--version") or std.mem.eql(u8, args[0], "-V") or std.mem.eql(u8, args[0], "version")) return .version;

    if (std.mem.eql(u8, args[0], "guides")) {
        var check = false;
        if (args.len > 1) {
            if (std.mem.eql(u8, args[1], "check")) {
                check = true;
            } else if (!std.mem.eql(u8, args[1], "list")) {
                return error.UnknownFlag;
            }
        }
        return .{ .guides = .{ .check = check } };
    }

    if (std.mem.eql(u8, args[0], "loras")) {
        var action: LorasAction = .list;
        var id: ?[]const u8 = null;
        var all = false;
        var json_out = false;
        var socket: ?[]const u8 = null;
        var host: ?[]const u8 = null;
        var log_level: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const f = args[i];
            if (std.mem.eql(u8, f, "list") and i == 1) {
                action = .list;
            } else if (std.mem.eql(u8, f, "offer") and i == 1) {
                action = .offer;
                i += 1;
                if (i >= args.len) return error.MissingValue;
                id = args[i];
            } else if (std.mem.eql(u8, f, "hide") and i == 1) {
                action = .hide;
                i += 1;
                if (i >= args.len) return error.MissingValue;
                id = args[i];
            } else if (std.mem.eql(u8, f, "--all") or std.mem.eql(u8, f, "-a")) {
                all = true;
            } else if (std.mem.eql(u8, f, "--json")) {
                json_out = true;
            } else if (std.mem.eql(u8, f, "--socket")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                socket = args[i];
            } else if (std.mem.eql(u8, f, "--host")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                host = args[i];
            } else if (std.mem.eql(u8, f, "--log-level")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                log_level = args[i];
            } else if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
                return .help;
            } else {
                return error.UnknownFlag;
            }
        }
        return .{ .loras = .{
            .action = action,
            .id = id,
            .all = all,
            .json = json_out,
            .socket = socket,
            .host = host,
            .log_level = log_level,
        } };
    }

    if (std.mem.eql(u8, args[0], "studio") or std.mem.eql(u8, args[0], "serve")) {
        var listen: []const u8 = "127.0.0.1:7430";
        var socket: ?[]const u8 = null;
        var host: ?[]const u8 = null;
        var log_level: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const f = args[i];
            if (std.mem.eql(u8, f, "--listen")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                listen = args[i];
            } else if (std.mem.eql(u8, f, "--socket")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                socket = args[i];
            } else if (std.mem.eql(u8, f, "--host")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                host = args[i];
            } else if (std.mem.eql(u8, f, "--log-level")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                log_level = args[i];
            } else if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
                return .help;
            } else {
                return error.UnknownFlag;
            }
        }
        return .{ .studio = .{ .listen = listen, .socket = socket, .host = host, .log_level = log_level } };
    }

    var socket: ?[]const u8 = null;
    var host: ?[]const u8 = null;
    var log_level: ?[]const u8 = null;
    var sid: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var request: ?[]const u8 = null;
    var edit_image: ?[]const u8 = null;
    var ref_image: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var max_steps: ?u32 = null;
    var drafts: ?u32 = null;
    var check: ?bool = null;
    var rounds_set = false;
    var rounds: ?u32 = null;
    var json = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const f = args[i];
        if (std.mem.eql(u8, f, "--socket")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            socket = args[i];
        } else if (std.mem.eql(u8, f, "--host")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            host = args[i];
        } else if (std.mem.eql(u8, f, "--log-level")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            log_level = args[i];
        } else if (std.mem.eql(u8, f, "-s") or std.mem.eql(u8, f, "--session")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            sid = args[i];
        } else if (std.mem.eql(u8, f, "--cwd")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            cwd = args[i];
        } else if (std.mem.eql(u8, f, "--edit")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            edit_image = args[i];
        } else if (std.mem.eql(u8, f, "--ref")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            ref_image = args[i];
        } else if (std.mem.eql(u8, f, "--model")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            model = args[i];
        } else if (std.mem.eql(u8, f, "--steps") or std.mem.eql(u8, f, "--iters")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            max_steps = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidNumber;
        } else if (std.mem.eql(u8, f, "--drafts")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            const d_val = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidNumber;
            if (d_val < 1 or d_val > dstore.max_drafts) return error.OutOfRange;
            drafts = d_val;
        } else if (std.mem.eql(u8, f, "--rounds")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            rounds_set = true;
            if (std.ascii.eqlIgnoreCase(args[i], "none")) {
                rounds = null;
            } else {
                const r_val = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidNumber;
                if (r_val > dstore.max_rounds) return error.OutOfRange;
                rounds = r_val;
            }
        } else if (std.mem.eql(u8, f, "--no-check")) {
            check = false;
        } else if (std.mem.eql(u8, f, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, f, "--help") or std.mem.eql(u8, f, "-h")) {
            return .help;
        } else if (std.mem.startsWith(u8, f, "-")) {
            return error.UnknownFlag;
        } else if (request == null) {
            request = f;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .run = .{
        .socket = socket,
        .host = host,
        .log_level = log_level,
        .session_id = sid,
        .cwd = cwd,
        .request = request orelse return error.MissingValue,
        .edit_image = edit_image,
        .ref_image = ref_image,
        .model = model,
        .max_steps = max_steps,
        .drafts = drafts,
        .check = check,
        .rounds_set = rounds_set,
        .rounds = rounds,
        .json = json,
    } };
}

/// Entry point for the standalone `tau-imagine` binary.
pub fn main(init: std.process.Init) u8 {
    if (init.environ_map.get("TAU_LOG")) |spec| {
        protocol.logging.configure(spec);
    }
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    const cli_args = if (args.len > 1) args[1..] else &[_][]const u8{};
    const cmd = parseArgs(cli_args) catch |err| {
        writeStderr(init.io, switch (err) {
            error.UnknownFlag => "tau-imagine: unknown flag (try: tau-imagine --help)\n",
            error.MissingValue => "tau-imagine: missing value or prompt (try: tau-imagine --help)\n",
            error.InvalidNumber => "tau-imagine: invalid numeric flag value (use integer, or --rounds none)\n",
            error.OutOfRange => "tau-imagine: flag value out of allowed range (--drafts 1..8, --rounds 0..50 or none)\n",
        });
        return 2;
    };

    switch (cmd) {
        .help => {
            writeStdout(init.io, usage_text);
            return 0;
        },
        .version => {
            var buf: [64]u8 = undefined;
            const line = std.mem.print(&buf, "tau-imagine {s}\n", .{protocol.version}) catch "tau-imagine\n";
            writeStdout(init.io, line);
            return 0;
        },
        .guides => |gopt| {
            const gdir = guides.defaultGuidesDir(init.gpa, init.environ_map) catch return 1;
            defer init.gpa.free(gdir);
            return runGuidesCmd(init.gpa, init.io, gdir, gopt.check);
        },
        .loras => |lopt| {
            if (lopt.log_level) |spec| protocol.logging.configure(spec);
            var ep = protocol.resolveDaemonEndpoint(init.gpa, init.environ_map, lopt.socket, lopt.host) catch {
                writeStderr(init.io, "tau-imagine: invalid --host / TAU_HOST (expected host:port)\n");
                return 2;
            };
            defer ep.deinit(init.gpa);
            return runLorasCmd(init.gpa, init.io, ep.endpoint, lopt);
        },
        .studio => |st| {
            if (st.log_level) |spec| protocol.logging.configure(spec);
            var ep = protocol.resolveDaemonEndpoint(init.gpa, init.environ_map, st.socket, st.host) catch {
                writeStderr(init.io, "tau-imagine: invalid --host / TAU_HOST (expected host:port)\n");
                return 2;
            };
            defer ep.deinit(init.gpa);
            const listen_hp = protocol.parseHostPort(st.listen) catch {
                writeStderr(init.io, "tau-imagine: invalid --listen address (expected host:port)\n");
                return 2;
            };
            const taste_dir = executor.defaultTasteDir(init.gpa, init.environ_map) catch return 1;
            defer init.gpa.free(taste_dir);
            const guides_dir = guides.defaultGuidesDir(init.gpa, init.environ_map) catch return 1;
            defer init.gpa.free(guides_dir);
            const audit_model = init.environ_map.get("TAU_IMAGINE_AUDIT_MODEL");
            return studio.serve(init.gpa, init.io, .{
                .listen = listen_hp,
                .daemon_endpoint = ep.endpoint,
                .taste_dir = taste_dir,
                .guides_dir = guides_dir,
                .audit_model = if (audit_model) |am| (if (am.len > 0) am else null) else null,
            });
        },
        .run => |opt| {
            if (opt.log_level) |spec| protocol.logging.configure(spec);
            var ep = protocol.resolveDaemonEndpoint(init.gpa, init.environ_map, opt.socket, opt.host) catch {
                writeStderr(init.io, "tau-imagine: invalid --host / TAU_HOST (expected host:port)\n");
                return 2;
            };
            defer ep.deinit(init.gpa);
            const taste_dir = executor.defaultTasteDir(init.gpa, init.environ_map) catch return 1;
            defer init.gpa.free(taste_dir);
            const guides_dir = guides.defaultGuidesDir(init.gpa, init.environ_map) catch return 1;
            defer init.gpa.free(guides_dir);
            const audit_model = init.environ_map.get("TAU_IMAGINE_AUDIT_MODEL");
            return runCliTurn(init.gpa, init.io, ep.endpoint, taste_dir, guides_dir, if (audit_model) |am| (if (am.len > 0) am else null) else null, opt);
        },
    }
}

fn runGuidesCmd(gpa: Allocator, io: std.Io, guides_dir: []const u8, do_check: bool) u8 {
    if (!do_check) {
        var listed = guides.listGuides(gpa, io, guides_dir) catch return 1;
        defer listed.deinit();
        var buf: [256]u8 = undefined;
        for (listed.guides) |g| {
            const line = std.mem.print(&buf, "{s}\tfamily={s}\tv={s}\tchecked={s}\toverridden={}\n", .{
                g.id, g.family, g.version, g.checked, g.overridden,
            }) catch continue;
            writeStdout(io, line);
        }
        return 0;
    }
    const CurlCtx = struct {
        io: std.Io,
        fn fetch(raw: *anyopaque, a: Allocator, url: []const u8) ?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return guides.fetchUrlWithCurl(self.io, a, url);
        }
    };
    var cctx: CurlCtx = .{ .io = io };
    const entries = guides.checkGuideSources(gpa, io, guides_dir, .{ .ctx = &cctx, .fetchFn = CurlCtx.fetch }) catch return 1;
    defer {
        for (entries) |*e| e.deinit(gpa);
        gpa.free(entries);
    }
    var buf: [512]u8 = undefined;
    for (entries) |e| {
        const rec_short = if (e.recorded_sha256.len >= 8) e.recorded_sha256[0..8] else "none";
        const live_short = if (e.live_sha256.len >= 8) e.live_sha256[0..8] else "none";
        const line = std.mem.print(&buf, "[{s}] {s} <- {s} (checked={s}, recorded={s}, live={s}, {d} bytes; read-only)\n", .{
            @tagName(e.status), e.guide_id, e.url, e.checked_date, rec_short, live_short, e.bytes,
        }) catch continue;
        writeStdout(io, line);
        if (e.diff.len > 0 and e.status == .changed) {
            writeStdout(io, e.diff);
        }
    }
    return 0;
}

fn runLorasCmd(gpa: Allocator, io: std.Io, endpoint: protocol.Endpoint, opt: anytype) u8 {
    switch (opt.action) {
        .list => {
            // For human output, fetch `?all=1` so the on-disk `file` path is available beside each name (`#75`),
            // while filtering to offered items when `--all` is not set. `--json` preserves exact route output.
            const path: []const u8 = if (opt.json and !opt.all) "/image-loras" else "/image-loras?all=1";
            var resp = http.requestJson(gpa, io, endpoint, "GET", path, null) catch {
                writeStderr(io, "tau-imagine: failed to reach tau daemon (start `tau daemon` first)\n");
                return 1;
            };
            defer resp.deinit(gpa);
            if (resp.status >= 400) {
                writeStderr(io, resp.body);
                writeStderr(io, "\n");
                return 1;
            }
            if (opt.json) {
                writeStdout(io, resp.body);
                writeStdout(io, "\n");
                return 0;
            }
            const loras = dc.parseLorasJson(gpa, resp.body) catch return 1;
            defer {
                for (loras) |*l| l.deinit(gpa);
                if (loras.len > 0) gpa.free(loras);
            }
            var printed: usize = 0;
            var buf: [1024]u8 = undefined;
            for (loras) |l| {
                if (!opt.all and (!l.offered or l.missing)) continue;
                const line = formatLoraCliLine(&buf, l);
                writeStdout(io, line);
                printed += 1;
            }
            if (printed == 0) {
                writeStdout(io, if (opt.all) "(no LoRAs found)\n" else "(no offered LoRAs — run `tau-imagine loras list --all` then `tau-imagine loras offer <id>`)\n");
            }
            return 0;
        },
        .offer, .hide => {
            const target_id = opt.id orelse return 2;
            const enc_id = urlEncodeSegment(gpa, target_id) catch return 1;
            defer gpa.free(enc_id);
            const path = gpa.print("/image-loras/{s}", .{enc_id}) catch return 1;
            defer gpa.free(path);
            const body: []const u8 = if (opt.action == .offer) "{\"offered\":true}" else "{\"offered\":false}";
            var resp = http.requestRaw(gpa, io, endpoint, "PUT", path, "application/json", body, 1 << 20) catch {
                writeStderr(io, "tau-imagine: failed to reach tau daemon (start `tau daemon` first)\n");
                return 1;
            };
            defer resp.deinit(gpa);
            if (resp.status >= 400) {
                writeStderr(io, resp.body);
                writeStderr(io, "\n");
                return 1;
            }
            if (opt.json) {
                writeStdout(io, resp.body);
                writeStdout(io, "\n");
            } else {
                var buf: [256]u8 = undefined;
                const verb: []const u8 = if (opt.action == .offer) "offered" else "hidden";
                const msg = std.mem.print(&buf, "{s}: {s}\n", .{ verb, target_id }) catch "";
                writeStdout(io, msg);
            }
            return 0;
        },
    }
}

/// Formats one human-readable line for `tau-imagine loras`, including the on-disk path beside the name (`#75`).
pub fn formatLoraCliLine(buf: []u8, l: dc.LoraInfo) []const u8 {
    const status_tag: []const u8 = if (l.missing) "missing" else if (l.offered) "offered" else "hidden";
    const auto_tag: []const u8 = if (l.by_itself) " auto" else "";
    if (l.file.len > 0) {
        return std.mem.print(buf, "[{s}{s}]\t{s}\ttitle={s}\tstrength={d:.2}\t{s}\n", .{
            status_tag, auto_tag, l.id, l.title, l.default_strength, l.file,
        }) catch "";
    }
    return std.mem.print(buf, "[{s}{s}]\t{s}\ttitle={s}\tstrength={d:.2}\n", .{
        status_tag, auto_tag, l.id, l.title, l.default_strength,
    }) catch "";
}

fn urlEncodeSegment(gpa: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const hex = "0123456789ABCDEF";
    for (raw) |c| {
        const unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
        if (unreserved) {
            try out.append(gpa, c);
        } else {
            try out.append(gpa, '%');
            try out.append(gpa, hex[c >> 4]);
            try out.append(gpa, hex[c & 0x0F]);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn runCliTurn(
    gpa: Allocator,
    io: std.Io,
    endpoint: protocol.Endpoint,
    taste_dir: []const u8,
    guides_dir: []const u8,
    audit_model: ?[]const u8,
    opt: anytype,
) u8 {
    var http_be: dc.HttpBackend = .{ .io = io, .endpoint = endpoint };
    var caps = http_be.fetchCapabilities(gpa) catch return 1;
    defer caps.deinit(gpa);

    const mode: []const u8 = if (opt.edit_image != null) "edit" else "generate";
    const model_note: []const u8 = opt.model orelse "auto";

    var owned_sid: ?[]u8 = null;
    defer if (owned_sid) |s| gpa.free(s);

    const sid: []const u8 = opt.session_id orelse blk: {
        // Use the exact canonical stable prefix as position-0 system prompt so CLI Imagine
        // sessions share 100% of the warmed KV prefix (including MCP instructions, `#125`).
        const new_body = executor.buildCreateSessionBody(gpa, opt.cwd orelse ".", art.stable_system_prefix, null) catch return 1;
        defer gpa.free(new_body);

        var resp = http.requestJson(gpa, io, endpoint, "POST", "/sessions", new_body) catch {
            writeStderr(io, "tau-imagine: failed to connect to tau daemon (start `tau daemon` first)\n");
            return 1;
        };
        defer resp.deinit(gpa);
        if (resp.status >= 400) {
            writeStderr(io, resp.body);
            writeStderr(io, "\n");
            return 1;
        }
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, resp.body, .{}) catch return 1;
        defer parsed.deinit();
        const id_v = if (parsed.value == .object) parsed.value.object.get("id") else null;
        if (id_v == null or id_v.? != .string) return 1;
        owned_sid = gpa.dupe(u8, id_v.?.string) catch return 1;
        break :blk owned_sid.?;
    };

    var attached_uris: std.ArrayList([]u8) = .empty;
    defer {
        for (attached_uris.items) |u| gpa.free(u);
        attached_uris.deinit(gpa);
    }

    var note_buf: std.ArrayList(u8) = .empty;
    defer note_buf.deinit(gpa);

    if (opt.edit_image) |ep_path| {
        if (stageUpload(gpa, io, http_be.backend(), sid, ep_path, "base.png")) |uri| {
            attached_uris.append(gpa, uri) catch return 1;
            note_buf.appendSlice(gpa, "[EDIT MODE: source \"0\" is the attached base.png image.]") catch return 1;
            if (http_be.backend().getArtifact(gpa, sid, "base.png") catch null) |base_bytes| {
                defer gpa.free(base_bytes);
                if (sfmt.readImageDimensions(base_bytes)) |dims| {
                    if (sfmt.formatSourceContextLineAlloc(gpa, &caps, opt.model, dims.width, dims.height) catch null) |line| {
                        defer gpa.free(line);
                        note_buf.append(gpa, '\n') catch return 1;
                        note_buf.appendSlice(gpa, line) catch return 1;
                    }
                }
            }
        } else {
            writeStderr(io, "tau-imagine: failed to read --edit image file\n");
            return 2;
        }
    }
    if (opt.ref_image) |rp_path| {
        if (stageUpload(gpa, io, http_be.backend(), sid, rp_path, "refs/ref_r01.png")) |uri| {
            attached_uris.append(gpa, uri) catch return 1;
            if (note_buf.items.len > 0) note_buf.append(gpa, '\n') catch return 1;
            note_buf.appendSlice(gpa, "[REFERENCE IMAGE: \"ref_r01\" is attached for ref-to-image conditioning.]") catch return 1;
        } else {
            writeStderr(io, "tau-imagine: failed to read --ref image file\n");
            return 2;
        }
    }

    if (!opt.json) {
        var hdr_buf: [256]u8 = undefined;
        const hdr = std.mem.print(&hdr_buf, "tau-imagine: session {s} (mode={s}, model={s})\n", .{ sid, mode, model_note }) catch "";
        writeStdout(io, hdr);
    }

    var tool_ctx: v1.ToolContext = .{
        .io = io,
        .session_id = sid,
        .taste_dir = taste_dir,
        .guides_dir = guides_dir,
        .audit_model = audit_model,
        .caps = &caps,
        .backend = http_be.backend(),
    };
    defer tool_ctx.deinit(gpa);
    dstore.rebuildTrackerFromArtifacts(gpa, http_be.backend(), sid, &tool_ctx.tracker) catch |err| {
        std.log.scoped(.imagine).debug("tracker rebuild failed: {t}", .{err});
    };
    tool_ctx.tracker.beginRequest();
    if (opt.drafts != null or opt.check != null or opt.rounds_set) {
        var next_lim = tool_ctx.tracker.user_limits;
        if (opt.drafts) |dr| next_lim.drafts = dr;
        if (opt.check) |ck| next_lim.check = ck;
        if (opt.rounds_set) next_lim.rounds = opt.rounds;
        dstore.applyTurnLimits(gpa, http_be.backend(), sid, &tool_ctx.tracker, next_lim, opt.request) catch |err| {
            std.log.scoped(.imagine).debug("applyTurnLimits failed: {t}", .{err});
        };
    }
    if (dstore.formatLimitsDirective(gpa, tool_ctx.tracker.user_limits) catch null) |dir| {
        defer gpa.free(dir);
        const tr = std.mem.trim(u8, dir, " \t\r\n");
        if (tr.len > 0) {
            if (note_buf.items.len > 0) note_buf.append(gpa, '\n') catch return 1;
            note_buf.appendSlice(gpa, tr) catch return 1;
        }
    }
    const has_base_photo: bool = if (opt.edit_image != null) true else blk: {
        const b = http_be.backend().getArtifact(gpa, sid, "base.png") catch break :blk false;
        gpa.free(b);
        break :blk true;
    };
    if (dstore.formatStartingSourceDirective(gpa, &tool_ctx.tracker, has_base_photo) catch null) |sdir| {
        defer gpa.free(sdir);
        if (sdir.len > 0) {
            if (note_buf.items.len > 0) note_buf.append(gpa, '\n') catch return 1;
            note_buf.appendSlice(gpa, sdir) catch return 1;
        }
    }

    const eff_max_steps: ?u32 = opt.max_steps orelse dstore.stepBudgetForLimits(tool_ctx.tracker.user_limits);
    const eff_note: ?[]const u8 = if (note_buf.items.len > 0) note_buf.items else null;
    const imgs_const: []const []const u8 = @ptrCast(attached_uris.items);
    const turn_body = std.json.Stringify.valueAlloc(gpa, .{
        .content = opt.request,
        .note = eff_note,
        .images = imgs_const,
        .max_steps = eff_max_steps,
        .detach = true,
    }, .{ .emit_null_optional_fields = false }) catch return 1;
    defer gpa.free(turn_body);

    const path = gpa.print("/sessions/{s}/turns", .{sid}) catch return 1;
    defer gpa.free(path);

    const cli_submit = struct {
        fn submit(raw: *anyopaque, a: Allocator, session_id: []const u8, req: protocol.ToolResultRequest) bool {
            const be: *dc.HttpBackend = @ptrCast(@alignCast(raw));
            return be.submitToolResult(a, session_id, req);
        }
    };
    const CliStartPrint = struct {
        io: std.Io,
        json: bool,
        fn onStart(raw: *anyopaque, name: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.json) return;
            var buf: [160]u8 = undefined;
            const msg = std.mem.print(&buf, "\n[tool] {s}\n", .{name}) catch "";
            writeStderr(self.io, msg);
        }
    };
    var start_printer: CliStartPrint = .{ .io = io, .json = opt.json };
    var worker: executor.ToolWorker = .{
        .gpa = gpa,
        .io = io,
        .tool_ctx = &tool_ctx,
        .sid = sid,
        .submit_ctx = &http_be,
        .submitToolResultFn = cli_submit.submit,
        .on_start_ctx = &start_printer,
        .onToolStartFn = CliStartPrint.onStart,
    };
    worker.start();
    defer worker.finishAndJoin();

    const CliHandler = struct {
        gpa: Allocator,
        io: std.Io,
        worker: *executor.ToolWorker,
        json: bool,
        had_error: bool = false,

        fn onLine(ctx_ptr: *anyopaque, json_line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (self.json) {
                writeStdout(self.io, json_line);
                writeStdout(self.io, "\n");
            }
            const parsed = std.json.parseFromSlice(protocol.TurnEvent, self.gpa, json_line, .{
                .ignore_unknown_fields = true,
            }) catch return;
            defer parsed.deinit();
            const ev = parsed.value;
            switch (ev.type) {
                .delta => {
                    if (!self.json) {
                        if (ev.text) |t| writeStdout(self.io, t);
                    }
                },
                .tool_call_request => {
                    const cid = ev.call_id orelse return;
                    const name = ev.name orelse return;
                    const args_json = ev.arguments orelse "{}";
                    self.worker.enqueue(cid, name, args_json);
                },
                .image_stage => {
                    if (!self.json) {
                        if (ev.stage) |st| {
                            var buf: [128]u8 = undefined;
                            const msg = std.mem.print(&buf, "[stage] {s} (img {d}/{d})\n", .{
                                st,
                                (ev.image orelse 0) + 1,
                                ev.images orelse 1,
                            }) catch "";
                            writeStderr(self.io, msg);
                        }
                    }
                },
                .image_step => {
                    if (!self.json) {
                        const step_n: u32 = if (ev.step) |sv| switch (sv) {
                            .num => |n| n,
                            .kind => 0,
                        } else 0;
                        var buf: [128]u8 = undefined;
                        const msg = std.mem.print(&buf, "[step] {d}/{d} (img {d}/{d})\n", .{
                            step_n,
                            ev.steps orelse 0,
                            (ev.image orelse 0) + 1,
                            ev.images orelse 1,
                        }) catch "";
                        writeStderr(self.io, msg);
                    }
                },
                .image_done => {
                    if (!self.json) {
                        var buf: [160]u8 = undefined;
                        const msg = std.mem.print(&buf, "[image] {d}/{d} ready ({s})\n", .{
                            (ev.image orelse 0) + 1,
                            ev.images orelse 1,
                            ev.media orelse "media",
                        }) catch "";
                        writeStderr(self.io, msg);
                    }
                },
                .tool_end => {
                    if (!self.json) {
                        var buf: [160]u8 = undefined;
                        const msg = std.mem.print(&buf, "[done] {s} (exit={d})\n", .{
                            ev.name orelse "tool",
                            ev.exit_code orelse 0,
                        }) catch "";
                        writeStderr(self.io, msg);
                    }
                },
                .image_kept => {
                    if (!self.json) {
                        if (ev.reason) |r| {
                            var buf: [96]u8 = undefined;
                            const msg = std.mem.print(&buf, "[kept] stop_reason={s}\n", .{r}) catch "";
                            writeStderr(self.io, msg);
                        }
                    }
                },
                .turn_done => {
                    self.worker.waitForIdle();
                    if (!self.json) {
                        if (ev.max_steps_reached orelse false) {
                            writeStderr(self.io, "[stop_reason=step_limit]\n");
                        }
                        writeStdout(self.io, "\n");
                    }
                },
                .@"error" => {
                    self.had_error = true;
                    const is_cancelled = (if (ev.reason) |r| std.mem.eql(u8, r, "cancelled") else false) or
                        (if (ev.message) |m| std.mem.find(u8, m, "cancelled") != null else false);
                    if (is_cancelled) self.worker.cancelNow();
                    if (!self.json) {
                        if (ev.reason) |r| {
                            var buf: [96]u8 = undefined;
                            const msg = std.mem.print(&buf, "[stop_reason={s}]\n", .{r}) catch "";
                            writeStderr(self.io, msg);
                        }
                        writeStderr(self.io, "tau-imagine error: ");
                        writeStderr(self.io, ev.message orelse "unknown");
                        writeStderr(self.io, "\n");
                    }
                },
                else => {},
            }
        }
    };

    var handler: CliHandler = .{
        .gpa = gpa,
        .io = io,
        .worker = &worker,
        .json = opt.json,
    };
    http.postSse(gpa, io, endpoint, path, turn_body, .{
        .ctx = &handler,
        .onJsonLineFn = CliHandler.onLine,
    }) catch {
        writeStderr(io, "tau-imagine: stream failed\n");
        return 1;
    };
    if (!worker.cancelled.load(.acquire)) worker.waitForIdle();
    return if (handler.had_error) 1 else 0;
}

fn stageUpload(
    gpa: Allocator,
    io: std.Io,
    backend: dc.Backend,
    sid: []const u8,
    src_path: []const u8,
    rel_dst: []const u8,
) ?[]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .limited(32 << 20)) catch return null;
    defer gpa.free(raw);
    backend.putArtifact(gpa, sid, rel_dst, raw) catch |err| {
        std.log.scoped(.imagine).warn("best-effort artifact upload failed for {s}: {t}", .{ rel_dst, err });
    };
    return art.encodePngDataUri(gpa, raw) catch null;
}

const writeStdout = protocol.wire.writeStdout;
const writeStderr = protocol.wire.writeStderr;

const usage_text =
    \\tau-imagine - multimodal Art-Director CLI & Studio Web UI powered by tau daemon
    \\
    \\Usage:
    \\  tau-imagine studio [--listen <host:port>] [--socket <path> | --host <host:port>]
    \\  tau-imagine guides [list|check]
    \\  tau-imagine loras [list [--all] [--json] | offer <id> | hide <id>]
    \\  tau-imagine [options] "<request>"
    \\
    \\Options:
    \\  --socket <path>        Connect to tau daemon Unix socket (or TAU_SOCKET)
    \\  --host <host:port>     Connect to tau daemon TCP endpoint (or TAU_HOST)
    \\  -s, --session <id>     Continue an existing tau daemon session
    \\  --cwd <dir>            Working directory for a new session
    \\  --edit <img.png>       Stage base.png (source "0") for edit mode
    \\  --ref <img.png>        Stage ref_r01.png for ref-to-image conditioning
    \\  --model <id>           Preferred image model (auto|qwen-image-2.1-turbo|ideogram-4.6)
    \\  --drafts <1..8>        Draft batch size ceiling (default: 3)
    \\  --rounds <0..50|none>  Max autonomous retouch rounds (`none` = unlimited, default: 3)
    \\  --no-check             Disable automatic blind auditor checks
    \\  --steps <N>            Max agent steps (default: auto-scaled from --rounds; unlimited with --rounds none)
    \\  --json                 Emit raw NDJSON SSE events to stdout
    \\  --log-level <spec>     Log filter (e.g. warn,imagine_studio=debug)
    \\  -V, --version          Print version
    \\  -h, --help             Show this help
    \\
;

test "tau-imagine parseArgs covers studio server and CLI image generation flags" {
    const c1 = try parseArgs(&.{ "studio", "--listen", "127.0.0.1:7430", "--host", "127.0.0.1:7420" });
    try std.testing.expectEqualStrings("127.0.0.1:7430", c1.studio.listen);
    try std.testing.expectEqualStrings("127.0.0.1:7420", c1.studio.host.?);

    const c2 = try parseArgs(&.{ "a red mug", "--model", "ideogram-4.6", "--edit", "base.png", "--ref", "r.png", "--steps", "12", "--json" });
    try std.testing.expectEqualStrings("a red mug", c2.run.request);
    try std.testing.expectEqualStrings("ideogram-4.6", c2.run.model.?);
    try std.testing.expectEqualStrings("base.png", c2.run.edit_image.?);
    try std.testing.expectEqualStrings("r.png", c2.run.ref_image.?);
    try std.testing.expectEqual(@as(?u32, 12), c2.run.max_steps);
    try std.testing.expect(c2.run.json);

    try std.testing.expectError(error.UnknownFlag, parseArgs(&.{"--bogus"}));
}

test {
    _ = dc;
    _ = art;
    _ = dstore;
    _ = iprefs;
    _ = guides;
    _ = ideo_lint;
    _ = pwriter;
    _ = v1;
    _ = director;
    _ = v2;
    _ = executor;
    _ = studio;
    _ = @import("imagine_63_test.zig");
    _ = @import("imagine_68_test.zig");
    _ = @import("imagine_69_test.zig");
    _ = @import("imagine_70_test.zig");
    _ = @import("imagine_71_test.zig");
    _ = @import("imagine_72_74_test.zig");
    _ = @import("imagine_92_test.zig");
    _ = @import("imagine_97_test.zig");
    _ = @import("imagine_101_test.zig");
    _ = @import("imagine_111_test.zig");
    _ = @import("imagine_112_test.zig");
    _ = @import("imagine_113_test.zig");
    _ = @import("imagine_115_116_test.zig");
    _ = @import("imagine_117_118_119_test.zig");
    _ = @import("imagine_120_121_test.zig");
    _ = @import("imagine_122_123_test.zig");
    _ = @import("edge_check.zig");
    _ = @import("imagine_128_test.zig");
}
