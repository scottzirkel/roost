//! roost application: boot, window construction, and the custom GLib main
//! loop. This evolves the original spike's proven boot/loop sequence:
//!
//!   global.init() -> App.create(alloc) -> apprt.App.init(app, .{})
//!   -> acquire default GLib MainContext
//!   -> gapp.register(...)        (fires startup -> setDefault; NO activate())
//!   -> build OUR window + 4-pane Workspace
//!   -> loop: glib.MainContext.iteration(ctx, 1); app.tick(&app_runtime)
//!      until the window closes, which exits the process (`exitNow`).
//!
//! We do NOT call activate(), so Ghostty never opens a window of its own.

const std = @import("std");
const sys = @import("core/sys.zig");
const process_env = @import("process_env.zig");
const builtin = @import("builtin");
const posix = @import("core/posix.zig");

const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const apprt = @import("../apprt.zig");
const App = @import("../App.zig");
const global = @import("../global.zig");

const Application = @import("../apprt/gtk/class/application.zig").Application;
const Surface = @import("../apprt/gtk/class/surface.zig").Surface;
const internal_os = @import("../os/main.zig");
const Config = @import("config.zig").Config;

const layout = @import("layout.zig");
const terminal_pane = @import("terminal_pane.zig");
const Workspace = layout.Workspace;
const tree = @import("tree.zig");
const project = @import("project.zig");
const Project = project.Project;
const ipc = @import("ipc.zig");
const session_client = @import("session_client.zig");
const git = @import("git.zig");
const actions = @import("actions.zig");
const ansi = @import("ansi.zig");
const detect = @import("core/agent_detect.zig");
const claude_hooks = @import("core/claude_hooks.zig");
const control = @import("core/control.zig");
const resume_core = @import("core/resume.zig");
const kept_windows = @import("core/kept_windows.zig");
const handoff = @import("core/handoff.zig");
const held_text = @import("core/held_text.zig");
const reload_wait = @import("core/reload_wait.zig");
const shell_run = @import("core/shell_run.zig");
const project_scripts = @import("core/project_scripts.zig");
const palette_rules = @import("core/palette.zig");
const worktree = @import("core/worktree.zig");
const pull_request = @import("core/pull_request.zig");
const screen_history = @import("core/screen_history.zig");
const editor_remote = @import("editor_remote.zig");
const services = @import("services.zig");
const shell_env = @import("shell_env.zig");
const hypr = @import("hypr.zig");
const build_info = @import("build_info.zig");

const log = std.log.scoped(.roost);

/// Process-lifetime context shared with GTK signal handlers (C callbacks). It
/// holds the few things the project picker needs to rebuild the workspace in a
/// new directory. It lives in `run`'s stack frame, which outlives the run loop,
/// so a pointer to it is valid for the lifetime of every handler we connect.
const AppContext = struct {
    alloc: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    /// The window's content: the header bar on top and the workspace below.
    /// Rebuilds swap the workspace with `setContent`.
    frame: *adw.ToolbarView,
    /// Command the Git pane runs (lazygit or null=shell). Reused on rebuild.
    git_cmd: ?[:0]const u8,
    /// Command the Agent pane runs (claude/$ROOST_AGENT, or null=shell).
    /// Reused on rebuild so a re-opened project keeps the real agent.
    agent_cmd: ?[:0]const u8,
    /// Stable storage for the live workspace. Shortcut actions capture this
    /// pointer; rebuilds mutate `workspace.*` in place so they stay valid.
    workspace: *Workspace,
    /// User settings (audio, scratchpad persistence). Lives in the run frame;
    /// the settings UI mutates it in place and calls `Config.save`.
    config: *Config,
    /// Display-wide CSS provider for the scratchpad's `.roost-scratchpad` font
    /// (family/size from `config`). Held so a Settings edit can rebuild it live
    /// (`loadScratchFontCss`) instead of only on relaunch. null until installed.
    scratch_font_provider: ?*gtk.CssProvider = null,
    /// The current project. Owns its path; replaced (old freed) on rebuild.
    current: Project,
    /// Wired actions (global + per-repo, merged) for the current project. Owned;
    /// reloaded on project switch (`reloadActions`). Empty until first load.
    actions: []actions.Action = &.{},
    /// Every action and service from the actions files, which the suggestions
    /// are checked against. Owned; replaced by `loadActions`.
    saved: []actions.Action = &.{},
    /// The project's scripts that no saved action runs yet
    /// (`core/project_scripts.zig`), offered in the action menu and palette.
    /// Never runnable by label: `roost run` sees only `actions`. Lives in
    /// `suggest_arena`, and is read again whenever the menu or palette opens,
    /// since nothing watches the files.
    suggestions: []const project_scripts.Script = &.{},
    suggest_arena: std.heap.ArenaAllocator = .{ .child_allocator = std.heap.c_allocator, .state = .{} },
    /// The header-bar dropdown (menu button) listing the actions by label. Held
    /// so a project switch can rebuild its menu. null until the bar is installed.
    actions_menu: ?*gtk.MenuButton = null,
    /// A handoff is saved for the focused pane's folder, so the action menu
    /// and palette offer Start Fresh from Handoff, saved `handoff_age`.
    /// Checked as either opens (`checkHandoff`).
    handoff_offered: bool = false,
    handoff_age_buf: [32]u8 = undefined,
    handoff_age: []const u8 = "",
    /// Header activity button (spinner + running action name), shown only while
    /// actions run; clicking it opens the live-output modal. null until installed.
    activity_button: ?*gtk.Button = null,
    activity_spinner: ?*gtk.Spinner = null,
    activity_label: ?*gtk.Label = null,
    /// "Reload waiting", shown while a `roost reload` waits for the window
    /// to be free; clicking it cancels. See `tickPendingReload`.
    reload_button: ?*gtk.Button = null,
    reload_pending: bool = false,
    /// A Neovim unsaved-changes check is out (`editor_remote.checkUnsaved`).
    editor_check_out: bool = false,
    /// The last check found unsaved changes; the next is due at
    /// `editor_check_due`.
    editor_unsaved: bool = false,
    editor_check_due: i64 = 0,
    /// One-shot bypass for the quit confirmation: `onWindowCloseRequest` vetoes
    /// the first close and asks; the confirm handler sets this and re-issues the
    /// close, which then proceeds. Also set when closing the last pane (the user
    /// already acted on it), so Ctrl+W doesn't double-prompt.
    quit_confirmed: bool = false,
    /// Keep Running in the Quit dialog: the window closes, and its panes in
    /// the session server keep running until the project opens again.
    keep_sessions: bool = false,
    /// The pane the close prompt asked about, so confirming closes that pane
    /// even if focus moved meanwhile (focus follows the mouse).
    close_pane_id: ?u32 = null,
    /// A pull request draft is showing (`presentPullRequest`). One at a time.
    pr_dialog_open: bool = false,
    /// The currently-open Settings dialog (set in `presentSettings`, cleared on
    /// its `closed` signal). Held so in-dialog row handlers can post a toast back
    /// to it. null whenever Settings is closed.
    settings_dialog: ?*adw.PreferencesDialog = null,
    /// The Settings dialog's Claude Code hook rows, held so adding hooks can
    /// refresh them in place. Set with `settings_dialog`, cleared on close.
    hook_widgets: ?HookWidgets = null,
    /// The hook socket server, for which hooks have run. Null when it
    /// couldn't start, and until `run` wires it.
    server: ?*ipc.Server = null,
    /// Claude turns the screen saw finish with no hook reporting them. See
    /// `checkUnhookedTurn`.
    unhooked_turns: u8 = 0,
    /// The attention state currently reflected in the window title. Held so the
    /// timer only touches the title when the rollup actually changes.
    title_attention: tree.DetectState = .unknown,
    /// The agent-detection poll timer (glib source id, 0 = none). Removed on
    /// teardown so it can't fire against a freed workspace.
    detect_source: c_uint = 0,
};

/// How often live agent panes are re-read for state changes.
///
/// 600ms is a deliberate compromise: fast enough that a permission prompt lights
/// up the badge while you're still looking at the window, slow enough that the
/// per-poll cost (a bounded visible-screen copy per live agent pane) stays
/// invisible. Detection is a fallback for un-hooked agents — hooked panes skip
/// the work entirely — so it does not need to be instant.
const detect_interval_ms: c_uint = 600;

/// Texts that were waiting for an agent when the last build reloaded into
/// this one, to report once the window is up (see `doReload`).
var reload_held_not_sent: usize = 0;

/// Where the window this one reloaded from was, when it wasn't the one in
/// use: the Hyprland rule that opens this window there, and the workspace.
/// See `keepPlace`.
var reload_place: ?struct { rule: [:0]const u8, workspace: [:0]const u8 } = null;
var reload_place_tries: u32 = 0;

/// Cleared once the window is committed to closing (in `onWindowCloseRequest`).
/// A wired action runs on a detached thread and posts output/result back via
/// GLib idle sources; if one fires during the main-loop drain after we've begun
/// teardown, the idle callbacks check this and just free their payload instead
/// of touching the (now dying) workspace. Module-level for the C idle callbacks.
var actions_alive: bool = true;

/// Live wired-action runs (started, not yet freed). Owned by the libc allocator,
/// mutated ONLY on the main thread (worker threads just marshal chunks/results
/// in). A run stays here until it's done AND no activity modal is showing it.
var active_runs: std.ArrayListUnmanaged(*ActionRun) = .empty;

/// Count of runs not yet finished — drives the header activity spinner.
var running_count: usize = 0;

/// The latest finished run of each action, by label, for `roost output`.
/// Libc-owned keys and outputs; emptied when a project switch reloads the
/// actions. Main thread only.
var last_runs: std.StringHashMapUnmanaged(LastRun) = .empty;

const LastRun = struct { output: []u8, code: u8, stopped: bool };

/// The most of one run's output kept or sent to a client: its end. A test
/// suite can print far more than an agent will read.
const run_output_max = 1024 * 1024;

/// The single open Action Output modal, or null when none is showing. Holding
/// the modal (not just a bool) lets a run that starts later append its own row
/// live, and guarantees only one modal exists — so two never share, then free,
/// the same `*ActionRun`.
var activity_modal: ?*Activity = null;

/// Our dedicated GTK application id — the single source of truth for the
/// in-process `--class` injection below. The desktop file's StartupWMClass and
/// the hicolor icon name (`scripts/install-icon.sh`) must match this exact string.
const app_id = "dev.scottzirkel.Roost";

/// Standard content width for our AdwAlertDialog modals. AlertDialog otherwise
/// shrinks to fit its action labels (or short content), which looks cramped and
/// inconsistent from one dialog to the next; pin the extra-child width so every
/// modal opens at the same comfortable size.
const standard_modal_width: c_int = 600;

/// Flags we force into our own argv before apprt parses config from it:
///   - `--class=<app_id>`: adopt our dedicated GTK app id instead of Ghostty's
///     default `com.mitchellh.ghostty[-debug]`.
///   - `--keybind=ctrl+shift+q=unbind`: drop Ghostty's built-in `ctrl+shift+q →
///     quit` so our window accelerator (`win.reload`) can claim that chord. The
///     terminal surface consumes keys it has bindings for before our GTK accels
///     fire, so without this, Ctrl+Shift+Q never reaches reload. Roost has its
///     own quit on Ctrl+Q, so removing Ghostty's is no loss — and this only
///     touches roost's argv, never the user's real Ghostty.
///   - `--keybind=ctrl+,=unbind`: drop Ghostty's built-in `ctrl+, → open_config`
///     so Ctrl+, opens Roost's own Settings dialog instead. Like ctrl+shift+q,
///     the terminal surface consumes the chord before our window accelerator, so
///     without this the keystroke opens Ghostty's config rather than Settings.
///     The trigger MUST be the unicode `,` (not the physical-key name `comma`,
///     which parses to a different trigger and would not match Ghostty's default
///     `.unicode=','` binding). (The gear header-bar button is action-based and
///     works regardless; this is only for the keyboard accelerator.)
///   - `--desktop-notifications=false`: suppress Ghostty's OSC 9 / OSC 777
///     desktop notifications. The agent (`claude`) emits such an escape on a
///     Stop/needs-input event AND our `roost-notify` Claude Code hook fires a
///     richer `gio.Notification` (custom title/body + the agent's logo, plus the
///     Agent-pane status badge) over `ROOST_SOCK`. Without this, an event pops
///     TWO native notifications; we keep Roost's and drop Ghostty's. The core
///     Surface honors this flag and drops the OSC before it reaches the apprt
///     (`Surface.zig` `desktop_notification` branch), so nothing renders.
const injected_flags = [_][:0]const u8{
    "--class=" ++ app_id,
    "--keybind=ctrl+shift+q=unbind",
    "--keybind=ctrl+,=unbind",
    "--desktop-notifications=false",
};

/// `old` with any `injected_flags` it lacks appended (idempotent, so it's safe
/// across a reload re-exec, which reuses the already-injected argv). Ghostty
/// reads its flags from the arguments it's started with, so passing these in
/// needs no edit to Ghostty source (keeps the additive gate clean).
/// Best-effort: on alloc failure the arguments are returned unchanged.
fn injectArgs(alloc: std.mem.Allocator, old: []const [*:0]const u8) []const [*:0]const u8 {
    var missing: [injected_flags.len]bool = undefined;
    var n: usize = 0;
    for (injected_flags, 0..) |flag, i| {
        missing[i] = for (old) |a| {
            if (std.mem.eql(u8, std.mem.span(a), flag)) break false;
        } else true;
        if (missing[i]) n += 1;
    }
    if (n == 0) return old;
    const new = alloc.alloc([*:0]const u8, old.len + n) catch return old;
    @memcpy(new[0..old.len], old);
    var idx = old.len;
    for (injected_flags, 0..) |flag, i| {
        if (missing[i]) {
            new[idx] = flag.ptr;
            idx += 1;
        }
    }
    return new;
}

pub fn run(environ: std.process.Environ) !void {
    // 1. Inject our forced flags (see injectArgs): `--class` for the app id and
    //    `--keybind=ctrl+shift+q=unbind` so reload can use Ctrl+Shift+Q. Must
    //    run BEFORE Ghostty takes its arguments in step 2.
    const args = injectArgs(std.heap.c_allocator, sys.args());
    sys.setArgs(args);

    // 2. Global process-level state (mirrors main_ghostty.zig). From here on
    //    Roost shares Ghostty's I/O instance, which Ghostty keeps in step with
    //    the environment (see process_env.zig).
    global.init(.{ .main = .{ .environ = environ, .args = .{ .vector = args } } }) catch |err| {
        log.err("failed to initialize global state err={}", .{err});
        std.process.exit(1);
    };
    defer global.deinit();
    sys.setIo(global.io());
    const alloc = global.alloc();

    if (comptime builtin.mode == .debug) {
        log.warn("This is a debug build. Performance will be very poor.", .{});
    }

    // 2. Core (libghostty) App + GTK runtime App. The runtime init instantiates
    //    the GObject `Application` (loads config, registers GResources for the
    //    Surface Blueprint templates).
    const app: *App = try App.create(alloc);
    defer app.destroy();

    var app_runtime: apprt.App = undefined;
    try app_runtime.init(app, .{});
    defer app_runtime.terminate();

    const gapp: *Application = app_runtime.app;

    // 3. Acquire the default GLib main context for this thread.
    const ctx = glib.MainContext.default();
    if (glib.MainContext.acquire(ctx) == 0) return error.ContextAcquireFailed;
    defer {
        gio.Settings.sync();
        while (glib.MainContext.iteration(ctx, 0) != 0) {}
        glib.MainContext.release(ctx);
    }

    // 4. Register the GApplication. Fires `startup` (which calls setDefault so
    //    Application.default() works and Surfaces can pull config). We do NOT
    //    call activate(), which is what would open Ghostty's own window.
    var err_: ?*glib.Error = null;
    if (gapp.as(gio.Application).register(null, &err_) == 0) {
        if (err_) |e| {
            defer e.free();
            log.err("error registering application: {s}", .{e.f_message orelse "(unknown)"});
        }
        return error.ApplicationRegisterFailed;
    }
    std.debug.assert(err_ == null);

    // 4b. Single-instance forwarding. If another roost already holds the app
    //     ID we are the REMOTE process (only possible when single-instance is on,
    //     i.e. a desktop launch). Ask the primary to show its project chooser via
    //     an app-level GAction (forwarded over D-Bus), flush so the message is
    //     actually sent, then exit WITHOUT building a window. We deliberately do
    //     NOT use activate(): Ghostty's Application overrides it to open a window.
    if (gapp.as(gio.Application).getIsRemote() != 0) {
        log.info("remote instance: asking primary to present the chooser, then exiting", .{});
        gapp.as(gio.Application).as(gio.ActionGroup).activateAction("present-chooser", null);
        if (gapp.as(gio.Application).getDbusConnection()) |conn| {
            _ = conn.flushSync(null, null);
        }
        return;
    }

    // 4c. Opened from the desktop launcher with no Roost running, after
    //     `roost close --all`, or while panes kept running without their
    //     window: bring every such window back, rather than only the last
    //     project. `roost reopen` starts them; this process exits without a
    //     window of its own.
    if (internal_os.launchedFromDesktop() and !projectInEnv() and !ipc.liveSiblingExists() and closedWindowCount(alloc) > 0) {
        log.info("desktop launch with windows to bring back: reopening them", .{});
        runRoostCli(alloc, &.{"reopen"});
        return;
    }

    // 5. Build our window. A libadwaita window, so Roost's dialogs open inside
    //    it. In a plain GTK window each dialog opens as a separate small window,
    //    which a tiling WM floats and may decorate (Omarchy gives every floating
    //    window a title bar).
    const adw_window = gobject.ext.newInstance(adw.ApplicationWindow, .{
        .application = gapp.as(gtk.Application),
    });
    const window = adw_window.as(gtk.ApplicationWindow);
    // A libadwaita window has no title bar slot: the header bar and the
    // workspace go in a toolbar view instead. Raised with a border, to look as
    // the header bar did as a title bar.
    const frame = adw.ToolbarView.new();
    frame.setTopBarStyle(.raised_border);
    adw_window.setContent(frame.as(gtk.Widget));
    window.as(gtk.Window).setTitle("Roost");
    // A generous default size so all four quadrants are usable on first launch
    // (the Git/lazygit pane in particular needs real height, or lazygit prints
    // "Not enough space to render panels"). We also maximize on present below
    // so the very first frame uses the whole monitor where the WM allows it.
    window.as(gtk.Window).setDefaultSize(1600, 1000);

    // Load Roost's user settings (agent, audio, scratchpad persistence). Lives
    // in this frame for the whole run; the settings UI mutates it via `&cfg` and
    // saves. Loaded BEFORE the agent command so `agent` can feed resolveAgentCmd.
    var cfg = Config.load(alloc);
    defer cfg.deinit();
    // Apply the persisted focus-follows-mouse + show-pane-titles preferences
    // before any pane is built, so the initial state (and the stateful action
    // below) match config.
    tree.setFollowMouse(cfg.focus_follows_mouse);
    tree.setShowPaneTitles(cfg.show_pane_titles);
    // Read once per start. Panes that already run in the server stay
    // there even when it's turned off (`session_client.claim`).
    session_client.init(cfg.session_server);

    // 6. Build the role-typed 4-pane workspace. Git pane runs lazygit if it's
    //    on PATH, else the user's shell (so the demo shows no error cards).
    const git_cmd: ?[:0]const u8 = if (lazygitAvailable()) "lazygit" else null;
    // The Files pane runs yazi, or the shell when it isn't installed.
    tree.setFilesCommand(if (commandOnPath("yazi")) "yazi" else null);
    if (git_cmd != null) {
        log.info("git pane: lazygit found on PATH", .{});
    } else {
        log.info("git pane: lazygit not found, falling back to shell", .{});
    }

    // Resolve the Agent pane command: prefer $ROOST_AGENT, else the configured
    // `agent` (default `claude`); run it only if it's on PATH, otherwise fall
    // back to the user's shell (null). Snapshotted into a process-lifetime copy
    // so a later Settings edit to `cfg.agent` can't dangle the spawned panes.
    const agent_cmd: ?[:0]const u8 = resolveAgentCmd(alloc, cfg.agent);
    if (agent_cmd) |c| {
        log.info("agent pane: running '{s}'", .{c});
    } else {
        log.info("agent pane: no agent command on PATH, falling back to shell", .{});
    }

    // Resolve the project directory: ROOST_PROJECT env var (if it's a real
    // directory) -> the process cwd (where `roost` was launched) -> null
    // (panes inherit Ghostty's default). We use an env var rather than a
    // positional CLI arg because Ghostty's own config loader parses argv and
    // would reject a bare path as an invalid config field. All terminal panes,
    // including the Git/lazygit pane, launch here, so lazygit sees the repo.
    // `Surface.new` dupes the cwd string, so the Project may move/free freely
    // afterward.
    // A desktop relaunch while another roost is already running opens the
    // project CHOOSER (each window picks its own project) instead of auto-
    // opening the last project. A first launch (no sibling) still opens the
    // last project directly. CLI launches (ROOST_PROJECT/cwd) are unaffected.
    const open_chooser_on_start = internal_os.launchedFromDesktop() and !projectInEnv() and ipc.liveSiblingExists();
    const project_dir: ?Project = if (open_chooser_on_start) null else resolveInitialProject(alloc);

    const pane_cwd: ?[:0]const u8 = if (project_dir) |p| p.path else null;
    if (project_dir) |p| project.recordRecent(alloc, p.path);

    // Reflect the project in the window title.
    setWindowTitle(alloc, window, project_dir);

    // Load any saved layout. Parsed into an arena that must outlive
    // Workspace.init (which reads the parsed layout); we free it right after.
    // Order: this project's own saved layout → the user's default layout (if any)
    // → null (the built-in 2x2). A missing/malformed file falls through.
    var layout_arena = std.heap.ArenaAllocator.init(alloc);
    const saved = loadLayout(alloc, layout_arena.allocator(), pane_cwd orelse "");
    if (saved != null) log.info("restoring saved layout", .{});

    // 6b. roost IPC socket. Create + listen BEFORE building the workspace so
    //     ROOST_SOCK is exported into the environment that every spawned pane
    //     (including the `claude` Agent pane) inherits. The server runs on the
    //     default GLib main context our loop already pumps — no extra thread.
    //
    //     `workspace` is declared undefined here and filled just below; the
    //     server only dereferences `&workspace` when an event fires, which can
    //     only happen once we're in the run loop (after the assignment). The
    //     stack address of `workspace` is stable for the whole run.
    // Tidy the runtime dir: drop any `roost-<pid>.sock` left behind by a
    // crashed/SIGKILLed instance (only a clean exit unlinks its own). Harmless
    // clutter otherwise, but it accumulates across launches.
    ipc.sweepStaleSockets(alloc);

    var workspace: Workspace = undefined;
    var server: ipc.Server = undefined;
    var have_server = false;
    if (server.init(alloc, gapp, &workspace, &cfg)) {
        have_server = true;
    } else |err| {
        log.warn("ipc socket unavailable (agent notifications disabled) err={}", .{err});
    }
    defer if (have_server) server.deinit();
    if (have_server) if (pane_cwd) |p| session_client.claim(p, server.path);

    // Resolve the scratchpad file for this project (Workspace dupes it, so we
    // free our copy right after).
    const scratch_path = cfg.scratchpadPathFor(alloc, pane_cwd orelse "");
    defer if (scratch_path) |p| alloc.free(p);
    // After a reload, resume each Agent pane's Claude session (see doReload).
    // Taken out of the environment first, so no pane or new window inherits it.
    // Services a reload left running: taken out of the environment before
    // any pane starts, so a pane's shell doesn't inherit them.
    services.takeHandoff();
    if (sys.getenv("ROOST_RELOAD_RULE")) |rule| {
        const ws = sys.getenv("ROOST_RELOAD_WORKSPACE") orelse "";
        if (ws.len > 0) {
            const ca = std.heap.c_allocator;
            if (ca.dupeSentinel(u8, rule, 0)) |r| {
                if (ca.dupeSentinel(u8, ws, 0)) |w| reload_place = .{ .rule = r, .workspace = w } else |_| ca.free(r);
            } else |_| {}
        }
        process_env.unset("ROOST_RELOAD_RULE");
        process_env.unset("ROOST_RELOAD_WORKSPACE");
    }
    if (sys.getenv("ROOST_HELD_NOT_SENT")) |n| {
        reload_held_not_sent = std.fmt.parseInt(usize, n, 10) catch 0;
        process_env.unset("ROOST_HELD_NOT_SENT");
    }
    if (sys.getenv("ROOST_RESUME_SESSIONS")) |sessions| {
        tree.queueResumes(sessions);
        log.info("resuming agent sessions: {s}", .{sessions});
        process_env.unset("ROOST_RESUME_SESSIONS");
    } else if (sys.getenv("ROOST_RESUME_SAVED") != null) {
        // `roost reopen`: the user asked for these windows back, so resume
        // the saved conversations instead of asking about each one.
        if (saved) |ser| {
            var buf: [1024]u8 = undefined;
            const sessions = tree.savedSessions(ser, &buf);
            tree.queueResumes(sessions);
            log.info("reopen: resuming saved agent sessions: {s}", .{sessions});
        }
    }
    process_env.unset("ROOST_RESUME_SAVED");
    // What the panes showed when this project last closed or reloaded.
    var history_buf: [std.fs.max_path_bytes]u8 = undefined;
    const history_dir = if (pane_cwd) |p| screen_history.dirFromEnv(&history_buf, p) else null;
    if (history_dir) |d| tree.showHistoryFrom(d);
    workspace = Workspace.init(alloc, git_cmd, agent_cmd, pane_cwd, saved, .{
        .path = scratch_path,
        .autosave = cfg.scratchpad_autosave,
    });
    tree.clearResumes();
    // Shown once: the panes hold their copies now.
    tree.clearHistory();
    if (history_dir) |d| screen_history.clear(d);
    layout_arena.deinit(); // the parsed layout is no longer needed once the tree is built
    // A window started after a crash finds each Agent's session by the pane
    // id saved here, so save the ids now, not at the first change.
    if (session_client.current() != null) if (pane_cwd) |p| {
        if (workspace.serialize(alloc)) |bytes| {
            defer alloc.free(bytes);
            project.writeLayout(alloc, p, bytes);
        } else |_| {}
    };
    workspace.window = window.as(gtk.Window); // for live-focus sync on ops
    frame.setContent(workspace.root);

    // Shared context for handlers that need to rebuild the workspace (the
    // project picker). Lives in this frame for the whole run loop. It owns the
    // resolved Project; a sentinel-pathed empty Project stands in if resolution
    // failed so the field is always a valid (freeable) value.
    var app_ctx: AppContext = .{
        .alloc = alloc,
        .window = window,
        .frame = frame,
        .git_cmd = git_cmd,
        .agent_cmd = agent_cmd,
        .workspace = &workspace,
        .config = &cfg,
        .current = project_dir orelse .{ .alloc = alloc, .path = "" },
    };
    defer if (app_ctx.current.path.len > 0) app_ctx.current.deinit();
    defer actions.freeActions(app_ctx.alloc, app_ctx.actions);
    defer actions.freeActions(app_ctx.alloc, app_ctx.saved);
    defer app_ctx.suggest_arena.deinit();

    // Name this window's project in its agent notifications. Wired here rather
    // than at `server.init` (above) because the AppContext doesn't exist yet at
    // that point. A pointer to the field — which `rebuildWorkspace` reassigns in
    // place — so switching projects re-points the notifications with it.
    if (have_server) {
        server.project = &app_ctx.current;
        server.host = .{ .ctx = &app_ctx, .handle = onControlRequest };
        app_ctx.server = &server;
    }

    // 6.5 Agent-state detection. Polls every live agent pane's visible screen so
    //     un-hooked agents (and any agent that isn't Claude) still get a live
    //     badge. Panes driven by the `ROOST_SOCK` hooks opt out of this
    //     automatically — see `Tree.pollLeaf`. Removed below so the callback can
    //     never fire against a freed workspace/context.
    app_ctx.detect_source = glib.timeoutAdd(detect_interval_ms, onDetectTick, &app_ctx);
    defer if (app_ctx.detect_source != 0) {
        _ = glib.Source.remove(app_ctx.detect_source);
        app_ctx.detect_source = 0;
    };

    // 7. Wire close affordances so nothing is dead.
    //
    //    (a) A `win.close` GAction on the window. GTK windows expose the `win`
    //        action group automatically, so `win.close` is reachable from any
    //        accelerator/menu wired to it. Activating it closes the window.
    const close_action = gio.SimpleAction.new("close", null);
    defer close_action.unref();
    _ = gio.SimpleAction.signals.activate.connect(
        close_action,
        *gtk.Window,
        onCloseAction,
        window.as(gtk.Window),
        .{},
    );
    window.as(gio.ActionMap).addAction(close_action.as(gio.Action));

    //    (b) The window's own close-request (title-bar close, cmd/ctrl-driven
    //        close, Ctrl+Q via win.close) saves the layout, flips our run loop
    //        off, and lets GTK destroy the window.
    _ = gtk.Window.signals.close_request.connect(
        window.as(gtk.Window),
        *AppContext,
        onWindowCloseRequest,
        &app_ctx,
        .{},
    );

    //    (b2) The window's focus widget changing drives the active-pane
    //         indicator. One handler covers every path that moves GTK focus —
    //         mouse clicks, keyboard nav actions, and programmatic grabs (split/
    //         close all route through `pane.focus()` -> `grabFocus`). `&workspace`
    //         is updated in place across project rebuilds, so it always reflects
    //         the live tree.
    _ = gobject.Object.signals.notify.connect(
        window,
        *Workspace,
        onWindowFocusChanged,
        &workspace,
        .{ .detail = "focus-widget" },
    );

    //    (c) Each terminal surface's `close-request`: a pane's child process
    //        exiting (or the user clicking the "process exited" Close button)
    //        auto-closes just that pane (`onSurfaceCloseRequest`), collapsing its
    //        sibling up. Closing the last pane quits. The stable `&app_ctx` is
    //        passed through so the handler can map the surface back to its pane.
    workspace.connectCloseRequests(onSurfaceCloseRequest, &app_ctx);

    // 7b. Keyboard shortcuts. We mirror Ghostty's own approach (see
    //     application.zig `syncActionAccelerator`): register `gio.SimpleAction`s
    //     on the window's `win` action group, then bind accelerators to their
    //     detailed `win.<name>` action strings via the GtkApplication. The
    //     SimpleActions are owned by the window's ActionMap after `addAction`.
    const gtk_app = gapp.as(gtk.Application);
    setupShortcuts(window, gtk_app, &app_ctx);

    // Header bar (set after shortcuts so its buttons' actions exist). It's the
    // frame's top bar, so it persists across workspace rebuilds. Register our
    // bundled icons first so the bar's split buttons can resolve them.
    registerBundledIcons(window);
    // Load the wired actions for this project BEFORE the header bar, which builds
    // the per-action buttons from them.
    // Your login shell's environment, for services and actions. After the
    // IPC server exports ROOST_SOCK, so they inherit it.
    shell_env.start(services.shellEnvDone);
    services.init(gapp.as(gio.Application));
    loadActions(&app_ctx);
    installHeaderBar(&app_ctx);
    // Services a reload left running carry on; the rest that may start do.
    services.adoptFromEnv();
    services.startReady();

    // 8. Present and focus the first leaf (the default 2x2 makes that the Agent
    //    pane; a restored layout focuses whatever leaf comes first in tree
    //    order). We do NOT force-maximize: on a tiling WM (Hyprland) the window
    //    is tiled to the user's own layout/rules anyway, and on a floating WM it
    //    opens at the generous setDefaultSize above. Divider positions are
    //    restored/centered by the tree once GTK has allocated each Paned (see
    //    tree.zig applyRatioOnAllocate).
    window.as(gtk.Window).present();
    if (reload_place != null) _ = glib.timeoutAdd(250, onPlaceTick, null);
    installPaneCss(window);
    installScratchFontCss(&app_ctx);
    workspace.focusIndex(0);
    workspace.updateHighlight();

    // Desktop launch that resolved no last project (e.g. first-ever run): pop the
    // chooser so the user can pick a recent or open/create one.
    const showing_chooser = project_dir == null and internal_os.launchedFromDesktop();
    if (showing_chooser) {
        presentChooser(&app_ctx);
    }

    // First-run discoverability: once ever, after a real workspace is up, point
    // the user at the keyboard cheat-sheet. Skipped when the chooser is showing
    // (no project) so two dialogs don't stack — it then shows on the next launch
    // that opens a project. Best-effort; a missing/unwritable config dir just
    // means it stays silent.
    if (!showing_chooser and !firstRunDone(alloc)) {
        markFirstRunDone(alloc);
        presentFirstRunHint(&app_ctx);
    }

    // 9. Run our own loop, ticking the core app each iteration. It never ends
    //    normally: closing the window exits the process (`exitNow`), so the
    //    deferred teardown above runs only when a tick fails. `tickApp` is
    //    `app.tick` plus noting each shell command's end, for `roost shell`.
    log.debug("entering roost runloop", .{});
    while (true) {
        _ = glib.MainContext.iteration(ctx, 1);
        try terminal_pane.tickApp(app, &app_runtime);
    }
}

