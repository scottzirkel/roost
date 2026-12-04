//! `roost shell`: type a command into the window's Shell pane, run it there,
//! and with `--wait` answer when it ends, with its exit code and output.
//!
//! WHY the Shell pane: you can watch the command, scroll back through it and
//! stop it with Ctrl+C, and the layout stays as it was. Rex opens a new pane
//! instead. Only when the window has no Shell pane does one open.
//!
//! WHEN it types: only into a Shell pane sitting at an empty prompt. Typing
//! into a running program (an editor, a REPL) or onto the end of something
//! you're typing would do harm, so a busy pane is refused with the reason.
//! "At its prompt" and "a command started and ended, with this exit code"
//! come from the shell integration Ghostty injects into bash, zsh and fish
//! (OSC 133). A shell without it can't be told apart from a busy one.
//!
//! The platform reports what it sees on a timer; this file decides.
//!
//! Plain std, so a Mac Roost can use it too.

const std = @import("std");

/// Where a Shell pane's shell stands.
pub const Prompt = enum {
    /// At its prompt, with nothing typed.
    ready,
    /// Running a command, or a full-screen program, or not started yet.
    running,
    /// At its prompt with text typed after it that hasn't been run.
    typing,
    /// Its shell has never reported a prompt: no shell integration.
    no_marks,
    /// Its shell hasn't started. A new pane starts once it's laid out, which
    /// waits while its window isn't on screen.
    starting,

    /// Why a pane in this state can't take a command.
    pub fn refusal(self: Prompt) []const u8 {
        return switch (self) {
            .ready => "",
            .running => "The Shell pane is running something. Try again once it's back at its prompt, or ask the user to stop it.",
            .typing => "Someone has typed into the Shell pane without running it. Try again once it's run or cleared.",
            .no_marks => "The Shell pane's shell doesn't report its prompt, so Roost can't tell when it's free. Ghostty's shell integration does that for bash, zsh and fish.",
            .starting => "The Shell pane's shell hasn't started yet. Try again in a moment.",
        };
    }
};

/// One Shell pane, as `pick` sees it.
pub const Candidate = struct {
    id: u32,
    prompt: Prompt,
    /// A command from `roost shell` is already on its way into this pane.
    claimed: bool = false,
};

pub const Pick = union(enum) {
    /// Type into this pane.
    pane: u32,
    /// There's no Shell pane: open one, then type once it's ready.
    open,
    /// Every Shell pane is busy; this says why the first one is.
    busy: []const u8,
};

/// The first Shell pane that's free, in tree order.
pub fn pick(shells: []const Candidate) Pick {
    if (shells.len == 0) return .open;
    for (shells) |s| {
        if (s.prompt == .ready and !s.claimed) return .{ .pane = s.id };
    }
    const first = shells[0];
    return .{ .busy = if (first.claimed) Prompt.running.refusal() else first.prompt.refusal() };
}

/// What the platform sees in the run's pane on a tick.
pub const View = struct {
    /// The pane is still open.
    alive: bool,
    prompt: Prompt,
    /// The shell started a command since it was typed.
    started: bool = false,
    /// The command ended, with this exit code. Only set once `started` is.
    ended: ?u8 = null,
};

