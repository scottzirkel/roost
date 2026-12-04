//! Picking an Agent pane's conversation back up, and the windows `roost close
//! --all` closed, for `roost reopen`.
//!
//! An Agent pane's conversation is saved in the project's layout file, so it
//! survives a quit or a crash. Claude's hooks report its session id as soon
//! as it starts. Other agents have no hooks, so once one starts working the
//! pane saves `last` instead: the agent's own flag for "continue the last
//! conversation in this folder" picks it up (`rules`). How the pane comes
//! back depends on why it's starting:
//!   - a reload, or `roost reopen`: resume straight away, as the user just
//!     asked for the windows back;
//!   - opening the project: ask in the pane first, since an old conversation
//!     isn't always wanted;
//!   - no saved session: start fresh.
//! Either way `<agent> <resume flags> || <agent>` starts fresh when the agent
//! can't find the conversation.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const detect = @import("agent_detect.zig");
const hook_msg = @import("hook_msg.zig");

/// How an Agent pane with a saved session starts.
pub const Mode = enum { fresh, resume_now, ask };

/// The session saved for an agent whose hooks don't name one: continue the
/// last conversation in the pane's folder. Never a Claude session id, which
/// is a UUID.
pub const last = "last";

/// How one agent CLI picks a conversation back up. Each flag must stay
/// inside the folder the agent starts in, so a pane never picks up another
/// project's conversation. The flags were checked in 2026-12, without
/// running the agents; each comment below says how its folder scope was
/// confirmed. Recheck when adding an agent or after a big update.
pub const Rule = struct {
    /// The program names it's for.
    names: []const []const u8,
    /// Arguments that continue the last conversation in this folder.
    continue_last: []const u8,
    /// The flag that resumes a session by its id, or "" when the agent has
    /// no hooks to name one.
    by_id: []const u8 = "",
};

pub const rules = [_]Rule{
    // `--help`: "Continue the most recent conversation in the current
    // directory".
    .{ .names = &.{ "claude", "claude-code" }, .continue_last = "--continue", .by_id = "--resume" },
    // `resume --help`: sessions are filtered by folder unless `--all`.
    .{ .names = &.{"codex"}, .continue_last = "resume --last" },
    // Source (2.4.4): lists the newest session whose `directory` is this
    // folder, and opens a new one when there's none.
    .{ .names = &.{"opencode"}, .continue_last = "--continue" },
    // `--help`: sessions are listed "for the current project".
    .{ .names = &.{"gemini"}, .continue_last = "--resume latest" },
    // `--help`: "the most recent session for the current project".
    .{ .names = &.{"qwen"}, .continue_last = "--continue" },
    // Source (0.105): the newest session in its database, which lives in
    // `.crush` in this folder. A user who sets an absolute `data_directory`
    // shares one database between folders, and loses the scope.
    .{ .names = &.{"crush"}, .continue_last = "--continue" },
    // Source: chats live under the md5 of this folder's path, and only
    // that folder's are searched. Exits with an error when there's none.
    .{ .names = &.{"cursor-agent"}, .continue_last = "--continue" },
    // `--help`: "the last thread in this checkout".
    .{ .names = &.{"amp"}, .continue_last = "threads continue --last" },
};

/// The rule for an agent command, by its program's name, or null for an
/// agent Roost can't resume.
pub fn ruleFor(cmd: []const u8) ?*const Rule {
    const name = detect.commandName(cmd);
    for (&rules) |*r| {
        for (r.names) |n| if (std.ascii.eqlIgnoreCase(name, n)) return r;
    }
    return null;
}

/// How an Agent pane starts: fresh, or with a session to resume now or to
/// offer first.
pub const Start = struct {
    session: []const u8 = "",
    mode: Mode = .fresh,

    /// A session queued by a reload or `roost reopen` resumes now; one saved
    /// in the layout is offered first; anything else starts fresh.
    pub fn of(queued: ?[]const u8, saved: []const u8) Start {
        if (queued) |q| return .{ .session = q, .mode = .resume_now };
        if (hook_msg.validSession(saved)) return .{ .session = saved, .mode = .ask };
        return .{};
    }
};

