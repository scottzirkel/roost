//! TerminalPane: the abstraction the rest of roost talks to instead of
//! reaching into Ghostty's `Surface` directly.
//!
//! WHY: We want to be able to swap the terminal backend later (e.g. a VTE
//! backend, or a mock for tests) without touching layout/app code. So the app
//! only ever depends on this interface, never on `Surface`. The concrete
//! `GhosttyTerminalPane` is the only place that knows about Ghostty internals.
//!
//! SHAPE: A tagged union (`union(enum)`). With exactly one backend today this
//! is the most idiomatic and lowest-overhead Zig choice: no manual vtable
//! plumbing, exhaustive `switch` keeps us honest when a second backend is
//! added, and the union value can live by-value inside the layout structs.

const std = @import("std");
const sys = @import("core/sys.zig");

const configpkg = @import("../config.zig");
const CoreApp = @import("../App.zig");
const Surface = @import("../apprt/gtk/class/surface.zig").Surface;
const Application = @import("../apprt/gtk/class/application.zig").Application;
const Config = @import("../apprt/gtk/class/config.zig").Config;
const CoreSurface = @import("../Surface.zig");
const apprt = @import("../apprt.zig");
const terminal = @import("../terminal/main.zig");
const global = @import("../global.zig");
const shell_integration = @import("../termio/shell_integration.zig");

const gtk = @import("gtk");
const gobject = @import("gobject");

const shell_run = @import("core/shell_run.zig");

const log = std.log.scoped(.roost_pane);

/// Options used to start a pane's process. Mirrors the subset of
/// `Surface.new` overrides we care about for Phase 2.
pub const StartOptions = struct {
    /// The command to run. `null` means "the user's default shell".
    command: ?configpkg.Command = null,
    /// Working directory to launch in. `null` inherits the default.
    cwd: ?[:0]const u8 = null,
    /// Exported into the pane's process as `ROOST_PANE`, so an agent's hooks can
    /// tell the window which pane they came from. `null` exports nothing.
    pane_id: ?u32 = null,
    /// Title hint for the underlying surface.
    title: ?[:0]const u8 = null,
    /// What the pane showed before a quit or reload (`core/screen_history.zig`),
    /// as escape codes: shown first, before the program prints anything.
    /// Borrowed; the pane keeps its own copy.
    history: ?[]const u8 = null,
};

