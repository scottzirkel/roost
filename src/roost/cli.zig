//! `roost <command>`: ask running Roost windows about themselves, from a
//! terminal, an agent's pane, or a desktop bar. A command never opens a window.
//!
//!     roost status                 this pane's window (via ROOST_SOCK)
//!     roost status --all           every running window, and those whose
//!                                  panes run on without one
//!     roost status --json          one line of JSON instead of text
//!     roost status --all --watch   JSON now and on every change, for a bar
//!     roost scratch read           print this window's Scratchpad
//!     roost scratch append [text]  add to it: the text, or stdin
//!     roost scratch replace [text] swap all of it for new text
//!     roost scratch clear          empty it
//!     roost handoff save           keep a handoff (stdin) to start fresh from
//!     roost pr                     ask the agent to draft a pull request, to confirm
//!     roost pr draft --title ...   show the user a drafted pull request (body: stdin)
//!     roost output <pane|action>   the end of a pane's screen or an action's output
//!     roost run                    list this window's wired actions
//!     roost run <action> [--wait]  run one, and with --wait report how it went
//!     roost open <file>[:line[:col]] show a file in the Editor pane
//!     roost shell "<command>" [--wait] run a command in the Shell pane
//!     roost send <to> "<message>"  message another agent, here or in another window
//!     roost close --all            close every window, saving them for reopen
//!     roost reopen                 bring back the windows close --all closed,
//!                                  and those whose panes run on without one
//!     roost reload [--all]         restart into the latest build, once free
//!
//! It's the same binary that runs the window: `main` offers its argv here
//! first, and starts the window only when the first word isn't a command.
//! Ghostty reads the window's argv as config, and its flags start with `-` or
//! `+`, so a bare command word can't be mistaken for one.
//!
//! Each window answers on its own socket (see `core/control.zig`). This file
//! only finds the sockets, asks, and prints; it uses nothing but std.

const std = @import("std");
const sys = @import("core/sys.zig");
const posix = @import("core/posix.zig");
const control = @import("core/control.zig");
const agent_msg = @import("core/agent_msg.zig");
const resume_core = @import("core/resume.zig");
const kept_windows = @import("core/kept_windows.zig");
const hook_msg = @import("core/hook_msg.zig");
const handoff = @import("core/handoff.zig");
const pull_request = @import("core/pull_request.zig");
const hypr = @import("hypr.zig");

const scratch_usage =
    \\usage: roost scratch read
    \\       roost scratch append [text...]
    \\       roost scratch replace [text...]
    \\       roost scratch clear
    \\
    \\Reads or changes the Scratchpad of the Roost window this pane is in.
    \\
    \\  read     print the Scratchpad's Markdown
    \\  append   add Markdown to the end, as a new paragraph: the arguments,
    \\           or stdin when there are none. What's there stays as it is.
    \\  replace  swap the whole Scratchpad for new Markdown, given the same way
    \\  clear    empty the Scratchpad
    \\
    \\One Ctrl+Z in the Scratchpad undoes an append, a replace or a clear.
    \\A replace or clear also saves the old notes to a backup file first,
    \\and says where, so they survive a reload.
    \\
;

const handoff_usage =
    \\usage: roost handoff save < handoff.md
    \\
    \\Keeps the handoff on stdin for the folder this pane runs in (the
    \\project's, or its worktree's), replacing the last one. A handoff says
    \\where the work stands, what to read first and the next steps.
    \\
    \\The window then offers to start a new conversation from it: pick
    \\Start Fresh from Handoff in the action menu or palette (Ctrl+Shift+P),
    \\or press h when the project next opens and asks to resume. The
    \\agent's first message is the handoff, after a line saying when it was
    \\saved and to check it against the code. Needs Claude Code.
    \\
;

const pr_usage =
    \\usage: roost pr
    \\       roost pr draft --title "<title>" [--commit "<message>"] [--body "<body>"]
    \\
    \\Opens a pull request for the branch of the folder this pane runs in (the
    \\project's, or its worktree's), like Ctrl+Shift+O in the window.
    \\
    \\  (none)    ask the agent running in this folder to draft the pull
    \\            request. With no agent there, the window shows a draft made
    \\            from the branch's commits.
    \\  draft     show the user a pull request drafted here. The body is
    \\            --body, or stdin. --commit is the message for committing what
    \\            isn't committed yet; without it, the title is used.
    \\
    \\Nothing is committed or pushed until the user confirms the draft in the
    \\window. Then Roost commits everything (git add --all), pushes the branch
    \\and opens the pull request with gh. Its output shows like a wired
    \\action's, with the pull request's link.
    \\
;

const output_usage =
    \\usage: roost output <pane or action> [-n LINES]
    \\
    \\Prints the end of a pane's screen, or of a wired action's output, from
    \\the Roost window this pane is in.
    \\
    \\  <pane>    agent, shell, git, editor or files: the first of that kind.
    \\            Or a pane's number, counted like Alt+1...9.
    \\  <action>  a wired action's label, such as "Run tests": its latest run
    \\  -n LINES  how many lines from the end (default 50)
    \\
;

const run_usage =
    \\usage: roost run                     list the window's wired actions
    \\       roost run <action> [--wait]   run one, by its label
    \\
    \\Runs one of the wired actions of the Roost window this pane is in, such
    \\as "Run tests". It never runs anything that isn't an action.
    \\
    \\  --wait  wait for it to finish, print its output, and exit with its
    \\          exit code. The output comes here instead of going where the
    \\          action's routes send it.
    \\
    \\Without --wait, it starts the action and returns at once, and the output
    \\goes where the action's routes send it.
    \\
;

const open_usage =
    \\usage: roost open <file>[:<line>[:<column>]]
    \\
    \\Shows a file in the Editor pane of the Roost window this pane is in, at
    \\the line and column if you give them. The Editor pane has to be running
    \\Neovim.
    \\
;

const shell_usage =
    \\usage: roost shell [--wait] "<command>"
    \\
    \\Types a command into the Shell pane of the Roost window this pane is in
    \\and runs it there, where you can watch it, scroll back through it and
    \\stop it with Ctrl+C. Quote the command to keep it in one piece.
    \\
    \\  --wait  wait for it to end, print its output, and exit with its exit
    \\          code
    \\
    \\It types only into a Shell pane sitting at an empty prompt, so it never
    \\types into a running program or onto something you're typing. With no
    \\Shell pane, it opens one. It needs the shell integration Ghostty adds
    \\to bash, zsh and fish.
    \\
;

const send_usage = std.fmt.comptimePrint(
    \\usage: roost send <to> [message...]
    \\
    \\Sends a message to another agent. Roost types it into that agent's pane
    \\once the agent is free, and presses Enter. The message is the
    \\arguments, or stdin when there are none.
    \\
    \\  <to>  which agent:
    \\          agent    the other Agent pane in this window
    \\          2        pane 2 of this window, counted like Alt+1...9
    \\          myapp    the Agent pane of the Roost window for project myapp
    \\          myapp:2  pane 2 of that window
    \\        A window can also be named by its project's full path.
    \\
    \\The message starts with a label saying which pane sent it and that it
    \\isn't from the user. Agents may pass {d} messages back and forth before
    \\the user writes to one of them again.
    \\
, .{agent_msg.max_hops});

const close_usage =
    \\usage: roost close --all [--reopen] [--yes]
    \\
    \\Closes every Roost window, after asking. Each window saves its layout
    \\and its Claude conversations as it closes, and the list of projects is
    \\saved, so `roost reopen` brings them all back.
    \\
    \\  --reopen  bring every window back once they've all closed, even
    \\            when run in a Roost pane, whose window closes too
    \\  --yes     don't ask first (needed when there's no terminal to ask in)
    \\
;

const reload_usage =
    \\usage: roost reload [--all] [--now | --cancel]
    \\
    \\Restarts the Roost window this pane is in, or with --all every window,
    \\into the latest build. Each window waits until nothing in it would be
    \\cut off: its agent has finished its turn, no action is running, the
    \\Shell pane is at its prompt and the Editor has no unsaved changes. Then
    \\it reloads by itself, and Claude picks its conversation back up. A
    \\button in the window's header shows it's waiting; click it to cancel.
    \\A window already on the latest build stays as it is.
    \\
    \\  --all     every window, not just this one
    \\  --now     don't wait, even if something would be cut off
    \\  --cancel  call off a reload that's waiting
    \\
;

const reopen_usage =
    \\usage: roost reopen [<folder>]
    \\
    \\Opens a window for each project `roost close --all` last closed, and
    \\resumes each window's Claude conversations without asking. Projects
    \\that already have a window are skipped.
    \\
    \\It also opens a window for each project whose panes run on without
    \\one, after Keep Running in the Quit dialog or a crash, and the window
    \\picks them up where they are.
    \\
    \\With a folder, it opens only that project's window.
    \\
;

const usage =
    \\usage: roost status [--all] [--json] [--watch]
    \\
    \\Shows a Roost window's project, branch, agent state and task.
    \\
    \\  --all    every running window, not just the one this pane is in
    \\  --json   one line of JSON instead of text
    \\  --watch  with --all: print JSON now, then again whenever anything
    \\           changes (for a desktop bar)
    \\
    \\With --all, it also lists each project whose panes run on without a
    \\window: you quit it with Keep Running, or it crashed. Open the project
    \\again, or run roost reopen, to get them back.
    \\
;

/// How long one window gets to answer before it's reported as unknown.
const answer_timeout_ms = 500;
/// The same for `roost open`, which waits for Neovim to move.
const open_timeout_ms = 8000;
/// `roost shell` without --wait answers once the command is typed, which
/// can mean waiting for a new Shell pane's shell to start
/// (`shell_run.Run.open_timeout_ms`).
const shell_timeout_ms = 20_000;
/// No limit: `roost run --wait` waits as long as the action runs.
const no_timeout = 0;
/// The same for `roost scratch`, which moves more text and has one window
/// to wait for.
const scratch_timeout_ms = 3000;
/// The longest reply read: a big Scratchpad, with room to spare.
const max_reply = 16 * 1024 * 1024;
/// How often `--watch` asks again.
const watch_interval_ms = 1000;

/// Run the command named in the arguments and return its exit code, or null
/// when the arguments don't start with a command and the window should start.
pub fn command() ?u8 {
    const argv = sys.args();
    if (argv.len < 2) return null;
    const word = std.mem.span(argv[1]);
    if (!isCommand(word) and !std.mem.eql(u8, word, "agent-stopped")) return null;
    const args = std.heap.page_allocator.alloc([:0]const u8, argv.len - 1) catch return 1;
    for (argv[1..], args) |arg, *out| out.* = std.mem.span(arg);
    return run(args);
}

/// Keep in sync with the list in `scripts/roost-launch`, which passes these
/// straight through instead of opening a window.
fn isCommand(word: []const u8) bool {
    const words = [_][]const u8{ "status", "scratch", "handoff", "pr", "output", "run", "open", "shell", "send", "close", "reopen", "reload" };
    for (words) |w| if (std.mem.eql(u8, word, w)) return true;
    return false;
}

/// Run `args` (argv without the program name), printing to stdout and stderr.
pub fn run(args: []const [:0]const u8) u8 {
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(sys.io(), &out_buf);
    var err_buf: [1024]u8 = undefined;
    var err = std.Io.File.stderr().writerStreaming(sys.io(), &err_buf);
    defer err.interface.flush() catch {};
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = args[0];
    const rest = args[1..];
    const code = if (std.mem.eql(u8, cmd, "scratch")) code: {
        const stdin = std.Io.File.stdin();
        var in_buf: [4096]u8 = undefined;
        var in = stdin.readerStreaming(sys.io(), &in_buf);
        const piped = if (stdin.isTty(sys.io()) catch false) null else &in.interface;
        break :code scratch(a, rest, paneSocket(), piped, &out.interface, &err.interface);
    } else if (std.mem.eql(u8, cmd, "handoff")) code: {
        const stdin = std.Io.File.stdin();
        var in_buf: [4096]u8 = undefined;
        var in = stdin.readerStreaming(sys.io(), &in_buf);
        const piped = if (stdin.isTty(sys.io()) catch false) null else &in.interface;
        break :code handoffCmd(a, rest, paneSocket(), paneId(), piped, &out.interface, &err.interface);
    } else if (std.mem.eql(u8, cmd, "pr")) code: {
        const stdin = std.Io.File.stdin();
        var in_buf: [4096]u8 = undefined;
        var in = stdin.readerStreaming(sys.io(), &in_buf);
        const piped = if (stdin.isTty(sys.io()) catch false) null else &in.interface;
        break :code prCmd(a, rest, paneSocket(), paneId(), piped, &out.interface, &err.interface);
    } else if (std.mem.eql(u8, cmd, "output"))
        output(a, rest, paneSocket(), &out.interface, &err.interface)
    else if (std.mem.eql(u8, cmd, "run"))
        runAction(a, rest, paneSocket(), paneId(), &out.interface, &err.interface)
    else if (std.mem.eql(u8, cmd, "open"))
        open(a, rest, paneSocket(), cwdOrRoot(a), &out.interface, &err.interface)
    else if (std.mem.eql(u8, cmd, "shell"))
        shell(a, rest, paneSocket(), paneId(), &out.interface, &err.interface)
    else if (std.mem.eql(u8, cmd, "send")) code: {
        const stdin = std.Io.File.stdin();
        var in_buf: [4096]u8 = undefined;
        var in = stdin.readerStreaming(sys.io(), &in_buf);
        const piped = if (stdin.isTty(sys.io()) catch false) null else &in.interface;
        break :code send(a, rest, paneSocket(), paneId(), socketDir(), piped, &out.interface, &err.interface);
    }
    else if (std.mem.eql(u8, cmd, "close")) code: {
        const stdin = std.Io.File.stdin();
        var in_buf: [256]u8 = undefined;
        var in = stdin.readerStreaming(sys.io(), &in_buf);
        const tty = if (stdin.isTty(sys.io()) catch false) &in.interface else null;
        const where: ?*const fn (std.mem.Allocator) hypr.Workspaces = if (hypr.available()) hypr.roostWorkspaces else null;
        break :code closeAll(a, rest, socketDir(), paneSocket(), closedFile(a), tty, &out.interface, &err.interface, pidGone, where, .{ .now = reopenNow, .later = reopenLater });
    } else if (std.mem.eql(u8, cmd, "reload"))
        reload(a, rest, socketDir(), paneSocket(), &out.interface, &err.interface)
    else if (std.mem.eql(u8, cmd, "agent-stopped"))
        agentStopped(a, rest, paneSocket(), paneId(), &out.interface)
    else if (std.mem.eql(u8, cmd, "reopen")) code: {
        // Started by `close --all --reopen` from a pane: first wait for that
        // pane's window to close, or it would count as open and be skipped.
        if (reopenAfter()) |pid| waitGone(pid, reopen_after_wait_ms);
        break :code reopen(a, rest, socketDir(), closedFile(a), &out.interface, &err.interface, launchWindow, if (hypr.available()) hypr_placer else null);
    } else
        status(rest, &out.interface, &err.interface);
    out.interface.flush() catch return 1;
    return code;
}