/// Returns true if `lazygit` is found (and executable) on PATH. Reuses
/// Ghostty's PATH-resolution helper; any error or miss returns false.
fn lazygitAvailable() bool {
    return commandOnPath("lazygit");
}

/// Returns true if `cmd` resolves to an executable on PATH. Reuses Ghostty's
/// PATH-resolution helper; any error or miss returns false.
///
/// Note `expand` returns any string containing `/` verbatim without stat-ing
/// it, so a path-shaped command always "resolves". That laxness is Ghostty's
/// and is left alone here — the check is a UX guard (fall back to a plain shell
/// rather than show a "command not found" pane), not a security boundary.
fn commandOnPath(cmd: []const u8) bool {
    const alloc = global.alloc();
    const found = process_env.findOnPath(alloc, cmd) catch return false;
    if (found) |p| {
        alloc.free(p);
        return true;
    }
    return false;
}

/// Resolve the Agent pane command: `$ROOST_AGENT` if set, else `configured`
/// (the `agent` setting, default `claude`). The resolved command is used ONLY if
/// it is found on PATH; otherwise we return null so the Agent pane falls back to
/// the user's shell. Returns a process-lifetime copy (owned by `alloc`, never
/// freed): `configured` is owned by the live Config and may be replaced when the
/// user edits the agent in Settings, but the panes were spawned with this value,
/// so we keep a stable snapshot.
fn resolveAgentCmd(alloc: std.mem.Allocator, configured: [:0]const u8) ?[:0]const u8 {
    const cmd: [:0]const u8 = sys.getenv("ROOST_AGENT") orelse configured;
    if (cmd.len == 0) return null;
    // The command is spawned via `.shell`, so arguments are legal: `claude
    // --resume`, `codex exec`. But the PATH check has to be made against the
    // *executable* alone — expanding the whole string looks for a binary
    // literally named "claude --resume", misses, and silently drops the pane to
    // a bare shell.
    //
    // Whole string first so nothing that resolved before stops resolving (an
    // unquoted path containing spaces, say); the executable token is the
    // fallback that makes arguments work.
    if (!commandOnPath(cmd) and !commandOnPath(detect.firstToken(cmd))) return null;
    // On OOM fall back to the shell (the null contract) rather than returning the
    // borrowed `configured` string: it's owned by the live Config and a later
    // Settings agent edit frees it, which would dangle this snapshot.
    return alloc.dupeSentinel(u8, cmd, 0) catch null;
}

/// Resolve the project to open on launch.
///   - `ROOST_PROJECT` set, or a terminal launch → `Project.resolve`
///     (env var → cwd), i.e. open the directory we were launched in.
///   - A desktop launch with NO explicit project → the most-recent *existing*
///     project from the recents list (the "last project"); null if none, in
///     which case `run` pops the chooser.
fn resolveInitialProject(alloc: std.mem.Allocator) ?Project {
    const has_env = if (sys.getenv("ROOST_PROJECT")) |v| v.len > 0 else false;

    if (!has_env and internal_os.launchedFromDesktop()) {
        const recents = project.readRecents(alloc) catch return null;
        defer {
            for (recents) |r| alloc.free(r);
            alloc.free(recents);
        }
        for (recents) |r| {
            if (Project.fromPath(alloc, r)) |p| return p else |_| {}
        }
        return null;
    }

    return Project.resolve(alloc) catch |err| {
        log.warn("could not resolve project dir, panes inherit default cwd err={}", .{err});
        return null;
    };
}

/// `win.close` GAction handler: ask the window to close.
fn onCloseAction(_: *gio.SimpleAction, _: ?*glib.Variant, window: *gtk.Window) callconv(.c) void {
    window.close();
}

/// Window `notify::focus-widget` handler: the GTK focus moved, so re-point the
/// active-pane highlight at whichever pane now holds focus. Covers mouse clicks,
/// keyboard nav, and programmatic grabs alike (all change the window's focus
/// widget). `ws` is `&workspace`, updated in place across rebuilds.
fn onWindowFocusChanged(_: *gtk.ApplicationWindow, _: *gobject.ParamSpec, ws: *Workspace) callconv(.c) void {
    ws.updateHighlight();
}

/// Bytes of the GResource holding Roost's bundled symbolic icons, compiled by
/// build.sh (glib-compile-resources) and embedded so the binary is self-
/// contained — Roost never depends on the user's installed icon theme.
const bundled_icons = @embedFile("icons.gresource");

/// Register the bundled icons so the icon theme resolves them by name (with the
/// usual symbolic recoloring). Call once, before building the header bar.
fn registerBundledIcons(window: *gtk.ApplicationWindow) void {
    const data = glib.Bytes.new(bundled_icons.ptr, bundled_icons.len);
    defer data.unref();
    var gerr: ?*glib.Error = null;
    const resource = gio.Resource.newFromData(data, &gerr) orelse {
        if (gerr) |e| {
            log.warn("could not load bundled icons: {s}", .{e.f_message orelse "(unknown)"});
            e.free();
        }
        return;
    };
    gio.resourcesRegister(resource);
    const theme = gtk.IconTheme.getForDisplay(window.as(gtk.Widget).getDisplay());
    theme.addResourcePath("/dev/scottzirkel/roost/icons");
}

/// Build the window's header bar: split-right/down + the wired-action buttons on
/// the left, then Help + a Settings (cog) button on the right, each wired to its
/// `win.*` action. Set as the window titlebar so it persists across workspace
/// rebuilds (which only swap the child). The action buttons live in a held box
/// (`a.actions_box`) that `rebuildActionButtons` (re)fills from `a.actions`.
fn installHeaderBar(a: *AppContext) void {
    const window = a.window;
    const bar = gtk.HeaderBar.new();
    // Hide the CSD min/max/close controls: on a tiling WM the WM + Ctrl+Q manage
    // the window, and it keeps the bar minimal.
    bar.setShowTitleButtons(0);

    // Layout actions on the LEFT: split the focused pane right / down. The arrow
    // points where the new pane lands. (Yaru/Adwaita lack a clean split glyph, so
    // we use reliable directional arrows + tooltips.)
    const split_r = gtk.Button.new();
    split_r.setIconName("roost-split-right-symbolic");
    split_r.as(gtk.Widget).setTooltipText("Add pane right (Ctrl+Shift+R)");
    split_r.as(gtk.Actionable).setActionName("win.split-h");
    bar.packStart(split_r.as(gtk.Widget));

    const split_d = gtk.Button.new();
    split_d.setIconName("roost-split-down-symbolic");
    split_d.as(gtk.Widget).setTooltipText("Add pane down (Ctrl+Shift+D)");
    split_d.as(gtk.Actionable).setActionName("win.split-v");
    bar.packStart(split_d.as(gtk.Widget));

    // Wired actions live in ONE dropdown (menu button) listing them by label, so
    // the header isn't littered with identical buttons. Rebuilt on project switch.
    const actions_btn = gtk.MenuButton.new();
    actions_btn.setIconName("roost-action-symbolic");
    actions_btn.setAlwaysShowArrow(1);
    actions_btn.as(gtk.Widget).setTooltipText("Run action (Ctrl+Shift+P)");
    a.actions_menu = actions_btn;
    actions_btn.setCreatePopupFunc(onActionMenuPopup, a, null);
    bar.packStart(actions_btn.as(gtk.Widget));
    rebuildActionMenu(a);

    // Services: actions that keep running. Hidden while there are none.
    bar.packStart(services.headerButton(window.as(gtk.Window)));

    // Activity indicator: a spinner + the running action's name, shown only while
    // actions run; click opens the live-output modal. Hidden when nothing runs.
    const activity = gtk.Button.new();
    const abox = gtk.Box.new(.horizontal, 6);
    const spinner = gtk.Spinner.new();
    abox.append(spinner.as(gtk.Widget));
    const alabel = gtk.Label.new(null);
    alabel.setMaxWidthChars(28);
    abox.append(alabel.as(gtk.Widget));
    activity.setChild(abox.as(gtk.Widget));
    activity.as(gtk.Widget).setTooltipText("Running actions — click to view live output");
    activity.as(gtk.Widget).setVisible(0);
    _ = gtk.Button.signals.clicked.connect(activity, *AppContext, onActivityClicked, a, .{});
    a.activity_button = activity;
    a.activity_spinner = spinner;
    a.activity_label = alabel;
    bar.packStart(activity.as(gtk.Widget));
    updateActivityIndicator(a);

    // Shown while `roost reload` waits for the window to be free.
    const reload_btn = gtk.Button.newWithLabel("Reload waiting");
    reload_btn.as(gtk.Widget).setVisible(0);
    _ = gtk.Button.signals.clicked.connect(reload_btn, *AppContext, onReloadButton, a, .{});
    a.reload_button = reload_btn;
    bar.packStart(reload_btn.as(gtk.Widget));

    // Right side: Help then Settings (cog). packEnd stacks right-to-left, so to
    // read "Help, cog" left-to-right we pack the cog first (rightmost), then Help.
    const settings = gtk.Button.new();
    settings.setIconName("roost-settings-symbolic");
    settings.as(gtk.Widget).setTooltipText("Settings (Ctrl+,)");
    settings.as(gtk.Actionable).setActionName("win.show-settings");
    bar.packEnd(settings.as(gtk.Widget));

    const help = gtk.Button.new();
    help.setIconName("roost-help-symbolic");
    help.as(gtk.Widget).setTooltipText("Keyboard shortcuts (Ctrl+Shift+/)");
    help.as(gtk.Actionable).setActionName("win.show-help");
    bar.packEnd(help.as(gtk.Widget));

    // The window menu: closing and reopening every window, reload and quit.
    const menu = gio.Menu.new();
    defer menu.unref(); // setMenuModel takes its own ref
    const windows = gio.Menu.new();
    defer windows.unref();
    windows.append("Close All Windows…", "win.close-all");
    windows.append("Reopen Closed Windows", "win.reopen-closed");
    menu.appendSection(null, windows.as(gio.MenuModel));
    const this = gio.Menu.new();
    defer this.unref();
    this.append("Reload", "win.reload");
    this.append("Quit", "win.close");
    menu.appendSection(null, this.as(gio.MenuModel));
    const menu_btn = gtk.MenuButton.new();
    menu_btn.setIconName("roost-menu-symbolic");
    menu_btn.as(gtk.Widget).setTooltipText("Window menu");
    menu_btn.setMenuModel(menu.as(gio.MenuModel));
    // Grey out Reopen when there's nothing to reopen, checked as it opens.
    if (menu_btn.getPopover()) |pop| _ = gtk.Widget.signals.show.connect(pop.as(gtk.Widget), *AppContext, onWindowMenuShow, a, .{});
    bar.packEnd(menu_btn.as(gtk.Widget));

    a.frame.addTopBar(bar.as(gtk.Widget));
}

/// Install the app-level CSS for the pane frames + active-pane indicator. Every
/// leaf box carries `.roost-pane` (a faint, constant-width border); the focused
/// pane also carries `.roost-active`, which only brightens the border color — no
/// size change, so the terminal grid never reflows when focus moves. Registered
/// once on the window's display; GTK keeps a single provider per display.
fn installPaneCss(window: *gtk.ApplicationWindow) void {
    const css =
        \\.roost-pane { border: 1px solid rgba(255, 255, 255, 0.06); }
        \\.roost-pane.roost-active { border-color: rgba(255, 255, 255, 0.26); }
        \\.roost-pane.roost-popup {
        \\  border-color: rgba(255, 255, 255, 0.26);
        \\  border-radius: 8px;
        \\  background-color: @window_bg_color;
        \\  box-shadow: 0 12px 40px rgba(0, 0, 0, 0.5);
        \\}
        \\.roost-popup-backdrop { background-color: rgba(0, 0, 0, 0.4); }
    ;
    const provider = gtk.CssProvider.new();
    defer provider.unref(); // the display takes its own ref in addProviderForDisplay
    const bytes = glib.Bytes.new(css.ptr, css.len);
    defer bytes.unref();
    provider.loadFromBytes(bytes);
    gtk.StyleContext.addProviderForDisplay(
        window.as(gtk.Widget).getDisplay(),
        provider.as(gtk.StyleProvider),
        gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 10,
    );
}

/// Install the display-wide CSS provider that fonts the scratchpad
/// (`.roost-scratchpad`, family/size from config). The provider is kept on
/// `app_ctx` so a Settings change can rebuild it live (`loadScratchFontCss`).
fn installScratchFontCss(a: *AppContext) void {
    const provider = gtk.CssProvider.new(); // kept for the process lifetime
    a.scratch_font_provider = provider;
    loadScratchFontCss(a);
    gtk.StyleContext.addProviderForDisplay(
        a.window.as(gtk.Widget).getDisplay(),
        provider.as(gtk.StyleProvider),
        gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 11, // above the pane-frame CSS
    );
}

/// (Re)load the scratchpad font CSS into the held provider from the current
/// config. Updates every open scratchpad immediately. No-op before install.
fn loadScratchFontCss(a: *AppContext) void {
    const provider = a.scratch_font_provider orelse return;
    const fam = a.config.scratchpad_font_family orelse "monospace";
    var buf: [512]u8 = undefined;
    const css: [:0]const u8 = if (a.config.scratchpad_font_size) |sz|
        std.fmt.bufPrintSentinel(&buf, ".roost-scratchpad, .roost-scratchpad text {{ font-family: \"{s}\"; font-size: {d}pt; }}", .{ fam, sz }, 0) catch return
    else
        std.fmt.bufPrintSentinel(&buf, ".roost-scratchpad, .roost-scratchpad text {{ font-family: \"{s}\"; }}", .{fam}, 0) catch return;
    const bytes = glib.Bytes.new(css.ptr, css.len);
    defer bytes.unref();
    provider.loadFromBytes(bytes);
}

/// Window `close-request` handler. Both Ctrl+Q (`win.close`) and the WM close
/// button funnel through here, so it's the one place to gate quitting. We veto
/// the first request and show an unconditional confirmation; on confirm,
/// `doQuit` sets `quit_confirmed` and re-issues the close, which lands back here
/// and proceeds: stop actions, save the layout, and exit (`exitNow`).
fn onWindowCloseRequest(_: *gtk.Window, app_ctx: *AppContext) callconv(.c) c_int {
    if (!app_ctx.quit_confirmed) {
        confirmQuit(app_ctx);
        return @intFromBool(true); // veto: keep the window open behind the dialog
    }
    // Committed to closing: stop any in-flight action's idle callback from
    // touching the workspace as it tears down (it'll just free its payload)…
    actions_alive = false;
    // …and TERM their child process groups so they don't orphan to init — the
    // quit dialog promises to "end everything running in it." (Order: flip the
    // flag first so the children's exit idles no-op against the torn-down state.)
    stopActiveRuns();
    saveLayout(app_ctx);
    saveHistory(app_ctx);
    if (app_ctx.keep_sessions) {
        // Keep Running: the server keeps the panes for the next window on
        // this project, pop-ups included, as after a crash.
        log.info("quitting with Keep Running: the panes in the session server keep running", .{});
    } else {
        // Quitting ends what runs in the window, as it would without the
        // session server, and frees its slot.
        session_client.endAll();
        session_client.release();
    }
    // Services get Ctrl+C and a few seconds to clean up, like in a terminal.
    services.stopAllBlocking();
    exitNow(app_ctx);
}

/// End the process without tearing the window down: write what still needs
/// writing, then `_exit`.
///
/// Letting GTK destroy the window unrealizes every terminal's GL area, and on
/// NVIDIA that sometimes faults inside the driver (the close crash in
/// docs/development.md). The process is ending anyway, so skip the teardown,
/// the way reload's `execve` already does. The kernel hangs up each pane's
/// terminal as our file descriptors close, which ends the processes in it,
/// just as it does on reload. `_exit`, not `exit`, so no library's exit
/// handler runs while the renderer threads still hold GL.
///
/// Everything teardown did that outlives the process happens here instead:
/// the scratchpad's pending autosave, the socket file and GSettings.
fn exitNow(app_ctx: *AppContext) noreturn {
    if (app_ctx.workspace.scratchpad()) |s| s.flush();
    if (app_ctx.server) |s| s.deinit();
    gio.Settings.sync();
    log.info("window closed; exiting", .{});
    std.c._exit(0);
}

/// The quit confirmation. Quit is the default, so Ctrl+Q then Enter quits;
/// Close All Windows sits beside it for a restart, never the default. When
/// panes run in the session server, Keep Running (Alt+K) closes the window
/// and leaves them running for the next window on the project.
fn confirmQuit(a: *AppContext) void {
    const keep = if (session_client.current() != null) a.workspace.keepable() else tree.Tree.Keepable{};
    const plain = "This closes the window and ends everything running in it. Close All Windows closes every Roost window, saving them so they can all be reopened.";
    var buf: [640]u8 = undefined;
    const body: [:0]const u8 = if (keep.panes == 0) plain else std.fmt.bufPrintSentinel(
        &buf,
        "{s}Quit closes the window and ends everything running in it. Keep Running closes it but leaves {s} running until you open the project again. Close All Windows closes every Roost window, saving them so they can all be reopened.",
        .{ busyWords(keep), keptWords(keep) },
        0,
    ) catch plain;
    const dialog = adw.AlertDialog.new("Quit Roost?", body);
    dialog.addResponse("cancel", "Cancel");
    dialog.addResponse("closeall", "Close All Windows");
    if (keep.panes > 0) dialog.addResponse("keep", "_Keep Running");
    dialog.addResponse("quit", "Quit");
    dialog.setResponseAppearance("quit", .destructive);
    dialog.setDefaultResponse("quit");
    dialog.setCloseResponse("cancel"); // Esc always cancels.
    dialog.choose(a.window.as(gtk.Widget), null, onQuitResponse, a);
}

/// What's busy in the panes Keep Running would keep, as the dialog's first
/// sentence, or "".
fn busyWords(keep: tree.Tree.Keepable) []const u8 {
    if (keep.agent_working and keep.command) return "The agent is working, and a command is running in the Shell pane. ";
    if (keep.agent_working) return "The agent is working. ";
    if (keep.command) return "A command is running in the Shell pane. ";
    return "";
}

/// What Keep Running keeps, by role: "the agent and the shell".
fn keptWords(keep: tree.Tree.Keepable) []const u8 {
    const a = keep.agent;
    const s = keep.shell;
    const e = keep.editor;
    if (a and s and e) return "the agent, the shell and the editor";
    if (a and s) return "the agent and the shell";
    if (a and e) return "the agent and the editor";
    if (s and e) return "the shell and the editor";
    if (a) return "the agent";
    if (s) return "the shell";
    if (e) return "the editor";
    return "its panes";
}

fn onQuitResponse(source: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return));
    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    const response = std.mem.span(dialog.chooseFinish(res));
    if (std.mem.eql(u8, response, "quit")) {
        doQuit(a);
    } else if (std.mem.eql(u8, response, "keep")) {
        a.keep_sessions = true;
        doQuit(a);
    } else if (std.mem.eql(u8, response, "closeall")) closeAllWindows(a);
}

// --- Close all / reopen -------------------------------------------------------
// The work is the CLI's (`roost close --all`, `roost reopen` in cli.zig); the
// window runs it, so the two can't drift apart.

fn projectInEnv() bool {
    const v = sys.getenv("ROOST_PROJECT") orelse return false;
    return v.len > 0;
}

/// How many windows `roost reopen` would open: those `roost close --all`
/// saved, and those whose panes kept running in the session server after
/// the window went (Keep Running, or a crash).
fn closedWindowCount(alloc: std.mem.Allocator) usize {
    return closedWindowCountExcept(alloc, "");
}

/// The same, leaving out `skip`, this window's own project, which reopen
/// skips.
fn closedWindowCountExcept(alloc: std.mem.Allocator, skip: []const u8) usize {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    const kept = kept_windows.list(ar, sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp", kept_windows.system) catch &.{};
    var projects: std.ArrayListUnmanaged([]const u8) = .empty;
    if (resume_core.closedPath(ar, sys.getenv("XDG_STATE_HOME"), sys.getenv("HOME"))) |path| {
        for (resume_core.loadClosed(ar, path).windows) |w| projects.append(ar, w.project) catch {};
    }
    var n: usize = 0;
    for (kept_windows.without(ar, projects.items, kept) catch projects.items) |p| {
        if (!std.mem.eql(u8, p, skip)) n += 1;
    }
    for (kept) |k| {
        if (!std.mem.eql(u8, k.project, skip)) n += 1;
    }
    return n;
}

/// Run this binary's `roost <args>` in the background, detached (`setsid`),
/// so it outlives this window: `roost close --all` closes the window it was
/// started from last, which it finds through our `ROOST_SOCK`. argv[0], not
/// /proc/self/exe, which points at a deleted file after a rebuild.
fn runRoostCli(alloc: std.mem.Allocator, args: []const []const u8) void {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(alloc);
    argv.appendSlice(alloc, &.{ "/bin/sh", "-c", "setsid \"$@\" </dev/null >/dev/null 2>&1 &", "sh", std.mem.span(sys.args()[0]) }) catch return;
    argv.appendSlice(alloc, args) catch return;
    _ = sys.spawnAndWait(argv.items, null, null) catch |err| {
        log.warn("could not run roost {s}: {}", .{ args[0], err });
        return;
    };
    log.info("started roost {s}", .{args[0]});
}

/// Close every Roost window, this one last. Each saves its layout and
/// conversations, and the list is saved for reopening.
fn closeAllWindows(a: *AppContext) void {
    runRoostCli(a.alloc, &.{ "close", "--all", "--yes" });
}

/// `win.close-all` (Ctrl+Shift+Alt+Q): list the windows, then ask. The list
/// comes from `roost status --all`, run asynchronously, because this window
/// answers it too and must keep its loop running meanwhile.
fn onCloseAll(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    const argv = [_:null]?[*:0]const u8{ sys.args()[0], "status", "--all", "--json" };
    var gerr: ?*glib.Error = null;
    const proc = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true, .stderr_silence = true }, &gerr) orelse {
        if (gerr) |e| e.free();
        return presentCloseAll(a, "");
    };
    proc.communicateUtf8Async(null, null, onCloseAllStatus, a);
}

fn onCloseAllStatus(source: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return));
    const proc = gobject.ext.cast(gio.Subprocess, source orelse return) orelse return;
    defer proc.unref();
    var stdout: ?[*:0]u8 = null;
    var gerr: ?*glib.Error = null;
    _ = proc.communicateUtf8Finish(res, @ptrCast(&stdout), null, &gerr);
    defer if (stdout) |o| glib.free(o);
    defer if (gerr) |e| e.free();
    presentCloseAll(a, if (stdout) |o| std.mem.span(o) else "");
}

/// The close-all confirmation, listing the windows from `status_json` (empty
/// when the list couldn't be read). Cancel is the default.
fn presentCloseAll(a: *AppContext, status_json: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(a.alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    const Reply = struct { windows: []const control.Status = &.{} };
    const windows: []const control.Status = if (std.json.parseFromSliceLeaky(Reply, ar, std.mem.trim(u8, status_json, " \t\r\n"), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    })) |r| r.windows else |_| &.{};

    var body: std.Io.Writer.Allocating = .init(ar);
    const w = &body.writer;
    w.writeAll("Each window saves its layout and Claude conversations as it closes.") catch {};
    if (windows.len > 0) w.writeAll("\n") catch {};
    for (windows) |win| {
        const name = if (win.name.len > 0) win.name else "an older Roost window";
        w.print("\n• {s}", .{name}) catch {};
        if (win.branch.len > 0) w.print(" · {s}", .{win.branch}) catch {};
        switch (win.state) {
            .working => w.writeAll(" — agent working") catch {},
            .needs_input => w.writeAll(" — agent needs you") catch {},
            else => {},
        }
    }
    w.writeAll("\n\nReopen them from the window menu, the project chooser (Ctrl+O), the bar, or by starting Roost from the launcher.") catch {};
    const body_z = ar.dupeSentinel(u8, body.written(), 0) catch return;

    var heading_buf: [64]u8 = undefined;
    const heading = if (windows.len > 1)
        std.fmt.bufPrintSentinel(&heading_buf, "Close All {d} Roost Windows?", .{windows.len}, 0) catch "Close All Roost Windows?"
    else
        "Close All Roost Windows?";
    const dialog = adw.AlertDialog.new(heading, body_z);
    dialog.addResponse("cancel", "Cancel");
    dialog.addResponse("closeall", "Close All");
    dialog.setResponseAppearance("closeall", .destructive);
    dialog.setDefaultResponse("cancel");
    dialog.setCloseResponse("cancel");
    dialog.choose(a.window.as(gtk.Widget), null, onCloseAllResponse, a);
}

fn onCloseAllResponse(source: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return));
    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    if (std.mem.orderZ(u8, "closeall", dialog.chooseFinish(res)) == .eq) closeAllWindows(a);
}

/// `win.reopen-closed`: open every window `roost close --all` saved that
/// isn't open, each on its old workspace, and a window for each project
/// whose panes kept running without one.
fn onReopenClosed(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    runRoostCli(a.alloc, &.{"reopen"});
}

/// The window menu is opening: Reopen is only live when there's something
/// to reopen.
fn onWindowMenuShow(_: *gtk.Widget, a: *AppContext) callconv(.c) void {
    const action = a.window.as(gio.ActionMap).lookupAction("reopen-closed") orelse return;
    const simple = gobject.ext.cast(gio.SimpleAction, action) orelse return;
    simple.setEnabled(@intFromBool(closedWindowCountExcept(a.alloc, a.current.path) > 0));
}

/// Accept handler for the quit confirmation: authorize the close and re-issue
/// it. The re-issued close-request sees `quit_confirmed` and tears down.
fn doQuit(a: *AppContext) void {
    a.quit_confirmed = true;
    a.window.as(gtk.Window).close();
}

/// `win.reload` (Ctrl+Shift+Q): restart into the latest built binary. Native code
/// can't hot-swap, so "reload" = RE-EXEC in place: persist the layout, then
/// `execve` our own freshly-built exe (which `./build.sh` overwrites in place),
/// reusing our LIVE argv so the single-instance mode and injected `--class`
/// carry over verbatim. Re-exec keeps our PID — no second process to race, no
/// flag string to corrupt, no spawn-then-quit timing, no single-instance
/// forwarding (all of which made the earlier spawn-a-new-window approach flaky).
/// The new image reads the layout we just wrote, so the arrangement (roles,
/// splits, sizes) is restored; pane child processes die as their PTYs close on
/// exec — unavoidable across a restart, and the point of a "reload". On exec
/// failure we log and stay put rather than leave the user with nothing.
/// `roost reload`: reload into the latest build once nothing in the window
/// would be cut off (see `core/reload_wait.zig`), right away with `now`, or
/// call off a waiting reload with `cancel`. Answers at once with what
/// happens; the reload itself comes later, from `tickPendingReload`.
fn controlReload(a: *AppContext, r: control.Request.Reload, reply: *ipc.Server.Pending) void {
    if (r.cancel) {
        const was = a.reload_pending;
        setReloadPending(a, false);
        return reply.finish(.{ .ok = true, .text = if (was) "Reload cancelled." else "No reload was waiting." });
    }
    if (!runningReplacedBuild()) {
        setReloadPending(a, false);
        return reply.finish(.{ .ok = true, .text = "Already on the latest build." });
    }
    if (r.now) {
        log.info("reloading on request (roost reload --now)", .{});
        setReloadPending(a, false);
        reply.finish(.{ .ok = true, .text = "Reloading now." });
        _ = glib.timeoutAdd(150, onReloadNow, a);
        return;
    }
    log.info("reload requested (roost reload); waiting until the window is free", .{});
    setReloadPending(a, true);
    const busy = reloadBusy(a);
    var buf: [512]u8 = undefined;
    const text: []const u8 = if (!busy.idle())
        busy.describe(&buf)
    else if (a.workspace.editorLink() == .addr and !a.workspace.editorInServer())
        "Reloading now, unless the Editor has unsaved changes."
    else
        "Reloading now.";
    reply.finish(.{ .ok = true, .text = text });
    refreshReloadButton(a, busy);
}

/// Whether a build has replaced the file this process runs from, so a
/// reload would change something.
fn runningReplacedBuild() bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.readLinkAbsolute(sys.io(), "/proc/self/exe", &buf) catch return true;
    return reload_wait.replaced(buf[0..n]);
}

/// What a reload would cut off now, except the Editor, which needs Neovim
/// to answer (see `tickPendingReload`).
fn reloadBusy(a: *AppContext) reload_wait.Busy {
    var busy = a.workspace.reloadBusy();
    busy.actions = running_count > 0;
    return busy;
}

fn setReloadPending(a: *AppContext, on: bool) void {
    a.reload_pending = on;
    a.editor_unsaved = false;
    a.editor_check_due = 0;
    if (a.reload_button) |b| b.as(gtk.Widget).setVisible(@intFromBool(on));
}

/// Say in the button's tooltip what the reload waits for.
fn refreshReloadButton(a: *AppContext, busy: reload_wait.Busy) void {
    const btn = a.reload_button orelse return;
    var buf: [512]u8 = undefined;
    const why = if (busy.idle()) "Reloads in a moment." else busy.describe(&buf);
    var tip_buf: [640]u8 = undefined;
    const tip = std.fmt.bufPrintSentinel(&tip_buf, "roost reload asked this window to restart into the latest build. {s} Click to cancel.", .{why}, 0) catch "Click to cancel the waiting reload.";
    btn.as(gtk.Widget).setTooltipText(tip);
}

fn onReloadButton(_: *gtk.Button, a: *AppContext) callconv(.c) void {
    log.info("waiting reload cancelled from the header", .{});
    setReloadPending(a, false);
}

fn onReloadNow(data: ?*anyopaque) callconv(.c) c_int {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return 0));
    doReload(a);
    return 0;
}

/// Reload once the window is free, when `roost reload` asked for it. Runs
/// on the detection timer. When the panes and actions are idle and the
/// Editor runs Neovim, it asks Neovim about unsaved changes first, and asks
/// again every few seconds while there are some.
fn tickPendingReload(a: *AppContext) void {
    if (!a.reload_pending) return;
    var busy = reloadBusy(a);
    busy.editor = a.editor_unsaved;
    refreshReloadButton(a, busy);
    busy.editor = false;
    if (!busy.idle()) return;
    // Neovim in the session server keeps running, unsaved changes and all.
    if (a.workspace.editorInServer()) return reloadWhenFree(a);
    switch (a.workspace.editorLink()) {
        .addr => |addr| {
            if (a.editor_check_out or sys.milliTimestamp() < a.editor_check_due) return;
            a.editor_check_out = true;
            editor_remote.checkUnsaved(a.alloc, addr, a, onEditorChecked);
        },
        else => reloadWhenFree(a),
    }
}

fn onEditorChecked(ctx: *anyopaque, unsaved: ?bool) void {
    const a: *AppContext = @ptrCast(@alignCast(ctx));
    a.editor_check_out = false;
    if (!a.reload_pending) return;
    // Neovim that can't say (stuck on a prompt, or gone) doesn't hold the
    // reload up forever; its swap files keep what it had.
    if (unsaved == true) {
        a.editor_unsaved = true;
        a.editor_check_due = sys.milliTimestamp() + 5000;
        return;
    }
    a.editor_unsaved = false;
    // Things may have changed while Neovim answered.
    if (reloadBusy(a).idle()) reloadWhenFree(a);
}

fn reloadWhenFree(a: *AppContext) void {
    log.info("window is free; reloading as roost reload asked", .{});
    setReloadPending(a, false);
    doReload(a);
}