/// The terminal pane interface. The app/layout code depends ONLY on this.
pub const TerminalPane = union(enum) {
    ghostty: GhosttyTerminalPane,

    /// Construct a Ghostty-backed pane and immediately start its process.
    /// In Phase 2 `start` is folded into construction because Ghostty's
    /// `Surface.new` takes the command override up front (the surface lazily
    /// spawns its child on realization). A future backend that supports
    /// deferred start can split these.
    pub fn initGhostty(opts: StartOptions) TerminalPane {
        return .{ .ghostty = GhosttyTerminalPane.create(opts) };
    }

    /// (Re)start is a no-op forwarder today: the command is bound at
    /// construction via `Surface.new`. Kept on the interface for symmetry and
    /// future backends.
    pub fn start(self: *TerminalPane, opts: StartOptions) void {
        switch (self.*) {
            inline else => |*b| b.start(opts),
        }
    }

    /// Move keyboard focus to this pane.
    pub fn focus(self: *TerminalPane) void {
        switch (self.*) {
            inline else => |*b| b.focus(),
        }
    }

    /// Resize hook. GTK drives surface resizes automatically via widget
    /// allocation, so this is a no-op forwarder for the Ghostty backend.
    pub fn resize(self: *TerminalPane) void {
        switch (self.*) {
            inline else => |*b| b.resize(),
        }
    }

    /// Copy the current selection to the clipboard (best-effort).
    pub fn copy(self: *TerminalPane) void {
        switch (self.*) {
            inline else => |*b| b.copy(),
        }
    }

    /// Paste clipboard contents into the pane (best-effort).
    pub fn paste(self: *TerminalPane) void {
        switch (self.*) {
            inline else => |*b| b.paste(),
        }
    }

    /// Inject text directly into the pane as if pasted (best-effort).
    pub fn sendText(self: *TerminalPane, bytes: [:0]const u8) void {
        switch (self.*) {
            inline else => |*b| b.sendText(bytes),
        }
    }

    /// Inject `bytes` into the pane's child as *typed* terminal input rather
    /// than a clipboard paste. The distinction matters for control bytes (e.g.
    /// 0x1F = Ctrl+_): `sendText`/`paste` go through bracketed paste, which the
    /// child app would either strip or treat as literal data, whereas this path
    /// writes the bytes straight to the PTY as if the user typed them. Used to
    /// remap a key to a control sequence the child understands. Best-effort.
    pub fn sendInput(self: *TerminalPane, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*b| b.sendInput(bytes),
        }
    }

    /// Capture this pane's terminal text (full scrollback + screen) as an owned,
    /// NUL-terminated string, or null if unavailable. Caller frees with
    /// `alloc.free`. Used to snapshot an Agent pane into the scratchpad.
    pub fn captureText(self: *TerminalPane, alloc: std.mem.Allocator) ?[:0]const u8 {
        switch (self.*) {
            inline else => |*b| return b.captureText(alloc),
        }
    }

    /// The main screen and up to `max_rows` rows of its scrollback, as escape
    /// codes for the text and its colors but not the terminal's modes, for
    /// `core/screen_history.zig`. Null when there's nothing on it or the
    /// surface isn't up. Caller frees with `alloc.free`.
    pub fn history(self: *TerminalPane, alloc: std.mem.Allocator, max_rows: usize) ?[]u8 {
        switch (self.*) {
            inline else => |*b| return b.history(alloc, max_rows),
        }
    }

    /// Capture only the pane's *visible* screen (no scrollback) as owned text,
    /// or null if unavailable. Caller frees with `alloc.free`.
    ///
    /// Distinct from `captureText` on purpose: agent-state detection polls this
    /// on a timer for every live agent pane, so it must stay proportional to the
    /// window, not to however many thousand lines of scrollback have piled up.
    pub fn captureScreen(self: *TerminalPane, alloc: std.mem.Allocator) ?[:0]const u8 {
        switch (self.*) {
            inline else => |*b| return b.captureScreen(alloc),
        }
    }

    /// The pane's current OSC-set title, or null if the program hasn't set one.
    /// Borrowed from the surface — copy it if you need it past this call.
    pub fn title(self: *TerminalPane) ?[:0]const u8 {
        switch (self.*) {
            inline else => |*b| return b.title(),
        }
    }

    /// Re-apply the application theme/config to this pane (best-effort).
    pub fn setTheme(self: *TerminalPane) void {
        switch (self.*) {
            inline else => |*b| b.setTheme(),
        }
    }

    /// Tear down the pane.
    pub fn destroy(self: *TerminalPane) void {
        switch (self.*) {
            inline else => |*b| b.destroy(),
        }
    }

    /// Whether this pane's child process is still running (the terminal hasn't
    /// observed the child exit). A surface that hasn't spawned its child yet
    /// reports false. Best-effort signal used to confirm before a destructive
    /// close would silently kill, e.g., a running agent.
    pub fn hasLiveProcess(self: *TerminalPane) bool {
        switch (self.*) {
            inline else => |*b| return b.hasLiveProcess(),
        }
    }

    /// Whether the pane's shell sits at its prompt, so no command of yours
    /// is running in it. Needs the shell integration Ghostty injects into
    /// bash, zsh and fish; without it, a pane always looks busy. True once
    /// the child has exited.
    pub fn atPrompt(self: *TerminalPane) bool {
        switch (self.*) {
            inline else => |*b| return b.atPrompt(),
        }
    }

    /// Where the pane's shell stands, for `roost shell`: at an empty prompt,
    /// at a prompt with text typed, running something, never reporting a
    /// prompt (no shell integration), or not started yet.
    pub fn promptState(self: *TerminalPane) shell_run.Prompt {
        switch (self.*) {
            inline else => |*b| return b.promptState(),
        }
    }

    /// Start following the commands this pane's shell starts and ends (see
    /// `tickApp`). False when the pane can't be followed yet.
    pub fn watchCommands(self: *TerminalPane) bool {
        switch (self.*) {
            inline else => |*b| return b.watchCommands(),
        }
    }

    /// What the shell reported since `watchCommands`.
    pub fn commandMarks(self: *TerminalPane) CommandMarks {
        switch (self.*) {
            inline else => |*b| return b.commandMarks(),
        }
    }

    pub fn unwatchCommands(self: *TerminalPane) void {
        switch (self.*) {
            inline else => |*b| b.unwatchCommands(),
        }
    }

    /// The output of the command that just ended: everything it printed
    /// between its prompt and the next one. Owned by `alloc`; null if the
    /// pane can't be read.
    pub fn lastCommandOutput(self: *TerminalPane, alloc: std.mem.Allocator) ?[:0]const u8 {
        switch (self.*) {
            inline else => |*b| return b.lastCommandOutput(alloc),
        }
    }

    /// Whether this pane is backed by `surface` — used to map a surface
    /// close-request back to the pane that should close.
    pub fn matchesSurface(self: *TerminalPane, surface: *Surface) bool {
        switch (self.*) {
            inline else => |*b| return b.matchesSurface(surface),
        }
    }

    /// The GtkWidget for this pane, to be parented into a container.
    pub fn widget(self: *TerminalPane) *gtk.Widget {
        switch (self.*) {
            inline else => |*b| return b.widget(),
        }
    }

    /// Connect a `close-request` handler. The backend forwards to whatever
    /// close affordance it exposes. `data` is passed through to the C callback.
    pub fn connectCloseRequest(
        self: *TerminalPane,
        comptime T: type,
        callback: *const fn (*Surface, T) callconv(.c) void,
        data: T,
    ) void {
        switch (self.*) {
            inline else => |*b| b.connectCloseRequest(T, callback, data),
        }
    }
};

