//! `std.Io`-native async-ready `App(Model)` runtime (structured concurrency via
//! `std.Io.Group`, bounded `std.Io.Queue` with native event coalescing, Kitty
//! Escape timeout disambiguation, `SIGWINCH` self-pipe, and `DEC 2026` frame
//! pacing) plus deterministic headless `TestHarness(Model)` (zero TTY needed).

const std = @import("std");
const style = @import("style.zig");
const input = @import("input.zig");
const buffer = @import("buffer.zig");
const term = @import("term.zig");

const Allocator = std.mem.Allocator;

/// Unified event envelope delivered to `Model.update(ev, ctx)`.
pub fn AppEvent(Custom: type) type {
    return union(enum) {
        /// Keyboard event (UTF-8, Kitty CSI-u press/repeat/release, modifiers, arrows, Fn).
        key: input.KeyEvent,
        /// SGR mouse press/release/drag/scroll event.
        mouse: input.MouseEvent,
        /// Bracketed paste start sentinel.
        paste_start,
        /// Copy of pasted text chunk (owned inside bounded inline buffer; zero heap alloc).
        paste_chunk: PasteSlice,
        /// Bracketed paste end sentinel.
        paste_end,
        /// Terminal focus gained.
        focus_gained,
        /// Terminal focus lost.
        focus_lost,
        /// Terminal resized (`cols`, `rows`, updated pixel cell metrics).
        resize: term.TermGeometry,
        /// Periodic frame / animation tick (only emitted when enabled).
        tick: u64,
        /// Application-specific async event (e.g. SSE tokens, daemon telemetry, audio VU).
        custom: Custom,
    };
}