fn onReload(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    // Reload ends what runs in this window's panes, except what runs in the
    // session server, so confirm first. Cancel is the default (Esc/Enter
    // cancels) — a stray Ctrl+Shift+Q must not nuke a live session by reflex.
    const keep = if (session_client.current() != null) a.workspace.keepable() else tree.Tree.Keepable{};
    const plain = "Restarts this window into the latest build. Panes reopen from the saved layout, the agent picks up its conversation, and Shell panes show their text again. Anything else running in the panes ends.";
    var buf: [512]u8 = undefined;
    const body: [:0]const u8 = if (keep.panes == 0) plain else std.fmt.bufPrintSentinel(
        &buf,
        "Restarts this window into the latest build. Panes reopen from the saved layout, with {s} still running. Anything else running in the panes ends.",
        .{keptWords(keep)},
        0,
    ) catch plain;
    confirmDestructive(a, "Reload Roost?", body, "Reload", doReload, false);
}

/// Confirmed reload: persist the layout, then re-exec into the latest build.
/// The Agent panes' Claude sessions ride along in `ROOST_RESUME_SESSIONS`, so
/// the new image resumes each conversation in its pane (see `run`).
fn doReload(a: *AppContext) void {
    saveLayout(a);
    saveHistory(a);
    var sessions_buf: [1024]u8 = undefined;
    const sessions = a.workspace.agentSessions(&sessions_buf);
    if (sessions.len > 0) {
        var z_buf: [1025]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&z_buf, "{s}", .{sessions}, 0) catch "";
        process_env.set("ROOST_RESUME_SESSIONS", z);
        log.info("reload will resume agent sessions: {s}", .{sessions});
    }
    // Text still waiting for an agent isn't replayed after the reload, which
    // would start work no one asked for then; the new build says so instead.
    const held = a.workspace.heldCount();
    if (held > 0) {
        var held_buf: [24]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&held_buf, "{d}", .{held}, 0) catch "";
        process_env.set("ROOST_HELD_NOT_SENT", z);
    }
    keepPlace(a);
    // Services keep running through the reload; the new build picks them up.
    if (services.handoff(a.alloc)) |running| {
        defer a.alloc.free(running);
        process_env.set("ROOST_SERVICES", running);
        log.info("reload keeps services running: {s}", .{running});
    }
    // TERM in-flight action children before the image swap — re-exec keeps our
    // PID and won't signal them, so they'd otherwise run on (the dialog says they
    // end). We do NOT flip `actions_alive` here: reExecSelf returns on failure
    // and we must stay fully functional (the stopped runs finalize as usual).
    stopActiveRuns();
    log.info("reloading roost (re-exec into latest build)", .{});
    reExecSelf(a) catch |err| {
        log.warn("reload failed; staying put err={}", .{err});
        process_env.unset("ROOST_RESUME_SESSIONS");
        process_env.unset("ROOST_SERVICES");
        process_env.unset("ROOST_HELD_NOT_SENT");
        dropPlace();
        return;
    };
    // execve does not return on success — anything past here means it failed.
}

/// Before a reload: when this window isn't the one you're using, add a
/// Hyprland rule that opens the reloaded window on this window's workspace
/// without focus, as `roost reopen` does. A reload replaces the window, and
/// Hyprland opens a new one on the workspace you're looking at, so
/// `roost reload --all` would gather every window there. The window you're
/// using comes back where you are, with focus, as before. The new build
/// checks the place and turns the rule off (`onPlaceTick`).
fn keepPlace(a: *AppContext) void {
    if (!hypr.available()) return;
    if (a.window.as(gtk.Window).isActive() != 0) return;
    var arena: std.heap.ArenaAllocator = .init(a.alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    const pid = std.os.linux.getpid();
    const ws = hypr.roostWorkspaces(ar).get(pid) orelse return;
    const name = a.current.displayName();
    if (name.len == 0) return;
    const rule = std.fmt.allocPrintSentinel(ar, "roost-reload-{d}", .{pid}, 0) catch return;
    const ws_z = ar.dupeSentinel(u8, ws, 0) catch return;
    const expr = hypr.ruleExpr(ar, rule, name, ws) orelse return;
    if (!hypr.eval(ar, expr)) return;
    process_env.set("ROOST_RELOAD_RULE", rule);
    process_env.set("ROOST_RELOAD_WORKSPACE", ws_z);
    log.info("reload: the new window opens on workspace {s}", .{ws});
}

/// Undo `keepPlace` when the reload didn't happen.
fn dropPlace() void {
    const rule = sys.getenv("ROOST_RELOAD_RULE") orelse return;
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    if (hypr.disableExpr(arena.allocator(), rule)) |expr| _ = hypr.eval(arena.allocator(), expr);
    process_env.unset("ROOST_RELOAD_RULE");
    process_env.unset("ROOST_RELOAD_WORKSPACE");
}

/// After a reload `keepPlace` set up: once Hyprland lists this window, move
/// it if the rule missed (another window of the same project matched it
/// first, say), then turn the rule off. Gives up after 10 s.
fn onPlaceTick(_: ?*anyopaque) callconv(.c) c_int {
    const place = reload_place orelse return 0;
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const pid = std.os.linux.getpid();
    reload_place_tries += 1;
    const at = hypr.roostWorkspaces(ar).get(pid) orelse
        return if (reload_place_tries < 40) 1 else finishPlace(ar, place.rule);
    if (!std.mem.eql(u8, at, place.workspace)) {
        log.info("reload: moving the window back to workspace {s}", .{place.workspace});
        if (hypr.moveExpr(ar, pid, place.workspace)) |expr| _ = hypr.dispatch(ar, expr);
    }
    return finishPlace(ar, place.rule);
}

fn finishPlace(ar: std.mem.Allocator, rule: []const u8) c_int {
    if (hypr.disableExpr(ar, rule)) |expr| _ = hypr.eval(ar, expr);
    const place = reload_place.?;
    std.heap.c_allocator.free(place.rule);
    std.heap.c_allocator.free(place.workspace);
    reload_place = null;
    return 0;
}

/// Replace this process image with our freshly-built exe (see `onReload`).
/// Returns only on failure; on success `execve` never returns.
fn reExecSelf(a: *AppContext) !void {
    const alloc = a.alloc;
    // Keep the same project across the swap (mirrors openProjectNewWindow's env).
    if (a.current.path.len > 0) process_env.set("ROOST_PROJECT", a.current.path);

    // Re-exec the path we were LAUNCHED from (argv[0]), reusing our live argv so
    // the single-instance mode + injected `--class` carry over verbatim. We must
    // NOT use /proc/self/exe (std.fs.selfExePath): once `./build.sh` replaces the
    // binary, that link resolves to the deleted old inode ("… (deleted)") and
    // execve fails with FileNotFound. argv[0] is a plain path string, so it still
    // points at the freshly-built file at that location.
    const argc = sys.args().len;
    const argv = try alloc.allocSentinel(?[*:0]const u8, argc, null);
    defer alloc.free(argv);
    var i: usize = 0;
    while (i < argc) : (i += 1) argv[i] = sys.args()[i];

    return posix.execvpZ(sys.args()[0], argv.ptr);
}

/// The layout to build for `path`: the project's own saved layout, with its
/// Agent panes' sessions, else the user's default layout without any, else
/// null (the built-in 2x2). A missing or malformed file falls through. The
/// result lives in `arena`.
fn loadLayout(alloc: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8) ?*tree.SerLayout {
    if (project.readLayout(alloc, path)) |bytes| {
        defer alloc.free(bytes);
        if (tree.parseSer(arena, bytes)) |ser| return ser;
    }
    const bytes = project.readDefaultLayout(alloc) orelse return null;
    defer alloc.free(bytes);
    const ser = tree.parseSer(arena, bytes) orelse return null;
    tree.dropSessions(ser);
    return ser;
}

/// Serialize the current workspace tree to the layout file keyed by the current
/// project path (per-worktree persistence). Best-effort.
fn saveLayout(app_ctx: *AppContext) void {
    const bytes = app_ctx.workspace.serialize(app_ctx.alloc) catch |err| {
        log.warn("could not serialize layout err={}", .{err});
        return;
    };
    defer app_ctx.alloc.free(bytes);
    project.writeLayout(app_ctx.alloc, app_ctx.current.path, bytes);
}

/// Save what each pane shows, for the next time this project opens
/// (`core/screen_history.zig`). Called where the panes' processes are about
/// to end: quit, reload and switching project. Pair it with `saveLayout`,
/// since the files are named by each pane's place in that layout.
fn saveHistory(app_ctx: *AppContext) void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = screen_history.dirFromEnv(&dir_buf, app_ctx.current.path) orelse return;
    var when_buf: [64]u8 = undefined;
    var footer_buf: [160]u8 = undefined;
    app_ctx.workspace.saveHistory(dir, screen_history.footer(&footer_buf, localTimeNow(&when_buf)));
}

/// The local time now, such as "Dec 7 14:05", in `buf`, or "" if it can't
/// be read.
fn localTimeNow(buf: []u8) []const u8 {
    const now = glib.DateTime.newNowLocal() orelse return "";
    defer now.unref();
    const text = now.format("%b %-d %H:%M") orelse return "";
    defer glib.free(text);
    const z = std.mem.span(text);
    if (z.len > buf.len) return "";
    @memcpy(buf[0..z.len], z);
    return buf[0..z.len];
}

/// Surface `close-request` handler: auto-close the pane when its child process
/// exits (Ghostty emits this after the child dies), and when the user clicks the
/// "process exited" overlay's Close button (same signal). The pane collapses and
/// its sibling fills the space.
///
/// Our OWN teardown (`TerminalPane.destroy` → `surface.close()`) re-emits this
/// signal too; `isTearingDown` is set during those so we ignore them and never
/// double-free. `data` is the stable `*AppContext`.
fn onSurfaceCloseRequest(surface: *Surface, data: ?*anyopaque) callconv(.c) void {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return));
    if (a.workspace.isTearingDown()) return;
    const result = a.workspace.closeSurface(surface) orelse return;
    switch (result) {
        .closed_last => {
            // The only pane's process exited — nothing left to show. Quit
            // without the confirmation (the user didn't ask; the process ended).
            a.quit_confirmed = true;
            a.window.as(gtk.Window).close();
        },
        .collapsed => saveLayout(a),
    }
}

// --- Keyboard shortcuts ---------------------------------------------------
//
// FULL KEYBINDING LIST (all `win.*` GActions + accelerators):
//
//   Focus:
//     Alt+1 .. Alt+9            focus the Nth leaf in tree order (roles are no
//                               longer unique, so we index by position)
//     Ctrl+Alt+Left/Right/Up/Down   directional focus (spatial, Hyprland-style)
//     Ctrl+Shift+Alt+Left/Right/Up/Down  swap focused pane with that neighbor
//                               (focus follows the moved pane)
//     Alt+Shift+Left/Right/Up/Down  move focused pane that way: into the pane
//                               there, splitting it, or along that edge of the
//                               window (the layout changes shape around it)
//     Ctrl+Shift+Left/Right/Up/Down  resize focused pane by nudging the nearest
//                               same-orientation divider IN the arrow direction
//                               (Up grows a bottom pane / shrinks a top one);
//                               no-op if the pane spans that axis. Not persisted
//                               per-keystroke (like a manual divider drag).
//     NOTE: every directional binding above also accepts vim hjkl in place of
//     the arrow (h=Left, j=Down, k=Up, l=Right), same modifiers.
//
//   Tree ops:
//     Ctrl+Shift+R              split focused pane horizontally (new pane to
//                               the Right; new pane = shell)
//     Ctrl+Shift+D              split focused pane vertically  (new pane Down;
//                               new pane = shell)
//     Ctrl+Shift+Alt+R          split the focused pane's whole COLUMN/ROW as a
//                               unit, new pane to the Right (independent divider)
//     Ctrl+Shift+Alt+D          same, vertically (new full-width row Down)
//     Ctrl+W                    close focused pane (sibling collapses up); if
//                               it was the last pane, quit cleanly. Always
//                               asks first: Alt+C closes, Enter or Esc keeps.
//
//   Add a pane by role (each adds a new pane below the focused one):
//     Ctrl+Shift+A              add Agent
//     Ctrl+Shift+S              add Shell
//     Ctrl+Shift+G              add Git
//     Ctrl+Shift+E              add Editor
//     Ctrl+Shift+X              add Files (yazi)
//     Ctrl+Shift+N              add scratchpad (Notes)
//
//   Pop-ups (a pane over the layout, for a moment; at most one per role):
//     Ctrl+Shift+Alt+S          pop up a Shell; the same key hides it again
//     Ctrl+Shift+Alt+G          pop up Git (lazygit)
//     Ctrl+Shift+Alt+E          pop up the Editor
//     Ctrl+Shift+Alt+X          pop up Files (yazi)
//     Ctrl+Shift+Alt+F          dock the pop-up into the layout beside the
//                               focused pane, or float the focused pane as a
//                               pop-up (Hyprland's togglefloating)
//     A hidden pop-up keeps running. Any key that goes to the layout, or a
//     click beside the pop-up, hides it. Ctrl+W in it closes it (asks).
//
//   Cross-pane:
//     Ctrl+Return               send-to-agent: from a focused SCRATCHPAD, send
//                               the selection (else the current line) into the
//                               first Agent terminal pane (fallback: first
//                               terminal of any role), then focus it. No trailing
//                               newline is added (review/submit in the agent).
//
//   Git/worktree:
//     Ctrl+Shift+B              create a new branch + worktree (sibling dir
//                               <repo>.worktrees/<branch>) and switch into it
//
//   App:
//     Ctrl+Alt+R                reset layout to the default 2x2 (current
//                               project); confirms first if any pane is a
//                               running agent
//     Ctrl+O                    open the project/worktree chooser (recents +
//                               worktrees + open/create); pick a row → confirm
//                               (Switch / Open in New Window / Cancel)
//     Ctrl+Q                    quit (confirms first, Quit is the default so
//                               Enter quits; saves layout)
//     Ctrl+Shift+/  (Ctrl+?)    show the keyboard cheat-sheet (this list, as a
//                               modal grouped by section)
//     Ctrl+Shift+M              toggle focus-follows-mouse (on by default: the
//                               pointer entering a pane focuses it)
//
// Collision notes: Ctrl+Shift+{R,D,A,S,G,E,N,W,B} and Ctrl+Alt+arrows avoid the
// common shell/vim/lazygit single-key and Ctrl-only bindings. Ctrl+W is the
// conventional "close pane" and is intercepted by us before the terminal, so
// it no longer deletes a word in a shell; closing asks first for that reason.

/// Register all window-level shortcuts. Mechanism (unchanged): one
/// `gio.SimpleAction` per command on the window's `win` group, each bound to an
/// accelerator via `gtk.Application.setAccelsForAction("win.<name>", accels)`.
fn setupShortcuts(
    window: *gtk.ApplicationWindow,
    gtk_app: *gtk.Application,
    app_ctx: *AppContext,
) void {
    const map = window.as(gio.ActionMap);

    // Focus by leaf index: Alt+1..9. PARAMETERIZED (int32 = leaf index) so one
    // action serves all nine accelerators (mirrors `run-action` below).
    {
        const vt = glib.VariantType.new("i");
        defer vt.free();
        const fa = gio.SimpleAction.new("focus-n", vt);
        defer fa.unref();
        _ = gio.SimpleAction.signals.activate.connect(fa, *AppContext, onFocusN, app_ctx, .{});
        map.addAction(fa.as(gio.Action));
    }

    // Directional focus movement: Ctrl+Alt+Arrow.
    addAction(map, "focus-left", onFocusLeft, app_ctx);
    addAction(map, "focus-right", onFocusRight, app_ctx);
    addAction(map, "focus-up", onFocusUp, app_ctx);
    addAction(map, "focus-down", onFocusDown, app_ctx);

    // Swap the focused pane with its neighbor: Ctrl+Shift+Alt+Arrow.
    addAction(map, "swap-left", onSwapLeft, app_ctx);
    addAction(map, "swap-right", onSwapRight, app_ctx);
    addAction(map, "swap-up", onSwapUp, app_ctx);
    addAction(map, "swap-down", onSwapDown, app_ctx);
    // Move the focused pane, changing the layout's shape: Alt+Shift+Arrow.
    addAction(map, "move-left", onMoveLeft, app_ctx);
    addAction(map, "move-right", onMoveRight, app_ctx);
    addAction(map, "move-up", onMoveUp, app_ctx);
    addAction(map, "move-down", onMoveDown, app_ctx);

    // Resize the focused pane: Ctrl+Shift+Arrow (mini-Hyprland keymap).
    addAction(map, "resize-left", onResizeLeft, app_ctx);
    addAction(map, "resize-right", onResizeRight, app_ctx);
    addAction(map, "resize-up", onResizeUp, app_ctx);
    addAction(map, "resize-down", onResizeDown, app_ctx);

    // Splits + close.
    addAction(map, "split-h", onSplitH, app_ctx);
    addAction(map, "toggle-split", onToggleSplit, app_ctx);
    addAction(map, "split-v", onSplitV, app_ctx);
    // Group splits: split the focused pane's whole column/row as a unit.
    addAction(map, "split-group-h", onSplitGroupH, app_ctx);
    addAction(map, "split-group-v", onSplitGroupV, app_ctx);
    addAction(map, "close-pane", onClosePane, app_ctx);

    // Add a pane by role.
    addAction(map, "add-agent", onAddAgent, app_ctx);
    addAction(map, "add-shell", onAddShell, app_ctx);
    addAction(map, "add-git", onAddGit, app_ctx);
    addAction(map, "add-editor", onAddEditor, app_ctx);
    addAction(map, "add-files", onAddFiles, app_ctx);
    addAction(map, "add-scratchpad", onAddScratchpad, app_ctx);

    // Pop-ups: a pane over the layout, toggled by role.
    addAction(map, "popup-shell", onPopupShell, app_ctx);
    addAction(map, "popup-git", onPopupGit, app_ctx);
    addAction(map, "popup-editor", onPopupEditor, app_ctx);
    addAction(map, "popup-files", onPopupFiles, app_ctx);
    addAction(map, "toggle-float", onToggleFloat, app_ctx);
    // No key: a click on the backdrop beside a pop-up runs it.
    addAction(map, "hide-popup", onHidePopup, app_ctx);

    // Reset the whole layout to the default 2x2.
    addAction(map, "reset-layout", onResetLayout, app_ctx);

    // Reload: restart into the latest built binary (Ctrl+Shift+Q).
    addAction(map, "reload", onReload, app_ctx);

    // Close every Roost window, saving them for reopen (Ctrl+Shift+Alt+Q),
    // and bring them back (the window menu).
    addAction(map, "close-all", onCloseAll, app_ctx);
    addAction(map, "reopen-closed", onReopenClosed, app_ctx);

    // Open the project/worktree chooser (Ctrl+O). App-level (on the GApplication,
    // not the window) so a remote second desktop launch can forward to it.
    addAction(gtk_app.as(gio.Application).as(gio.ActionMap), "present-chooser", onPresentChooser, app_ctx);

    // Create a new worktree+branch and switch into it (Ctrl+Shift+B).
    addAction(map, "create-worktree", onCreateWorktree, app_ctx);
    // And back: commit, push and open a pull request (Ctrl+Shift+O).
    addAction(map, "open-pull-request", onOpenPullRequest, app_ctx);

    // Cross-pane: send scratchpad text to the agent (Ctrl+Return).
    addAction(map, "send-to-agent", onSendToAgent, app_ctx);

    // Cross-pane: capture the Agent pane's output into the scratchpad (Ctrl+Shift+Y).
    addAction(map, "capture-agent", onCaptureAgent, app_ctx);

    // Keyboard cheat-sheet (Ctrl+Shift+/).
    addAction(map, "show-help", onShowHelp, app_ctx);

    // Settings dialog (Ctrl+,).
    addAction(map, "show-settings", onShowSettings, app_ctx);

    // Wired actions. `run-action` is PARAMETERIZED (int32 = index into
    // `app_ctx.actions`) so one action serves every header button; it's button-
    // driven (no accelerator). `show-actions` opens the palette (Ctrl+Shift+P).
    {
        const vt = glib.VariantType.new("i");
        defer vt.free();
        const ra = gio.SimpleAction.new("run-action", vt);
        defer ra.unref();
        _ = gio.SimpleAction.signals.activate.connect(ra, *AppContext, onRunAction, app_ctx, .{});
        map.addAction(ra.as(gio.Action));
        // A project script not saved as an action: int32 = index into
        // `app_ctx.suggestions`.
        const rs = gio.SimpleAction.new("run-suggestion", vt);
        defer rs.unref();
        _ = gio.SimpleAction.signals.activate.connect(rs, *AppContext, onRunSuggestion, app_ctx, .{});
        map.addAction(rs.as(gio.Action));
    }
    addAction(map, "show-actions", onShowActions, app_ctx);
    addAction(map, "start-from-handoff", onStartFromHandoff, app_ctx);

    // Toggle focus-follows-mouse (Ctrl+Shift+M). STATEFUL boolean action so the
    // header-bar toggle button and the accelerator share one source of truth.
    {
        const ffm = gio.SimpleAction.newStateful(
            "toggle-follow-mouse",
            null,
            glib.Variant.newBoolean(@intFromBool(tree.followMouseEnabled())),
        );
        defer ffm.unref();
        _ = gio.SimpleAction.signals.activate.connect(ffm, *AppContext, onToggleFollowMouse, app_ctx, .{});
        map.addAction(ffm.as(gio.Action));
    }

    // Accelerators.
    // Alt+1..9 → win.focus-n(0..8). The detailed-name's bare-integer target
    // parses as the int32 the action expects.
    inline for (1..10) |n| {
        setAccel(
            gtk_app,
            std.fmt.comptimePrint("win.focus-n({d})", .{n - 1}),
            std.fmt.comptimePrint("<Alt>{d}", .{n}),
        );
    }
    // Directional ops each get an arrow + its vim hjkl alias (h=left, j=down,
    // k=up, l=right). No-shift combos use lowercase letters; shift combos use
    // uppercase (matching the keyval that arrives when Shift is held).
    setAccel2(gtk_app, "win.focus-left", "<Ctrl><Alt>Left", "<Ctrl><Alt>h");
    setAccel2(gtk_app, "win.focus-right", "<Ctrl><Alt>Right", "<Ctrl><Alt>l");
    setAccel2(gtk_app, "win.focus-up", "<Ctrl><Alt>Up", "<Ctrl><Alt>k");
    setAccel2(gtk_app, "win.focus-down", "<Ctrl><Alt>Down", "<Ctrl><Alt>j");
    setAccel2(gtk_app, "win.swap-left", "<Ctrl><Shift><Alt>Left", "<Ctrl><Shift><Alt>H");
    setAccel2(gtk_app, "win.swap-right", "<Ctrl><Shift><Alt>Right", "<Ctrl><Shift><Alt>L");
    setAccel2(gtk_app, "win.swap-up", "<Ctrl><Shift><Alt>Up", "<Ctrl><Shift><Alt>K");
    setAccel2(gtk_app, "win.swap-down", "<Ctrl><Shift><Alt>Down", "<Ctrl><Shift><Alt>J");
    setAccel2(gtk_app, "win.move-left", "<Alt><Shift>Left", "<Alt><Shift>H");
    setAccel2(gtk_app, "win.move-right", "<Alt><Shift>Right", "<Alt><Shift>L");
    setAccel2(gtk_app, "win.move-up", "<Alt><Shift>Up", "<Alt><Shift>K");
    setAccel2(gtk_app, "win.move-down", "<Alt><Shift>Down", "<Alt><Shift>J");
    setAccel2(gtk_app, "win.resize-left", "<Ctrl><Shift>Left", "<Ctrl><Shift>H");
    setAccel2(gtk_app, "win.resize-right", "<Ctrl><Shift>Right", "<Ctrl><Shift>L");
    setAccel2(gtk_app, "win.resize-up", "<Ctrl><Shift>Up", "<Ctrl><Shift>K");
    setAccel2(gtk_app, "win.resize-down", "<Ctrl><Shift>Down", "<Ctrl><Shift>J");
    setAccel(gtk_app, "win.split-h", "<Ctrl><Shift>R");
    // Flip a pane between beside and below its neighbor (Hyprland's
    // togglesplit). Ghostty binds it to new_tab, which Roost doesn't use.
    setAccel(gtk_app, "win.toggle-split", "<Ctrl><Shift>T");
    setAccel(gtk_app, "win.split-v", "<Ctrl><Shift>D");
    setAccel(gtk_app, "win.split-group-h", "<Ctrl><Shift><Alt>R");
    setAccel(gtk_app, "win.split-group-v", "<Ctrl><Shift><Alt>D");
    setAccel(gtk_app, "win.close-pane", "<Ctrl>w");
    setAccel(gtk_app, "win.add-agent", "<Ctrl><Shift>A");
    setAccel(gtk_app, "win.add-shell", "<Ctrl><Shift>S");
    setAccel(gtk_app, "win.add-git", "<Ctrl><Shift>G");
    setAccel(gtk_app, "win.add-editor", "<Ctrl><Shift>E");
    // X for eXplorer: Ghostty has Ctrl+Shift+F for search.
    setAccel(gtk_app, "win.add-files", "<Ctrl><Shift>X");
    setAccel(gtk_app, "win.add-scratchpad", "<Ctrl><Shift>N");
    // The add-pane keys plus Alt pop the role up instead.
    setAccel(gtk_app, "win.popup-shell", "<Ctrl><Shift><Alt>S");
    setAccel(gtk_app, "win.popup-git", "<Ctrl><Shift><Alt>G");
    setAccel(gtk_app, "win.popup-editor", "<Ctrl><Shift><Alt>E");
    setAccel(gtk_app, "win.popup-files", "<Ctrl><Shift><Alt>X");
    setAccel(gtk_app, "win.toggle-float", "<Ctrl><Shift><Alt>F");
    setAccel(gtk_app, "win.reset-layout", "<Ctrl><Alt>r");
    setAccel(gtk_app, "app.present-chooser", "<Ctrl>o");
    setAccel(gtk_app, "win.create-worktree", "<Ctrl><Shift>b");
    setAccel(gtk_app, "win.open-pull-request", "<Ctrl><Shift>O");
    setAccel(gtk_app, "win.send-to-agent", "<Ctrl>Return");
    // Capture Agent output → scratchpad. Uppercase Y (Shift delivers the
    // uppercase keyval); not a Ghostty default, so our window accelerator fires
    // without needing an unbind injection.
    setAccel(gtk_app, "win.capture-agent", "<Ctrl><Shift>Y");
    setAccel(gtk_app, "win.show-help", "<Ctrl>question");
    setAccel(gtk_app, "win.show-settings", "<Ctrl>comma");
    setAccel(gtk_app, "win.show-actions", "<Ctrl><Shift>P");
    setAccel(gtk_app, "win.toggle-follow-mouse", "<Ctrl><Shift>M");

    // Reload: Ctrl+Shift+Q. UPPERCASE Q — GTK delivers the uppercase keyval when
    // Shift is held, so lowercase `q` here would silently never match (see the
    // shift-combo convention above). Ghostty also binds ctrl+shift+q to `quit`,
    // but our window accelerator wins over the terminal surface (same as the
    // add-pane chords). Run ./build.sh first; reload only swaps the process.
    setAccel(gtk_app, "win.reload", "<Ctrl><Shift>Q");
    setAccel(gtk_app, "win.close-all", "<Ctrl><Shift><Alt>Q");

    // Quit: Ctrl+Q reuses the existing `win.close` action (clean shutdown +
    // layout save, both via onWindowCloseRequest).
    setAccel(gtk_app, "win.close", "<Ctrl>q");
}

/// Create a `gio.SimpleAction` named `name`, connect `cb` (passed the shared
/// AppContext), and add it to the window's action map.
fn addAction(
    map: *gio.ActionMap,
    name: [:0]const u8,
    cb: *const fn (*gio.SimpleAction, ?*glib.Variant, *AppContext) callconv(.c) void,
    app_ctx: *AppContext,
) void {
    const action = gio.SimpleAction.new(name, null);
    defer action.unref();
    _ = gio.SimpleAction.signals.activate.connect(action, *AppContext, cb, app_ctx, .{});
    map.addAction(action.as(gio.Action));
}

/// Bind a single accelerator string to a detailed action name.
fn setAccel(gtk_app: *gtk.Application, action: [:0]const u8, accel: [*:0]const u8) void {
    const accels = [_:null]?[*:0]const u8{accel};
    gtk_app.setAccelsForAction(action, &accels);
}

/// Bind two accelerators to one action (an arrow key + its vim hjkl alias). GTK
/// matches either. Shift-bearing combos use the uppercase letter (e.g. `<Shift>H`),
/// no-shift combos use lowercase (`h`), mirroring how the keyval arrives.
fn setAccel2(gtk_app: *gtk.Application, action: [:0]const u8, a1: [*:0]const u8, a2: [*:0]const u8) void {
    const accels = [_:null]?[*:0]const u8{ a1, a2 };
    gtk_app.setAccelsForAction(action, &accels);
}

// --- Focus handlers --------------------------------------------------------

/// Focus a leaf by index (Alt+1..9). PARAMETERIZED int32 target, so this one
/// handler replaces the former onFocus1..onFocus9 + focusN.
fn onFocusN(_: *gio.SimpleAction, param: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    const v = param orelse return;
    const idx_i = v.getInt32();
    if (idx_i < 0) return;
    a.workspace.focusIndex(@intCast(idx_i));
}
fn onFocusLeft(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.moveFocus(.left);
}
fn onFocusRight(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.moveFocus(.right);
}
fn onFocusUp(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.moveFocus(.up);
}
fn onFocusDown(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.moveFocus(.down);
}

// Swap the focused pane with its neighbor in a direction (Ctrl+Shift+Alt+Arrow).
// Persist the new arrangement so it survives a reopen.
fn onSwapLeft(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.swapPane(.left);
    saveLayout(a);
}
fn onSwapRight(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.swapPane(.right);
    saveLayout(a);
}
fn onSwapUp(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.swapPane(.up);
    saveLayout(a);
}
fn onSwapDown(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.swapPane(.down);
    saveLayout(a);
}

// Move the focused pane in a direction, changing the layout's shape
// (Alt+Shift+Arrow).
fn onMoveLeft(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.movePane(.left);
    saveLayout(a);
}

fn onMoveRight(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.movePane(.right);
    saveLayout(a);
}

fn onMoveUp(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.movePane(.up);
    saveLayout(a);
}

fn onMoveDown(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.movePane(.down);
    saveLayout(a);
}

// Resize the focused pane (Ctrl+Shift+Arrow). Like a manual divider drag, we do
// NOT persist per-keystroke (it would write the layout file on every key-repeat
// tick); the live position is captured on the next save / clean window close.
fn onResizeLeft(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.resizePane(.left);
}
fn onResizeRight(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.resizePane(.right);
}
fn onResizeUp(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.resizePane(.up);
}
fn onResizeDown(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.resizePane(.down);
}

// --- Structural handlers ---------------------------------------------------

fn onToggleSplit(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.toggleSplit();
    saveLayout(a);
}
fn onSplitH(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.split(.horizontal);
    saveLayout(a);
}
fn onSplitV(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.split(.vertical);
    saveLayout(a);
}
fn onSplitGroupH(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.splitGroup(.horizontal);
    saveLayout(a);
}
fn onSplitGroupV(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.splitGroup(.vertical);
    saveLayout(a);
}
fn onClosePane(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    // Every close asks first, so a stray Ctrl+W, which deletes a word in a
    // shell, never ends a pane. Enter and Esc keep it, and Alt+C closes it.
    // The pane it asks about is kept by id, so confirming closes that pane
    // even if focus moved to another one while the dialog was open.
    const role = a.workspace.focusedRole();
    a.close_pane_id = a.workspace.focusedPaneId();
    const agent: []const u8 = if (a.workspace.focusedIsLiveAgent())
        "An agent is still running here, and closing the pane ends it. "
    else
        "";
    const last: []const u8 = if (!a.workspace.popupShown() and a.workspace.paneCount() == 1)
        "It's the last pane, so the window closes too. "
    else
        "";
    var head_buf: [64]u8 = undefined;
    const kind: []const u8 = if (a.workspace.popupShown()) "pop-up" else "pane";
    const heading = std.fmt.bufPrintSentinel(&head_buf, "Close the {s} {s}?", .{ role.title(), kind }, 0) catch "Close this pane?";
    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrintSentinel(&body_buf, "{s}{s}Press Alt+C to close it, or Esc to keep it.", .{ agent, last }, 0) catch "Press Alt+C to close it, or Esc to keep it.";
    confirmDestructive(a, heading, body, "_Close pane", doClosePane, false);
}