/// `roost agent-stopped`: an Agent pane's shell runs it when the agent ends
/// with an error (`core/resume.zig`). It tells the window at `sock`, so it
/// stops waiting on that agent and holds text for it, and prints the
/// conversation to pick back up, if the window names one. It exits 0 when
/// the agent's hooks reported since it started, and 3 when they didn't: a
/// resume that never got going found nothing to resume. With
/// `--restarting`, it says the agent starts again. Not for people, so it isn't in `isCommand` or `roost --help`, and
/// the pane runs it by its full path, not through `scripts/roost-launch`.
/// Quiet when it fails: the shell then uses the conversation the pane
/// started with.
fn agentStopped(a: std.mem.Allocator, args: []const [:0]const u8, sock: ?[]const u8, pane: u32, out: *std.Io.Writer) u8 {
    const path = sock orelse return 1;
    if (pane == 0) return 1;
    const restarting = args.len == 1 and std.mem.eql(u8, args[0], "--restarting");
    if (args.len > 0 and !restarting) return 2;
    var line: std.Io.Writer.Allocating = .init(a);
    (control.Request{ .agent_stopped = .{ .pane = pane, .restarting = restarting } }).write(&line.writer) catch return 1;
    const raw = ask(a, path, line.written(), answer_timeout_ms) catch return 1;
    const reply_line = std.mem.trim(u8, raw, " \t\r\n");
    if (reply_line.len == 0) return 1;
    const r = control.Reply.parse(a, reply_line) catch return 1;
    if (restarting) return if (r.ok orelse false) 0 else 1;
    const session = r.text orelse return 1;
    const heard = r.heard orelse return 1;
    // Only a session id, which goes on the agent's command line.
    if (hook_msg.validSession(session)) out.print("{s}\n", .{session}) catch return 1;
    return if (heard) 0 else 3;
}

/// `roost scratch read|append|replace|clear` against the window at `sock`
/// (ROOST_SOCK). `stdin` is null when it's a terminal, so `append` and
/// `replace` don't sit waiting.
fn scratch(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    stdin: ?*std.Io.Reader,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    const sub = if (args.len > 0) args[0] else "";
    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help")) {
        out.writeAll(scratch_usage) catch {};
        return 0;
    }
    const append = std.mem.eql(u8, sub, "append");
    const req: control.Request = if (std.mem.eql(u8, sub, "read") and args.len == 1)
        .scratch_read
    else if (std.mem.eql(u8, sub, "clear") and args.len == 1)
        .{ .scratch_replace = "" }
    else if (append or std.mem.eql(u8, sub, "replace")) req: {
        const text = if (args.len > 1)
            std.mem.join(a, " ", args[1..]) catch return 1
        else if (stdin) |in|
            in.allocRemaining(a, .limited(control.Request.max_line)) catch |e| {
                if (e == error.StreamTooLong)
                    err.print("roost scratch {s}: that's too long. The limit is {d} KB.\n", .{ sub, control.Request.max_line / 1024 }) catch {}
                else
                    err.print("roost scratch {s}: couldn't read stdin.\n", .{sub}) catch {};
                return 1;
            }
        else {
            err.print("roost scratch {s}: give the text as arguments, or pipe it in.\n\n", .{sub}) catch {};
            err.writeAll(scratch_usage) catch {};
            return 2;
        };
        if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) {
            if (append)
                err.writeAll("roost scratch append: nothing to add.\n") catch {}
            else
                err.writeAll("roost scratch replace: nothing to put there. To empty the Scratchpad, use roost scratch clear.\n") catch {};
            return 1;
        }
        if (!control.isText(text)) {
            err.print("roost scratch {s}: that isn't text. The Scratchpad takes UTF-8.\n", .{sub}) catch {};
            return 1;
        }
        break :req if (append) .{ .scratch_append = text } else .{ .scratch_replace = text };
    } else {
        if (sub.len == 0)
            err.writeAll("roost scratch: say read, append, replace or clear.\n\n") catch {}
        else
            err.print("roost scratch: unknown command '{s}'\n\n", .{std.mem.join(a, " ", args) catch sub}) catch {};
        err.writeAll(scratch_usage) catch {};
        return 2;
    };

    const path = sock orelse {
        err.writeAll("roost scratch: not in a Roost pane, so there's no Scratchpad to use.\n") catch {};
        return 1;
    };
    var line: std.Io.Writer.Allocating = .init(a);
    req.write(&line.writer) catch return 1;
    if (line.written().len > control.Request.max_line) {
        err.print("roost scratch {s}: that's too long. The limit is {d} KB.\n", .{ sub, control.Request.max_line / 1024 }) catch {};
        return 1;
    }

    const raw = ask(a, path, line.written(), scratch_timeout_ms) catch |e| switch (e) {
        error.NoWindow => {
            err.print("roost scratch: no window answers at {s}\n", .{path}) catch {};
            return 1;
        },
        else => "",
    };
    const reply_line = std.mem.trim(u8, raw, " \t\r\n");
    const reply = if (reply_line.len == 0) null else control.Reply.parse(a, reply_line) catch null;
    const r = reply orelse {
        err.writeAll("roost scratch: the window didn't answer. If it's an older Roost build, reload it to update.\n") catch {};
        return 1;
    };
    if (r.@"error") |why| {
        err.print("roost scratch: {s}\n", .{why}) catch {};
        return 1;
    }
    if (r.backup) |p| err.print("roost scratch: saved the old notes to {s}\n", .{p}) catch {};
    if (req == .scratch_read) {
        const text = r.text orelse "";
        out.writeAll(text) catch return 1;
        if (text.len > 0 and text[text.len - 1] != '\n') out.writeByte('\n') catch return 1;
    }
    return 0;
}

/// `roost handoff save`: keep the handoff on `stdin` for the folder of pane
/// `pane` (ROOST_PANE) in the window at `sock` (ROOST_SOCK). `stdin` is null
/// when it's a terminal, so it doesn't sit waiting.
fn handoffCmd(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    pane: u32,
    stdin: ?*std.Io.Reader,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    const sub = if (args.len > 0) args[0] else "";
    if (isHelp(sub)) {
        out.writeAll(handoff_usage) catch {};
        return 0;
    }
    if (!std.mem.eql(u8, sub, "save") or args.len > 1) {
        if (sub.len == 0)
            err.writeAll("roost handoff: say save.\n\n") catch {}
        else
            err.print("roost handoff: unknown command '{s}'\n\n", .{std.mem.join(a, " ", args) catch sub}) catch {};
        err.writeAll(handoff_usage) catch {};
        return 2;
    }
    const in = stdin orelse {
        err.writeAll("roost handoff save: pipe the handoff in, for example roost handoff save <<'EOF' ... EOF.\n") catch {};
        return 2;
    };
    // Read a little past the limit, so a long one says so instead of being
    // cut short.
    const raw = in.allocRemaining(a, .limited(handoff.max_bytes * 2)) catch |e| {
        if (e == error.StreamTooLong)
            err.writeAll("roost handoff save: " ++ comptime handoff.refusal(error.TooLong) ++ "\n") catch {}
        else
            err.writeAll("roost handoff save: couldn't read stdin.\n") catch {};
        return 1;
    };
    const text = handoff.clean(raw) catch |e| {
        err.print("roost handoff save: {s}\n", .{handoff.refusal(e)}) catch {};
        return 1;
    };
    const r = askWindow(a, "handoff save", sock, .{ .handoff_save = .{ .text = text, .pane = pane } }, scratch_timeout_ms, err) orelse return 1;
    writeLine(out, r.text orelse "Saved the handoff.") catch return 1;
    return 0;
}

/// `roost pr` and `roost pr draft` against the window at `sock`
/// (ROOST_SOCK), for the folder of pane `pane` (ROOST_PANE). `stdin` is
/// null when it's a terminal, so `draft` doesn't sit waiting for a body.
fn prCmd(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    pane: u32,
    stdin: ?*std.Io.Reader,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    if (args.len == 0) {
        const r = askWindow(a, "pr", sock, .{ .pr = pane }, scratch_timeout_ms, err) orelse return 1;
        writeLine(out, r.text orelse "Started the pull request.") catch return 1;
        return 0;
    }
    if (isHelp(args[0])) {
        out.writeAll(pr_usage) catch {};
        return 0;
    }
    if (!std.mem.eql(u8, args[0], "draft")) {
        err.print("roost pr: unknown command '{s}'\n\n", .{args[0]}) catch {};
        err.writeAll(pr_usage) catch {};
        return 2;
    }
    var title: ?[]const u8 = null;
    var commit: []const u8 = "";
    var body: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (isHelp(arg)) {
            out.writeAll(pr_usage) catch {};
            return 0;
        }
        const Flag = enum { title, commit, body };
        const flag: ?Flag, const inline_value: ?[]const u8 = inline for (.{ "title", "commit", "body" }) |f| {
            if (std.mem.eql(u8, arg, "--" ++ f)) break .{ @field(Flag, f), null };
            if (std.mem.startsWith(u8, arg, "--" ++ f ++ "=")) break .{ @field(Flag, f), arg[f.len + 3 ..] };
        } else .{ null, null };
        const which = flag orelse {
            err.print("roost pr draft: unknown argument '{s}'\n\n", .{arg}) catch {};
            err.writeAll(pr_usage) catch {};
            return 2;
        };
        const value = inline_value orelse v: {
            i += 1;
            if (i >= args.len) {
                err.print("roost pr draft: --{s} needs a value.\n", .{@tagName(which)}) catch {};
                return 2;
            }
            break :v args[i];
        };
        switch (which) {
            .title => title = value,
            .commit => commit = value,
            .body => body = value,
        }
    }
    const body_text = body orelse if (stdin) |in|
        // Read a little past the limit, so a long one says so instead of
        // being cut short.
        in.allocRemaining(a, .limited(pull_request.max_body * 2)) catch |e| {
            if (e == error.StreamTooLong)
                err.writeAll("roost pr draft: " ++ comptime pull_request.draftRefusal(error.BodyTooLong) ++ "\n") catch {}
            else
                err.writeAll("roost pr draft: couldn't read stdin.\n") catch {};
            return 1;
        }
    else
        "";
    const d = pull_request.clean(.{ .title = title orelse "", .body = body_text, .commit = commit }) catch |e| {
        err.print("roost pr draft: {s}\n", .{pull_request.draftRefusal(e)}) catch {};
        return if (e == error.NoTitle) 2 else 1;
    };
    const r = askWindow(a, "pr draft", sock, .{ .pr_draft = .{ .title = d.title, .body = d.body, .commit = d.commit, .pane = pane } }, scratch_timeout_ms, err) orelse return 1;
    writeLine(out, r.text orelse "Showed the draft to the user.") catch return 1;
    return 0;
}

/// Send `req` to the window at `sock` and read its reply. Says what went
/// wrong on `err`, as `roost <name>: ...`, and returns null when there's no
/// usable reply, including when the window answered with an error.
fn askWindow(
    a: std.mem.Allocator,
    name: []const u8,
    sock: ?[]const u8,
    req: control.Request,
    timeout_ms: u32,
    err: *std.Io.Writer,
) ?control.Reply {
    const path = sock orelse {
        err.print("roost {s}: not in a Roost pane, so there's no window to ask.\n", .{name}) catch {};
        return null;
    };
    var line: std.Io.Writer.Allocating = .init(a);
    req.write(&line.writer) catch return null;
    const raw = ask(a, path, line.written(), timeout_ms) catch |e| switch (e) {
        error.NoWindow => {
            err.print("roost {s}: no window answers at {s}\n", .{ name, path }) catch {};
            return null;
        },
        else => "",
    };
    const reply_line = std.mem.trim(u8, raw, " \t\r\n");
    const reply = if (reply_line.len == 0) null else control.Reply.parse(a, reply_line) catch null;
    const r = reply orelse {
        if (req == .run and req.run.wait)
            err.print("roost {s}: the window closed before the action finished, or it's an older Roost build that needs a reload.\n", .{name}) catch {}
        else if (req == .shell and req.shell.wait)
            err.print("roost {s}: the window closed before the command finished, or it's an older Roost build that needs a reload.\n", .{name}) catch {}
        else if (req == .sender)
            err.print("roost {s}: the window this pane is in didn't say who's sending. If it's an older Roost build, reload it to update.\n", .{name}) catch {}
        else
            err.print("roost {s}: the window didn't answer. If it's an older Roost build, reload it to update.\n", .{name}) catch {};
        return null;
    };
    if (r.@"error") |why| {
        err.print("roost {s}: {s}\n", .{ name, why }) catch {};
        return null;
    }
    return r;
}

/// Write `text`, ending it with a newline.
fn writeLine(out: *std.Io.Writer, text: []const u8) !void {
    if (text.len == 0) return;
    try out.writeAll(text);
    if (text[text.len - 1] != '\n') try out.writeByte('\n');
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

/// `roost output <pane or action> [-n LINES]`. The target's words are joined,
/// so `roost output Run tests` works without quotes.
fn output(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    var lines: u32 = control.Request.Output.default_lines;
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (isHelp(arg)) {
            out.writeAll(output_usage) catch {};
            return 0;
        }
        const value: ?[]const u8 = if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--lines")) v: {
            i += 1;
            break :v if (i < args.len) args[i] else "";
        } else if (std.mem.startsWith(u8, arg, "--lines="))
            arg["--lines=".len..]
        else
            null;
        if (value) |v| {
            lines = std.fmt.parseInt(u32, v, 10) catch {
                err.print("roost output: '{s}' isn't a number of lines.\n\n", .{v}) catch {};
                err.writeAll(output_usage) catch {};
                return 2;
            };
            continue;
        }
        words.append(a, arg) catch return 1;
    }
    const target = std.mem.join(a, " ", words.items) catch return 1;
    if (target.len == 0) {
        err.writeAll("roost output: say which pane or action.\n\n") catch {};
        err.writeAll(output_usage) catch {};
        return 2;
    }
    const r = askWindow(a, "output", sock, .{ .output = .{ .target = target, .lines = lines } }, scratch_timeout_ms, err) orelse return 1;
    if (r.running orelse false)
        err.print("roost output: \"{s}\" is still running. This is its output so far.\n", .{target}) catch {}
    else if (r.stopped orelse false)
        err.print("roost output: \"{s}\" was stopped before it finished.\n", .{target}) catch {}
    else if (r.code) |c|
        err.print("roost output: \"{s}\" {s} (exit {d}).\n", .{ target, if (c == 0) "passed" else "failed", c }) catch {};
    writeLine(out, r.text orelse "") catch return 1;
    return 0;
}

/// `roost run [<action> [--wait]]`. With no action, lists them.
fn runAction(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    /// The asking pane's `ROOST_PANE`, or 0: the action runs in its folder.
    pane: u32,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    var wait = false;
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    for (args) |arg| {
        if (isHelp(arg)) {
            out.writeAll(run_usage) catch {};
            return 0;
        } else if (std.mem.eql(u8, arg, "--wait")) {
            wait = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            err.print("roost run: unknown option '{s}'\n\n", .{arg}) catch {};
            err.writeAll(run_usage) catch {};
            return 2;
        } else {
            words.append(a, arg) catch return 1;
        }
    }
    const label = std.mem.join(a, " ", words.items) catch return 1;

    if (label.len == 0) {
        if (wait) {
            err.writeAll("roost run: say which action to wait for.\n\n") catch {};
            err.writeAll(run_usage) catch {};
            return 2;
        }
        const r = askWindow(a, "run", sock, .actions, answer_timeout_ms * 4, err) orelse return 1;
        const labels = r.labels orelse &.{};
        if (labels.len == 0) {
            out.writeAll("This window has no wired actions. Define them in .roost/actions.json in the project, or in ~/.config/roost/actions.json. The user can also save the project's scripts as actions from the window's action menu.\n") catch return 1;
            return 0;
        }
        for (labels) |l| out.print("{s}\n", .{l}) catch return 1;
        return 0;
    }

    const r = askWindow(a, "run", sock, .{ .run = .{ .label = label, .wait = wait, .pane = pane } }, if (wait) no_timeout else answer_timeout_ms * 4, err) orelse return 1;
    if (!wait) {
        err.print("roost run: started \"{s}\".\n", .{label}) catch {};
        return 0;
    }
    writeLine(out, r.text orelse "") catch return 1;
    if (r.stopped orelse false) {
        err.print("roost run: \"{s}\" was stopped from the window before it finished.\n", .{label}) catch {};
        return r.code orelse 1;
    }
    const code = r.code orelse {
        err.print("roost run: \"{s}\" ended without an exit code.\n", .{label}) catch {};
        return 1;
    };
    if (code != 0) err.print("roost run: \"{s}\" failed (exit {d}).\n", .{ label, code }) catch {};
    return code;
}

