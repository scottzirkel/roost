//! One key from a branch to a pull request.
//!
//! Roost already takes you from a branch to a worktree in one key. This is
//! the way back. The key (and `roost pr`) works in the focused pane's folder,
//! its worktree if it has one:
//!   1. Roost reads the branch (`Status`) and refuses what can't become a
//!      pull request (`check`): a detached HEAD, the base branch itself, or
//!      no changes at all.
//!   2. It asks the agent running there to draft the pull request
//!      (`agentRequest`). The agent knows why the changes were made, so it
//!      writes the commit message, title and body, and answers with
//!      `roost pr draft` (`Draft`). With no agent there, Roost fills the
//!      draft from the commits instead (`prefill`).
//!   3. Roost shows the draft for the user to edit. Nothing is committed or
//!      pushed until they confirm.
//!   4. Then `script` commits, pushes the branch and opens the pull request
//!      with `gh`, as a run like a wired action's, so its output shows the
//!      same way. `findUrl` picks the link out of that output.
//!
//! The commit takes the changes to files git tracks. New files go in only
//! when the user ticks them in the dialog (`includeNewByDefault`): a stray
//! log or secrets file that isn't ignored would otherwise be pushed, maybe
//! to a public repository.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

/// The longest title kept. GitHub allows 256 characters.
pub const max_title = 256;
/// The longest body kept. GitHub allows 65,536 characters.
pub const max_body = 64 * 1024;
/// The longest commit message kept.
pub const max_commit = 16 * 1024;

/// What `git status --porcelain=v1 --branch` says about a folder.
/// Strings borrow from the text it was parsed from.
pub const Status = struct {
    /// The checked-out branch, or "" when HEAD is detached.
    branch: []const u8 = "",
    /// Its upstream, such as "origin/fix-login", or "" when it has none.
    upstream: []const u8 = "",
    /// The branch has no commits yet.
    unborn: bool = false,
    /// One line per changed or untracked file, as `git status --short`
    /// shows them; "" when everything is committed.
    files: []const u8 = "",

    pub fn parse(text: []const u8) Status {
        var st: Status = .{};
        var rest = text;
        if (std.mem.startsWith(u8, rest, "## ")) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            st.readBranchLine(rest[3..nl]);
            rest = if (nl < rest.len) rest[nl + 1 ..] else "";
        }
        st.files = std.mem.trimEnd(u8, rest, "\n");
        return st;
    }

    /// `main`, `main...origin/main [ahead 1]`, `HEAD (no branch)`, or
    /// `No commits yet on main` (older git: `Initial commit on main`).
    fn readBranchLine(self: *Status, line: []const u8) void {
        inline for (.{ "No commits yet on ", "Initial commit on " }) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) {
                self.unborn = true;
                self.branch = line[prefix.len..];
                return;
            }
        }
        if (std.mem.startsWith(u8, line, "HEAD (no branch)")) return;
        // A branch name can't hold "..", so the first "..." ends it.
        const name_end = std.mem.indexOf(u8, line, "...") orelse
            (std.mem.indexOfScalar(u8, line, ' ') orelse line.len);
        self.branch = line[0..name_end];
        if (name_end + 3 <= line.len and std.mem.startsWith(u8, line[name_end..], "...")) {
            const up = line[name_end + 3 ..];
            self.upstream = up[0 .. std.mem.indexOfScalar(u8, up, ' ') orelse up.len];
        }
    }

    /// How many files are changed or untracked.
    pub fn changed(self: Status) usize {
        if (self.files.len == 0) return 0;
        return std.mem.count(u8, self.files, "\n") + 1;
    }

    /// How many files are untracked: new files git doesn't know yet.
    pub fn untracked(self: Status) usize {
        var n: usize = 0;
        var it = self.lines();
        while (it.next()) |line| if (isNew(line)) {
            n += 1;
        };
        return n;
    }

    /// How many files git tracks are changed (staged files included).
    pub fn tracked(self: Status) usize {
        return self.changed() - self.untracked();
    }

    pub fn lines(self: Status) std.mem.SplitIterator(u8, .scalar) {
        return std.mem.splitScalar(u8, if (self.files.len == 0) "" else self.files, '\n');
    }

    /// Whether a `files` line is an untracked file's.
    pub fn isNew(line: []const u8) bool {
        return std.mem.startsWith(u8, line, "?? ");
    }

    /// The remote to push to: the upstream's, else "origin".
    pub fn remote(self: Status) []const u8 {
        const slash = std.mem.indexOfScalar(u8, self.upstream, '/') orelse return "origin";
        return if (slash == 0) "origin" else self.upstream[0..slash];
    }
};