/// Close the pane the prompt asked about. Closing the last pane quits the app via the
/// clean window-close path (which also saves the layout); otherwise save the
/// collapsed layout.
fn doClosePane(a: *AppContext) void {
    const id = a.close_pane_id orelse return;
    a.close_pane_id = null;
    const last = a.workspace.closePane(id) orelse return;
    if (last) {
        // The user explicitly closed the last pane, and the close prompt
        // already said the window closes too, so don't ask again to quit.
        a.quit_confirmed = true;
        a.window.as(gtk.Window).close();
    } else {
        saveLayout(a);
    }
}

/// `win.reset-layout` (Ctrl+Shift+0): discard the current arrangement and
/// rebuild the DEFAULT layout in the current project dir — the user's saved
/// default if they have one, else the built-in 2x2. Useful after closing panes
/// down to one (or otherwise wanting a clean slate). Mirrors the rebuildWorkspace
/// swap, but loading the default layout instead of the project's own.
fn onResetLayout(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    // Reset tears down EVERY pane, so confirm if any of them is a live agent.
    if (a.workspace.hasLiveAgent()) {
        confirmDestructive(
            a,
            "Reset the layout?",
            "An agent is still running. Resetting to your default layout ends every pane, including the agent.",
            "Reset layout",
            doResetLayout,
            false,
        );
        return;
    }
    doResetLayout(a);
}

fn doResetLayout(a: *AppContext) void {
    log.info("reset-layout: rebuilding the default layout", .{});
    const cwd: ?[:0]const u8 = if (a.current.path.len > 0) a.current.path else null;
    // Use the user's saved default layout if set; else null → built-in 2x2.
    var arena = std.heap.ArenaAllocator.init(a.alloc);
    defer arena.deinit();
    const saved: ?*const tree.SerLayout = blk: {
        const bytes = project.readDefaultLayout(a.alloc) orelse break :blk null;
        defer a.alloc.free(bytes);
        const ser = tree.parseSer(arena.allocator(), bytes) orelse break :blk null;
        tree.dropSessions(ser);
        break :blk ser;
    };
    const scratch_path = a.config.scratchpadPathFor(a.alloc, cwd orelse "");
    defer if (scratch_path) |p| a.alloc.free(p);
    var new_ws = Workspace.init(a.alloc, a.git_cmd, a.agent_cmd, cwd, saved, .{
        .path = scratch_path,
        .autosave = a.config.scratchpad_autosave,
    });
    new_ws.window = a.window.as(gtk.Window);
    new_ws.connectCloseRequests(onSurfaceCloseRequest, a);
    a.frame.setContent(new_ws.root);
    a.workspace.deinit();
    a.workspace.* = new_ws;
    a.workspace.focusIndex(0);
    saveLayout(a);
}
fn onAddAgent(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    if (offerSecondAgentWorktree(a)) return;
    a.workspace.addRole(.agent);
    saveLayout(a);
}
fn onAddShell(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.addRole(.shell);
    saveLayout(a);
}
// Pop-ups aren't saved, so showing or hiding one saves nothing.
fn onPopupShell(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.togglePopup(.shell);
}
fn onPopupGit(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.togglePopup(.git);
}
fn onPopupEditor(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.togglePopup(.editor);
}
fn onPopupFiles(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.togglePopup(.files);
}
/// Docking or floating changes the layout, so it's saved.
fn onToggleFloat(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.toggleFloat();
    saveLayout(a);
}
fn onHidePopup(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.hidePopup();
}
fn onAddGit(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.addRole(.git);
    saveLayout(a);
}
fn onAddEditor(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.addRole(.editor);
    saveLayout(a);
}
fn onAddFiles(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.addRole(.files);
    saveLayout(a);
}
fn onAddScratchpad(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.addRole(.scratchpad);
    saveLayout(a);
}

/// `win.send-to-agent` (Ctrl+Return): send the focused scratchpad's selection
/// (or current line) into the agent terminal. Pure cross-pane data flow — no
/// structural change, so no layout save.
fn onSendToAgent(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    a.workspace.sendToAgent();
}

/// `win.capture-agent` (Ctrl+Shift+Y): snapshot the Agent pane's terminal text
/// (full scrollback) into the scratchpad, under a heading. Surfaces a small
/// alert when there's nothing to do (no agent pane / no scratchpad / empty).
fn onCaptureAgent(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    switch (a.workspace.captureAgentToScratchpad()) {
        .ok => {}, // the text is now visible in the scratchpad
        .no_agent => errorAlert(a.window, "No agent pane", "Open an Agent pane to capture its output."),
        .no_scratchpad => errorAlert(a.window, "No scratchpad pane", "Add a Scratchpad pane (Ctrl+Shift+N) to capture into."),
        .empty => errorAlert(a.window, "Nothing to capture", "The Agent pane has no text yet."),
    }
}

// --- Project directory + picker -------------------------------------------

/// Set the window title to `Roost — <project name>` (basename, falling back to
/// the full path), or plain `roost` if there is no project. `p` is borrowed.
fn setWindowTitle(alloc: std.mem.Allocator, window: *gtk.ApplicationWindow, p: ?Project) void {
    const win = window.as(gtk.Window);
    const proj = p orelse {
        win.setTitle("Roost");
        return;
    };
    const name = proj.displayName();

    // Append the checked-out git branch when the project is a repo, e.g.
    // "Roost — roost · main". Resolved statically here (at open/switch); the
    // branch slice is owned by `alloc` and freed once setTitle has copied.
    const branch: ?[]u8 = git.currentBranch(alloc, proj.path);
    defer if (branch) |b| alloc.free(b);

    // Build a NUL-terminated title on the stack. setTitle copies.
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const title = if (branch) |b|
        std.fmt.bufPrintSentinel(&buf, "Roost — {s} · {s}", .{ name, b }, 0) catch null
    else
        std.fmt.bufPrintSentinel(&buf, "Roost — {s}", .{name}, 0) catch null;
    win.setTitle(title orelse "Roost");
}

// --- Agent-state detection -------------------------------------------------

/// The window-title prefix for a rolled-up agent state. Deliberately the same
/// glyphs as the per-pane badges, so the taskbar entry and the pane header read
/// as one vocabulary.
fn attentionPrefix(attn: tree.DetectState) []const u8 {
    return switch (attn) {
        .blocked => "🔔 ",
        .done => "✓ ",
        .working => "● ",
        .idle, .unknown => "",
    };
}

/// Drop a previously-applied prefix so re-composing is idempotent. Reading the
/// prefix back off the live title (rather than caching a base string) keeps this
/// correct no matter which code path last set the title — project switch,
/// worktree switch, startup — without any of them having to know about it.
fn stripAttentionPrefix(title: []const u8) []const u8 {
    inline for (.{ "🔔 ", "✓ ", "● " }) |p| {
        if (std.mem.startsWith(u8, title, p)) return title[p.len..];
    }
    return title;
}

/// Reflect the highest-attention agent state across all panes in the window
/// title, so a Roost window that needs you is identifiable from the taskbar
/// without focusing it. No-op unless the rollup changed.
fn applyAttention(ctx: *AppContext) void {
    const attn = ctx.workspace.agentAttention();
    if (attn == ctx.title_attention) return;
    ctx.title_attention = attn;

    const win = ctx.window.as(gtk.Window);
    const current = win.getTitle() orelse return;
    const base = stripAttentionPrefix(std.mem.span(current));

    // Composed on the stack BEFORE setTitle, so `base` (which borrows the
    // window's current title storage) is never read after setTitle frees it.
    var buf: [std.fs.max_path_bytes + 96]u8 = undefined;
    const next = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ attentionPrefix(attn), base }, 0) catch return;
    win.setTitle(next);
}

/// Detection timer tick: re-read every live agent pane, then roll the result up
/// into the window title. Runs until the window is torn down.
fn onDetectTick(data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *AppContext = @ptrCast(@alignCast(data orelse return 0));
    if (ctx.workspace.pollAgents()) checkUnhookedTurn(ctx);
    ctx.workspace.deliverHeld(sys.milliTimestamp());
    tickPendingReload(ctx);
    notifyHeldDropped(ctx, ctx.workspace.takeHeldDropped(), "and closed with its pane");
    if (reload_held_not_sent > 0) {
        notifyHeldDropped(ctx, reload_held_not_sent, "when Roost reloaded, so they weren't sent");
        reload_held_not_sent = 0;
    }
    applyAttention(ctx);
    // A hook reported a new Claude session: save it now, so a crash can't
    // lose the conversation to resume.
    if (ctx.workspace.takeSessionsChanged()) saveLayout(ctx);
    return 1; // G_SOURCE_CONTINUE
}

/// Open a GTK directory chooser (the chooser's "Open Folder…" action). When the
/// user picks a folder, `onFolderChosen` rebuilds the workspace there.
fn presentFolderPicker(app_ctx: *AppContext) void {
    const dialog = gtk.FileDialog.new();
    // The dialog holds its own ref during the async op; we drop ours here.
    defer dialog.unref();
    dialog.setTitle("Open Project");
    dialog.setModal(1);

    // Pre-seed at the current project dir if we have one.
    if (app_ctx.current.path.len > 0) {
        const file = gio.File.newForPath(app_ctx.current.path);
        defer file.unref();
        dialog.setInitialFolder(file);
    }

    dialog.selectFolder(
        app_ctx.window.as(gtk.Window),
        null, // no cancellable
        onFolderChosen,
        app_ctx,
    );
}

/// `gio.AsyncReadyCallback` for `FileDialog.selectFolder`. Switches THIS window to
/// the chosen folder (matching the chooser default). Cancel / error => no-op.
fn onFolderChosen(
    source: ?*gobject.Object,
    res: *gio.AsyncResult,
    data: ?*anyopaque,
) callconv(.c) void {
    const app_ctx: *AppContext = @ptrCast(@alignCast(data orelse return));
    const dialog = gobject.ext.cast(gtk.FileDialog, source orelse return) orelse return;

    var err: ?*glib.Error = null;
    defer if (err) |e| e.free();

    const file = dialog.selectFolderFinish(res, &err) orelse {
        // Most commonly this is the user dismissing the dialog (cancel).
        if (err) |e| log.debug("folder selection cancelled/failed: {s}", .{e.f_message orelse "(unknown)"});
        return;
    };
    defer file.unref();

    const path = file.getPath() orelse {
        log.warn("chosen folder has no local path", .{});
        return;
    };
    defer glib.free(path);

    confirmSwitch(app_ctx, std.mem.span(path));
}

/// Tear down the live workspace and build a fresh one rooted at `new_path`.
///
/// Mechanism: build a new `Workspace`, swap it in as the window's child (which
/// unparents + finalizes the old surface widgets, so Ghostty tears down their
/// CoreSurfaces cleanly), then mutate `app_ctx.workspace.*` in place so the
/// focus shortcuts that captured that pointer keep working. We rewire the
/// per-surface close-request no-op handler on the new panes.
fn rebuildWorkspace(app_ctx: *AppContext, new_path: []const u8) void {
    const alloc = app_ctx.alloc;

    // Validate + canonicalize the chosen directory.
    const new_project = Project.fromPath(alloc, new_path) catch |err| {
        log.warn("cannot open project '{s}' err={}", .{ new_path, err });
        return;
    };

    log.info("opening project: {s}", .{new_project.path});

    // Per-worktree layout: first persist the OUTGOING workspace under the
    // current project's key (so returning here later restores this exact
    // arrangement), then build the replacement from the TARGET project's own
    // saved layout — falling back to the user default layout, then the built-in
    // 2x2, if it has none/invalid. (app_ctx.workspace + app_ctx.current are still
    // the OLD values here, which is exactly what saveLayout keys on.)
    saveLayout(app_ctx);
    saveHistory(app_ctx);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const saved = loadLayout(alloc, arena.allocator(), new_project.path);
    // The new project's server, before its panes are built. The old tree
    // keeps its own server to end its panes in.
    if (app_ctx.server) |srv| session_client.claim(new_project.path, srv.path);

    const scratch_path = app_ctx.config.scratchpadPathFor(alloc, new_project.path);
    defer if (scratch_path) |p| alloc.free(p);
    var history_buf: [std.fs.max_path_bytes]u8 = undefined;
    const history_dir = screen_history.dirFromEnv(&history_buf, new_project.path);
    if (history_dir) |d| tree.showHistoryFrom(d);
    var new_ws = Workspace.init(alloc, app_ctx.git_cmd, app_ctx.agent_cmd, new_project.path, saved, .{
        .path = scratch_path,
        .autosave = app_ctx.config.scratchpad_autosave,
    });
    tree.clearHistory();
    if (history_dir) |d| screen_history.clear(d);
    new_ws.window = app_ctx.window.as(gtk.Window); // for live-focus sync on ops
    new_ws.connectCloseRequests(onSurfaceCloseRequest, app_ctx);

    // Swap the window's content to the new workspace container. This unparents
    // the old workspace's widget tree (finalized once we drop its refs below).
    app_ctx.frame.setContent(new_ws.root);

    // Tear down the OLD tree: closes old surfaces (clean Ghostty teardown) and
    // frees the old node allocations. Must come after the setContent above.
    app_ctx.workspace.deinit();

    // Replace the live workspace storage in place. Shortcut actions hold a
    // pointer to `*Workspace`, which is unchanged; only its contents move.
    app_ctx.workspace.* = new_ws;

    // Swap the owned project (free the previous one) and record the recent.
    if (app_ctx.current.path.len > 0) app_ctx.current.deinit();
    app_ctx.current = new_project;
    project.recordRecent(alloc, new_project.path);
    // As at startup: a window started after a crash finds each Agent's
    // session by the pane ids saved here.
    if (session_client.current() != null) saveLayout(app_ctx);

    setWindowTitle(alloc, app_ctx.window, new_project);
    // Reload wired actions for the new project (its per-repo file changes) and
    // rebuild the header buttons.
    reloadActions(app_ctx);
    app_ctx.workspace.focusIndex(0);
    app_ctx.workspace.updateHighlight();
}

/// Heap state for the async switch confirmation. `path` is an owned copy: the
/// caller's path (a chooser row, a freed dialog buffer) won't outlive the async
/// dialog, so we dup it and free it in the response callback.
const SwitchReq = struct {
    a: *AppContext,
    path: [:0]u8,
};

/// Confirm before switching THIS window to `new_path` (which tears down the
/// current workspace and anything running in it), then `rebuildWorkspace`. Used
/// by the pure-switch entry points (chooser row, Open Folder…). The worktree
/// CREATE flow keeps its own "Create" dialog as the gate and switches directly.
fn confirmSwitch(a: *AppContext, new_path: []const u8) void {
    // Fresh window with no project yet (e.g. the startup relaunch chooser):
    // nothing to lose, so open the picked project directly — no confirm prompt.
    if (a.current.path.len == 0) {
        rebuildWorkspace(a, new_path);
        return;
    }
    const path = a.alloc.dupeSentinel(u8, new_path, 0) catch return;
    const req = a.alloc.create(SwitchReq) catch {
        a.alloc.free(path);
        return;
    };
    req.* = .{ .a = a, .path = path };

    const dialog = adw.AlertDialog.new("Switch project?", "Replace this window with the project, or open it in a new window.");
    // Order shown: Switch, Open in New Window, Cancel. "switch" is the primary
    // action (the user just picked a project to open here), so it's the
    // suggested default and takes focus — Enter switches. "newwin" leaves this
    // workspace untouched; "cancel" backs out.
    dialog.addResponse("switch", "Switch");
    dialog.addResponse("newwin", "Open in New Window");
    dialog.addResponse("cancel", "Cancel");
    dialog.setResponseAppearance("switch", .suggested);
    dialog.setDefaultResponse("switch");
    dialog.setCloseResponse("cancel");
    dialog.choose(a.window.as(gtk.Widget), null, onSwitchResponse, req);
}

/// `gio.AsyncReadyCallback` for `confirmSwitch`. "switch" replaces this window;
/// "newwin" opens the target in a detached window (this one untouched); "cancel"
/// or dismiss does nothing. Frees the request in every path.
fn onSwitchResponse(
    source: ?*gobject.Object,
    res: *gio.AsyncResult,
    data: ?*anyopaque,
) callconv(.c) void {
    const req: *SwitchReq = @ptrCast(@alignCast(data orelse return));
    const a = req.a;
    defer {
        a.alloc.free(req.path);
        a.alloc.destroy(req);
    }

    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    const response = dialog.chooseFinish(res);
    if (std.mem.orderZ(u8, "switch", response) == .eq) {
        rebuildWorkspace(a, req.path);
    } else if (std.mem.orderZ(u8, "newwin", response) == .eq) {
        openProjectNewWindow(a, req.path);
    }
}

// --- Git worktree command center (Phase 3c) -------------------------------

/// Heap-allocated state threaded through the async branch-name dialog. The
/// `entry` is owned by the dialog (still alive when `onWorktreeResponse` reads
/// it); `repo_root` and this struct itself are freed in the response callback.
const WorktreeReq = struct {
    app_ctx: *AppContext,
    entry: *gtk.Entry,
    repo_root: []u8,
    /// When true, open the new worktree in a NEW detached window (the chooser's
    /// "New Worktree…" path) instead of switching this window into it (Ctrl+Shift+B).
    new_window: bool,
};

/// `win.create-worktree` (Ctrl+Shift+B): prompt for a branch name, then create
/// `<repo>/../<repo-name>.worktrees/<branch>` as a new worktree+branch and
/// switch the whole workspace into it (reusing `rebuildWorkspace`).
fn onCreateWorktree(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    beginCreateWorktree(a, false);
}

/// Prompt for a branch name, then create `<repo>.worktrees/<branch>`. Shared by
/// the Ctrl+Shift+B action (`new_window = false`: switch THIS window into it) and
/// the chooser's "New Worktree…" entry (`new_window = true`: open it detached, so
/// the chooser matches its other "New Window" semantics and leaves this window).
fn beginCreateWorktree(a: *AppContext, new_window: bool) void {
    if (!commandOnPath("git")) {
        errorAlert(a.window, "Git not found", "`git` is not on your PATH.");
        return;
    }
    if (a.current.path.len == 0) {
        errorAlert(a.window, "No project", "Open a project directory first (Ctrl+O).");
        return;
    }
    // repo_root is owned; it transfers into the heap req (freed in the callback).
    const repo_root = git.repoRoot(a.alloc, a.current.path) orelse {
        errorAlert(a.window, "Not a git repository", "The current project is not inside a git repository.");
        return;
    };
    const req = a.alloc.create(WorktreeReq) catch {
        a.alloc.free(repo_root);
        return;
    };

    const entry = gobject.ext.newInstance(gtk.Entry, .{});
    entry.setPlaceholderText("branch-name");
    entry.setActivatesDefault(1); // Enter in the entry triggers the default response

    req.* = .{ .app_ctx = a, .entry = entry, .repo_root = repo_root, .new_window = new_window };

    const subtitle = if (new_window)
        "Create a new branch + worktree and open it in a new window."
    else
        "Create a new branch + worktree and switch to it.";
    const dialog = adw.AlertDialog.new("New worktree", subtitle);
    dialog.setExtraChild(entry.as(gtk.Widget));
    dialog.addResponse("cancel", "Cancel");
    dialog.addResponse("create", "Create");
    dialog.setResponseAppearance("create", .suggested);
    dialog.setDefaultResponse("create");
    dialog.setCloseResponse("cancel");
    dialog.choose(a.window.as(gtk.Widget), null, onWorktreeResponse, req);
}

/// `gio.AsyncReadyCallback` for the branch-name dialog. On "create": compute the
/// sibling worktree path, create the worktree, and switch into it. Frees the
/// request in every path.
fn onWorktreeResponse(
    source: ?*gobject.Object,
    res: *gio.AsyncResult,
    data: ?*anyopaque,
) callconv(.c) void {
    const req: *WorktreeReq = @ptrCast(@alignCast(data orelse return));
    const a = req.app_ctx;
    defer {
        a.alloc.free(req.repo_root);
        a.alloc.destroy(req);
    }

    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    const response = dialog.chooseFinish(res);
    if (std.mem.orderZ(u8, "create", response) != .eq) return;

    const raw = std.mem.span(req.entry.getBuffer().getText());
    const branch = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (branch.len == 0) return;

    const dest = createWorktree(a, req.repo_root, branch) orelse return;
    defer a.alloc.free(dest);

    // Chooser "New Worktree…" opens the fresh worktree detached (this window
    // stays put); Ctrl+Shift+B switches this window into it.
    if (req.new_window) {
        openProjectNewWindow(a, dest);
    } else {
        rebuildWorkspace(a, dest);
    }
}

/// Create a new branch and its worktree beside `repo_root` (see
/// `core/worktree.zig`). Returns the worktree's folder, owned by the caller,
/// or null after telling the user why it couldn't.
fn createWorktree(a: *AppContext, repo_root: []const u8, branch: []const u8) ?[]u8 {
    const dest = worktree.path(a.alloc, repo_root, branch) catch return null;

    // Ensure the parent of `dest` exists; git creates the leaf worktree dir.
    if (std.fs.path.dirname(dest)) |d| {
        std.Io.Dir.cwd().createDirPath(sys.io(), d) catch |err| {
            log.warn("could not create worktrees dir '{s}' err={}", .{ d, err });
        };
    }

    if (git.addWorktree(a.alloc, repo_root, dest, branch)) |err_msg| {
        defer a.alloc.free(err_msg);
        a.alloc.free(dest);
        // Friendlier wording for the common case; fall back to git's stderr.
        if (std.mem.indexOf(u8, err_msg, "already exists") != null) {
            var buf: [512]u8 = undefined;
            const friendly: []const u8 = std.fmt.bufPrint(
                &buf,
                "A branch or worktree named '{s}' already exists. Choose a different name.",
                .{branch},
            ) catch "That branch or worktree already exists. Choose a different name.";
            errorAlert(a.window, "Name already in use", friendly);
        } else {
            errorAlert(a.window, "Could not create worktree", err_msg);
        }
        return null;
    }

    // addWorktree returns null on success — but OOM in its failure-message alloc
    // ALSO returns null, so confirm the worktree dir really exists before we
    // use it (a missing dest means creation actually failed).
    std.Io.Dir.cwd().access(sys.io(), dest, .{}) catch {
        a.alloc.free(dest);
        errorAlert(a.window, "Could not create worktree", "The worktree could not be created.");
        return null;
    };
    return dest;
}

// --- A second agent in the same checkout -----------------------------------
// Two agents in one folder edit the same files. When an Agent pane is added
// while another agent runs in the project's folder, offer it a branch and
// worktree of its own: as a pane here, or in a new window.

/// State threaded through the second-agent dialog. The `entry` is owned by the
/// dialog; `repo_root` and this struct are freed in the response callback.
const SecondAgentReq = struct {
    a: *AppContext,
    entry: *gtk.Entry,
    repo_root: []u8,
};

/// When an agent is already running in the project's own folder, and the
/// project is a git repository, ask where the new agent should work and
/// return true; `onSecondAgentResponse` adds it. Otherwise return false, and
/// the caller adds the pane in the project's folder as usual.
fn offerSecondAgentWorktree(a: *AppContext) bool {
    if (!a.workspace.agentRunningHere()) return false;
    if (a.current.path.len == 0 or !commandOnPath("git")) return false;
    const repo_root = git.repoRoot(a.alloc, a.current.path) orelse return false;
    const req = a.alloc.create(SecondAgentReq) catch {
        a.alloc.free(repo_root);
        return false;
    };

    const entry = gobject.ext.newInstance(gtk.Entry, .{});
    entry.setPlaceholderText("branch-name");
    entry.setActivatesDefault(1); // Enter makes the worktree here
    var name_buf: [32]u8 = undefined;
    const Taken = struct {
        a: *AppContext,
        root: []const u8,
        fn check(self: @This(), name: []const u8) bool {
            if (git.branchExists(self.a.alloc, self.root, name)) return true;
            const dest = worktree.path(self.a.alloc, self.root, name) catch return true;
            defer self.a.alloc.free(dest);
            std.Io.Dir.cwd().access(sys.io(), dest, .{}) catch return false;
            return true;
        }
    };
    if (worktree.suggestBranch(&name_buf, Taken{ .a = a, .root = repo_root }, Taken.check)) |name| {
        var z_buf: [33]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&z_buf, "{s}", .{name}, 0)) |z| entry.getBuffer().setText(z, -1) else |_| {}
    }

    req.* = .{ .a = a, .entry = entry, .repo_root = repo_root };

    const dialog = adw.AlertDialog.new(
        "Another agent is working here",
        "Two agents in one folder can edit the same files. Give this one its own branch and worktree, in this window or a new one?",
    );
    dialog.setExtraChild(entry.as(gtk.Widget));
    dialog.addResponse("same", "Same Folder");
    dialog.addResponse("window", "New Window");
    dialog.addResponse("here", "Worktree Here");
    dialog.setResponseAppearance("here", .suggested);
    dialog.setDefaultResponse("here");
    // Esc adds the agent as asked, in the project's folder.
    dialog.setCloseResponse("same");
    dialog.choose(a.window.as(gtk.Widget), null, onSecondAgentResponse, req);
    // Focus the name, selected, so typing replaces it and Enter accepts it.
    _ = entry.as(gtk.Widget).grabFocus();
    return true;
}

/// `gio.AsyncReadyCallback` for the second-agent dialog: add the Agent pane in
/// the project's folder, or create the worktree and start the agent there, as
/// a pane in this window or in a new window. Frees the request in every path.
fn onSecondAgentResponse(
    source: ?*gobject.Object,
    res: *gio.AsyncResult,
    data: ?*anyopaque,
) callconv(.c) void {
    const req: *SecondAgentReq = @ptrCast(@alignCast(data orelse return));
    const a = req.a;
    defer {
        a.alloc.free(req.repo_root);
        a.alloc.destroy(req);
    }

    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    const response = std.mem.span(dialog.chooseFinish(res));
    const here = std.mem.eql(u8, response, "here");
    const new_window = std.mem.eql(u8, response, "window");
    if (!here and !new_window) {
        a.workspace.addRole(.agent);
        saveLayout(a);
        return;
    }

    const raw = std.mem.span(req.entry.getBuffer().getText());
    const branch = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (branch.len == 0) {
        errorAlert(a.window, "No branch name", "Type a name for the new agent's branch.");
        return;
    }
    const dest = createWorktree(a, req.repo_root, branch) orelse return;
    defer a.alloc.free(dest);
    if (new_window) {
        openProjectNewWindow(a, dest);
    } else {
        a.workspace.addAgentIn(dest);
        saveLayout(a);
    }
}

// --- Destructive-action confirmation --------------------------------------
// Guard close/reset so they never silently kill a running agent mid-task.

/// Heap state threaded through the async confirm dialog. `on_confirm` runs only
/// if the user accepts; the struct is freed in the response callback either way.
const ConfirmReq = struct {
    a: *AppContext,
    on_confirm: *const fn (*AppContext) void,
};

/// Present a modal "are you sure?" with a destructive accept button. On accept,
/// `on_confirm(a)` runs. `default_accept` controls which response Enter triggers:
/// false (close/reset) makes Cancel the default so a reflexive Enter is safe;
/// true (quit) makes the accept the default so Ctrl+Q → Enter quits. Esc always
/// cancels. If we can't even allocate the request we fail safe by doing nothing.
fn confirmDestructive(
    a: *AppContext,
    heading: [*:0]const u8,
    body: [*:0]const u8,
    accept_label: [*:0]const u8,
    on_confirm: *const fn (*AppContext) void,
    default_accept: bool,
) void {
    const req = a.alloc.create(ConfirmReq) catch return;
    req.* = .{ .a = a, .on_confirm = on_confirm };

    const dialog = adw.AlertDialog.new(heading, body);
    dialog.addResponse("cancel", "Cancel");
    dialog.addResponse("accept", accept_label);
    dialog.setResponseAppearance("accept", .destructive);
    dialog.setDefaultResponse(if (default_accept) "accept" else "cancel");
    dialog.setCloseResponse("cancel"); // Esc always cancels.
    dialog.choose(a.window.as(gtk.Widget), null, onConfirmResponse, req);
}

/// `gio.AsyncReadyCallback` for `confirmDestructive`. Runs `on_confirm` only on
/// the "accept" response; frees the request in every path.
fn onConfirmResponse(
    source: ?*gobject.Object,
    res: *gio.AsyncResult,
    data: ?*anyopaque,
) callconv(.c) void {
    const req: *ConfirmReq = @ptrCast(@alignCast(data orelse return));
    const a = req.a;
    const on_confirm = req.on_confirm;
    a.alloc.destroy(req);

    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    const response = dialog.chooseFinish(res);
    if (std.mem.orderZ(u8, "accept", response) != .eq) return;
    on_confirm(a);
}

// --- Keyboard cheat-sheet --------------------------------------------------

/// One line of the cheat-sheet. A null `keys` marks a section header (its
/// `text` is the heading); otherwise it's a `keys` → `text` shortcut row.
const HelpRow = struct {
    keys: ?[:0]const u8 = null,
    text: [:0]const u8,
};

const help_rows = [_]HelpRow{
    .{ .text = "Focus" },
    .{ .keys = "Alt+1 … Alt+9", .text = "Focus pane N by position" },
    .{ .keys = "Ctrl+Alt+←↓↑→  ·  hjkl", .text = "Focus pane in a direction" },
    .{ .text = "Move & resize" },
    .{ .keys = "Alt+Shift+←↓↑→  ·  HJKL", .text = "Move pane into the pane or edge that way" },
    .{ .keys = "Ctrl+Shift+Alt+←↓↑→  ·  HJKL", .text = "Swap pane with that neighbor" },
    .{ .keys = "Ctrl+Shift+←↓↑→  ·  HJKL", .text = "Resize focused pane (push divider)" },
    .{ .text = "Split & arrange" },
    .{ .keys = "Ctrl+Shift+R  /  D", .text = "Split pane → right / down" },
    .{ .keys = "Ctrl+Shift+T", .text = "Flip a pane between beside and below" },
    .{ .keys = "Ctrl+Shift+Alt+R  /  D", .text = "Split whole column / row as a unit" },
    .{ .keys = "Ctrl+Shift+A S G E N X", .text = "Add Agent / Shell / Git / Editor / Notes / Files" },
    .{ .keys = "Ctrl+W", .text = "Close focused pane (asks first: Alt+C closes)" },
    .{ .keys = "Ctrl+Alt+R", .text = "Reset layout to default 2×2" },
    .{ .text = "Pop-ups" },
    .{ .keys = "Ctrl+Shift+Alt+S G E X", .text = "Pop up Shell / Git / Editor / Files; again hides it" },
    .{ .keys = "Ctrl+Shift+Alt+F", .text = "Dock the pop-up, or float the focused pane" },
    .{ .text = "Project & worktree" },
    .{ .keys = "Ctrl+O", .text = "Open project / worktree chooser" },
    .{ .keys = "Ctrl+Shift+B", .text = "New branch + worktree" },
    .{ .keys = "Ctrl+Shift+O", .text = "Commit, push and open a pull request" },
    .{ .text = "Other" },
    .{ .keys = "Ctrl+Enter", .text = "Send scratchpad selection → agent" },
    .{ .keys = "Ctrl+Shift+Y", .text = "Capture Agent output → scratchpad" },
    .{ .keys = "Ctrl+Shift+M", .text = "Toggle focus-follows-mouse (on by default)" },
    .{ .keys = "Ctrl+Shift+/", .text = "Show this cheat-sheet" },
    .{ .keys = "Ctrl+Shift+Q", .text = "Reload — restart into the latest build; Claude resumes" },
    .{ .keys = "Ctrl+Shift+Alt+Q", .text = "Close all windows, to reopen them later" },
    .{ .keys = "Ctrl+Q", .text = "Quit Roost" },
};

// --- First-run hint -------------------------------------------------------
// A one-time welcome that points the user at the keyboard cheat-sheet, gated by
// a marker file at `<config>/roost/first-run-done`.

/// Path to the first-run marker. Caller frees. Null if the config dir can't be
/// resolved (we then treat first-run as "done" so we never nag in a loop).
fn firstRunMarkerPath(alloc: std.mem.Allocator) ?[]u8 {
    const dir = process_env.configDir(alloc) catch return null;
    defer alloc.free(dir);
    return std.fs.path.join(alloc, &.{ dir, "first-run-done" }) catch null;
}