/// Inline bounded paste payload so paste events travel through `std.Io.Queue`
/// without heap allocation or dangling slice lifetimes.
pub const PasteSlice = struct {
    buf: [64]u8 = undefined,
    len: u8 = 0,

    /// Returns the valid UTF-8 slice stored in this chunk.
    pub fn slice(self: *const PasteSlice) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Something that needs the terminal for itself, such as an editor. `run` may block: the model
/// hears what happened meanwhile afterwards, then the event `run` gave.
pub fn Loan(Custom: type) type {
    return struct {
        ctx: *anyopaque,
        run: *const fn (*anyopaque, std.Io) Custom,
    };
}

/// Runtime context passed to `Model.update(ev, ctx)` so models can spawn
/// structured async tasks, push custom events, request redraws, or quit cleanly.
pub fn Context(Custom: type) type {
    const Ev = AppEvent(Custom);
    return struct {
        io: std.Io,
        gpa: Allocator,
        queue: *std.Io.Queue(Ev),
        tasks: *std.Io.Group,
        screen: *buffer.Screen,
        caps: term.TermCaps,
        should_quit: bool = false,
        dirty: bool = true,
        /// Who takes the terminal at the end of the current event batch.
        loan: ?Loan(Custom) = null,

        const Self = @This();

        /// Requests a clean exit at the end of the current event batch.
        pub fn quit(self: *Self) void {
            self.should_quit = true;
        }

        /// Marks the viewport dirty so the next frame renders immediately.
        pub fn markDirty(self: *Self) void {
            self.dirty = true;
        }

        /// Forces a full screen repaint (e.g. on `Ctrl+L`).
        pub fn invalidate(self: *Self) void {
            self.dirty = true;
            self.screen.invalidate();
        }

        /// Pushes an application-defined custom event onto the unified `std.Io.Queue`.
        pub fn post(self: *Self, ev: Custom) (std.Io.QueueClosedError || std.Io.Cancelable)!void {
            try self.queue.putOne(self.io, .{ .custom = ev });
        }

        /// Spawns a concurrent background task owned by the app's `std.Io.Group`
        /// (automatically canceled and joined when the app exits).
        pub fn spawn(
            self: *Self,
            function: anytype,
            args: std.meta.ArgsTuple(@TypeOf(function)),
        ) std.Io.ConcurrentError!void {
            try self.tasks.concurrent(self.io, function, args);
        }
    };
}

/// Configuration for `App(Model).run()`.
pub const RunOptions = struct {
    term_opts: term.EnterOptions = .{},
    /// Optional periodic animation/telemetry tick interval (`0` = disabled, 0% idle CPU).
    tick_interval_ms: u32 = 0,
    /// Minimum milliseconds between rendered frames (16 ms ~= 60 FPS cap).
    frame_budget_ms: u32 = 16,
    /// Theme on a dark ground (also when the terminal does not say).
    theme: style.Theme = style.Theme.dark,
    /// Theme on a light ground; `null` keeps `theme`.
    theme_light: ?style.Theme = null,
};

/// Errors returned by `App(Model).run()`.
pub const RunError = term.EnterError ||
    Allocator.Error ||
    std.Io.ConcurrentError ||
    buffer.Screen.FlushError;

/// `comptime`-specialized MVU TUI application runtime built natively on `std.Io`.
///
/// `Model` must declare:
/// - `pub const CustomEvent = ...;` (use `void` if no custom async events)
/// - `pub fn update(self: *Model, ev: AppEvent(CustomEvent), ctx: *Context(CustomEvent)) Allocator.Error!void`
/// - `pub fn view(self: *const Model, surf: buffer.Surface, theme: style.Theme) void`
pub fn App(Model: type) type {
    verifyModel(Model);
    const custom_type = Model.CustomEvent;
    const Ev = AppEvent(custom_type);

    return struct {
        /// Runs `model` interactively in raw mode on `io` until `ctx.quit()` or EOF/cancel.
        pub fn run(gpa: Allocator, io: std.Io, model: *Model, opts: RunOptions) RunError!void {
            var raw_term = try term.RawTerminal.enter(io, opts.term_opts);
            defer raw_term.deinit(io);

            var screen = buffer.Screen.init(gpa);
            defer screen.deinit();
            screen.color_depth = raw_term.caps.color_depth;
            screen.kitty_graphics = raw_term.caps.kitty_graphics;
            screen.ground = raw_term.ground;
            const init_geom = raw_term.geometry(io);
            screen.cell_metrics = init_geom.cellMetrics();
            try screen.resize(init_geom.cols, init_geom.rows);

            const base = if (raw_term.caps.isLight()) opts.theme_light orelse opts.theme else opts.theme;
            const theme = base.adapt(raw_term.caps.color_depth);

            var ring: [256]Ev = undefined;
            var queue: std.Io.Queue(Ev) = .init(&ring);
            defer queue.close(io);

            var tasks: std.Io.Group = .init;
            defer tasks.cancel(io);
            // What holds the terminal, apart from the tasks of the model: it is lent sometimes.
            var hands: std.Io.Group = .init;
            defer hands.cancel(io);
            try hold(io, &hands, &raw_term, &queue, opts);

            var ctx: Context(custom_type) = .{
                .io = io,
                .gpa = gpa,
                .queue = &queue,
                .tasks = &tasks,
                .screen = &screen,
                .caps = raw_term.caps,
            };

            // Initial paint before blocking on first event.
            screen.beginFrame();
            model.view(screen.surface(), theme);
            try screen.flush(io, raw_term.stdout_file);
            ctx.dirty = false;

            var last_paint = std.Io.Timestamp.now(io, .awake);
            const budget_ns: i96 = @as(i96, opts.frame_budget_ms) * std.time.ns_per_ms;
            var batch: [64]Ev = undefined;

            while (!ctx.should_quit) {
                const n = queue.get(io, &batch, 1) catch |err| switch (err) {
                    error.Closed, error.Canceled => break,
                };

                for (batch[0..n]) |ev| {
                    switch (ev) {
                        .resize => |g| {
                            screen.cell_metrics = g.cellMetrics();
                            try screen.resize(g.cols, g.rows);
                            ctx.dirty = true;
                        },
                        else => {},
                    }
                    try model.update(ev, &ctx);
                    if (ctx.should_quit) break;
                }

                if (ctx.should_quit) break;

                if (ctx.loan) |loan| {
                    ctx.loan = null;
                    hands.cancel(io);
                    var held: std.ArrayList(Ev) = .empty;
                    defer held.deinit(gpa);
                    const back = lend(gpa, io, &raw_term, loan, &queue, &held);
                    raw_term.takeBack(io) catch |err| {
                        try model.update(.{ .custom = back }, &ctx);
                        return err;
                    };
                    // The other program drew over everything, maybe in a window of another size.
                    const geom = raw_term.geometry(io);
                    screen.cell_metrics = geom.cellMetrics();
                    try screen.resize(geom.cols, geom.rows);
                    ctx.invalidate();
                    try hold(io, &hands, &raw_term, &queue, opts);
                    try model.update(.{ .resize = geom }, &ctx);
                    for (held.items) |ev| try model.update(ev, &ctx);
                    try model.update(.{ .custom = back }, &ctx);
                    if (ctx.should_quit) break;
                }

                if (ctx.dirty) {
                    const now = std.Io.Timestamp.now(io, .awake);
                    const elapsed = last_paint.durationTo(now).nanoseconds;
                    if (elapsed >= budget_ns or n < batch.len) {
                        screen.beginFrame();
                        model.view(screen.surface(), theme);
                        try screen.flush(io, raw_term.stdout_file);
                        last_paint = std.Io.Timestamp.now(io, .awake);
                        ctx.dirty = false;
                    }
                }
            }
        }

        /// Listens to the terminal: keys, size, time.
        fn hold(io: std.Io, hands: *std.Io.Group, raw_term: *const term.RawTerminal, queue: *std.Io.Queue(Ev), opts: RunOptions) std.Io.ConcurrentError!void {
            try hands.concurrent(io, stdinReaderTask, .{ io, raw_term.stdin_file, queue });
            if (raw_term.resize_rd) |rd_file| {
                try hands.concurrent(io, resizeWatcherTask, .{ io, rd_file, raw_term.stdout_file, queue });
            }
            if (opts.tick_interval_ms > 0) {
                try hands.concurrent(io, tickerTask, .{ io, opts.tick_interval_ms, queue });
            }
        }

        /// Gives the terminal back as it was found, and waits for `loan`. What comes meanwhile is
        /// put in `held`, so that nobody who tells something has to wait.
        fn lend(gpa: Allocator, io: std.Io, raw_term: *term.RawTerminal, loan: Loan(custom_type), queue: *std.Io.Queue(Ev), held: *std.ArrayList(Ev)) custom_type {
            raw_term.deinit(io);
            var over: std.atomic.Value(bool) = .init(false);
            var fut = io.concurrent(borrow, .{ io, loan, &over, queue }) catch return loan.run(loan.ctx, io);
            var batch: [64]Ev = undefined;
            while (!over.load(.acquire)) {
                const n = queue.get(io, &batch, 1) catch break;
                for (batch[0..n]) |ev| {
                    if (ev == .tick) continue;
                    // Without memory it is lost, as when a reader is too slow.
                    held.append(gpa, ev) catch break;
                }
            }
            return fut.await(io);
        }

        fn borrow(io: std.Io, loan: Loan(custom_type), over: *std.atomic.Value(bool), queue: *std.Io.Queue(Ev)) custom_type {
            const back = loan.run(loan.ctx, io);
            over.store(true, .release);
            // Wakes who waits.
            queue.putOneUncancelable(io, .{ .tick = 0 }) catch return back;
            return back;
        }

        fn stdinReaderTask(io: std.Io, stdin_file: std.Io.File, queue: *std.Io.Queue(Ev)) std.Io.Cancelable!void {
            var parser: input.Parser = .{};
            var buf: [128]u8 = undefined;

            while (true) {
                const read_res = if (parser.hasPendingEscape())
                    io.operateTimeout(.{ .file_read_streaming = .{
                        .file = stdin_file,
                        .data = &.{&buf},
                    } }, .{ .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake } }) catch |err| switch (err) {
                        error.Timeout => {
                            if (parser.flushPendingEscape()) |esc_ev| {
                                pushInputEvent(io, queue, esc_ev) catch return;
                            }
                            continue;
                        },
                        error.Canceled => return error.Canceled,
                        error.ConcurrencyUnavailable => continue,
                    }
                else
                    io.operate(.{ .file_read_streaming = .{
                        .file = stdin_file,
                        .data = &.{&buf},
                    } }) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                    };

                const n = read_res.file_read_streaming catch {
                    queue.close(io);
                    return;
                };
                if (n == 0) {
                    queue.close(io);
                    return;
                }

                var it = parser.feed(buf[0..n]);
                while (it.next()) |in_ev| {
                    pushInputEvent(io, queue, in_ev) catch return;
                }
            }
        }

        fn resizeWatcherTask(
            io: std.Io,
            rd_file: std.Io.File,
            stdout_file: std.Io.File,
            queue: *std.Io.Queue(Ev),
        ) std.Io.Cancelable!void {
            var buf: [32]u8 = undefined;
            while (true) {
                const n = rd_file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => return,
                };
                if (n == 0) return;
                const geom = term.queryGeometry(io, stdout_file);
                queue.putOne(io, .{ .resize = geom }) catch return;
            }
        }

        fn tickerTask(io: std.Io, interval_ms: u32, queue: *std.Io.Queue(Ev)) std.Io.Cancelable!void {
            var seq: u64 = 0;
            const dur: std.Io.Duration = .fromMilliseconds(@intCast(interval_ms));
            while (true) {
                try io.sleep(dur, .awake);
                seq += 1;
                // Non-blocking best-effort tick so a slow frame never stalls the ticker.
                const posted = queue.put(io, &.{.{ .tick = seq }}, 0) catch return;
                _ = posted;
            }
        }

        fn pushInputEvent(
            io: std.Io,
            queue: *std.Io.Queue(Ev),
            in_ev: input.InputEvent,
        ) (std.Io.QueueClosedError || std.Io.Cancelable)!void {
            switch (in_ev) {
                .key => |k| try queue.putOne(io, .{ .key = k }),
                .mouse => |m| try queue.putOne(io, .{ .mouse = m }),
                .paste_start => try queue.putOne(io, .paste_start),
                .paste_end => try queue.putOne(io, .paste_end),
                .focus_gained => try queue.putOne(io, .focus_gained),
                .focus_lost => try queue.putOne(io, .focus_lost),
                .paste_chunk => |bytes| {
                    var off: usize = 0;
                    while (off < bytes.len) {
                        const take = @min(bytes.len - off, 64);
                        var chunk: PasteSlice = .{ .len = @intCast(take) };
                        @memcpy(chunk.buf[0..take], bytes[off .. off + take]);
                        try queue.putOne(io, .{ .paste_chunk = chunk });
                        off += take;
                    }
                },
                .kitty_graphics_ok, .kitty_graphics_err, .da1_response, .ground_color => {},
            }
        }
    };
}