/// `roost open <file>[:line[:col]]`. Relative paths are resolved against
/// `cwd`, the caller's directory, since the window may be somewhere else.
fn open(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    cwd: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    if (args.len == 1 and isHelp(args[0])) {
        out.writeAll(open_usage) catch {};
        return 0;
    }
    if (args.len != 1) {
        err.writeAll(if (args.len == 0) "roost open: say which file.\n\n" else "roost open: give one file.\n\n") catch {};
        err.writeAll(open_usage) catch {};
        return 2;
    }
    const arg: []const u8 = args[0];
    var loc = control.Location.parse(arg);
    var path = std.fs.path.resolve(a, &.{ cwd, loc.path }) catch return 1;
    if (!exists(path)) {
        // A name that really has ":12" in it.
        const whole = std.fs.path.resolve(a, &.{ cwd, arg }) catch return 1;
        if (!exists(whole)) {
            err.print("roost open: there's no file at {s}\n", .{path}) catch {};
            return 1;
        }
        path = whole;
        loc = .{ .path = arg };
    }
    _ = askWindow(a, "open", sock, .{ .open = .{ .path = path, .line = loc.line, .col = loc.col } }, open_timeout_ms, err) orelse return 1;
    return 0;
}

/// `roost shell [--wait] <command>`. The command's words are joined, so
/// `roost shell make test` works, but quoting keeps it exact. Options go
/// before the command, except `--wait`, which may also come after it; `--`
/// ends them.
fn shell(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    /// The asking pane's `ROOST_PANE`, or 0: a Shell pane in its folder
    /// takes the command.
    pane: u32,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    var wait = false;
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var options = true;
    for (args) |arg| {
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
        } else if (options and std.mem.eql(u8, arg, "--wait")) {
            wait = true;
        } else if (options and words.items.len == 0 and isHelp(arg)) {
            out.writeAll(shell_usage) catch {};
            return 0;
        } else if (options and words.items.len == 0 and std.mem.startsWith(u8, arg, "-")) {
            // Before the command, a dash is a mistyped option. After it,
            // it's the command's own, as in `roost shell ls -la`.
            err.print("roost shell: unknown option '{s}'. Put the command in quotes, or after --.\n\n", .{arg}) catch {};
            err.writeAll(shell_usage) catch {};
            return 2;
        } else {
            words.append(a, arg) catch return 1;
        }
    }
    const line = std.mem.join(a, " ", words.items) catch return 1;
    if (std.mem.trim(u8, line, " \t\r\n").len == 0) {
        err.writeAll("roost shell: say which command to run.\n\n") catch {};
        err.writeAll(shell_usage) catch {};
        return 2;
    }
    const r = askWindow(a, "shell", sock, .{ .shell = .{ .command = line, .wait = wait, .pane = pane } }, if (wait) no_timeout else shell_timeout_ms, err) orelse return 1;
    if (!wait) {
        err.writeAll("roost shell: running it in the Shell pane.\n") catch {};
        return 0;
    }
    writeLine(out, r.text orelse "") catch return 1;
    const code = r.code orelse {
        err.writeAll("roost shell: it ended without an exit code.\n") catch {};
        return 1;
    };
    if (code != 0) err.print("roost shell: it failed (exit {d}).\n", .{code}) catch {};
    return code;
}

/// `roost send <to> [message...]`. The message's words are joined, or with
/// none it's read from stdin. The CLI asks its own window who's sending
/// (`sender`), then sends `send` to the window the message is for.
fn send(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    sock: ?[]const u8,
    pane: u32,
    dir: []const u8,
    stdin: ?*std.Io.Reader,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    var to: ?[]const u8 = null;
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    var options = true;
    for (args) |arg| {
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
        } else if (options and to == null and isHelp(arg)) {
            out.writeAll(send_usage) catch {};
            return 0;
        } else if (options and to == null and std.mem.startsWith(u8, arg, "-")) {
            err.print("roost send: unknown option '{s}'\n\n", .{arg}) catch {};
            err.writeAll(send_usage) catch {};
            return 2;
        } else if (to == null) {
            to = arg;
        } else {
            words.append(a, arg) catch return 1;
        }
    }
    const target = to orelse {
        err.writeAll("roost send: say which agent to send it to.\n\n") catch {};
        err.writeAll(send_usage) catch {};
        return 2;
    };
    const addr = agent_msg.Address.parse(target) orelse {
        err.print("roost send: '{s}' isn't a pane or a window. Panes are numbered from 1.\n\n", .{target}) catch {};
        err.writeAll(send_usage) catch {};
        return 2;
    };
    const raw = if (words.items.len > 0)
        std.mem.join(a, " ", words.items) catch return 1
    else if (stdin) |in|
        in.allocRemaining(a, .limited(agent_msg.max_bytes * 2)) catch |e| {
            if (e == error.StreamTooLong)
                err.print("roost send: {s}\n", .{agent_msg.cleanRefusal(error.TooLong)}) catch {}
            else
                err.writeAll("roost send: couldn't read stdin.\n") catch {};
            return 1;
        }
    else {
        err.writeAll("roost send: give the message after the agent, or pipe it in.\n\n") catch {};
        err.writeAll(send_usage) catch {};
        return 2;
    };
    const text = agent_msg.clean(raw) catch |e| {
        err.print("roost send: {s}\n", .{agent_msg.cleanRefusal(e)}) catch {};
        return 1;
    };

    // Who's sending: the pane this runs in, as its window describes it.
    const from: agent_msg.From = if (sock) |own| from: {
        const r = askWindow(a, "send", own, .{ .sender = pane }, answer_timeout_ms * 4, err) orelse return 1;
        break :from r.from orelse {
            err.writeAll("roost send: the window this pane is in didn't say who's sending. If it's an older Roost build, reload it to update.\n") catch {};
            return 1;
        };
    } else .{};

    const dest = if (addr.window.len == 0) sock orelse {
        err.writeAll("roost send: not in a Roost pane, so name the window: roost send <project>.\n") catch {};
        return 2;
    } else findWindow(a, dir, addr.window, err) orelse return 1;

    const r = askWindow(a, "send", dest, .{ .send = .{ .to = addr.pane, .text = text, .from = from } }, answer_timeout_ms * 4, err) orelse return 1;
    err.print("roost send: {s}\n", .{r.text orelse "Roost holds the message until that agent is free."}) catch {};
    return 0;
}

/// The socket of the window whose project is `want`: its name, without
/// case, or its full path. Says why on `err` and returns null when no
/// window, or more than one, matches.
fn findWindow(a: std.mem.Allocator, dir: []const u8, want: []const u8, err: *std.Io.Writer) ?[]const u8 {
    const windows = collect(a, dir) catch &.{};
    const by_path = std.mem.indexOfScalar(u8, want, '/') != null;
    const path_want = std.mem.trimEnd(u8, want, "/");
    var found: ?control.Status = null;
    var count: usize = 0;
    for (windows) |w| {
        const hit = if (by_path)
            w.project.len > 0 and std.mem.eql(u8, std.mem.trimEnd(u8, w.project, "/"), path_want)
        else
            w.name.len > 0 and std.ascii.eqlIgnoreCase(w.name, want);
        if (!hit) continue;
        count += 1;
        if (found == null) found = w;
    }
    if (count > 1) {
        err.print("roost send: {d} windows have the project {s}:", .{ count, want }) catch {};
        for (windows) |w| if (std.ascii.eqlIgnoreCase(w.name, want)) err.print(" {s}", .{w.project}) catch {};
        err.writeAll(". Name one by its path.\n") catch {};
        return null;
    }
    const w = found orelse {
        err.print("roost send: no Roost window has the project {s}.", .{want}) catch {};
        var first = true;
        for (windows) |o| {
            if (o.name.len == 0) continue;
            err.print("{s}{s}", .{ if (first) " Open: " else ", ", o.name }) catch {};
            first = false;
        }
        err.writeAll(if (first) " No other window answers.\n" else ".\n") catch {};
        return null;
    };
    return std.fmt.allocPrint(a, "{s}/roost-{d}.sock", .{ dir, w.pid }) catch null;
}

/// This pane's `ROOST_PANE`, or 0 outside a pane.
fn paneId() u32 {
    const s = posix.getenv("ROOST_PANE") orelse return 0;
    return std.fmt.parseInt(u32, s, 10) catch 0;
}

fn exists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(sys.io(), path, .{}) catch return false;
    return true;
}

/// The caller's directory, or `/` when it's gone.
fn cwdOrRoot(a: std.mem.Allocator) []const u8 {
    return std.process.currentPathAlloc(sys.io(), a) catch "/";
}

/// Where `roost close --all` keeps the projects it closed.
fn closedFile(a: std.mem.Allocator) ?[]const u8 {
    return resume_core.closedPath(a, posix.getenv("XDG_STATE_HOME"), posix.getenv("HOME"));
}

/// True once `pid` has exited.
fn pidGone(pid: i32) bool {
    posix.kill(pid, @enumFromInt(0)) catch |e| return e == error.ProcessNotFound;
    return false;
}

/// How long a window gets to close before it's reported as still open. A
/// window gives its services up to 7 seconds to stop.
const close_wait_ms = 15_000;

/// How `roost close --all --reopen` brings the windows back. `now` reopens
/// them in this process, once they've all closed. `later` starts a reopen
/// that outlives this process, to run once window `pid` has exited: the
/// caller's own window, whose closing ends this process.
const Reopener = struct {
    now: *const fn (a: std.mem.Allocator, out: *std.Io.Writer, err: *std.Io.Writer) u8,
    later: *const fn (a: std.mem.Allocator, pid: i32) bool,
};

/// `roost close --all [--reopen] [--yes]`. Asks on `tty` (null when stdin
/// isn't a terminal, which then needs --yes), saves the projects to
/// `closed_file`, and closes every window, the caller's own (`own_sock`)
/// last, since closing it ends this process too. `gone` says when a window's
/// process has exited. With --reopen, `reopener` brings them back.
fn closeAll(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    dir: []const u8,
    own_sock: ?[]const u8,
    closed_file: ?[]const u8,
    tty: ?*std.Io.Reader,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    gone: *const fn (i32) bool,
    /// Each window's workspace, when the desktop can say (Hyprland).
    where: ?*const fn (std.mem.Allocator) hypr.Workspaces,
    reopener: Reopener,
) u8 {
    var all = false;
    var yes = false;
    var again = false;
    for (args) |arg| {
        if (isHelp(arg)) {
            out.writeAll(close_usage) catch {};
            return 0;
        } else if (std.mem.eql(u8, arg, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, arg, "--yes") or std.mem.eql(u8, arg, "-y")) {
            yes = true;
        } else if (std.mem.eql(u8, arg, "--reopen")) {
            again = true;
        } else {
            err.print("roost close: unknown option '{s}'\n\n", .{arg}) catch {};
            err.writeAll(close_usage) catch {};
            return 2;
        }
    }
    if (!all) {
        err.writeAll("roost close: say --all. It closes every Roost window.\n\n") catch {};
        err.writeAll(close_usage) catch {};
        return 2;
    }

    const windows = collect(a, dir) catch return 1;
    if (windows.len == 0) {
        out.writeAll("No Roost windows are running.\n") catch {};
        return 0;
    }
    if (!yes) {
        const in = tty orelse {
            err.writeAll("roost close: there's no terminal to ask in. Add --yes to close every window without asking.\n") catch {};
            return 2;
        };
        writeTexts(out, windows, &.{}) catch {};
        const these = if (windows.len == 1) "this window" else "these windows";
        const their = if (windows.len == 1) "its" else "their";
        if (again)
            out.print("Close and reopen {s}, with {s} conversations? [y/N] ", .{ these, their }) catch {}
        else
            out.print("Close {s}? roost reopen brings {s} back, with {s} conversations. [y/N] ", .{
                these,
                if (windows.len == 1) "it" else "them",
                their,
            }) catch {};
        out.flush() catch {};
        const answer = in.takeDelimiter('\n') catch null;
        const yes_answer = if (answer) |line| std.ascii.startsWithIgnoreCase(std.mem.trim(u8, line, " \t\r"), "y") else false;
        if (!yes_answer) {
            out.writeAll("Nothing closed.\n") catch {};
            return 1;
        }
    }

    // Save the list first: closing our own window ends this process.
    const workspaces: hypr.Workspaces = if (where) |f| f(a) else .empty;
    var saved: std.ArrayListUnmanaged(resume_core.Closed.Window) = .empty;
    for (windows) |w| {
        if (w.project.len == 0) continue;
        saved.append(a, .{ .project = w.project, .workspace = workspaces.get(w.pid) orelse "" }) catch return 1;
    }
    if (closed_file) |path| saveClosed(a, path, saved.items) catch |e| {
        err.print("roost close: couldn't save the list of windows to {s} ({s}), so nothing was closed.\n", .{ path, @errorName(e) }) catch {};
        return 1;
    } else if (again) {
        err.writeAll("roost close: there's nowhere to save the list of windows (no HOME), so nothing was closed.\n") catch {};
        return 1;
    }

    const own_pid: ?i32 = if (own_sock) |p| control.socketPid(std.fs.path.basename(p)) else null;
    var closed: usize = 0;
    var stuck: std.ArrayListUnmanaged(control.Status) = .empty;
    var own: ?control.Status = null;
    for (windows) |w| {
        if (own_pid != null and w.pid == own_pid.?) {
            own = w;
            continue;
        }
        if (closeOne(a, dir, w.pid, gone)) closed += 1 else stuck.append(a, w) catch {};
    }

    const total = closed + @intFromBool(own != null);
    const them = if (total == 1) "it" else "them";
    const plural = if (total == 1) "" else "s";
    if (again) {
        if (own) |w| {
            // This process ends with our window, so the reopen has to be
            // one that outlives it.
            if (!reopener.later(a, w.pid)) {
                err.writeAll("roost close: couldn't start the reopen, so this window stays open. Run roost reopen here to bring the others back.\n") catch {};
                return 1;
            }
            out.print("Closing {d} Roost window{s}, this one last. Roost reopens {s} once it has closed.\n", .{ total, plural, them }) catch {};
        } else {
            out.print("Closed {d} Roost window{s}. Reopening {s}:\n", .{ total, plural, them }) catch {};
        }
    } else {
        out.print("Closing {d} Roost window{s}.", .{ total, plural }) catch {};
        // Our own window goes too, and with it this shell, so a command
        // chained after this one never runs.
        if (own != null)
            out.print(" This one closes last, so bring {s} back by opening Roost from your launcher, or with roost reopen in another terminal.\n", .{them}) catch {}
        else
            out.print(" Bring {s} back with roost reopen.\n", .{them}) catch {};
    }
    for (stuck.items) |w| {
        if (w.name.len > 0)
            err.print("roost close: {s} (window {d}) didn't close. If it's an older Roost build, reload it first, or close it by hand.\n", .{ w.name, w.pid }) catch {}
        else
            err.print("roost close: window {d} didn't close. It's an older Roost build: close it by hand.\n", .{w.pid}) catch {};
    }
    out.flush() catch {};
    err.flush() catch {};
    if (own) |w| _ = closeOne(a, dir, w.pid, gone);
    // Windows that didn't close count as open, so the reopen skips them.
    const reopened = if (again and own == null) reopener.now(a, out, err) else 0;
    return if (stuck.items.len == 0) reopened else 1;
}

