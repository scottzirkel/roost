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

pub fn main(init: std.process.Init.Minimal) !void {
    sys.setArgs(init.args.vector);
    // An I/O instance for the commands below. The window swaps in Ghostty's
    // once Ghostty starts.
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    sys.setIo(threaded.io());

    // `roost status` and friends answer and exit without opening a window.
    if (cli.command()) |code| std.process.exit(code);
    try app.run(init.environ);
}

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .debug,
        else => .info,
    },
};