/// The shell command for an Agent pane running `cmd`, started as `start`
/// says, or null when it doesn't fit in `buf`. An agent with no `Rule`
/// starts fresh. `start.session` must be a valid session id (letters,
/// digits, dashes), which is safe in the shell as is.
pub fn command(buf: []u8, cmd: []const u8, start: Start) ?[:0]const u8 {
    const rule = ruleFor(cmd);
    if (start.mode == .fresh or start.session.len == 0 or rule == null)
        return std.fmt.bufPrintZ(buf, "{s}", .{cmd}) catch null;
    var args_buf: [128]u8 = undefined;
    const args = resumeArgs(&args_buf, rule.?, start.session) orelse return null;
    return switch (start.mode) {
        .fresh => unreachable,
        .resume_now => std.fmt.bufPrintZ(buf, "{s} {s} || {s}", .{ cmd, args, cmd }) catch null,
        // Enter resumes; "n" starts fresh. `exec` so the agent is the pane's
        // process either way, as it is without the question.
        .ask => std.fmt.bufPrintZ(
            buf,
            "printf '\\nResume your last conversation in this pane? [Y/n] '; read -r roost_answer; " ++
                "case \"$roost_answer\" in [nN]*) exec {s} ;; esac; {s} {s} || exec {s}",
            .{ cmd, cmd, args, cmd },
        ) catch null,
    };
}

/// The arguments that pick `session` back up: by its id when the agent
/// takes one, else its continue-the-last flag.
fn resumeArgs(buf: []u8, rule: *const Rule, session: []const u8) ?[]const u8 {
    if (rule.by_id.len == 0 or std.mem.eql(u8, session, last)) return rule.continue_last;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ rule.by_id, session }) catch null;
}

/// Sessions queued for the Agent panes about to be built: one per pane in
/// tree order, comma-separated, with an empty entry for a pane that had
/// none. A reload hands them to the new process in `ROOST_RESUME_SESSIONS`,
/// and `roost reopen` reads them from the saved layout. Each Agent pane
/// built takes the next. Cleared once the startup tree is built, so later
/// panes start fresh.
pub const Queue = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    pos: usize = 0,
    active: bool = false,

    /// Queue `list`. Ignored when it doesn't fit, which only loses the
    /// resume.
    pub fn set(self: *Queue, list: []const u8) void {
        if (list.len > self.buf.len) return;
        @memcpy(self.buf[0..list.len], list);
        self.* = .{ .buf = self.buf, .len = list.len, .active = true };
    }

    pub fn clear(self: *Queue) void {
        self.active = false;
    }

    /// The next pane's session, or null when it has none.
    pub fn next(self: *Queue) ?[]const u8 {
        if (!self.active) return null;
        const rest = self.buf[self.pos..self.len];
        const comma = std.mem.indexOfScalar(u8, rest, ',');
        const id = if (comma) |i| rest[0..i] else rest;
        if (comma) |i| self.pos += i + 1 else self.active = false;
        return if (hook_msg.validSession(id)) id else null;
    }
};