/// How to start your shell in the session server (docs/session-server.md):
/// the command, and the environment changes Ghostty's shell integration
/// would have made had Ghostty started the shell itself
/// (`Subprocess.init` in termio/Exec.zig). Ghostty can't make them there:
/// the pane's own command is the relay, which it doesn't recognize as a
/// shell. Variables Ghostty sets for every pane, such as
/// `GHOSTTY_SHELL_FEATURES` and `TERM`, reach the shell through the relay.
pub const ShellLaunch = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const [:0]const u8,
    /// `NAME=value` entries to set for the shell.
    env: []const [:0]const u8,

    pub fn deinit(self: *ShellLaunch) void {
        self.arena.deinit();
    }
};

/// Null when the config or the environment can't be read; the pane then
/// runs as a plain pane.
pub fn shellLaunch(gpa: std.mem.Allocator) ?ShellLaunch {
    var launch: ShellLaunch = .{ .arena = .init(gpa), .argv = &.{}, .env = &.{} };
    buildShellLaunch(&launch) catch |err| {
        log.warn("could not work out the shell's start: {}", .{err});
        launch.deinit();
        return null;
    };
    return launch;
}

fn buildShellLaunch(launch: *ShellLaunch) !void {
    const arena = launch.arena.allocator();
    const app = Application.default();
    const base = app.getConfig();
    defer base.unref();
    const cfg = base.get();
    // Ghostty's config fills `command` with your login shell when unset.
    const command: configpkg.Command = if (cfg.command) |c| try c.clone(arena) else .{ .shell = "sh" };

    const before = try global.environ().createMap(arena);
    var env = try global.environ().createMap(arena);
    const final: configpkg.Command = integrate: {
        const force: ?shell_integration.Shell = switch (cfg.@"shell-integration") {
            .none => break :integrate command,
            .detect => null,
            .bash => .bash,
            .elvish => .elvish,
            .fish => .fish,
            .nushell => .nushell,
            .zsh => .zsh,
        };
        const dir = global.resourcesDir().host() orelse break :integrate command;
        const integration = (try shell_integration.setup(arena, dir, command, &env, force)) orelse break :integrate command;
        log.info("shell integration for the session server: {}", .{integration.shell});
        break :integrate integration.command;
    };
    // As Ghostty runs it on Linux (`execCommand` in termio/Exec.zig).
    launch.argv = switch (final) {
        .direct => |d| d,
        .shell => |line| try arena.dupe([:0]const u8, &.{ "/bin/sh", "-c", line }),
    };

    var changed: std.ArrayListUnmanaged([:0]const u8) = .empty;
    var it = env.iterator();
    while (it.next()) |e| {
        const old = before.get(e.key_ptr.*);
        if (old != null and std.mem.eql(u8, old.?, e.value_ptr.*)) continue;
        try changed.append(arena, try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }, 0));
    }
    launch.env = changed.items;
}