/// True if the first-run hint has already been shown (or can't be tracked).
fn firstRunDone(alloc: std.mem.Allocator) bool {
    const path = firstRunMarkerPath(alloc) orelse return true;
    defer alloc.free(path);
    std.Io.Dir.cwd().access(sys.io(), path, .{}) catch return false;
    return true;
}

/// Record that the first-run hint has been shown (best-effort; an unwritable
/// config dir just means it may show again next launch).
fn markFirstRunDone(alloc: std.mem.Allocator) void {
    const path = firstRunMarkerPath(alloc) orelse return;
    defer alloc.free(path);
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(sys.io(), dir) catch |err| {
            log.warn("first-run marker: could not create config dir err={}", .{err});
            return;
        };
    }
    std.Io.Dir.cwd().writeFile(sys.io(), .{ .sub_path = path, .data = "" }) catch |err| {
        log.warn("first-run marker: could not write err={}", .{err});
    };
}

/// A gentle one-shot welcome pointing at the cheat-sheet key. Fire-and-forget.
fn presentFirstRunHint(a: *AppContext) void {
    const dialog = adw.AlertDialog.new(
        "Welcome to Roost",
        "Tip: press Ctrl+Shift+/ at any time to see all keyboard shortcuts.",
    );
    dialog.addResponse("ok", "Got it");
    dialog.setDefaultResponse("ok");
    dialog.setCloseResponse("ok");
    dialog.choose(a.window.as(gtk.Widget), null, null, null);
}

/// `win.show-help` (Ctrl+Shift+/): a modal cheat-sheet of every keybinding,
/// grouped by section. Built fresh each time; closes on Esc or the Close button.
fn presentShortcuts(a: *AppContext) void {
    const grid = gtk.Grid.new();
    grid.setRowSpacing(6);
    grid.setColumnSpacing(28);
    const gw = grid.as(gtk.Widget);
    gw.setMarginTop(4);
    gw.setMarginBottom(4);
    gw.setMarginStart(4);
    gw.setMarginEnd(4);

    var r: c_int = 0;
    for (help_rows) |row| {
        if (row.keys) |keys| {
            var buf: [256]u8 = undefined;
            const markup = std.fmt.bufPrintSentinel(&buf, "<tt>{s}</tt>", .{keys}, 0) catch keys;
            const kl = gtk.Label.new(null);
            kl.setMarkup(markup);
            kl.setXalign(0.0);
            kl.as(gtk.Widget).setHalign(.start);
            grid.attach(kl.as(gtk.Widget), 0, r, 1, 1);

            const dl = gtk.Label.new(row.text);
            dl.setXalign(0.0);
            dl.as(gtk.Widget).setHalign(.start);
            grid.attach(dl.as(gtk.Widget), 1, r, 1, 1);
        } else {
            var buf: [128]u8 = undefined;
            const markup = std.fmt.bufPrintSentinel(&buf, "<b>{s}</b>", .{row.text}, 0) catch row.text;
            const hl = gtk.Label.new(null);
            hl.setMarkup(markup);
            hl.setXalign(0.0);
            hl.as(gtk.Widget).setHalign(.start);
            if (r != 0) hl.as(gtk.Widget).setMarginTop(10);
            grid.attach(hl.as(gtk.Widget), 0, r, 2, 1);
        }
        r += 1;
    }

    const scroller = gtk.ScrolledWindow.new();
    scroller.setPolicy(.never, .automatic);
    scroller.setMaxContentHeight(560);
    scroller.setPropagateNaturalHeight(1);
    scroller.setPropagateNaturalWidth(1);
    scroller.setChild(grid.as(gtk.Widget));

    const dialog = adw.AlertDialog.new("Keyboard Shortcuts", null);
    dialog.setExtraChild(scroller.as(gtk.Widget));
    dialog.addResponse("close", "Close");
    dialog.setDefaultResponse("close");
    dialog.setCloseResponse("close");
    dialog.choose(a.window.as(gtk.Widget), null, null, null);
}

fn onShowHelp(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    presentShortcuts(a);
}

// ===========================================================================
// Wired actions: run a user-defined command async, route its output by exit
// code into a pane (agent/shell/scratchpad) or a desktop notification.
// ===========================================================================

/// (Re)load the merged action list (global + per-repo) for the current project.
/// Frees any previously-loaded list. Does NOT rebuild the header buttons (the
/// header bar may not exist yet at first call); see `reloadActions`.
fn loadActions(a: *AppContext) void {
    actions.freeActions(a.alloc, a.actions);
    a.actions = &.{};
    actions.freeActions(a.alloc, a.saved);
    a.saved = &.{};
    defer loadSuggestions(a);
    const cfg_dir = process_env.configDir(a.alloc) catch null;
    defer if (cfg_dir) |d| a.alloc.free(d);
    a.saved = actions.load(a.alloc, cfg_dir, a.current.path);
    // Services keep running instead of running once, so they go to the
    // Services menu, not the action menu.
    const split = actions.partition(a.alloc, a.saved) catch {
        log.warn("out of memory loading actions", .{});
        return;
    };
    defer actions.freeActions(a.alloc, split.services);
    a.actions = split.actions;
    services.load(a.current.path, split.services);
    log.info("loaded {d} wired action(s) and {d} service(s)", .{ a.actions.len, split.services.len });
}

/// (Re)read the project's scripts and keep those no saved action runs, by
/// command. Cheap (a few small files), so the menu and palette call it each
/// time they open.
fn loadSuggestions(a: *AppContext) void {
    _ = a.suggest_arena.reset(.free_all);
    a.suggestions = &.{};
    const ar = a.suggest_arena.allocator();
    const found = project_scripts.find(ar, a.current.path);
    if (found.len == 0) return;
    const commands = ar.alloc([]const u8, a.saved.len) catch return;
    for (a.saved, commands) |s, *c| c.* = s.command;
    a.suggestions = project_scripts.unsaved(ar, found, commands) catch &.{};
}

/// Reload the action list AND rebuild the header dropdown. Used on project switch
/// (the per-repo `.roost/actions.json` differs between projects).
fn reloadActions(a: *AppContext) void {
    loadActions(a);
    rebuildActionMenu(a);
    forgetLastRuns();
    services.startReady();
}

/// (Re)build the header dropdown's menu: one item per action, labeled by its
/// title, each activating `win.run-action(i)`, then the project's scripts not
/// saved as actions yet, each activating `win.run-suggestion(i)`. With saved
/// actions too, the scripts sit in a "Project Scripts" submenu, so your own
/// stay up front. Hidden when there's nothing to list. No-op before the
/// header bar exists.
fn rebuildActionMenu(a: *AppContext) void {
    const button = a.actions_menu orelse return;
    checkHandoff(a);
    if (a.actions.len == 0 and a.suggestions.len == 0 and !a.handoff_offered) {
        button.setMenuModel(null);
        button.as(gtk.Widget).setVisible(0);
        return;
    }
    const menu = gio.Menu.new();
    defer menu.unref(); // setMenuModel takes its own ref
    for (a.actions, 0..) |action, i| appendMenuItem(a, menu, action.label, "win.run-action", i);
    if (a.suggestions.len > 0 and a.actions.len == 0) {
        appendScriptSections(a, menu);
    } else if (a.suggestions.len > 0) {
        const scripts = gio.Menu.new();
        defer scripts.unref();
        appendScriptSections(a, scripts);
        const section = gio.Menu.new();
        defer section.unref();
        section.appendSubmenu("Project Scripts", scripts.as(gio.MenuModel));
        menu.appendSection(null, section.as(gio.MenuModel));
    }
    if (a.handoff_offered) {
        const section = gio.Menu.new();
        defer section.unref();
        section.append("Start Fresh from Handoff", "win.start-from-handoff");
        menu.appendSection(null, section.as(gio.MenuModel));
    }
    button.setMenuModel(menu.as(gio.MenuModel));
    button.as(gtk.Widget).setVisible(1);
}

/// One menu item activating `action` with int32 target `i`.
fn appendMenuItem(a: *AppContext, menu: *gio.Menu, label: []const u8, action: [:0]const u8, i: usize) void {
    // Menu labels read `_` as a mnemonic mark, so double it to show one.
    const escaped = std.mem.replaceOwned(u8, a.alloc, label, "_", "__") catch return;
    defer a.alloc.free(escaped);
    const label_z = a.alloc.dupeSentinel(u8, escaped, 0) catch return;
    defer a.alloc.free(label_z);
    const item = gio.MenuItem.new(label_z, null);
    defer item.unref();
    // Explicit int32 target so it matches the action's "i" param type (a bare
    // `win.run-action(2)` detailed name could parse a different type).
    item.setActionAndTargetValue(action, glib.Variant.newInt32(@intCast(i)));
    menu.appendItem(item);
}

/// A file with more scripts than this gets a submenu instead of a section,
/// so a long list doesn't run off the screen.
const script_section_max = 10;

/// The project's scripts, a section per file headed by its name, then "Save
/// as Action…", which opens the palette, where each script has a Save button.
fn appendScriptSections(a: *AppContext, menu: *gio.Menu) void {
    var start: usize = 0;
    while (start < a.suggestions.len) {
        const file = a.suggestions[start].file;
        var end = start;
        while (end < a.suggestions.len and std.mem.eql(u8, a.suggestions[end].file, file)) end += 1;
        defer start = end;
        const group = gio.Menu.new();
        defer group.unref();
        for (a.suggestions[start..end], start..) |script, i| appendMenuItem(a, group, script.name, "win.run-suggestion", i);
        const file_z = a.alloc.dupeSentinel(u8, file, 0) catch continue;
        defer a.alloc.free(file_z);
        if (end - start > script_section_max) {
            const holder = gio.Menu.new();
            defer holder.unref();
            holder.appendSubmenu(file_z, group.as(gio.MenuModel));
            menu.appendSection(null, holder.as(gio.MenuModel));
        } else menu.appendSection(file_z, group.as(gio.MenuModel));
    }
    const save = gio.Menu.new();
    defer save.unref();
    save.append("Save as Action…", "win.show-actions");
    menu.appendSection(null, save.as(gio.MenuModel));
}

/// The action menu is opening: read the project's scripts again first, so
/// it lists what the files hold now.
fn onActionMenuPopup(button: *gtk.MenuButton, data: ?*anyopaque) callconv(.c) void {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return));
    if (button.getActive() == 0) return;
    loadSuggestions(a);
    rebuildActionMenu(a);
    // Nothing left to list hides the button; don't leave it pressed.
    if (button.as(gtk.Widget).getVisible() == 0) button.setActive(0);
}

/// `win.run-action(i)` handler: run `app_ctx.actions[i]`.
fn onRunAction(_: *gio.SimpleAction, param: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    const v = param orelse return;
    const idx_i = v.getInt32();
    if (idx_i < 0) return;
    const idx: usize = @intCast(idx_i);
    if (idx >= a.actions.len) return;
    runAction(a, a.actions[idx], null, a.workspace.focusedDir());
}

/// `win.run-suggestion(i)` handler: run `app_ctx.suggestions[i]`.
fn onRunSuggestion(_: *gio.SimpleAction, param: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    const v = param orelse return;
    const idx_i = v.getInt32();
    if (idx_i < 0) return;
    const idx: usize = @intCast(idx_i);
    if (idx >= a.suggestions.len) return;
    runSuggestion(a, a.suggestions[idx]);
}

/// Run a project script that isn't saved as an action. It's labeled by its
/// command, which can't be taken for one of your actions, and it notifies,
/// so its output opens in the Action Output view.
fn runSuggestion(a: *AppContext, script: project_scripts.Script) void {
    runAction(a, .{ .label = script.command, .command = script.command }, null, a.workspace.focusedDir());
}

/// Save `script` as an action in the project's `.roost/actions.json`, then
/// load the actions again, so it moves from the scripts to your actions.
/// Returns why it couldn't, written in `buf` or static, or null.
fn saveSuggestion(a: *AppContext, script: project_scripts.Script, buf: []u8) ?[]const u8 {
    if (a.current.path.len == 0) return "This window has no project folder to save the action in.";
    var arena = std.heap.ArenaAllocator.init(a.alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    const labels = ar.alloc([]const u8, a.saved.len) catch return "Roost ran out of memory.";
    for (a.saved, labels) |saved, *l| l.* = saved.label;
    const entry = (project_scripts.entryFor(ar, script, labels) catch return "Roost ran out of memory.") orelse
        return std.fmt.bufPrint(buf, "Actions named \"{s}\" and \"{s} ({s})\" exist already. Rename one in .roost/actions.json, then save again.", .{ script.name, script.name, script.file }) catch "Actions with this script's name exist already.";
    project_scripts.save(a.alloc, a.current.path, entry) catch |err| return switch (err) {
        error.InvalidActionsFile => "The project's .roost/actions.json isn't a JSON object with an \"actions\" list, so Roost left it alone. Fix it, then save again.",
        else => std.fmt.bufPrint(buf, "Roost couldn't write the project's .roost/actions.json: {s}.", .{@errorName(err)}) catch "Roost couldn't write the project's .roost/actions.json.",
    };
    log.info("saved script '{s}' as action '{s}'", .{ script.command, entry.label });
    // Reads the files again: the new action joins `actions`, and its script
    // leaves `suggestions`. Services are unchanged, so they carry on.
    loadActions(a);
    rebuildActionMenu(a);
    return null;
}

/// One live wired-action run. Created on the main thread; the worker thread
/// reads `command`/`cwd` (set once) and writes `code`/`failed_to_run` once at the
/// end, but NEVER touches `output`/`view` — those are main-thread-only (the
/// worker streams chunks in via idle callbacks). Libc-allocated so it outlives
/// the `a.actions` list (which may reload while the command runs).
const ActionRun = struct {
    app_ctx: *AppContext,
    label: []u8,
    /// The window's project name when the run started, for the result popup.
    /// Captured rather than read at finish: a project switch doesn't stop runs,
    /// and the popup should name the project the action actually ran in.
    /// Empty (no prefix) when there's no project or the dupe hit OOM.
    project: []const u8,
    command: []u8,
    cwd: ?[]u8,
    /// The pane folder it ran for (a worktree), or "" for the project's.
    /// Output routed to a pane goes to one in this folder. Owned; "" isn't.
    dir: []const u8 = "",
    route: actions.Route,
    on_success: ?actions.Route,
    on_failure: ?actions.Route,
    // Live state (MAIN THREAD ONLY):
    output: std.ArrayListUnmanaged(u8) = .empty,
    /// Strips ANSI/VT escape codes from streamed chunks before they hit `output`
    /// (and the live view) — see `onActionChunk`. State carries across chunks.
    stripper: ansi.Stripper = .{},
    done: bool = false,
    /// The activity modal's text view showing this run live, or null.
    view: ?*gtk.TextView = null,
    /// Child pid (also its process-group leader; the worker spawns it in its own
    /// group). 0 until spawned. Written by the worker (atomic), read by `stopRun`.
    pid: i32 = 0,
    /// True when the user hit Stop — the result reports "stopped" (not failed) and
    /// skips routing the partial output to a pane.
    stopped: bool = false,
    /// A `roost run --wait` client owed the result. When set, the result goes
    /// to it instead of the action's routes.
    waiter: ?*ipc.Server.Pending = null,
    /// Arguments after the command: `/bin/sh -c <command> <args...>`, so
    /// text the user wrote reaches it without being read by the shell.
    /// Owned, each and all.
    args: [][]u8 = &.{},
    /// It's a pull request's commit, push and `gh pr create`
    /// (`core/pull_request.zig`): its result names the pull request and
    /// links to it.
    pull_request: bool = false,
    /// Its heading in the activity modal while one shows it, or null.
    /// MAIN THREAD ONLY, like `view`.
    heading: ?*gtk.Label = null,
    // Set by the worker before its final marshal:
    code: u8 = 0,
    failed_to_run: bool = false,
};

/// A streamed output chunk marshaled from the worker to the main thread.
const ChunkMsg = struct { run: *ActionRun, bytes: []u8 };

/// True when output sent to `route` lands in a visible pane (agent/shell/
/// scratchpad) — i.e. the user already sees it without opening a modal.
fn routeShowsInPane(route: actions.Route) bool {
    return switch (route) {
        .agent, .shell, .scratchpad => true,
        .notify, .none => false,
    };
}

/// Whether `runAction` should auto-open the Action Output modal for `action`.
/// Only for output that would otherwise be an easily-missed transient
/// notification: a pane route already has a visible home, and `.none` is an
/// explicit "discard" (the user wants silence), so neither should steal focus.
/// We can't know the exit code yet, so consider both the success and failure
/// outcomes.
fn actionWantsModal(action: actions.Action) bool {
    const on_pass = action.routeFor(0);
    const on_fail = action.routeFor(1);
    if (routeShowsInPane(on_pass) or routeShowsInPane(on_fail)) return false;
    return on_pass == .notify or on_fail == .notify;
}

/// Kick off `action`: snapshot it into a libc-allocated `ActionRun`, register it
/// (for the activity indicator + modal), and run the command on a DETACHED
/// thread. The worker streams output back so the UI never blocks (a `pub crawl`
/// would freeze the whole GTK loop otherwise — the #1 gotcha).
///
/// With a `waiter` (`roost run --wait`), the result goes back to that client
/// instead of through the routes, and no modal opens for it.
///
/// `dir` is the folder it runs for: the asking pane's, or the focused pane's
/// when you start it yourself ("" for the project's). It runs there unless
/// the action names its own `cwd`, and output routed to a pane goes to one
/// in that folder, so a worktree's test failures reach the worktree's agent.
fn runAction(a: *AppContext, action: actions.Action, waiter: ?*ipc.Server.Pending, dir: []const u8) void {
    runActionWith(a, action, waiter, dir, .{});
}

/// What a run has beyond its action: see `ActionRun.args` and
/// `ActionRun.pull_request`.
const RunExtra = struct {
    args: []const []const u8 = &.{},
    pull_request: bool = false,
};

fn runActionWith(a: *AppContext, action: actions.Action, waiter: ?*ipc.Server.Pending, dir: []const u8, extra: RunExtra) void {
    const ca = std.heap.c_allocator;
    const args = dupeArgs(ca, extra.args) catch {
        log.warn("action '{s}': out of memory", .{action.label});
        if (waiter) |w| w.finish(.{ .@"error" = "Roost ran out of memory." });
        return;
    };
    const ar = ca.create(ActionRun) catch {
        freeArgs(ca, args);
        log.warn("action '{s}': out of memory", .{action.label});
        if (waiter) |w| w.finish(.{ .@"error" = "Roost ran out of memory." });
        return;
    };
    const label = ca.dupe(u8, action.label) catch {
        freeArgs(ca, args);
        ca.destroy(ar);
        if (waiter) |w| w.finish(.{ .@"error" = "Roost ran out of memory." });
        return;
    };
    const command = ca.dupe(u8, action.command) catch {
        freeArgs(ca, args);
        ca.free(label);
        ca.destroy(ar);
        if (waiter) |w| w.finish(.{ .@"error" = "Roost ran out of memory." });
        return;
    };
    // cwd: explicit override, else the pane's own folder, else the project
    // root, else inherit (null).
    const cwd_src: ?[]const u8 = action.cwd orelse
        (if (dir.len > 0) dir else if (a.current.path.len > 0) a.current.path else null);
    const cwd: ?[]u8 = if (cwd_src) |c| (ca.dupe(u8, c) catch null) else null;
    const project_name: []const u8 = ca.dupe(u8, a.current.displayName()) catch "";

    ar.* = .{
        .app_ctx = a,
        .label = label,
        .project = project_name,
        .command = command,
        .cwd = cwd,
        .dir = if (dir.len > 0) (ca.dupe(u8, dir) catch "") else "",
        .route = action.route,
        .on_success = action.on_success,
        .on_failure = action.on_failure,
        .waiter = waiter,
        .args = args,
        .pull_request = extra.pull_request,
    };

    active_runs.append(ca, ar) catch {};
    running_count += 1;
    updateActivityIndicator(a);

    const thread = std.Thread.spawn(.{}, actionWorker, .{ar}) catch |err| {
        log.warn("action '{s}': could not spawn worker err={}", .{ action.label, err });
        ar.failed_to_run = true;
        ar.code = 127;
        // Surface the failure BEFORE finalizeRun frees the (unviewed) run: a
        // headless action that can't even launch should still show its verdict
        // instead of failing silently behind a transient notification.
        if (activity_modal) |act| {
            addActivityRun(act, ar);
        } else if (waiter == null and actionWantsModal(action)) {
            openActivityModal(a, &.{ar});
        }
        finalizeRun(ar); // route the failure + tidy the indicator
        return;
    };
    thread.detach();
    log.info("action '{s}' started: {s}", .{ action.label, action.command });

    // Surface the run so its progress and pass/fail verdict are visible — short
    // actions otherwise finish entirely behind the scenes. If a modal is already
    // up, append this run's row to it (live). Otherwise open one scoped to JUST
    // this run, and only for output with no visible home (notify/none) — pane-
    // routed output already shows in its pane, and scoping to `ar` avoids
    // re-surfacing runs the user already dismissed.
    if (activity_modal) |act| {
        addActivityRun(act, ar);
    } else if (waiter == null and actionWantsModal(action)) {
        openActivityModal(a, &.{ar});
    }
}

/// Copies of `args`, each and all owned by `ca`.
fn dupeArgs(ca: std.mem.Allocator, args: []const []const u8) ![][]u8 {
    const out = try ca.alloc([]u8, args.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |x| ca.free(x);
        ca.free(out);
    }
    for (args, out) |arg, *o| {
        o.* = try ca.dupe(u8, arg);
        done += 1;
    }
    return out;
}

fn freeArgs(ca: std.mem.Allocator, args: [][]u8) void {
    for (args) |x| ca.free(x);
    if (args.len > 0) ca.free(args);
}

/// Worker thread: spawn `/bin/sh -c <command> [args...]` with piped
/// stdout+stderr, stream the combined output back to the main thread
/// chunk-by-chunk, then marshal the final exit code. Blocking reads are fine
/// here — we're off the main loop.
fn actionWorker(ar: *ActionRun) void {
    const ca = std.heap.c_allocator;
    const argv = ca.alloc([]const u8, 3 + ar.args.len) catch {
        ar.failed_to_run = true;
        ar.code = 127;
        _ = glib.idleAdd(onActionFinished, ar);
        return;
    };
    defer ca.free(argv);
    argv[0] = "/bin/sh";
    argv[1] = "-c";
    argv[2] = ar.command;
    for (ar.args, argv[3..]) |arg, *slot| slot.* = arg;
    var child = std.process.spawn(sys.io(), .{
        .argv = argv,
        .stdout = .pipe,
        .stderr = .pipe,
        .cwd = if (ar.cwd) |c| .{ .path = c } else .inherit,
        // Your shell's environment, once the window has read it (`shell_env`).
        .environ_map = shell_env.envMap(),
        // Own process group (pgid = child pid) so Stop can signal the whole
        // tree — the shell AND any commands it spawned — with one kill(-pid).
        .pgid = 0,
    }) catch |err| {
        log.warn("action '{s}': spawn failed err={}", .{ ar.label, err });
        ar.failed_to_run = true;
        ar.code = 127;
        _ = glib.idleAdd(onActionFinished, ar);
        return;
    };
    @atomicStore(i32, &ar.pid, child.id.?, .release);

    streamChild(ca, ar, &child);

    const term = child.wait(sys.io()) catch std.process.Child.Term{ .exited = 1 };
    // The child is reaped; clear the pid so a late Stop click / quit can't
    // kill(-pid) a PID-recycled process group (stopRun's `pid > 0` guard skips).
    @atomicStore(i32, &ar.pid, 0, .release);
    ar.code = switch (term) {
        .exited => |c| c,
        else => 1,
    };
    _ = glib.idleAdd(onActionFinished, ar);
}

/// Poll both pipes and marshal each read chunk to the main thread. Returns when
/// both reach EOF (the child has closed them, i.e. is exiting).
fn streamChild(ca: std.mem.Allocator, ar: *ActionRun, child: *std.process.Child) void {
    var fds = [_]std.posix.pollfd{
        .{ .fd = child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = child.stderr.?.handle, .events = std.posix.POLL.IN, .revents = 0 },
    };
    var open: usize = 2;
    var buf: [4096]u8 = undefined;
    while (open > 0) {
        _ = std.posix.poll(&fds, -1) catch break;
        for (&fds) |*p| {
            if (p.fd < 0) continue;
            if (p.revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) continue;
            const n = std.posix.read(p.fd, &buf) catch 0;
            if (n == 0) {
                p.fd = -1;
                open -= 1;
                continue;
            }
            const chunk = ca.dupe(u8, buf[0..n]) catch continue;
            const msg = ca.create(ChunkMsg) catch {
                ca.free(chunk);
                continue;
            };
            msg.* = .{ .run = ar, .bytes = chunk };
            _ = glib.idleAdd(onActionChunk, msg);
        }
    }
}

/// Main-thread idle: append a streamed chunk to the run's buffer and (if a modal
/// is showing it) to the live view. One-shot.
fn onActionChunk(data: ?*anyopaque) callconv(.c) c_int {
    const msg: *ChunkMsg = @ptrCast(@alignCast(data orelse return 0));
    const ca = std.heap.c_allocator;
    defer {
        ca.free(msg.bytes);
        ca.destroy(msg);
    }
    if (!actions_alive) return 0;
    // Strip escape codes before storing/showing: the output is read back into a
    // plain TextView, the scratchpad, or a terminal's INPUT — none of which want
    // raw SGR/CSI bytes (a terminal would interpret them as keystrokes).
    var clean: std.ArrayListUnmanaged(u8) = .empty;
    defer clean.deinit(ca);
    msg.run.stripper.feed(ca, &clean, msg.bytes) catch {};
    if (clean.items.len > 0) {
        msg.run.output.appendSlice(ca, clean.items) catch {};
        if (msg.run.view) |view| appendToTextView(view, clean.items);
    }
    return 0;
}

/// Append `bytes` at the end of a (read-only) text view and scroll to follow.
fn appendToTextView(view: *gtk.TextView, bytes: []const u8) void {
    const buffer = view.getBuffer();
    var end: gtk.TextIter = undefined;
    buffer.getEndIter(&end);
    const z = std.heap.c_allocator.dupeSentinel(u8, bytes, 0) catch return;
    defer std.heap.c_allocator.free(z);
    buffer.insert(&end, z.ptr, @intCast(bytes.len));
    buffer.getEndIter(&end);
    _ = view.scrollToIter(&end, 0.0, 0, 0.0, 0.0);
}

/// Main-thread idle: the run finished. Mark done, route the result, refresh the
/// indicator, and free the run unless a modal is still showing it. One-shot.
fn onActionFinished(data: ?*anyopaque) callconv(.c) c_int {
    const ar: *ActionRun = @ptrCast(@alignCast(data orelse return 0));
    if (!actions_alive) {
        // Mirror finalizeRun's ownership rule even on the shutdown path: a run
        // still held by an open Action Output modal must be freed by
        // onActivityClosed, not here, or the two race to double-free it.
        ar.done = true;
        if (ar.view == null) {
            removeActiveRun(ar);
            freeActionRun(ar);
        }
        return 0;
    }
    finalizeRun(ar);
    return 0;
}

/// Shared completion path (used by `onActionFinished` and the spawn-failure path
/// in `runAction`): mark done, drop the running count, route, free if unviewed.
fn finalizeRun(ar: *ActionRun) void {
    ar.done = true;
    if (running_count > 0) running_count -= 1;
    updateActivityIndicator(ar.app_ctx);
    rememberRun(ar);
    if (ar.pull_request) if (ar.heading) |h| linkPullRequest(h, ar);
    if (ar.waiter) |w| {
        ar.waiter = null;
        w.finish(.{
            .code = ar.code,
            .text = tailBytes(ar.output.items, run_output_max),
            .stopped = if (ar.stopped) true else null,
        });
    } else routeFinished(ar);
    // Keep the run alive while a modal is showing it (freed on modal close);
    // otherwise it's now unreachable, so free it.
    if (ar.view == null) {
        removeActiveRun(ar);
        freeActionRun(ar);
    }
}

/// Stop a running action: signal its whole process group (SIGTERM) and mark it
/// stopped so the result reports "stopped" and skips pane routing. Main-thread.
fn stopRun(ar: *ActionRun) void {
    if (ar.done) return;
    ar.stopped = true;
    const pid = @atomicLoad(i32, &ar.pid, .acquire);
    // Negative pid = the process group (the child leads its own group).
    if (pid > 0) std.posix.kill(-pid, std.posix.SIG.TERM) catch {};
}

/// TERM every in-flight action's child process group so they don't keep running
/// (and orphan to init) when this window goes away. Both quit (`onWindowClose-
/// Request`) and reload (`doReload`) call this — the quit/reload dialogs both
/// promise to end "everything running in" the window. `stopRun` signals each
/// child's whole group. Main-thread only (callers are).
fn stopActiveRuns() void {
    for (active_runs.items) |ar| {
        if (!ar.done) stopRun(ar);
    }
}

/// The effective route for a finished run (exit 0 → success route, else failure).
fn routeForRun(ar: *ActionRun) actions.Route {
    return if (ar.code == 0)
        (ar.on_success orelse ar.route)
    else
        (ar.on_failure orelse ar.route);
}

/// Route a finished run's output per its (exit-code-selected) route. A manually
/// stopped run only notifies "stopped" — its partial output is NOT fed to a pane.
fn routeFinished(ar: *ActionRun) void {
    const route = if (ar.stopped) actions.Route.notify else routeForRun(ar);
    switch (route) {
        .none => {},
        .notify => {
            const gapp = ar.app_ctx.window.as(gtk.Window).getApplication() orelse return;
            if (ar.pull_request) return notifyPullRequest(ar, gapp);
            const verdict: []const u8 = if (ar.stopped) "stopped" else if (ar.failed_to_run) "error" else if (ar.code == 0) "passed" else "failed";
            var tbuf: [384]u8 = undefined;
            const title = actions.popupTitle(&tbuf, ar.project, ar.label, verdict);
            // Body omits the numeric exit code: "exit code 0" reads as failure to
            // anyone who associates 0 with false; the verdict word carries it.
            const body: []const u8 = if (ar.failed_to_run) "could not run command" else "";
            ipc.notifyApp(gapp.as(gio.Application), "roost-action", .roost, title, body);
        },
        .agent, .shell, .scratchpad => |r| {
            const role: tree.Role = switch (r) {
                .agent => .agent,
                .shell => .shell,
                .scratchpad => .scratchpad,
                else => unreachable,
            };
            const framed = frameActionOutput(ar.app_ctx.alloc, ar, role) orelse return;
            defer ar.app_ctx.alloc.free(framed);
            switch (ar.app_ctx.workspace.routeToRole(role, ar.label, framed, ar.dir)) {
                .sent, .held, .replaced, .failed => {},
                .full => {
                    var bbuf: [256]u8 = undefined;
                    const body = std.fmt.bufPrint(&bbuf, "{d} texts already wait for the agent, so the output of \"{s}\" wasn't sent.", .{ held_text.max_waiting, ar.label }) catch "";
                    notifyNotSent(ar.app_ctx, body);
                },
            }
        },
    }
}

/// Say that text meant for an agent wasn't sent (see `held_text`).
fn notifyNotSent(a: *AppContext, body: []const u8) void {
    const gapp = a.window.as(gtk.Window).getApplication() orelse return;
    var tbuf: [256]u8 = undefined;
    const name = a.current.displayName();
    const title = (if (name.len > 0)
        std.fmt.bufPrintSentinel(&tbuf, "{s} — text for the agent not sent", .{name}, 0)
    else
        std.fmt.bufPrintSentinel(&tbuf, "Text for the agent not sent", .{}, 0)) catch "Text for the agent not sent";
    log.info("{s}: {s}", .{ title, body });
    ipc.notifyApp(gapp.as(gio.Application), "roost-held", .roost, title, body);
}

/// Report waiting texts that were dropped: `n` of them, and `why`.
fn notifyHeldDropped(a: *AppContext, n: usize, why: []const u8) void {
    if (n == 0) return;
    var bbuf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&bbuf, "{d} {s} waiting for the agent {s}.", .{ n, if (n == 1) "text was" else "texts were", why }) catch "";
    notifyNotSent(a, body);
}

