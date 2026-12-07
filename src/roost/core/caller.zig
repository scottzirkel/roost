//! Who's asking: whether a request on a window's socket came from a process
//! running inside that window.
//!
//! WHY: `roost shell` types a command into the window's Shell pane, and
//! `roost run` starts one of its actions. Only that window's own agent, or
//! the user, should drive them. An agent in another window could point
//! `ROOST_SOCK` at this window's socket and run commands here, in another
//! project. Messages between agents are fine (`roost send`): the receiving
//! agent decides what to do under its own permissions. So those two requests
//! are taken only from processes the window started: its panes, whatever
//! runs in them (an agent's tools), and its actions.
//!
//! HOW: the socket says which process connected (on Linux, `SO_PEERCRED`).
//! Walking up its parents, a process inside the window reaches the window's
//! own pid. One that a pane started and then left behind (detached with
//! `setsid` and its parent gone) has a new parent and reads as outside,
//! which is the safe side to err on.
//!
//! It isn't a wall against a hostile program: anything running as the user
//! can type into a terminal some other way. It keeps one window's agent out
//! of another window's shell.
//!
//! Plain std, so a Mac Roost can use it too; the platform supplies how to
//! find a process's parent.

const std = @import("std");
const sys = @import("sys.zig");

/// How far up the parents to look. A pane's processes sit a few levels
/// below the window; this only stops a loop.
pub const max_depth = 64;

/// Whether process `pid` is the window (`window`) or runs below it.
/// `parentOf` gives a process's parent pid, or null when it can't tell.
pub fn insideWindow(pid: i32, window: i32, parentOf: *const fn (i32) ?i32) bool {
    var p = pid;
    for (0..max_depth) |_| {
        if (p == window) return true;
        if (p <= 1) return false;
        p = parentOf(p) orelse return false;
    }
    return false;
}

/// The parent pid in a Linux `/proc/<pid>/stat` line:
/// `1234 (name) S 1200 ...`. The name may hold spaces and parentheses, so
/// the fields after it start at the last `)`.
pub fn parentFromStat(stat: []const u8) ?i32 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    _ = fields.next() orelse return null; // state
    const ppid = fields.next() orelse return null;
    return std.fmt.parseInt(i32, ppid, 10) catch null;
}

/// What the window says to a request it won't take from outside.
pub const refusal = "That command only runs for the panes of its own Roost window. To get something done in another window, message its agent: roost send <project> \"<message>\".";

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/core/caller.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A pretend process table: 100 is the window; 110 its agent pane's shell,
/// 120 the agent, 130 a tool it ran; 200 another window, 210 its agent.
fn fakeParent(pid: i32) ?i32 {
    return switch (pid) {
        110 => 100,
        120 => 110,
        130 => 120,
        100 => 50,
        200 => 50,
        210 => 200,
        50 => 1,
        // A detached process whose parent is gone, now under init.
        300 => 1,
        // A loop, which a real process table never has.
        400 => 401,
        401 => 400,
        else => null,
    };
}

test "insideWindow: the window's own processes, and nobody else's" {
    try testing.expect(insideWindow(130, 100, fakeParent));
    try testing.expect(insideWindow(110, 100, fakeParent));
    try testing.expect(insideWindow(100, 100, fakeParent));
    // Another window's agent, the session above both, init, a process that
    // left, one whose parent can't be read, and a loop.
    try testing.expect(!insideWindow(210, 100, fakeParent));
    try testing.expect(!insideWindow(50, 100, fakeParent));
    try testing.expect(!insideWindow(1, 100, fakeParent));
    try testing.expect(!insideWindow(300, 100, fakeParent));
    try testing.expect(!insideWindow(999, 100, fakeParent));
    try testing.expect(!insideWindow(400, 100, fakeParent));
    try testing.expect(!insideWindow(0, 100, fakeParent));
}

test "parentFromStat: past a name with spaces and parentheses" {
    try testing.expectEqual(@as(?i32, 1200), parentFromStat("1234 (bash) S 1200 1234 1234 0 -1 4194560"));
    try testing.expectEqual(@as(?i32, 77), parentFromStat("88 (my (odd) name) R 77 88 88"));
    try testing.expectEqual(@as(?i32, null), parentFromStat("88 (bash)"));
    try testing.expectEqual(@as(?i32, null), parentFromStat("garbage"));
    try testing.expectEqual(@as(?i32, null), parentFromStat("1 (x) S notanumber"));
}

test "parentFromStat: this test's own process" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var buf: [512]u8 = undefined;
    const stat = std.Io.Dir.cwd().readFile(sys.io(), "/proc/self/stat", &buf) catch return error.SkipZigTest;
    const ppid = parentFromStat(stat) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(i32, @intCast(std.os.linux.getppid())), ppid);
}