/// `roost reload [--all] [--now | --cancel]`: ask this pane's window
/// (`own_sock`), or every window in `dir`, to reload into the latest build.
/// Each window answers at once with what it will do; the caller's own window
/// goes last, since with --now its reload ends this process.
fn reload(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    dir: []const u8,
    own_sock: ?[]const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) u8 {
    var all = false;
    var req: control.Request.Reload = .{};
    for (args) |arg| {
        if (isHelp(arg)) {
            out.writeAll(reload_usage) catch {};
            return 0;
        } else if (std.mem.eql(u8, arg, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, arg, "--now")) {
            req.now = true;
        } else if (std.mem.eql(u8, arg, "--cancel")) {
            req.cancel = true;
        } else {
            err.print("roost reload: unknown option '{s}'\n\n", .{arg}) catch {};
            err.writeAll(reload_usage) catch {};
            return 2;
        }
    }
    if (req.now and req.cancel) {
        err.writeAll("roost reload: say --now or --cancel, not both.\n") catch {};
        return 2;
    }

    if (!all) {
        if (own_sock == null) {
            err.writeAll("roost reload: not in a Roost pane. Add --all to reload every window.\n") catch {};
            return 2;
        }
        out.flush() catch {};
        const r = askWindow(a, "reload", own_sock, .{ .reload = req }, answer_timeout_ms, err) orelse return 1;
        writeLine(out, r.text orelse "") catch {};
        return 0;
    }

    const windows = collect(a, dir) catch return 1;
    if (windows.len == 0) {
        out.writeAll("No Roost windows are running.\n") catch {};
        return 0;
    }
    var line: std.Io.Writer.Allocating = .init(a);
    (control.Request{ .reload = req }).write(&line.writer) catch return 1;
    const own_pid: ?i32 = if (own_sock) |p| control.socketPid(std.fs.path.basename(p)) else null;
    var failed = false;
    var own: ?control.Status = null;
    for (windows) |w| {
        if (own_pid != null and w.pid == own_pid.?) {
            own = w;
            continue;
        }
        if (!reloadOne(a, dir, w, line.written(), out, err)) failed = true;
    }
    if (own) |w| {
        out.flush() catch {};
        err.flush() catch {};
        if (!reloadOne(a, dir, w, line.written(), out, err)) failed = true;
    }
    return if (failed) 1 else 0;
}

/// Send window `w` the reload `request` and print its answer. False when it
/// didn't take it.
fn reloadOne(a: std.mem.Allocator, dir: []const u8, w: control.Status, request: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) bool {
    const name = if (w.name.len == 0)
        std.fmt.allocPrint(a, "window {d}", .{w.pid}) catch "a window"
    else if (w.branch.len > 0)
        std.fmt.allocPrint(a, "{s} · {s}", .{ w.name, w.branch }) catch w.name
    else
        w.name;
    const sock = std.fmt.allocPrint(a, "roost-{d}.sock", .{w.pid}) catch return false;
    const path = std.fs.path.join(a, &.{ dir, sock }) catch return false;
    const raw = ask(a, path, request, answer_timeout_ms) catch "";
    const reply_line = std.mem.trim(u8, raw, " \t\r\n");
    const reply = if (reply_line.len == 0) null else control.Reply.parse(a, reply_line) catch null;
    const r = reply orelse {
        err.print("{s}: didn't answer. It's an older Roost build: reload it by hand with Ctrl+Shift+Q.\n", .{name}) catch {};
        return false;
    };
    if (r.@"error") |why| {
        err.print("{s}: {s}\n", .{ name, why }) catch {};
        return false;
    }
    out.print("{s}: {s}\n", .{ name, r.text orelse "OK." }) catch {};
    return true;
}

/// Ask window `pid` to close, and wait for it to go. True when it did.
fn closeOne(a: std.mem.Allocator, dir: []const u8, pid: i32, gone: *const fn (i32) bool) bool {
    const name = std.fmt.allocPrint(a, "roost-{d}.sock", .{pid}) catch return false;
    const path = std.fs.path.join(a, &.{ dir, name }) catch return false;
    // The window answers, then quits; or quits before its answer gets out.
    _ = ask(a, path, "close\n", answer_timeout_ms * 4) catch {};
    var waited: u32 = 0;
    while (waited < close_wait_ms) : (waited += 50) {
        if (gone(pid)) return true;
        sys.sleep(50 * std.time.ns_per_ms);
    }
    return gone(pid);
}

fn saveClosed(a: std.mem.Allocator, path: []const u8, windows: []const resume_core.Closed.Window) !void {
    if (std.fs.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(sys.io(), d);
    var text: std.Io.Writer.Allocating = .init(a);
    try (resume_core.Closed{ .windows = windows }).write(&text.writer);
    try std.Io.Dir.cwd().writeFile(sys.io(), .{ .sub_path = path, .data = text.written() });
}

/// Puts reopened windows back where they were. `before` runs ahead of
/// starting window `i`; `after` runs once all are started.
const Placer = struct {
    before: *const fn (a: std.mem.Allocator, i: usize, name: []const u8, workspace: []const u8) void,
    after: *const fn (a: std.mem.Allocator, dir: []const u8, placed: []const Placed) void,
};

/// A reopened window with a workspace to go back to.
const Placed = struct { index: usize, project: []const u8, workspace: []const u8 };

/// `roost reopen`: a window for each project in `closed_file` that doesn't
/// have one, started by `launch`, and put back on its workspace by `placer`
/// when there is one. The list is removed afterwards, so running it twice
/// doesn't double up. Also a window for each project whose panes run on in
/// the session server under `dir` without one (`core/kept_windows.zig`).
fn reopen(
    a: std.mem.Allocator,
    args: []const [:0]const u8,
    dir: []const u8,
    closed_file: ?[]const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    launch: *const fn (std.mem.Allocator, []const u8) bool,
    placer: ?Placer,
) u8 {
    // With a folder, only that project's window.
    var only: ?[]const u8 = null;
    if (args.len > 0) {
        if (args.len == 1 and isHelp(args[0])) {
            out.writeAll(reopen_usage) catch {};
            return 0;
        }
        if (args.len == 1 and args[0].len > 0 and args[0][0] != '-') {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            only = a.dupe(u8, sys.realpath(std.Io.Dir.cwd(), args[0], &buf) catch args[0]) catch return 1;
        } else {
            err.print("roost reopen: unknown option '{s}'\n\n", .{args[0]}) catch {};
            err.writeAll(reopen_usage) catch {};
            return 2;
        }
    }
    const nothing = "Nothing to reopen. roost close --all saves the windows it closes.\n";
    var kept = keptWindows(a, dir);
    if (only) |o| {
        var mine: std.ArrayListUnmanaged(kept_windows.Kept) = .empty;
        for (kept) |k| if (std.mem.eql(u8, k.project, o)) mine.append(a, k) catch {};
        kept = mine.items;
    }
    var list: resume_core.Closed = .{};
    var have_list = false;
    if (closed_file) |path| if (std.Io.Dir.cwd().readFileAlloc(sys.io(), path, a, .limited(1024 * 1024))) |text| {
        list = resume_core.Closed.parse(a, text) catch {
            err.print("roost reopen: {s} isn't a list of windows. Remove it, and close windows with roost close --all.\n", .{path}) catch {};
            return 1;
        };
        have_list = true;
    } else |_| {};
    if (only) |o| {
        var mine: std.ArrayListUnmanaged(resume_core.Closed.Window) = .empty;
        for (list.windows) |w| if (std.mem.eql(u8, w.project, o)) mine.append(a, w) catch {};
        if (mine.items.len == 0 and kept.len == 0) {
            err.print("roost reopen: {s} has no closed window, and no panes running without one.\n", .{o}) catch {};
            return 1;
        }
        list.windows = mine.items;
    } else if (!have_list and kept.len == 0) {
        out.writeAll(nothing) catch {};
        return 1;
    }

    const open_now = collect(a, dir) catch &.{};
    var opened: usize = 0;
    var failed = false;
    var placed: std.ArrayListUnmanaged(Placed) = .empty;
    for (list.windows, 0..) |win, i| {
        const project = win.project;
        const name = std.fs.path.basename(project);
        // Its panes kept running: opened below, where they are.
        const is_kept = for (kept) |k| {
            if (std.mem.eql(u8, k.project, project)) break true;
        } else false;
        if (is_kept) continue;
        const already = for (open_now) |w| {
            if (std.mem.eql(u8, w.project, project)) break true;
        } else false;
        if (already) {
            out.print("  {s} is already open.\n", .{name}) catch {};
            continue;
        }
        if (!exists(project)) {
            err.print("roost reopen: {s} isn't there anymore, so it's skipped.\n", .{project}) catch {};
            continue;
        }
        const place = placer != null and win.workspace.len > 0;
        if (place) placer.?.before(a, i, name, win.workspace);
        if (launch(a, project)) {
            out.print("  Opened {s}.\n", .{name}) catch {};
            opened += 1;
            if (place) placed.append(a, .{ .index = i, .project = project, .workspace = win.workspace }) catch {};
        } else {
            err.print("roost reopen: couldn't open a window for {s}.\n", .{project}) catch {};
            failed = true;
        }
    }
    // Even when the project has a window: that's another window on the
    // folder, and the new one takes the slot where these panes wait.
    for (kept) |k| {
        const name = std.fs.path.basename(k.project);
        if (!exists(k.project)) {
            err.print("roost reopen: {s} isn't there anymore, so its panes are left running.\n", .{k.project}) catch {};
            continue;
        }
        if (launch(a, k.project)) {
            out.print("  Opened {s}, whose panes kept running.\n", .{name}) catch {};
            opened += 1;
        } else {
            err.print("roost reopen: couldn't open a window for {s}.\n", .{k.project}) catch {};
            failed = true;
        }
    }
    if (placer) |p| if (placed.items.len > 0) {
        out.flush() catch {};
        p.after(a, dir, placed.items);
    };
    // The whole list was reopened, so forget it. One folder leaves the rest.
    if (have_list and only == null and !failed) std.Io.Dir.cwd().deleteFile(sys.io(), closed_file.?) catch {};
    if (opened == 0 and !failed) out.writeAll("Every window was already open.\n") catch {};
    return if (failed) 1 else 0;
}

/// Hyprland's placer: a quiet rule per window before it starts, then a move
/// for any window the rule missed. See `hypr.zig`.
const hypr_placer: Placer = .{ .before = hyprBefore, .after = hyprAfter };

fn reopenRule(a: std.mem.Allocator, i: usize) []const u8 {
    return std.fmt.allocPrint(a, "roost-reopen-{d}", .{i}) catch "roost-reopen";
}

fn hyprBefore(a: std.mem.Allocator, i: usize, name: []const u8, workspace: []const u8) void {
    const expr = hypr.ruleExpr(a, reopenRule(a, i), name, workspace) orelse return;
    _ = hypr.eval(a, expr);
}

/// How long reopened windows get to show up before their rules go.
const reopen_wait_ms = 15_000;

fn hyprAfter(a: std.mem.Allocator, dir: []const u8, placed: []const Placed) void {
    // Wait for every placed window to answer, to learn its pid.
    var pids = a.alloc(i32, placed.len) catch return;
    @memset(pids, 0);
    var waited: u32 = 0;
    while (waited < reopen_wait_ms) : (waited += 250) {
        const now = collect(a, dir) catch &.{};
        var missing: usize = 0;
        for (placed, 0..) |p, k| {
            if (pids[k] != 0) continue;
            for (now) |w| if (std.mem.eql(u8, w.project, p.project)) {
                pids[k] = w.pid;
            };
            if (pids[k] == 0) missing += 1;
        }
        if (missing == 0) break;
        sys.sleep(250 * std.time.ns_per_ms);
    }
    // Move any the rule missed: a title that didn't match, say.
    const where = hypr.roostWorkspaces(a);
    for (placed, pids) |p, pid| {
        if (pid == 0) continue;
        const at = where.get(pid) orelse continue;
        if (std.mem.eql(u8, at, p.workspace)) continue;
        if (hypr.moveExpr(a, pid, p.workspace)) |expr| _ = hypr.dispatch(a, expr);
    }
    for (placed) |p| if (hypr.disableExpr(a, reopenRule(a, p.index))) |expr| {
        _ = hypr.eval(a, expr);
    };
}

/// Start a detached Roost window for `project` that resumes its saved
/// conversations (ROOST_RESUME_SAVED). Like the window's own "open in a new
/// window": `setsid` in the background, so it outlives this command.
fn launchWindow(a: std.mem.Allocator, project: []const u8) bool {
    const exe = std.process.executablePathAlloc(sys.io(), a) catch return false;
    var env = sys.envMap(a) catch return false;
    env.put("ROOST_PROJECT", project) catch return false;
    env.put("ROOST_RESUME_SAVED", "1") catch return false;
    // This shell may be a pane of a window that's gone, or another window's:
    // the new window sets its own.
    inline for (.{ "ROOST_SOCK", "ROOST_PANE", "ROOST_PROTOCOL", "GIO_LAUNCHED_DESKTOP_FILE_PID", reopen_after_env }) |k| _ = env.swapRemove(k);
    const term = sys.spawnAndWait(&.{
        "/bin/sh", "-c",
        "setsid \"$1\" --gtk-single-instance=false </dev/null >/dev/null 2>&1 &",
        "sh",      exe,
    }, project, &env) catch return false;
    return term.success();
}

/// `roost reopen` for `close --all --reopen`, in this process.
fn reopenNow(a: std.mem.Allocator, out: *std.Io.Writer, err: *std.Io.Writer) u8 {
    return reopen(a, &.{}, socketDir(), closedFile(a), out, err, launchWindow, if (hypr.available()) hypr_placer else null);
}

/// Tells a `roost reopen` to wait for this pid to exit first.
const reopen_after_env = "ROOST_REOPEN_AFTER";

/// How long that reopen waits. Longer than `close_wait_ms`, so a window that
/// takes its time stopping services still closes first.
const reopen_after_wait_ms = 2 * close_wait_ms;

/// The pid in `ROOST_REOPEN_AFTER`, or null.
fn reopenAfter() ?i32 {
    const v = posix.getenv(reopen_after_env) orelse return null;
    const pid = std.fmt.parseInt(i32, v, 10) catch return null;
    return if (pid > 0) pid else null;
}

fn waitGone(pid: i32, max_ms: u32) void {
    var waited: u32 = 0;
    while (waited < max_ms and !pidGone(pid)) : (waited += 100) {
        sys.sleep(100 * std.time.ns_per_ms);
    }
}

/// Start `roost reopen` in the background, in its own session so it outlives
/// this pane's window, to run once window `pid` has exited. It has no
/// terminal to report to; if it fails, the list stays saved for a later
/// `roost reopen`, and the bar still offers it.
fn reopenLater(a: std.mem.Allocator, pid: i32) bool {
    const exe = std.process.executablePathAlloc(sys.io(), a) catch return false;
    var env = sys.envMap(a) catch return false;
    var buf: [16]u8 = undefined;
    env.put(reopen_after_env, std.fmt.bufPrint(&buf, "{d}", .{pid}) catch return false) catch return false;
    inline for (.{ "ROOST_SOCK", "ROOST_PANE", "ROOST_PROTOCOL" }) |k| _ = env.swapRemove(k);
    const term = sys.spawnAndWait(&.{
        "/bin/sh", "-c",
        "setsid \"$1\" reopen </dev/null >/dev/null 2>&1 &",
        "sh",      exe,
    }, null, &env) catch return false;
    return term.success();
}

const Options = struct {
    all: bool = false,
    json: bool = false,
    watch: bool = false,
};

const ParseResult = union(enum) {
    run: Options,
    help,
    bad: []const u8,
};

fn parseOptions(args: []const [:0]const u8) ParseResult {
    var o: Options = .{};
    for (args) |a| {
        if (std.mem.eql(u8, a, "--all")) {
            o.all = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            o.json = true;
        } else if (std.mem.eql(u8, a, "--watch")) {
            o.watch = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            return .help;
        } else {
            return .{ .bad = a };
        }
    }
    if (o.watch and !o.all) return .{ .bad = "--watch" };
    return .{ .run = o };
}

fn status(args: []const [:0]const u8, out: *std.Io.Writer, err: *std.Io.Writer) u8 {
    const o = switch (parseOptions(args)) {
        .run => |o| o,
        .help => {
            out.writeAll(usage) catch {};
            return 0;
        },
        .bad => |a| {
            if (std.mem.eql(u8, a, "--watch"))
                err.writeAll("roost status: --watch needs --all\n\n") catch {}
            else
                err.print("roost status: unknown option '{s}'\n\n", .{a}) catch {};
            err.writeAll(usage) catch {};
            return 2;
        },
    };

    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    if (!o.all) {
        const sock = paneSocket() orelse {
            err.writeAll("roost status: not in a Roost pane, so there's no window to ask.\nUse --all to ask every running window.\n") catch {};
            return 1;
        };
        const pid = control.socketPid(std.fs.path.basename(sock)) orelse 0;
        const window = askStatus(a, sock, pid) orelse {
            err.print("roost status: no window answers at {s}\n", .{sock}) catch {};
            return 1;
        };
        const ok = if (o.json) window.write(out) else writeText(out, window);
        ok catch return 1;
        return 0;
    }

    const dir = socketDir();
    if (!o.watch) {
        const windows = collect(a, dir) catch return 1;
        const kept = keptWindows(a, dir);
        const ok = if (o.json) writeJson(out, windows, closedCount(a, kept), kept) else writeTexts(out, windows, kept);
        ok catch return 1;
        return 0;
    }

    // --watch: one JSON line now, then one per change. Runs until the reader
    // goes away and a write fails.
    var last: std.ArrayListUnmanaged(u8) = .empty;
    defer last.deinit(std.heap.page_allocator);
    while (true) : (sys.sleep(watch_interval_ms * std.time.ns_per_ms)) {
        _ = arena.reset(.retain_capacity);
        const windows = collect(a, dir) catch continue;
        const kept = keptWindows(a, dir);
        var line: std.Io.Writer.Allocating = .init(a);
        writeJson(&line.writer, windows, closedCount(a, kept), kept) catch continue;
        if (std.mem.eql(u8, line.written(), last.items)) continue;
        out.writeAll(line.written()) catch return 0;
        out.flush() catch return 0;
        last.clearRetainingCapacity();
        last.appendSlice(std.heap.page_allocator, line.written()) catch return 1;
    }
}

/// The socket of the window this pane is in, from ROOST_SOCK.
fn paneSocket() ?[]const u8 {
    const sock = posix.getenv("ROOST_SOCK") orelse return null;
    if (sock.len == 0) return null;
    // An Agent pane in the session server gets a link to its window's
    // socket (`core/session_proto.zig`). The window's own name, which holds
    // its pid, is where the link points.
    return resolveLink(sock, &pane_socket_buf);
}

var pane_socket_buf: [std.fs.max_path_bytes]u8 = undefined;

/// Where `path` leads when it's a link, else `path`.
fn resolveLink(path: []const u8, buf: []u8) []const u8 {
    return sys.realpath(std.Io.Dir.cwd(), path, buf) catch path;
}

fn socketDir() []const u8 {
    return posix.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
}

/// Ask every window with a socket in `dir`. Sorted by project name, so a bar's
/// list stays put; windows that didn't say go last.
fn collect(arena: std.mem.Allocator, dir_path: []const u8) ![]control.Status {
    var list: std.ArrayListUnmanaged(control.Status) = .empty;
    var dir = std.Io.Dir.openDirAbsolute(sys.io(), dir_path, .{ .iterate = true }) catch return list.items;
    defer dir.close(sys.io());
    var it = dir.iterate();
    while (try it.next(sys.io())) |entry| {
        const pid = control.socketPid(entry.name) orelse continue;
        if (entry.kind != .unix_domain_socket and entry.kind != .unknown) continue;
        const path = try std.fs.path.join(arena, &.{ dir_path, entry.name });
        if (askStatus(arena, path, pid)) |s| try list.append(arena, s);
    }
    std.mem.sort(control.Status, list.items, {}, before);
    return list.items;
}

fn before(_: void, x: control.Status, y: control.Status) bool {
    if ((x.name.len == 0) != (y.name.len == 0)) return x.name.len != 0;
    return switch (std.ascii.orderIgnoreCase(x.name, y.name)) {
        .lt => true,
        .gt => false,
        .eq => x.pid < y.pid,
    };
}

/// The window at `path`, or null when nothing listens there (a socket left by
/// a window that died). A window that doesn't answer, or answers with
/// something else, is reported with only its pid.
fn askStatus(arena: std.mem.Allocator, path: []const u8, pid: i32) ?control.Status {
    const reply = ask(arena, path, "status\n", answer_timeout_ms) catch |e| switch (e) {
        error.NoWindow => return null,
        else => return .{ .pid = pid },
    };
    const line = std.mem.trim(u8, reply, " \t\r\n");
    if (line.len == 0) return .{ .pid = pid };
    return control.Status.parse(arena, line) catch .{ .pid = pid };
}

/// Send `request` to the socket at `path` and read the reply until the window
/// closes the connection. Each send and read gets `timeout_ms`.
fn ask(arena: std.mem.Allocator, path: []const u8, request: []const u8, timeout_ms: u32) ![]u8 {
    const addr = posix.UnixAddress.init(path) catch return error.NoWindow;
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0) catch return error.NoWindow;
    defer posix.close(fd);
    const timeout: posix.timeval = .{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast(timeout_ms % 1000 * 1000),
    };
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch {};
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch {};
    posix.connect(fd, addr.any(), addr.len()) catch return error.NoWindow;
    var sent: usize = 0;
    while (sent < request.len) {
        // NOSIGNAL: a window that hangs up first must not kill us with SIGPIPE.
        sent += try posix.send(fd, request[sent..], posix.MSG.NOSIGNAL);
    }

    var reply: std.ArrayListUnmanaged(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (reply.items.len < max_reply) {
        const n = try posix.read(fd, &buf);
        if (n == 0) break;
        try reply.appendSlice(arena, buf[0..n]);
    }
    return reply.items;
}

/// The windows whose panes run on without them, in the session server
/// under `runtime_dir`.
fn keptWindows(a: std.mem.Allocator, runtime_dir: []const u8) []const kept_windows.Kept {
    return kept_windows.list(a, runtime_dir, kept_windows.system) catch &.{};
}

/// The windows as one line of JSON, plus `closed`, how many windows
/// `roost close --all` saved for `roost reopen`, and `kept`, the projects
/// whose panes run on without a window, when there are any, each with what
/// its agent is doing. The bar widget uses them to offer a reopen.
fn writeJson(out: *std.Io.Writer, windows: []const control.Status, closed: usize, kept: []const kept_windows.Kept) std.Io.Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = out };
    try jw.beginObject();
    try jw.objectField("windows");
    try jw.write(windows);
    if (closed > 0) {
        try jw.objectField("closed");
        try jw.write(closed);
    }
    if (kept.len > 0) {
        try jw.objectField("kept");
        try jw.beginArray();
        for (kept) |k| try jw.write(.{ .project = k.project, .name = std.fs.path.basename(k.project), .state = k.state, .task = k.task });
        try jw.endArray();
    }
    try jw.endObject();
    try out.writeByte('\n');
}