/// The branch a pull request goes into, as git names it here.
pub const Base = struct {
    /// What to compare against: "origin/main", or a local "main".
    ref: []const u8 = "",
    /// The branch's own name: "main".
    name: []const u8 = "",

    /// `ref` as it came from git: `<remote>/<name>` or a local branch.
    pub fn fromRef(remote: []const u8, ref: []const u8) Base {
        if (ref.len > remote.len + 1 and std.mem.startsWith(u8, ref, remote) and ref[remote.len] == '/')
            return .{ .ref = ref, .name = ref[remote.len + 1 ..] };
        return .{ .ref = ref, .name = ref };
    }
};

/// Why the folder can't become a pull request.
pub const Refusal = enum {
    detached,
    unborn,
    on_base,
    nothing,
};

/// Whether `st` can become a pull request into `base` (whose `name` is ""
/// when git knows of no base), with `ahead` commits on the branch that
/// aren't on the base.
pub fn check(st: Status, base: Base, ahead: usize) ?Refusal {
    if (st.branch.len == 0) return .detached;
    if (st.unborn) return .unborn;
    if (base.name.len > 0 and std.mem.eql(u8, st.branch, base.name)) return .on_base;
    if (base.name.len > 0 and ahead == 0 and st.changed() == 0) return .nothing;
    return null;
}

/// What to tell the user, in `buf`.
pub fn refusalText(buf: []u8, r: Refusal, st: Status, base: Base) []const u8 {
    return switch (r) {
        .detached => "HEAD is detached, so there's no branch to open a pull request for. Check out a branch first.",
        .unborn => "This branch has no commits yet, so there's nothing to open a pull request from.",
        .on_base => std.fmt.bufPrint(buf, "You're on {s}, the branch pull requests go into. Make a branch first: Ctrl+Shift+B makes one with its own worktree.", .{st.branch}) catch
            "You're on the branch pull requests go into. Make a branch first: Ctrl+Shift+B makes one with its own worktree.",
        .nothing => std.fmt.bufPrint(buf, "There's nothing to open a pull request for: {s} has no changes and no commits that {s} doesn't have.", .{ st.branch, base.name }) catch
            "There's nothing to open a pull request for: no changes and no new commits.",
    };
}

/// A pull request as the user will see it, before anything is pushed.
pub const Draft = struct {
    title: []const u8,
    body: []const u8 = "",
    /// The message for committing what isn't committed yet; "" lets Roost
    /// use the title.
    commit: []const u8 = "",
};

/// Why a draft can't be shown.
pub const DraftError = error{ NoTitle, TitleLines, TitleTooLong, BodyTooLong, CommitTooLong, NotText };

/// `d` without the blank space around each part, or why it can't be used.
pub fn clean(d: Draft) DraftError!Draft {
    const title = std.mem.trim(u8, d.title, &std.ascii.whitespace);
    const body = std.mem.trim(u8, d.body, &std.ascii.whitespace);
    const commit = std.mem.trim(u8, d.commit, &std.ascii.whitespace);
    if (title.len == 0) return error.NoTitle;
    if (std.mem.indexOfAny(u8, title, "\r\n") != null) return error.TitleLines;
    if (title.len > max_title) return error.TitleTooLong;
    if (body.len > max_body) return error.BodyTooLong;
    if (commit.len > max_commit) return error.CommitTooLong;
    inline for (.{ title, body, commit }) |part| if (!isText(part)) return error.NotText;
    return .{ .title = title, .body = body, .commit = commit };
}

