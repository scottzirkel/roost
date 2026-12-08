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
//! A handoff saved for the pane's folder (`core/handoff.zig`) adds a choice
//! to the question when the project opens: start a new conversation from
//! it. With no conversation to resume, the question offers just that.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const detect = @import("agent_detect.zig");
const hook_msg = @import("hook_msg.zig");
const handoff = @import("handoff.zig");
const nvim = @import("nvim.zig");

/// How an Agent pane starts: fresh, resuming its session now, asking first,
/// or from the handoff now (Start Fresh from Handoff, when no agent runs in
/// the folder).
pub const Mode = enum { fresh, resume_now, ask, handoff };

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
    /// The agent takes its first message as its last argument and stays
    /// open after answering, which starting from a handoff needs.
    first_message: bool = false,
};

pub const rules = [_]Rule{
    // `--help`: "Continue the most recent conversation in the current
    // directory".
    // `--help`: "claude [options] [prompt]" starts an interactive session
    // with the prompt as its first message.
    .{ .names = &.{ "claude", "claude-code" }, .continue_last = "--continue", .by_id = "--resume", .first_message = true },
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
/// offer first, or from a handoff.
pub const Start = struct {
    session: []const u8 = "",
    mode: Mode = .fresh,
    /// The handoff saved for the pane's folder, offered by `.ask` and used
    /// by `.handoff`. Ignored for an agent without `Rule.first_message`.
    handoff: ?Handoff = null,

    pub const Handoff = struct {
        /// The handoff's file, read by the shell when the agent starts.
        path: []const u8,
        /// When it was saved and the time now, in seconds since 1970.
        saved: i64,
        now: i64,
    };

    /// A session queued by a reload or `roost reopen` resumes now; one saved
    /// in the layout is offered first; anything else starts fresh.
    pub fn of(queued: ?[]const u8, saved: []const u8) Start {
        if (queued) |q| return .{ .session = q, .mode = .resume_now };
        if (hook_msg.validSession(saved)) return .{ .session = saved, .mode = .ask };
        return .{};
    }

    /// Offer the folder's handoff in the question when the project opens:
    /// beside a session to resume, or alone. A resume a reload or `roost
    /// reopen` asked for goes ahead without one.
    pub fn offering(self: Start, h: Handoff) Start {
        return switch (self.mode) {
            .resume_now, .handoff => self,
            .fresh, .ask => .{ .session = self.session, .mode = .ask, .handoff = h },
        };
    }
};

/// Without a window to ask (`roost agent-stopped`), a resume that fails
/// sooner than this, in seconds, is taken to have found no conversation, so
/// the agent starts a new one instead. With a window, its hooks decide.
pub const resume_grace_s = 10;

/// The shell command for an Agent pane running `cmd`, started as `start`
/// says, or null when it doesn't fit in `buf`. An agent with no `Rule`
/// starts fresh. `start.session` must be a valid session id (letters,
/// digits, dashes).
///
/// When the agent ends with an error, the pane stays and asks whether to
/// start it again. WHY: a pane whose program ends closes, and the layout is
/// saved without it, so an agent that crashed, or an install that broke
/// under it, used to take its pane and its saved conversation with it. A
/// normal quit (exit code 0, or Ctrl+C's 130) still closes the pane. When
/// it stops, the pane runs `roost agent-stopped` (`roost_exe`, or nothing
/// when empty), which tells the window, so a reload doesn't wait on that
/// agent, and prints the conversation to pick back up: the one the hooks
/// reported last, else the one the pane started with.
///
/// A resume that fails before the agent's hooks ever reported found no
/// conversation (Claude says so and exits 1; its SessionStart hook runs
/// only once one loads), so a new one starts, unasked. One that fails after
/// they reported is a crash, and asks. Without hooks, or a window to hear
/// them, it's by time (`resume_grace_s`).
pub fn command(buf: []u8, cmd: []const u8, start: Start, roost_exe: []const u8) ?[:0]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeCommand(&w, cmd, start, roost_exe) catch return null;
    w.writeByte(0) catch return null;
    return buf[0 .. w.end - 1 :0];
}

