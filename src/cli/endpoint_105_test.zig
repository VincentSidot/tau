//! Unit & integration tests for daemon endpoint resolution precedence across
//! `tau` client commands (`tau`, `tau chat`) and `tau daemon` (`#105`).

const std = @import("std");
const daemon = @import("daemon");
const http = @import("http");
const cli = @import("root.zig");
const args = @import("args.zig");

const testing = std.testing;

test "#105: client command endpoint precedence (CLI option > TAU_SOCKET/TAU_HOST > default) including tau chat" {
    const gpa = testing.allocator;

    var env_default = std.process.Environ.Map.init(gpa);
    defer env_default.deinit();
    try env_default.put("XDG_RUNTIME_DIR", "/run/user/1000");

    // 1. Default when neither CLI option nor env var is set.
    {
        const cmd = try args.parseArgs(&.{"health"});
        var ep = try cli.resolveClientEndpoint(gpa, &env_default, cmd.health);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("/run/user/1000/tau/taud.sock", ep.endpoint.unix);
    }

    // 2. TAU_SOCKET env var overrides default (for both `tau ls` and `tau chat`).
    var env_sock = std.process.Environ.Map.init(gpa);
    defer env_sock.deinit();
    try env_sock.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try env_sock.put("TAU_SOCKET", "/tmp/from-env.sock");
    {
        const cmd = try args.parseArgs(&.{"ls"});
        var ep = try cli.resolveClientEndpoint(gpa, &env_sock, cmd.ls);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("/tmp/from-env.sock", ep.endpoint.unix);
    }
    {
        const cmd = try args.parseArgs(&.{"chat"});
        var ep = try cli.resolveClientEndpoint(gpa, &env_sock, cmd.chat.conn);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("/tmp/from-env.sock", ep.endpoint.unix);
    }

    // 3. TAU_HOST env var overrides default.
    var env_host = std.process.Environ.Map.init(gpa);
    defer env_host.deinit();
    try env_host.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try env_host.put("TAU_HOST", "10.0.0.5:8080");
    {
        const cmd = try args.parseArgs(&.{"chat"});
        var ep = try cli.resolveClientEndpoint(gpa, &env_host, cmd.chat.conn);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("10.0.0.5", ep.endpoint.tcp.host);
        try testing.expectEqual(@as(u16, 8080), ep.endpoint.tcp.port);
    }

    // 4. Explicit CLI `--socket` overrides TAU_SOCKET and TAU_HOST; `--host` overrides TAU_SOCKET and TAU_HOST.
    var env_both = std.process.Environ.Map.init(gpa);
    defer env_both.deinit();
    try env_both.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try env_both.put("TAU_SOCKET", "/tmp/from-env.sock");
    try env_both.put("TAU_HOST", "10.0.0.5:8080");
    {
        const cmd = try args.parseArgs(&.{ "chat", "--socket", "/tmp/from-flag.sock" });
        var ep = try cli.resolveClientEndpoint(gpa, &env_both, cmd.chat.conn);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("/tmp/from-flag.sock", ep.endpoint.unix);
    }
    {
        const cmd = try args.parseArgs(&.{ "health", "--host", "127.0.0.1:9999" });
        var ep = try cli.resolveClientEndpoint(gpa, &env_both, cmd.health);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("127.0.0.1", ep.endpoint.tcp.host);
        try testing.expectEqual(@as(u16, 9999), ep.endpoint.tcp.port);
    }
}

test "#105: tau daemon listen precedence (--listen/--socket > TAU_SOCKET > default) and live round-trip" {
    const gpa = testing.allocator;
    const io = testing.io;

    var env_default = std.process.Environ.Map.init(gpa);
    defer env_default.deinit();
    try env_default.put("XDG_RUNTIME_DIR", "/run/user/1000");

    // 1. Default socket when neither flag nor TAU_SOCKET is set.
    {
        const cmd = try args.parseArgs(&.{"daemon"});
        var ep = try cli.resolveDaemonListenEndpoint(gpa, &env_default, cmd.daemon.socket, cmd.daemon.listen);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("/run/user/1000/tau/taud.sock", ep.endpoint.unix);
    }

    // 2. TAU_SOCKET overrides default when --socket is absent.
    var env_sock = std.process.Environ.Map.init(gpa);
    defer env_sock.deinit();
    try env_sock.put("XDG_RUNTIME_DIR", "/run/user/1000");
    try env_sock.put("TAU_SOCKET", "/tmp/daemon-env.sock");
    {
        const cmd = try args.parseArgs(&.{"daemon"});
        var ep = try cli.resolveDaemonListenEndpoint(gpa, &env_sock, cmd.daemon.socket, cmd.daemon.listen);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("/tmp/daemon-env.sock", ep.endpoint.unix);
    }

    // 3. Explicit --socket and --listen override TAU_SOCKET.
    {
        const cmd = try args.parseArgs(&.{ "daemon", "--socket", "/tmp/daemon-flag.sock" });
        var ep = try cli.resolveDaemonListenEndpoint(gpa, &env_sock, cmd.daemon.socket, cmd.daemon.listen);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("/tmp/daemon-flag.sock", ep.endpoint.unix);
    }
    {
        const cmd = try args.parseArgs(&.{ "daemon", "--listen", "127.0.0.1:7777" });
        var ep = try cli.resolveDaemonListenEndpoint(gpa, &env_sock, cmd.daemon.socket, cmd.daemon.listen);
        defer ep.deinit(gpa);
        try testing.expectEqualStrings("127.0.0.1", ep.endpoint.tcp.host);
        try testing.expectEqual(@as(u16, 7777), ep.endpoint.tcp.port);
    }

    // 4. Live round-trip: daemon and client both pick up TAU_SOCKET and talk to each other.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_path);
    const sock_path = try gpa.print("{s}/custom.sock", .{root_path});
    defer gpa.free(sock_path);
    const sessions_dir = try gpa.print("{s}/sessions", .{root_path});
    defer gpa.free(sessions_dir);

    var env_live = std.process.Environ.Map.init(gpa);
    defer env_live.deinit();
    try env_live.put("TAU_SOCKET", sock_path);

    var listen_ep = try cli.resolveDaemonListenEndpoint(gpa, &env_live, null, null);
    defer listen_ep.deinit(gpa);
    var client_ep = try cli.resolveClientEndpoint(gpa, &env_live, .{});
    defer client_ep.deinit(gpa);

    var d = try daemon.Daemon.bind(gpa, io, .{
        .endpoint = listen_ep.endpoint,
        .sessions_dir = sessions_dir,
        .auto_title = false,
    });
    const th = try std.Thread.spawn(.{}, daemon.Daemon.serveUntilStopped, .{&d});
    defer {
        d.requestStop();
        th.join();
        d.deinit();
    }

    var resp = try http.requestJson(gpa, io, client_ep.endpoint, "GET", "/health", null);
    defer resp.deinit(gpa);
    try testing.expectEqual(@as(u16, 200), resp.status);
    try testing.expect(std.mem.find(u8, resp.body, "\"status\":\"ok\"") != null);
}