pub fn draftRefusal(e: DraftError) []const u8 {
    return switch (e) {
        error.NoTitle => "the draft has no title. Give one with --title.",
        error.TitleLines => "the title must be one line.",
        error.TitleTooLong => std.fmt.comptimePrint("the title is too long. The limit is {d} characters.", .{max_title}),
        error.BodyTooLong => std.fmt.comptimePrint("the body is too long. The limit is {d} KB.", .{max_body / 1024}),
        error.CommitTooLong => std.fmt.comptimePrint("the commit message is too long. The limit is {d} KB.", .{max_commit / 1024}),
        error.NotText => "the draft isn't text. It must be UTF-8.",
    };
}

fn isText(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes) and std.mem.indexOfScalar(u8, bytes, 0) == null;
}

/// What Roost asks the agent in the folder, labeled as coming from Roost.
/// The agent answers with `roost pr draft`, which opens the draft for the
/// user; it must not push anything itself.
pub fn agentRequest(alloc: Allocator, st: Status, base: Base) Allocator.Error![]u8 {
    const into: []const u8 = if (base.name.len > 0) base.name else "the default branch";
    const changes: []const u8 = if (st.changed() > 0)
        "There are uncommitted changes, which Roost will commit, so write a commit message for them. Roost commits the changes to tracked files, and new files only if the user picks them."
    else
        "Everything is committed, so leave out --commit.";
    const ref: []const u8 = if (base.ref.len > 0) base.ref else "main";
    return std.fmt.allocPrint(alloc,
        \\[roost] The user pressed Roost's pull-request key. Draft a pull request for the branch {s}, into {s}.
        \\{s}
        \\Read what the branch changes (git status, git diff, git log {s}..HEAD, git diff {s}...HEAD). Then run:
        \\
        \\roost pr draft --title "<title>" --commit "<commit message>" <<'EOF'
        \\<the pull request's body, in Markdown>
        \\EOF
        \\
        \\Don't commit, push or open the pull request yourself. Roost shows your draft to the user, and does all three once they confirm it.
    , .{ st.branch, into, changes, ref, ref });
}

/// A draft from the commits, for when no agent runs in the folder.
/// `subjects` is `git log --format=%s <base>..HEAD`: newest first, one per
/// line. Strings live in `alloc`.
pub fn prefill(alloc: Allocator, st: Status, subjects: []const u8) Allocator.Error!Draft {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, subjects, "\n"), '\n');
    while (it.next()) |line| {
        const s = std.mem.trim(u8, line, " \t\r");
        if (s.len > 0) try lines.append(alloc, s);
    }
    const title = if (lines.items.len == 1)
        try alloc.dupe(u8, lines.items[0])
    else
        try titleFromBranch(alloc, st.branch);
    errdefer alloc.free(title);
    var body: std.ArrayListUnmanaged(u8) = .empty;
    errdefer body.deinit(alloc);
    if (lines.items.len > 1) {
        // Oldest first, the order they were made.
        var i = lines.items.len;
        while (i > 0) {
            i -= 1;
            try body.appendSlice(alloc, "- ");
            try body.appendSlice(alloc, lines.items[i]);
            if (i > 0) try body.append(alloc, '\n');
        }
    }
    const commit = if (st.changed() > 0) try alloc.dupe(u8, title) else "";
    return .{ .title = title, .body = try body.toOwnedSlice(alloc), .commit = commit };
}

/// "fix/login-redirect" → "Fix login redirect".
fn titleFromBranch(alloc: Allocator, branch: []const u8) Allocator.Error![]u8 {
    const t = try alloc.dupe(u8, if (branch.len > 0) branch else "Changes");
    for (t) |*c| if (c.* == '-' or c.* == '_' or c.* == '/') {
        c.* = ' ';
    };
    if (t.len > 0) t[0] = std.ascii.toUpper(t[0]);
    return t;
}