/// Ghostty-backed implementation. This is the ONLY file in roost that touches
/// `Surface` / `CoreSurface`.
pub const GhosttyTerminalPane = struct {
    surface: *Surface,
    pane_id: ?u32,

    fn create(opts: StartOptions) GhosttyTerminalPane {
        // Hand Ghostty a `.direct` command, never `.shell`. Ghostty's termio
        // (`execCommand` in termio/Exec.zig, still so in 1.4.0) keeps a
        // `.shell` string by pointer, into the surface config that
        // `initSurface` frees as soon as setup ends, while the child spawns
        // later on the IO thread.
        // When that memory is reused first, the pane's shell runs garbage
        // ("/bin/sh: $'\226-': command not found", Command failed). A
        // `.direct` list is cloned, so wrap the string the same way Ghostty
        // would: `/bin/sh -c <string>`. The array only has to live until
        // `Surface.new` clones it, below.
        var argv: [3][:0]const u8 = undefined;
        const command: ?configpkg.Command = if (opts.command) |c| switch (c) {
            .shell => |s| shell: {
                argv = .{ "/bin/sh", "-c", s };
                break :shell .{ .direct = &argv };
            },
            .direct => c,
        } else null;
        const surface = Surface.new(.{
            .command = command,
            .shell_integration = null,
            .working_directory = opts.cwd,
            .title = opts.title,
        });
        var self: GhosttyTerminalPane = .{ .surface = surface, .pane_id = opts.pane_id };
        // Before the surface realizes: the child spawns then, with this env.
        self.applyConfig();
        if (opts.history) |h| self.showHistoryFirst(h);
        return self;
    }

    /// Write `text` into the terminal as soon as Ghostty creates it, before
    /// the program prints anything.
    ///
    /// The terminal doesn't exist yet: Ghostty creates it on the surface's
    /// first resize and then emits `init`. Its IO thread starts the program
    /// then too, but a program takes milliseconds to start and print, while
    /// this runs straight after, on the main thread. `processOutput` is the
    /// path the program's own output takes, and it holds the terminal's
    /// lock, so the two can't interleave. If a program ever did print first,
    /// the history would show below its first line, which is only cosmetic.
    ///
    /// `init` fires once. A pane closed before it ever showed leaks its copy,
    /// which is rare and small.
    fn showHistoryFirst(self: *GhosttyTerminalPane, text: []const u8) void {
        const alloc = std.heap.c_allocator;
        const owned = alloc.dupe(u8, text) catch return;
        const held = alloc.create(History) catch {
            alloc.free(owned);
            return;
        };
        held.* = .{ .text = owned };
        _ = Surface.signals.init.connect(self.surface, *History, onInitShowHistory, held, .{});
    }

    const History = struct { text: []u8 };

    fn onInitShowHistory(surface: *Surface, held: *History) callconv(.c) void {
        defer {
            std.heap.c_allocator.free(held.text);
            std.heap.c_allocator.destroy(held);
        }
        const core = surface.core() orelse return;
        core.io.processOutput(held.text);
    }

    /// Give the surface the application's current config, plus `ROOST_PANE`
    /// when this pane has an id.
    ///
    /// `Surface.new` has no env override, and patching one into Ghostty would
    /// break the zero-diff gate. But a surface spawns its child with its OWN
    /// config's `env` entries, and that config is ours to set. So each pane gets
    /// a private copy of the app config carrying its id. On any failure the pane
    /// keeps the plain app config: it still works, its hooks just report
    /// without a pane, and IPC falls back to the first Agent pane.
    fn applyConfig(self: *GhosttyTerminalPane) void {
        const app = Application.default();
        const base = app.getConfig();
        defer base.unref();
        const id = self.pane_id orelse return self.surface.setConfig(base);

        const own = Config.new(app.allocator(), base.get()) catch return self.surface.setConfig(base);
        defer own.unref();
        const cfg = own.getMut();
        const arena = cfg.arenaAlloc();
        var buf: [16]u8 = undefined;
        const value = std.fmt.bufPrintSentinel(&buf, "{d}", .{id}, 0) catch unreachable; // u32 fits
        cfg.env.map.put(
            arena,
            arena.dupeSentinel(u8, "ROOST_PANE", 0) catch return self.surface.setConfig(base),
            arena.dupeSentinel(u8, value, 0) catch return self.surface.setConfig(base),
        ) catch return self.surface.setConfig(base);
        self.surface.setConfig(own);
    }

    fn start(self: *GhosttyTerminalPane, _: StartOptions) void {
        // No-op: the command was bound at construction. Ghostty spawns the
        // child process lazily when the surface is realized. See module doc.
        _ = self;
    }

    fn focus(self: *GhosttyTerminalPane) void {
        self.surface.grabFocus();
    }

    fn resize(self: *GhosttyTerminalPane) void {
        // GTK reallocates the surface widget on container resize and Ghostty
        // reacts to that internally, so there's nothing to forward here. We
        // nudge a redraw to be safe after large layout changes.
        self.surface.redraw();
    }

    fn copy(self: *GhosttyTerminalPane) void {
        // Best-effort: pull the active selection from the core surface and
        // write it to the standard clipboard. If there is no selection or the
        // surface isn't realized yet, this is a quiet no-op.
        const core = self.surface.core() orelse return;
        const alloc = Application.default().allocator();
        const sel = core.selectionString(alloc) catch |err| {
            log.warn("copy: selectionString failed err={}", .{err});
            return;
        } orelse return;
        defer alloc.free(sel);
        self.surface.setClipboard(
            .standard,
            &.{.{ .mime = "text/plain", .data = sel }},
            false,
        );
    }

    fn paste(self: *GhosttyTerminalPane) void {
        // Best-effort: request a standard-clipboard paste. This goes through
        // the same async clipboard read path the real terminal uses. The apprt
        // Surface exposes `clipboardRequest` which validates + dispatches.
        _ = self.surface.clipboardRequest(.standard, .{ .paste = {} }) catch |err| {
            log.warn("paste: clipboardRequest failed err={}", .{err});
        };
    }

    fn sendText(self: *GhosttyTerminalPane, bytes: [:0]const u8) void {
        if (bytes.len == 0) return;
        // Inject text as if it were pasted. `completeClipboardRequest(.paste,…)`
        // is the only public CoreSurface entrypoint that feeds bytes into the
        // PTY without going through a real clipboard read.
        const core = self.surface.core() orelse {
            log.warn("sendText: surface not realized yet, dropping {d} bytes", .{bytes.len});
            return;
        };
        core.completeClipboardRequest(.{ .paste = .standard }, .{
            .contents = &.{.{ .mime = "text/plain;charset=utf-8", .data = bytes }},
            .confirmed = true,
        }) catch |err| {
            log.warn("sendText: completeClipboardRequest failed err={}", .{err});
        };
    }

    fn sendInput(self: *GhosttyTerminalPane, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const core = self.surface.core() orelse {
            log.warn("sendInput: surface not realized yet, dropping {d} bytes", .{bytes.len});
            return;
        };
        // Nothing to type into a dead child (the pane auto-closes on exit, so
        // this is just defensive).
        if (core.child_exited) return;
        // The `.text` binding action parses Zig string escapes and writes the
        // result straight to the PTY (no bracketed paste). Our callers pass raw
        // control bytes, which contain no backslash, so they pass through
        // verbatim. This mirrors a `keybind = …=text:…` exactly.
        _ = core.performBindingAction(.{ .text = bytes }) catch |err| {
            log.warn("sendInput: performBindingAction failed err={}", .{err});
        };
    }

    /// Capture this pane's terminal text (full scrollback + screen) as an owned,
    /// NUL-terminated string. Mirrors Ghostty's own `dumpText` read path: take
    /// the renderer mutex, select all non-whitespace content, stringify it.
    /// Null if the surface isn't realized yet or the screen is empty. Caller
    /// frees with `alloc.free`.
    fn captureText(self: *GhosttyTerminalPane, alloc: std.mem.Allocator) ?[:0]const u8 {
        const core = self.surface.core() orelse return null;
        core.renderer_state.mutex.lockUncancelable(sys.io());
        defer core.renderer_state.mutex.unlock(sys.io());
        const screen = core.io.terminal.screens.active; // *Screen
        const sel = screen.selectAll() orelse return null; // empty screen
        return screen.selectionString(alloc, .{ .sel = sel, .trim = true }) catch return null;
    }

    fn history(self: *GhosttyTerminalPane, alloc: std.mem.Allocator, max_rows: usize) ?[]u8 {
        const core = self.surface.core() orelse return null;
        core.renderer_state.mutex.lockUncancelable(sys.io());
        defer core.renderer_state.mutex.unlock(sys.io());
        // The main screen even while a full-screen program shows the
        // alternate one: that's where a shell's output is.
        const screen = core.io.terminal.screens.get(.primary) orelse return null;
        const all = screen.selectAll() orelse return null; // nothing on it
        var first = all.start();
        const last = all.end();
        // Keep the last `max_rows` rows.
        if (max_rows > 0) if (last.up(max_rows - 1)) |p| if (first.before(p)) {
            first = p;
            first.x = 0;
        };
        var out: std.Io.Writer.Allocating = .init(alloc);
        // Palette indexes stay indexes, so the text follows the theme it's
        // shown under. No modes, cursor or palette: a new program starts
        // below it.
        var f: terminal.formatter.ScreenFormatter = .init(screen, .{ .emit = .vt, .unwrap = true, .trim = true });
        f.content = .{ .selection = terminal.Selection.init(first, last, false) };
        f.format(&out.writer) catch {
            out.deinit();
            return null;
        };
        if (out.written().len == 0) {
            out.deinit();
            return null;
        }
        return out.toOwnedSlice() catch null;
    }

    /// Capture only the active (visible) area. Same read path as `captureText`
    /// — renderer mutex, selection, stringify — but the selection is pinned to
    /// the `.active` tag instead of `selectAll()`, so the cost is bounded by the
    /// window height rather than the scrollback depth. Null if the surface isn't
    /// realized or the active area is empty.
    fn captureScreen(self: *GhosttyTerminalPane, alloc: std.mem.Allocator) ?[:0]const u8 {
        const core = self.surface.core() orelse return null;
        core.renderer_state.mutex.lockUncancelable(sys.io());
        defer core.renderer_state.mutex.unlock(sys.io());
        const screen = core.io.terminal.screens.active; // *Screen
        const tl = screen.pages.getTopLeft(.active);
        const br = screen.pages.getBottomRight(.active) orelse return null;
        const sel = terminal.Selection.init(tl, br, false);
        return screen.selectionString(alloc, .{ .sel = sel, .trim = true }) catch return null;
    }

    fn title(self: *GhosttyTerminalPane) ?[:0]const u8 {
        return self.surface.getTitle();
    }

    fn setTheme(self: *GhosttyTerminalPane) void {
        // Best-effort: re-apply the application's current config to the
        // surface, which causes it to re-pull theme/colors. We don't have a
        // dedicated per-pane theme API in Phase 2. `applyConfig` keeps the
        // pane's ROOST_PANE in it, in case the surface hasn't spawned yet.
        self.applyConfig();
    }

    fn destroy(self: *GhosttyTerminalPane) void {
        // Forget its commands first: the surface is freed later, and another
        // could be allocated at the same address.
        if (self.surface.core()) |core| unwatch(core);
        // Ask the surface to close. It owns its own teardown (renderer/IO
        // threads) in response to this.
        self.surface.close();
    }

    fn hasLiveProcess(self: *GhosttyTerminalPane) bool {
        // The core surface exists once the child has spawned; `child_exited`
        // flips true when that child dies (the moment Ghostty shows its
        // "process exited" overlay). No core yet => nothing running to lose.
        const core = self.surface.core() orelse return false;
        return !core.child_exited;
    }

    fn atPrompt(self: *GhosttyTerminalPane) bool {
        const core = self.surface.core() orelse return true;
        if (core.child_exited) return true;
        // The same test Ghostty uses to ask before closing a busy surface.
        core.renderer_state.mutex.lockUncancelable(sys.io());
        defer core.renderer_state.mutex.unlock(sys.io());
        return core.io.terminal.cursorIsAtPrompt();
    }

    fn promptState(self: *GhosttyTerminalPane) shell_run.Prompt {
        // Ghostty creates the terminal on the surface's first resize.
        const core = self.surface.core() orelse return .starting;
        if (core.child_exited) return .running;
        core.renderer_state.mutex.lockUncancelable(sys.io());
        defer core.renderer_state.mutex.unlock(sys.io());
        const t = &core.io.terminal;
        // A full-screen program, such as an editor, is never at a prompt.
        if (t.screens.active_key == .alternate) return .running;
        const screen = t.screens.active;
        if (!screen.semantic_prompt.seen) return .no_marks;
        if (!t.cursorIsAtPrompt()) return .running;
        // Text after the prompt is a draft: the shell marks what you type as
        // input (OSC 133;B). Look from the prompt's first row, so a command
        // still open on an earlier line (an unclosed quote, at PS2) counts,
        // while a two-line prompt has no input on its first line. Blanks and
        // spaces are what's left of an erased draft.
        const cursor = screen.cursor.page_pin.*;
        var prompts = cursor.promptIterator(.left_up, null);
        const first = prompts.next() orelse cursor;
        var rows = first.rowIterator(.right_down, cursor);
        while (rows.next()) |row| for (row.cells(.all)) |cell| {
            if (cell.semantic_content != .input or !cell.hasText()) continue;
            if (cell.codepoint() != ' ') return .typing;
        };
        return .ready;
    }

    fn watchCommands(self: *GhosttyTerminalPane) bool {
        const core = self.surface.core() orelse return false;
        for (&watches) |*slot| if (slot.*) |*w| if (w.core == core) {
            w.marks = .{};
            return true;
        };
        for (&watches) |*slot| if (slot.* == null) {
            slot.* = .{ .core = core };
            return true;
        };
        return false;
    }

    fn commandMarks(self: *GhosttyTerminalPane) CommandMarks {
        const core = self.surface.core() orelse return .{};
        for (watches) |slot| if (slot) |w| if (w.core == core) return w.marks;
        return .{};
    }

    fn unwatchCommands(self: *GhosttyTerminalPane) void {
        unwatch(self.surface.core() orelse return);
    }

    fn lastCommandOutput(self: *GhosttyTerminalPane, alloc: std.mem.Allocator) ?[:0]const u8 {
        const core = self.surface.core() orelse return null;
        core.renderer_state.mutex.lockUncancelable(sys.io());
        defer core.renderer_state.mutex.unlock(sys.io());
        const screen = core.io.terminal.screens.get(.primary) orelse return null;
        const cursor = screen.cursor.page_pin.*;
        // The prompts above the cursor, newest first: the one the shell drew
        // after the command (unless it hasn't yet), then the command's own.
        var it = cursor.promptIterator(.left_up, null);
        const now_showing = if (cursor.rowAndCell().row.semantic_prompt != .none) it.next() else null;
        const sel: terminal.Selection = if (it.next()) |prompt| sel: {
            // From the command's prompt to the next one, output cells only,
            // so the typed command and the new prompt stay out.
            const hl = screen.pages.highlightSemanticContent(prompt, .output) orelse return alloc.dupeSentinel(u8, "", 0) catch null;
            break :sel .init(hl.start, hl.end, false);
        } else sel: {
            // Its prompt is gone: scrolled out of the scrollback, or the
            // command cleared the screen. Take everything above the prompt.
            var end = cursor;
            if (now_showing) |p| {
                end = p.up(1) orelse return alloc.dupeSentinel(u8, "", 0) catch null;
                end.x = end.node.page().size.cols - 1;
            }
            break :sel .init(screen.pages.getTopLeft(.screen), end, false);
        };
        return screen.selectionString(alloc, .{ .sel = sel, .trim = true }) catch null;
    }

    fn matchesSurface(self: *GhosttyTerminalPane, surface: *Surface) bool {
        return self.surface == surface;
    }

    fn widget(self: *GhosttyTerminalPane) *gtk.Widget {
        return self.surface.as(gtk.Widget);
    }

    fn connectCloseRequest(
        self: *GhosttyTerminalPane,
        comptime T: type,
        callback: *const fn (*Surface, T) callconv(.c) void,
        data: T,
    ) void {
        _ = Surface.signals.@"close-request".connect(
            self.surface,
            T,
            callback,
            data,
            .{},
        );
    }
};