/// Frame the captured output for a pane route (owned by `alloc`). The agent route
/// gets a context header. It arrives as a bracketed paste, so its trailing
/// newline does NOT submit it; an Agent pane holds it until the agent is free
/// and then presses Enter itself (see `core/held_text.zig`). The scratchpad
/// gets a markdown heading; the shell gets the raw output (no trailing
/// newline, so the last line isn't auto-executed).
fn frameActionOutput(alloc: std.mem.Allocator, ar: *ActionRun, role: tree.Role) ?[]u8 {
    const verdict: []const u8 = if (ar.failed_to_run) "could not run" else if (ar.code == 0) "passed" else "failed";
    const out = ar.output.items;
    return (switch (role) {
        .agent => std.fmt.allocPrint(alloc, "[roost action \"{s}\" {s} (exit {d})]\n{s}\n", .{ ar.label, verdict, ar.code, out }),
        .scratchpad => std.fmt.allocPrint(alloc, "### {s} — {s} (exit {d})\n{s}", .{ ar.label, verdict, ar.code, out }),
        else => alloc.dupe(u8, out),
    }) catch null;
}

/// The end of `bytes`, at most `max` long, starting on a line when it can.
fn tailBytes(bytes: []const u8, max: usize) []const u8 {
    if (bytes.len <= max) return bytes;
    const cut = bytes[bytes.len - max ..];
    const nl = std.mem.indexOfScalar(u8, cut, '\n') orelse return cut;
    return cut[nl + 1 ..];
}

/// Keep a finished run's output as its action's latest, for `roost output`.
fn rememberRun(ar: *ActionRun) void {
    const ca = std.heap.c_allocator;
    const kept = ca.dupe(u8, tailBytes(ar.output.items, run_output_max)) catch return;
    const last: LastRun = .{ .output = kept, .code = ar.code, .stopped = ar.stopped };
    if (last_runs.getPtr(ar.label)) |old| {
        ca.free(old.output);
        old.* = last;
        return;
    }
    const key = ca.dupe(u8, ar.label) catch return ca.free(kept);
    last_runs.put(ca, key, last) catch {
        ca.free(key);
        ca.free(kept);
    };
}

/// Drop every remembered run: another project's outputs would mislead.
fn forgetLastRuns() void {
    const ca = std.heap.c_allocator;
    var it = last_runs.iterator();
    while (it.next()) |e| {
        ca.free(e.key_ptr.*);
        ca.free(e.value_ptr.output);
    }
    last_runs.clearRetainingCapacity();
}

// --- Control requests (`roost output`, `roost run`, `roost open`) ----------

/// Answer the requests the socket server hands over (see `ipc.Server.Host`).
/// Every path finishes `reply`, now or when the work ends.
fn onControlRequest(ctx: *anyopaque, req: control.Request, reply: *ipc.Server.Pending) void {
    const a: *AppContext = @ptrCast(@alignCast(ctx));
    switch (req) {
        .actions => {
            var labels: std.ArrayListUnmanaged([]const u8) = .empty;
            defer labels.deinit(a.alloc);
            for (a.actions) |act| labels.append(a.alloc, act.label) catch {};
            reply.finish(.{ .labels = labels.items });
        },
        .run => |r| {
            if (findAction(a, r.label) == null) if (services.find(r.label)) |svc| {
                if (r.wait) return reply.finish(.{ .@"error" = "It's a service: it keeps running, so there's no end to wait for. Read it with roost output." });
                if (services.runFromControl(svc)) |why| return reply.finish(.{ .@"error" = why });
                return reply.finish(.{ .ok = true });
            };
            const action = findAction(a, r.label) orelse return finishNoAction(a, r.label, reply);
            // For the asking pane's folder, such as its worktree.
            const dir = a.workspace.paneDir(r.pane);
            if (r.wait) return runAction(a, action, reply, dir);
            runAction(a, action, null, dir);
            reply.finish(.{ .ok = true });
        },
        .output => |o| controlOutput(a, o, reply),
        .open => |o| editor_remote.open(a.alloc, a.workspace.editorLink(), o, reply),
        .shell => |r| controlShell(a, r, reply),
        .close => {
            // The user confirmed in `roost close --all`, so no dialog. Answer
            // first, then quit a moment later so the answer can go out.
            log.info("closing on request (roost close --all)", .{});
            reply.finish(.{ .ok = true });
            _ = glib.timeoutAdd(150, onCloseRequested, a);
        },
        .reload => |r| controlReload(a, r, reply),
        .handoff_save => |h| controlHandoffSave(a, h, reply),
        .pr => |pane| controlPr(a, pane, reply),
        .pr_draft => |d| controlPrDraft(a, d, reply),
        else => reply.finish(.{ .@"error" = "This request isn't one the window answers here." }),
    }
}

// --- `roost shell` (rules in core/shell_run.zig) ------------------------------

/// A command `roost shell` typed into a Shell pane, or will type once a new
/// one shows its prompt, and the caller still owed an answer.
const ShellRun = struct {
    run: shell_run.Run,
    /// Owned. Typed at once, or once a new Shell pane shows its prompt.
    command: [:0]u8,
    /// Finished once the command is typed, or with `wait` once it ends.
    reply: ?*ipc.Server.Pending,
};

/// Runs in flight. A pane with one counts as busy, so a second `roost shell`
/// can't type over a command the shell hasn't started yet.
var shell_runs: std.ArrayListUnmanaged(*ShellRun) = .empty;
/// The timer that follows them; 0 while there are none.
var shell_timer: c_uint = 0;
/// How often a run is checked. A waited command answers within this of
/// ending.
const shell_tick_ms = 100;

fn controlShell(a: *AppContext, r: control.Request.Shell, reply: *ipc.Server.Pending) void {
    // The asking pane's folder: an agent in a worktree runs the command in
    // a Shell pane in that worktree, never in the project's checkout.
    const dir = a.workspace.paneDir(r.pane);
    var buf: [32]shell_run.Candidate = undefined;
    const shells = a.workspace.shellCandidates(&buf, dir);
    for (shells) |*c| c.claimed = shellClaimed(c.id);
    const now = sys.milliTimestamp();
    const pane: u32, const phase: shell_run.Run.Phase = switch (shell_run.pick(shells)) {
        .busy => |why| return reply.finish(.{ .@"error" = why }),
        .pane => |id| .{ id, .typed },
        .open => .{ a.workspace.openShell(dir) orelse return reply.finish(.{ .@"error" = "There's no Shell pane, and Roost couldn't open one." }), .opening },
    };
    const sr = a.alloc.create(ShellRun) catch return reply.finish(.{ .@"error" = "Out of memory." });
    sr.* = .{
        .run = .init(pane, r.wait, phase, now),
        .command = a.alloc.dupeSentinel(u8, r.command, 0) catch {
            a.alloc.destroy(sr);
            return reply.finish(.{ .@"error" = "Out of memory." });
        },
        .reply = reply,
    };
    shell_runs.append(a.alloc, sr) catch {
        freeShellRun(a, sr);
        return reply.finish(.{ .@"error" = "Out of memory." });
    };
    if (phase == .typed and !typeShellRun(a, sr, now)) {
        _ = shell_runs.pop();
        freeShellRun(a, sr);
        return reply.finish(.{ .@"error" = "Roost couldn't follow the Shell pane, so nothing was typed." });
    }
    if (shell_timer == 0) shell_timer = glib.timeoutAdd(shell_tick_ms, onShellTick, a);
}

fn shellClaimed(pane: u32) bool {
    for (shell_runs.items) |sr| if (sr.run.pane == pane) return true;
    return false;
}

/// Type the run's command and press Enter, following the pane's commands
/// from just before, so the start can't slip past. Without `wait`, that's
/// the answer. False when nothing was typed: the pane can't be followed.
fn typeShellRun(a: *AppContext, sr: *ShellRun, now: i64) bool {
    const term = a.workspace.terminalById(sr.run.pane) orelse return false;
    if (!term.watchCommands()) {
        log.warn("roost shell: can't follow pane {d}, so not typing", .{sr.run.pane});
        return false;
    }
    term.sendText(sr.command);
    term.sendInput("\r");
    sr.run.typed(now);
    log.info("roost shell: typed {d} bytes into pane {d}", .{ sr.command.len, sr.run.pane });
    if (!sr.run.wait) if (sr.reply) |r| {
        r.finish(.{ .ok = true });
        sr.reply = null;
    };
    return true;
}

fn onShellTick(data: ?*anyopaque) callconv(.c) c_int {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return 0));
    const now = sys.milliTimestamp();
    var i: usize = 0;
    while (i < shell_runs.items.len) {
        const sr = shell_runs.items[i];
        const term = a.workspace.terminalById(sr.run.pane);
        const view: shell_run.View = if (term) |t| view: {
            const marks = t.commandMarks();
            break :view .{ .alive = true, .prompt = t.promptState(), .started = marks.started, .ended = marks.ended };
        } else .{ .alive = false, .prompt = .running };
        var step = sr.run.step(now, view);
        if (step == .type_now and !typeShellRun(a, sr, now)) step = .not_ready;
        switch (step) {
            .wait, .type_now => {
                i += 1;
                continue;
            },
            .done => if (sr.reply) |r| {
                const out = term.?.lastCommandOutput(a.alloc);
                defer if (out) |o| a.alloc.free(o);
                r.finish(.{ .code = sr.run.code, .text = shell_run.tail(out orelse "", run_output_max) });
                sr.reply = null;
            },
            .drop => {},
            .gone, .not_ready, .not_shown, .not_started => {
                log.info("roost shell: pane {d}: {t}", .{ sr.run.pane, step });
                // Unstarted, it's half a command the next one would land in.
                if (step == .not_started) if (term) |t| t.sendInput("\x03");
                if (sr.reply) |r| {
                    r.finish(.{ .@"error" = shell_run.Run.failure(step) });
                    sr.reply = null;
                }
            },
        }
        if (term) |t| t.unwatchCommands();
        _ = shell_runs.orderedRemove(i);
        freeShellRun(a, sr);
    }
    if (shell_runs.items.len > 0) return 1;
    shell_timer = 0;
    return 0;
}

fn freeShellRun(a: *AppContext, sr: *ShellRun) void {
    a.alloc.free(sr.command);
    a.alloc.destroy(sr);
}

/// Quit as `roost close --all` asked: the normal quit, minus its question.
/// It saves the layout, with each Agent pane's session for `roost reopen`.
fn onCloseRequested(data: ?*anyopaque) callconv(.c) c_int {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return 0));
    a.quit_confirmed = true;
    a.window.as(gtk.Window).close();
    return 0;
}

/// The action labeled `label`, ignoring case, since an agent may not match
/// the user's capitals.
fn findAction(a: *AppContext, label: []const u8) ?actions.Action {
    for (a.actions) |act| if (std.mem.eql(u8, act.label, label)) return act;
    for (a.actions) |act| if (std.ascii.eqlIgnoreCase(act.label, label)) return act;
    return null;
}

/// Say there's no such action, and name the ones there are.
fn finishNoAction(a: *AppContext, label: []const u8, reply: *ipc.Server.Pending) void {
    if (a.actions.len == 0)
        return reply.finish(.{ .@"error" = "This window has no wired actions. Define them in .roost/actions.json in the project, or in ~/.config/roost/actions.json. The user can also save the project's scripts as actions from the window's action menu." });
    var msg: std.Io.Writer.Allocating = .init(a.alloc);
    defer msg.deinit();
    msg.writer.print("There's no action named \"{s}\". This window's actions: ", .{label}) catch {};
    for (a.actions, 0..) |act, i| msg.writer.print("{s}\"{s}\"", .{ if (i > 0) ", " else "", act.label }) catch {};
    msg.writer.writeAll(".") catch {};
    reply.finish(.{ .@"error" = msg.written() });
}

/// The pane role a target names, if any. "notes" is the Scratchpad too.
fn roleNamed(target: []const u8) ?tree.Role {
    for (std.enums.values(tree.Role)) |role| {
        if (std.ascii.eqlIgnoreCase(target, @tagName(role))) return role;
    }
    if (std.ascii.eqlIgnoreCase(target, "notes")) return .scratchpad;
    return null;
}

/// `roost output`: a pane by number or role, else an action by label, running
/// or finished.
fn controlOutput(a: *AppContext, o: control.Request.Output, reply: *ipc.Server.Pending) void {
    var buf: [256]u8 = undefined;
    const which: ?tree.Tree.PaneWhich = if (std.fmt.parseInt(usize, o.target, 10)) |n| which: {
        const count = a.workspace.paneCount();
        if (n == 0 or n > count) {
            const why = std.fmt.bufPrint(&buf, "There's no pane {d}. This window has {d}, numbered from 1 like Alt+1...9.", .{ n, count }) catch "There's no pane with that number.";
            return reply.finish(.{ .@"error" = why });
        }
        break :which .{ .index = n - 1 };
    } else |_| if (roleNamed(o.target)) |role| .{ .role = role } else null;

    if (which) |w| {
        const text = a.workspace.paneText(a.alloc, w) orelse {
            const why = switch (w) {
                .role => |r| std.fmt.bufPrint(&buf, "This window has no {s} pane.", .{r.title()}) catch "This window has no such pane.",
                .index => "Roost couldn't read that pane.",
            };
            return reply.finish(.{ .@"error" = why });
        };
        defer a.alloc.free(text);
        return reply.finish(.{ .text = control.tailLines(text, o.lines) });
    }

    // A service: its log.
    if (services.find(o.target)) |svc| {
        var arena = std.heap.ArenaAllocator.init(a.alloc);
        defer arena.deinit();
        const text = services.logTail(arena.allocator(), svc, run_output_max);
        if (text.len == 0) {
            const why = std.fmt.bufPrint(&buf, "\"{s}\" hasn't written anything yet.{s}", .{
                svc.label,
                if (svc.state == .needs_approval) " It's waiting for your OK in the window's Services menu." else "",
            }) catch "That service hasn't written anything yet.";
            return reply.finish(.{ .@"error" = why });
        }
        return reply.finish(.{ .text = control.tailLines(text, o.lines), .running = if (svc.state == .running) true else null });
    }

    // An action: one still running wins over its last finished run.
    for (active_runs.items) |ar| {
        if (ar.done or !std.ascii.eqlIgnoreCase(ar.label, o.target)) continue;
        return reply.finish(.{ .text = control.tailLines(ar.output.items, o.lines), .running = true });
    }
    var it = last_runs.iterator();
    while (it.next()) |e| {
        if (!std.ascii.eqlIgnoreCase(e.key_ptr.*, o.target)) continue;
        const last = e.value_ptr.*;
        return reply.finish(.{
            .text = control.tailLines(last.output, o.lines),
            .code = last.code,
            .stopped = if (last.stopped) true else null,
        });
    }
    if (findAction(a, o.target)) |act| {
        const why = std.fmt.bufPrint(&buf, "\"{s}\" hasn't run in this window yet. Start it with roost run.", .{act.label}) catch "That action hasn't run in this window yet.";
        return reply.finish(.{ .@"error" = why });
    }
    var msg: std.Io.Writer.Allocating = .init(a.alloc);
    defer msg.deinit();
    msg.writer.print("There's no pane or action named \"{s}\". Name a pane (agent, shell, git, editor, files), give its number (1 to {d}), or name an action", .{ o.target, a.workspace.paneCount() }) catch {};
    for (a.actions, 0..) |act, i| msg.writer.print("{s}\"{s}\"", .{ if (i == 0) ": " else ", ", act.label }) catch {};
    msg.writer.writeAll(".") catch {};
    reply.finish(.{ .@"error" = msg.written() });
}

/// Remove `ar` from the active-runs registry (by identity). No-op if absent./// Remove `ar` from the active-runs registry (by identity). No-op if absent.
fn removeActiveRun(ar: *ActionRun) void {
    for (active_runs.items, 0..) |x, i| {
        if (x == ar) {
            _ = active_runs.swapRemove(i);
            return;
        }
    }
}

fn freeActionRun(ar: *ActionRun) void {
    const ca = std.heap.c_allocator;
    ca.free(ar.label);
    ca.free(ar.project);
    ca.free(ar.command);
    if (ar.cwd) |c| ca.free(c);
    if (ar.dir.len > 0) ca.free(ar.dir);
    freeArgs(ca, ar.args);
    ar.output.deinit(ca);
    ca.destroy(ar);
}

/// Show the spinner button while any action runs; hide + stop it otherwise.
fn updateActivityIndicator(a: *AppContext) void {
    const btn = a.activity_button orelse return;
    const any_running = running_count > 0;
    if (a.activity_spinner) |sp| {
        if (any_running) sp.start() else sp.stop();
    }
    // Name the running action (or "N running" when several are in flight).
    if (a.activity_label) |lbl| {
        if (running_count == 1) {
            const name: []const u8 = blk: {
                for (active_runs.items) |ar| if (!ar.done) break :blk ar.label;
                break :blk "running";
            };
            if (a.alloc.dupeSentinel(u8, name, 0)) |z| {
                defer a.alloc.free(z);
                lbl.setText(z);
            } else |_| {}
        } else if (running_count > 1) {
            var nb: [32]u8 = undefined;
            lbl.setText(std.fmt.bufPrintSentinel(&nb, "{d} running", .{running_count}, 0) catch "running");
        }
    }
    btn.as(gtk.Widget).setVisible(@intFromBool(any_running));
}

// --- Activity modal (live output of running actions) -----------------------

/// Heap state for the activity modal, freed when its dialog closes. Holds the
/// runs it's showing so it can (a) read their output for copy/send and (b) clear
/// their `view` back-pointer + free any finished runs when it closes.
const Activity = struct {
    a: *AppContext,
    runs: std.ArrayListUnmanaged(*ActionRun),
    /// Container the per-run output rows live in. Kept so runs that start while
    /// the modal is open can append their own row (see `addActivityRun`).
    runs_box: *gtk.Box,
    /// The "send output" target picker, and the open panes it indexes (tree
    /// order; same indices). Captured when the modal opens; freed on close.
    dropdown: ?*gtk.DropDown = null,
    panes: []layout.PaneRef = &.{},
};

fn onActivityClicked(_: *gtk.Button, a: *AppContext) callconv(.c) void {
    // Manual open: show everything currently active. No-op while a modal is up.
    if (activity_modal == null) openActivityModal(a, active_runs.items);
}

/// Append one run's labeled, scrolling output view to the open modal and wire it
/// as the run's live-append target. Used both when the modal opens and when a new
/// run starts while it's already up.
fn addActivityRun(act: *Activity, ar: *ActionRun) void {
    const ca = std.heap.c_allocator;
    act.runs.append(ca, ar) catch return;

    const lbl = gtk.Label.new(null);
    var nb: [256]u8 = undefined;
    lbl.setMarkup(std.fmt.bufPrintSentinel(&nb, "<b>{s}</b>", .{ar.label}, 0) catch "<b>action</b>");
    lbl.setXalign(0.0);
    lbl.as(gtk.Widget).setHalign(.start);
    act.runs_box.append(lbl.as(gtk.Widget));
    if (ar.pull_request) {
        ar.heading = lbl;
        if (ar.done) linkPullRequest(lbl, ar);
    }

    const view = gtk.TextView.new();
    view.setEditable(0);
    view.setCursorVisible(0);
    view.setMonospace(1);
    view.setWrapMode(.word_char);
    const buffer = view.getBuffer();
    if (ar.output.items.len > 0) {
        if (act.a.alloc.dupeSentinel(u8, ar.output.items, 0)) |z| {
            defer act.a.alloc.free(z);
            buffer.setText(z, @intCast(ar.output.items.len));
        } else |_| {}
    }
    ar.view = view; // live-append target; cleared on modal close
    var end: gtk.TextIter = undefined;
    buffer.getEndIter(&end);
    _ = view.scrollToIter(&end, 0.0, 0, 0.0, 0.0);

    const scroller = gtk.ScrolledWindow.new();
    scroller.setPolicy(.automatic, .automatic);
    scroller.as(gtk.Widget).setVexpand(1);
    scroller.setChild(view.as(gtk.Widget));
    act.runs_box.append(scroller.as(gtk.Widget));
}

/// Open a wide modal showing `initial_runs`' output live (read-only), with Stop +
/// Copy + a "Send output" pane picker. Stays bound via the `activity` pointer, so
/// runs that start later append their own row instead of being missed. No-op if a
/// modal is already up.
fn openActivityModal(a: *AppContext, initial_runs: []const *ActionRun) void {
    if (activity_modal != null) return; // one modal at a time
    if (initial_runs.len == 0) {
        const d = adw.AlertDialog.new("No actions running", "Nothing is running right now.");
        d.addResponse("close", "Close");
        d.setDefaultResponse("close");
        d.setCloseResponse("close");
        d.choose(a.window.as(gtk.Widget), null, null, null);
        return;
    }

    const ca = std.heap.c_allocator;
    const act = ca.create(Activity) catch return;
    const runs_box = gtk.Box.new(.vertical, 8);
    runs_box.as(gtk.Widget).setVexpand(1);
    act.* = .{ .a = a, .runs = .empty, .runs_box = runs_box };

    const vbox = gtk.Box.new(.vertical, 8);
    vbox.as(gtk.Widget).setSizeRequest(640, 460);
    vbox.append(runs_box.as(gtk.Widget));

    for (initial_runs) |ar| addActivityRun(act, ar);

    // Stop (destructive) + Copy + a "Send output" button paired with a dropdown
    // that lists the currently-open panes (default: scratchpad).
    const row = gtk.Box.new(.horizontal, 6);
    row.as(gtk.Widget).setMarginTop(4);
    const stop = gtk.Button.newWithLabel("Stop");
    stop.as(gtk.Widget).addCssClass("destructive-action");
    _ = gtk.Button.signals.clicked.connect(stop, *Activity, onActivityStop, act, .{});
    row.append(stop.as(gtk.Widget));
    appendActivityButton(row, "Copy", onActivityCopy, act);
    if (buildPanePicker(ca, act)) |dd| {
        const send = gtk.Button.newWithLabel("Send output");
        _ = gtk.Button.signals.clicked.connect(send, *Activity, onActivitySend, act, .{});
        row.append(send.as(gtk.Widget));
        row.append(dd.as(gtk.Widget));
    }
    vbox.append(row.as(gtk.Widget));

    const dialog = adw.AlertDialog.new("Action Output", null);
    dialog.setExtraChild(vbox.as(gtk.Widget));
    dialog.addResponse("close", "Close");
    dialog.setDefaultResponse("close");
    dialog.setCloseResponse("close");
    _ = adw.Dialog.signals.closed.connect(dialog.as(adw.Dialog), *Activity, onActivityClosed, act, .{});
    activity_modal = act;
    dialog.choose(a.window.as(gtk.Widget), null, null, null);
}

fn appendActivityButton(
    row: *gtk.Box,
    label: [*:0]const u8,
    cb: *const fn (*gtk.Button, *Activity) callconv(.c) void,
    act: *Activity,
) void {
    const btn = gtk.Button.newWithLabel(label);
    _ = gtk.Button.signals.clicked.connect(btn, *Activity, cb, act, .{});
    row.append(btn.as(gtk.Widget));
}

/// Concatenate the shown runs' output (labeled when there's more than one).
/// Owned by `alloc`; null on OOM. Wraps the `!`-returning builder so a real
/// `errdefer` frees the partial buffer (an `errdefer` in a `?`-returning fn that
/// signals failure with `return null` never fires, leaking the buffer).
fn activityText(act: *Activity, alloc: std.mem.Allocator) ?[]u8 {
    return buildActivityText(act, alloc) catch null;
}

fn buildActivityText(act: *Activity, alloc: std.mem.Allocator) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);
    const multi = act.runs.items.len > 1;
    for (act.runs.items) |ar| {
        if (multi) {
            try buf.appendSlice(alloc, "=== ");
            try buf.appendSlice(alloc, ar.label);
            try buf.appendSlice(alloc, " ===\n");
        }
        try buf.appendSlice(alloc, ar.output.items);
        if (multi) try buf.appendSlice(alloc, "\n");
    }
    return buf.toOwnedSlice(alloc);
}

fn onActivityCopy(btn: *gtk.Button, act: *Activity) callconv(.c) void {
    const text = activityText(act, act.a.alloc) orelse return;
    defer act.a.alloc.free(text);
    const z = act.a.alloc.dupeSentinel(u8, text, 0) catch return;
    defer act.a.alloc.free(z);
    btn.as(gtk.Widget).getClipboard().setText(z);
}

/// Snapshot the open panes into `act.panes` and build the "send output" target
/// dropdown over them (label = role title, numbered per-role on repeats, e.g.
/// "Shell", "Shell 2"). Defaults the selection to the first scratchpad pane.
/// Returns null (and leaves `act.panes` empty) if there are no panes / on OOM —
/// the caller then omits the Send controls. `act.panes` is freed on modal close.
fn buildPanePicker(ca: std.mem.Allocator, act: *Activity) ?*gtk.DropDown {
    const panes = act.a.workspace.collectPanes(ca) catch return null;
    if (panes.len == 0) {
        ca.free(panes);
        return null;
    }
    act.panes = panes;

    // NULL-terminated array of label C-strings for gtk_drop_down_new_from_strings
    // (GTK copies them into its own model, so we free ours right after).
    const cstrs = ca.allocSentinel(?[*:0]const u8, panes.len, null) catch return null;
    // allocSentinel only sets the trailing sentinel; the body is undefined. Null
    // it so the cleanup below skips not-yet-filled slots if a `catch return null`
    // in the fill loop bails early (otherwise it would free garbage pointers).
    @memset(cstrs[0..panes.len], null);
    defer {
        for (cstrs[0..panes.len]) |p| if (p) |s| ca.free(std.mem.span(s));
        ca.free(cstrs);
    }
    for (panes, 0..) |pr, i| {
        var occ: usize = 0; // how many earlier panes share this role
        for (panes[0..i]) |prev| {
            if (prev.role == pr.role) occ += 1;
        }
        const title = pr.role.title();
        cstrs[i] = if (occ == 0)
            (ca.dupeSentinel(u8, title, 0) catch return null).ptr
        else
            (std.fmt.allocPrintSentinel(ca, "{s} {d}", .{ title, occ + 1 }, 0) catch return null).ptr;
    }

    const dd = gtk.DropDown.newFromStrings(@ptrCast(cstrs.ptr));
    // Default target: the first scratchpad pane, if one is open.
    for (panes, 0..) |pr, i| {
        if (pr.role == .scratchpad) {
            dd.setSelected(@intCast(i));
            break;
        }
    }
    act.dropdown = dd;
    return dd;
}

/// "Send output" clicked: deliver the shown output to the pane selected in the
/// dropdown. No-op if nothing is selected or the pane has since closed.
fn onActivitySend(_: *gtk.Button, act: *Activity) callconv(.c) void {
    const dd = act.dropdown orelse return;
    const sel = dd.getSelected();
    if (sel == gtk.INVALID_LIST_POSITION) return;
    const i: usize = @intCast(sel);
    if (i >= act.panes.len) return;
    const text = activityText(act, act.a.alloc) orelse return;
    defer act.a.alloc.free(text);
    _ = act.a.workspace.routeToPane(act.panes[i].node, text);
}

/// Stop every still-running action shown in this modal.
fn onActivityStop(_: *gtk.Button, act: *Activity) callconv(.c) void {
    for (act.runs.items) |ar| if (!ar.done) stopRun(ar);
}

/// Modal closed: detach from each run's live view (its widgets are about to be
/// destroyed) and free any run that has already finished. Still-running runs
/// keep going (output accrues in their buffer; reopening reseeds a fresh view).
fn onActivityClosed(_: *adw.Dialog, act: *Activity) callconv(.c) void {
    const ca = std.heap.c_allocator;
    activity_modal = null;
    for (act.runs.items) |ar| {
        ar.view = null;
        ar.heading = null;
        if (ar.done) {
            removeActiveRun(ar);
            freeActionRun(ar);
        }
    }
    act.runs.deinit(ca);
    if (act.panes.len > 0) ca.free(act.panes);
    ca.destroy(act);
}

// --- Handoffs (rules in core/handoff.zig) ----------------------------------

/// Note whether a handoff is saved for the focused pane's folder, and its
/// age, for the action menu and palette.
fn checkHandoff(a: *AppContext) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const h = a.workspace.focusedHandoff(&buf);
    a.handoff_offered = h != null;
    a.handoff_age = if (h) |x| handoff.age(&a.handoff_age_buf, x.saved, x.now) else "";
}

fn onStartFromHandoff(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    startFromHandoff(a);
}

/// Start Fresh from Handoff: the agent in the focused pane's folder starts a
/// new conversation from the handoff saved there (`Tree.startFromHandoff`).
fn startFromHandoff(a: *AppContext) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (a.workspace.focusedHandoff(&buf) == null) return showNotice(
        a,
        "No Handoff Saved",
        "There's no handoff for this pane's folder, or the agent isn't Claude Code. Ask the agent to write one: it saves it with roost handoff save.",
    );
    switch (a.workspace.startFromHandoff()) {
        .queued, .opened => {},
        .needs_hooks => showNotice(
            a,
            "Claude's Hooks Are Needed",
            "Starting over in the Agent pane needs Roost's Claude Code hooks, which say when the agent is free. Install them in Settings, then restart the agent.",
        ),
        .failed => showNotice(a, "Couldn't Start from the Handoff", "Roost couldn't open an Agent pane for it."),
    }
}

/// A message with a Close button. Esc and Enter close it.
fn showNotice(a: *AppContext, heading: [*:0]const u8, body: [*:0]const u8) void {
    const d = adw.AlertDialog.new(heading, body);
    d.addResponse("close", "Close");
    d.setDefaultResponse("close");
    d.setCloseResponse("close");
    d.choose(a.window.as(gtk.Widget), null, null, null);
}

/// `roost handoff save`: keep the handoff for the asking pane's folder.
fn controlHandoffSave(a: *AppContext, h: control.Request.HandoffSave, reply: *ipc.Server.Pending) void {
    const folder = a.workspace.folderOf(a.workspace.paneDir(h.pane));
    if (folder.len == 0) return reply.finish(.{ .@"error" = "This window has no project folder to keep a handoff for." });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = tree.handoffFile(&buf, folder) orelse
        return reply.finish(.{ .@"error" = "There's no state folder to keep it in: set HOME or XDG_STATE_HOME." });
    handoff.save(file, h.text) catch |e| {
        log.warn("handoff save failed: {s}: {}", .{ file, e });
        var why: [std.fs.max_path_bytes + 64]u8 = undefined;
        return reply.finish(.{ .@"error" = std.fmt.bufPrint(&why, "Couldn't write {s}: {s}.", .{ file, @errorName(e) }) catch "Couldn't write the handoff." });
    };
    log.info("saved a handoff for {s}", .{folder});
    rebuildActionMenu(a);
    var text: [std.fs.max_path_bytes + 256]u8 = undefined;
    reply.finish(.{
        .ok = true,
        .text = std.fmt.bufPrint(&text, "Saved the handoff to {s}. Start Fresh from Handoff, in the action menu or the palette (Ctrl+Shift+P), starts a new conversation from it.", .{file}) catch "Saved the handoff.",
    });
}

// --- Pull requests (rules in core/pull_request.zig) -------------------------

/// `win.open-pull-request` (Ctrl+Shift+O), for the focused pane's folder.
fn onOpenPullRequest(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    var buf: [512]u8 = undefined;
    switch (startPullRequest(a, a.workspace.focusedDir(), &buf)) {
        .asked, .opened => {},
        .refused => |why| errorAlert(a.window, "Can't Open a Pull Request", why),
    }
}

/// `roost pr`, for the asking pane's folder.
fn controlPr(a: *AppContext, pane: u32, reply: *ipc.Server.Pending) void {
    var buf: [512]u8 = undefined;
    switch (startPullRequest(a, a.workspace.paneDir(pane), &buf)) {
        .asked => reply.finish(.{ .ok = true, .text = "Asked the agent in this folder to draft the pull request. Roost shows you the draft, and nothing is committed or pushed until you confirm it." }),
        .opened => reply.finish(.{ .ok = true, .text = "No agent runs in this folder, so Roost shows a draft made from the branch's commits. Nothing is committed or pushed until you confirm it." }),
        .refused => |why| reply.finish(.{ .@"error" = why }),
    }
}

