//! Entry point for the single static `tau` binary (daemon + scriptable CLI).

const std = @import("std");
const cli = @import("cli");

/// Dispatches `tau` subcommands and returns the process exit status.
pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    const cli_args = if (args.len > 1) args[1..] else &[_][]const u8{};
    return cli.run(init.gpa, init.io, cli_args, init.environ_map);
}