/// How many windows are saved for `roost reopen`, leaving out the projects
/// in `kept`, which are counted there.
fn closedCount(a: std.mem.Allocator, kept: []const kept_windows.Kept) usize {
    const path = closedFile(a) orelse return 0;
    var projects: std.ArrayListUnmanaged([]const u8) = .empty;
    for (resume_core.loadClosed(a, path).windows) |w| projects.append(a, w.project) catch {};
    return (kept_windows.without(a, projects.items, kept) catch projects.items).len;
}

fn writeTexts(out: *std.Io.Writer, windows: []const control.Status, kept: []const kept_windows.Kept) std.Io.Writer.Error!void {
    if (windows.len == 0 and kept.len == 0) return out.writeAll("No Roost windows are running.\n");
    for (windows) |w| try writeText(out, w);
    for (kept) |k| {
        try out.print("↺ {s} — ", .{std.fs.path.basename(k.project)});
        const words = stateWords(k.state);
        if (words.len > 0 and k.task.len > 0)
            try out.print("{s}: {s}, ", .{ words, k.task })
        else if (words.len > 0)
            try out.print("{s}, ", .{words});
        try out.writeAll("running without a window\n");
    }
    if (kept.len > 0) try out.writeAll("Open the project again, or run roost reopen, to get its panes back.\n");
}

/// One window as a line of text, with the same glyphs as the window title,
/// and its agent's task after the state.
fn writeText(out: *std.Io.Writer, w: control.Status) std.Io.Writer.Error!void {
    if (w.name.len == 0) {
        return out.print("  Roost window {d}: no status. If it's an older build, reload it.\n", .{w.pid});
    }
    const glyph = switch (w.state) {
        .needs_input => "🔔",
        .done => "✓",
        .working => "●",
        .idle, .unknown => " ",
    };
    try out.print("{s} {s}", .{ glyph, w.name });
    if (w.branch.len > 0) try out.print(" · {s}", .{w.branch});
    const words = stateWords(w.state);
    if (words.len > 0 and w.task.len > 0)
        try out.print(" — {s}: {s}", .{ words, w.task })
    else if (words.len > 0 or w.task.len > 0)
        try out.print(" — {s}{s}", .{ words, w.task });
    try out.writeByte('\n');
}

/// An agent state in words, or "" when it's unknown.
fn stateWords(state: control.State) []const u8 {
    return switch (state) {
        .needs_input => "needs you",
        .done => "done",
        .working => "working",
        .idle => "idle",
        .unknown => "",
    };
}

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/cli.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "options: flags, help, and mistakes" {
    try testing.expectEqual(Options{}, parseOptions(&.{}).run);
    try testing.expectEqual(Options{ .all = true, .json = true, .watch = true }, parseOptions(&.{ "--watch", "--json", "--all" }).run);
    try testing.expect(parseOptions(&.{"--help"}) == .help);
    try testing.expectEqualStrings("--al", parseOptions(&.{"--al"}).bad);
    try testing.expectEqualStrings("--watch", parseOptions(&.{"--watch"}).bad);
    try testing.expect(isCommand("status"));
    try testing.expect(isCommand("scratch"));
    try testing.expect(isCommand("handoff"));
    try testing.expect(isCommand("pr"));
    try testing.expect(isCommand("output"));
    try testing.expect(isCommand("run"));
    try testing.expect(isCommand("open"));
    try testing.expect(isCommand("shell"));
    try testing.expect(isCommand("send"));
    try testing.expect(!isCommand("--class=dev.scottzirkel.Roost"));
}

test "text: glyphs, branches, tasks, and a window that didn't say" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeTexts(&w, &.{
        .{ .pid = 1, .name = "roost", .branch = "main", .state = .needs_input, .task = "Fix login redirect" },
        .{ .pid = 2, .name = "notes", .state = .idle },
        .{ .pid = 3, .name = "app", .branch = "fix", .state = .unknown },
        .{ .pid = 5, .name = "site", .state = .unknown, .task = "Add tests" },
        .{ .pid = 4 },
    }, &.{});
    try testing.expectEqualStrings(
        \\🔔 roost · main — needs you: Fix login redirect
        \\  notes — idle
        \\  app · fix
        \\  site — Add tests
        \\  Roost window 4: no status. If it's an older build, reload it.
        \\
    , w.buffered());

    var empty: std.Io.Writer = .fixed(&buf);
    try writeTexts(&empty, &.{}, &.{});
    try testing.expectEqualStrings("No Roost windows are running.\n", empty.buffered());

    // Panes that run on without their window, with what their agent does
    // when the server says.
    const kept = [_]kept_windows.Kept{
        .{ .project = "/home/me/app", .key = "aaaaaaaaaaaaaaaa".* },
        .{ .project = "/home/me/site", .key = "bbbbbbbbbbbbbbbb".*, .state = .needs_input, .task = "Fix login" },
        .{ .project = "/home/me/web", .key = "cccccccccccccccc".*, .state = .working },
    };
    var k: std.Io.Writer = .fixed(&buf);
    try writeTexts(&k, &.{.{ .pid = 2, .name = "notes", .state = .idle }}, &kept);
    try testing.expectEqualStrings(
        \\  notes — idle
        \\↺ app — running without a window
        \\↺ site — needs you: Fix login, running without a window
        \\↺ web — working, running without a window
        \\Open the project again, or run roost reopen, to get its panes back.
        \\
    , k.buffered());
}

/// A pretend window: answers one connection on `fd` with `reply` when the
/// request is `want`, or closes without a word when `reply` is empty, the way
/// an older Roost does.
fn fakeWindow(fd: posix.socket_t, want: []const u8, reply: []const u8) void {
    const conn = posix.accept(fd, null, null, posix.SOCK.CLOEXEC) catch return;
    defer posix.close(conn);
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len and std.mem.indexOfScalar(u8, buf[0..n], '\n') == null) {
        const got = posix.read(conn, buf[n..]) catch return;
        if (got == 0) break;
        n += got;
    }
    if (!std.mem.eql(u8, buf[0..n], want)) return;
    _ = posix.write(conn, reply) catch {};
}

fn listen(path: []const u8) !posix.socket_t {
    const addr = try posix.UnixAddress.init(path);
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    errdefer posix.close(fd);
    try posix.bind(fd, addr.any(), addr.len());
    try posix.listen(fd, 1);
    return fd;
}

