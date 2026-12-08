//! Program status (OSC 7501): what a program in a pane says it's doing.
//!
//! WHY: a program can report idle, working, done, blocked (waiting on the
//! user) or error with an escape code, so nothing has to read its screen.
//! Ghostty's app drops the code, but the session server's copy of each screen
//! (libghostty-vt) hands it each report. This keeps the records the
//! specification asks a terminal to keep, and rolls them into the one state a
//! pane's badge shows. Specification:
//! https://www.superlogical.com/rex/docs/build/program-status (revision 0.4).
//!
//! RECORDS: one per id. No id is the program itself (the root record); an
//! id like `deploy/us-east` is a child of `deploy`. Each report replaces its
//! record whole, and `clear` removes a record and every record beneath it
//! (without an id, all of them). A new shell prompt ends whatever ran, so it
//! drops the working and blocked records. Roost keeps only what it shows:
//! the state, what a blocked program waits for (`kind`) and the message.
//!
//! ROLLUP: one state for the pane. Anything blocked wins, since the user has
//! to act. Then anything working, since the program isn't free yet: a pane
//! reads done only once nothing in it still runs, so held text never goes in
//! while it works. Then error, done and idle. Among records in the same
//! state, the newest report decides the message.
//!
//! Plain std, so it's tested standalone and a Mac Roost can use it too.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What a record says. The specification's `clear` isn't a state: a
/// `Report` without one is a clear.
pub const State = enum {
    /// At rest, waiting for the user's next instruction.
    idle,
    /// Running.
    working,
    /// Finished something the user hasn't looked at yet.
    done,
    /// Can't go on until the user does something; `Kind` says what.
    blocked,
    /// Failed and stopped.
    @"error",

    /// The rollup's order: the state that decides the pane sorts highest.
    fn rank(self: State) u8 {
        return switch (self) {
            .blocked => 5,
            .working => 4,
            .@"error" => 3,
            .done => 2,
            .idle => 1,
        };
    }
};

/// What a blocked program needs from the user.
pub const Kind = enum { permission, question, auth };

/// One report, as the session server read it.
pub const Report = struct {
    /// The record it's about; "" for the program itself.
    id: []const u8 = "",
    /// Null for `clear`.
    state: ?State,
    kind: ?Kind = null,
    /// The decoded message: one line, valid UTF-8, no control characters.
    msg: []const u8 = "",
};

/// A record as Roost keeps it. Its strings are owned by `Records`.
pub const Record = struct {
    id: []const u8 = "",
    state: State,
    kind: ?Kind = null,
    msg: []const u8 = "",
    /// When it was last reported, counted in reports: the newest decides a
    /// tie, and the oldest goes first when there are too many.
    seq: u64 = 0,
};

