//! The action palette's rules (Ctrl+Shift+P): which rows a search shows, and
//! which row Enter runs. Plain data, so the Mac app's palette can share them.

const std = @import("std");

/// A palette row, as the rules see it.
pub const Row = struct {
    label: []const u8,
    /// A project script not saved as an action yet.
    script: bool = false,
};

/// Whether a row labeled `label` shows for `query`: a case-insensitive
/// substring match. An empty query shows everything.
pub fn matches(query: []const u8, label: []const u8) bool {
    if (query.len == 0) return true;
    return std.ascii.indexOfIgnoreCase(label, query) != null;
}

/// The row Enter runs for `query`, by index, or null for none. That's the
/// first action showing, but a script only when the query is its whole name:
/// a few letters and Enter shouldn't start "deploy" when you meant "dev".
/// Clicking a row runs it either way, since that's a deliberate pick.
pub fn enterPick(query: []const u8, rows: []const Row) ?usize {
    for (rows, 0..) |row, i| {
        const picked = if (row.script)
            std.ascii.eqlIgnoreCase(query, row.label)
        else
            matches(query, row.label);
        if (picked) return i;
    }
    return null;
}

test "matches: substring, any case, empty shows all" {
    try std.testing.expect(matches("", "Run tests"));
    try std.testing.expect(matches("TEST", "Run tests"));
    try std.testing.expect(!matches("lint", "Run tests"));
}

test "enterPick: actions by substring, scripts only by whole name" {
    const scripts = [_]Row{
        .{ .label = "deploy", .script = true },
        .{ .label = "dev", .script = true },
    };
    try std.testing.expectEqual(@as(?usize, null), enterPick("de", &scripts));
    try std.testing.expectEqual(@as(?usize, null), enterPick("", &scripts));
    try std.testing.expectEqual(@as(?usize, 1), enterPick("dev", &scripts));
    try std.testing.expectEqual(@as(?usize, 0), enterPick("Deploy", &scripts));

    // Actions come first and match as before, empty query included.
    const mixed = [_]Row{
        .{ .label = "Run tests" },
        .{ .label = "Deploy staging" },
        .{ .label = "test", .script = true },
    };
    try std.testing.expectEqual(@as(?usize, 0), enterPick("", &mixed));
    try std.testing.expectEqual(@as(?usize, 1), enterPick("dep", &mixed));
    try std.testing.expectEqual(@as(?usize, 0), enterPick("test", &mixed));
    try std.testing.expectEqual(@as(?usize, null), enterPick("lint", &mixed));
}
