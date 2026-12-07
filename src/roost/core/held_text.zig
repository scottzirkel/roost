//! Text Roost holds for an Agent pane until the agent can take it.
//!
//! A wired action can send its output to the agent, and another agent can
//! send it a message (`agent_msg.zig`). Pasting either while the agent works
//! leaves it unsent in the input box, and pasting it at a permission prompt
//! loses it: Claude Code drops pastes there. So the text waits in the pane's
//! queue and goes in once the agent is done or idle.
//!
//! When the agent's state comes from its hooks, Roost also presses Enter, so
//! the agent starts on the text. Hooks say for sure when a permission prompt
//! shows, and an Enter there would pick "Yes". When the state comes from
//! reading the screen, Roost only pastes, as before, and you press Enter.
//!
//! The rules follow Moe's queue for messages sent while a turn runs:
//!   - Texts go in one at a time, oldest first, one per turn.
//!   - At most `max_waiting` wait. Past that `push` refuses, and the caller
//!     says so; nothing is dropped silently.
//!   - A new text from the same source, such as another run of the same
//!     action, replaces the one waiting, in its place in line. Only the
//!     latest test result matters, and each text sent costs the agent a turn.
//!   - Nothing goes in while you're typing to the agent, since its input box
//!     may hold your draft and Enter would send both. Only keys that add
//!     text count (`noteKey`). Pressing Enter or Ctrl+C ends it, and so does
//!     Claude's input box showing empty (`claudeInputEmpty`), so deleting
//!     your draft is enough.
//!   - Texts still waiting when the pane closes or the window reloads are
//!     reported as not sent. They aren't replayed later.
//!
//! The queue also counts the messages between agents behind the agent's
//! latest turn (`hops`), so two agents can't keep each other busy forever.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const detect = @import("agent_detect.zig");

/// How many texts may wait for one agent.
pub const max_waiting = 5;

/// How long an agent must stay ready before a text goes in. It lets the
/// agent's screen settle after a turn, and lets the hook for a prompt you
/// just sent arrive before Roost decides the agent is free.
pub const settle_ms: i64 = 1500;

/// What to do with a pane's waiting texts now.
pub const Step = enum {
    /// Keep waiting.
    wait,
    /// Paste the oldest text and press Enter.
    submit,
    /// Paste every waiting text, without Enter.
    paste,
};

/// One waiting text and where it came from.
pub const Entry = struct {
    /// The source's key, then the text, in one allocation.
    bytes: []u8,
    key_len: usize,
    /// For a message from another agent, the messages between agents behind
    /// it, its own included; null for anything else.
    hops: ?u8 = null,

    pub fn key(self: Entry) []const u8 {
        return self.bytes[0..self.key_len];
    }

    pub fn text(self: Entry) []const u8 {
        return self.bytes[self.key_len..];
    }

    pub fn deinit(self: Entry, alloc: Allocator) void {
        alloc.free(self.bytes);
    }
};

/// What `push` did.
pub const Pushed = enum { added, replaced };