/// The windows `roost close --all` closed, in the order `roost status --all`
/// listed them.
pub const Closed = struct {
    windows: []const Window = &.{},

    pub const Window = struct {
        project: []const u8,
        /// Where the window was, for the desktop to put it back: a Hyprland
        /// workspace spec ("3", "name:notes"), or "" when unknown.
        workspace: []const u8 = "",
    };

    pub fn write(self: Closed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(self, .{}, w);
        try w.writeByte('\n');
    }

    /// Parse the file's text. Allocations live in `arena`. Also reads the
    /// first format, a bare `projects` list.
    pub fn parse(arena: Allocator, text: []const u8) !Closed {
        const File = struct {
            windows: []const Window = &.{},
            projects: []const []const u8 = &.{},
        };
        const f = try std.json.parseFromSliceLeaky(File, arena, text, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        if (f.windows.len > 0 or f.projects.len == 0) return .{ .windows = f.windows };
        const list = try arena.alloc(Window, f.projects.len);
        for (f.projects, list) |p, *w| w.* = .{ .project = p };
        return .{ .windows = list };
    }
};

/// The saved list at `path`, or an empty one when there's none or it can't
/// be read. Allocations live in `arena`.
pub fn loadClosed(arena: Allocator, path: []const u8) Closed {
    const text = std.fs.cwd().readFileAlloc(arena, path, 1024 * 1024) catch return .{};
    return Closed.parse(arena, text) catch .{};
}

/// Where `Closed` is kept: `$XDG_STATE_HOME/roost/closed-windows.json`, else
/// under `~/.local/state`. In state, not runtime, so it survives a reboot.
pub fn closedPath(arena: Allocator, state_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (state_home) |s| if (s.len > 0) return std.fs.path.join(arena, &.{ s, "roost", "closed-windows.json" }) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    return std.fs.path.join(arena, &.{ h, ".local", "state", "roost", "closed-windows.json" }) catch null;
}

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/core/resume.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "command: fresh, resume, or ask first" {
    var buf: [512]u8 = undefined;
    const id = "0b5c2f8e-1234-4abc-9def-000000000001";
    try testing.expectEqualStrings("claude", command(&buf, "claude", .{ .session = id }).?);
    try testing.expectEqualStrings("claude --resume " ++ id ++ " || claude", command(&buf, "claude", .{ .session = id, .mode = .resume_now }).?);
    const ask = command(&buf, "claude --model x", .{ .session = id, .mode = .ask }).?;
    try testing.expect(std.mem.indexOf(u8, ask, "[Y/n]") != null);
    try testing.expect(std.mem.indexOf(u8, ask, "[nN]*) exec claude --model x ;;") != null);
    try testing.expect(std.mem.endsWith(u8, ask, "claude --model x --resume " ++ id ++ " || exec claude --model x"));
    var tiny: [8]u8 = undefined;
    try testing.expectEqual(@as(?[:0]const u8, null), command(&tiny, "claude", .{ .session = id, .mode = .ask }));
}

test "command: agents without hooks continue the last conversation" {
    var buf: [512]u8 = undefined;
    const now: Start = .{ .session = last, .mode = .resume_now };
    try testing.expectEqualStrings("claude --continue || claude", command(&buf, "claude", now).?);
    try testing.expectEqualStrings("codex -m o3 resume --last || codex -m o3", command(&buf, "codex -m o3", now).?);
    try testing.expectEqualStrings("/usr/bin/opencode --continue || /usr/bin/opencode", command(&buf, "/usr/bin/opencode", now).?);
    try testing.expectEqualStrings("gemini --resume latest || gemini", command(&buf, "gemini", now).?);
    try testing.expectEqualStrings("amp threads continue --last || amp", command(&buf, "amp", now).?);
    try testing.expect(std.mem.endsWith(u8, command(&buf, "crush", .{ .session = last, .mode = .ask }).?, "crush --continue || exec crush"));
    // A stray id for an agent that can't take one: still its last one.
    try testing.expectEqualStrings("qwen --continue || qwen", command(&buf, "qwen", .{ .session = "abc-1", .mode = .resume_now }).?);
    // An agent with no rule just starts.
    try testing.expectEqualStrings("aider", command(&buf, "aider", now).?);
}

test "ruleFor: by the program's name" {
    try testing.expectEqualStrings("--resume", ruleFor("claude --model x").?.by_id);
    try testing.expectEqualStrings("--continue", ruleFor("/opt/bin/Claude-Code").?.continue_last);
    try testing.expectEqualStrings("resume --last", ruleFor("codex").?.continue_last);
    try testing.expectEqual(@as(?*const Rule, null), ruleFor("aider"));
    try testing.expectEqual(@as(?*const Rule, null), ruleFor(""));
}

test "Start.of: queued resumes now, saved asks, else fresh" {
    try testing.expectEqual(Mode.resume_now, Start.of("abc", "").mode);
    try testing.expectEqualStrings("abc", Start.of("abc", "xyz").session);
    try testing.expectEqual(Mode.ask, Start.of(null, last).mode);
    try testing.expectEqual(Mode.fresh, Start.of(null, "").mode);
    try testing.expectEqual(Mode.fresh, Start.of(null, "not an id").mode);
}

test "Queue: one session per Agent pane, then nothing" {
    var q: Queue = .{};
    try testing.expectEqual(@as(?[]const u8, null), q.next());
    q.set("abc-1,,last,bad id");
    try testing.expectEqualStrings("abc-1", q.next().?);
    try testing.expectEqual(@as(?[]const u8, null), q.next());
    try testing.expectEqualStrings("last", q.next().?);
    try testing.expectEqual(@as(?[]const u8, null), q.next());
    try testing.expectEqual(@as(?[]const u8, null), q.next());
    q.set("s-2");
    q.clear();
    try testing.expectEqual(@as(?[]const u8, null), q.next());
    q.set("x" ** 2000);
    try testing.expectEqual(@as(?[]const u8, null), q.next());
}

test "command: the question runs in a real shell" {
    // Answer "n", then "" (Enter), against a fake `claude` that prints its
    // args, first on PATH.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "claude", .data = "#!/bin/sh\necho claude \"$@\"\n" });
    {
        const f = try tmp.dir.openFile("claude", .{});
        defer f.close();
        try f.chmod(0o755);
    }
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buf);
    var env = std.process.EnvMap.init(testing.allocator);
    defer env.deinit();
    const path = try std.fmt.allocPrint(testing.allocator, "{s}:/usr/bin:/bin", .{dir});
    defer testing.allocator.free(path);
    try env.put("PATH", path);

    var buf: [512]u8 = undefined;
    const cmd = command(&buf, "claude", .{ .session = "abc-123", .mode = .ask }).?;
    inline for (.{ .{ "n\n", "claude\n" }, .{ "\n", "claude --resume abc-123\n" } }) |c| {
        var child = std.process.Child.init(&.{ "/bin/sh", "-c", cmd }, testing.allocator);
        child.env_map = &env;
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Pipe;
        try child.spawn();
        try child.stdin.?.writeAll(c[0]);
        child.stdin.?.close();
        child.stdin = null;
        const out = try child.stdout.?.readToEndAlloc(testing.allocator, 4096);
        defer testing.allocator.free(out);
        _ = try child.wait();
        try testing.expect(std.mem.endsWith(u8, out, c[1]));
    }
}