/// `roost pr draft`: show the agent's draft for the asking pane's folder.
fn controlPrDraft(a: *AppContext, d: control.Request.PrDraft, reply: *ipc.Server.Pending) void {
    var arena: std.heap.ArenaAllocator = .init(a.alloc);
    defer arena.deinit();
    var buf: [512]u8 = undefined;
    const dir = a.workspace.paneDir(d.pane);
    const st = switch (prReady(a, arena.allocator(), dir, &buf)) {
        .ready => |st| st,
        .refused => |why| return reply.finish(.{ .@"error" = why }),
    };
    if (!presentPullRequest(a, dir, .{ .title = d.title, .body = d.body, .commit = d.commit }, st))
        return reply.finish(.{ .@"error" = "Roost ran out of memory." });
    reply.finish(.{ .ok = true, .text = "Roost shows your draft to the user. Once they confirm it, Roost commits, pushes and opens the pull request, so there's nothing more for you to do." });
}

const PrStart = union(enum) {
    /// The agent in the folder was asked to draft it.
    asked,
    /// No agent runs there, so a draft from the commits is showing.
    opened,
    /// Why not: static, or in the caller's buffer.
    refused: []const u8,
};

/// The pull-request key and `roost pr`, for the pane folder `dir` ("" for
/// the project's): ask the agent running there to draft the pull request,
/// which it answers with `roost pr draft`, or with none, show a draft made
/// from the branch's commits.
fn startPullRequest(a: *AppContext, dir: []const u8, buf: []u8) PrStart {
    var arena: std.heap.ArenaAllocator = .init(a.alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    const st = switch (prReady(a, ar, dir, buf)) {
        .ready => |st| st,
        .refused => |why| return .{ .refused = why },
    };
    if (a.workspace.agentRunningIn(dir)) {
        const msg = pull_request.agentRequest(ar, st.status, st.base) catch return .{ .refused = "Roost ran out of memory." };
        // Labeled by the run's name, so pressing the key again replaces a
        // request still waiting instead of adding another.
        switch (a.workspace.routeToRole(.agent, pull_request.name, msg, dir)) {
            .sent, .held, .replaced => {
                log.info("asked the agent in '{s}' to draft a pull request", .{a.workspace.folderOf(dir)});
                return .asked;
            },
            .full => return .{ .refused = std.fmt.bufPrint(buf, "{d} texts already wait for the agent in this folder. Try again once it has read them.", .{held_text.max_waiting}) catch "Too many texts already wait for the agent." },
            .failed => {},
        }
    }
    const d = pull_request.prefill(ar, st.status, st.subjects) catch return .{ .refused = "Roost ran out of memory." };
    if (!presentPullRequest(a, dir, d, st)) return .{ .refused = "Roost ran out of memory." };
    return .opened;
}

const PrReady = union(enum) {
    ready: git.PrState,
    refused: []const u8,
};

/// Whether a pull request can be opened for the pane folder `dir` now, and
/// its branch as git sees it, in `arena`. A refusal is static or in `buf`.
fn prReady(a: *AppContext, arena: std.mem.Allocator, dir: []const u8, buf: []u8) PrReady {
    if (a.pr_dialog_open) return .{ .refused = "A pull request draft is already showing in the window. Confirm or cancel it first." };
    const folder = a.workspace.folderOf(dir);
    if (folder.len == 0) return .{ .refused = "This window has no project folder." };
    if (!commandOnPath("git")) return .{ .refused = "git isn't on your PATH." };
    if (!commandOnPath("gh")) return .{ .refused = "Opening a pull request needs the GitHub CLI. Install gh and sign in with gh auth login, then try again." };
    const st = git.prState(arena, folder) orelse return .{ .refused = "This folder isn't in a git repository." };
    if (pull_request.check(st.status, st.base, st.ahead)) |r|
        return .{ .refused = pull_request.refusalText(buf, r, st.status, st.base) };
    return .{ .ready = st };
}

/// State threaded through the pull request dialog. The widgets are the
/// dialog's; the strings and this struct are freed in the response callback.
const PrReq = struct {
    a: *AppContext,
    /// The pane folder it's for, "" for the project's.
    dir: []u8,
    /// Where the branch is pushed.
    remote: []u8,
    /// The title used if the field is left empty.
    fallback: []u8,
    title: *gtk.Entry,
    body: *gtk.TextView,
    /// The commit message, or null when there's nothing to commit.
    commit: ?*gtk.TextView,
    /// "Commit the new files too", or null when there are none.
    include_new: ?*gtk.CheckButton,

    fn free(self: *PrReq) void {
        const alloc = self.a.alloc;
        alloc.free(self.dir);
        alloc.free(self.remote);
        alloc.free(self.fallback);
        alloc.destroy(self);
    }
};

/// How many changed files the dialog lists before "and N more".
const pr_files_shown = 8;

/// Show draft `d` for the pane folder `dir`, with what `st` says will be
/// committed, to edit and confirm. Nothing happens until Alt+P. False when
/// out of memory.
fn presentPullRequest(a: *AppContext, dir: []const u8, d: pull_request.Draft, st: git.PrState) bool {
    const req = a.alloc.create(PrReq) catch return false;
    const owned_dir = a.alloc.dupe(u8, dir) catch {
        a.alloc.destroy(req);
        return false;
    };
    const remote = a.alloc.dupe(u8, st.status.remote()) catch {
        a.alloc.free(owned_dir);
        a.alloc.destroy(req);
        return false;
    };
    const fallback = a.alloc.dupe(u8, d.title) catch {
        a.alloc.free(remote);
        a.alloc.free(owned_dir);
        a.alloc.destroy(req);
        return false;
    };

    const vbox = gtk.Box.new(.vertical, 6);
    vbox.as(gtk.Widget).setSizeRequest(standard_modal_width, -1);

    const changed = st.status.changed();
    const tracked = st.status.tracked();
    const untracked = st.status.untracked();
    var commit_view: ?*gtk.TextView = null;
    var include_new: ?*gtk.CheckButton = null;
    if (tracked > 0) {
        var hb: [64]u8 = undefined;
        prHeading(vbox, std.fmt.bufPrintSentinel(&hb, "Commit {d} changed {s}", .{ tracked, if (tracked == 1) "file" else "files" }, 0) catch "Commit the changes");
        prFileList(a, vbox, st.status, false, tracked);
    }
    if (untracked > 0) {
        // New files stay out unless ticked: one that isn't ignored, like a
        // log or a secrets file, would be pushed with the rest.
        var hb: [64]u8 = undefined;
        prHeading(vbox, std.fmt.bufPrintSentinel(&hb, "{d} new {s} git doesn't track yet", .{ untracked, if (untracked == 1) "file" else "files" }, 0) catch "New files");
        prFileList(a, vbox, st.status, true, untracked);
        const check = gtk.CheckButton.newWithMnemonic(if (untracked == 1) "Commit the _new file too" else "Commit the _new files too");
        check.setActive(@intFromBool(pull_request.includeNewByDefault(st.status, st.ahead)));
        vbox.append(check.as(gtk.Widget));
        include_new = check;
    }
    if (changed > 0) {
        prHeading(vbox, "Commit message");
        commit_view = prTextView(a, vbox, if (d.commit.len > 0) d.commit else d.title, 72);
    }
    prHeading(vbox, "Title");
    const entry = gobject.ext.newInstance(gtk.Entry, .{});
    if (a.alloc.dupeSentinel(u8, d.title, 0)) |z| {
        defer a.alloc.free(z);
        entry.getBuffer().setText(z, -1);
    } else |_| {}
    vbox.append(entry.as(gtk.Widget));
    prHeading(vbox, "Description");
    const body = prTextView(a, vbox, d.body, 200);

    req.* = .{ .a = a, .dir = owned_dir, .remote = remote, .fallback = fallback, .title = entry, .body = body, .commit = commit_view, .include_new = include_new };

    var bb: [512]u8 = undefined;
    const into: []const u8 = if (st.base.name.len > 0) st.base.name else "the default branch";
    const what: []const u8 = if (changed > 0) "commit, push" else "push";
    const intro = std.fmt.bufPrintSentinel(&bb, "From {s} into {s}. Edit the draft if you like, then press Alt+P to {s} the branch and open the pull request with gh. Esc cancels.", .{ st.status.branch, into, what }, 0) catch "Press Alt+P to push the branch and open the pull request, or Esc to cancel.";
    const dialog = adw.AlertDialog.new("Open a Pull Request", intro);
    dialog.setExtraChild(vbox.as(gtk.Widget));
    dialog.addResponse("cancel", "Cancel");
    dialog.addResponse("open", if (changed > 0) "Commit, _Push and Open" else "_Push and Open");
    dialog.setResponseAppearance("open", .suggested);
    // No default response, so Enter never pushes: the dialog can open while
    // you type in a pane, when the agent's draft arrives. Alt+P does.
    dialog.setCloseResponse("cancel");
    a.pr_dialog_open = true;
    dialog.choose(a.window.as(gtk.Widget), null, onPullRequestResponse, req);
    // Start at the end of the title, where Enter does nothing. Left to GTK,
    // focus lands on Cancel, and a stray Enter would throw the draft away.
    // Nothing is selected, so stray typing adds to the title, in plain
    // sight, instead of replacing it.
    _ = entry.grabFocusWithoutSelecting();
    entry.as(gtk.Editable).setPosition(-1);
    log.info("showing a pull request draft for '{s}'", .{a.workspace.folderOf(dir)});
    return true;
}

fn prHeading(box: *gtk.Box, text: [*:0]const u8) void {
    const lbl = gtk.Label.new(text);
    lbl.setXalign(0.0);
    lbl.as(gtk.Widget).addCssClass("heading");
    lbl.as(gtk.Widget).setMarginTop(6);
    box.append(lbl.as(gtk.Widget));
}

/// The first few changed files (`new` false) or new ones (`new` true), as
/// `git status --short` shows them; `count` of them in all.
fn prFileList(a: *AppContext, box: *gtk.Box, st: pull_request.Status, new: bool, count: usize) void {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(a.alloc);
    var it = st.lines();
    var n: usize = 0;
    while (it.next()) |line| {
        if (pull_request.Status.isNew(line) != new) continue;
        if (n == pr_files_shown) break;
        if (n > 0) text.append(a.alloc, '\n') catch return;
        text.appendSlice(a.alloc, if (new) line[3..] else line) catch return;
        n += 1;
    }
    if (count > pr_files_shown) text.print(a.alloc, "\n…and {d} more", .{count - pr_files_shown}) catch return;
    const z = a.alloc.dupeSentinel(u8, text.items, 0) catch return;
    defer a.alloc.free(z);
    const lbl = gtk.Label.new(z);
    lbl.setXalign(0.0);
    lbl.as(gtk.Widget).addCssClass("monospace");
    lbl.as(gtk.Widget).addCssClass("dim-label");
    box.append(lbl.as(gtk.Widget));
}

/// An editable, wrapping text box holding `text`, at least `height` tall.
/// Tab moves on instead of typing a tab, so the dialog works from the keys.
fn prTextView(a: *AppContext, box: *gtk.Box, text: []const u8, height: c_int) *gtk.TextView {
    const view = gtk.TextView.new();
    view.setWrapMode(.word_char);
    view.setAcceptsTab(0);
    view.setTopMargin(6);
    view.setBottomMargin(6);
    view.setLeftMargin(8);
    view.setRightMargin(8);
    if (a.alloc.dupeSentinel(u8, text, 0)) |z| {
        defer a.alloc.free(z);
        view.getBuffer().setText(z, @intCast(text.len));
    } else |_| {}
    const scroller = gtk.ScrolledWindow.new();
    scroller.setPolicy(.never, .automatic);
    scroller.setHasFrame(1);
    scroller.setMinContentHeight(height);
    scroller.setMaxContentHeight(height * 2);
    scroller.setPropagateNaturalHeight(1);
    scroller.setChild(view.as(gtk.Widget));
    box.append(scroller.as(gtk.Widget));
    return view;
}

/// A text view's whole text, owned by `alloc`.
fn textViewText(alloc: std.mem.Allocator, view: *gtk.TextView) ?[]u8 {
    const buffer = view.getBuffer();
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    buffer.getBounds(&start, &end);
    const text = buffer.getText(&start, &end, 1);
    defer glib.free(text);
    return alloc.dupe(u8, std.mem.span(text)) catch null;
}

/// `gio.AsyncReadyCallback` for the pull request dialog. On Alt+P, commit,
/// push and open it as a run like a wired action's (`pull_request.script`),
/// so its output shows in the Action Output view. Frees the request.
fn onPullRequestResponse(source: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const req: *PrReq = @ptrCast(@alignCast(data orelse return));
    const a = req.a;
    defer req.free();
    a.pr_dialog_open = false;
    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    if (std.mem.orderZ(u8, "open", dialog.chooseFinish(res)) != .eq) return;

    const typed = std.mem.trim(u8, std.mem.span(req.title.getBuffer().getText()), &std.ascii.whitespace);
    const title = if (typed.len > 0) typed else req.fallback;
    const body = textViewText(a.alloc, req.body) orelse return;
    defer a.alloc.free(body);
    const message = if (req.commit) |v| textViewText(a.alloc, v) orelse return else null;
    defer if (message) |m| a.alloc.free(m);
    // An emptied commit message falls back to the title, so changes are
    // never pushed without one.
    const commit: []const u8 = if (message) |m|
        (if (std.mem.trim(u8, m, &std.ascii.whitespace).len > 0) m else title)
    else
        "";
    const d = pull_request.clean(.{ .title = title, .body = body, .commit = commit }) catch |e| {
        var why: [256]u8 = undefined;
        return errorAlert(a.window, "Can't Open the Pull Request", sentence(&why, pull_request.draftRefusal(e)));
    };
    const with_new = if (req.include_new) |c| c.getActive() != 0 else false;
    const args = pull_request.scriptArgs(d, req.remote, with_new);
    log.info("opening a pull request for '{s}': {s}", .{ a.workspace.folderOf(req.dir), d.title });
    runActionWith(a, .{ .label = pull_request.name, .command = pull_request.script, .route = .notify }, null, req.dir, .{ .args = &args, .pull_request = true });
}

/// `text` with its first letter capitalized, in `buf`.
fn sentence(buf: []u8, text: []const u8) []const u8 {
    if (text.len == 0 or text.len > buf.len) return text;
    @memcpy(buf[0..text.len], text);
    buf[0] = std.ascii.toUpper(buf[0]);
    return buf[0..text.len];
}

/// Once a pull request's run is done, make its heading in the activity
/// modal say how it went, with the pull request's link, which a click opens.
fn linkPullRequest(heading: *gtk.Label, ar: *ActionRun) void {
    const ca = std.heap.c_allocator;
    const url = if (ar.code == 0) pull_request.findUrl(ar.output.items) else null;
    const u = url orelse {
        const word: [:0]const u8 = if (ar.stopped) "<b>Pull request</b>: stopped" else if (ar.code == 0) "<b>Pull request</b>: done" else "<b>Pull request</b>: failed, so nothing was opened";
        heading.setMarkup(word);
        return;
    };
    const uz = ca.dupeSentinel(u8, u, 0) catch return;
    defer ca.free(uz);
    const escaped = glib.markupEscapeText(uz, -1);
    defer glib.free(escaped);
    const markup = std.fmt.allocPrintSentinel(ca, "<b>Pull request</b>: <a href=\"{s}\">{s}</a>", .{ escaped, escaped }, 0) catch return;
    defer ca.free(markup);
    heading.setMarkup(markup);
}

/// The desktop notification for a finished pull request: opened, with its
/// link, or failed.
fn notifyPullRequest(ar: *ActionRun, gapp: *gtk.Application) void {
    const url = if (ar.code == 0) pull_request.findUrl(ar.output.items) else null;
    const verdict: []const u8 = if (ar.stopped) "stopped" else if (url != null) "opened" else if (ar.code == 0) "done" else "failed";
    var tbuf: [384]u8 = undefined;
    const title = actions.popupTitle(&tbuf, ar.project, "Pull request", verdict);
    const body: []const u8 = url orelse if (ar.code != 0 and !ar.stopped) "See Action Output for why." else "";
    ipc.notifyApp(gapp.as(gio.Application), "roost-action", .roost, title, body);
}

// --- Action palette (Ctrl+Shift+P) -----------------------------------------

/// Heap state for the action palette, freed when its dialog closes. Holds the
/// live search query so the filter func and the Enter-runs-first-match handler
/// agree on what's visible. Row i is `a.actions[i]`, then
/// `a.suggestions[i - a.actions.len]` (`fillPalette`).
///
/// Keyboard focus stays in the search field: Up and Down highlight a row
/// (the list's selection), and Enter runs the highlighted row, or else the
/// best match for what's typed. Left to GTK, the arrows would move focus
/// into the list, where Enter goes to the dialog instead and closes it.
const Palette = struct {
    a: *AppContext,
    list: *gtk.ListBox,
    scroller: *gtk.ScrolledWindow,
    search: *gtk.SearchEntry,
    dialog: *adw.AlertDialog,
    query: [128]u8 = undefined,
    query_len: usize = 0,
};

/// What a palette row runs.
const PaletteItem = union(enum) {
    action: actions.Action,
    /// Start Fresh from Handoff, after your actions while there's a handoff.
    handoff,
    script: project_scripts.Script,

    fn label(self: PaletteItem) []const u8 {
        return switch (self) {
            .action => |act| act.label,
            .handoff => handoff_label,
            .script => |script| script.name,
        };
    }
};

const handoff_label = "Start Fresh from Handoff";

/// Row i: `a.actions[i]`, then Start Fresh from Handoff when offered, then
/// the scripts.
fn paletteItem(a: *AppContext, row_index: c_int) ?PaletteItem {
    if (row_index < 0) return null;
    var i: usize = @intCast(row_index);
    if (i < a.actions.len) return .{ .action = a.actions[i] };
    i -= a.actions.len;
    if (a.handoff_offered) {
        if (i == 0) return .handoff;
        i -= 1;
    }
    if (i < a.suggestions.len) return .{ .script = a.suggestions[i] };
    return null;
}

fn runPaletteItem(a: *AppContext, item: PaletteItem) void {
    switch (item) {
        .action => |act| runAction(a, act, null, a.workspace.focusedDir()),
        .handoff => startFromHandoff(a),
        .script => |script| runSuggestion(a, script),
    }
}

fn onShowActions(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    presentActionPalette(a);
}

fn presentActionPalette(a: *AppContext) void {
    // The files may have changed since the menu last read them.
    loadSuggestions(a);
    checkHandoff(a);
    if (a.actions.len == 0 and a.suggestions.len == 0 and !a.handoff_offered) {
        const d = adw.AlertDialog.new("No actions configured", "Define actions in ~/.config/roost/actions.json or <project>/.roost/actions.json. Scripts in a project's package.json, composer.json, Makefile or justfile show up here too.");
        d.addResponse("close", "Close");
        d.setDefaultResponse("close");
        d.setCloseResponse("close");
        d.choose(a.window.as(gtk.Widget), null, null, null);
        return;
    }

    const palette = a.alloc.create(Palette) catch return;

    const list = gtk.ListBox.new();
    list.setSelectionMode(.single);
    const search = gtk.SearchEntry.new();
    const scroller = gtk.ScrolledWindow.new();
    palette.* = .{ .a = a, .list = list, .scroller = scroller, .search = search, .dialog = undefined };
    fillPalette(palette);

    list.setFilterFunc(paletteFilter, palette, null);
    list.setHeaderFunc(paletteHeader, palette, null);
    _ = gtk.ListBox.signals.row_activated.connect(list, *Palette, onPaletteRowActivated, palette, .{});

    search.as(gtk.Widget).setHexpand(1);
    _ = gtk.SearchEntry.signals.search_changed.connect(search, *Palette, onPaletteSearchChanged, palette, .{});
    _ = gtk.SearchEntry.signals.activate.connect(search, *Palette, onPaletteSearchActivate, palette, .{});
    // The search entry takes Escape for itself ("stop-search"), so the dialog
    // never sees it. Esc closes the palette, as it does everywhere else.
    _ = gtk.SearchEntry.signals.stop_search.connect(search, *Palette, onPaletteStopSearch, palette, .{});
    // Before the search field's own text handling, which would pass the
    // arrows on as focus moves.
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Palette, onPaletteSearchKey, palette, .{});
    search.as(gtk.Widget).addController(keys.as(gtk.EventController));

    scroller.setPolicy(.never, .automatic);
    scroller.setMaxContentHeight(400);
    scroller.setPropagateNaturalHeight(1);
    scroller.setPropagateNaturalWidth(1);
    scroller.setChild(list.as(gtk.Widget));

    const vbox = gtk.Box.new(.vertical, 8);
    // Give the palette our standard modal width (the AlertDialog otherwise
    // shrinks to the short action labels).
    vbox.as(gtk.Widget).setSizeRequest(standard_modal_width, -1);
    vbox.append(search.as(gtk.Widget));
    vbox.append(scroller.as(gtk.Widget));

    const dialog = adw.AlertDialog.new("Run Action", null);
    palette.dialog = dialog;
    dialog.setExtraChild(vbox.as(gtk.Widget));
    dialog.addResponse("close", "Close");
    // No default response: it would take Enter from a row that has focus
    // (by Tab or a click), and close the palette instead of running it.
    dialog.setCloseResponse("close");
    _ = adw.Dialog.signals.closed.connect(dialog.as(adw.Dialog), *Palette, onPaletteClosed, palette, .{});
    dialog.choose(a.window.as(gtk.Widget), null, null, null);
    _ = search.as(gtk.Widget).grabFocus();
}

/// (Re)fill the palette's rows: your actions, then the project's scripts not
/// saved yet, each with a Save button.
fn fillPalette(palette: *Palette) void {
    const a = palette.a;
    palette.list.removeAll();
    for (a.actions) |act| palette.list.append(paletteRow(palette, act.label, act.command, false));
    if (a.handoff_offered) {
        var buf: [96]u8 = undefined;
        const what = std.fmt.bufPrint(&buf, "a new conversation from the handoff saved {s}", .{a.handoff_age}) catch "a new conversation from the handoff";
        palette.list.append(paletteRow(palette, handoff_label, what, false));
    }
    for (a.suggestions) |script| palette.list.append(paletteRow(palette, script.name, script.command, true));
}

/// A row: the name over its command, and a Save button for a script.
fn paletteRow(palette: *Palette, name: []const u8, command: []const u8, savable: bool) *gtk.Widget {
    const text = gtk.Box.new(.vertical, 0);
    text.as(gtk.Widget).setHexpand(1);
    for ([_][]const u8{ name, command }, 0..) |part, i| {
        const z = palette.a.alloc.dupeSentinel(u8, part, 0) catch continue;
        defer palette.a.alloc.free(z);
        const label = gtk.Label.new(z);
        label.setXalign(0.0);
        label.setEllipsize(.end);
        const lw = label.as(gtk.Widget);
        lw.setHalign(.start);
        if (i == 0) {
            lw.addCssClass("heading");
        } else {
            lw.addCssClass("caption");
            lw.addCssClass("monospace");
            lw.addCssClass("dim-label");
        }
        text.append(lw);
    }

    const row_box = gtk.Box.new(.horizontal, 8);
    row_box.append(text.as(gtk.Widget));
    if (savable) {
        const save = gtk.Button.newWithLabel("Save");
        save.as(gtk.Widget).setValign(.center);
        save.as(gtk.Widget).setTooltipText("Save as an action in the project's .roost/actions.json");
        _ = gtk.Button.signals.clicked.connect(save, *Palette, onPaletteSave, palette, .{});
        row_box.append(save.as(gtk.Widget));
    }

    const row = gtk.ListBoxRow.new();
    row.setChild(row_box.as(gtk.Widget));
    const rw = row.as(gtk.Widget);
    rw.setMarginTop(4);
    rw.setMarginBottom(4);
    rw.setMarginStart(8);
    rw.setMarginEnd(8);
    return rw;
}

fn paletteFilter(row: *gtk.ListBoxRow, data: ?*anyopaque) callconv(.c) c_int {
    const palette: *Palette = @ptrCast(@alignCast(data orelse return 1));
    const item = paletteItem(palette.a, row.getIndex()) orelse return 1;
    return @intFromBool(palette_rules.matches(palette.query[0..palette.query_len], item.label()));
}

/// Head the scripts with what they are, above the first one showing.
fn paletteHeader(row: *gtk.ListBoxRow, before: ?*gtk.ListBoxRow, data: ?*anyopaque) callconv(.c) void {
    const palette: *Palette = @ptrCast(@alignCast(data orelse return));
    const is_script = (paletteItem(palette.a, row.getIndex()) orelse return) == .script;
    const after_action = if (before) |b| (paletteItem(palette.a, b.getIndex()) orelse return) != .script else true;
    if (!is_script or !after_action) return row.setHeader(null);
    if (row.getHeader() != null) return;
    const label = gtk.Label.new("Project scripts: run one, or save it as an action");
    label.setXalign(0.0);
    const lw = label.as(gtk.Widget);
    lw.addCssClass("heading");
    lw.addCssClass("dim-label");
    lw.setMarginTop(if (before == null) 4 else 12);
    lw.setMarginBottom(4);
    lw.setMarginStart(8);
    row.setHeader(lw);
}

fn onPaletteSearchChanged(search: *gtk.SearchEntry, palette: *Palette) callconv(.c) void {
    const text = std.mem.span(search.as(gtk.Editable).getText());
    const n = @min(text.len, palette.query.len);
    @memcpy(palette.query[0..n], text[0..n]);
    palette.query_len = n;
    palette.list.invalidateFilter();
    palette.list.invalidateHeaders();
    // A highlighted row the search hid no longer counts.
    if (palette.list.getSelectedRow()) |row| if (row.as(gtk.Widget).getChildVisible() == 0) palette.list.unselectAll();
}

/// Up and Down in the search field move the highlight over the rows showing.
/// With none highlighted, Down starts at the first and Up at the last.
fn onPaletteSearchKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, palette: *Palette) callconv(.c) c_int {
    const down = switch (keyval) {
        gdk.KEY_Down, gdk.KEY_KP_Down => true,
        gdk.KEY_Up, gdk.KEY_KP_Up => false,
        else => return 0,
    };
    var shown: std.ArrayListUnmanaged(*gtk.ListBoxRow) = .empty;
    defer shown.deinit(palette.a.alloc);
    var i: c_int = 0;
    while (palette.list.getRowAtIndex(i)) |row| : (i += 1) {
        if (row.as(gtk.Widget).getChildVisible() != 0) shown.append(palette.a.alloc, row) catch return 1;
    }
    if (shown.items.len == 0) return 1;
    const last = shown.items.len - 1;
    const selected = palette.list.getSelectedRow();
    const at: ?usize = for (shown.items, 0..) |row, k| {
        if (selected == row) break k;
    } else null;
    const next = if (at) |k| (if (down) @min(k + 1, last) else k -| 1) else if (down) 0 else last;
    const row = shown.items[next];
    palette.list.selectRow(row);
    if (palette.scroller.getChild()) |child| if (gobject.ext.cast(gtk.Viewport, child)) |viewport| viewport.scrollTo(row.as(gtk.Widget), null);
    return 1;
}

fn onPaletteSearchActivate(_: *gtk.SearchEntry, palette: *Palette) callconv(.c) void {
    const a = palette.a;
    // The row the arrows highlighted, whatever it is: you picked it.
    if (palette.list.getSelectedRow()) |row| if (row.as(gtk.Widget).getChildVisible() != 0) {
        const item = paletteItem(a, row.getIndex()) orelse return;
        _ = palette.dialog.as(adw.Dialog).close();
        return runPaletteItem(a, item);
    };
    // Otherwise the first action showing, but a script only by its whole
    // name (`core/palette.zig`).
    var rows: std.ArrayListUnmanaged(palette_rules.Row) = .empty;
    defer rows.deinit(a.alloc);
    var i: c_int = 0;
    while (paletteItem(a, i)) |item| : (i += 1) {
        // Like a script, the handoff goes only by its whole name: Enter on
        // an empty search must never clear the agent's conversation.
        rows.append(a.alloc, .{ .label = item.label(), .script = item != .action }) catch return;
    }
    const pick = palette_rules.enterPick(palette.query[0..palette.query_len], rows.items) orelse return;
    const item = paletteItem(a, @intCast(pick)) orelse return;
    _ = palette.dialog.as(adw.Dialog).close();
    runPaletteItem(a, item);
}

fn onPaletteStopSearch(_: *gtk.SearchEntry, palette: *Palette) callconv(.c) void {
    _ = palette.dialog.as(adw.Dialog).close();
}

fn onPaletteRowActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, palette: *Palette) callconv(.c) void {
    const a = palette.a;
    const item = paletteItem(a, row.getIndex()) orelse return;
    _ = palette.dialog.as(adw.Dialog).close();
    runPaletteItem(a, item);
}

/// A script's Save button: save it, then refill the rows, where it now
/// shows among your actions.
fn onPaletteSave(button: *gtk.Button, palette: *Palette) callconv(.c) void {
    const a = palette.a;
    const row_w = button.as(gtk.Widget).getAncestor(gtk.ListBoxRow.getGObjectType()) orelse return;
    const row: *gtk.ListBoxRow = @ptrCast(@alignCast(row_w));
    const script = switch (paletteItem(a, row.getIndex()) orelse return) {
        .script => |script| script,
        .action, .handoff => return,
    };
    var buf: [512]u8 = undefined;
    if (saveSuggestion(a, script, &buf)) |why| {
        const why_z = a.alloc.dupeSentinel(u8, why, 0) catch return;
        defer a.alloc.free(why_z);
        const d = adw.AlertDialog.new("Couldn't Save the Action", why_z);
        d.addResponse("close", "Close");
        d.setDefaultResponse("close");
        d.setCloseResponse("close");
        d.choose(palette.dialog.as(gtk.Widget), null, null, null);
        return;
    }
    fillPalette(palette);
    _ = palette.search.as(gtk.Widget).grabFocus();
}

fn onPaletteClosed(_: *adw.Dialog, palette: *Palette) callconv(.c) void {
    palette.a.alloc.destroy(palette);
}