fn writeCommand(w: *std.Io.Writer, cmd: []const u8, start: Start, roost_exe: []const u8) std.Io.Writer.Error!void {
    const rule = ruleFor(cmd);
    var args_buf: [128]u8 = undefined;
    const args: ?[]const u8 = if (start.session.len == 0 or rule == null)
        null
    else
        resumeArgs(&args_buf, rule.?, start.session) orelse return error.WriteFailed;
    const h: ?Start.Handoff = if (rule != null and rule.?.first_message) start.handoff else null;
    var age_buf: [32]u8 = undefined;
    const age = if (h) |x| handoff.age(&age_buf, x.saved, x.now) else "";

    // The shell outlives the agent now, so Ctrl+C meant for the agent must
    // not end it. A handler, not an ignore: an ignored signal stays ignored
    // in the agent too.
    try w.writeAll("trap : INT; roost_saved=");
    try nvim.shellQuote(w, start.session);
    try w.writeAll("; roost_try=0; ");
    // A resume notes that it's one, and when it started, for `keepGoing`.
    if (rule != null) try w.print("roost_resume() {{ roost_try=1; roost_t=$(date +%s); {s} \"$@\"; }}; ", .{cmd});

    switch (start.mode) {
        .fresh => try w.writeAll(cmd),
        .resume_now => if (args) |a| try w.print("roost_resume {s}", .{a}) else try w.writeAll(cmd),
        .handoff => if (h) |x| try fromHandoff(w, cmd, x) else try w.writeAll(cmd),
        .ask => if (args != null and h != null) {
            // Enter resumes, "h" starts from the handoff, "n" starts fresh.
            try w.print("printf '\\nResume your last conversation in this pane?\\n  Enter: resume it\\n  h: start a new one from the handoff saved {s}\\n  n: start a new one\\n> '; read -r roost_answer; " ++
                "case \"$roost_answer\" in [nN]*) roost_saved=; {s} ;; [hH]*) roost_saved=; ", .{ age, cmd });
            try fromHandoff(w, cmd, h.?);
            try w.print(" ;; *) roost_resume {s} ;; esac", .{args.?});
        } else if (args) |a| {
            // Enter resumes; "n" starts fresh.
            try w.print("printf '\\nResume your last conversation in this pane? [Y/n] '; read -r roost_answer; " ++
                "case \"$roost_answer\" in [nN]*) roost_saved=; {s} ;; *) roost_resume {s} ;; esac", .{ cmd, a });
        } else if (h) |x| {
            // Enter starts from the handoff; "n" starts fresh.
            try w.print("printf '\\nStart a new conversation from the handoff saved {s}? [Y/n] '; read -r roost_answer; " ++
                "case \"$roost_answer\" in [nN]*) {s} ;; *) ", .{ age, cmd });
            try fromHandoff(w, cmd, x);
            try w.writeAll(" ;; esac");
        } else try w.writeAll(cmd),
    }
    try keepGoing(w, cmd, rule, roost_exe);
}

/// Terminal modes an agent that crashed may have left on, switched off so
/// the question after it reads keys as typed: the kitty keyboard protocol,
/// xterm's modifyOtherKeys, bracketed paste and mouse reports. Then the
/// cursor shows and colors reset, and what the agent said it was doing
/// with program status (OSC 7501) is cleared: it no longer runs, so a
/// window that attaches later mustn't hear it's still working.
const tty_reset = "\\033[<u\\033[>4m\\033[?2004l\\033[?1000l\\033[?1002l\\033[?1003l\\033[?1006l\\033[?25h\\033[0m\\033]7501;state=clear\\033\\\\";

