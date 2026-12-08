//! When a window asked to reload by `roost reload` may go ahead.
//!
//! A reload ends every process in the window's panes. Claude picks its
//! conversation back up, but a turn it was in the middle of stops, and so
//! does a command running in the Shell pane. So a window asked to reload
//! waits until nothing in it would be cut off, then reloads by itself. You
//! can run `roost reload --all` after a build and walk away.
//!
//! Panes in the session server keep running through a reload, so their
//! programs don't count: an agent's turn or question, a Shell pane's
//! command, the Editor's unsaved changes. What the window itself keeps for
//! an agent still does: its note that you're typing, and held text.
//!
//! The platform fills in `Busy` on a timer; this file says whether that's
//! idle and, if not, what the window is waiting for, in words.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");

/// What would be cut off by reloading now.
pub const Busy = struct {
    /// An agent is in the middle of a turn.
    agent_working: bool = false,
    /// An agent is asking you something, such as a permission prompt.
    agent_asking: bool = false,
    /// You've typed to an agent without pressing Enter.
    typing: bool = false,
    /// Output is waiting for an agent (`held_text`); sending it starts a turn.
    held: bool = false,
    /// Wired actions are running.
    actions: bool = false,
    /// A Shell pane is running a command, not sitting at its prompt.
    shell: bool = false,
    /// The Editor pane's Neovim has unsaved changes.
    editor: bool = false,

    pub fn idle(self: Busy) bool {
        inline for (@typeInfo(Busy).@"struct".field_names) |name| {
            if (@field(self, name)) return false;
        }
        return true;
    }

    /// "Reloads once …", naming everything it waits for, or "Reloading
    /// now." when idle.
    pub fn describe(self: Busy, buf: []u8) []const u8 {
        if (self.idle()) return "Reloading now.";
        const reasons = [_]struct { on: bool, text: []const u8 }{
            .{ .on = self.agent_working, .text = "the agent finishes" },
            .{ .on = self.agent_asking, .text = "you answer the agent" },
            .{ .on = self.typing, .text = "you send what you're typing to the agent" },
            .{ .on = self.held, .text = "the agent gets the output waiting for it" },
            .{ .on = self.actions, .text = "the running actions end" },
            .{ .on = self.shell, .text = "the command in the Shell pane ends" },
            .{ .on = self.editor, .text = "you save your changes in the Editor" },
        };
        var count: usize = 0;
        for (reasons) |r| count += @intFromBool(r.on);
        var w: std.Io.Writer = .fixed(buf);
        w.writeAll("Reloads once ") catch return "Reloads once it's free.";
        var i: usize = 0;
        for (reasons) |r| {
            if (!r.on) continue;
            i += 1;
            const sep: []const u8 = if (i == 1) "" else if (i == count) " and " else ", ";
            w.print("{s}{s}", .{ sep, r.text }) catch return "Reloads once it's free.";
        }
        w.writeByte('.') catch return "Reloads once it's free.";
        return w.buffered();
    }
};

/// Whether the running program is an older build than the one on disk: the
/// link `/proc/self/exe` reads " (deleted)" once a build has replaced the
/// file. `exe_link` is that link's text.
pub fn replaced(exe_link: []const u8) bool {
    return std.mem.endsWith(u8, exe_link, " (deleted)");
}

const testing = std.testing;

test "idle only when nothing is busy" {
    try testing.expect((Busy{}).idle());
    try testing.expect(!(Busy{ .shell = true }).idle());
    try testing.expect(!(Busy{ .editor = true }).idle());
}

test "the reason names everything it waits for" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("Reloading now.", (Busy{}).describe(&buf));
    try testing.expectEqualStrings("Reloads once the agent finishes.", (Busy{ .agent_working = true }).describe(&buf));
    try testing.expectEqualStrings(
        "Reloads once the agent finishes and the command in the Shell pane ends.",
        (Busy{ .agent_working = true, .shell = true }).describe(&buf),
    );
    try testing.expectEqualStrings(
        "Reloads once you answer the agent, the running actions end and you save your changes in the Editor.",
        (Busy{ .agent_asking = true, .actions = true, .editor = true }).describe(&buf),
    );
}

test "a replaced build shows in the exe link" {
    try testing.expect(replaced("/home/me/roost/zig-out/bin/roost (deleted)"));
    try testing.expect(!replaced("/home/me/roost/zig-out/bin/roost"));
}