/// Every record of one pane.
pub const Records = struct {
    items: std.ArrayListUnmanaged(Record) = .empty,
    /// The last report's `seq`.
    seq: u64 = 0,

    /// The most records a pane keeps; past it the least recently reported
    /// one goes. The specification asks terminals to keep at least 64.
    pub const max = 64;

    pub fn deinit(self: *Records, alloc: Allocator) void {
        for (self.items.items) |r| free(alloc, r);
        self.items.deinit(alloc);
        self.* = .{};
    }

    /// Apply one report. Returns whether any record changed, so a `clear`
    /// with nothing to clear, as on every full reset, changes nothing.
    pub fn apply(self: *Records, alloc: Allocator, report: Report) Allocator.Error!bool {
        const state = report.state orelse return self.clear(alloc, report.id);
        const id = try alloc.dupe(u8, report.id);
        errdefer alloc.free(id);
        const msg = try alloc.dupe(u8, report.msg);
        errdefer alloc.free(msg);
        self.seq += 1;
        const rec: Record = .{
            .id = id,
            .state = state,
            .kind = if (state == .blocked) report.kind else null,
            .msg = msg,
            .seq = self.seq,
        };
        if (self.find(report.id)) |i| {
            free(alloc, self.items.items[i]);
            self.items.items[i] = rec;
            return true;
        }
        if (self.items.items.len >= max) {
            var oldest: usize = 0;
            for (self.items.items, 0..) |r, i| {
                if (r.seq < self.items.items[oldest].seq) oldest = i;
            }
            free(alloc, self.items.swapRemove(oldest));
        }
        try self.items.append(alloc, rec);
        return true;
    }

    /// A shell drew a new prompt, so whatever ran has ended: drop the
    /// working and blocked records. Returns whether any went.
    pub fn promptStarted(self: *Records, alloc: Allocator) bool {
        var changed = false;
        var i: usize = 0;
        while (i < self.items.items.len) {
            const r = self.items.items[i];
            if (r.state == .working or r.state == .blocked) {
                free(alloc, self.items.swapRemove(i));
                changed = true;
            } else i += 1;
        }
        return changed;
    }

    /// Records carried over from an older build of the server
    /// (`core/session_state.zig`), as many as fit.
    pub fn restore(self: *Records, alloc: Allocator, records: []const Record) Allocator.Error!void {
        for (records) |r| {
            if (self.items.items.len >= max) break;
            const id = try alloc.dupe(u8, r.id);
            errdefer alloc.free(id);
            const msg = try alloc.dupe(u8, r.msg);
            errdefer alloc.free(msg);
            try self.items.append(alloc, .{ .id = id, .state = r.state, .kind = r.kind, .msg = msg, .seq = r.seq });
            self.seq = @max(self.seq, r.seq);
        }
    }

    /// The pane's state, rolled up from every record (see the file's doc).
    /// Borrows from the records.
    pub fn summary(self: *const Records) Summary {
        var best: ?Record = null;
        for (self.items.items) |r| {
            const b = best orelse {
                best = r;
                continue;
            };
            if (r.state.rank() > b.state.rank() or (r.state == b.state and r.seq > b.seq)) best = r;
        }
        const r = best orelse return .{};
        return switch (r.state) {
            // A message while working or idle shows nowhere, and changes
            // with every step, so it isn't part of the summary.
            .idle, .working => .{ .state = r.state },
            .blocked => .{ .state = .blocked, .kind = r.kind, .msg = r.msg },
            .done, .@"error" => .{ .state = r.state, .msg = r.msg },
        };
    }

    fn find(self: *const Records, id: []const u8) ?usize {
        for (self.items.items, 0..) |r, i| {
            if (std.mem.eql(u8, r.id, id)) return i;
        }
        return null;
    }

    /// Remove record `id` and every record beneath it; "" removes all.
    fn clear(self: *Records, alloc: Allocator, id: []const u8) bool {
        var changed = false;
        var i: usize = 0;
        while (i < self.items.items.len) {
            const r = self.items.items[i];
            if (id.len == 0 or within(r.id, id)) {
                free(alloc, self.items.swapRemove(i));
                changed = true;
            } else i += 1;
        }
        return changed;
    }

    fn free(alloc: Allocator, r: Record) void {
        alloc.free(r.id);
        alloc.free(r.msg);
    }
};

/// Whether record `id` is `parent` or beneath it.
fn within(id: []const u8, parent: []const u8) bool {
    if (!std.mem.startsWith(u8, id, parent)) return false;
    return id.len == parent.len or id[parent.len] == '/';
}

/// What the window shows for a pane's program: its records rolled into one.
pub const Summary = struct {
    /// Null when the program reports nothing: it never did, or it took it
    /// all back.
    state: ?State = null,
    /// Only when blocked.
    kind: ?Kind = null,
    /// Only when blocked, done or failed.
    msg: []const u8 = "",

    /// A number that changes when the summary does, so the server tells the
    /// window only about changes. 0 for the empty summary, which a pane
    /// starts with.
    pub fn key(self: Summary) u64 {
        const state = self.state orelse return 0;
        var h: std.hash.Wyhash = .init(0);
        h.update(&.{ @intFromEnum(state), if (self.kind) |k| @as(u8, @intFromEnum(k)) + 1 else 0 });
        h.update(self.msg);
        return h.final() | 1;
    }
};

/// A desktop notification for a summary.
pub const Popup = struct {
    title: [:0]const u8,
    /// The program's message, or a stock line when it sent none. Untrusted
    /// text: show it through `displayText`.
    body: []const u8,
    /// A freedesktop sound name.
    sound: [:0]const u8,
};

/// The notification a pane's program earns by reaching `s`, or null when
/// it's no news (idle, working, or nothing).
pub fn popup(s: Summary) ?Popup {
    const state = s.state orelse return null;
    const msg = s.msg;
    return switch (state) {
        .idle, .working => null,
        .blocked => .{ .title = "Agent needs you", .body = if (msg.len > 0) msg else waitsFor(s.kind), .sound = "message" },
        .done => .{ .title = "Agent finished", .body = if (msg.len > 0) msg else "Your agent finished its task.", .sound = "complete" },
        .@"error" => .{ .title = "Agent failed", .body = if (msg.len > 0) msg else "Your agent stopped with an error.", .sound = "dialog-error" },
    };
}