/// After the agent ends: while it ended with an error, ask whether to start
/// it again, picking its conversation back up, or a new one. Ctrl+D closes
/// the pane. `stty sane` undoes the raw mode a crashed agent leaves behind,
/// or Enter would never end the line. The window hears when it stops and
/// when it starts again (`roost agent-stopped`), and holds text for the
/// agent in between, which would otherwise answer the question.
fn keepGoing(w: *std.Io.Writer, cmd: []const u8, rule: ?*const Rule, roost_exe: []const u8) std.Io.Writer.Error!void {
    // `roost_heard`: 0 the window heard the agent's hooks since it started,
    // 3 it didn't, anything else no answer.
    try w.writeAll("; roost_code=$?; while [ \"$roost_code\" -ne 0 ] && [ \"$roost_code\" -ne 130 ]; do ");
    if (roost_exe.len > 0) {
        try w.writeAll("roost_s=$(");
        try nvim.shellQuote(w, roost_exe);
        try w.writeAll(" agent-stopped 2>/dev/null); roost_heard=$?; ");
    } else try w.writeAll("roost_s=; roost_heard=1; ");
    try w.writeAll("[ -n \"$roost_s\" ] || roost_s=$roost_saved; ");
    // A resume that never got going found nothing to resume: start a new
    // conversation, unasked.
    if (rule != null) {
        try w.print("if [ \"$roost_try\" = 1 ] && {{ [ \"$roost_heard\" -eq 3 ] || {{ [ \"$roost_heard\" -ne 0 ] && [ $(($(date +%s) - roost_t)) -lt {d} ]; }}; }}; then roost_try=0; ", .{resume_grace_s});
        try restarting(w, roost_exe);
        try w.print("{s}; roost_code=$?; continue; fi; roost_try=0; ", .{cmd});
    }
    try w.writeAll("stty sane 2>/dev/null; printf '" ++ tty_reset ++
        "\\nThe agent stopped (exit code %s).\\n  Enter: start it again");
    const r = rule orelse {
        try w.writeAll("\\n  Ctrl+D: close this pane\\n> ' \"$roost_code\"; read -r roost_answer || exit 0; ");
        try restarting(w, roost_exe);
        try w.print("{s}; roost_code=$?; done", .{cmd});
        return;
    };
    try w.writeAll(", picking its conversation back up\\n  n: start a new conversation\\n  Ctrl+D: close this pane\\n> ' \"$roost_code\"; " ++
        "read -r roost_answer || exit 0; ");
    try restarting(w, roost_exe);
    try w.print("case \"$roost_answer\" in [nN]*) roost_saved=; {s} ;; " ++
        "*) case \"$roost_s\" in '') {s} ;; ", .{ cmd, cmd });
    if (r.by_id.len > 0) {
        try w.print("{s}) roost_resume {s} ;; *) roost_resume {s} \"$roost_s\" ;; ", .{ last, r.continue_last, r.by_id });
    } else {
        try w.print("*) roost_resume {s} ;; ", .{r.continue_last});
    }
    try w.writeAll("esac ;; esac; roost_code=$?; done");
}

/// Tell the window the agent starts again, when there's a Roost to ask.
fn restarting(w: *std.Io.Writer, roost_exe: []const u8) std.Io.Writer.Error!void {
    if (roost_exe.len == 0) return;
    try nvim.shellQuote(w, roost_exe);
    try w.writeAll(" agent-stopped --restarting >/dev/null 2>&1; ");
}