/// A command on its way through a Shell pane.
pub const Run = struct {
    pane: u32,
    /// The caller waits for the end. Without it, the run is followed only
    /// until it starts, so a second `roost shell` can't type over it.
    wait: bool,
    phase: Phase,
    /// When the current phase began.
    since_ms: i64,
    code: u8 = 0,

    pub const Phase = enum {
        /// A new Shell pane is starting its shell.
        opening,
        /// The command is typed; the shell hasn't started it yet.
        typed,
        /// The shell is running it.
        running,
        /// It ended; the new prompt may still be on its way.
        ended,
    };

    /// How long a new Shell pane gets to show its prompt.
    pub const open_timeout_ms = 15_000;
    /// How long the shell gets to start a typed command. A complete command
    /// starts at once; one with an unclosed quote waits for more input.
    pub const start_timeout_ms = 5_000;
    /// How long after the end to wait for the new prompt before reading the
    /// output anyway.
    pub const settle_ms = 1_000;

    pub const Step = enum {
        /// Nothing to do yet.
        wait,
        /// The new pane is ready: type the command, then call `typed`.
        type_now,
        /// It ended: read the output and answer with `code`.
        done,
        /// It started and nobody waits for the end: stop following it.
        drop,
        /// The pane closed first.
        gone,
        /// The new pane's shell started but never showed a prompt.
        not_ready,
        /// The new pane never started: its window stayed off screen.
        not_shown,
        /// The shell never started the typed command. The platform cancels it
        /// with Ctrl+C: left there, it's an unfinished command (an unclosed
        /// quote, say) that the next `roost shell` would type into. Some
        /// prompt setups mark a continuation prompt (PS2) like a fresh one,
        /// so it can't be told apart from an empty prompt.
        not_started,
    };

    pub fn init(pane: u32, wait: bool, phase: Phase, now_ms: i64) Run {
        return .{ .pane = pane, .wait = wait, .phase = phase, .since_ms = now_ms };
    }

    /// The command went in.
    pub fn typed(self: *Run, now_ms: i64) void {
        self.phase = .typed;
        self.since_ms = now_ms;
    }

    /// What to do now. A run that returns anything but `wait` or `type_now`
    /// is over.
    pub fn step(self: *Run, now_ms: i64, v: View) Step {
        if (!v.alive) return .gone;
        const elapsed = now_ms - self.since_ms;
        switch (self.phase) {
            .opening => {
                if (v.prompt == .ready) return .type_now;
                if (elapsed < open_timeout_ms) return .wait;
                return if (v.prompt == .starting) .not_shown else .not_ready;
            },
            .typed => {
                if (!v.started) return if (elapsed >= start_timeout_ms) .not_started else .wait;
                if (!self.wait) return .drop;
                self.phase = .running;
                self.since_ms = now_ms;
                return self.afterStart(now_ms, v);
            },
            .running => return self.afterStart(now_ms, v),
            .ended => return self.settled(now_ms, v),
        }
    }

    fn afterStart(self: *Run, now_ms: i64, v: View) Step {
        const code = v.ended orelse return .wait;
        self.phase = .ended;
        self.code = code;
        self.since_ms = now_ms;
        return self.settled(now_ms, v);
    }

    /// The output is complete once the shell is back at its prompt, which
    /// it draws right after reporting the end.
    fn settled(self: *Run, now_ms: i64, v: View) Step {
        if (v.prompt != .running or now_ms - self.since_ms >= settle_ms) return .done;
        return .wait;
    }

    /// The error for a run that ended without finishing.
    pub fn failure(step_: Step) []const u8 {
        return switch (step_) {
            .gone => "The Shell pane closed before the command finished.",
            .not_ready => "The new Shell pane's shell didn't show a prompt Roost can see, so nothing was typed. Ghostty's shell integration reports it for bash, zsh and fish.",
            .not_shown => "There was no Shell pane, so Roost opened one, but it hasn't started: a new pane starts once its window is on screen. Nothing was typed; try again once the user is looking at the window.",
            .not_started => "The shell didn't start the command, so Roost cancelled it with Ctrl+C. It may have been missing something, such as a closing quote.",
            else => "",
        };
    }
};

/// The command as it will be typed: surrounding whitespace trimmed, so a
/// trailing newline doesn't press Enter twice. Null when nothing is left or
/// it holds a control character that could break out of a paste (only tab
/// and newline are allowed).
pub fn clean(command: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (!std.unicode.utf8ValidateSlice(trimmed)) return null;
    for (trimmed) |c| {
        if (c == '\t' or c == '\n') continue;
        if (c < 0x20 or c == 0x7f) return null;
    }
    return trimmed;
}

/// The last `max` bytes of `text`, starting at a line when there's one to
/// start at, so a long output keeps its end.
pub fn tail(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    const cut = text[text.len - max ..];
    const nl = std.mem.indexOfScalar(u8, cut, '\n') orelse return cut;
    return cut[nl + 1 ..];
}

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/core/shell_run.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "pick: the first free Shell pane, else open one, else why not" {
    try testing.expectEqual(Pick.open, pick(&.{}));
    const free = pick(&.{
        .{ .id = 3, .prompt = .running },
        .{ .id = 5, .prompt = .ready, .claimed = true },
        .{ .id = 7, .prompt = .ready },
    });
    try testing.expectEqual(@as(u32, 7), free.pane);
    // Busy: the first pane's reason.
    const busy = pick(&.{ .{ .id = 3, .prompt = .typing }, .{ .id = 4, .prompt = .running } });
    try testing.expectEqualStrings(Prompt.typing.refusal(), busy.busy);
    // A claimed pane is busy even while its prompt still looks empty.
    const claimed = pick(&.{.{ .id = 3, .prompt = .ready, .claimed = true }});
    try testing.expectEqualStrings(Prompt.running.refusal(), claimed.busy);
    const bare = pick(&.{.{ .id = 3, .prompt = .no_marks }});
    try testing.expect(std.mem.indexOf(u8, bare.busy, "shell integration") != null);
}