/// Whether the dialog ticks "commit the new files too" at first: only when
/// they're all the branch has, since then there's nothing else to push.
pub fn includeNewByDefault(st: Status, ahead: usize) bool {
    return st.untracked() > 0 and st.tracked() == 0 and ahead == 0;
}

/// What the confirmed pull request runs: `/bin/sh -c script roost-pr
/// <title> <body> <commit message> <remote> <new>`. The commit message is
/// "" when there's nothing to commit. `<new>` is "1" to commit new files
/// too, else "": without it only files git tracks are committed. Everything
/// goes to stdout, in order, for the output view. Changes committed since
/// the draft was shown leave nothing to commit, which isn't an error. A
/// branch whose pull request is already open gets the push, and the link to
/// that pull request.
pub const script =
    \\exec 2>&1
    \\set -e
    \\export GIT_TERMINAL_PROMPT=0
    \\title=$1 body=$2 message=$3 remote=$4 new=$5
    \\if [ -n "$message" ]; then
    \\  if [ -n "$new" ]; then git add --all; else git add --update; fi
    \\  if ! git diff --cached --quiet; then
    \\    echo "Committing your changes..."
    \\    printf '%s\n' "$message" | git commit --quiet --file=-
    \\    git log -1 --format='%h %s'
    \\  fi
    \\  if [ -z "$new" ] && [ -n "$(git ls-files --others --exclude-standard)" ]; then
    \\    echo "New files were left out, as you chose:"
    \\    git ls-files --others --exclude-standard | sed 's/^/  /'
    \\  fi
    \\fi
    \\echo "Pushing $(git rev-parse --abbrev-ref HEAD) to $remote..."
    \\git push --set-upstream "$remote" HEAD
    \\open=$(gh pr view --json url,state --jq 'select(.state == "OPEN") | .url' 2>/dev/null || true)
    \\if [ -n "$open" ]; then
    \\  echo "This branch's pull request was already open, so the push updated it:"
    \\  echo "$open"
    \\  exit 0
    \\fi
    \\echo "Opening the pull request..."
    \\printf '%s\n' "$body" | gh pr create --title="$title" --body-file=-
;

/// The arguments after `script`, in order. `$0` is `name`.
pub fn scriptArgs(d: Draft, remote: []const u8, include_new: bool) [6][]const u8 {
    return .{ name, d.title, d.body, d.commit, remote, if (include_new) "1" else "" };
}

/// The run's label, and `$0` in the script.
pub const name = "Pull request";