/// `<cmd> "<first message>"`, where the shell reads the message from the
/// handoff's file as the agent starts: `handoff.intro`, a blank line, then
/// the handoff.
fn fromHandoff(w: *std.Io.Writer, cmd: []const u8, h: Start.Handoff) std.Io.Writer.Error!void {
    var intro_buf: [256]u8 = undefined;
    const intro = handoff.intro(&intro_buf, h.saved, h.now);
    try w.print("{s} \"$(printf '%s\\n\\n' ", .{cmd});
    try nvim.shellQuote(w, intro);
    try w.writeAll("; cat ");
    try nvim.shellQuote(w, h.path);
    try w.writeAll(")\"");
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
    const text = std.Io.Dir.cwd().readFileAlloc(sys.io(), path, arena, .limited(1024 * 1024)) catch return .{};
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

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "command: fresh, resume, or ask first" {
    var buf: [2048]u8 = undefined;
    const id = "0b5c2f8e-1234-4abc-9def-000000000001";
    const fresh = command(&buf, "claude", .{ .session = id }, "").?;
    try testing.expect(std.mem.startsWith(u8, fresh, "trap : INT; roost_saved='" ++ id ++ "'; roost_try=0; roost_resume() { "));
    try testing.expect(has(fresh, "; }; claude; roost_code=$?; while "));
    try testing.expect(has(command(&buf, "claude", .{ .session = id, .mode = .resume_now }, "").?, "; }; roost_resume --resume " ++ id ++ "; roost_code=$?"));
    const ask = command(&buf, "claude --model x", .{ .session = id, .mode = .ask }, "").?;
    try testing.expect(has(ask, "[Y/n]"));
    try testing.expect(has(ask, "{ roost_try=1; roost_t=$(date +%s); claude --model x \"$@\"; };"));
    try testing.expect(has(ask, "[nN]*) roost_saved=; claude --model x ;; *) roost_resume --resume " ++ id ++ " ;; esac; roost_code=$?"));
    // The shell stays, so it can ask once the agent ends.
    try testing.expect(!has(ask, "exec "));
    var tiny: [8]u8 = undefined;
    try testing.expectEqual(@as(?[:0]const u8, null), command(&tiny, "claude", .{ .session = id, .mode = .ask }, ""));
}

test "command: agents without hooks continue the last conversation" {
    var buf: [2048]u8 = undefined;
    const now: Start = .{ .session = last, .mode = .resume_now };
    try testing.expect(has(command(&buf, "claude", now, "").?, "}; roost_resume --continue; roost_code"));
    const codex = command(&buf, "codex -m o3", now, "").?;
    try testing.expect(has(codex, "}; roost_resume resume --last; roost_code"));
    try testing.expect(has(codex, "codex -m o3 \"$@\"; };"));
    try testing.expect(has(codex, "*) case \"$roost_s\" in '') codex -m o3 ;; *) roost_resume resume --last ;; esac"));
    try testing.expect(has(command(&buf, "/usr/bin/opencode", now, "").?, "}; roost_resume --continue; roost_code"));
    try testing.expect(has(command(&buf, "gemini", now, "").?, "}; roost_resume --resume latest; roost_code"));
    try testing.expect(has(command(&buf, "amp", now, "").?, "}; roost_resume threads continue --last; roost_code"));
    try testing.expect(has(command(&buf, "crush", .{ .session = last, .mode = .ask }, "").?, "*) roost_resume --continue ;; esac; roost_code"));
    // A stray id for an agent that can't take one: still its last one.
    try testing.expect(has(command(&buf, "qwen", .{ .session = "abc-1", .mode = .resume_now }, "").?, "}; roost_resume --continue; roost_code"));
    // An agent with no rule just starts, and starts again.
    const aider = command(&buf, "aider", now, "").?;
    try testing.expect(has(aider, "; aider; roost_code=$?; while "));
    try testing.expect(has(aider, "read -r roost_answer || exit 0; aider; roost_code=$?; done"));
    try testing.expect(!has(aider, "roost_resume"));
}

test "command: asks the window which conversation to pick back up" {
    var buf: [2048]u8 = undefined;
    const cmd = command(&buf, "claude", .{}, "/opt/it's/roost").?;
    try testing.expect(has(cmd, "roost_s=$('/opt/it'\\''s/roost' agent-stopped 2>/dev/null); roost_heard=$?; [ -n \"$roost_s\" ] || roost_s=$roost_saved;"));
    try testing.expect(has(cmd, "read -r roost_answer || exit 0; '/opt/it'\\''s/roost' agent-stopped --restarting >/dev/null 2>&1; case "));
    try testing.expect(has(cmd, "last) roost_resume --continue ;; *) roost_resume --resume \"$roost_s\" ;; esac"));
    try testing.expect(!has(command(&buf, "claude", .{}, "").?, "--restarting"));
    try testing.expect(has(command(&buf, "claude", .{}, "").?, "do roost_s=; roost_heard=1; [ -n"));
}

test "command: an agent that stops with an error keeps the pane" {
    // A fake `claude` that prints its args, then exits with the next code
    // in `codes` (0 once they run out). A fake `roost` that names the
    // conversation the window would.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const scripts = .{
        .{ "claude", "#!/bin/sh\nfor a in \"$@\"; do printf '[%s]' \"$a\"; done; echo\nd=$(dirname \"$0\"); code=$(head -n 1 \"$d/codes\"); " ++
            "tail -n +2 \"$d/codes\" > \"$d/codes.next\"; mv \"$d/codes.next\" \"$d/codes\"; exit \"${code:-0}\"\n" },
        // Exits as `heard` says: 0 the window heard the agent's hooks, 3 it
        // didn't.
        .{ "roost", "#!/bin/sh\nd=$(dirname \"$0\")\nif [ \"$2\" = --restarting ]; then echo restarting >> \"$d/told\"; exit 0; fi\n" ++
            "echo def-456\nexit \"$(cat \"$d/heard\" 2>/dev/null || echo 0)\"\n" },
    };
    inline for (scripts) |s| {
        try tmp.dir.writeFile(sys.io(), .{ .sub_path = s[0], .data = s[1] });
        const f = try tmp.dir.openFile(sys.io(), s[0], .{});
        defer f.close(sys.io());
        try f.setPermissions(sys.io(), .fromMode(0o755));
    }
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const path = try std.fmt.allocPrint(testing.allocator, "{s}:/usr/bin:/bin", .{dir});
    defer testing.allocator.free(path);
    try env.put("PATH", path);
    const roost = try std.fs.path.join(testing.allocator, &.{ dir, "roost" });
    defer testing.allocator.free(roost);

    const Case = struct { start: Start, exe: []const u8 = "", heard: []const u8 = "0", codes: []const u8, input: []const u8, out: []const u8, told: usize = 0 };
    const stopped = "The agent stopped (exit code 3).";
    const cases = [_]Case{
        // A normal quit closes the pane, as does Ctrl+C's 130.
        .{ .start = .{}, .codes = "0\n", .input = "\n", .out = "\n" },
        .{ .start = .{}, .codes = "130\n", .input = "\n", .out = "\n" },
        // Stopped: Enter starts it again, resuming what it had.
        .{ .start = .{ .session = "abc-123" }, .codes = "3\n0\n", .input = "\n", .out = "> [--resume][abc-123]\n" },
        // The window's answer wins, and it hears the agent start again.
        .{ .start = .{ .session = "abc-123" }, .exe = roost, .codes = "3\n0\n", .input = "\n", .out = "> [--resume][def-456]\n", .told = 1 },
        // "n" starts a new conversation; Ctrl+D closes the pane.
        .{ .start = .{ .session = "abc-123" }, .codes = "3\n0\n", .input = "n\n", .out = "> \n" },
        .{ .start = .{ .session = "abc-123" }, .codes = "3\n", .input = "", .out = "> " },
        // Nothing to resume: start it again, fresh. It asks again while it
        // keeps failing.
        .{ .start = .{}, .codes = "3\n3\n0\n", .input = "\n\n", .out = "> \n" },
        // A resume the window heard nothing from found no conversation: a
        // new one starts, unasked.
        .{ .start = .{ .session = "abc-123", .mode = .resume_now }, .exe = roost, .heard = "3", .codes = "1\n0\n", .input = "", .out = "[--resume][abc-123]\n\n", .told = 1 },
        // One the window heard from crashed, however soon: it asks.
        .{ .start = .{ .session = "abc-123", .mode = .resume_now }, .exe = roost, .codes = "3\n0\n", .input = "\n", .out = "> [--resume][def-456]\n", .told = 1 },
        // A broken agent: the resume and the new conversation both fail,
        // then it asks.
        .{ .start = .{ .session = "abc-123", .mode = .resume_now }, .exe = roost, .heard = "3", .codes = "1\n3\n", .input = "", .out = "> ", .told = 1 },
        // Without a window, a resume that fails at once starts a new
        // conversation, unasked.
        .{ .start = .{ .session = "abc-123", .mode = .resume_now }, .codes = "1\n0\n", .input = "", .out = "[--resume][abc-123]\n\n" },
        // Ctrl+C always means quit.
        .{ .start = .{ .session = "abc-123", .mode = .resume_now }, .exe = roost, .heard = "3", .codes = "130\n0\n", .input = "", .out = "[--resume][abc-123]\n" },
    };
    for (cases) |c| {
        try tmp.dir.writeFile(sys.io(), .{ .sub_path = "codes", .data = c.codes });
        try tmp.dir.writeFile(sys.io(), .{ .sub_path = "heard", .data = c.heard });
        var buf: [4096]u8 = undefined;
        const cmd = command(&buf, "claude", c.start, c.exe).?;
        const out = try shOutput(&env, cmd, c.input, 8192);
        defer testing.allocator.free(out);
        errdefer std.debug.print("codes {s}input {s}got: {s}\n", .{ c.codes, c.input, out });
        try testing.expect(std.mem.endsWith(u8, out, c.out));
        const asks = std.mem.count(u8, out, stopped);
        const want: usize = std.mem.count(u8, c.codes, "3\n");
        try testing.expectEqual(want, asks);
        var told_buf: [64]u8 = undefined;
        const told = tmp.dir.readFile(sys.io(), "told", &told_buf) catch "";
        try testing.expectEqual(c.told, std.mem.count(u8, told, "restarting"));
        tmp.dir.deleteFile(sys.io(), "told") catch {};
    }
}