pub const Queue = struct {
    entries: [max_waiting]Entry = undefined,
    len: usize = 0,
    /// When the agent last became ready (done or idle, and you not typing),
    /// in milliseconds; null while it isn't.
    ready_since: ?i64 = null,
    /// You typed into the pane since you last pressed Enter there, so the
    /// agent's input box may hold your draft.
    drafting: bool = false,
    /// Messages between agents behind the agent's latest turn: the count the
    /// message that started it carried, or 0 once you pressed Enter here. A
    /// message the agent sends carries one more (`agent_msg.hopsAfter`).
    hops: u8 = 0,

    /// Hold a copy of `text` from source `key`, owned by `alloc`. A text
    /// already waiting from the same non-empty `key` is replaced, even when
    /// the queue is full. `hops` is set for a message from another agent.
    pub fn push(self: *Queue, alloc: Allocator, key: []const u8, text: []const u8, hops: ?u8) error{ Full, OutOfMemory }!Pushed {
        const same: ?*Entry = if (key.len == 0) null else for (self.entries[0..self.len]) |*e| {
            if (std.mem.eql(u8, e.key(), key)) break e;
        } else null;
        if (same == null and self.len == max_waiting) return error.Full;
        const bytes = try std.mem.concat(alloc, u8, &.{ key, text });
        const entry: Entry = .{ .bytes = bytes, .key_len = key.len, .hops = hops };
        if (same) |e| {
            e.deinit(alloc);
            e.* = entry;
            return .replaced;
        }
        self.entries[self.len] = entry;
        self.len += 1;
        return .added;
    }

    /// Take the oldest text; the caller frees it with `Entry.deinit` and
    /// the allocator it was pushed with.
    pub fn pop(self: *Queue) ?Entry {
        if (self.len == 0) return null;
        const first = self.entries[0];
        std.mem.copyForwards(Entry, self.entries[0 .. self.len - 1], self.entries[1..self.len]);
        self.len -= 1;
        return first;
    }

    /// Drop every waiting text and say how many there were.
    pub fn clear(self: *Queue, alloc: Allocator) usize {
        const n = self.len;
        for (self.entries[0..n]) |e| e.deinit(alloc);
        self.len = 0;
        self.ready_since = null;
        return n;
    }

    /// Something put text in the agent's input box.
    pub fn noteTyping(self: *Queue) void {
        self.drafting = true;
    }

    /// The input box is empty again: you sent or cleared what you typed.
    pub fn noteSent(self: *Queue) void {
        self.drafting = false;
    }

    /// Roost typed `e` into the agent's input box. A message from another
    /// agent starts a turn that carries its hop count.
    pub fn noteDelivered(self: *Queue, e: Entry) void {
        if (e.hops) |h| self.hops = h;
    }

    /// A key you pressed in the agent's pane. Only keys that can put text in
    /// the input box mark a draft; keys that move, delete or switch modes
    /// don't, since a box they leave with text already had some.
    pub fn noteKey(self: *Queue, k: Key) void {
        if (k.super or k.alt) return;
        if (k.ctrl) {
            if (k.kind != .char) return;
            switch (k.char) {
                // Claude clears its input box; a shell clears its line.
                'c' => if (!k.shift) self.noteSent(),
                // Paste (Ghostty's Ctrl+Shift+V, or the agent's Ctrl+V), and
                // Ctrl+Y, which puts back what Ctrl+U or Ctrl+K took.
                'v' => self.noteTyping(),
                'y' => if (!k.shift) self.noteTyping(),
                else => {},
            }
            return;
        }
        switch (k.kind) {
            .char => self.noteTyping(),
            // Shift+Enter adds a line to a draft; it doesn't send. Enter is
            // you writing to the agent, or answering it, so messages between
            // agents start counting again.
            .enter => if (!k.shift) {
                self.noteSent();
                self.hops = 0;
            },
            // Tab completes a path or takes a suggestion; Shift+Tab switches
            // Claude's mode.
            .tab => if (!k.shift) self.noteTyping(),
            // Up and Down bring back earlier messages.
            .history => self.noteTyping(),
            .other => {},
        }
    }

    /// Decide what to do now, given the agent's state, whether that state
    /// comes from its hooks, and the time in milliseconds. Call it
    /// regularly, with or without texts waiting, so it knows how long the
    /// agent has been ready.
    pub fn next(self: *Queue, state: detect.State, hooked: bool, now_ms: i64) Step {
        const ready = !self.drafting and (state == .done or state == .idle);
        if (!ready) {
            self.ready_since = null;
            return .wait;
        }
        const since = self.ready_since orelse {
            self.ready_since = now_ms;
            return .wait;
        };
        if (self.len == 0 or now_ms - since < settle_ms) return .wait;
        // Sending starts a turn; the agent isn't ready again until it ends.
        self.ready_since = null;
        return if (hooked) .submit else .paste;
    }
};

/// A key press, as `Queue.noteKey` needs it. The platform maps its own key
/// codes to this.
pub const Key = struct {
    kind: Kind,
    /// For `char`: the character, lowercase for letters.
    char: u21 = 0,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,

    pub const Kind = enum {
        /// A key that types a character.
        char,
        enter,
        tab,
        /// Up or Down.
        history,
        /// Anything else: arrows, Home, End, Backspace, Delete, Escape,
        /// function keys and modifiers alone.
        other,
    };
};

/// Whether Claude Code's input box is empty on `screen`, the visible screen
/// as text. The box is the last line starting with `❯`; earlier ones are
/// your past messages. False when there's text after `❯`, including a
/// placeholder or a suggestion, and when no box shows, so an unclear
/// screen keeps text waiting.
pub fn claudeInputEmpty(screen: []const u8) bool {
    const mark = "❯";
    var last: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, screen, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, t, mark)) last = t[mark.len..];
    }
    const rest = last orelse return false;
    // Spaces only, counting the bytes of a no-break space, which Claude may
    // draw.
    return std.mem.indexOfNone(u8, rest, " \t\r\xc2\xa0") == null;
}