/// The pull request's link in a run's output: the last
/// `https://.../pull/<n>` in it, or null.
pub fn findUrl(output: []const u8) ?[]const u8 {
    var end = output.len;
    while (std.mem.lastIndexOf(u8, output[0..end], "https://")) |start| {
        var stop = start;
        while (stop < output.len and !std.ascii.isWhitespace(output[stop])) stop += 1;
        const url = output[start..stop];
        if (std.mem.indexOf(u8, url, "/pull/") != null) return url;
        if (start == 0) break;
        end = start;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/core/pull_request.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "status: the branch line, its upstream, and the files" {
    const st = Status.parse("## fix-login...origin/fix-login [ahead 2]\n M src/a.zig\n?? notes.md\n");
    try testing.expectEqualStrings("fix-login", st.branch);
    try testing.expectEqualStrings("origin/fix-login", st.upstream);
    try testing.expectEqualStrings("origin", st.remote());
    try testing.expectEqual(@as(usize, 2), st.changed());
    try testing.expectEqual(@as(usize, 1), st.untracked());
    try testing.expectEqual(@as(usize, 1), st.tracked());
    try testing.expectEqualStrings(" M src/a.zig\n?? notes.md", st.files);
    try testing.expect(!st.unborn);

    const plain = Status.parse("## feature/x\n");
    try testing.expectEqualStrings("feature/x", plain.branch);
    try testing.expectEqualStrings("", plain.upstream);
    try testing.expectEqualStrings("origin", plain.remote());
    try testing.expectEqual(@as(usize, 0), plain.changed());
    try testing.expectEqual(@as(usize, 0), plain.untracked());
    try testing.expectEqual(@as(usize, 0), plain.tracked());

    const fork = Status.parse("## x...upstream/main [behind 3]");
    try testing.expectEqualStrings("upstream", fork.remote());
    try testing.expectEqualStrings("upstream/main", fork.upstream);

    try testing.expectEqualStrings("", Status.parse("## HEAD (no branch)\n M a\n").branch);
    const unborn = Status.parse("## No commits yet on main\n?? a\n");
    try testing.expect(unborn.unborn);
    try testing.expectEqualStrings("main", unborn.branch);
    try testing.expect(Status.parse("## Initial commit on dev\n").unborn);
}

test "base: a remote's branch, or a local one" {
    const b = Base.fromRef("origin", "origin/main");
    try testing.expectEqualStrings("origin/main", b.ref);
    try testing.expectEqualStrings("main", b.name);
    try testing.expectEqualStrings("main", Base.fromRef("origin", "main").name);
    try testing.expectEqualStrings("originals/x", Base.fromRef("origin", "originals/x").name);
}

test "check: what can become a pull request" {
    const main_base = Base.fromRef("origin", "origin/main");
    try testing.expectEqual(@as(?Refusal, .detached), check(Status.parse("## HEAD (no branch)"), main_base, 3));
    try testing.expectEqual(@as(?Refusal, .unborn), check(Status.parse("## No commits yet on x\n?? a"), main_base, 0));
    try testing.expectEqual(@as(?Refusal, .on_base), check(Status.parse("## main...origin/main\n M a"), main_base, 0));
    try testing.expectEqual(@as(?Refusal, .nothing), check(Status.parse("## x"), main_base, 0));
    // Changes or commits are enough.
    try testing.expectEqual(@as(?Refusal, null), check(Status.parse("## x\n M a"), main_base, 0));
    try testing.expectEqual(@as(?Refusal, null), check(Status.parse("## x"), main_base, 2));
    // With no base known, only the branch itself is checked.
    try testing.expectEqual(@as(?Refusal, null), check(Status.parse("## x"), .{}, 0));

    var buf: [256]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, refusalText(&buf, .on_base, Status.parse("## main"), main_base), "You're on main") != null);
    try testing.expect(std.mem.indexOf(u8, refusalText(&buf, .nothing, Status.parse("## x"), main_base), "x has no changes") != null);
}

test "clean: a draft is trimmed, and a bad one says why" {
    const d = try clean(.{ .title = "  Fix login \n", .body = "\n## Why\n\nIt broke.\n\n", .commit = "\nFix login\n" });
    try testing.expectEqualStrings("Fix login", d.title);
    try testing.expectEqualStrings("## Why\n\nIt broke.", d.body);
    try testing.expectEqualStrings("Fix login", d.commit);
    try testing.expectError(error.NoTitle, clean(.{ .title = " \n" }));
    try testing.expectError(error.TitleLines, clean(.{ .title = "one\ntwo" }));
    try testing.expectError(error.NotText, clean(.{ .title = "x", .body = "a\x00b" }));
    const long: [max_title + 1]u8 = @splat('a');
    try testing.expectError(error.TitleTooLong, clean(.{ .title = &long }));
    try testing.expect(std.mem.indexOf(u8, draftRefusal(error.NoTitle), "--title") != null);
}

test "agentRequest: names the branch, says what to run, and asks for a commit message only when needed" {
    const base = Base.fromRef("origin", "origin/main");
    const dirty = try agentRequest(testing.allocator, Status.parse("## fix\n M a"), base);
    defer testing.allocator.free(dirty);
    try testing.expect(std.mem.startsWith(u8, dirty, "[roost] "));
    try testing.expect(std.mem.indexOf(u8, dirty, "branch fix, into main") != null);
    try testing.expect(std.mem.indexOf(u8, dirty, "git log origin/main..HEAD") != null);
    try testing.expect(std.mem.indexOf(u8, dirty, "roost pr draft --title") != null);
    try testing.expect(std.mem.indexOf(u8, dirty, "write a commit message") != null);
    try testing.expect(std.mem.indexOf(u8, dirty, "Don't commit, push or open") != null);

    const clean_tree = try agentRequest(testing.allocator, Status.parse("## fix"), .{});
    defer testing.allocator.free(clean_tree);
    try testing.expect(std.mem.indexOf(u8, clean_tree, "leave out --commit") != null);
    try testing.expect(std.mem.indexOf(u8, clean_tree, "into the default branch") != null);
}