test "collect: windows that answer, an older one, and dead sockets" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    // Socket paths max out at 108 bytes; skip on a machine with a deep temp dir.
    if (dir.len + "/roost-1234.sock".len >= 108) return error.SkipZigTest;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = struct {
        fn f(al: std.mem.Allocator, d: []const u8, name: []const u8) []const u8 {
            return std.fs.path.join(al, &.{ d, name }) catch unreachable;
        }
    }.f;

    const zed = try listen(at(a, dir, "roost-11.sock"));
    defer posix.close(zed);
    const app = try listen(at(a, dir, "roost-22.sock"));
    defer posix.close(app);
    const old = try listen(at(a, dir, "roost-33.sock"));
    defer posix.close(old);
    // Bound but never listening: what a window that died leaves behind.
    const dead = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(dead);
    const dead_addr = try posix.UnixAddress.init(at(a, dir, "roost-44.sock"));
    try posix.bind(dead, dead_addr.any(), dead_addr.len());
    // Not a window's socket at all.
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "roost-55.sock.txt", .data = "" });

    const threads = [_]std.Thread{
        try .spawn(.{}, fakeWindow, .{ zed, "status\n", "{\"pid\":11,\"project\":\"/z/zed\",\"name\":\"zed\",\"branch\":\"main\",\"state\":\"working\",\"task\":\"Fix login redirect\"}\n" }),
        try .spawn(.{}, fakeWindow, .{ app, "status\n", "{\"pid\":22,\"project\":\"/a/App\",\"name\":\"App\",\"branch\":\"\",\"state\":\"needs-input\"}\n" }),
        try .spawn(.{}, fakeWindow, .{ old, "status\n", "" }),
    };
    defer for (threads) |t| t.join();

    const windows = try collect(a, dir);
    try testing.expectEqual(@as(usize, 3), windows.len);
    try testing.expectEqualStrings("App", windows[0].name);
    try testing.expectEqual(control.State.needs_input, windows[0].state);
    try testing.expectEqualStrings("zed", windows[1].name);
    try testing.expectEqualStrings("main", windows[1].branch);
    try testing.expectEqualStrings("Fix login redirect", windows[1].task);
    try testing.expectEqualStrings("", windows[0].task);
    try testing.expectEqual(@as(i32, 33), windows[2].pid);
    try testing.expectEqual(control.State.unknown, windows[2].state);

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeJson(&w, windows[2..], 0, &.{});
    try testing.expectEqualStrings(
        \\{"windows":[{"pid":33,"project":"","name":"","branch":"","state":"unknown","task":""}]}
        \\
    , w.buffered());
    var w2: std.Io.Writer = .fixed(&buf);
    try writeJson(&w2, &.{}, 3, &.{});
    try testing.expectEqualStrings("{\"windows\":[],\"closed\":3}\n", w2.buffered());
    const kept = [_]kept_windows.Kept{.{ .project = "/home/me/app", .key = "aaaaaaaaaaaaaaaa".*, .state = .working, .task = "Fix login" }};
    var w3: std.Io.Writer = .fixed(&buf);
    try writeJson(&w3, &.{}, 0, &kept);
    try testing.expectEqualStrings("{\"windows\":[],\"kept\":[{\"project\":\"/home/me/app\",\"name\":\"app\",\"state\":\"working\",\"task\":\"Fix login\"}]}\n", w3.buffered());
}

/// Run `roost scratch` with `args` against a fake window that wants `want`
/// and answers `reply`. Returns the exit code; output lands in `out`/`err`.
fn scratchAgainst(
    args: []const [:0]const u8,
    stdin: ?*std.Io.Reader,
    want: []const u8,
    reply: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) !u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ dir, "roost-1.sock" });
    const fd = try listen(path);
    defer posix.close(fd);
    const t = try std.Thread.spawn(.{}, fakeWindow, .{ fd, want, reply });
    defer t.join();
    return scratch(a, args, path, stdin, out, err);
}

test "agent-stopped: prints the window's conversation, and only an id" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ dir, "roost-1.sock" });
    const fd = try listen(path);
    defer posix.close(fd);
    const want = "agent-stopped {\"pane\":3,\"restarting\":false}\n";
    const cases = .{
        .{ "{\"text\":\"abc-123\",\"heard\":true}\n", "abc-123\n", @as(u8, 0) },
        // Its hooks never reported: it never got going.
        .{ "{\"text\":\"abc-123\",\"heard\":false}\n", "abc-123\n", @as(u8, 3) },
        .{ "{\"text\":\"\",\"heard\":true}\n", "", @as(u8, 0) },
        .{ "{\"text\":\"$(rm -rf ~)\",\"heard\":true}\n", "", @as(u8, 0) },
        // An older window closes without a word.
        .{ "", "", @as(u8, 1) },
    };
    inline for (cases) |c| {
        const t = try std.Thread.spawn(.{}, fakeWindow, .{ fd, want, c[0] });
        var buf: [64]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        const code = agentStopped(a, &.{}, path, 3, &out);
        t.join();
        try testing.expectEqual(c[2], code);
        try testing.expectEqualStrings(c[1], out.buffered());
    }
    // Outside a pane, nothing to ask.
    var buf: [8]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try testing.expectEqual(@as(u8, 1), agentStopped(a, &.{}, null, 3, &out));
    try testing.expectEqual(@as(u8, 1), agentStopped(a, &.{}, path, 0, &out));
    try testing.expectEqual(@as(u8, 2), agentStopped(a, &.{"--now"}, path, 3, &out));
    // Once the question is answered.
    const t = try std.Thread.spawn(.{}, fakeWindow, .{ fd, "agent-stopped {\"pane\":3,\"restarting\":true}\n", "{\"ok\":true}\n" });
    const code = agentStopped(a, &.{"--restarting"}, path, 3, &out);
    t.join();
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("", out.buffered());
}

/// Run `roost handoff` like `scratchAgainst`.
fn handoffAgainst(
    args: []const [:0]const u8,
    stdin: ?*std.Io.Reader,
    want: []const u8,
    reply: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) !u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ dir, "roost-1.sock" });
    const fd = try listen(path);
    defer posix.close(fd);
    const t = try std.Thread.spawn(.{}, fakeWindow, .{ fd, want, reply });
    defer t.join();
    return handoffCmd(a, args, path, 7, stdin, out, err);
}

test "handoff: save sends stdin with the pane, and prints the window's answer" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var in: std.Io.Reader = .fixed("\n## Where things stand\n\n- done\n\n");
    const code = try handoffAgainst(&.{"save"}, &in, "handoff-save {\"text\":\"## Where things stand\\n\\n- done\",\"pane\":7}\n", "{\"ok\":true,\"text\":\"Saved the handoff to /s/h.md.\"}\n", &out, &err);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("Saved the handoff to /s/h.md.\n", out.buffered());
    try testing.expectEqualStrings("", err.buffered());
}

/// Run `roost pr` like `handoffAgainst`.
fn prAgainst(
    args: []const [:0]const u8,
    stdin: ?*std.Io.Reader,
    want: []const u8,
    reply: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) !u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ dir, "roost-1.sock" });
    const fd = try listen(path);
    defer posix.close(fd);
    const t = try std.Thread.spawn(.{}, fakeWindow, .{ fd, want, reply });
    defer t.join();
    return prCmd(a, args, path, 7, stdin, out, err);
}

test "pr: starts the pull request for this pane, and prints the window's answer" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const code = try prAgainst(&.{}, null, "pr {\"pane\":7}\n", "{\"ok\":true,\"text\":\"Asked the agent to draft it.\"}\n", &out, &err);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("Asked the agent to draft it.\n", out.buffered());
}

test "pr draft: flags and the body on stdin go to the window, trimmed" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var in: std.Io.Reader = .fixed("\n## Why\n\nIt broke.\n");
    const code = try prAgainst(&.{ "draft", "--title", " Fix login ", "--commit=Fix login\n\nDetails" }, &in, "pr-draft {\"title\":\"Fix login\",\"body\":\"## Why\\n\\nIt broke.\",\"commit\":\"Fix login\\n\\nDetails\",\"pane\":7}\n", "{\"ok\":true,\"text\":\"Showing it.\"}\n", &out, &err);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("Showing it.\n", out.buffered());
}

test "pr draft: --body wins over stdin" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var in: std.Io.Reader = .fixed("from stdin");
    const code = try prAgainst(&.{ "draft", "--title=T", "--body", "from the flag" }, &in, "pr-draft {\"title\":\"T\",\"body\":\"from the flag\",\"commit\":\"\",\"pane\":7}\n", "{\"ok\":true}\n", &out, &err);
    try testing.expectEqual(@as(u8, 0), code);
}

test "pr: mistakes are caught before asking a window" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out_buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [2048]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 2), prCmd(a, &.{"draft"}, "/nonexistent", 1, null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "no title") != null);
    try testing.expectEqual(@as(u8, 2), prCmd(a, &.{ "draft", "--title" }, "/nonexistent", 1, null, &out, &err));
    try testing.expectEqual(@as(u8, 2), prCmd(a, &.{ "draft", "--titel", "x" }, "/nonexistent", 1, null, &out, &err));
    try testing.expectEqual(@as(u8, 2), prCmd(a, &.{"open"}, "/nonexistent", 1, null, &out, &err));
    try testing.expectEqual(@as(u8, 1), prCmd(a, &.{ "draft", "--title", "a\nb" }, "/nonexistent", 1, null, &out, &err));
    try testing.expectEqual(@as(u8, 0), prCmd(a, &.{"--help"}, "/nonexistent", 1, null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "Ctrl+Shift+O") != null);
    // Outside a Roost pane there's no window to ask.
    try testing.expectEqual(@as(u8, 1), prCmd(a, &.{}, null, 0, null, &out, &err));
}

test "handoff: mistakes are caught before asking a window" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out_buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [2048]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    // No stdin: say how.
    try testing.expectEqual(@as(u8, 2), handoffCmd(a, &.{"save"}, "/nonexistent", 1, null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "pipe the handoff in") != null);
    err.end = 0;
    var blank: std.Io.Reader = .fixed(" \n ");
    try testing.expectEqual(@as(u8, 1), handoffCmd(a, &.{"save"}, "/nonexistent", 1, &blank, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "is empty") != null);
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), handoffCmd(a, &.{}, "/nonexistent", 1, null, &out, &err));
    try testing.expectEqual(@as(u8, 2), handoffCmd(a, &.{"show"}, "/nonexistent", 1, null, &out, &err));
    try testing.expectEqual(@as(u8, 0), handoffCmd(a, &.{"--help"}, "/nonexistent", 1, null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "Start Fresh from Handoff") != null);
    // Outside Roost: no window to keep it with.
    err.end = 0;
    var text: std.Io.Reader = .fixed("## Next");
    try testing.expectEqual(@as(u8, 1), handoffCmd(a, &.{"save"}, null, 0, &text, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "not in a Roost pane") != null);
}

test "scratch: read prints the text, ending in a newline" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const code = try scratchAgainst(&.{"read"}, null, "scratch-read\n", "{\"text\":\"# Notes\\n\\n- one\"}\n", &out, &err);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("# Notes\n\n- one\n", out.buffered());
    try testing.expectEqualStrings("", err.buffered());
}

test "scratch: append sends stdin, or the arguments" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var in: std.Io.Reader = .fixed("## Plan\n\n- ship\n");
    try testing.expectEqual(@as(u8, 0), try scratchAgainst(&.{"append"}, &in, "scratch-append {\"text\":\"## Plan\\n\\n- ship\\n\"}\n", "{\"ok\":true}\n", &out, &err));
    try testing.expectEqual(@as(u8, 0), try scratchAgainst(&.{ "append", "fix", "it" }, null, "scratch-append {\"text\":\"fix it\"}\n", "{\"ok\":true}\n", &out, &err));
    try testing.expectEqualStrings("", out.buffered());
    try testing.expectEqualStrings("", err.buffered());
}

test "scratch: replace sends the new text, and clear sends none" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var in: std.Io.Reader = .fixed("## Next\n");
    try testing.expectEqual(@as(u8, 0), try scratchAgainst(&.{"replace"}, &in, "scratch-replace {\"text\":\"## Next\\n\"}\n", "{\"ok\":true,\"backup\":\"/p/old.md\"}\n", &out, &err));
    try testing.expectEqualStrings("roost scratch: saved the old notes to /p/old.md\n", err.buffered());
    err.end = 0;
    // Nothing to back up (an empty Scratchpad), so nothing to say.
    try testing.expectEqual(@as(u8, 0), try scratchAgainst(&.{"clear"}, null, "scratch-replace {\"text\":\"\"}\n", "{\"ok\":true}\n", &out, &err));
    try testing.expectEqualStrings("", err.buffered());

    // An empty replace would clear by accident, so it takes `clear` to do that.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var blank: std.Io.Reader = .fixed("\n");
    try testing.expectEqual(@as(u8, 1), scratch(arena.allocator(), &.{"replace"}, "/nonexistent", &blank, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "use roost scratch clear") != null);
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), scratch(arena.allocator(), &.{ "clear", "all" }, "/nonexistent", null, &out, &err));
}

test "scratch: the window's error, an older window, and mistakes" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);

    try testing.expectEqual(@as(u8, 1), try scratchAgainst(&.{"read"}, null, "scratch-read\n", "{\"error\":\"no pad\"}\n", &out, &err));
    try testing.expectEqualStrings("roost scratch: no pad\n", err.buffered());

    err.end = 0;
    try testing.expectEqual(@as(u8, 1), try scratchAgainst(&.{"read"}, null, "scratch-read\n", "", &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "reload it") != null);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), scratch(a, &.{"append"}, "/nonexistent", null, &out, &err));
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), scratch(a, &.{"wipe"}, "/nonexistent", null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "unknown command 'wipe'") != null);
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), scratch(a, &.{ "read", "more" }, "/nonexistent", null, &out, &err));
    err.end = 0;
    try testing.expectEqual(@as(u8, 1), scratch(a, &.{ "append", " " }, "/nonexistent", null, &out, &err));
    try testing.expectEqualStrings("roost scratch append: nothing to add.\n", err.buffered());
    err.end = 0;
    try testing.expectEqual(@as(u8, 1), scratch(a, &.{ "append", "caf\xe9" }, "/nonexistent", null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "isn't text") != null);
    err.end = 0;
    try testing.expectEqual(@as(u8, 1), scratch(a, &.{"read"}, null, null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "not in a Roost pane") != null);
    try testing.expectEqualStrings("", out.buffered());
}

/// Which new command `commandAgainst` runs.
const Cmd = enum { output, run, open, shell };

/// Run `roost <cmd> args` against a fake window that wants `want` and answers
/// `reply`. `open` resolves paths against the fake window's temp directory,
/// where `file` (if any) is created first. `{dir}` in `want` stands for that
/// directory.
fn commandAgainst(
    cmd: Cmd,
    args: []const [:0]const u8,
    file: ?[]const u8,
    want: []const u8,
    reply: []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) !u8 {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1.sock".len >= 108) return error.SkipZigTest;
    if (file) |f| try tmp.dir.writeFile(sys.io(), .{ .sub_path = f, .data = "x\n" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ dir, "roost-1.sock" });
    const fd = try listen(path);
    defer posix.close(fd);
    const wanted = try std.mem.replaceOwned(u8, a, want, "{dir}", dir);
    const t = try std.Thread.spawn(.{}, fakeWindow, .{ fd, wanted, reply });
    defer t.join();
    return switch (cmd) {
        .output => output(a, args, path, out, err),
        .run => runAction(a, args, path, 3, out, err),
        .open => open(a, args, path, dir, out, err),
        .shell => shell(a, args, path, 3, out, err),
    };
}

