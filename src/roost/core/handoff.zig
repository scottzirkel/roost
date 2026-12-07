//! Handoffs: where a stretch of work stands, saved so a fresh conversation
//! can start from it.
//!
//! A long conversation gets slow and loses its early detail, so it's worth
//! ending once a stretch of work is done. The agent writes a handoff when
//! the user asks, and `roost handoff save` keeps it for the folder the
//! agent runs in (the project's, or its worktree's), outside the repo.
//! Saving again replaces it. The Agent pane then offers to start from it:
//!   - the question when the project opens gains a choice
//!     (`core/resume.zig`), and
//!   - Start Fresh from Handoff, in the action menu and the palette, starts
//!     the pane's conversation over from it (`Restart`).
//! Either way the agent's first message is the handoff after a line saying
//! when it was saved and to check it against the code (`intro`).
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const held_text = @import("held_text.zig");
const hook_msg = @import("hook_msg.zig");

/// The longest handoff kept. It goes to the agent as one argument, and
/// Linux caps one at 128 KB.
pub const max_bytes = 64 * 1024;

/// Why a handoff can't be saved.
pub const Refusal = error{ Empty, TooLong, NotText };

/// The handoff to keep: `text` without the blank space around it.
pub fn clean(text: []const u8) Refusal![]const u8 {
    const t = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (t.len == 0) return error.Empty;
    if (t.len > max_bytes) return error.TooLong;
    if (!std.unicode.utf8ValidateSlice(t) or std.mem.indexOfScalar(u8, t, 0) != null) return error.NotText;
    return t;
}

/// What to tell whoever tried to save it.
pub fn refusal(e: Refusal) []const u8 {
    return switch (e) {
        error.Empty => "the handoff is empty. Pipe it in on stdin.",
        error.TooLong => std.fmt.comptimePrint("the handoff is too long. The limit is {d} KB.", .{max_bytes / 1024}),
        error.NotText => "the handoff isn't text. It must be UTF-8.",
    };
}

/// Where the handoff for `folder` is kept, written in `buf`:
/// `$XDG_STATE_HOME/roost/handoffs/<name>-<hash>.md`, else under
/// `~/.local/state`. The name is the folder's, so the files say whose they
/// are; the hash of the whole path keeps two folders with one name apart.
/// Null without a state folder, or when it doesn't fit.
pub fn path(buf: []u8, state_home: ?[]const u8, home: ?[]const u8, folder: []const u8) ?[]const u8 {
    var name_buf: [40]u8 = undefined;
    const name = fileName(&name_buf, std.fs.path.basename(folder));
    const hash = std.hash.Wyhash.hash(0, folder);
    if (state_home) |s| if (s.len > 0)
        return std.fmt.bufPrint(buf, "{s}/roost/handoffs/{s}-{x:0>16}.md", .{ s, name, hash }) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/roost/handoffs/{s}-{x:0>16}.md", .{ h, name, hash }) catch null;
}

/// `name` with anything but letters, digits, `.`, `_` and `-` made `_`, cut
/// to fit `buf`.
fn fileName(buf: []u8, name: []const u8) []const u8 {
    const n = @min(name.len, buf.len);
    for (name[0..n], buf[0..n]) |c, *o| {
        o.* = if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-') c else '_';
    }
    return if (n == 0) "folder" else buf[0..n];
}

/// Keep `text` at `file`, replacing what was there. It's written beside the
/// file first and moved into place, so a crash never leaves half a handoff.
pub fn save(file: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(file)) |dir| try std.Io.Dir.cwd().createDirPath(sys.io(), dir);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{file});
    {
        const f = try std.Io.Dir.cwd().createFile(sys.io(), tmp, .{});
        defer f.close(sys.io());
        try f.writeStreamingAll(sys.io(), text);
        if (text.len == 0 or text[text.len - 1] != '\n') try f.writeStreamingAll(sys.io(), "\n");
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), file, sys.io());
}

/// When the handoff at `file` was saved, in seconds since 1970, or null
/// when there's none.
pub fn savedAt(file: []const u8) ?i64 {
    const st = std.Io.Dir.cwd().statFile(sys.io(), file, .{}) catch return null;
    if (st.kind != .file) return null;
    return st.mtime.toSeconds();
}

/// How long ago `saved` was, at `now` (both in seconds), for people: "just
/// now", "5 minutes ago", "an hour ago", "3 days ago".
pub fn age(buf: []u8, saved: i64, now: i64) []const u8 {
    const s = @max(0, now - saved);
    const Unit = struct { secs: i64, one: []const u8, many: []const u8 };
    const units = [_]Unit{
        .{ .secs = std.time.s_per_day, .one = "a day ago", .many = "days ago" },
        .{ .secs = std.time.s_per_hour, .one = "an hour ago", .many = "hours ago" },
        .{ .secs = std.time.s_per_min, .one = "a minute ago", .many = "minutes ago" },
    };
    for (units) |u| {
        const n = @divFloor(s, u.secs);
        if (n == 0) continue;
        if (n == 1) return u.one;
        return std.fmt.bufPrint(buf, "{d} {s}", .{ n, u.many }) catch u.many;
    }
    return "just now";
}

