//! Entry point for the single static `tau` binary (daemon + scriptable CLI).

const std = @import("std");
const protocol = @import("protocol");
const cli = @import("cli");
const tui = @import("tui");

/// Compile-time logging hook: emit all levels up to `.debug` into our zero-alloc
/// runtime filter (`TAU_LOG` / `--log-level`) and TUI-safe sink router.
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = protocol.logging.logFn,
};

/// A panic while the TUI is up first gives the terminal back, then prints its message.
pub const panic = std.debug.FullPanic(tui.guard.panic);

/// Dispatches `tau` subcommands and returns the process exit status.
pub fn main(init: std.process.Init) u8 {
    if (init.environ_map.get("TAU_LOG")) |spec| {
        protocol.logging.configure(spec);
    }
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    const cli_args = if (args.len > 1) args[1..] else &[_][]const u8{};
    return cli.run(init.gpa, init.io, cli_args, init.environ_map);
}