test "shell: types a command, or waits and passes on its exit code" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);

    // One quoted argument goes as it is; --wait may follow the command.
    try testing.expectEqual(@as(u8, 2), try commandAgainst(.shell, &.{ "make test | tail -n 3", "--wait" }, null,
        \\shell {"command":"make test | tail -n 3","wait":true,"pane":3}
        \\
    , "{\"code\":2,\"text\":\"FAIL x\"}\n", &out, &err));
    try testing.expectEqualStrings("FAIL x\n", out.buffered());
    try testing.expectEqualStrings("roost shell: it failed (exit 2).\n", err.buffered());

    // Words are joined; a dash after the command is the command's.
    out.end = 0;
    err.end = 0;
    try testing.expectEqual(@as(u8, 0), try commandAgainst(.shell, &.{ "ls", "-la" }, null,
        \\shell {"command":"ls -la","wait":false,"pane":3}
        \\
    , "{\"ok\":true}\n", &out, &err));
    try testing.expectEqualStrings("", out.buffered());
    try testing.expectEqualStrings("roost shell: running it in the Shell pane.\n", err.buffered());

    // After --, even --wait is part of the command.
    err.end = 0;
    try testing.expectEqual(@as(u8, 0), try commandAgainst(.shell, &.{ "--", "grep", "--wait", "f" }, null,
        \\shell {"command":"grep --wait f","wait":false,"pane":3}
        \\
    , "{\"ok\":true}\n", &out, &err));

    // A busy pane: the window says why.
    err.end = 0;
    try testing.expectEqual(@as(u8, 1), try commandAgainst(.shell, &.{"make"}, null,
        \\shell {"command":"make","wait":false,"pane":3}
        \\
    , "{\"error\":\"The Shell pane is running something.\"}\n", &out, &err));
    try testing.expectEqualStrings("roost shell: The Shell pane is running something.\n", err.buffered());

    // The window went away before answering a waited command.
    err.end = 0;
    try testing.expectEqual(@as(u8, 1), try commandAgainst(.shell, &.{ "--wait", "make" }, null,
        \\shell {"command":"make","wait":true,"pane":3}
        \\
    , "", &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "before the command finished") != null);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), shell(a, &.{}, "/nonexistent", 0, &out, &err));
    try testing.expectEqual(@as(u8, 2), shell(a, &.{ "--wait", " " }, "/nonexistent", 0, &out, &err));
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), shell(a, &.{ "--wiat", "make" }, "/nonexistent", 0, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "unknown option '--wiat'") != null);
    out.end = 0;
    try testing.expectEqual(@as(u8, 0), shell(a, &.{"--help"}, "/nonexistent", 0, &out, &err));
    try testing.expect(std.mem.startsWith(u8, out.buffered(), "usage: roost shell"));
}

test "output: the target's words, the line count, and what the window says" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 0), try commandAgainst(.output, &.{ "-n", "5", "Run", "tests" }, null,
        \\output {"target":"Run tests","lines":5}
        \\
    , "{\"text\":\"FAIL x\",\"code\":1}\n", &out, &err));
    try testing.expectEqualStrings("FAIL x\n", out.buffered());
    try testing.expectEqualStrings("roost output: \"Run tests\" failed (exit 1).\n", err.buffered());

    out.end = 0;
    err.end = 0;
    try testing.expectEqual(@as(u8, 0), try commandAgainst(.output, &.{"shell"}, null,
        \\output {"target":"shell","lines":50}
        \\
    , "{\"text\":\"$ make\\nok\\n\"}\n", &out, &err));
    try testing.expectEqualStrings("$ make\nok\n", out.buffered());
    try testing.expectEqualStrings("", err.buffered());

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), output(arena.allocator(), &.{}, "/nonexistent", &out, &err));
    try testing.expectEqual(@as(u8, 2), output(arena.allocator(), &.{ "shell", "-n", "lots" }, "/nonexistent", &out, &err));
}

test "run: lists actions, starts one, or waits and passes on its exit code" {
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [256]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);

    try testing.expectEqual(@as(u8, 0), try commandAgainst(.run, &.{}, null, "actions\n", "{\"labels\":[\"Run tests\",\"Lint\"]}\n", &out, &err));
    try testing.expectEqualStrings("Run tests\nLint\n", out.buffered());

    out.end = 0;
    try testing.expectEqual(@as(u8, 3), try commandAgainst(.run, &.{ "Run", "tests", "--wait" }, null,
        \\run {"label":"Run tests","wait":true,"pane":3}
        \\
    , "{\"code\":3,\"text\":\"1 failed\"}\n", &out, &err));
    try testing.expectEqualStrings("1 failed\n", out.buffered());
    try testing.expectEqualStrings("roost run: \"Run tests\" failed (exit 3).\n", err.buffered());

    out.end = 0;
    err.end = 0;
    try testing.expectEqual(@as(u8, 0), try commandAgainst(.run, &.{"Lint"}, null,
        \\run {"label":"Lint","wait":false,"pane":3}
        \\
    , "{\"ok\":true}\n", &out, &err));
    try testing.expectEqualStrings("", out.buffered());
    try testing.expectEqualStrings("roost run: started \"Lint\".\n", err.buffered());

    err.end = 0;
    try testing.expectEqual(@as(u8, 1), try commandAgainst(.run, &.{"Deploy"}, null,
        \\run {"label":"Deploy","wait":false,"pane":3}
        \\
    , "{\"error\":\"There's no action named \\\"Deploy\\\".\"}\n", &out, &err));
    try testing.expectEqualStrings("roost run: There's no action named \"Deploy\".\n", err.buffered());

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(@as(u8, 2), runAction(arena.allocator(), &.{"--wait"}, "/nonexistent", 0, &out, &err));
    try testing.expectEqual(@as(u8, 2), runAction(arena.allocator(), &.{ "Lint", "--force" }, "/nonexistent", 0, &out, &err));
}

test "open: resolves the file against the caller's directory, with its line" {
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);

    try testing.expectEqual(@as(u8, 0), try commandAgainst(.open, &.{"a.zig:42:7"}, "a.zig",
        \\open {"path":"{dir}/a.zig","line":42,"col":7}
        \\
    , "{\"ok\":true}\n", &out, &err));
    // A name that really has a colon and digits in it.
    try testing.expectEqual(@as(u8, 0), try commandAgainst(.open, &.{"log:12"}, "log:12",
        \\open {"path":"{dir}/log:12","line":0,"col":0}
        \\
    , "{\"ok\":true}\n", &out, &err));
    try testing.expectEqualStrings("", err.buffered());

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // A missing file is caught before the window is asked.
    try testing.expectEqual(@as(u8, 1), open(arena.allocator(), &.{"missing.zig:3"}, "/nonexistent", "/nonexistent-dir", &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "there's no file at /nonexistent-dir/missing.zig") != null);
    try testing.expectEqual(@as(u8, 2), open(arena.allocator(), &.{}, "/nonexistent", "/", &out, &err));
    try testing.expectEqual(@as(u8, 2), open(arena.allocator(), &.{ "a", "b" }, "/nonexistent", "/", &out, &err));
}

/// A pretend window that answers several connections in turn: each pair is
/// the request it wants and its answer.
fn fakeWindowSeq(fd: posix.socket_t, turns: []const [2][]const u8) void {
    for (turns) |t| fakeWindow(fd, t[0], t[1]);
}

fn alwaysGone(_: i32) bool {
    return true;
}

/// What the fake reopener was asked to do.
var test_reopen_now = false;
var test_reopen_after: ?i32 = null;

fn fakeReopenNow(_: std.mem.Allocator, out: *std.Io.Writer, _: *std.Io.Writer) u8 {
    test_reopen_now = true;
    out.writeAll("  Opened app.\n") catch {};
    return 0;
}

fn fakeReopenLater(_: std.mem.Allocator, pid: i32) bool {
    test_reopen_after = pid;
    return true;
}

fn failReopenLater(_: std.mem.Allocator, _: i32) bool {
    return false;
}

const fake_reopener: Reopener = .{ .now = fakeReopenNow, .later = fakeReopenLater };

/// Window 11 is on workspace 3; the desktop doesn't know about the rest.
fn fakeWhere(a: std.mem.Allocator) hypr.Workspaces {
    var map: hypr.Workspaces = .empty;
    map.put(a, 11, "3") catch {};
    return map;
}

test "close --all: asks, saves the projects, and closes the caller's window last" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1234.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const one = try listen(try std.fs.path.join(a, &.{ dir, "roost-11.sock" }));
    defer posix.close(one);
    const two = try listen(try std.fs.path.join(a, &.{ dir, "roost-22.sock" }));
    defer posix.close(two);
    const threads = [_]std.Thread{
        try .spawn(.{}, fakeWindowSeq, .{ one, &[_][2][]const u8{
            .{ "status\n", "{\"pid\":11,\"project\":\"/p/app\",\"name\":\"app\",\"branch\":\"main\",\"state\":\"working\"}\n" },
            .{ "close\n", "{\"ok\":true}\n" },
        } }),
        try .spawn(.{}, fakeWindowSeq, .{ two, &[_][2][]const u8{
            .{ "status\n", "{\"pid\":22,\"project\":\"/p/zed\",\"name\":\"zed\",\"branch\":\"\",\"state\":\"idle\"}\n" },
            .{ "close\n", "{\"ok\":true}\n" },
        } }),
    };
    defer for (threads) |t| t.join();

    const file = try std.fs.path.join(a, &.{ dir, "state", "roost", "closed-windows.json" });
    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var tty: std.Io.Reader = .fixed("y\n");
    const own = try std.fs.path.join(a, &.{ dir, "roost-11.sock" });
    try testing.expectEqual(@as(u8, 0), closeAll(a, &.{"--all"}, dir, own, file, &tty, &out, &err, alwaysGone, fakeWhere, fake_reopener));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "Close these windows?") != null);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "Closing 2 Roost windows.") != null);
    // The caller's own window closes too, ending its shell, so reopen from elsewhere.
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "opening Roost from your launcher") != null);
    try testing.expectEqualStrings("", err.buffered());
    const saved = try std.Io.Dir.cwd().readFileAlloc(sys.io(), file, a, .limited(4096));
    try testing.expectEqualStrings("{\"windows\":[{\"project\":\"/p/app\",\"workspace\":\"3\"},{\"project\":\"/p/zed\",\"workspace\":\"\"}]}\n", saved);
}

/// Two fake windows, app (11) and zed (22), in a temp dir. Each answers
/// `status`, then `close` unless `closes` is false for it.
const TwoWindows = struct {
    tmp: std.testing.TmpDir,
    dir: []const u8,
    fds: [2]posix.socket_t,
    threads: [2]std.Thread,

    fn start(a: std.mem.Allocator, closes: [2]bool) !TwoWindows {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try a.dupe(u8, try sys.realpath(tmp.dir, ".", &dir_buf));
        if (dir.len + "/roost-1234.sock".len >= 108) return error.SkipZigTest;
        const replies = [2][]const u8{
            "{\"pid\":11,\"project\":\"/p/app\",\"name\":\"app\",\"branch\":\"main\",\"state\":\"working\"}\n",
            "{\"pid\":22,\"project\":\"/p/zed\",\"name\":\"zed\",\"branch\":\"\",\"state\":\"idle\"}\n",
        };
        var t: TwoWindows = .{ .tmp = tmp, .dir = dir, .fds = undefined, .threads = undefined };
        for (0..2) |i| {
            t.fds[i] = try listen(try std.fmt.allocPrint(a, "{s}/roost-{d}.sock", .{ dir, (i + 1) * 11 }));
            const turns = try a.alloc([2][]const u8, if (closes[i]) 2 else 1);
            turns[0] = .{ "status\n", replies[i] };
            if (closes[i]) turns[1] = .{ "close\n", "{\"ok\":true}\n" };
            t.threads[i] = try .spawn(.{}, fakeWindowSeq, .{ t.fds[i], turns });
        }
        return t;
    }

    fn stop(t: *TwoWindows) void {
        for (t.threads) |th| th.join();
        for (t.fds) |fd| posix.close(fd);
        t.tmp.cleanup();
    }
};

test "close --all --reopen: from a pane, a reopen that outlives its window" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try TwoWindows.start(a, .{ true, true });
    defer w.stop();
    test_reopen_now = false;
    test_reopen_after = null;

    const file = try std.fs.path.join(a, &.{ w.dir, "closed-windows.json" });
    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var tty: std.Io.Reader = .fixed("y\n");
    const own = try std.fs.path.join(a, &.{ w.dir, "roost-11.sock" });
    try testing.expectEqual(@as(u8, 0), closeAll(a, &.{ "--all", "--reopen" }, w.dir, own, file, &tty, &out, &err, alwaysGone, null, fake_reopener));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "Close and reopen these windows, with their conversations? [y/N] ") != null);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "Closing 2 Roost windows, this one last. Roost reopens them once it has closed.\n") != null);
    // The reopen waits for the caller's own window, since this process ends with it.
    try testing.expectEqual(@as(?i32, 11), test_reopen_after);
    try testing.expect(!test_reopen_now);
    try testing.expectEqualStrings("", err.buffered());
}

test "close --all --reopen: from outside Roost, reopens once they've closed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try TwoWindows.start(a, .{ true, true });
    defer w.stop();
    test_reopen_now = false;
    test_reopen_after = null;

    const file = try std.fs.path.join(a, &.{ w.dir, "closed-windows.json" });
    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 0), closeAll(a, &.{ "--all", "--reopen", "--yes" }, w.dir, null, file, null, &out, &err, alwaysGone, null, fake_reopener));
    try testing.expectEqualStrings("Closed 2 Roost windows. Reopening them:\n  Opened app.\n", out.buffered());
    try testing.expect(test_reopen_now);
    try testing.expectEqual(@as(?i32, null), test_reopen_after);
}

test "close --all --reopen: when the reopen can't start, the caller's window stays" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The caller's window (11) never gets a close.
    var w = try TwoWindows.start(a, .{ false, true });
    defer w.stop();

    const file = try std.fs.path.join(a, &.{ w.dir, "closed-windows.json" });
    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const own = try std.fs.path.join(a, &.{ w.dir, "roost-11.sock" });
    const failing: Reopener = .{ .now = fakeReopenNow, .later = failReopenLater };
    try testing.expectEqual(@as(u8, 1), closeAll(a, &.{ "--all", "--reopen", "--yes" }, w.dir, own, file, null, &out, &err, alwaysGone, null, failing));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "this window stays open. Run roost reopen here") != null);
    // The list is still saved, for that reopen.
    const saved = try std.Io.Dir.cwd().readFileAlloc(sys.io(), file, a, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, saved, "/p/zed") != null);
}

test "reload --all: says what each window will do, the caller's own last" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1234.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const one = try listen(try std.fs.path.join(a, &.{ dir, "roost-11.sock" }));
    defer posix.close(one);
    const two = try listen(try std.fs.path.join(a, &.{ dir, "roost-22.sock" }));
    defer posix.close(two);
    const old = try listen(try std.fs.path.join(a, &.{ dir, "roost-33.sock" }));
    defer posix.close(old);
    const threads = [_]std.Thread{
        try .spawn(.{}, fakeWindowSeq, .{ one, &[_][2][]const u8{
            .{ "status\n", "{\"pid\":11,\"project\":\"/p/app\",\"name\":\"app\",\"branch\":\"main\",\"state\":\"working\"}\n" },
            .{ "reload {\"now\":false,\"cancel\":false}\n", "{\"ok\":true,\"text\":\"Reloads once the agent finishes.\"}\n" },
        } }),
        try .spawn(.{}, fakeWindowSeq, .{ two, &[_][2][]const u8{
            .{ "status\n", "{\"pid\":22,\"project\":\"/p/zed\",\"name\":\"zed\",\"branch\":\"\",\"state\":\"idle\"}\n" },
            .{ "reload {\"now\":false,\"cancel\":false}\n", "{\"ok\":true,\"text\":\"Reloading now.\"}\n" },
        } }),
        // An older build reads neither request.
        try .spawn(.{}, fakeWindowSeq, .{ old, &[_][2][]const u8{
            .{ "status\n", "" },
            .{ "reload {\"now\":false,\"cancel\":false}\n", "" },
        } }),
    };
    defer for (threads) |t| t.join();

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const own = try std.fs.path.join(a, &.{ dir, "roost-11.sock" });
    try testing.expectEqual(@as(u8, 1), reload(a, &.{"--all"}, dir, own, &out, &err));
    try testing.expectEqualStrings("zed: Reloading now.\napp · main: Reloads once the agent finishes.\n", out.buffered());
    try testing.expectEqualStrings("window 33: didn't answer. It's an older Roost build: reload it by hand with Ctrl+Shift+Q.\n", err.buffered());
}

