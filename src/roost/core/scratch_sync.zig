//! Scratchpad sync: what to do when the notes file changes on disk behind the
//! pane's back (another program, such as Moe, writes it).
//!
//! WHY: the pane loads the file once and autosaves its buffer. Without this, an
//! outside write is overwritten by the pane's stale buffer on the next
//! keystroke. These pure functions decide, so GTK-free tests cover the rules.
//!
//! The pane remembers `last_known`: the bytes it last loaded from or wrote to
//! the file (null when the file did not exist). Everything is compared to that.

const std = @import("std");

/// What to do when a change to the notes file is seen.
pub const Change = enum {
    /// Nothing to do: unreadable file, our own save, or the buffer already matches.
    ignore,
    /// Load the disk text into the buffer: there is no unsaved typing.
    reload,
    /// Keep the buffer. The next save backs the disk text up first.
    hold,
};

/// Decide what a change event means. `disk` is the file's current text, or null
/// when it is missing or unreadable (the buffer is then left alone).
/// `dirty` is true when typing is waiting for autosave.
pub fn onDiskChange(dirty: bool, last_known: ?[]const u8, disk: ?[]const u8, buffer: []const u8) Change {
    const d = disk orelse return .ignore;
    if (last_known) |k| if (std.mem.eql(u8, k, d)) return .ignore;
    if (std.mem.eql(u8, d, buffer)) return .ignore;
    return if (dirty) .hold else .reload;
}

/// True when a save of `buffer` would destroy outside text, so the disk text
/// must be saved as a backup first. `disk` is read just before the write.
pub fn needsBackupBeforeWrite(last_known: ?[]const u8, disk: ?[]const u8, buffer: []const u8) bool {
    const d = disk orelse return false;
    if (std.mem.trim(u8, d, &std.ascii.whitespace).len == 0) return false;
    if (std.mem.eql(u8, d, buffer)) return false;
    if (last_known) |k| if (std.mem.eql(u8, k, d)) return false;
    return true;
}

/// The (line, column) cursor to restore after swapping `old` for `new` text,
/// both counted in characters: same line, same column, clamped to what exists.
pub fn clampCursor(new: []const u8, line: usize, col: usize) struct { line: usize, col: usize } {
    var l: usize = 0;
    var start: usize = 0;
    while (l < line) : (l += 1) {
        const nl = std.mem.indexOfScalarPos(u8, new, start, '\n') orelse break;
        start = nl + 1;
    }
    const end = std.mem.indexOfScalarPos(u8, new, start, '\n') orelse new.len;
    const chars = std.unicode.utf8CountCodepoints(new[start..end]) catch end - start;
    return .{ .line = l, .col = @min(col, chars) };
}

test "own save and matching buffer are ignored" {
    try std.testing.expectEqual(Change.ignore, onDiskChange(false, "a", "a", "b"));
    try std.testing.expectEqual(Change.ignore, onDiskChange(true, "a", "b", "b"));
}

test "unreadable or missing file keeps the buffer" {
    try std.testing.expectEqual(Change.ignore, onDiskChange(false, "a", null, "a"));
}

test "outside change reloads when clean, holds when dirty" {
    try std.testing.expectEqual(Change.reload, onDiskChange(false, "a", "x", "a"));
    try std.testing.expectEqual(Change.reload, onDiskChange(false, null, "x", ""));
    try std.testing.expectEqual(Change.hold, onDiskChange(true, "a", "x", "ab"));
}

test "backup before write only when disk holds unknown text" {
    try std.testing.expect(needsBackupBeforeWrite("a", "x", "ab"));
    try std.testing.expect(needsBackupBeforeWrite(null, "x", "ab"));
    try std.testing.expect(!needsBackupBeforeWrite("a", "a", "ab"));
    try std.testing.expect(!needsBackupBeforeWrite("a", "ab", "ab"));
    try std.testing.expect(!needsBackupBeforeWrite("a", null, "ab"));
    try std.testing.expect(!needsBackupBeforeWrite(null, "  \n", "ab"));
}

test "cursor clamps to the new text" {
    const c = clampCursor("one\ntwo\n", 1, 2);
    try std.testing.expectEqual(@as(usize, 1), c.line);
    try std.testing.expectEqual(@as(usize, 2), c.col);
    const d = clampCursor("one\nhi", 5, 9);
    try std.testing.expectEqual(@as(usize, 1), d.line);
    try std.testing.expectEqual(@as(usize, 2), d.col);
}