test "prefill: from one commit, several, or none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const one = try prefill(a, Status.parse("## fix-login"), "Fix the login redirect\n");
    try testing.expectEqualStrings("Fix the login redirect", one.title);
    try testing.expectEqualStrings("", one.body);
    try testing.expectEqualStrings("", one.commit);

    const many = try prefill(a, Status.parse("## fix/login-redirect\n M a"), "Third\nSecond\nFirst\n");
    try testing.expectEqualStrings("Fix login redirect", many.title);
    try testing.expectEqualStrings("- First\n- Second\n- Third", many.body);
    try testing.expectEqualStrings("Fix login redirect", many.commit);

    const none = try prefill(a, Status.parse("## new_thing\n?? b"), "");
    try testing.expectEqualStrings("New thing", none.title);
    try testing.expectEqualStrings("New thing", none.commit);
}

test "includeNewByDefault: only when new files are all there is" {
    try testing.expect(includeNewByDefault(Status.parse("## x\n?? a\n?? b"), 0));
    try testing.expect(!includeNewByDefault(Status.parse("## x\n?? a"), 1));
    try testing.expect(!includeNewByDefault(Status.parse("## x\n M a\n?? b"), 0));
    try testing.expect(!includeNewByDefault(Status.parse("## x\nA  a"), 0));
    try testing.expect(!includeNewByDefault(Status.parse("## x"), 0));
}

test "findUrl: the pull request's link, and nothing else" {
    try testing.expectEqualStrings("https://github.com/o/r/pull/12", findUrl("Creating pull request\nhttps://github.com/o/r/pull/12\n").?);
    try testing.expectEqualStrings("https://github.com/o/r/pull/3", findUrl("remote: https://github.com/o/r/pull/new/x\nhttps://github.com/o/r/pull/3").?);
    try testing.expectEqual(@as(?[]const u8, null), findUrl("remote: see https://github.com/o/r\n"));
    try testing.expectEqual(@as(?[]const u8, null), findUrl(""));
}