// --- Commands a shell starts and ends (`roost shell --wait`) ---------------

/// What a watched pane's shell reported since the watch began.
pub const CommandMarks = struct {
    /// A command started (OSC 133;C).
    started: bool = false,
    /// It ended with this exit code (OSC 133;D). Set only after `started`,
    /// and then kept: a later command doesn't replace it.
    ended: ?u8 = null,
};

const Watch = struct {
    /// Compared, never dereferenced: `destroy` drops the entry first.
    core: *const CoreSurface,
    marks: CommandMarks = .{},
};

/// Panes being followed. One `roost shell` per Shell pane at a time, so a few
/// slots are plenty.
var watches: [8]?Watch = @splat(null);

fn unwatch(core: *const CoreSurface) void {
    for (&watches) |*slot| if (slot.*) |w| if (w.core == core) {
        slot.* = null;
    };
}

/// Note a command starting or ending in a watched pane. `message` is on its
/// way to the surface.
fn noteCommand(core: *const CoreSurface, message: apprt.surface.Message) void {
    switch (message) {
        .start_command, .stop_command => {},
        else => return,
    }
    for (&watches) |*slot| if (slot.*) |*w| if (w.core == core) {
        if (w.marks.ended != null) return;
        switch (message) {
            .start_command => w.marks.started = true,
            // Ghostty already reads a mark without a code as 0.
            .stop_command => |code| if (w.marks.started) {
                w.marks.ended = code orelse 0;
            },
            else => {},
        }
        return;
    };
}