/// The pane header for an Agent pane: its status `badge`, plus how many
/// texts wait.
pub fn label(buf: []u8, badge: []const u8, waiting: usize) [:0]const u8 {
    if (waiting == 0) return std.fmt.bufPrintSentinel(buf, "{s}", .{badge}, 0) catch "Agent";
    return std.fmt.bufPrintSentinel(buf, "{s} · {d} waiting", .{ badge, waiting }, 0) catch "Agent";
}

const testing = std.testing;

test "texts go oldest first, and past the limit are refused" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    for (0..max_waiting) |i| {
        var b: [8]u8 = undefined;
        const t = try std.fmt.bufPrint(&b, "t{d}", .{i});
        _ = try q.push(testing.allocator, t, t, null);
    }
    try testing.expectError(error.Full, q.push(testing.allocator, "late", "late", null));
    const first = q.pop().?;
    defer first.deinit(testing.allocator);
    try testing.expectEqualStrings("t0", first.text());
    try testing.expectEqual(@as(usize, max_waiting - 1), q.len);
    // Room again for one.
    _ = try q.push(testing.allocator, "late", "late", null);
    try testing.expectEqualStrings("late", q.entries[q.len - 1].text());
}

test "a new text from the same source replaces the waiting one in place" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    try testing.expectEqual(Pushed.added, try q.push(testing.allocator, "test", "run 1", null));
    try testing.expectEqual(Pushed.added, try q.push(testing.allocator, "lint", "lint 1", null));
    try testing.expectEqual(Pushed.replaced, try q.push(testing.allocator, "test", "run 2", null));
    try testing.expectEqual(@as(usize, 2), q.len);
    try testing.expectEqualStrings("run 2", q.entries[0].text());
    // No key, no replacing.
    _ = try q.push(testing.allocator, "", "a", null);
    try testing.expectEqual(Pushed.added, try q.push(testing.allocator, "", "b", null));
    try testing.expectEqual(@as(usize, 4), q.len);
}

test "a full queue still takes a newer run of a waiting source" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    for (0..max_waiting) |i| {
        var b: [8]u8 = undefined;
        const t = try std.fmt.bufPrint(&b, "a{d}", .{i});
        _ = try q.push(testing.allocator, t, t, null);
    }
    try testing.expectEqual(Pushed.replaced, try q.push(testing.allocator, "a2", "newer", null));
    try testing.expectEqualStrings("newer", q.entries[2].text());
}

test "clear frees everything and counts it" {
    var q: Queue = .{};
    _ = try q.push(testing.allocator, "", "a", null);
    _ = try q.push(testing.allocator, "", "b", null);
    try testing.expectEqual(@as(usize, 2), q.clear(testing.allocator));
    try testing.expectEqual(@as(?Entry, null), q.pop());
}

test "a hooked agent gets the text once it has been done for a while" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    _ = try q.push(testing.allocator, "", "out", null);
    try testing.expectEqual(Step.wait, q.next(.working, true, 0));
    try testing.expectEqual(Step.wait, q.next(.done, true, 100));
    try testing.expectEqual(Step.wait, q.next(.done, true, 100 + settle_ms - 1));
    try testing.expectEqual(Step.submit, q.next(.done, true, 100 + settle_ms));
    // One per turn: the next waits for the agent to be ready again.
    _ = try q.push(testing.allocator, "", "more", null);
    try testing.expectEqual(Step.wait, q.next(.done, true, 200 + settle_ms));
}

test "an agent idle for a while takes a new text at once" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    try testing.expectEqual(Step.wait, q.next(.idle, true, 0));
    try testing.expectEqual(Step.wait, q.next(.idle, true, 60_000));
    _ = try q.push(testing.allocator, "", "out", null);
    try testing.expectEqual(Step.submit, q.next(.idle, true, 60_600));
}

test "nothing goes in while the agent works or asks" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    _ = try q.push(testing.allocator, "", "out", null);
    _ = q.next(.done, true, 0);
    // A permission prompt resets the wait.
    try testing.expectEqual(Step.wait, q.next(.blocked, true, settle_ms));
    try testing.expectEqual(Step.wait, q.next(.done, true, settle_ms + 1));
    try testing.expectEqual(Step.wait, q.next(.unknown, false, 2 * settle_ms + 1));
}