/// Run `argv` in `cwd` with `env`, returning its exit code and output.
fn runIn(a: Allocator, argv: []const []const u8, cwd: []const u8, env: *const std.process.Environ.Map) !struct { code: u8, out: []u8 } {
    const r = try std.process.run(a, sys.io(), .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer a.free(r.stderr);
    var out: std.ArrayListUnmanaged(u8) = .fromOwnedSlice(r.stdout);
    try out.appendSlice(a, r.stderr);
    return .{ .code = switch (r.term) {
        .exited => |c| c,
        else => 255,
    }, .out = out.items };
}

/// A repo with a pushed `main`, a branch `fix` with one new commit, a
/// changed tracked file and a new one, a bare `origin`, and a fake `gh` on
/// PATH. With
/// `open_pr`, gh says the branch already has an open pull request.
fn scriptFixture(a: Allocator, root: []const u8, open_pr: bool) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(a);
    const path = sys.getenv("PATH") orelse "/usr/bin:/bin";
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:{s}", .{ root, path }));
    // Leave the user's git config (signing, hooks) out of it.
    try env.put("HOME", root);
    try env.put("XDG_CONFIG_HOME", root);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    inline for (.{ "GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME" }) |k| try env.put(k, "Test");
    inline for (.{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" }) |k| try env.put(k, "test@example.com");
    try env.put("GH_LOG", try std.fs.path.join(a, &.{ root, "gh.log" }));

    var dir = try std.Io.Dir.cwd().openDir(sys.io(), root, .{});
    defer dir.close(sys.io());
    try dir.createDirPath(sys.io(), "bin");
    try dir.writeFile(sys.io(), .{ .sub_path = "bin/gh", .data = if (open_pr)
        \\#!/bin/sh
        \\case "$1 $2" in
        \\"pr view") echo "https://github.com/o/r/pull/5" ;;
        \\*) echo "unexpected: $*" >> "$GH_LOG"; exit 1 ;;
        \\esac
        \\
    else
        \\#!/bin/sh
        \\case "$1 $2" in
        \\"pr view") echo "no pull requests found" >&2; exit 1 ;;
        \\"pr create") { echo "args: $*"; cat; } > "$GH_LOG"; echo "https://github.com/o/r/pull/7" ;;
        \\*) exit 1 ;;
        \\esac
        \\
    });
    const gh = try dir.openFile(sys.io(), "bin/gh", .{});
    defer gh.close(sys.io());
    try gh.setPermissions(sys.io(), .fromMode(0o755));

    const steps = [_][]const []const u8{
        &.{ "git", "init", "--quiet", "--bare", "origin.git" },
        &.{ "git", "init", "--quiet", "-b", "main", "work" },
        &.{ "sh", "-c", "echo one > work/tracked.txt" },
        &.{ "git", "-C", "work", "add", "tracked.txt" },
        &.{ "git", "-C", "work", "commit", "--quiet", "-m", "Start" },
        &.{ "git", "-C", "work", "remote", "add", "origin", "../origin.git" },
        &.{ "git", "-C", "work", "push", "--quiet", "origin", "main" },
        &.{ "git", "-C", "work", "checkout", "--quiet", "-b", "fix" },
        &.{ "git", "-C", "work", "commit", "--quiet", "--allow-empty", "-m", "First step" },
    };
    for (steps) |argv| {
        const r = try runIn(a, argv, root, &env);
        if (r.code != 0) {
            std.debug.print("{s}: {s}\n", .{ argv[1], r.out });
            return error.SetupFailed;
        }
    }
    try dir.writeFile(sys.io(), .{ .sub_path = "work/new.txt", .data = "new\n" });
    try dir.writeFile(sys.io(), .{ .sub_path = "work/tracked.txt", .data = "two\n" });
    return env;
}

fn gitAvailable(a: Allocator) bool {
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    env.put("PATH", sys.getenv("PATH") orelse "/usr/bin:/bin") catch return false;
    const r = runIn(a, &.{ "git", "--version" }, ".", &env) catch return false;
    return r.code == 0;
}

test "script: commits everything when asked, pushes the branch, and opens the pull request with gh" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!gitAvailable(a)) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(sys.io(), ".", a);
    const env = try scriptFixture(a, root, false);
    const work = try std.fs.path.join(a, &.{ root, "work" });

    const d: Draft = .{ .title = "-Fix \"login\"", .body = "## Why\n\n- it `broke`; $HOME stays", .commit = "Add the new file\n\nIt's new." };
    const args = scriptArgs(d, "origin", true);
    const r = try runIn(a, &[_][]const u8{ "/bin/sh", "-c", script } ++ args, work, &env);
    if (r.code != 0) std.debug.print("{s}\n", .{r.out});
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("https://github.com/o/r/pull/7", findUrl(r.out).?);

    // The commit holds the new file and the message, and origin has it.
    const log_out = try runIn(a, &.{ "git", "-C", "origin.git", "log", "--format=%B", "-1", "fix" }, root, &env);
    try testing.expectEqualStrings("Add the new file\n\nIt's new.\n\n", log_out.out);
    const files = try runIn(a, &.{ "git", "-C", "origin.git", "show", "--name-only", "--format=", "fix" }, root, &env);
    try testing.expectEqualStrings("new.txt\ntracked.txt\n", files.out);
    // gh got the title and body as given, without the shell reading them.
    const gh_log = try std.Io.Dir.cwd().readFileAlloc(sys.io(), env.get("GH_LOG").?, a, .limited(4096));
    try testing.expectEqualStrings("args: pr create --title=-Fix \"login\" --body-file=-\n## Why\n\n- it `broke`; $HOME stays\n", gh_log);
}

