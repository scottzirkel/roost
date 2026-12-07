//! Your login shell's environment, for the commands Roost runs for you.
//!
//! A window started from the desktop gets the desktop session's environment,
//! not your shell's. Folders your shell's startup files add to PATH, such as
//! `~/bin` or mise's tools, are missing, so a service or an action that runs
//! a command from one fails with "not found" while the same command works in
//! the Shell pane. So each window runs your login shell once, asks it for its
//! environment, and starts services and actions with that.
//!
//! The shell runs `script`, which prints `marker` and then the environment
//! with `env -0`. Startup files may print their own text first (a greeting,
//! a system summary); everything before the marker is ignored. Values may
//! hold newlines, hence NUL separators.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const marker = "__roost_login_env__";

/// What the shell runs, with `-l -i -c`: interactive and login, so it reads
/// the same startup files a terminal does.
pub const script = "printf '%s' " ++ marker ++ "; exec env -0";

/// How long the shell may take. Past that, Roost uses the window's own
/// environment.
pub const timeout_ms = 5000;

/// The most output read, so a runaway startup file can't fill memory.
pub const max_output = 1024 * 1024;

/// Variables that describe the shell that printed them, not your setup.
const skipped = [_][]const u8{ "PWD", "OLDPWD", "SHLVL", "_" };

/// The `NAME=value` entries in `output`, as an environment for `execve`,
/// or null when the marker is missing (the shell failed, or a startup file
/// replaced it with another program). Lives in `arena`.
pub fn parse(arena: Allocator, output: []const u8) !?[:null]?[*:0]const u8 {
    const at = std.mem.indexOf(u8, output, marker) orelse return null;
    var list: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    var it = std.mem.splitScalar(u8, output[at + marker.len ..], 0);
    entries: while (it.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        const name = entry[0..eq];
        for (skipped) |s| if (std.mem.eql(u8, name, s)) continue :entries;
        try list.append(arena, (try arena.dupeSentinel(u8, entry, 0)).ptr);
    }
    // An empty environment means `env -0` never ran.
    if (list.items.len == 0) return null;
    return try list.toOwnedSliceSentinel(arena, null);
}

/// The value of `name` in `env`, or null.
pub fn get(env: [:null]const ?[*:0]const u8, name: []const u8) ?[]const u8 {
    for (env) |e| {
        const entry = std.mem.span(e.?);
        if (entry.len > name.len and entry[name.len] == '=' and std.mem.startsWith(u8, entry, name))
            return entry[name.len + 1 ..];
    }
    return null;
}

const testing = std.testing;

test "the environment after the marker, minus the shell's own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = "Welcome back!\n" ++ marker ++ "PATH=/home/me/bin:/usr/bin\x00PWD=/home/me\x00SHLVL=2\x00NOTE=two\nlines\x00EMPTY=\x00_=/usr/bin/env\x00";
    const env = (try parse(arena.allocator(), out)).?;
    try testing.expectEqual(@as(usize, 3), env.len);
    try testing.expectEqualStrings("/home/me/bin:/usr/bin", get(env, "PATH").?);
    try testing.expectEqualStrings("two\nlines", get(env, "NOTE").?);
    try testing.expectEqualStrings("", get(env, "EMPTY").?);
    try testing.expectEqual(@as(?[]const u8, null), get(env, "PWD"));
    try testing.expectEqual(@as(?[]const u8, null), get(env, "PAT"));
}

test "no marker or no variables means no environment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(?[:null]?[*:0]const u8, null), try parse(arena.allocator(), "PATH=/usr/bin\x00"));
    try testing.expectEqual(@as(?[:null]?[*:0]const u8, null), try parse(arena.allocator(), "junk" ++ marker));
}