/// `t` (seconds since 1970) as "2026-12-05 02:36 UTC". UTC, since plain std
/// has no time zones.
pub fn stamp(buf: []u8, t: i64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, t)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        yd.year, md.month.numeric(), @as(u32, md.day_index) + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(),
    }) catch "";
}

/// The line before the handoff in the agent's first message: when it was
/// saved, and that it may be out of date. A handoff says what was true
/// when it was written, so the agent checks before relying on it.
pub fn intro(buf: []u8, saved: i64, now: i64) []const u8 {
    var stamp_buf: [32]u8 = undefined;
    var age_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(
        buf,
        "This is a handoff from an earlier conversation in this folder, saved {s} ({s}). It may be out of date: check what it says against the code before you rely on it.",
        .{ stamp(&stamp_buf, saved), age(&age_buf, saved, now) },
    ) catch "This is a handoff from an earlier conversation in this folder. It may be out of date: check what it says against the code before you rely on it.";
}

/// The agent's first message: `intro`, a blank line, then the handoff.
pub fn message(alloc: Allocator, text: []const u8, saved: i64, now: i64) Allocator.Error![]u8 {
    var buf: [256]u8 = undefined;
    const body = std.mem.trim(u8, text, &std.ascii.whitespace);
    return std.mem.concat(alloc, u8, &.{ intro(&buf, saved, now), "\n\n", body });
}

/// Starting a running agent's conversation over from a handoff, in its own
/// pane, the way you would by hand: once the agent is free, Roost types
/// `/clear`, waits for the new conversation's session to be reported, then
/// sends the handoff. It needs the agent's hooks, which say for sure when
/// the agent is free and when the new session starts. Claude Code only.
///
/// Doing it in the pane keeps the pane and its process. Closing the pane to
/// start a new one can crash on NVIDIA (the pane-close crash in
/// docs/development.md).
pub const Restart = struct {
    phase: Phase = .none,
    /// While `waiting`: when the agent became ready. While `cleared`: when
    /// `/clear` went in. In milliseconds.
    since: ?i64 = null,
    /// The session before `/clear`, to tell the new one when it's reported.
    old: [hook_msg.max_session_len]u8 = undefined,
    old_len: u8 = 0,

    pub const Phase = enum { none, waiting, cleared };

    pub const Step = enum {
        wait,
        /// Type `/clear` and press Enter.
        clear,
        /// Send the handoff and press Enter.
        send,
    };

    /// How long the agent must stay ready before `/clear` goes in, as for
    /// held text.
    pub const settle_ms = held_text.settle_ms;
    /// How long to wait for the new session before sending anyway. A
    /// SessionStart hook installed with a matcher that leaves out `clear`
    /// never reports it.
    pub const session_wait_ms: i64 = 5000;

    pub fn begin(self: *Restart) void {
        self.* = .{ .phase = .waiting };
    }

    pub fn pending(self: Restart) bool {
        return self.phase != .none;
    }

    /// What to do now, given whether the agent is ready (its hooks say it's
    /// done or idle, and you aren't typing to it), its session, and the
    /// time. Call it regularly.
    pub fn next(self: *Restart, ready: bool, session: []const u8, now_ms: i64) Step {
        switch (self.phase) {
            .none => return .wait,
            .waiting => {
                if (!ready) {
                    self.since = null;
                    return .wait;
                }
                const since = self.since orelse {
                    self.since = now_ms;
                    return .wait;
                };
                if (now_ms - since < settle_ms) return .wait;
                const n: u8 = @intCast(@min(session.len, self.old.len));
                @memcpy(self.old[0..n], session[0..n]);
                self.old_len = n;
                self.phase = .cleared;
                self.since = now_ms;
                return .clear;
            },
            .cleared => {
                const fresh = session.len > 0 and !std.mem.eql(u8, session, self.old[0..self.old_len]);
                if (!fresh and now_ms - (self.since orelse now_ms) < session_wait_ms) return .wait;
                self.* = .{};
                return .send;
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/core/handoff.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "clean: trimmed text, or why not" {
    try testing.expectEqualStrings("## Where things stand", try clean("\n\n## Where things stand\n  \n"));
    try testing.expectError(error.Empty, clean(" \n\t"));
    try testing.expectError(error.NotText, clean("a\x00b"));
    try testing.expectError(error.NotText, clean("\xff\xfe"));
    const long = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try testing.expectError(error.TooLong, clean(long));
    try testing.expectEqual(@as(usize, max_bytes), (try clean(long[0..max_bytes])).len);
}

test "path: under XDG_STATE_HOME, else ~/.local/state, named for the folder" {
    var buf: [256]u8 = undefined;
    const p = path(&buf, "/s", "/h", "/home/me/my app").?;
    try testing.expect(std.mem.startsWith(u8, p, "/s/roost/handoffs/my_app-"));
    try testing.expect(std.mem.endsWith(u8, p, ".md"));
    var other: [256]u8 = undefined;
    const q = path(&other, "", "/h", "/work/my app").?;
    try testing.expect(std.mem.startsWith(u8, q, "/h/.local/state/roost/handoffs/my_app-"));
    // Same name, different folder: a different file.
    try testing.expect(!std.mem.eql(u8, std.fs.path.basename(p), std.fs.path.basename(q)));
    try testing.expectEqual(@as(?[]const u8, null), path(&buf, null, null, "/p"));
    var tiny: [8]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), path(&tiny, "/s", null, "/p"));
}

test "save: replaces the last one, and savedAt reads when" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = path(&buf, dir, null, "/home/me/app").?;
    try testing.expectEqual(@as(?i64, null), savedAt(file));
    try save(file, "first");
    try save(file, "second\n");
    const text = try std.Io.Dir.cwd().readFileAlloc(sys.io(), file, testing.allocator, .limited(1024));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("second\n", text);
    const at = savedAt(file).?;
    try testing.expect(@abs(sys.timestamp() - at) < 60);
}

test "age and stamp: for people" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("just now", age(&buf, 100, 130));
    try testing.expectEqualStrings("just now", age(&buf, 200, 100));
    try testing.expectEqualStrings("a minute ago", age(&buf, 0, 90));
    try testing.expectEqualStrings("5 minutes ago", age(&buf, 0, 5 * 60 + 10));
    try testing.expectEqualStrings("an hour ago", age(&buf, 0, 3600));
    try testing.expectEqualStrings("3 hours ago", age(&buf, 0, 3 * 3600 + 100));
    try testing.expectEqualStrings("a day ago", age(&buf, 0, 86400 + 5));
    try testing.expectEqualStrings("12 days ago", age(&buf, 0, 12 * 86400));
    try testing.expectEqualStrings("2026-12-05 02:36 UTC", stamp(&buf, 1796438160));
    try testing.expectEqualStrings("1970-01-01 00:00 UTC", stamp(&buf, 0));
}