test "your typing holds the text until you press Enter" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    _ = try q.push(testing.allocator, "", "out", null);
    q.noteTyping();
    try testing.expectEqual(Step.wait, q.next(.done, true, 0));
    try testing.expectEqual(Step.wait, q.next(.done, true, 10 * settle_ms));
    q.noteSent();
    try testing.expectEqual(Step.wait, q.next(.done, true, 10 * settle_ms + 1));
    try testing.expectEqual(Step.submit, q.next(.done, true, 11 * settle_ms + 1));
}

test "an agent read from the screen gets a paste without Enter" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    _ = try q.push(testing.allocator, "", "out", null);
    _ = q.next(.idle, false, 0);
    try testing.expectEqual(Step.paste, q.next(.idle, false, settle_ms));
}

test "the header shows how many wait" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Agent — ✓ done", label(&buf, "Agent — ✓ done", 0));
    try testing.expectEqualStrings("Agent — ● working · 2 waiting", label(&buf, "Agent — ● working", 2));
}

test "only keys that add text mark a draft" {
    var q: Queue = .{};
    // Moving, deleting, switching modes and shortcuts don't.
    const quiet = [_]Key{
        .{ .kind = .other },
        .{ .kind = .tab, .shift = true },
        .{ .kind = .char, .char = 'o', .ctrl = true },
        .{ .kind = .char, .char = 'p', .alt = true },
        .{ .kind = .char, .char = 'h', .super = true },
        .{ .kind = .char, .char = 'c', .ctrl = true, .shift = true },
        .{ .kind = .enter, .shift = true },
    };
    for (quiet) |k| {
        q.noteKey(k);
        try testing.expect(!q.drafting);
    }
    const typing = [_]Key{
        .{ .kind = .char, .char = 'a' },
        .{ .kind = .char, .char = 'A', .shift = true },
        .{ .kind = .tab },
        .{ .kind = .history },
        .{ .kind = .char, .char = 'v', .ctrl = true, .shift = true },
        .{ .kind = .char, .char = 'y', .ctrl = true },
    };
    for (typing) |k| {
        q.drafting = false;
        q.noteKey(k);
        try testing.expect(q.drafting);
    }
}

test "a message sets the turn's hop count, and your Enter clears it" {
    var q: Queue = .{};
    defer _ = q.clear(testing.allocator);
    _ = try q.push(testing.allocator, "", "message", 3);
    _ = try q.push(testing.allocator, "test", "action output", null);
    const msg = q.pop().?;
    defer msg.deinit(testing.allocator);
    q.noteDelivered(msg);
    try testing.expectEqual(@as(u8, 3), q.hops);
    // Action output is no one writing: the count stays.
    const out = q.pop().?;
    defer out.deinit(testing.allocator);
    q.noteDelivered(out);
    try testing.expectEqual(@as(u8, 3), q.hops);
    // Shift+Enter and Ctrl+C aren't you sending anything.
    q.noteKey(.{ .kind = .enter, .shift = true });
    q.noteKey(.{ .kind = .char, .char = 'c', .ctrl = true });
    try testing.expectEqual(@as(u8, 3), q.hops);
    q.noteKey(.{ .kind = .enter });
    try testing.expectEqual(@as(u8, 0), q.hops);
}

test "Enter and Ctrl+C end a draft" {
    var q: Queue = .{ .drafting = true };
    q.noteKey(.{ .kind = .enter });
    try testing.expect(!q.drafting);
    q.drafting = true;
    q.noteKey(.{ .kind = .char, .char = 'c', .ctrl = true });
    try testing.expect(!q.drafting);
}

test "Claude's input box reads empty only when it is" {
    // Captured from Claude Code 2.1.336 after a turn.
    const empty =
        \\❯ Reply with only the word PONG.
        \\  This is line two of a pasted block.
        \\● PONG
        \\✻ Worked for 1s · done 10:34 AM
        \\────────────────────────────────
        \\❯ 
        \\────────────────────────────────
        \\  …/projects/roost 3f88565  Haiku 5.5 ctx:89%
        \\  ⏵⏵ auto mode on (shift+tab to cycle)
    ;
    try testing.expect(claudeInputEmpty(empty));
    try testing.expect(claudeInputEmpty("──\n❯\u{a0}\n──"));
    // A draft, a placeholder, and no box at all keep the text waiting.
    try testing.expect(!claudeInputEmpty("❯ hi\n──\n❯ fix the login\n──"));
    try testing.expect(!claudeInputEmpty("──\n❯ Try \"how do I log an error?\"\n──"));
    try testing.expect(!claudeInputEmpty("Do you want to proceed?\n  1. Yes"));
}