test "ruleFor: by the program's name" {
    try testing.expectEqualStrings("--resume", ruleFor("claude --model x").?.by_id);
    try testing.expectEqualStrings("--continue", ruleFor("/opt/bin/Claude-Code").?.continue_last);
    try testing.expectEqualStrings("resume --last", ruleFor("codex").?.continue_last);
    try testing.expectEqual(@as(?*const Rule, null), ruleFor("aider"));
    try testing.expectEqual(@as(?*const Rule, null), ruleFor(""));
}

test "Start.offering: asks about the handoff unless a resume was asked for" {
    const h: Start.Handoff = .{ .path = "/h.md", .saved = 0, .now = 0 };
    try testing.expectEqual(Mode.ask, Start.of(null, "").offering(h).mode);
    try testing.expectEqualStrings("abc", Start.of(null, "abc").offering(h).session);
    try testing.expectEqual(Mode.resume_now, Start.of("abc", "").offering(h).mode);
    try testing.expectEqual(@as(?Start.Handoff, null), Start.of("abc", "").offering(h).handoff);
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
    const long: [2000]u8 = @splat('x');
    q.set(&long);
    try testing.expectEqual(@as(?[]const u8, null), q.next());
}

test "command: the question runs in a real shell" {
    // Answer "n", then "" (Enter), against a fake `claude` that prints its
    // args, first on PATH.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "claude", .data = "#!/bin/sh\necho claude \"$@\"\n" });
    {
        const f = try tmp.dir.openFile(sys.io(), "claude", .{});
        defer f.close(sys.io());
        try f.setPermissions(sys.io(), .fromMode(0o755));
    }
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const path = try std.fmt.allocPrint(testing.allocator, "{s}:/usr/bin:/bin", .{dir});
    defer testing.allocator.free(path);
    try env.put("PATH", path);

    var buf: [2048]u8 = undefined;
    const cmd = command(&buf, "claude", .{ .session = "abc-123", .mode = .ask }, "").?;
    inline for (.{ .{ "n\n", "claude\n" }, .{ "\n", "claude --resume abc-123\n" } }) |c| {
        const out = try shOutput(&env, cmd, c[0], 4096);
        defer testing.allocator.free(out);
        try testing.expect(std.mem.endsWith(u8, out, c[1]));
    }
}

