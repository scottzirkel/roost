//! Entry point for "Roost": a role-aware 4-pane workspace built on top of
//! real Ghostty terminal Surfaces embedded in our own GTK window.
//!
//! This file is intentionally thin. All of roost's logic lives under
//! `src/roost/` (ADDITIVE — our code, no edits to existing Ghostty source):
//!
//!   - roost/app.zig            boot sequence + custom GLib main loop + window
//!   - roost/layout.zig         the role-typed 4-pane Workspace
//!   - roost/terminal_pane.zig  the TerminalPane abstraction + Ghostty backend
//!   - roost/scratchpad_pane.zig a plain editable GtkTextView pane
//!
//! It lives in `src/` (like `src/main_ghostty.zig`) so it can relative-`@import`
//! Ghostty internals, including the GTK apprt classes.

const std = @import("std");
const builtin = @import("builtin");

const app = @import("roost/app.zig");
const cli = @import("roost/cli.zig");
const sys = @import("roost/core/sys.zig");
const session_server = @import("roost/session_server.zig");
const session_attach = @import("roost/session_attach.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    sys.setArgs(init.args.vector);
    // An I/O instance for the commands below. The window swaps in Ghostty's
    // once Ghostty starts.
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    sys.setIo(threaded.io());

    // The session server and its relay (docs/session-server.md). Not in
    // `cli.zig`, which is tested without Ghostty, while the server's mirror
    // is Ghostty's terminal.
    if (sessionCommand()) |code| std.process.exit(code);
    // `roost status` and friends answer and exit without opening a window.
    if (cli.command()) |code| std.process.exit(code);
    try app.run(init.environ);
}

/// Run `roost server`, `roost attach` or `roost session-check`, or return
/// null for anything else.
fn sessionCommand() ?u8 {
    const argv = sys.args();
    if (argv.len < 2) return null;
    const word = std.mem.span(argv[1]);
    const main_fn: *const fn ([]const [:0]const u8) u8 = if (std.mem.eql(u8, word, "server"))
        session_server.main
    else if (std.mem.eql(u8, word, "attach"))
        session_attach.main
    else if (std.mem.eql(u8, word, "session-check"))
        session_server.checkMain
    else
        return null;
    const args = std.heap.c_allocator.alloc([:0]const u8, argv.len - 1) catch return 1;
    for (argv[1..], args) |arg, *out| out.* = std.mem.span(arg);
    return main_fn(args);
}

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .debug,
        else => .info,
    },
};
