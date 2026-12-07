//! Git subprocess helpers for roost's worktree command center (Phase 3c).
//!
//! ADDITIVE: our own file. It shells out to `git` via `std.process.Child`,
//! mirroring the proven blueprint-compiler invocation in
//! `apprt/gtk/build/blueprint.zig` (spawn -> collectOutput -> wait). Nothing
//! here touches existing Ghostty source.

const std = @import("std");
const Allocator = std.mem.Allocator;

const proc = @import("proc.zig");
const pull_request = @import("core/pull_request.zig");

const log = std.log.scoped(.roost_git);

// The subprocess runner now lives in `proc.zig` (shared with the wired-actions
// runner). `proc.run(alloc, argv, cwd)` returns the same `{code,stdout,stderr}`
// Output this file used before; git commands pass `null` cwd (they target a dir
// via `-C <dir>` already).

/// Resolve the git repository root containing `dir`:
/// `git -C <dir> rev-parse --show-toplevel`. Returns the trimmed absolute path
/// (owned by `alloc`), or null if `dir` is not in a git work tree or git is
/// unavailable.
pub fn repoRoot(alloc: Allocator, dir: []const u8) ?[]u8 {
    const out = proc.run(alloc, &.{ "git", "-C", dir, "rev-parse", "--show-toplevel" }, null) catch |err| {
        log.warn("git rev-parse failed to run err={}", .{err});
        return null;
    };
    defer alloc.free(out.stdout);
    defer alloc.free(out.stderr);

    if (out.code != 0) return null;

    const trimmed = std.mem.trim(u8, out.stdout, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    return alloc.dupe(u8, trimmed) catch null;
}

/// Resolve the current branch name of the repo containing `dir`:
/// `git -C <dir> rev-parse --abbrev-ref HEAD`. On a detached HEAD that command
/// prints the literal "HEAD", so we fall back to the short commit SHA
/// (`rev-parse --short HEAD`). Returns the trimmed name (owned by `alloc`), or
/// null if `dir` is not in a git work tree or git is unavailable.
pub fn currentBranch(alloc: Allocator, dir: []const u8) ?[]u8 {
    const out = proc.run(alloc, &.{ "git", "-C", dir, "rev-parse", "--abbrev-ref", "HEAD" }, null) catch |err| {
        log.warn("git rev-parse --abbrev-ref failed to run err={}", .{err});
        return null;
    };
    defer alloc.free(out.stdout);
    defer alloc.free(out.stderr);

    if (out.code != 0) return null;

    const trimmed = std.mem.trim(u8, out.stdout, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    // Detached HEAD: report the short SHA instead of the placeholder "HEAD".
    if (std.mem.eql(u8, trimmed, "HEAD")) return shortHead(alloc, dir);
    return alloc.dupe(u8, trimmed) catch null;
}

/// `git -C <dir> rev-parse --short HEAD` → owned short SHA, or null on error /
/// empty repo (no commits yet).
fn shortHead(alloc: Allocator, dir: []const u8) ?[]u8 {
    const out = proc.run(alloc, &.{ "git", "-C", dir, "rev-parse", "--short", "HEAD" }, null) catch return null;
    defer alloc.free(out.stdout);
    defer alloc.free(out.stderr);
    if (out.code != 0) return null;
    const trimmed = std.mem.trim(u8, out.stdout, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    return alloc.dupe(u8, trimmed) catch null;
}

/// Whether `repo_root` has a local branch called `name`.
pub fn branchExists(alloc: Allocator, repo_root: []const u8, name: []const u8) bool {
    const ref = std.fmt.allocPrint(alloc, "refs/heads/{s}", .{name}) catch return false;
    defer alloc.free(ref);
    const out = proc.run(alloc, &.{ "git", "-C", repo_root, "show-ref", "--verify", "--quiet", ref }, null) catch return false;
    defer alloc.free(out.stdout);
    defer alloc.free(out.stderr);
    return out.code == 0;
}

/// Create a new worktree+branch:
/// `git -C <repo_root> worktree add <dest> -b <branch>`.
///
/// Returns null on success. On failure, returns an owned, human-readable error
/// message (git's stderr, trimmed) suitable for a dialog; the caller frees it.
/// CAVEAT: OOM while building the failure message also yields null, so a caller
/// that acts on "success" should confirm `dest` actually exists.
pub fn addWorktree(
    alloc: Allocator,
    repo_root: []const u8,
    dest: []const u8,
    branch: []const u8,
) ?[]u8 {
    const out = proc.run(alloc, &.{
        "git", "-C", repo_root, "worktree", "add", dest, "-b", branch,
    }, null) catch |err| {
        return std.fmt.allocPrint(alloc, "could not run git: {s}", .{@errorName(err)}) catch null;
    };
    defer alloc.free(out.stdout);
    defer alloc.free(out.stderr);

    if (out.code == 0) {
        log.info("created worktree '{s}' (branch '{s}')", .{ dest, branch });
        return null;
    }

    const trimmed = std.mem.trim(u8, out.stderr, &std.ascii.whitespace);
    const msg = if (trimmed.len > 0) trimmed else "git worktree add failed";
    log.warn("worktree add failed: {s}", .{msg});
    return alloc.dupe(u8, msg) catch null;
}

/// List the worktrees of the repo at `repo_root`:
/// `git -C <root> worktree list --porcelain`. The porcelain output is one block
/// per worktree, each beginning with a `worktree <abs-path>` line. Returns owned,
/// sentinel-terminated paths (each + the slice owned by `alloc`), or null on
/// error / not-a-repo.
pub fn worktreeList(alloc: Allocator, repo_root: []const u8) ?[][:0]u8 {
    const out = proc.run(alloc, &.{
        "git", "-C", repo_root, "worktree", "list", "--porcelain",
    }, null) catch return null;
    defer alloc.free(out.stdout);
    defer alloc.free(out.stderr);
    if (out.code != 0) return null;

    var list: std.ArrayListUnmanaged([:0]u8) = .empty;
    var ok = false;
    defer if (!ok) {
        for (list.items) |p| alloc.free(p);
        list.deinit(alloc);
    };

    const prefix = "worktree ";
    var lines = std.mem.splitScalar(u8, out.stdout, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const path = std.mem.trim(u8, line[prefix.len..], " \t\r");
        if (path.len == 0) continue;
        const dup = alloc.dupeSentinel(u8, path, 0) catch return null;
        list.append(alloc, dup) catch {
            alloc.free(dup);
            return null;
        };
    }

    const slice = list.toOwnedSlice(alloc) catch return null;
    ok = true;
    return slice;
}

/// What the pull-request key needs to know about the branch checked out in
/// `dir` (rules in `core/pull_request.zig`). Strings live in `arena`.
pub const PrState = struct {
    status: pull_request.Status,
    /// What the pull request goes into; empty when git knows of no base.
    base: pull_request.Base,
    /// Commits on the branch that the base doesn't have (counted up to
    /// `max_subjects`).
    ahead: usize,
    /// Their subjects, `git log --format=%s <base>..HEAD`: newest first.
    subjects: []const u8,

    const max_subjects = "50";
};

/// Read `dir`'s branch for a pull request, or null when it isn't in a git
/// work tree. Runs git a few times, all local and quick. New files are
/// listed one by one, not by folder, so the dialog shows each file a
/// commit would take.
pub fn prState(arena: Allocator, dir: []const u8) ?PrState {
    const status_text = gitOut(arena, dir, &.{ "status", "--porcelain=v1", "--branch", "--untracked-files=all" }) orelse return null;
    const status = pull_request.Status.parse(status_text);
    const base = findBase(arena, dir, status.remote());
    var subjects: []const u8 = "";
    if (base.ref.len > 0 and status.branch.len > 0 and !status.unborn) {
        const range = std.fmt.allocPrint(arena, "{s}..HEAD", .{base.ref}) catch return null;
        subjects = gitOut(arena, dir, &.{ "log", "--max-count=" ++ PrState.max_subjects, "--format=%s", range }) orelse "";
    }
    const trimmed = std.mem.trim(u8, subjects, "\n");
    const ahead = if (trimmed.len == 0) 0 else std.mem.count(u8, trimmed, "\n") + 1;
    return .{ .status = status, .base = base, .ahead = ahead, .subjects = trimmed };
}

/// The branch pull requests go into: the remote's default branch, as
/// `refs/remotes/<remote>/HEAD` names it, else its `main` or `master`, else
/// a local `main` or `master`. Empty when there's none.
fn findBase(arena: Allocator, dir: []const u8, remote: []const u8) pull_request.Base {
    const head_ref = std.fmt.allocPrint(arena, "refs/remotes/{s}/HEAD", .{remote}) catch return .{};
    if (gitOut(arena, dir, &.{ "symbolic-ref", "--quiet", "--short", head_ref })) |out| {
        const ref = std.mem.trim(u8, out, &std.ascii.whitespace);
        if (ref.len > 0) return pull_request.Base.fromRef(remote, ref);
    }
    for ([_][]const u8{ "main", "master" }) |name| {
        const ref = std.fmt.allocPrint(arena, "refs/remotes/{s}/{s}", .{ remote, name }) catch return .{};
        if (gitOut(arena, dir, &.{ "rev-parse", "--verify", "--quiet", ref }) != null)
            return pull_request.Base.fromRef(remote, ref["refs/remotes/".len..]);
    }
    for ([_][]const u8{ "main", "master" }) |name| {
        const ref = std.fmt.allocPrint(arena, "refs/heads/{s}", .{name}) catch return .{};
        if (gitOut(arena, dir, &.{ "rev-parse", "--verify", "--quiet", ref }) != null)
            return .{ .ref = name, .name = name };
    }
    return .{};
}

/// `git -C <dir> <args>`'s stdout, in `arena`, or null when it fails.
fn gitOut(arena: Allocator, dir: []const u8, args: []const []const u8) ?[]u8 {
    const argv = std.mem.concat(arena, []const u8, &.{ &.{ "git", "-C", dir }, args }) catch return null;
    const out = proc.run(arena, argv, null) catch return null;
    if (out.code != 0) return null;
    return out.stdout;
}
