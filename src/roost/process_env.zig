//! Roost's own environment variables, set so the panes and programs it starts
//! inherit them.
//!
//! WHY: Ghostty 1.4 builds each new terminal's environment from its own view
//! of the process's, fixed at startup. A plain `setenv` would reach programs
//! Roost starts itself but not new panes, and can leave that view pointing at
//! freed memory, so every change here also renews Ghostty's view.

const std = @import("std");
const global = @import("../global.zig");
const internal_os = @import("../os/main.zig");
const sys = @import("core/sys.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub fn set(name: [:0]const u8, value: [:0]const u8) void {
    _ = setenv(name.ptr, value.ptr, 1);
    global.syncEnviron();
}

pub fn unset(name: [:0]const u8) void {
    _ = unsetenv(name.ptr);
    global.syncEnviron();
}

/// Roost's config folder: `$XDG_CONFIG_HOME/roost`, else `~/.config/roost`.
/// Owned by `alloc`.
pub fn configDir(alloc: std.mem.Allocator) ![]u8 {
    var env = try global.environMap();
    defer env.deinit();
    return internal_os.xdg.config(sys.io(), alloc, &env, .{ .subdir = "roost" });
}

/// Where `cmd` is on PATH, or null; a command with a `/` comes back as is.
/// Owned by `alloc`.
pub fn findOnPath(alloc: std.mem.Allocator, cmd: []const u8) !?[]u8 {
    var env = try global.environMap();
    defer env.deinit();
    return internal_os.path.expand(sys.io(), alloc, &env, cmd);
}