test "reload: needs a pane or --all, and not --now with --cancel" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 2), reload(arena.allocator(), &.{}, "/nonexistent", null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "Add --all") != null);
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), reload(arena.allocator(), &.{ "--now", "--cancel" }, "/nonexistent", null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "not both") != null);
}

test "close: needs --all, and --yes when there's no terminal; a no closes nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out_buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 2), closeAll(a, &.{}, "/nonexistent", null, null, null, &out, &err, alwaysGone, null, fake_reopener));
    try testing.expectEqual(@as(u8, 2), closeAll(a, &.{ "--all", "--force" }, "/nonexistent", null, null, null, &out, &err, alwaysGone, null, fake_reopener));
    // No windows: nothing to ask about.
    try testing.expectEqual(@as(u8, 0), closeAll(a, &.{"--all"}, "/nonexistent", null, null, null, &out, &err, alwaysGone, null, fake_reopener));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "No Roost windows are running.") != null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1234.sock".len >= 108) return error.SkipZigTest;
    const fd = try listen(try std.fs.path.join(a, &.{ dir, "roost-33.sock" }));
    defer posix.close(fd);
    const status_reply = "{\"pid\":33,\"project\":\"/p/x\",\"name\":\"x\",\"branch\":\"\",\"state\":\"idle\"}\n";
    const t = try std.Thread.spawn(.{}, fakeWindowSeq, .{ fd, &[_][2][]const u8{ .{ "status\n", status_reply }, .{ "status\n", status_reply } } });
    defer t.join();
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), closeAll(a, &.{"--all"}, dir, null, null, null, &out, &err, alwaysGone, null, fake_reopener));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "Add --yes") != null);
    out.end = 0;
    var no: std.Io.Reader = .fixed("n\n");
    try testing.expectEqual(@as(u8, 1), closeAll(a, &.{"--all"}, dir, null, null, &no, &out, &err, alwaysGone, null, fake_reopener));
    try testing.expect(std.mem.endsWith(u8, out.buffered(), "Nothing closed.\n"));
}

var placed_buf: [256]u8 = undefined;
var placed_log: std.Io.Writer = .fixed(&placed_buf);

const fake_placer: Placer = .{
    .before = struct {
        fn f(_: std.mem.Allocator, i: usize, name: []const u8, workspace: []const u8) void {
            placed_log.print("before {d} {s} {s};", .{ i, name, workspace }) catch {};
        }
    }.f,
    .after = struct {
        fn f(_: std.mem.Allocator, _: []const u8, placed: []const Placed) void {
            placed_log.print("after {d}", .{placed.len}) catch {};
            for (placed) |p| placed_log.print(" {s}@{s}", .{ std.fs.path.basename(p.project), p.workspace }) catch {};
            placed_log.writeAll(";") catch {};
        }
    }.f,
};

var launched: [4][]const u8 = undefined;
var launched_count: usize = 0;

fn fakeLaunch(a: std.mem.Allocator, project: []const u8) bool {
    launched[launched_count] = a.dupe(u8, project) catch return false;
    launched_count += 1;
    return true;
}

test "reopen: opens what isn't open, skips what's gone, then forgets the list" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-1234.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(sys.io(), "app");
    try tmp.dir.createDirPath(sys.io(), "site");
    const app = try std.fs.path.join(a, &.{ dir, "app" });
    const site = try std.fs.path.join(a, &.{ dir, "site" });
    const file = try std.fs.path.join(a, &.{ dir, "closed-windows.json" });
    try saveClosed(a, file, &.{ .{ .project = app, .workspace = "2" }, .{ .project = site, .workspace = "5" }, .{ .project = "/nonexistent/gone" } });

    // `site` already has a window.
    const fd = try listen(try std.fs.path.join(a, &.{ dir, "roost-44.sock" }));
    defer posix.close(fd);
    const reply = try std.fmt.allocPrint(a, "{{\"pid\":44,\"project\":\"{s}\",\"name\":\"site\",\"branch\":\"\",\"state\":\"idle\"}}\n", .{site});
    const t = try std.Thread.spawn(.{}, fakeWindow, .{ fd, "status\n", reply });
    defer t.join();

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    launched_count = 0;
    placed_log.end = 0;
    try testing.expectEqual(@as(u8, 0), reopen(a, &.{}, dir, file, &out, &err, fakeLaunch, fake_placer));
    try testing.expectEqual(@as(usize, 1), launched_count);
    // Only the window that was opened is placed, on its old workspace.
    try testing.expectEqualStrings("before 0 app 2;after 1 app@2;", placed_log.buffered());
    try testing.expectEqualStrings(app, launched[0]);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "Opened app.") != null);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "site is already open.") != null);
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "/nonexistent/gone isn't there anymore") != null);
    // Forgotten, so a second reopen has nothing to do.
    out.end = 0;
    try testing.expectEqual(@as(u8, 1), reopen(a, &.{}, dir, file, &out, &err, fakeLaunch, null));
    try testing.expect(std.mem.startsWith(u8, out.buffered(), "Nothing to reopen."));
}

test "reopen: panes that kept running, and one folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &dir_buf);
    if (dir.len + "/roost-sessions/aaaaaaaaaaaaaaaa.sock".len >= 108) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(sys.io(), "roost-sessions");
    try tmp.dir.createDirPath(sys.io(), "app");
    try tmp.dir.createDirPath(sys.io(), "site");
    const app = try std.fs.path.join(a, &.{ dir, "app" });
    const site = try std.fs.path.join(a, &.{ dir, "site" });

    // app's panes kept running: its server answers, and its window is gone.
    const fd = try listen(try std.fs.path.join(a, &.{ dir, "roost-sessions", "aaaaaaaaaaaaaaaa.sock" }));
    defer posix.close(fd);
    try tmp.dir.symLink(sys.io(), "/run/user/1/roost-2147483000.sock", "roost-sessions/aaaaaaaaaaaaaaaa.window", .{});
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "roost-sessions/aaaaaaaaaaaaaaaa.project", .data = app });
    // close --all closed site, and app too before that.
    const file = try std.fs.path.join(a, &.{ dir, "closed-windows.json" });
    try saveClosed(a, file, &.{ .{ .project = site, .workspace = "5" }, .{ .project = app, .workspace = "2" } });

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);

    // One folder: only its window, and the list stays.
    launched_count = 0;
    try testing.expectEqual(@as(u8, 0), reopen(a, &.{try a.dupeSentinel(u8, app, 0)}, dir, file, &out, &err, fakeLaunch, null));
    try testing.expectEqual(@as(usize, 1), launched_count);
    try testing.expectEqualStrings(app, launched[0]);
    try testing.expectEqualStrings("  Opened app, whose panes kept running.\n", out.buffered());
    try testing.expect(exists(file));

    // Everything: app once, though the list has it too.
    launched_count = 0;
    out.end = 0;
    try testing.expectEqual(@as(u8, 0), reopen(a, &.{}, dir, file, &out, &err, fakeLaunch, null));
    try testing.expectEqual(@as(usize, 2), launched_count);
    try testing.expectEqualStrings(site, launched[0]);
    try testing.expectEqualStrings(app, launched[1]);
    try testing.expect(!exists(file));

    // A folder with nothing to reopen.
    err.end = 0;
    try testing.expectEqual(@as(u8, 1), reopen(a, &.{try a.dupeSentinel(u8, site, 0)}, dir, file, &out, &err, fakeLaunch, null));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "has no closed window, and no panes running without one") != null);

    // status --all lists app's window.
    const kept = keptWindows(a, dir);
    try testing.expectEqual(@as(usize, 1), kept.len);
    try testing.expectEqualStrings(app, kept[0].project);
}

/// Pretend windows with pids 11, 22, ..., each answering its own turns in
/// order (see `fakeWindowSeq`).
const FakeWindows = struct {
    tmp: std.testing.TmpDir,
    dir: []const u8,
    fds: []posix.socket_t,
    threads: []std.Thread,

    fn start(a: std.mem.Allocator, turns: []const []const [2][]const u8) !FakeWindows {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try a.dupe(u8, try sys.realpath(tmp.dir, ".", &dir_buf));
        if (dir.len + "/roost-1234.sock".len >= 108) return error.SkipZigTest;
        var w: FakeWindows = .{ .tmp = tmp, .dir = dir, .fds = try a.alloc(posix.socket_t, turns.len), .threads = try a.alloc(std.Thread, turns.len) };
        for (turns, 0..) |t, i| {
            w.fds[i] = try listen(try std.fmt.allocPrint(a, "{s}/roost-{d}.sock", .{ dir, (i + 1) * 11 }));
            w.threads[i] = try .spawn(.{}, fakeWindowSeq, .{ w.fds[i], t });
        }
        return w;
    }

    fn sock(w: FakeWindows, a: std.mem.Allocator, i: usize) []const u8 {
        return std.fmt.allocPrint(a, "{s}/roost-{d}.sock", .{ w.dir, (i + 1) * 11 }) catch unreachable;
    }

    fn stop(w: *FakeWindows) void {
        for (w.threads) |th| th.join();
        for (w.fds) |fd| posix.close(fd);
        w.tmp.cleanup();
    }
};

const app_status = "{\"pid\":11,\"project\":\"/p/app\",\"name\":\"app\",\"branch\":\"main\",\"state\":\"working\"}\n";
const zed_status = "{\"pid\":22,\"project\":\"/p/zed\",\"name\":\"zed\",\"branch\":\"\",\"state\":\"idle\"}\n";
const app_sender = "{\"from\":{\"pid\":11,\"name\":\"app\",\"pane\":3,\"number\":1,\"role\":\"agent\",\"hops\":2}}\n";

test "send: to a pane in this window, after asking who's sending" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try FakeWindows.start(a, &.{&.{
        .{ "sender {\"pane\":3}\n", app_sender },
        .{
            \\send {"to":2,"text":"The API moved to /v2.","from":{"pid":11,"name":"app","pane":3,"number":1,"role":"agent","hops":2}}
            \\
            ,
            "{\"ok\":true,\"text\":\"It goes to the agent in pane 2 in a moment.\"}\n",
        },
    }});
    defer w.stop();
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 0), send(a, &.{ "2", "The", "API", "moved", "to", "/v2." }, w.sock(a, 0), 3, w.dir, null, &out, &err));
    try testing.expectEqualStrings("roost send: It goes to the agent in pane 2 in a moment.\n", err.buffered());
}

test "send: to another window by its project, with the message on stdin" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try FakeWindows.start(a, &.{
        &.{ .{ "sender {\"pane\":3}\n", app_sender }, .{ "status\n", app_status } },
        &.{
            .{ "status\n", zed_status },
            .{
                \\send {"to":0,"text":"line one\n  line two","from":{"pid":11,"name":"app","pane":3,"number":1,"role":"agent","hops":2}}
                \\
                ,
                "{\"ok\":true,\"text\":\"It goes to the agent in pane 1 of the Roost window for zed in a moment.\"}\n",
            },
        },
    });
    defer w.stop();
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var stdin: std.Io.Reader = .fixed("line one\n  line two\n");
    try testing.expectEqual(@as(u8, 0), send(a, &.{"ZED"}, w.sock(a, 0), 3, w.dir, &stdin, &out, &err));
    try testing.expectEqualStrings("roost send: It goes to the agent in pane 1 of the Roost window for zed in a moment.\n", err.buffered());
}

test "send: from outside Roost, by path, with no sender" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try FakeWindows.start(a, &.{
        &.{.{ "status\n", app_status }},
        &.{
            .{ "status\n", zed_status },
            .{
                \\send {"to":2,"text":"hi","from":{"pid":0,"name":"","pane":0,"number":0,"role":"","hops":0}}
                \\
                ,
                "{\"error\":\"Pane 2 is a Shell pane. roost send only messages agents.\"}\n",
            },
        },
    });
    defer w.stop();
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 1), send(a, &.{ "/p/zed/:2", "hi" }, null, 0, w.dir, null, &out, &err));
    try testing.expectEqualStrings("roost send: Pane 2 is a Shell pane. roost send only messages agents.\n", err.buffered());
}

test "send: an older window can't say who's sending, so nothing goes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try FakeWindows.start(a, &.{&.{.{ "sender {\"pane\":3}\n", "" }}});
    defer w.stop();
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 1), send(a, &.{ "zed", "hi" }, w.sock(a, 0), 3, w.dir, null, &out, &err));
    try testing.expectEqualStrings("roost send: the window this pane is in didn't say who's sending. If it's an older Roost build, reload it to update.\n", err.buffered());
}

test "send: a window no one has open, and mistakes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try FakeWindows.start(a, &.{ &.{.{ "status\n", app_status }}, &.{.{ "status\n", zed_status }} });
    defer w.stop();
    var out_buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err_buf: [2048]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    try testing.expectEqual(@as(u8, 1), send(a, &.{ "moe", "hi" }, null, 0, w.dir, null, &out, &err));
    try testing.expectEqualStrings("roost send: no Roost window has the project moe. Open: app, zed.\n", err.buffered());

    // These never reach a window.
    const none = "/nonexistent";
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), send(a, &.{}, none, 0, w.dir, null, &out, &err));
    try testing.expect(std.mem.startsWith(u8, err.buffered(), "roost send: say which agent"));
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), send(a, &.{ "0", "hi" }, none, 0, w.dir, null, &out, &err));
    try testing.expect(std.mem.startsWith(u8, err.buffered(), "roost send: '0' isn't a pane or a window."));
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), send(a, &.{"agent"}, none, 0, w.dir, null, &out, &err));
    try testing.expect(std.mem.startsWith(u8, err.buffered(), "roost send: give the message"));
    err.end = 0;
    try testing.expectEqual(@as(u8, 1), send(a, &.{ "agent", "a\x1bb" }, none, 0, w.dir, null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, err.buffered(), "control character") != null);
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), send(a, &.{ "--wait", "agent", "hi" }, none, 0, w.dir, null, &out, &err));
    try testing.expect(std.mem.startsWith(u8, err.buffered(), "roost send: unknown option '--wait'"));
    // A dash after the agent is part of the message; -- lets one start it.
    err.end = 0;
    try testing.expectEqual(@as(u8, 2), send(a, &.{ "agent", "-v", "is", "verbose" }, null, 0, w.dir, null, &out, &err));
    try testing.expect(std.mem.startsWith(u8, err.buffered(), "roost send: not in a Roost pane"));
    try testing.expectEqual(@as(u8, 0), send(a, &.{"--help"}, null, 0, w.dir, null, &out, &err));
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "6 messages back and forth") != null);
}