/// What a blocked program waits for, when it didn't say.
fn waitsFor(kind: ?Kind) []const u8 {
    const k = kind orelse return "Your agent is waiting for you.";
    return switch (k) {
        .permission => "Your agent is asking for permission.",
        .question => "Your agent has a question.",
        .auth => "Your agent needs you to sign in.",
    };
}

/// `text` made safe to show outside the terminal, as the specification
/// asks: control characters, bidi overrides and invisible formatting
/// characters are dropped, so a message can't reorder or hide what a
/// notification says. Cut at a character boundary to fit `buf`. Bytes that
/// aren't UTF-8 are dropped too.
pub fn displayText(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const seq = text[i..][0..len];
        i += len;
        const cp = std.unicode.utf8Decode(seq) catch continue;
        if (hidden(cp)) continue;
        if (n + len > buf.len) break;
        @memcpy(buf[n..][0..len], seq);
        n += len;
    }
    return buf[0..n];
}

/// Characters a notification mustn't show: controls (C0, DEL, C1), bidi
/// controls, and characters that format text invisibly.
fn hidden(cp: u21) bool {
    return switch (cp) {
        0x00...0x1f, 0x7f...0x9f => true,
        0xad, 0x61c, 0x180e => true,
        0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f => true,
        0xfeff, 0xfff9...0xfffb => true,
        else => false,
    };
}

// --- Tests --------------------------------------------------------------------

const testing = std.testing;

fn set(records: *Records, id: []const u8, state: State, msg: []const u8) !void {
    _ = try records.apply(testing.allocator, .{ .id = id, .state = state, .msg = msg });
}

test "a report replaces its record, and the root decides alone" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    try testing.expect(r.summary().state == null);
    try set(&r, "", .working, "Compiling");
    try testing.expectEqual(State.working, r.summary().state.?);
    // A message while working isn't part of the summary.
    try testing.expectEqualStrings("", r.summary().msg);
    try set(&r, "", .done, "Built 3 crates");
    try testing.expectEqual(@as(usize, 1), r.items.items.len);
    try testing.expectEqual(State.done, r.summary().state.?);
    try testing.expectEqualStrings("Built 3 crates", r.summary().msg);
}

test "blocked anywhere wins, then working, then error, done and idle" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    try set(&r, "", .idle, "");
    try set(&r, "deploy/eu", .done, "eu is up");
    try testing.expectEqual(State.done, r.summary().state.?);
    try set(&r, "deploy/us", .working, "");
    // Something still runs, so the pane isn't done yet.
    try testing.expectEqual(State.working, r.summary().state.?);
    _ = try r.apply(testing.allocator, .{ .id = "deploy/ap", .state = .blocked, .kind = .auth, .msg = "Log in to ap" });
    const s = r.summary();
    try testing.expectEqual(State.blocked, s.state.?);
    try testing.expectEqual(Kind.auth, s.kind.?);
    try testing.expectEqualStrings("Log in to ap", s.msg);
    try set(&r, "deploy/ap", .@"error", "ap failed");
    try set(&r, "deploy/us", .done, "us is up");
    try testing.expectEqual(State.@"error", r.summary().state.?);
}

test "the newest record decides between equals" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    try set(&r, "a", .done, "first");
    try set(&r, "b", .done, "second");
    try testing.expectEqualStrings("second", r.summary().msg);
    try set(&r, "a", .done, "again");
    try testing.expectEqualStrings("again", r.summary().msg);
}

test "kind only counts when blocked" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    _ = try r.apply(testing.allocator, .{ .state = .working, .kind = .question });
    try testing.expect(r.items.items[0].kind == null);
}

test "clear removes a record and the ones beneath it" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    try set(&r, "deploy", .working, "");
    try set(&r, "deploy/us", .working, "");
    try set(&r, "deployment", .done, "");
    try set(&r, "", .idle, "");
    try testing.expect(try r.apply(testing.allocator, .{ .id = "deploy", .state = null }));
    try testing.expectEqual(@as(usize, 2), r.items.items.len);
    // `deployment` isn't beneath `deploy`.
    try testing.expectEqual(State.done, r.summary().state.?);
    try testing.expect(try r.apply(testing.allocator, .{ .state = null }));
    try testing.expect(r.summary().state == null);
    // Nothing left to clear: a full reset changes nothing.
    try testing.expect(!try r.apply(testing.allocator, .{ .state = null }));
}