test "script: with nothing to commit and a pull request already open, it pushes and links that one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!gitAvailable(a)) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(sys.io(), ".", a);
    const env = try scriptFixture(a, root, true);
    const work = try std.fs.path.join(a, &.{ root, "work" });

    const args = scriptArgs(.{ .title = "Fix" }, "origin", false);
    const r = try runIn(a, &[_][]const u8{ "/bin/sh", "-c", script } ++ args, work, &env);
    if (r.code != 0) std.debug.print("{s}\n", .{r.out});
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expectEqualStrings("https://github.com/o/r/pull/5", findUrl(r.out).?);
    try testing.expect(std.mem.indexOf(u8, r.out, "already open") != null);
    // Nothing was committed: the changes are still uncommitted.
    const st = try runIn(a, &.{ "git", "status", "--porcelain" }, work, &env);
    try testing.expectEqualStrings(" M tracked.txt\n?? new.txt\n", st.out);
    const pushed = try runIn(a, &.{ "git", "-C", "origin.git", "log", "--format=%s", "-1", "fix" }, root, &env);
    try testing.expectEqualStrings("First step\n", pushed.out);
    // gh was never asked to create one.
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(sys.io(), env.get("GH_LOG").?, .{}));
}

test "script: without the new files, only tracked changes are committed, and it says what was left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!gitAvailable(a)) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(sys.io(), ".", a);
    const env = try scriptFixture(a, root, false);
    const work = try std.fs.path.join(a, &.{ root, "work" });

    const args = scriptArgs(.{ .title = "Fix", .commit = "Change the tracked file" }, "origin", false);
    const r = try runIn(a, &[_][]const u8{ "/bin/sh", "-c", script } ++ args, work, &env);
    if (r.code != 0) std.debug.print("{s}\n", .{r.out});
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.indexOf(u8, r.out, "New files were left out, as you chose:\n  new.txt\n") != null);
    const files = try runIn(a, &.{ "git", "-C", "origin.git", "show", "--name-only", "--format=%s", "fix" }, root, &env);
    try testing.expectEqualStrings("Change the tracked file\n\ntracked.txt\n", files.out);
    const st = try runIn(a, &.{ "git", "status", "--porcelain" }, work, &env);
    try testing.expectEqualStrings("?? new.txt\n", st.out);
}

test "script: with only new files left out, nothing is committed and the push goes ahead" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!gitAvailable(a)) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(sys.io(), ".", a);
    const env = try scriptFixture(a, root, false);
    const work = try std.fs.path.join(a, &.{ root, "work" });
    _ = try runIn(a, &.{ "git", "checkout", "--quiet", "tracked.txt" }, work, &env);

    const args = scriptArgs(.{ .title = "Fix", .commit = "Nothing to see" }, "origin", false);
    const r = try runIn(a, &[_][]const u8{ "/bin/sh", "-c", script } ++ args, work, &env);
    if (r.code != 0) std.debug.print("{s}\n", .{r.out});
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.indexOf(u8, r.out, "Committing") == null);
    const pushed = try runIn(a, &.{ "git", "-C", "origin.git", "log", "--format=%s", "-1", "fix" }, root, &env);
    try testing.expectEqualStrings("First step\n", pushed.out);
}

test "script: a failed push stops before gh" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!gitAvailable(a)) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(sys.io(), ".", a);
    const env = try scriptFixture(a, root, false);
    const work = try std.fs.path.join(a, &.{ root, "work" });

    const args = scriptArgs(.{ .title = "Fix" }, "nowhere", false);
    const r = try runIn(a, &[_][]const u8{ "/bin/sh", "-c", script } ++ args, work, &env);
    try testing.expect(r.code != 0);
    try testing.expectEqual(@as(?[]const u8, null), findUrl(r.out));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(sys.io(), env.get("GH_LOG").?, .{}));
}