/// Deterministic headless test harness for any `App(Model)` — requires zero TTY,
/// drives synthetic key/paste/mouse/resize/custom events, runs `std.Io` tasks,
/// and lets tests inspect the rendered `Screen` cell grid directly.
pub fn TestHarness(Model: type) type {
    verifyModel(Model);
    const custom_type = Model.CustomEvent;
    const Ev = AppEvent(custom_type);

    return struct {
        gpa: Allocator,
        io: std.Io,
        model: *Model,
        screen: buffer.Screen,
        theme: style.Theme,
        ring: [128]Ev = undefined,
        queue: std.Io.Queue(Ev) = undefined,
        tasks: std.Io.Group = .init,
        should_quit: bool = false,

        const Self = @This();

        /// Initializes a headless harness at `(cols, rows)` with optional Kitty graphics.
        pub fn init(
            gpa: Allocator,
            io: std.Io,
            model: *Model,
            cols: u16,
            rows: u16,
            kitty_graphics: bool,
        ) Allocator.Error!Self {
            var screen = buffer.Screen.init(gpa);
            errdefer screen.deinit();
            screen.kitty_graphics = kitty_graphics;
            screen.cell_metrics = .{ .cell_px_w = 8, .cell_px_h = 16 };
            try screen.resize(cols, rows);
            return .{
                .gpa = gpa,
                .io = io,
                .model = model,
                .screen = screen,
                .theme = style.Theme.dark,
            };
        }

        /// Cancels any spawned background tasks and frees screen buffers.
        pub fn deinit(self: *Self) void {
            self.tasks.cancel(self.io);
            self.screen.deinit();
        }

        /// Binds internal queue storage (must be called after `init` once struct address is stable).
        pub fn start(self: *Self) void {
            self.queue = .init(&self.ring);
        }

        /// Dispatches a single event directly through `model.update` and re-renders if dirty.
        pub fn send(self: *Self, ev: Ev) Allocator.Error![]const u8 {
            var ctx = self.makeContext();
            switch (ev) {
                .resize => |g| {
                    self.screen.cell_metrics = g.cellMetrics();
                    try self.screen.resize(g.cols, g.rows);
                },
                else => {},
            }
            try self.model.update(ev, &ctx);
            try self.settle(&ctx);
            self.should_quit = ctx.should_quit;
            return self.render();
        }

        /// Runs who asked for the terminal: there is none to give here.
        fn settle(self: *Self, ctx: *Context(custom_type)) Allocator.Error!void {
            const loan = ctx.loan orelse return;
            ctx.loan = null;
            try self.model.update(.{ .custom = loan.run(loan.ctx, self.io) }, ctx);
        }

        /// Feeds raw terminal bytes (e.g. `"\x1b[A"`, `"hello\r"`) through `input.Parser`
        /// and dispatches every decoded event to `model.update`.
        pub fn feedBytes(self: *Self, raw: []const u8) Allocator.Error![]const u8 {
            var parser: input.Parser = .{};
            var it = parser.feed(raw);
            while (it.next()) |in_ev| {
                var ctx = self.makeContext();
                switch (in_ev) {
                    .key => |k| try self.model.update(.{ .key = k }, &ctx),
                    .mouse => |m| try self.model.update(.{ .mouse = m }, &ctx),
                    .paste_start => try self.model.update(.paste_start, &ctx),
                    .paste_end => try self.model.update(.paste_end, &ctx),
                    .focus_gained => try self.model.update(.focus_gained, &ctx),
                    .focus_lost => try self.model.update(.focus_lost, &ctx),
                    .paste_chunk => |bytes| {
                        var off: usize = 0;
                        while (off < bytes.len) {
                            const take = @min(bytes.len - off, 64);
                            var chunk: PasteSlice = .{ .len = @intCast(take) };
                            @memcpy(chunk.buf[0..take], bytes[off .. off + take]);
                            try self.model.update(.{ .paste_chunk = chunk }, &ctx);
                            off += take;
                        }
                    },
                    .kitty_graphics_ok, .kitty_graphics_err, .da1_response, .ground_color => {},
                }
                try self.settle(&ctx);
                if (ctx.should_quit) {
                    self.should_quit = true;
                    break;
                }
            }
            if (parser.flushPendingEscape()) |esc_ev| {
                var ctx = self.makeContext();
                try self.model.update(.{ .key = esc_ev.key }, &ctx);
                if (ctx.should_quit) self.should_quit = true;
            }
            return self.render();
        }

        /// Drains all currently queued async events (without blocking) and re-renders.
        pub fn drainQueued(self: *Self) Allocator.Error!usize {
            var buf: [32]Ev = undefined;
            const n = self.queue.get(self.io, &buf, 0) catch 0;
            for (buf[0..n]) |ev| {
                var ctx = self.makeContext();
                try self.model.update(ev, &ctx);
                if (ctx.should_quit) self.should_quit = true;
            }
            _ = try self.render();
            return n;
        }

        /// Renders one frame into `self.screen` and returns the emitted ANSI diff bytes.
        pub fn render(self: *Self) Allocator.Error![]const u8 {
            self.screen.beginFrame();
            self.model.view(self.screen.surface(), self.theme);
            return self.screen.diffToSlice();
        }

        /// Returns trimmed UTF-8 text on front-buffer row `y` (caller frees).
        pub fn rowTextAlloc(self: *const Self, y: u16) Allocator.Error![]u8 {
            return self.screen.frontRowTextAlloc(self.gpa, y);
        }

        fn makeContext(self: *Self) Context(custom_type) {
            return .{
                .io = self.io,
                .gpa = self.gpa,
                .queue = &self.queue,
                .tasks = &self.tasks,
                .screen = &self.screen,
                .caps = .{
                    .color_depth = self.screen.color_depth,
                    .kitty_graphics = self.screen.kitty_graphics,
                    .cell_metrics = self.screen.cell_metrics,
                },
                .should_quit = self.should_quit,
            };
        }
    };
}

