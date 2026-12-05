//! Where Roost puts a new git worktree, and the branch name it offers when a
//! second agent starts in a checkout that already has one working.
//!
//! A worktree is a second checkout of the same repository on its own branch,
//! so two agents can work at once without editing the same files. Roost puts
//! them beside the repository, in `<repo>.worktrees/<branch>`, the same place
//! for the worktree command (Ctrl+Shift+B) and for a second agent.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The folder for `branch`'s worktree of the repository at `repo_root`:
/// `<parent>/<repo name>.worktrees/<branch>`. A branch with slashes nests.
pub fn path(alloc: Allocator, repo_root: []const u8, branch: []const u8) ![]u8 {
    const parent = std.fs.path.dirname(repo_root) orelse "/";
    const name = std.fs.path.basename(repo_root);
    const dir = try std.fmt.allocPrint(alloc, "{s}.worktrees", .{name});
    defer alloc.free(dir);
    return std.fs.path.join(alloc, &.{ parent, dir, branch });
}

/// The branch name to offer another agent: `agent-2`, then `agent-3` and so
/// on, the first one `taken` says is free, copied into `buf`. Null when the
/// first 99 are all taken. `taken(ctx, name)` should say whether a branch or
/// a worktree folder already has that name.
pub fn suggestBranch(buf: []u8, ctx: anytype, comptime taken: fn (@TypeOf(ctx), []const u8) bool) ?[]const u8 {
    var n: u32 = 2;
    while (n < 100) : (n += 1) {
        const name = std.fmt.bufPrint(buf, "agent-{d}", .{n}) catch return null;
        if (!taken(ctx, name)) return name;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/core/worktree.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "path: beside the repository, named for the branch" {
    const a = testing.allocator;
    const p = try path(a, "/home/me/app", "fix-login");
    defer a.free(p);
    try testing.expectEqualStrings("/home/me/app.worktrees/fix-login", p);
    const nested = try path(a, "/home/me/app", "feat/x");
    defer a.free(nested);
    try testing.expectEqualStrings("/home/me/app.worktrees/feat/x", nested);
}

test "suggestBranch: the first free agent-N" {
    const Taken = struct {
        names: []const []const u8,
        fn has(self: @This(), name: []const u8) bool {
            for (self.names) |n| if (std.mem.eql(u8, n, name)) return true;
            return false;
        }
    };
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("agent-2", suggestBranch(&buf, Taken{ .names = &.{} }, Taken.has).?);
    try testing.expectEqualStrings("agent-4", suggestBranch(&buf, Taken{ .names = &.{ "agent-2", "agent-3" } }, Taken.has).?);
    const All = struct {
        fn has(_: void, _: []const u8) bool {
            return true;
        }
    };
    try testing.expectEqual(@as(?[]const u8, null), suggestBranch(&buf, {}, All.has));
}