test "message: when it was saved, then the handoff" {
    const m = try message(testing.allocator, "\n## Next\n- ship it\n", 1796438160, 1796438160 + 3 * 3600);
    defer testing.allocator.free(m);
    try testing.expect(std.mem.startsWith(u8, m, "This is a handoff from an earlier conversation in this folder, saved 2026-12-05 02:36 UTC (3 hours ago). It may be out of date"));
    try testing.expect(std.mem.endsWith(u8, m, "before you rely on it.\n\n## Next\n- ship it"));
}

test "Restart: waits for the agent, clears, then sends on the new session" {
    var r: Restart = .{};
    try testing.expectEqual(Restart.Step.wait, r.next(true, "s-1", 0));
    r.begin();
    try testing.expect(r.pending());
    // Busy: wait, however long.
    try testing.expectEqual(Restart.Step.wait, r.next(false, "s-1", 0));
    try testing.expectEqual(Restart.Step.wait, r.next(false, "s-1", 60_000));
    // Ready, but not for long enough yet.
    try testing.expectEqual(Restart.Step.wait, r.next(true, "s-1", 60_000));
    try testing.expectEqual(Restart.Step.wait, r.next(true, "s-1", 60_000 + Restart.settle_ms - 1));
    // Busy again resets the wait.
    try testing.expectEqual(Restart.Step.wait, r.next(false, "s-1", 62_000));
    try testing.expectEqual(Restart.Step.wait, r.next(true, "s-1", 63_000));
    try testing.expectEqual(Restart.Step.clear, r.next(true, "s-1", 63_000 + Restart.settle_ms));
    // The old session still: wait. The new one: send.
    try testing.expectEqual(Restart.Step.wait, r.next(true, "s-1", 65_000));
    try testing.expectEqual(Restart.Step.send, r.next(true, "s-2", 65_100));
    try testing.expect(!r.pending());
    try testing.expectEqual(Restart.Step.wait, r.next(true, "s-2", 70_000));
}

test "Restart: sends anyway when no new session is reported" {
    var r: Restart = .{};
    r.begin();
    _ = r.next(true, "", 0);
    try testing.expectEqual(Restart.Step.clear, r.next(true, "", Restart.settle_ms));
    try testing.expectEqual(Restart.Step.wait, r.next(true, "", Restart.settle_ms + Restart.session_wait_ms - 1));
    try testing.expectEqual(Restart.Step.send, r.next(false, "", Restart.settle_ms + Restart.session_wait_ms));
}