/// Validates at `comptime` that `Model` conforms to the `App(Model)` contract.
pub fn verifyModel(Model: type) void {
    if (!@hasDecl(Model, "CustomEvent")) {
        @compileError("tui.App: Model must declare `pub const CustomEvent = ...;`");
    }
    if (!@hasDecl(Model, "update")) {
        @compileError("tui.App: Model must declare `pub fn update(self, ev, ctx) ...`");
    }
    if (!@hasDecl(Model, "view")) {
        @compileError("tui.App: Model must declare `pub fn view(self, surf, theme) void`");
    }
}

// ---- Unit tests ------------------------------------------------------------

test "TestHarness drives a std.Io async model with concurrent worker and cell assertions" {
    const CounterModel = struct {
        count: i32 = 0,
        last_async: i32 = 0,

        /// Test custom async event.
        pub const CustomEvent = union(enum) {
            add: i32,
        };

        /// Handles synthetic key and async events.
        pub fn update(self: *@This(), ev: AppEvent(CustomEvent), ctx: *Context(CustomEvent)) Allocator.Error!void {
            switch (ev) {
                .key => |k| {
                    if (k.code.eql(.{ .char = '+' })) {
                        self.count += 1;
                    } else if (k.code.eql(.{ .char = 'a' })) {
                        ctx.spawn(workerAdd, .{ ctx.io, ctx.queue, 10 }) catch |err| {
                            std.debug.assert(err == error.ConcurrencyUnavailable);
                        };
                    } else if (k.code.eql(.{ .char = 'q' })) {
                        ctx.quit();
                    }
                },
                .custom => |c| switch (c) {
                    .add => |v| {
                        self.count += v;
                        self.last_async = v;
                    },
                },
                else => {},
            }
        }

        fn workerAdd(io: std.Io, queue: *std.Io.Queue(AppEvent(CustomEvent)), delta: i32) std.Io.Cancelable!void {
            queue.putOne(io, .{ .custom = .{ .add = delta } }) catch |err| switch (err) {
                error.Closed => {},
                error.Canceled => return error.Canceled,
            };
        }

        /// Renders counter state onto row 0.
        pub fn view(self: *const @This(), surf: buffer.Surface, theme: style.Theme) void {
            var buf: [64]u8 = undefined;
            const line = std.mem.print(&buf, "count={d} async={d}", .{ self.count, self.last_async }) catch "";
            _ = surf.putText(0, 0, line, theme.accent);
        }
    };

    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var model: CounterModel = .{};
    var harness = try TestHarness(CounterModel).init(gpa, io, &model, 40, 5, false);
    defer harness.deinit();
    harness.start();

    _ = try harness.feedBytes("++a");
    // Wait for concurrent worker in `harness.tasks` to finish pushing its event.
    try harness.tasks.await(io);
    const drained = try harness.drainQueued();
    try std.testing.expectEqual(@as(usize, 1), drained);

    const row0 = try harness.rowTextAlloc(0);
    defer gpa.free(row0);
    try std.testing.expectEqualStrings("count=12 async=10", row0);

    _ = try harness.feedBytes("q");
    try std.testing.expect(harness.should_quit);
}