test "run: typed, started, ended, then done once the prompt is back" {
    var r = Run.init(4, true, .typed, 0);
    try testing.expectEqual(Run.Step.wait, r.step(100, .{ .alive = true, .prompt = .running }));
    try testing.expectEqual(Run.Step.wait, r.step(200, .{ .alive = true, .prompt = .running, .started = true }));
    try testing.expectEqual(Run.Phase.running, r.phase);
    // Long commands never time out.
    try testing.expectEqual(Run.Step.wait, r.step(600_000, .{ .alive = true, .prompt = .running, .started = true }));
    // The end arrives before the new prompt: wait a moment for it.
    try testing.expectEqual(Run.Step.wait, r.step(600_100, .{ .alive = true, .prompt = .running, .started = true, .ended = 2 }));
    try testing.expectEqual(Run.Step.done, r.step(600_200, .{ .alive = true, .prompt = .ready, .started = true, .ended = 2 }));
    try testing.expectEqual(@as(u8, 2), r.code);
}

test "run: a fast command can start and end between two ticks" {
    var r = Run.init(4, true, .typed, 0);
    try testing.expectEqual(Run.Step.done, r.step(100, .{ .alive = true, .prompt = .ready, .started = true, .ended = 0 }));
    try testing.expectEqual(@as(u8, 0), r.code);
}

test "run: a missing prompt doesn't hold the answer back for long" {
    var r = Run.init(4, true, .typed, 0);
    _ = r.step(100, .{ .alive = true, .prompt = .running, .started = true, .ended = 1 });
    try testing.expectEqual(Run.Step.wait, r.step(100 + Run.settle_ms - 1, .{ .alive = true, .prompt = .running, .started = true, .ended = 1 }));
    try testing.expectEqual(Run.Step.done, r.step(100 + Run.settle_ms, .{ .alive = true, .prompt = .running, .started = true, .ended = 1 }));
}

test "run: without --wait, it's followed only until it starts" {
    var r = Run.init(4, false, .typed, 0);
    try testing.expectEqual(Run.Step.wait, r.step(100, .{ .alive = true, .prompt = .typing }));
    try testing.expectEqual(Run.Step.drop, r.step(200, .{ .alive = true, .prompt = .running, .started = true }));
}

test "run: a command the shell never starts, and a pane that closes" {
    var r = Run.init(4, true, .typed, 0);
    try testing.expectEqual(Run.Step.wait, r.step(Run.start_timeout_ms - 1, .{ .alive = true, .prompt = .typing }));
    try testing.expectEqual(Run.Step.not_started, r.step(Run.start_timeout_ms, .{ .alive = true, .prompt = .typing }));
    var g = Run.init(4, true, .typed, 0);
    _ = g.step(100, .{ .alive = true, .prompt = .running, .started = true });
    try testing.expectEqual(Run.Step.gone, g.step(200, .{ .alive = false, .prompt = .running }));
    try testing.expect(Run.failure(.gone).len > 0);
}

test "run: a new pane is typed into once its prompt shows" {
    var r = Run.init(9, true, .opening, 0);
    try testing.expectEqual(Run.Step.wait, r.step(500, .{ .alive = true, .prompt = .no_marks }));
    try testing.expectEqual(Run.Step.wait, r.step(900, .{ .alive = true, .prompt = .running }));
    try testing.expectEqual(Run.Step.type_now, r.step(1200, .{ .alive = true, .prompt = .ready }));
    r.typed(1200);
    try testing.expectEqual(Run.Phase.typed, r.phase);
    var slow = Run.init(9, false, .opening, 0);
    try testing.expectEqual(Run.Step.not_ready, slow.step(Run.open_timeout_ms, .{ .alive = true, .prompt = .no_marks }));
    var hidden = Run.init(9, true, .opening, 0);
    try testing.expectEqual(Run.Step.wait, hidden.step(Run.open_timeout_ms - 1, .{ .alive = true, .prompt = .starting }));
    try testing.expectEqual(Run.Step.not_shown, hidden.step(Run.open_timeout_ms, .{ .alive = true, .prompt = .starting }));
}

test "clean: trims, and refuses empty commands and control characters" {
    try testing.expectEqualStrings("make test", clean("  make test\n").?);
    try testing.expectEqualStrings("for f in *; do\n\techo $f\ndone", clean("for f in *; do\n\techo $f\ndone\n").?);
    try testing.expectEqual(@as(?[]const u8, null), clean(" \n "));
    try testing.expectEqual(@as(?[]const u8, null), clean("echo \x1b[201~; rm x"));
    try testing.expectEqual(@as(?[]const u8, null), clean("a\rb"));
    try testing.expectEqual(@as(?[]const u8, null), clean("a\x7fb"));
    try testing.expectEqual(@as(?[]const u8, null), clean("\xff"));
    try testing.expectEqualStrings("grep 'é\\|ü' f", clean("grep 'é\\|ü' f").?);
}

test "tail: keeps the end, from a line start" {
    try testing.expectEqualStrings("abc", tail("abc", 10));
    try testing.expectEqualStrings("ccc\ndd", tail("aaa\nbbb\nccc\ndd", 8));
    try testing.expectEqualStrings("cccccc", tail("aaacccccc", 6));
}