/// Present the Settings dialog (Ctrl+, / gear button): an `adw.PreferencesDialog`
/// with instant-apply rows for the Roost-level settings. Each row writes its
/// value back into `app_ctx.config` and persists via `Config.save` the moment it
/// changes — no Save/Cancel button (the libadwaita convention). Initial values
/// are set BEFORE connecting the change signals so seeding the rows doesn't
/// trigger a spurious save.
fn presentSettings(a: *AppContext) void {
    const dialog = adw.PreferencesDialog.new();
    dialog.as(adw.Dialog).setTitle("Settings");
    const page = adw.PreferencesPage.new();

    // Panes group.
    const panes_group = adw.PreferencesGroup.new();
    panes_group.setTitle("Panes");

    // Focus-follows-mouse. Shares state with Ctrl+Shift+M and the header-bar
    // toggle button (via the `win.toggle-follow-mouse` stateful action).
    const ffm = adw.SwitchRow.new();
    ffm.as(adw.PreferencesRow).setTitle("Focus follows mouse");
    ffm.as(adw.ActionRow).setSubtitle("Focus a pane when the pointer enters it");
    ffm.setActive(@intFromBool(tree.followMouseEnabled()));
    _ = gobject.Object.signals.notify.connect(ffm, *AppContext, onFfmToggled, a, .{ .detail = "active" });
    panes_group.add(ffm.as(gtk.Widget));

    // Show-pane-titles toggle. Applies live across every open pane.
    const titles = adw.SwitchRow.new();
    titles.as(adw.PreferencesRow).setTitle("Show pane titles");
    titles.as(adw.ActionRow).setSubtitle("Display the role label above each pane");
    titles.setActive(@intFromBool(tree.paneTitlesShown()));
    _ = gobject.Object.signals.notify.connect(titles, *AppContext, onPaneTitlesToggled, a, .{ .detail = "active" });
    panes_group.add(titles.as(gtk.Widget));

    const group = adw.PreferencesGroup.new();
    group.setTitle("Agent");
    group.setDescription("Applies to panes opened afterward; $ROOST_AGENT overrides at launch");

    // Agent command. EntryRow emits `apply` on a deliberate edit (Enter / apply
    // button). Takes effect for panes spawned afterward (reopen / new window /
    // reload); $ROOST_AGENT still overrides it at launch.
    const agent_row = adw.EntryRow.new();
    agent_row.as(adw.PreferencesRow).setTitle("Command");
    // Show the apply (✓) affordance so Enter / the button emits `apply` (without
    // this, Enter emits `entry-activated` instead and the value never saves).
    agent_row.setShowApplyButton(1);
    var abuf: [256]u8 = undefined;
    const agent_z = std.fmt.bufPrintSentinel(&abuf, "{s}", .{a.config.agent}, 0) catch "claude";
    agent_row.as(gtk.Editable).setText(agent_z);
    _ = adw.EntryRow.signals.apply.connect(agent_row, *AppContext, onAgentApplied, a, .{});
    group.add(agent_row.as(gtk.Widget));

    // Audio notifications toggle.
    const audio = adw.SwitchRow.new();
    audio.as(adw.PreferencesRow).setTitle("Audio notifications");
    audio.as(adw.ActionRow).setSubtitle("Play a sound on agent events");
    audio.setActive(@intFromBool(a.config.audio_notifications));
    _ = gobject.Object.signals.notify.connect(audio, *AppContext, onAudioToggled, a, .{ .detail = "active" });
    group.add(audio.as(gtk.Widget));

    const scratch_group = adw.PreferencesGroup.new();
    scratch_group.setTitle("Scratchpad");
    scratch_group.setDescription("Empty file path = per-project .roost/scratchpad.md; empty font fields = monospace default");

    // Autosave toggle.
    const autosave = adw.SwitchRow.new();
    autosave.as(adw.PreferencesRow).setTitle("Autosave");
    autosave.as(adw.ActionRow).setSubtitle("Save the scratchpad to a file as you type");
    autosave.setActive(@intFromBool(a.config.scratchpad_autosave));
    _ = gobject.Object.signals.notify.connect(autosave, *AppContext, onAutosaveToggled, a, .{ .detail = "active" });
    scratch_group.add(autosave.as(gtk.Widget));

    // Scratchpad file path. EntryRow emits `apply` when the user confirms (Enter
    // or the apply button), so we persist only on a deliberate edit.
    const path_row = adw.EntryRow.new();
    path_row.as(adw.PreferencesRow).setTitle("File");
    path_row.setShowApplyButton(1);
    var pbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&pbuf, "{s}", .{a.config.scratchpad_override orelse ""}, 0) catch "";
    path_row.as(gtk.Editable).setText(path_z);
    _ = adw.EntryRow.signals.apply.connect(path_row, *AppContext, onScratchpadPathApplied, a, .{});
    scratch_group.add(path_row.as(gtk.Widget));

    // Editor font family (CSS name; empty = monospace) and size (pt; empty =
    // default). Both apply live across open scratchpads via loadScratchFontCss.
    const font_row = adw.EntryRow.new();
    font_row.as(adw.PreferencesRow).setTitle("Font family");
    font_row.setShowApplyButton(1);
    var fbuf: [128]u8 = undefined;
    const font_z = std.fmt.bufPrintSentinel(&fbuf, "{s}", .{a.config.scratchpad_font_family orelse ""}, 0) catch "";
    font_row.as(gtk.Editable).setText(font_z);
    _ = adw.EntryRow.signals.apply.connect(font_row, *AppContext, onScratchFontFamilyApplied, a, .{});
    scratch_group.add(font_row.as(gtk.Widget));

    const size_row = adw.EntryRow.new();
    size_row.as(adw.PreferencesRow).setTitle("Font size (pt)");
    size_row.setShowApplyButton(1);
    var sbuf: [8]u8 = undefined;
    const size_z: [:0]const u8 = if (a.config.scratchpad_font_size) |sz|
        (std.fmt.bufPrintSentinel(&sbuf, "{d}", .{sz}, 0) catch "")
    else
        "";
    size_row.as(gtk.Editable).setText(size_z);
    _ = adw.EntryRow.signals.apply.connect(size_row, *AppContext, onScratchFontSizeApplied, a, .{});
    scratch_group.add(size_row.as(gtk.Widget));

    // Default-layout group: capture the CURRENT arrangement as the default that
    // new projects/worktrees (and "Reset layout", Ctrl+Shift+0) open with, or
    // clear it back to the built-in 2x2. Buttons activate the shared GActions.
    const layout_group = adw.PreferencesGroup.new();
    layout_group.setTitle("Default layout");
    layout_group.setDescription("The arrangement new projects open with (and that Reset layout restores)");

    const save_default = adw.ButtonRow.new();
    save_default.as(adw.PreferencesRow).setTitle("Save current layout as default");
    save_default.setStartIconName("document-save-symbolic");
    save_default.as(gtk.Widget).addCssClass("suggested-action");
    _ = adw.ButtonRow.signals.activated.connect(save_default, *AppContext, onSaveDefaultLayoutRow, a, .{});
    layout_group.add(save_default.as(gtk.Widget));

    const clear_default = adw.ButtonRow.new();
    clear_default.as(adw.PreferencesRow).setTitle("Reset default to built-in 2×2");
    clear_default.setStartIconName("edit-undo-symbolic");
    _ = adw.ButtonRow.signals.activated.connect(clear_default, *AppContext, onClearDefaultLayoutRow, a, .{});
    layout_group.add(clear_default.as(gtk.Widget));

    page.add(panes_group);
    page.add(group);
    page.add(buildHooksGroup(a));
    page.add(scratch_group);
    page.add(layout_group);
    dialog.add(page);
    // Track the open dialog so the layout-row handlers can toast back to it.
    a.settings_dialog = dialog;
    _ = adw.Dialog.signals.closed.connect(dialog.as(adw.Dialog), *AppContext, onSettingsClosed, a, .{});
    dialog.as(adw.Dialog).present(a.window.as(gtk.Widget));
}

fn onSettingsClosed(_: *adw.Dialog, a: *AppContext) callconv(.c) void {
    a.settings_dialog = null;
    a.hook_widgets = null;
}

/// Post a short toast to the open Settings dialog (no-op if it's closed).
fn settingsToast(a: *AppContext, title: [*:0]const u8) void {
    const dialog = a.settings_dialog orelse return;
    const toast = adw.Toast.new(title);
    toast.setTimeout(2);
    dialog.addToast(toast);
}

fn onSaveDefaultLayoutRow(_: *adw.ButtonRow, a: *AppContext) callconv(.c) void {
    const bytes = a.workspace.serialize(a.alloc) catch |err| {
        log.warn("could not serialize layout for default err={}", .{err});
        settingsToast(a, "Couldn't save default layout");
        return;
    };
    defer a.alloc.free(bytes);
    project.writeDefaultLayout(a.alloc, bytes);
    settingsToast(a, "Saved current layout as the default");
}

fn onClearDefaultLayoutRow(_: *adw.ButtonRow, a: *AppContext) callconv(.c) void {
    project.clearDefaultLayout(a.alloc);
    settingsToast(a, "Default reset to the built-in 2×2");
}

// --- Claude Code hooks (Settings) ----------------------------------------
// A missing hook fails silently: the badge just falls back to reading the
// screen. Settings shows each hook's state so that's visible, and offers to add
// the missing ones. The checking and file writing live in core/claude_hooks.zig.

/// The `roost-notify` this build ships, which added hooks run. build.sh records
/// where the clone lives in the generated `build_info.zig`.
const notify_script = build_info.repo_root ++ "/scripts/roost-notify";

const HookWidgets = struct {
    group: *adw.PreferencesGroup,
    rows: [claude_hooks.required.len]*adw.ActionRow,
    states: [claude_hooks.required.len]*gtk.Label,
    add_button: *gtk.Button,
};

/// What the hook files say, merged: the user's settings, then the project's.
const HookReport = struct {
    status: claude_hooks.Status = .{},
    /// Where missing hooks get added. Null without HOME or CLAUDE_CONFIG_DIR.
    user_path: ?[]const u8 = null,
    /// Why a settings file couldn't be read, shown in the group description.
    problem: ?[]const u8 = null,
    /// False when the user's file can't be read: adding would mean guessing.
    can_add: bool = true,
};

const HookState = enum { installed, not_running, missing, script_not_found };

/// Read every settings file Claude Code merges hooks from. Allocates in `arena`.
fn checkHooks(arena: std.mem.Allocator, project_path: []const u8) HookReport {
    var report: HookReport = .{};
    report.user_path = claude_hooks.userSettingsPath(arena) catch null;
    if (report.user_path) |path| {
        readHookFile(arena, &report, path, true);
    } else {
        report.can_add = false;
    }
    const project_files = claude_hooks.projectSettingsPaths(arena, project_path) catch return report;
    for (project_files) |path| readHookFile(arena, &report, path, false);

    if (report.can_add and report.status.missingCount() > 0) {
        std.Io.Dir.cwd().access(sys.io(), notify_script, .{}) catch {
            report.problem = std.fmt.allocPrint(arena, "Can't add hooks: {s} is missing", .{tildePath(arena, notify_script)}) catch null;
            report.can_add = false;
        };
    }
    return report;
}

fn readHookFile(arena: std.mem.Allocator, report: *HookReport, path: []const u8, is_user: bool) void {
    const shown = tildePath(arena, path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io(), path, arena, .limited(claude_hooks.max_settings_bytes)) catch |err| {
        if (err == error.FileNotFound) return;
        report.problem = std.fmt.allocPrint(arena, "Couldn't read {s} ({s})", .{ shown, @errorName(err) }) catch null;
        if (is_user) report.can_add = false;
        return;
    };
    const status = claude_hooks.check(arena, bytes) catch {
        report.problem = std.fmt.allocPrint(arena, "{s} isn't valid JSON", .{shown}) catch null;
        if (is_user) report.can_add = false;
        return;
    };
    report.status.merge(status);
}

/// A found hook whose script path is absolute but gone (say, the clone moved)
/// counts as broken. Paths Roost can't resolve are given the benefit of the doubt.
fn hookState(arena: std.mem.Allocator, script: ?[]const u8) HookState {
    const path = script orelse return .missing;
    const home = sys.getenv("HOME") orelse "";
    const expanded = for ([_][]const u8{ "~/", "$HOME/", "${HOME}/" }) |prefix| {
        if (std.mem.startsWith(u8, path, prefix) and home.len > 0) {
            break std.fs.path.join(arena, &.{ home, path[prefix.len..] }) catch return .installed;
        }
    } else path;
    if (!std.fs.path.isAbsolute(expanded)) return .installed;
    std.Io.Dir.cwd().access(sys.io(), expanded, .{}) catch return .script_not_found;
    return .installed;
}

/// The screen just showed Claude finish a turn that no hook reported. Hooks
/// are optional, so that only matters when they're installed: then they aren't
/// reaching Roost, because the session started before they were added, or a
/// Claude Code update changed them. Waits for a second turn, so a flicker on
/// screen while Claude starts can't set it off.
fn checkUnhookedTurn(a: *AppContext) void {
    const server = a.server orelse return;
    if (server.warned_hooks) return;
    a.unhooked_turns +|= 1;
    if (a.unhooked_turns < 2) return;

    var arena_state: std.heap.ArenaAllocator = .init(a.alloc);
    defer arena_state.deinit();
    const report = checkHooks(arena_state.allocator(), a.current.path);
    if (report.status.scripts[claude_hooks.indexOf("Stop")] == null) return;
    server.warnHooks(
        "Claude Code hooks aren't reaching Roost",
        "Claude finished a turn, but no hook reported it. Sessions started before the hooks were added need a restart. See Settings → Claude Code hooks.",
    );
}

/// `path` with the home directory shown as `~`, for display.
fn tildePath(arena: std.mem.Allocator, path: []const u8) []const u8 {
    const home = sys.getenv("HOME") orelse return path;
    if (home.len == 0 or !std.mem.startsWith(u8, path, home) or
        (path.len > home.len and path[home.len] != '/')) return path;
    return std.mem.concat(arena, u8, &.{ "~", path[home.len..] }) catch path;
}

fn buildHooksGroup(a: *AppContext) *adw.PreferencesGroup {
    const group = adw.PreferencesGroup.new();
    group.setTitle("Claude Code hooks");

    const add_button = gtk.Button.newWithLabel("Add Missing Hooks…");
    add_button.as(gtk.Widget).setValign(.center);
    add_button.as(gtk.Widget).addCssClass("suggested-action");
    _ = gtk.Button.signals.clicked.connect(add_button, *AppContext, onAddHooksClicked, a, .{});
    group.setHeaderSuffix(add_button.as(gtk.Widget));

    var w: HookWidgets = .{ .group = group, .rows = undefined, .states = undefined, .add_button = add_button };
    var buf: [64]u8 = undefined;
    for (claude_hooks.required, &w.rows, &w.states) |hook, *row, *label| {
        row.* = adw.ActionRow.new();
        const title = std.fmt.bufPrintSentinel(&buf, "{s}", .{hook.event}, 0) catch "";
        row.*.as(adw.PreferencesRow).setTitle(title);
        label.* = gtk.Label.new(null);
        row.*.addSuffix(label.*.as(gtk.Widget));
        group.add(row.*.as(gtk.Widget));
    }
    a.hook_widgets = w;
    refreshHooksGroup(a);
    return group;
}

/// Re-read the settings files and update the rows. No-op once Settings closed.
fn refreshHooksGroup(a: *AppContext) void {
    const w = a.hook_widgets orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(a.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = checkHooks(arena, a.current.path);
    const liveness: claude_hooks.Liveness = if (a.server) |server| server.liveness else .{};
    const quiet = liveness.silent();

    var any_broken = false;
    for (claude_hooks.required, report.status.scripts, liveness.runs, w.rows, w.states, 0..) |hook, script, runs, row, label, i| {
        var hook_state = hookState(arena, script);
        if (hook_state == .installed and quiet == i) hook_state = .not_running;
        any_broken = any_broken or hook_state == .script_not_found;
        const subtitle = switch (hook_state) {
            .installed => switch (runs) {
                0 => std.fmt.allocPrintSentinel(arena, "{s}. Hasn't run in this window yet.", .{hook.purpose}, 0),
                1 => std.fmt.allocPrintSentinel(arena, "{s}. Ran once in this window.", .{hook.purpose}, 0),
                else => std.fmt.allocPrintSentinel(arena, "{s}. Ran {d} times in this window.", .{ hook.purpose, runs }, 0),
            },
            .not_running => arena.dupeSentinel(u8, "Installed, but hasn't run while the other hooks have. A Claude Code update may have changed it.", 0),
            .missing => arena.dupeSentinel(u8, hook.purpose, 0),
            .script_not_found => std.fmt.allocPrintSentinel(arena, "roost-notify not found: {s}", .{script.?}, 0),
        } catch continue;
        row.setSubtitle(subtitle);

        const lw = label.as(gtk.Widget);
        for ([_][*:0]const u8{ "success", "warning", "error" }) |class| lw.removeCssClass(class);
        switch (hook_state) {
            .installed => {
                label.setLabel("Installed");
                lw.addCssClass("success");
            },
            .not_running => {
                label.setLabel("Not running");
                lw.addCssClass("error");
            },
            .missing => {
                label.setLabel("Missing");
                lw.addCssClass("warning");
            },
            .script_not_found => {
                label.setLabel("Broken");
                lw.addCssClass("error");
            },
        }
    }

    const description: [:0]const u8 = if (report.problem) |p|
        arena.dupeSentinel(u8, p, 0) catch ""
    else if (any_broken)
        std.fmt.allocPrintSentinel(arena, "A hook runs a roost-notify that doesn't exist, maybe from a moved clone. Fix its path in {s}.", .{tildePath(arena, report.user_path orelse "settings.json")}, 0) catch ""
    else
        "How Roost knows what the agent is doing. Without them, it reads the screen.";
    w.group.setDescription(description);
    w.add_button.as(gtk.Widget).setVisible(@intFromBool(report.can_add and report.status.missingCount() > 0));
}

/// Ask before touching the user's Claude Code settings.
fn onAddHooksClicked(_: *gtk.Button, a: *AppContext) callconv(.c) void {
    var arena_state: std.heap.ArenaAllocator = .init(a.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = checkHooks(arena, a.current.path);
    const user_path = report.user_path orelse return;
    if (!report.can_add) return;

    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    for (claude_hooks.required, report.status.scripts) |hook, script| {
        if (script == null) names.append(arena, hook.event) catch return;
    }
    if (names.items.len == 0) return refreshHooksGroup(a);

    const last = names.pop().?;
    const listed = if (names.items.len == 0)
        last
    else
        std.mem.concat(arena, u8, &.{ std.mem.join(arena, ", ", names.items) catch return, " and ", last }) catch return;
    const body = std.fmt.allocPrintSentinel(arena,
        \\Roost will add the {s} {s} to {s}. {s} {s}. Your current file is kept as {s}.roost-backup.
        \\
        \\Claude Code sessions that are already running need a restart to use them.
    , .{
        listed,
        if (names.items.len == 0) "hook" else "hooks",
        tildePath(arena, user_path),
        if (names.items.len == 0) "It runs" else "Each runs",
        tildePath(arena, notify_script),
        std.fs.path.basename(user_path),
    }, 0) catch return;

    const heading: [*:0]const u8 = if (names.items.len == 0) "Add a Claude Code hook?" else "Add Claude Code hooks?";
    const dialog = adw.AlertDialog.new(heading, body);
    dialog.addResponse("cancel", "Cancel");
    dialog.addResponse("add", "Add Hooks");
    dialog.setResponseAppearance("add", .suggested);
    dialog.setDefaultResponse("add");
    dialog.setCloseResponse("cancel");
    const parent = if (a.settings_dialog) |d| d.as(gtk.Widget) else a.window.as(gtk.Widget);
    dialog.choose(parent, null, onAddHooksResponse, a);
}

/// `gio.AsyncReadyCallback` for `onAddHooksClicked`. Re-checks the files rather
/// than trusting what was shown, in case Claude Code changed them meanwhile.
fn onAddHooksResponse(source: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const a: *AppContext = @ptrCast(@alignCast(data orelse return));
    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    if (std.mem.orderZ(u8, "add", dialog.chooseFinish(res)) != .eq) return;

    var arena_state: std.heap.ArenaAllocator = .init(a.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = checkHooks(arena, a.current.path);
    const user_path = report.user_path orelse return;
    if (!report.can_add) return refreshHooksGroup(a);

    var missing: std.ArrayListUnmanaged(claude_hooks.Hook) = .empty;
    for (claude_hooks.required, report.status.scripts) |hook, script| {
        if (script == null) missing.append(arena, hook) catch return;
    }
    if (missing.items.len > 0) {
        claude_hooks.install(a.alloc, user_path, missing.items, notify_script) catch |err| {
            log.warn("could not add Claude Code hooks to {s} err={}", .{ user_path, err });
            settingsToast(a, "Couldn't update Claude Code settings");
            return refreshHooksGroup(a);
        };
        log.info("added {d} Claude Code hook(s) to {s}", .{ missing.items.len, user_path });
        settingsToast(a, if (missing.items.len == 1) "Added 1 hook" else "Added the missing hooks");
    }
    refreshHooksGroup(a);
}

fn onShowSettings(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    presentSettings(a);
}

fn onAudioToggled(row: *adw.SwitchRow, _: *gobject.ParamSpec, a: *AppContext) callconv(.c) void {
    a.config.audio_notifications = row.getActive() != 0;
    a.config.save();
}

fn onAutosaveToggled(row: *adw.SwitchRow, _: *gobject.ParamSpec, a: *AppContext) callconv(.c) void {
    a.config.scratchpad_autosave = row.getActive() != 0;
    a.config.save();
}

fn onScratchpadPathApplied(row: *adw.EntryRow, a: *AppContext) callconv(.c) void {
    const text = row.as(gtk.Editable).getText();
    a.config.setScratchpadPath(std.mem.span(text));
    a.config.save();
}

fn onScratchFontFamilyApplied(row: *adw.EntryRow, a: *AppContext) callconv(.c) void {
    const text = row.as(gtk.Editable).getText();
    a.config.setScratchFontFamily(std.mem.span(text));
    a.config.save();
    loadScratchFontCss(a); // live-apply to open scratchpads
}

fn onScratchFontSizeApplied(row: *adw.EntryRow, a: *AppContext) callconv(.c) void {
    const text = row.as(gtk.Editable).getText();
    a.config.setScratchFontSize(std.mem.span(text));
    a.config.save();
    loadScratchFontCss(a);
}

fn onAgentApplied(row: *adw.EntryRow, a: *AppContext) callconv(.c) void {
    const text = row.as(gtk.Editable).getText();
    a.config.setAgent(std.mem.span(text));
    a.config.save();
}

fn onFfmToggled(row: *adw.SwitchRow, _: *gobject.ParamSpec, a: *AppContext) callconv(.c) void {
    const on = row.getActive() != 0;
    tree.setFollowMouse(on);
    a.config.focus_follows_mouse = on;
    a.config.save();
    // Keep the Ctrl+Shift+M accelerator + header-bar toggle button in sync by
    // updating the shared stateful action's state (does not re-fire its handler).
    if (a.window.as(gio.ActionMap).lookupAction("toggle-follow-mouse")) |act| {
        if (gobject.ext.cast(gio.SimpleAction, act)) |sa| {
            sa.setState(glib.Variant.newBoolean(@intFromBool(on)));
        }
    }
}

fn onPaneTitlesToggled(row: *adw.SwitchRow, _: *gobject.ParamSpec, a: *AppContext) callconv(.c) void {
    const on = row.getActive() != 0;
    tree.setShowPaneTitles(on);
    a.workspace.applyTitleVisibility(); // live across every open pane
    a.config.show_pane_titles = on;
    a.config.save();
}

fn onToggleFollowMouse(action: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    const on = tree.toggleFollowMouse();
    // Reflect the new state so the header-bar toggle button updates with us.
    action.setState(glib.Variant.newBoolean(@intFromBool(on)));
    // Persist so the preference sticks across launches (it now lives in config).
    a.config.focus_follows_mouse = on;
    a.config.save();
    log.info("focus-follows-mouse {s}", .{if (on) "on" else "off"});
}

/// Show a simple modal error alert with a single OK button. Best-effort: a
/// non-NUL-terminated `body` (e.g. trimmed git stderr) is copied to a stack
/// buffer; overlong messages fall back to a short notice.
fn errorAlert(window: *gtk.ApplicationWindow, heading: [*:0]const u8, body: []const u8) void {
    var buf: [1024]u8 = undefined;
    const body_z: [:0]const u8 = std.fmt.bufPrintSentinel(&buf, "{s}", .{body}, 0) catch "(error message too long)";
    const dialog = adw.AlertDialog.new(heading, body_z);
    dialog.addResponse("ok", "OK");
    dialog.setDefaultResponse("ok");
    dialog.setCloseResponse("ok");
    dialog.choose(window.as(gtk.Widget), null, null, null);
}

// --- Project / worktree chooser (Phase 3d) --------------------------------

/// `app.present-chooser` (Ctrl+O, and the action a remote desktop launch
/// forwards): open the chooser over the current window.
fn onPresentChooser(_: *gio.SimpleAction, _: ?*glib.Variant, a: *AppContext) callconv(.c) void {
    presentChooser(a);
}

/// State threaded through the chooser dialog. `paths` (each sentinel-terminated)
/// and this struct are freed when the dialog closes (in `onChooserResponse`).
const ChooserState = struct {
    app_ctx: *AppContext,
    paths: [][:0]u8,
    dialog: *adw.AlertDialog,
    /// The row list, so the "Switch This Window" response can read the selection.
    list_box: *gtk.ListBox,
    /// Wall-clock ms when the dialog was presented; used to ignore the phantom
    /// row activation that fires as the dialog opens under the pointer.
    shown_ms: i64 = 0,
};

/// Open `path` in a brand-new, independent roost window: spawn a DETACHED child
/// process (its own session via `setsid`, stdio to /dev/null, and
/// `--gtk-single-instance=false` so it gets its own window instead of forwarding
/// to us). No controlling terminal is attached, so nothing is left "stray".
/// `ROOST_PROJECT` carries the target dir; the desktop-launch marker is dropped
/// so the child resolves the project from that env, not recents.
fn openProjectNewWindow(a: *AppContext, path: []const u8) void {
    const alloc = a.alloc;
    const exe = std.process.executablePathAlloc(sys.io(), alloc) catch |err| {
        log.warn("cannot resolve own exe path err={}", .{err});
        return;
    };
    defer alloc.free(exe);

    var env = sys.envMap(alloc) catch return;
    defer env.deinit();
    env.put("ROOST_PROJECT", path) catch return;
    _ = env.swapRemove("GIO_LAUNCHED_DESKTOP_FILE_PID");

    // sh backgrounds a setsid'd child and exits immediately, so the new window
    // reparents to init (fully detached) and we never block or leave a zombie.
    _ = sys.spawnAndWait(&.{
        "/bin/sh", "-c",
        "setsid \"$1\" --gtk-single-instance=false </dev/null >/dev/null 2>&1 &",
        "sh",      exe,
    }, null, &env) catch |err| {
        log.warn("could not spawn new roost window err={}", .{err});
        return;
    };
    log.info("opened new window for {s}", .{path});
}

/// Build + present the project/worktree chooser: a scrollable list of recent
/// projects + the current repo's worktrees (activate a row to switch the current
/// window into it), plus "Open Folder…" and "New Branch + Worktree…" actions.
/// Doubles as the launcher "already-running" prompt and the in-window switcher.
fn presentChooser(a: *AppContext) void {
    const alloc = a.alloc;
    const cur = a.current.path; // "" when no project is open

    // Gather candidate paths (recents first, then this repo's worktrees),
    // skipping the current project and de-duping. Owned, sentinel-terminated.
    var paths: std.ArrayListUnmanaged([:0]u8) = .empty;
    var moved = false;
    defer if (!moved) {
        for (paths.items) |p| alloc.free(p);
        paths.deinit(alloc);
    };

    if (project.readRecents(alloc)) |recents| {
        defer {
            for (recents) |r| alloc.free(r);
            alloc.free(recents);
        }
        for (recents) |r| {
            if (cur.len > 0 and std.mem.eql(u8, r, cur)) continue;
            if (pathListContains(paths.items, r)) continue;
            const dup = alloc.dupeSentinel(u8, r, 0) catch return;
            paths.append(alloc, dup) catch {
                alloc.free(dup);
                return;
            };
        }
    } else |_| {}

    if (cur.len > 0 and commandOnPath("git")) {
        if (git.repoRoot(alloc, cur)) |root| {
            defer alloc.free(root);
            if (git.worktreeList(alloc, root)) |wts| {
                defer {
                    for (wts) |w| alloc.free(w);
                    alloc.free(wts);
                }
                for (wts) |w| {
                    if (cur.len > 0 and std.mem.eql(u8, w, cur)) continue;
                    if (pathListContains(paths.items, w)) continue;
                    const dup = alloc.dupeSentinel(u8, w, 0) catch return;
                    paths.append(alloc, dup) catch {
                        alloc.free(dup);
                        return;
                    };
                }
            }
        }
    }

    const cs = alloc.create(ChooserState) catch return;
    const owned = paths.toOwnedSlice(alloc) catch {
        alloc.destroy(cs);
        return;
    };
    moved = true; // `owned` now holds the paths; `paths` is empty

    // Build the UI: a scrolled ListBox of the candidate paths. AdwAlertDialog can
    // pop open under the pointer (focus-follows-mouse) and emit a phantom row
    // activation immediately; onChooserRow guards against that by time.
    const list_box = gtk.ListBox.new();
    list_box.setSelectionMode(.single);
    // Single-click SELECTS (so the "New Window" response can act on the
    // selection); double-click / Enter activates a row (-> switch THIS window).
    list_box.setActivateOnSingleClick(0);
    for (owned) |p| {
        const label = gtk.Label.new(p.ptr);
        label.setXalign(0.0);
        label.as(gtk.Widget).setMarginStart(8);
        label.as(gtk.Widget).setMarginEnd(8);
        label.as(gtk.Widget).setMarginTop(6);
        label.as(gtk.Widget).setMarginBottom(6);
        list_box.append(label.as(gtk.Widget));
    }

    const scroller = gtk.ScrolledWindow.new();
    scroller.setMinContentHeight(260);
    scroller.setPropagateNaturalHeight(1);
    // Pin the extra-child width so the dialog opens at our standard modal size
    // rather than shrinking to fit the short action labels.
    scroller.as(gtk.Widget).setSizeRequest(standard_modal_width, -1);
    scroller.setChild(list_box.as(gtk.Widget));

    const dialog = adw.AlertDialog.new(
        "Open Project",
        "Double-click or Enter opens in this window. Select a row, then New Window to open it separately.",
    );
    dialog.setExtraChild(scroller.as(gtk.Widget));
    dialog.addResponse("newwin", "New Window");
    dialog.addResponse("open", "Open Folder…");
    dialog.addResponse("new", "New Worktree…");
    // After `roost close --all`, or with panes kept running without their
    // window: bring them all back. Never the default.
    const closed = closedWindowCountExcept(alloc, cur);
    if (closed > 0) {
        var label_buf: [64]u8 = undefined;
        const label = std.fmt.bufPrintSentinel(&label_buf, "Reopen {d} Closed Window{s}", .{ closed, if (closed == 1) "" else "s" }, 0) catch "Reopen Closed Windows";
        dialog.addResponse("reopen", label);
    }
    dialog.addResponse("cancel", "Cancel");
    dialog.setCloseResponse("cancel");

    cs.* = .{ .app_ctx = a, .paths = owned, .dialog = dialog, .list_box = list_box, .shown_ms = sys.milliTimestamp() };

    _ = gtk.ListBox.signals.row_activated.connect(
        list_box,
        *ChooserState,
        onChooserRow,
        cs,
        .{},
    );
    dialog.choose(a.window.as(gtk.Widget), null, onChooserResponse, cs);

    // Focus the top (most-recent) project row so Enter opens it, rather than the
    // dialog landing on Cancel. Done after `choose` presents the dialog so the
    // row widget is realized and can take focus.
    if (owned.len > 0) {
        if (list_box.getRowAtIndex(0)) |row0| {
            list_box.selectRow(row0);
            _ = row0.as(gtk.Widget).grabFocus();
        }
    }
}

/// True if `needle` already appears in `haystack`.
fn pathListContains(haystack: []const [:0]u8, needle: []const u8) bool {
    for (haystack) |h| if (std.mem.eql(u8, h, needle)) return true;
    return false;
}

/// A chooser row was activated (double-click / Enter): switch THIS window to that
/// project, then close the dialog (the close fires `onChooserResponse`, which
/// frees the state). Opening in a NEW window is the explicit "New Window" response.
fn onChooserRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, st: *ChooserState) callconv(.c) void {
    const idx = row.getIndex();
    if (idx < 0) return;
    const i: usize = @intCast(idx);
    if (i >= st.paths.len) return;
    // Ignore the phantom activation that fires as the dialog opens under the
    // pointer; a deliberate activation always comes well after the open.
    if (sys.milliTimestamp() - st.shown_ms < 400) {
        log.debug("ignoring early (phantom) chooser row activation idx={d}", .{i});
        return;
    }
    // Default action: replace THIS window with the picked project (after a
    // confirm). `confirmSwitch` dups the path before we free the chooser state.
    confirmSwitch(st.app_ctx, st.paths[i]);
    _ = st.dialog.as(adw.Dialog).close();
}

/// `chooseFinish` callback for the chooser. Dispatches the footer actions
/// ("newwin"/"open"/"new"); row activations close with the close-response and were
/// already handled in `onChooserRow`. Always frees the chooser state.
fn onChooserResponse(
    source: ?*gobject.Object,
    res: *gio.AsyncResult,
    data: ?*anyopaque,
) callconv(.c) void {
    const st: *ChooserState = @ptrCast(@alignCast(data orelse return));
    const a = st.app_ctx;
    defer {
        for (st.paths) |p| a.alloc.free(p);
        a.alloc.free(st.paths);
        a.alloc.destroy(st);
    }

    const dialog = gobject.ext.cast(adw.AlertDialog, source orelse return) orelse return;
    const resp = dialog.chooseFinish(res);
    if (std.mem.orderZ(u8, "newwin", resp) == .eq) {
        // Open the currently-selected row's project in a NEW window.
        if (st.list_box.getSelectedRow()) |row| {
            const idx = row.getIndex();
            if (idx >= 0 and @as(usize, @intCast(idx)) < st.paths.len) {
                openProjectNewWindow(a, st.paths[@intCast(idx)]);
            }
        }
    } else if (std.mem.orderZ(u8, "open", resp) == .eq) {
        presentFolderPicker(a);
    } else if (std.mem.orderZ(u8, "new", resp) == .eq) {
        beginCreateWorktree(a, true);
    } else if (std.mem.orderZ(u8, "reopen", resp) == .eq) {
        runRoostCli(a.alloc, &.{"reopen"});
    }
}