test "a new prompt drops working and blocked records" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    try set(&r, "", .working, "");
    try set(&r, "a", .blocked, "");
    try set(&r, "b", .done, "b done");
    try set(&r, "c", .idle, "");
    try testing.expect(r.promptStarted(testing.allocator));
    try testing.expectEqual(@as(usize, 2), r.items.items.len);
    try testing.expectEqual(State.done, r.summary().state.?);
    try testing.expect(!r.promptStarted(testing.allocator));
}

test "past the limit, the least recently reported record goes" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    var buf: [8]u8 = undefined;
    for (0..Records.max) |i| try set(&r, try std.fmt.bufPrint(&buf, "r{d}", .{i}), .idle, "");
    // r0 is reported again, so r1 is now the oldest.
    try set(&r, "r0", .idle, "");
    try set(&r, "new", .idle, "");
    try testing.expectEqual(@as(usize, Records.max), r.items.items.len);
    try testing.expect(r.find("r1") == null);
    try testing.expect(r.find("r0") != null);
    try testing.expect(r.find("new") != null);
}

test "records survive a restore, newest still newest" {
    var r: Records = .{};
    defer r.deinit(testing.allocator);
    try r.restore(testing.allocator, &.{
        .{ .id = "a", .state = .done, .msg = "old", .seq = 4 },
        .{ .id = "b", .state = .done, .msg = "new", .seq = 9 },
    });
    try testing.expectEqualStrings("new", r.summary().msg);
    try set(&r, "a", .done, "newer");
    try testing.expectEqual(@as(u64, 10), r.seq);
    try testing.expectEqualStrings("newer", r.summary().msg);
}

test "the key changes with the summary, and is 0 for none" {
    try testing.expectEqual(@as(u64, 0), (Summary{}).key());
    const a: Summary = .{ .state = .blocked, .kind = .permission, .msg = "Run rm?" };
    try testing.expect(a.key() != 0);
    try testing.expectEqual(a.key(), (Summary{ .state = .blocked, .kind = .permission, .msg = "Run rm?" }).key());
    try testing.expect(a.key() != (Summary{ .state = .blocked, .kind = .question, .msg = "Run rm?" }).key());
    try testing.expect(a.key() != (Summary{ .state = .blocked, .msg = "Run rm?" }).key());
    try testing.expect(a.key() != (Summary{ .state = .blocked, .kind = .permission, .msg = "Run ls?" }).key());
    try testing.expect((Summary{ .state = .idle }).key() != (Summary{ .state = .working }).key());
}

test "popups: news only, with stock text when there's no message" {
    try testing.expect(popup(.{}) == null);
    try testing.expect(popup(.{ .state = .working }) == null);
    try testing.expect(popup(.{ .state = .idle }) == null);
    try testing.expectEqualStrings("Your agent is asking for permission.", popup(.{ .state = .blocked, .kind = .permission }).?.body);
    try testing.expectEqualStrings("Your agent is waiting for you.", popup(.{ .state = .blocked }).?.body);
    try testing.expectEqualStrings("Allow rm?", popup(.{ .state = .blocked, .kind = .permission, .msg = "Allow rm?" }).?.body);
    try testing.expectEqualStrings("Agent finished", popup(.{ .state = .done }).?.title);
    const failed = popup(.{ .state = .@"error", .msg = "Tests failed" }).?;
    try testing.expectEqualStrings("Agent failed", failed.title);
    try testing.expectEqualStrings("Tests failed", failed.body);
    try testing.expectEqualStrings("dialog-error", failed.sound);
}

test "display text drops controls, bidi and invisible characters" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Deploy done ✓", displayText(&buf, "Deploy done ✓"));
    // A right-to-left override, a zero-width space and an isolate.
    try testing.expectEqualStrings("evil.exe", displayText(&buf, "evil\u{202e}.exe\u{200b}\u{2066}"));
    try testing.expectEqualStrings("ab", displayText(&buf, "a\x1b\x07\u{85}\u{feff}b"));
    try testing.expectEqualStrings("ok", displayText(&buf, "o\xffk"));
    // Cut at a character boundary.
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("ab", displayText(&small, "abé!"[0..2] ++ "✓✓"));
    try testing.expectEqualStrings("abé", displayText(&small, "abé!"));
}
