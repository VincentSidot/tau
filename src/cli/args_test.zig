//! Unit tests for `src/cli/args.zig` CLI argument parsing.

const std = @import("std");
const protocol = @import("protocol");
const args = @import("args.zig");
const vault_cmd = args.vault_cmd;
const parseArgs = args.parseArgs;

test "parseArgs covers fork, distill, compact, vault, skills, watch, and chat --desktop" {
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

    const cw = try parseArgs(&.{ "watch", "-s", "s-1", "--interval", "500" });
    try std.testing.expectEqualStrings("s-1", cw.watch.session_id.?);
    try std.testing.expectEqual(@as(u64, 500), cw.watch.interval_ms);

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

    const c12 = try parseArgs(&.{ "chat", "-s", "s-9", "-b", "exp", "--reasoning", "off", "--allowed-tools", "read,edit", "--thoughts" });
    try std.testing.expectEqualStrings("s-9", c12.chat.session_id.?);
    try std.testing.expectEqualStrings("exp", c12.chat.branch.?);
    try std.testing.expectEqualStrings("off", c12.chat.reasoning.?);
    try std.testing.expectEqualStrings("read,edit", c12.chat.allowed_tools_csv.?);
    try std.testing.expect(c12.chat.show_thoughts);

    const c13 = try parseArgs(&.{ "chat", "--no-daemon", "--neutrino", "http://100.64.0.3:8081" });
    try std.testing.expect(c13.chat.conn.no_daemon);
    try std.testing.expectEqualStrings("http://100.64.0.3:8081", c13.chat.conn.neutrino_url.?);

    const c15 = try parseArgs(&.{ "daemon", "--log-level", "debug" });
    try std.testing.expectEqualStrings("debug", c15.daemon.log_level.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:13703", c15.daemon.neutrino_url);

    const c16 = try parseArgs(&.{ "chat", "--private" });
    try std.testing.expect(c16.chat.private);
    const c17 = try parseArgs(&.{ "chat", "-p" });
    try std.testing.expect(c17.chat.private);
    const c18 = try parseArgs(&.{ "new", "-p", "--quiet" });
    try std.testing.expect(c18.new_session.private);
    try std.testing.expect(c18.new_session.quiet);

    const c19 = try parseArgs(&.{ "new", "--plain" });
    try std.testing.expect(c19.new_session.plain);
    const c20 = try parseArgs(&.{ "chat", "--plain" });
    try std.testing.expect(c20.chat.plain);
    const c21 = try parseArgs(&.{ "vault", "init", "--label", "primary", "--json" });
    try std.testing.expectEqual(vault_cmd.VaultAction.init, c21.vault.opts.action);
    try std.testing.expectEqualStrings("primary", c21.vault.opts.label.?);
    try std.testing.expect(c21.vault.conn.json);
    const c22 = try parseArgs(&.{ "vault", "unlock", "--os-keyring" });
    try std.testing.expectEqual(vault_cmd.VaultAction.unlock, c22.vault.opts.action);
    try std.testing.expect(c22.vault.opts.use_os_keyring);
    const c23 = try parseArgs(&.{ "vault", "add-slot", "--kind", "webauthn_prf", "--kek-b64", "abc", "--label", "yubi" });
    try std.testing.expectEqual(protocol.vault.SlotKind.webauthn_prf, c23.vault.opts.kind);
    const c24 = try parseArgs(&.{ "vault", "rm-slot", "slot-2" });
    try std.testing.expectEqualStrings("slot-2", c24.vault.opts.slot_id.?);
    const c25 = try parseArgs(&.{ "vault", "export-session", "-s", "s-1" });
    try std.testing.expectEqualStrings("s-1", c25.vault.opts.session_id.?);
    const c26 = try parseArgs(&.{ "vault", "grant", "-s", "s-1", "--ttl", "30m", "--frozen", "--label", "rev" });
    try std.testing.expectEqual(vault_cmd.VaultAction.grant, c26.vault.opts.action);
    try std.testing.expectEqual(@as(u64, 1800), c26.vault.opts.ttl_seconds.?);
    try std.testing.expect(c26.vault.opts.frozen);
    const c27 = try parseArgs(&.{ "vault", "revoke", "g-1234abcd" });
    try std.testing.expectEqualStrings("g-1234abcd", c27.vault.opts.grant_id.?);
    const c28 = try parseArgs(&.{ "skills", "show", "code-review", "--json" });
    try std.testing.expectEqualStrings("code-review", c28.skills.show_name.?);
    try std.testing.expect(c28.skills.conn.json);

    // #41: tau chat --desktop[=live|pip] & --desktop-socket
    const c29 = try parseArgs(&.{ "chat", "--desktop" });
    try std.testing.expectEqual(protocol.desktop.DesktopMode.live, c29.chat.desktop_mode.?);
    const c30 = try parseArgs(&.{ "chat", "--desktop=pip", "--desktop-socket", "/tmp/d.sock" });
    try std.testing.expectEqual(protocol.desktop.DesktopMode.pip, c30.chat.desktop_mode.?);
    try std.testing.expectEqualStrings("/tmp/d.sock", c30.chat.desktop_socket.?);

    // Each option of a conversation starts one.
    const c31 = try parseArgs(&.{ "chat", "--voice", "amy", "--speed", "1.1", "--thinking", "low", "--hold", "--once" });
    const talk = c31.chat.talk.?;
    try std.testing.expectEqualStrings("amy", talk.voice.?);
    try std.testing.expect(talk.pace.? == 110 and !talk.hands_free.? and talk.once and talk.lang == null);
    try std.testing.expectEqualStrings("low", c31.chat.reasoning.?);
    try std.testing.expect((try parseArgs(&.{ "chat", "--talk" })).chat.talk.?.hands_free == null);
    try std.testing.expect((try parseArgs(&.{"chat"})).chat.talk == null);
    for ([_][]const u8{ "0.4", "2", "nan", "fast" }) |n| try std.testing.expectError(error.InvalidNumber, parseArgs(&.{ "chat", "--speed", n }));
}