/// What `sh -c cmd` prints given `input`, run with `env`. Owned by the
/// testing allocator.
fn shOutput(env: *const std.process.Environ.Map, cmd: []const u8, input: []const u8, max: usize) ![]u8 {
    const io = sys.io();
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
    });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, input);
    child.stdin.?.close(io);
    child.stdin = null;
    var buf: [1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buf);
    const out = try reader.interface.allocRemaining(testing.allocator, .limited(max));
    _ = try child.wait(io);
    return out;
}

test "command: a handoff adds a choice, or is the only one" {
    var buf: [2048]u8 = undefined;
    const id = "0b5c2f8e-1234-4abc-9def-000000000001";
    const h: Start.Handoff = .{ .path = "/s/roost/handoffs/app-1.md", .saved = 0, .now = 3 * 3600 };
    const both = command(&buf, "claude", Start.of(null, id).offering(h), "").?;
    try testing.expect(has(both, "h: start a new one from the handoff saved 3 hours ago"));
    try testing.expect(has(both, "[hH]*) roost_saved=; claude \"$(printf '%s\\n\\n' 'This is a handoff"));
    try testing.expect(has(both, "; cat '/s/roost/handoffs/app-1.md')\" ;; *) roost_resume --resume " ++ id ++ " ;; esac; roost_code"));
    const only = command(&buf, "claude", Start.of(null, "").offering(h), "").?;
    try testing.expect(has(only, "}; printf '\\nStart a new conversation from the handoff saved 3 hours ago? [Y/n] '"));
    try testing.expect(!has(only, "--resume " ++ id));
    const now = command(&buf, "claude --model x", .{ .mode = .handoff, .handoff = h }, "").?;
    try testing.expect(has(now, "}; claude --model x \"$(printf"));
    // A reload's resume goes ahead without asking.
    const queued = command(&buf, "claude", Start.of(id, "").offering(h), "").?;
    try testing.expect(has(queued, "}; roost_resume --resume " ++ id ++ "; roost_code"));
    try testing.expect(!has(queued, "handoff"));
    // An agent that can't take a first message never sees it.
    try testing.expect(has(command(&buf, "codex", Start.of(null, "").offering(h), "").?, "}; codex; roost_code"));
    try testing.expect(!has(command(&buf, "codex", Start.of(null, last).offering(h), "").?, "handoff"));
    // A path with a quote stays one word.
    const odd = command(&buf, "claude", .{ .mode = .handoff, .handoff = .{ .path = "/s/it's.md", .saved = 0, .now = 0 } }, "").?;
    try testing.expect(has(odd, "cat '/s/it'\\''s.md'"));
}