test "closed: round-trips, reads the first format, and tolerates newer fields" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try (Closed{ .windows = &.{ .{ .project = "/home/me/app", .workspace = "3" }, .{ .project = "/home/me/my \"site\"" } } }).write(&w);
    const back = try Closed.parse(a, w.buffered());
    try testing.expectEqual(@as(usize, 2), back.windows.len);
    try testing.expectEqualStrings("3", back.windows[0].workspace);
    try testing.expectEqualStrings("/home/me/my \"site\"", back.windows[1].project);
    try testing.expectEqualStrings("", back.windows[1].workspace);
    const first = try Closed.parse(a, "{\"projects\":[\"/p\",\"/q\"]}");
    try testing.expectEqualStrings("/q", first.windows[1].project);
    const newer = try Closed.parse(a, "{\"windows\":[{\"project\":\"/p\",\"monitor\":\"DP-1\"}],\"version\":2}");
    try testing.expectEqualStrings("/p", newer.windows[0].project);
    try testing.expectEqual(@as(usize, 0), (try Closed.parse(a, "{}")).windows.len);
}

test "loadClosed: the file's windows, or none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(.{ .sub_path = "c.json", .data = "{\"windows\":[{\"project\":\"/p\"}]}" });
    try tmp.dir.writeFile(.{ .sub_path = "bad.json", .data = "nope" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    try testing.expectEqual(@as(usize, 1), loadClosed(a, try std.fs.path.join(a, &.{ dir, "c.json" })).windows.len);
    try testing.expectEqual(@as(usize, 0), loadClosed(a, try std.fs.path.join(a, &.{ dir, "bad.json" })).windows.len);
    try testing.expectEqual(@as(usize, 0), loadClosed(a, try std.fs.path.join(a, &.{ dir, "none.json" })).windows.len);
}

test "closedPath: XDG_STATE_HOME, else ~/.local/state" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/s/roost/closed-windows.json", closedPath(a, "/s", "/h").?);
    try testing.expectEqualStrings("/h/.local/state/roost/closed-windows.json", closedPath(a, "", "/h").?);
    try testing.expectEqual(@as(?[]const u8, null), closedPath(a, null, null));
}