/// Run Ghostty's app loop once: what `App.tick` does, plus noting each
/// command a watched pane's shell starts and ends.
///
/// WHY: Ghostty's terminal reads the shell's end-of-command mark with its
/// exit code (OSC 133;D), but passes the code only to its own notification
/// code (`commandFinished` in the GTK surface), never to the app embedding
/// it. The mark crosses threads as a `stop_command` message in the app
/// mailbox, which only this loop empties, so this is where Roost can see it
/// without patching Ghostty. Reading the queue before `App.tick` empties it
/// would race the IO thread: a mark pushed while `tick` drains is never seen.
///
/// Ghostty 1.4 still sends the code only to its own notifications: the GTK
/// surface's `commandFinished` turns it into a desktop notice, and the app
/// never sees it.
///
/// So this mirrors `drainMailbox` in Ghostty's `App.zig` (1.4.0), whose
/// `surfaceMessage` is private. The switch is exhaustive, so a message
/// Ghostty adds stops the build. Recheck it against `App.zig` when upgrading
/// Ghostty.
pub fn tickApp(app: *CoreApp, rt_app: *apprt.App) !void {
    while (app.mailbox.pop(sys.io())) |message| {
        switch (message) {
            .open_config => |v| try app.performAction(rt_app, .{
                .open_config = switch (v) {
                    .os_open => .os_open,
                    .new_window => .new_window,
                },
            }),
            .new_window => |msg| try app.newWindow(rt_app, msg),
            .close => |surface| app.closeSurface(surface),
            .surface_message => |msg| {
                noteCommand(msg.surface, msg.message);
                // The surface may have closed since the message was sent.
                for (app.surfaces.items) |v| if (v.core() == msg.surface) {
                    try msg.surface.handleMessage(msg.message);
                    break;
                };
            },
            // Ghostty stops draining here, so the app can quit quickly.
            .quit => {
                try app.performAction(rt_app, .quit);
                return;
            },
        }
    }
}