test "command: the handoff choice runs in a real shell" {
    // A fake `claude` that prints its args, first on PATH, and a handoff.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "claude", .data = "#!/bin/sh\nfor a in \"$@\"; do printf '[%s]' \"$a\"; done; echo\n" });
    {
        const f = try tmp.dir.openFile(sys.io(), "claude", .{});
        defer f.close(sys.io());
        try f.setPermissions(sys.io(), .fromMode(0o755));
    }
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "it's handoff.md", .data = "## Next\n- ship \"it\" $HOME `x`\n" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const path = try std.fmt.allocPrint(testing.allocator, "{s}:/usr/bin:/bin", .{dir});
    defer testing.allocator.free(path);
    try env.put("PATH", path);
    const file = try std.fs.path.join(testing.allocator, &.{ dir, "it's handoff.md" });
    defer testing.allocator.free(file);

    var buf: [2048]u8 = undefined;
    const h: Start.Handoff = .{ .path = file, .saved = 1796438160, .now = 1796438160 + 120 };
    const cmd = command(&buf, "claude", Start.of(null, "abc-123").offering(h), "").?;
    var intro_buf: [256]u8 = undefined;
    const intro = handoff.intro(&intro_buf, h.saved, h.now);
    const from = try std.fmt.allocPrint(testing.allocator, "[{s}\n\n## Next\n- ship \"it\" $HOME `x`]\n", .{intro});
    defer testing.allocator.free(from);
    inline for (.{ .{ "h\n", from }, .{ "\n", "[--resume][abc-123]\n" }, .{ "n\n", "\n" } }) |c| {
        const out = try shOutput(&env, cmd, c[0], 8192);
        defer testing.allocator.free(out);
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
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "c.json", .data = "{\"windows\":[{\"project\":\"/p\"}]}" });
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "bad.json", .data = "nope" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &buf);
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
