//! The pane tree's GTK side: the widgets that show the layout model in
//! `core/pane_tree.zig`.
//!
//! The model decides the layout: which panes exist, where they sit, which
//! one has focus, what lies in a direction, and how it's saved. This file
//! gives each node its widgets and keeps them in step:
//!
//!   Split -> a gtk.Paned holding its two children's widgets
//!   Leaf  -> a pane (a Ghostty `TerminalPane` or a `ScratchpadPane`) in a
//!            vertical box under a role header
//!
//! The window's child is a stable container box holding the root's widget.
//! Structural operations (split, add, close, swap) change the model and then
//! move the widgets to match, refing them across reparents the same way
//! Ghostty's own split_tree.zig does (see `detach` and `attach`).
//!
//! Only `terminal_pane.zig` (and, here, the scratchpad) name Ghostty's
//! `Surface`; this module talks to panes through the `TerminalPane`
//! abstraction and to GTK through the generated bindings.

const std = @import("std");
const sys = @import("core/sys.zig");
const Allocator = std.mem.Allocator;

const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const glib = @import("glib");

const terminal_pane = @import("terminal_pane.zig");
const TerminalPane = terminal_pane.TerminalPane;
pub const ScratchpadPane = @import("scratchpad_pane.zig").ScratchpadPane;
const Surface = @import("../apprt/gtk/class/surface.zig").Surface;
const detect = @import("core/agent_detect.zig");
const nvim = @import("core/nvim.zig");
const pane_tree = @import("core/pane_tree.zig");
const held_text = @import("core/held_text.zig");
const reload_wait = @import("core/reload_wait.zig");
const shell_run = @import("core/shell_run.zig");
const agent_msg = @import("core/agent_msg.zig");
const resume_cmd = @import("core/resume.zig");
const git_head = @import("core/git_head.zig");
const screen_history = @import("core/screen_history.zig");
const files_pane = @import("core/files_pane.zig");
const handoff = @import("core/handoff.zig");
const session_client = @import("session_client.zig");
const session_proto = @import("core/session_proto.zig");

const log = std.log.scoped(.roost_tree);

pub const Role = pane_tree.Role;
pub const AgentStatus = pane_tree.AgentStatus;
pub const Direction = pane_tree.Direction;
pub const Orientation = pane_tree.Orientation;
pub const SerLayout = pane_tree.SerLayout;
pub const dropSessions = pane_tree.dropSessions;
pub const savedSessions = pane_tree.savedSessions;
const NvimAddr = pane_tree.NvimAddr;

/// Re-export so `layout.zig` / `app.zig` can name the detected state without
/// each of them importing `core/agent_detect.zig` directly.
pub const DetectState = detect.State;

/// Source of `Leaf.id`. Process-wide rather than per-tree: the id goes out to the
/// pane's processes as `ROOST_PANE` and comes back over this process's one
/// `ROOST_SOCK`, so it must never repeat within the process. Main thread only.
var next_pane_id: u32 = 1;

/// Sessions for the Agent panes about to be built (see `resume_cmd.Queue`).
/// app.zig queues them before restoring the layout. Main thread only.
var resumes: resume_cmd.Queue = .{};

/// Queue sessions for the next Agent panes to spawn (see `resumes`).
pub fn queueResumes(list: []const u8) void {
    resumes.set(list);
}

pub fn clearResumes() void {
    resumes.clear();
}

/// The folder whose screen history the panes about to be built show (see
/// `core/screen_history.zig`). app.zig sets it before restoring a layout and
/// clears it after. Main thread only.
var history_buf: [std.fs.max_path_bytes]u8 = undefined;
var history_dir: ?[]const u8 = null;

/// Show the history saved in `dir` in the panes about to be built.
pub fn showHistoryFrom(dir: []const u8) void {
    if (dir.len > history_buf.len) return;
    @memcpy(history_buf[0..dir.len], dir);
    history_dir = history_buf[0..dir.len];
}

pub fn clearHistory() void {
    history_dir = null;
}

/// What the Files pane runs: yazi when it's on PATH, else null for the shell.
/// Set once at startup (`setFilesCommand`), like the Git pane's lazygit.
var files_cmd: ?[:0]const u8 = null;

pub fn setFilesCommand(cmd: ?[:0]const u8) void {
    files_cmd = cmd;
}

/// Focus-follows-mouse: when on, the pointer entering a pane focuses it (mini-
/// Hyprland feel). App-wide mode (not per-tree), so a module global; toggled at
/// runtime. Default on. Read by every leaf's motion controller (`onLeafEnter`).
var follow_mouse: bool = true;

/// Dwell before focus-follows-mouse steals focus, so a quick pass-through of a
/// pane on the way somewhere else doesn't grab it. Cancelled if the pointer
/// leaves before it elapses.
const follow_mouse_dwell_ms: c_uint = 150;

/// Flip focus-follows-mouse and return the new state (for the toggle action).
pub fn setFollowMouse(on: bool) void {
    follow_mouse = on;
}

pub fn toggleFollowMouse() bool {
    follow_mouse = !follow_mouse;
    return follow_mouse;
}

/// Current focus-follows-mouse state (to initialize UI that reflects it).
pub fn followMouseEnabled() bool {
    return follow_mouse;
}

/// Show the per-pane role title (the small header label above each pane). App-
/// wide (not per-tree), so a module global; the Settings switch toggles it live.
/// Default on. Read by `labeledBox` for a new pane's initial visibility and by
/// `Tree.applyTitleVisibility` to update existing panes.
var show_pane_titles: bool = true;

/// Set the show-pane-titles preference (applied to NEW panes via `labeledBox`;
/// call `Workspace.applyTitleVisibility` to update already-open panes).
pub fn setShowPaneTitles(on: bool) void {
    show_pane_titles = on;
}

/// Current show-pane-titles state (to initialize UI that reflects it).
pub fn paneTitlesShown() bool {
    return show_pane_titles;
}

/// A pane's content: either a Ghostty terminal or the scratchpad text view.
pub const Pane = union(enum) {
    terminal: TerminalPane,
    scratchpad: ScratchpadPane,

    fn widget(self: *Pane) *gtk.Widget {
        return switch (self.*) {
            .terminal => |*t| t.widget(),
            .scratchpad => |*s| s.widget(),
        };
    }

    fn focus(self: *Pane) void {
        switch (self.*) {
            .terminal => |*t| t.focus(),
            .scratchpad => |*s| s.focus(),
        }
    }

    fn destroy(self: *Pane) void {
        switch (self.*) {
            .terminal => |*t| t.destroy(),
            // Flush any pending autosave + free the pane's path. GTK frees the
            // widget tree itself when it is unparented and unreffed.
            .scratchpad => |*s| s.destroy(),
        }
    }
};

/// Persistence config for scratchpad panes, threaded from the caller. `path` is
/// borrowed at construction; the Tree dupes it into owned storage (panes can be
/// added after init, so it must outlive the call).
pub const ScratchCfg = struct {
    path: ?[]const u8 = null,
    autosave: bool = true,
};

/// What the window keeps for each pane, beside the model's own fields.
pub const LeafView = struct {
    pane: Pane,
    /// The vertical box holding [header label, pane content]. This is the
    /// widget parented into the tree (so it can be reparented as a unit).
    box: *gtk.Box,
    /// The header `gtk.Label` (the box's first child). Stored so we can update
    /// it in place for the Agent-pane status badge without re-walking widgets.
    label: *gtk.Label,
    /// Pending focus-follows-mouse dwell timer (glib source id, 0 = none). Set on
    /// pointer-enter, cleared on leave/fire; removed at teardown so the one-shot
    /// can't fire on a freed node. See `attachFollowMouse`.
    dwell_source: c_uint = 0,
};

/// What the window keeps for each split: the paned that shows it.
pub const SplitView = struct {
    paned: *gtk.Paned,
};

pub const Panes = pane_tree.PaneTree(LeafView, SplitView);
pub const Node = Panes.Node;
pub const Leaf = Panes.Leaf;
pub const Split = Panes.Split;
const Slot = Panes.Slot;

/// The GTK widget for a node (the header box for a leaf, the paned for a
/// split). This is what gets parented into the containing paned or container.
fn widgetOf(node: *Node) *gtk.Widget {
    return switch (node.*) {
        .leaf => |*l| l.view.box.as(gtk.Widget),
        .split => |*s| s.view.paned.as(gtk.Widget),
    };
}

fn gtkOrientation(o: Orientation) gtk.Orientation {
    return switch (o) {
        .horizontal => .horizontal,
        .vertical => .vertical,
    };
}

/// A new Neovim address for Editor pane `id`, or an empty one when the editor
/// isn't Neovim or the path won't fit.
fn nvimAddrFor(id: u32, server: ?*const [16]u8) NvimAddr {
    var buf: [108]u8 = undefined;
    // In the session server, an address fixed for the session, so the next
    // window still reaches the Neovim it keeps running.
    if (server) |k| {
        if (!nvim.isNeovim(editorCommand())) return .{};
        var long: [256]u8 = undefined;
        return .of(session_client.nvimAddress(&long, k, id) orelse return .{});
    }
    const pid = std.os.linux.getpid();
    const addr = nvim.paneAddress(&buf, editorCommand(), sys.getenv("XDG_RUNTIME_DIR"), pid, id, sys.randomU32()) orelse return .{};
    return .of(addr);
}

/// Whether `path` is a folder that exists.
fn isDir(path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(sys.io(), path, .{}) catch return false;
    d.close(sys.io());
    return true;
}

/// The editor the Editor pane runs, from this process's environment.
pub fn editorCommand() []const u8 {
    return nvim.editorFrom(sys.getenv("EDITOR"), sys.getenv("VISUAL"));
}

/// Parse a saved layout, or null when it's unreadable (the caller falls back
/// to the default layout).
pub fn parseSer(arena: Allocator, bytes: []const u8) ?*SerLayout {
    return pane_tree.parse(arena, bytes) catch |err| {
        log.warn("layout unreadable err={}", .{err});
        return null;
    };
}

// --- The Tree -------------------------------------------------------------

pub const Tree = struct {
    alloc: Allocator,
    /// The layout model: the nodes, how they nest, and which pane has focus.
    panes: Panes,
    /// A stable single-child container (a vertical gtk.Box) that ALWAYS holds
    /// exactly the current root node's widget. The window's child is set to
    /// this container ONCE; root-level structural changes (split/collapse at
    /// the top) just swap the container's child, so we never reparent a
    /// widget directly off the GtkWindow (which has special child semantics).
    container: *gtk.Box,
    /// The widget to set as the window's child: an overlay whose main child
    /// is `container`, with the pop-ups and their backdrop on top of it.
    root_widget: *gtk.Widget,
    /// Holds the layout and, over it, the backdrop and every pop-up's box. A
    /// hidden pop-up stays here, invisible, so its terminal isn't torn down
    /// and set up again each time it shows.
    overlay: *gtk.Overlay,
    /// Dims the layout while a pop-up shows, and takes its clicks: a click
    /// there hides the pop-up, and the pointer can't focus a pane under it.
    backdrop: *gtk.Widget,
    /// The widget currently appended into `container` (the current root node's
    /// widget). Tracked so `setRootWidget` can `remove` it before appending
    /// the next.
    cur_root_widget: *gtk.Widget = undefined,
    /// Whether `container` currently holds a root widget.
    has_root: bool = false,

    /// The leaf currently carrying the `.roost-active` CSS highlight (the
    /// active-pane indicator). Tracked so we can clear it from the old leaf when
    /// focus moves. Null until the first highlight is applied. May briefly point
    /// at a leaf that is mid-teardown only between detach and node-free, which we
    /// never dereference (we only `removeCssClass`, guarded by a leaf check).
    highlighted: ?*Node = null,

    /// Command the Git role runs (lazygit or null=shell). Editor uses $EDITOR.
    git_cmd: ?[:0]const u8,
    /// Command the Agent role runs (e.g. `claude`, or null=shell fallback).
    agent_cmd: ?[:0]const u8,
    /// Working directory new terminal panes start in (null inherits default).
    cwd: ?[:0]const u8,
    /// Persistence file for scratchpad panes (OWNED; freed on deinit). null
    /// disables load/save. Each scratchpad pane dupes this for its own use.
    scratch_path: ?[]u8 = null,
    /// Whether scratchpad panes autosave on edit.
    scratch_autosave: bool = true,

    /// Connected per-surface close-request handler, re-applied to every new
    /// terminal pane so a child process exiting never closes the window.
    close_cb: ?*const fn (*Surface, ?*anyopaque) callconv(.c) void = null,
    close_data: ?*anyopaque = null,
    /// True while WE are tearing down panes (close/deinit). Our own
    /// `pane.destroy()` calls `surface.close()`, which re-emits the surface
    /// `close-request` signal; the handler checks this flag and ignores those
    /// self-inflicted requests so it only acts on a genuine child-exit / user
    /// close (which is how `closeSurface` auto-closes an exited pane).
    tearing_down: bool = false,
    /// Texts that were waiting for an agent when its pane closed, not yet
    /// reported (see `takeHeldDropped`).
    held_dropped: usize = 0,
    /// True while the panes a project opens with are being built: their
    /// Agent panes offer a saved handoff in their question. A pane added
    /// later doesn't.
    building: bool = false,
    /// The next Agent pane starts from its folder's handoff without asking
    /// (Start Fresh from Handoff with no agent running there).
    next_from_handoff: bool = false,
    /// How many leaves were built so far while `building`: the next one's
    /// place in tree order, which names its screen history file.
    built: usize = 0,
    /// The session server this tree's Agent panes run in, taken from the
    /// window's when the first Agent pane is made. Kept here because a
    /// project switch claims the new project's server while the old tree
    /// still has panes to end in the old one.
    server: ?[16]u8 = null,

    /// Build the DEFAULT layout (first run / no saved state): see
    /// `Panes.buildDefault`. Focus starts on the Agent pane.
    pub fn initDefault(alloc: Allocator, git_cmd: ?[:0]const u8, agent_cmd: ?[:0]const u8, cwd: ?[:0]const u8, scratch: ScratchCfg) Allocator.Error!Tree {
        var self = newEmpty(alloc, git_cmd, agent_cmd, cwd, scratch);
        errdefer self.freeScratchPath();
        const root = Panes.buildDefault(Factory{ .t = &self }) catch |err| switch (err) {
            // The default layout names only real roles and orientations.
            error.Invalid => unreachable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        self.show(root);
        return self;
    }

    /// Build a tree from a parsed layout. Spawns each leaf's role in `cwd`,
    /// and brings back the pop-ups whose programs still run in the session
    /// server. Returns error.Invalid for a structurally broken description
    /// (the caller falls back to the default).
    pub fn initFromSer(
        alloc: Allocator,
        ser: *const SerLayout,
        git_cmd: ?[:0]const u8,
        agent_cmd: ?[:0]const u8,
        cwd: ?[:0]const u8,
        scratch: ScratchCfg,
    ) pane_tree.BuildError!Tree {
        var self = newEmpty(alloc, git_cmd, agent_cmd, cwd, scratch);
        errdefer self.freeScratchPath();
        // Panes that keep their ids (session server) take them back; new
        // ones are numbered past them.
        next_pane_id = @max(next_pane_id, pane_tree.maxSavedPane(ser) +| 1);
        const root = try Panes.build(ser.root, Factory{ .t = &self });
        self.show(root);
        self.restorePopups(ser.popups);
        return self;
    }

    /// Construct the Tree shell (allocator, container box, fields) with no
    /// panes yet. The caller builds them and calls `show`.
    fn newEmpty(alloc: Allocator, git_cmd: ?[:0]const u8, agent_cmd: ?[:0]const u8, cwd: ?[:0]const u8, scratch: ScratchCfg) Tree {
        const container = gtk.Box.new(.vertical, 0);
        container.as(gtk.Widget).setVexpand(1);
        container.as(gtk.Widget).setHexpand(1);
        const overlay = gtk.Overlay.new();
        overlay.setChild(container.as(gtk.Widget));
        _ = gtk.Overlay.signals.get_child_position.connect(overlay, ?*anyopaque, onPopupPosition, null, .{});
        const backdrop = newBackdrop();
        overlay.addOverlay(backdrop);
        // Dupe the scratchpad path into owned storage: panes can be created after
        // init (add-scratchpad), so it must outlive this call.
        const owned_scratch: ?[]u8 = if (scratch.path) |p| (alloc.dupe(u8, p) catch null) else null;
        return .{
            .alloc = alloc,
            .panes = undefined,
            .container = container,
            .root_widget = overlay.as(gtk.Widget),
            .overlay = overlay,
            .backdrop = backdrop,
            .git_cmd = git_cmd,
            .agent_cmd = agent_cmd,
            .cwd = cwd,
            .scratch_path = owned_scratch,
            .scratch_autosave = scratch.autosave,
            .building = true,
        };
    }

    fn freeScratchPath(self: *Tree) void {
        if (self.scratch_path) |p| self.alloc.free(p);
        self.scratch_path = null;
    }

    /// Adopt a freshly built tree: the model takes `root` (focused on its
    /// first leaf) and the container shows its widget.
    fn show(self: *Tree, root: *Node) void {
        self.building = false;
        self.panes = .init(root);
        self.setRootWidget(root);
    }

    /// Make the container display `node`'s widget, removing the previous one.
    fn setRootWidget(self: *Tree, node: *Node) void {
        if (self.has_root) self.container.remove(self.cur_root_widget);
        const w = widgetOf(node);
        self.cur_root_widget = w;
        self.has_root = true;
        w.setVexpand(1);
        w.setHexpand(1);
        self.container.append(w);
    }

    /// Makes nodes for `Panes.build`.
    const Factory = struct {
        t: *Tree,

        pub fn leaf(f: Factory, role: Role, saved: pane_tree.Saved) Allocator.Error!*Node {
            return f.t.makeLeafWith(role, saved);
        }

        pub fn split(f: Factory, o: Orientation, start: *Node, end: *Node, ratio: f64) Allocator.Error!*Node {
            return f.t.makeSplit(o, start, end, ratio);
        }

        /// Free a subtree built before a later part failed. `destroyFloating`
        /// (not `destroyNode`) because these nodes were never parented, so
        /// their floating box/paned widgets would otherwise leak. Safe here:
        /// close_cb is still null during the build (callers connect it after
        /// init), so makeLeaf hasn't wired any surface close-request handler
        /// that could re-enter.
        pub fn discard(f: Factory, node: *Node) void {
            f.t.destroyFloating(node);
        }
    };

    /// Allocate a leaf node for `role`, spawning its pane + header box.
    fn makeLeaf(self: *Tree, role: Role) Allocator.Error!*Node {
        return self.makeLeafWith(role, .{});
    }

    /// `makeLeaf`, with what the pane starts with: an Agent pane's last
    /// session, and any pane's own folder (`saved`). A queued resume (reload,
    /// `roost reopen`) starts it right away; a saved one is offered first. A
    /// folder that's gone (a removed worktree) starts the pane fresh in the
    /// project's folder instead.
    fn makeLeafWith(self: *Tree, role: Role, saved: pane_tree.Saved) Allocator.Error!*Node {
        const node = try self.alloc.create(Node);
        errdefer self.alloc.destroy(node);

        // Agent, Shell and Editor panes run in the session server, under the
        // id they had, so a new window attaches to their running sessions.
        const in_server = switch (role) {
            .agent => self.agent_cmd != null,
            .shell, .editor => true,
            .git, .files, .scratchpad => false,
        };
        if (in_server and self.server == null) self.server = session_client.current();
        var live = in_server and self.server != null and self.cwd != null;
        const id = if (live and saved.pane != null) saved.pane.? else id: {
            defer next_pane_id +%= 1;
            break :id next_pane_id;
        };
        var dir: pane_tree.PaneDir = .{};
        if (role != .scratchpad) dir.set(saved.dir);
        const dir_gone = dir.len > 0 and !isDir(dir.get());
        if (dir_gone) {
            log.info("{s} pane's folder is gone, starting in the project: {s}", .{ role.key(), dir.get() });
            dir = .{};
        }
        const queued = if (role == .agent) resumes.next() else null;
        var start: resume_cmd.Start = if (role != .agent or dir_gone) .{} else .of(queued, saved.session);
        // The folder's handoff: offered when the project opens, or used now
        // for Start Fresh from Handoff. The path lives in this frame, which
        // outlasts the spawn.
        var handoff_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (role == .agent and !dir_gone and (self.building or self.next_from_handoff)) {
            if (self.handoffFor(&handoff_buf, dir.get())) |h| {
                start = if (self.next_from_handoff) .{ .mode = .handoff, .handoff = h } else start.offering(h);
            }
        }
        const nvim_addr: NvimAddr = if (role == .editor) nvimAddrFor(id, if (live) &self.server.? else null) else .{};
        // Building a layout visits leaves in tree order, the order they were
        // saved in, so the count is this pane's place.
        const history: ?[]u8 = if (self.building) history: {
            const place = self.built;
            self.built += 1;
            const from = history_dir orelse break :history null;
            break :history screen_history.load(self.alloc, from, place, role);
        } else null;
        defer if (history) |h| self.alloc.free(h);
        // Clears `live` when the pane couldn't go in the server after all.
        var pane = self.spawnPane(role, id, start, nvim_addr.get(), dir.getZ(), history, &live);
        // Wire the close-request no-op on terminal panes if we have a handler.
        if (pane == .terminal) {
            if (self.close_cb) |cb| {
                pane.terminal.connectCloseRequest(?*anyopaque, cb, self.close_data);
            }
        }

        const lb = labeledBox(role, pane.widget());
        node.* = .{ .leaf = .{
            .role = role,
            .id = id,
            // Pick the detection ruleset from the command this pane actually
            // launches. Unrecognised agents fall back to `generic`, which still
            // catches a spinner and a y/n prompt — so a badge is never dead.
            .manifest = if (role == .agent)
                detect.manifestFor(self.agent_cmd orelse "")
            else
                &detect.generic,
            .view = .{ .pane = pane, .box = lb.box, .label = lb.label },
        } };
        if (start.session.len > 0) node.leaf.session.set(start.session);
        node.leaf.dir = dir;
        node.leaf.live = live;
        // Save the layout soon, so a window started after a crash knows this
        // pane's session. A layout being built is saved once it's done.
        if (live and !self.building) self.panes.sessions_changed = true;
        if (dir.len > 0) {
            if (role == .agent) refreshAgentLabel(&node.leaf) else labelWithBranch(&node.leaf, role.title());
        }
        node.leaf.nvim = nvim_addr;
        // Autosave wiring needs the pane's FINAL address (it was moved into the
        // node above), so connect the scratchpad's `changed` handler here.
        if (node.leaf.view.pane == .scratchpad) node.leaf.view.pane.scratchpad.wire();
        // Focus-follows-mouse: focus this leaf when the pointer enters its box.
        attachFollowMouse(node, lb.box);
        // Agent panes: remap a bare Ctrl+Z to Claude Code's undo (see helper).
        if (role == .agent and pane == .terminal) attachAgentUndoRemap(node, lb.box);
        return node;
    }

    /// Construct the pane content for a role. `id` becomes the terminal's
    /// `ROOST_PANE`; `start` says how an Agent pane picks up its last session;
    /// `nvim_addr`, when not empty, is where an Editor pane's Neovim listens;
    /// `own_dir`, when not null, is the pane's own folder (a worktree), where
    /// it starts instead of the project's; `history`, when not null, is what
    /// a Shell pane showed before (`core/screen_history.zig`); `live` runs
    /// the pane's program in the session server, as session `id`, and is
    /// cleared when its relay command can't be made, so the pane runs as a
    /// plain one.
    fn spawnPane(self: *Tree, role: Role, id: u32, start: resume_cmd.Start, nvim_addr: []const u8, own_dir: ?[:0]const u8, history: ?[]const u8, live: *bool) Pane {
        const cwd = own_dir orelse self.cwd;
        // Ghostty copies the command, so a stack buffer is enough. Room for
        // the question with a handoff, and what follows when the agent
        // stops (`resume_cmd.command`).
        var cmd_buf: [8192]u8 = undefined;
        var files_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer files_arena.deinit();
        // yazi at the folder's `files-dir` and sort (see
        // `core/files_pane.zig`), or the shell when yazi isn't installed.
        const files_command: ?[:0]const u8 = if (role == .files and files_cmd != null)
            files_pane.paneCommand(files_arena.allocator(), files_cmd.?, cwd orelse "", .fromProcess())
        else
            null;
        if (files_command) |c| log.debug("files pane command: [{s}]", .{c});
        return switch (role) {
            // Agent runs the resolved agent command (e.g. `claude`) if we have
            // one; otherwise it falls back to the user's default shell (null).
            .agent => agent: {
                const cmd: ?[:0]const u8 = if (self.agent_cmd) |c| resume_cmd.command(&cmd_buf, c, start, session_client.exePath() orelse "") orelse c else null;
                // In the session server, the pane runs the relay, which
                // starts the command only if the session isn't running.
                var relay: session_client.Argv = .{};
                // The server reads the agent's screen with the same rules
                // as the window, so it can say what it's doing without one.
                const rules = detect.manifestFor(self.agent_cmd orelse "").id;
                const relay_argv = if (live.*) session_client.paneArgv(&relay, &self.server.?, id, rules, &.{}, &.{ "/bin/sh", "-c", cmd.? }) else null;
                live.* = relay_argv != null;
                break :agent .{ .terminal = TerminalPane.initGhostty(.{
                    .command = if (relay_argv) |argv| .{ .direct = argv } else if (cmd) |c| .{ .shell = c } else null,
                    .cwd = cwd,
                    .title = role.title(),
                    .pane_id = id,
                }) };
            },
            // Shell always runs the user's default shell. In the session
            // server, the window applies Ghostty's shell integration for it.
            .shell => shell: {
                var launch = if (live.*) terminal_pane.shellLaunch(self.alloc) else null;
                defer if (launch) |*l| l.deinit();
                var relay: session_client.Argv = .{};
                const relay_argv = if (launch) |l| session_client.paneArgv(&relay, &self.server.?, id, "", l.env, l.argv) else null;
                live.* = relay_argv != null;
                // In the server, the history goes to the session instead:
                // shown when it starts, and part of its screen from then on.
                if (live.*) if (history) |h| session_client.leaveHistory(&self.server.?, id, h);
                break :shell .{ .terminal = TerminalPane.initGhostty(.{
                    .command = if (relay_argv) |argv| .{ .direct = argv } else null,
                    .title = role.title(),
                    .cwd = cwd,
                    .pane_id = id,
                    .history = if (live.*) null else history,
                }) };
            },
            .git => .{ .terminal = TerminalPane.initGhostty(.{
                .command = if (self.git_cmd) |c| .{ .shell = c } else null,
                .cwd = cwd,
                .title = role.title(),
                .pane_id = id,
            }) },
            .editor => editor: {
                // $EDITOR via shell expansion, falling back to nvim then vi.
                // Neovim also listens, for `roost open`.
                const cmd = nvim.paneCommand(&cmd_buf, nvim_addr);
                var relay: session_client.Argv = .{};
                const relay_argv = if (live.*) session_client.paneArgv(&relay, &self.server.?, id, "", &.{}, &.{ "/bin/sh", "-c", cmd }) else null;
                live.* = relay_argv != null;
                break :editor .{ .terminal = TerminalPane.initGhostty(.{
                    .command = if (relay_argv) |argv| .{ .direct = argv } else .{ .shell = cmd },
                    .cwd = cwd,
                    .title = role.title(),
                    .pane_id = id,
                }) };
            },
            .files => .{ .terminal = TerminalPane.initGhostty(.{
                .command = if (files_command) |c| .{ .shell = c } else null,
                .cwd = cwd,
                .title = role.title(),
                .pane_id = id,
            }) },
            .scratchpad => .{ .scratchpad = ScratchpadPane.init(self.alloc, self.scratch_path, self.scratch_autosave) },
        };
    }

    /// Allocate a split node wrapping two existing child nodes in a gtk.Paned.
    fn makeSplit(
        self: *Tree,
        orientation: Orientation,
        start: *Node,
        end: *Node,
        ratio: f64,
    ) Allocator.Error!*Node {
        const node = try self.alloc.create(Node);
        const paned = newPaned(orientation);
        paned.setStartChild(widgetOf(start));
        paned.setEndChild(widgetOf(end));
        node.* = .{ .split = .{
            .orientation = orientation,
            .ratio = ratio,
            .start = start,
            .end = end,
            .view = .{ .paned = paned },
        } };
        // Apply the divider ratio once the paned has a real allocation.
        applyRatioOnAllocate(paned, ratio);
        return node;
    }

    // --- Lifecycle --------------------------------------------------------

    /// Set (or re-apply) the per-surface close-request handler used to keep a
    /// pane open when its child process exits. Applies to all CURRENT terminal
    /// panes and is remembered for panes created later.
    pub fn connectCloseRequests(
        self: *Tree,
        callback: *const fn (*Surface, ?*anyopaque) callconv(.c) void,
        data: ?*anyopaque,
    ) void {
        self.close_cb = callback;
        self.close_data = data;
        var it = self.panes.leaves();
        while (it.next()) |n| {
            if (n.leaf.view.pane == .terminal) {
                n.leaf.view.pane.terminal.connectCloseRequest(?*anyopaque, callback, data);
            }
        }
        for (self.panes.popups.values) |p| {
            const n = p orelse continue;
            n.leaf.view.pane.terminal.connectCloseRequest(?*anyopaque, callback, data);
        }
    }

    /// Free the whole tree's node allocations. Does NOT destroy widgets; the
    /// caller is expected to have already detached the root widget (e.g. via
    /// gtk.Window.setChild(other)), which finalizes the widget hierarchy. We
    /// also call destroy() on terminal panes so Ghostty tears down cleanly.
    pub fn deinit(self: *Tree) void {
        // Each `pane.destroy()` re-emits its surface close-request; flag the
        // teardown so the handler ignores them all (we're freeing the tree).
        self.tearing_down = true;
        self.destroyNode(self.panes.root);
        for (self.panes.popups.values) |p| if (p) |n| self.destroyNode(n);
        self.freeScratchPath();
        self.* = undefined;
    }

    /// The leaf whose terminal pane wraps `surface`, or null. Used to map a
    /// surface close-request back to the node that should collapse.
    fn findLeafForSurface(self: *Tree, surface: *Surface) ?*Node {
        var it = self.panes.leaves();
        while (it.next()) |n| {
            const pane = &n.leaf.view.pane;
            if (pane.* == .terminal and pane.terminal.matchesSurface(surface)) return n;
        }
        for (self.panes.popups.values) |p| {
            const n = p orelse continue;
            if (n.leaf.view.pane.terminal.matchesSurface(surface)) return n;
        }
        return null;
    }

    /// A pane in the session server closed: end its program, as closing its
    /// terminal would have without the server. Not on reload or crash, which
    /// never tear panes down.
    fn endSession(self: *Tree, leaf: *Leaf) void {
        if (!leaf.live) return;
        if (self.server) |*server| session_client.end(server, leaf.id);
        self.panes.sessions_changed = true;
    }

    fn destroyNode(self: *Tree, node: *Node) void {
        switch (node.*) {
            .leaf => |*l| {
                self.endSession(l);
                cancelDwell(&l.view);
                self.held_dropped += l.held.clear(self.alloc);
                l.view.pane.destroy();
            },
            .split => |*s| {
                self.destroyNode(s.start);
                self.destroyNode(s.end);
            },
        }
        if (self.highlighted == node) self.highlighted = null;
        self.alloc.destroy(node);
    }

    /// Tear down a subtree whose top widget is still FLOATING — i.e. it was built
    /// but never parented (the build error path, or an orphaned new leaf
    /// when a split alloc fails). `destroyNode` alone only frees the panes + nodes
    /// and leaves widget reclamation to the GTK parent; with no parent here, the
    /// floating box/paned (and its children) would leak. `ref_sink` claims the
    /// floating reference (so the widget survives `destroyNode`'s surface closes),
    /// and the final `unref` finalizes the whole widget subtree. The
    /// `tearing_down` guard suppresses the re-entrant close-request a terminal
    /// pane emits while closing (only relevant once `close_cb` is wired).
    fn destroyFloating(self: *Tree, node: *Node) void {
        const obj = widgetOf(node).as(gobject.Object);
        _ = obj.refSink();
        const prev = self.tearing_down;
        self.tearing_down = true;
        self.destroyNode(node);
        self.tearing_down = prev;
        obj.unref();
    }

    /// Remove a leaf's pending focus-follows-mouse dwell timer (if any) so the
    /// one-shot can't fire on a node about to be freed.
    fn cancelDwell(v: *LeafView) void {
        if (v.dwell_source != 0) {
            _ = glib.Source.remove(v.dwell_source);
            v.dwell_source = 0;
        }
    }

    // --- Focus ------------------------------------------------------------

    /// Focus `node`, a pane in the layout. A pop-up showing hides first:
    /// anything that takes you to the layout puts the pop-up away.
    pub fn focusNode(self: *Tree, node: *Node) void {
        std.debug.assert(!self.panes.isPopup(node));
        self.hidePopupView();
        self.panes.focused = node;
        node.leaf.view.pane.focus();
    }

    /// Focus the Nth (0-based) leaf in tree order. Out of range focuses the
    /// last leaf. Roles are no longer unique, so callers use this for
    /// Alt+1..9.
    pub fn focusIndex(self: *Tree, idx: usize) void {
        const target = self.panes.leafAt(idx) orelse Panes.lastLeaf(self.panes.root);
        self.focusNode(target);
    }

    /// Focus the first pane with `role`, if there is one.
    pub fn focusRole(self: *Tree, role: Role) void {
        if (self.panes.firstOfRole(role)) |n| self.focusNode(n);
    }

    /// Apply the current `show_pane_titles` preference to every open pane's header
    /// label (live toggle from Settings). Hiding the label drops its allocated
    /// height, so the terminal/scratchpad content reclaims the space.
    pub fn applyTitleVisibility(self: *Tree) void {
        var it = self.panes.leaves();
        while (it.next()) |n| n.leaf.view.label.as(gtk.Widget).setVisible(@intFromBool(show_pane_titles));
        for (self.panes.popups.values) |p| {
            const n = p orelse continue;
            n.leaf.view.label.as(gtk.Widget).setVisible(@intFromBool(show_pane_titles));
        }
    }

    /// Move focus one step in `dir` (see `Panes.inDirection`). No-op at an
    /// edge. Reads each split's live divider, so manual drags count.
    pub fn moveFocus(self: *Tree, dir: Direction) void {
        if (self.panes.inDirection(dir, liveRatio)) |target| self.focusNode(target);
    }

    /// Which way to split the focused pane for a new one: beside it when it's
    /// wider than tall, else below, the way Hyprland's dwindle layout does.
    pub fn longerSide(self: *Tree) Orientation {
        const leaf = self.panes.focused;
        if (leaf.* != .leaf) return .vertical;
        const w = leaf.leaf.view.box.as(gtk.Widget);
        return Orientation.longerSide(w.getWidth(), w.getHeight());
    }

    /// Flip the split holding the focused pane between side by side and one
    /// above the other, keeping its proportions, like Hyprland's togglesplit.
    /// No-op for a window with one pane.
    pub fn toggleSplit(self: *Tree) void {
        const leaf = self.panes.focused;
        if (leaf.* != .leaf) return;
        const parent = self.panes.parentOf(leaf) orelse return;
        const paned = parent.split.view.paned;
        const ratio = currentRatio(paned);
        Panes.flip(parent);
        const next = parent.split.orientation;
        paned.as(gtk.Orientable).setOrientation(gtkOrientation(next));
        // The saved ratio was applied once, at creation; set the divider for
        // the new direction from the split's current size.
        const w = paned.as(gtk.Widget);
        const extent = if (next == .horizontal) w.getWidth() else w.getHeight();
        if (extent > 0) paned.setPosition(@intFromFloat(@round(@as(f64, @floatFromInt(extent)) * ratio)));
        self.focusNode(leaf);
    }

    /// Swap the focused pane with the pane in `dir` (the same one `moveFocus`
    /// would land on), then keep focus on the moved pane so it travels with you
    /// — like Hyprland's swapwindow. No-op at an edge.
    pub fn swapFocused(self: *Tree, dir: Direction) void {
        const from = self.panes.focused;
        if (from.* != .leaf) return;
        const target = self.panes.inDirection(dir, liveRatio) orelse return;
        self.swapNodes(from, target);
        self.focusNode(from);
    }

    /// Move the focused pane toward `dir`, like Hyprland's movewindow: into
    /// the pane that way, splitting it, or along that edge of the window when
    /// nothing is beside it (`Panes.planMove`). Into its own sibling it trades
    /// places, as `swapFocused` does. Focus stays on the moved pane.
    pub fn moveFocused(self: *Tree, dir: Direction) void {
        const from = self.panes.focused;
        if (from.* != .leaf) return;
        const w = self.root_widget;
        const width = w.getWidth();
        const height = w.getHeight();
        const aspect: f64 = if (width > 0 and height > 0)
            @as(f64, @floatFromInt(width)) / @as(f64, @floatFromInt(height))
        else
            16.0 / 9.0;
        switch (self.panes.planMove(dir, liveRatio, aspect)) {
            .none => return,
            .swap => |to| self.swapNodes(from, to),
            .rehang => |plan| self.rehangLeaf(from, plan),
        }
        self.focusNode(from);
    }

    /// Do `Panes.rehang` and show it. The pane's old split is reused in the
    /// model, but gets a new paned, so its divider starts fresh at the new
    /// share instead of the old split's.
    fn rehangLeaf(self: *Tree, leaf: *Node, plan: Panes.Rehang) void {
        const moved = self.panes.rehang(leaf, plan);
        const split = &moved.split.split;

        // Hold a ref on each widget that comes off its parent below, so none
        // is finalized before it's shown again.
        const keep = [_]*gobject.Object{
            widgetOf(leaf).as(gobject.Object),
            widgetOf(moved.sibling).as(gobject.Object),
            widgetOf(moved.target).as(gobject.Object),
        };
        for (keep) |o| _ = o.ref();
        defer for (keep) |o| o.unref();

        // Take the pane out: unhang its old paned, then empty it, and show
        // the sibling where the paned hung. In that order, because the
        // window still points its focus at the moved pane until the next
        // frame: emptying the paned first would leave its parent unable to
        // find that focus, and GTK warns. Our ref finalizes the paned.
        const old = split.view.paned;
        const old_obj = old.as(gobject.Object);
        _ = old_obj.ref();
        self.hideSlot(moved.collapsed);
        old.setStartChild(null);
        old.setEndChild(null);
        old_obj.unref();
        self.showInSlot(moved.collapsed, moved.sibling);

        // Hang the split, with its new paned, where the target was.
        const paned = newPaned(split.orientation);
        split.view = .{ .paned = paned };
        self.hideSlot(moved.slot);
        paned.setStartChild(widgetOf(split.start));
        paned.setEndChild(widgetOf(split.end));
        applyRatioOnAllocate(paned, split.ratio);
        self.showInSlot(moved.slot, moved.split);
    }

    /// The leaf whose header box is or contains `fw`. A pane's terminal or
    /// text view is a descendant of its leaf box.
    fn leafHolding(self: *Tree, fw: *gtk.Widget) ?*Node {
        var it = self.panes.leaves();
        while (it.next()) |n| {
            const box = n.leaf.view.box.as(gtk.Widget);
            if (fw == box or fw.isAncestor(box) != 0) return n;
        }
        return null;
    }

    /// Update `focused` to the leaf that ACTUALLY holds GTK keyboard focus right
    /// now (e.g. after a mouse click). Passive: it records focus, it does NOT
    /// grab it (so it won't loop with focus-in events). No-op if nothing in the
    /// tree is focused. Call this before any op that reads `focused`
    /// (split/add/close/move) so it targets the pane the user is really in,
    /// not the last one focused programmatically.
    pub fn syncFocusFromWindow(self: *Tree, window: *gtk.Window) void {
        const fw = window.getFocus() orelse return;
        if (self.leafHolding(fw)) |n| self.panes.focused = n;
    }

    // --- Active-pane indicator -------------------------------------------

    /// CSS class toggled on the focused leaf's box. Styled by the app-level CSS
    /// provider (see app.zig): every pane carries a faint `.roost-pane` border,
    /// and `.roost-active` brightens that border's color (no size change, so the
    /// terminal grid never reflows when focus moves).
    const active_css_class = "roost-active";

    /// Move the `.roost-active` highlight onto `node`'s box, clearing it from the
    /// previously highlighted leaf. No-op if `node` is already highlighted or is
    /// not a leaf. The highlight is purely visual; it does not change `focused`.
    pub fn highlightLeaf(self: *Tree, node: *Node) void {
        if (self.highlighted == node) return;
        if (self.highlighted) |old| {
            if (old.* == .leaf) old.leaf.view.box.as(gtk.Widget).removeCssClass(active_css_class);
        }
        self.highlighted = null;
        if (node.* != .leaf) return;
        node.leaf.view.box.as(gtk.Widget).addCssClass(active_css_class);
        self.highlighted = node;
    }

    /// Recompute the active-pane highlight from the window's live GTK focus
    /// widget: find the leaf that contains it and move `.roost-active` there.
    /// Driven by a window `notify::focus-widget` handler, so it tracks mouse
    /// clicks, keyboard nav, and programmatic focus alike. No-op when focus is
    /// outside any pane (e.g. a dialog) — the last pane stays highlighted, which
    /// reads better than a flicker to "nothing focused".
    pub fn updateHighlightFromWindow(self: *Tree, window: *gtk.Window) void {
        const fw = window.getFocus() orelse return;
        const n = self.leafHolding(fw) orelse return;
        self.highlightLeaf(n);
        // Focus reached the layout some way other than `focusNode`: put the
        // pop-up away, so you never type into a pane it covers.
        if (self.panes.shown != null) {
            self.panes.focused = n;
            self.hidePopupView();
        }
    }

    // --- Cross-pane: send scratchpad text to the agent -------------------

    /// Phase 3a "Send to Agent": if the FOCUSED leaf is a scratchpad, take its
    /// text-to-send (selection, else current line) and inject it into a target
    /// terminal pane, then focus that terminal so the user sees it land.
    ///
    /// Target selection: the FIRST `agent`-role terminal leaf in tree order; if
    /// there is no agent pane, the first terminal leaf of ANY role; if there are
    /// no terminal panes at all, this is a no-op. If the focused leaf isn't a
    /// scratchpad, this is a no-op (logged at debug).
    ///
    /// Callers should `syncFocusFromWindow` first so `focused` reflects the pane
    /// the user is really in.
    pub fn sendFocusedScratchpadToAgent(self: *Tree) void {
        const leaf = self.panes.active();
        if (leaf.* != .leaf or leaf.leaf.view.pane != .scratchpad) {
            log.debug("send-to-agent: focused pane is not a scratchpad, ignoring", .{});
            return;
        }

        // Extract the text to send (glib-owned, NUL-terminated). Freed after the
        // send regardless of which path produced it.
        const text = leaf.leaf.view.pane.scratchpad.copyTextToSend() orelse {
            log.debug("send-to-agent: nothing to send (empty selection/line)", .{});
            return;
        };
        defer glib.free(text.ptr);

        // Choose the target: first agent terminal, else first terminal of any
        // role. No terminal panes -> no-op.
        const target = self.firstTerminalLeafPreferringRole(.agent) orelse {
            log.info("send-to-agent: no terminal pane to send to", .{});
            return;
        };

        target.leaf.view.pane.terminal.sendText(text);
        log.info("send-to-agent: sent {d} bytes to {s} pane", .{ text.len, target.leaf.role.title() });

        // Focus the target so the user sees the text land.
        self.focusNode(target);
    }

    /// What `routeToRole` did with the text.
    pub const Routed = enum {
        sent,
        /// Waiting for the agent to be free; `deliverHeld` sends it.
        held,
        /// Took the place of the waiting text from the same source.
        replaced,
        /// Refused: the agent already has `held_text.max_waiting` waiting.
        full,
        /// No pane to take it, or no memory to hold it.
        failed,
    };

    /// Route `bytes` into the first pane of `role` (the wired-actions output
    /// router). For terminal roles (`.agent`/`.shell`) it injects the text into
    /// the pane's terminal, preferring that exact role but falling back to ANY
    /// terminal — so e.g. failed-test output lands in the Agent pane for `claude`
    /// to act on. Only panes in `dir` count when it's a pane's own folder (a
    /// worktree), and they come first for the project's (""), so a
    /// worktree's results reach the worktree's agent and no other. Text for an Agent pane waits until its agent is free (see
    /// `held_text`), replacing any text still waiting from the same `source`,
    /// such as an earlier run of the same action. For `.scratchpad` it
    /// appends to the scratchpad buffer. The caller frames `bytes`; we send
    /// them verbatim. Does NOT steal focus — actions complete asynchronously,
    /// so yanking focus would be jarring.
    pub fn routeToRole(self: *Tree, role: Role, source: []const u8, bytes: []const u8, dir: []const u8) Routed {
        if (bytes.len == 0) return .failed;
        if (role == .scratchpad) {
            const leaf = self.panes.firstOfRole(.scratchpad) orelse return .failed;
            if (leaf.leaf.view.pane != .scratchpad) return .failed;
            leaf.leaf.view.pane.scratchpad.appendText(bytes);
            return .sent;
        }
        const target = self.terminalIn(role, dir) orelse
            (if (dir.len == 0) self.firstTerminalLeafPreferringRole(role) else null) orelse
            return .failed;
        if (target.leaf.role == .agent) {
            const pushed = target.leaf.held.push(self.alloc, source, bytes, null) catch |err| return switch (err) {
                error.Full => .full,
                error.OutOfMemory => .failed,
            };
            refreshAgentLabel(&target.leaf);
            return switch (pushed) {
                .added => .held,
                .replaced => .replaced,
            };
        }
        const z = self.alloc.dupeSentinel(u8, bytes, 0) catch return .failed;
        defer self.alloc.free(z);
        target.leaf.view.pane.terminal.sendText(z);
        return .sent;
    }

    /// Send held text to every Agent pane whose agent is free (see
    /// `held_text.Queue.next`). Driven by app.zig's detection timer.
    pub fn deliverHeld(self: *Tree, now_ms: i64) void {
        var it = self.panes.leaves();
        while (it.next()) |n| {
            const leaf = &n.leaf;
            if (leaf.role != .agent) continue;
            const term = switch (leaf.view.pane) {
                .terminal => |*t| t,
                .scratchpad => continue,
            };
            if (!term.hasLiveProcess()) continue;
            // Its shell is asking whether to start the agent again, and
            // would read the text as the answer.
            if (leaf.stopped) continue;
            if (leaf.held.len > 0 or leaf.restart.pending()) clearEmptyDraft(self.alloc, leaf, term);
            // Starting over from a handoff goes first; held text waits for
            // the new conversation.
            if (leaf.restart.pending()) {
                self.stepRestart(leaf, term, now_ms);
                continue;
            }
            switch (leaf.held.next(leaf.agent.state, leaf.agent.hooked, now_ms)) {
                .wait => continue,
                .submit => {
                    const entry = leaf.held.pop() orelse continue;
                    defer entry.deinit(self.alloc);
                    leaf.held.noteDelivered(entry);
                    self.pasteInto(term, entry.text());
                    // Enter sends it, as a person would.
                    term.sendInput("\r");
                    // It starts a turn. Show it now rather than when the
                    // hook arrives, and don't send the next text before
                    // this turn ends.
                    leaf.agent.report(.working);
                    log.info("held text: sent {d} bytes to agent pane {d}, {d} waiting", .{ entry.text().len, leaf.id, leaf.held.len });
                },
                .paste => {
                    while (leaf.held.pop()) |entry| {
                        defer entry.deinit(self.alloc);
                        leaf.held.noteDelivered(entry);
                        self.pasteInto(term, entry.text());
                    }
                    log.info("held text: pasted into agent pane {d} (no hooks, so no Enter)", .{leaf.id});
                },
            }
            refreshAgentLabel(leaf);
        }
    }

    /// Move an Agent pane's Start Fresh from Handoff along: `/clear` once
    /// the agent is free, then the handoff once the new conversation starts.
    fn stepRestart(self: *Tree, leaf: *Leaf, term: *TerminalPane, now_ms: i64) void {
        const state = leaf.agent.state;
        const ready = leaf.agent.hooked and !leaf.held.drafting and (state == .done or state == .idle);
        switch (leaf.restart.next(ready, leaf.session.get(), now_ms)) {
            .wait => return,
            .clear => {
                self.pasteInto(term, "/clear");
                term.sendInput("\r");
                log.info("agent pane {d}: /clear, for its handoff", .{leaf.id});
            },
            .send => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const h = self.handoffFor(&buf, leaf.dir.get()) orelse {
                    log.warn("agent pane {d}: its handoff is gone, so nothing was sent", .{leaf.id});
                    refreshAgentLabel(leaf);
                    return;
                };
                const text = std.Io.Dir.cwd().readFileAlloc(sys.io(), h.path, self.alloc, .limited(handoff.max_bytes * 2)) catch |e| {
                    log.warn("agent pane {d}: couldn't read its handoff: {}", .{ leaf.id, e });
                    refreshAgentLabel(leaf);
                    return;
                };
                defer self.alloc.free(text);
                const msg = handoff.message(self.alloc, text, h.saved, sys.timestamp()) catch return;
                defer self.alloc.free(msg);
                self.pasteInto(term, msg);
                term.sendInput("\r");
                leaf.agent.report(.working);
                log.info("agent pane {d}: sent its handoff ({d} bytes)", .{ leaf.id, msg.len });
            },
        }
        refreshAgentLabel(leaf);
    }

    fn pasteInto(self: *Tree, term: *TerminalPane, text: []const u8) void {
        const z = self.alloc.dupeSentinel(u8, text, 0) catch return;
        defer self.alloc.free(z);
        term.sendText(z);
    }

    /// What in the panes a reload would cut off now: an agent's turn, its
    /// question, your draft or its waiting output, or a command in a Shell
    /// pane outside the session server. The caller adds actions and the
    /// Editor.
    pub fn reloadBusy(self: *Tree) reload_wait.Busy {
        var busy: reload_wait.Busy = .{};
        // A Shell pop-up counts too, hidden or not, unless it's in the
        // session server: a reload ends it.
        for (self.panes.popups.values) |p| {
            const n = p orelse continue;
            if (n.leaf.role == .shell and !n.leaf.live and !n.leaf.view.pane.terminal.atPrompt()) busy.shell = true;
        }
        var it = self.panes.leaves();
        while (it.next()) |n| {
            const leaf = &n.leaf;
            const term = switch (leaf.view.pane) {
                .terminal => |*t| t,
                .scratchpad => continue,
            };
            switch (leaf.role) {
                .agent => {
                    if (!term.hasLiveProcess()) continue;
                    // One in the session server keeps its turn, or its
                    // question, through a reload. The draft and the held
                    // text still count: the window's note of the draft and
                    // its queue end with it.
                    if (!leaf.live) switch (leaf.agent.state) {
                        .working => busy.agent_working = true,
                        .blocked => busy.agent_asking = true,
                        else => {},
                    };
                    clearEmptyDraft(self.alloc, leaf, term);
                    if (leaf.held.drafting) busy.typing = true;
                    if (leaf.held.len > 0) busy.held = true;
                },
                // One in the session server keeps running through a reload.
                .shell => if (!leaf.live and !term.atPrompt()) {
                    busy.shell = true;
                },
                else => {},
            }
        }
        return busy;
    }

    /// What Keep Running in the Quit dialog would leave running: how many
    /// panes run in the session server, pop-ups included, and what in them
    /// is busy.
    pub const Keepable = struct {
        panes: usize = 0,
        /// Which roles those panes have.
        agent: bool = false,
        shell: bool = false,
        editor: bool = false,
        /// An agent is in a turn, or asking you something.
        agent_working: bool = false,
        /// A Shell pane is running a command.
        command: bool = false,
    };

    pub fn keepable(self: *Tree) Keepable {
        var k: Keepable = .{};
        var it = self.panes.leaves();
        while (it.next()) |n| countKeepable(&k, &n.leaf);
        for (self.panes.popups.values) |p| if (p) |n| countKeepable(&k, &n.leaf);
        return k;
    }

    fn countKeepable(k: *Keepable, leaf: *Leaf) void {
        if (!leaf.live) return;
        const term = switch (leaf.view.pane) {
            .terminal => |*t| t,
            .scratchpad => return,
        };
        // A pop-up brought back hidden starts its terminal when it first
        // shows, but its program runs in the server all the same. What it's
        // doing is unknown until then.
        if (!term.hasLiveProcess() and term.promptState() != .starting) return;
        k.panes += 1;
        switch (leaf.role) {
            .agent => {
                k.agent = true;
                if (leaf.agent.state == .working or leaf.agent.state == .blocked) k.agent_working = true;
            },
            .shell => {
                k.shell = true;
                if (!term.atPrompt()) k.command = true;
            },
            .editor => k.editor = true,
            else => {},
        }
    }

    /// Every Shell pane in `dir` ("" for the project's folder) with a
    /// terminal, in tree order, as `roost shell` picks from them
    /// (`shell_run.pick`). Fills `buf`; the caller marks the ones a command
    /// is already on its way into.
    pub fn shellCandidates(self: *Tree, buf: []shell_run.Candidate, dir: []const u8) []shell_run.Candidate {
        var n: usize = 0;
        var it = self.panes.leaves();
        while (it.next()) |node| {
            if (n == buf.len) break;
            const leaf = &node.leaf;
            if (leaf.role != .shell or !std.mem.eql(u8, leaf.dir.get(), dir)) continue;
            const term = switch (leaf.view.pane) {
                .terminal => |*t| t,
                .scratchpad => continue,
            };
            buf[n] = .{ .id = leaf.id, .prompt = term.promptState() };
            n += 1;
        }
        return buf[0..n];
    }

    /// The terminal of the pane whose id is `id`, or null once it's closed.
    pub fn terminalById(self: *Tree, id: u32) ?*TerminalPane {
        const node = self.panes.byId(id) orelse return null;
        return switch (node.leaf.view.pane) {
            .terminal => |*t| t,
            .scratchpad => null,
        };
    }

    /// Open a Shell pane in `dir` ("" for the project's folder) beside the
    /// focused one, as adding a pane does, but leave focus where it was:
    /// whoever asked for it may be typing. Returns the new pane's id.
    pub fn openShellIn(self: *Tree, dir: []const u8) ?u32 {
        const before = self.panes.focused;
        if (before.* != .leaf) return null;
        const popup = self.panes.shown;
        self.wrapInSplitWith(before, self.longerSide(), .shell, .{ .dir = dir }) catch |err| {
            log.warn("opening a Shell pane failed err={}", .{err});
            return null;
        };
        const added = self.panes.focused;
        if (added == before) return null;
        self.focusNode(before);
        // Adding the pane put the pop-up away; you were in it, so bring it back.
        if (popup) |role| self.showPopupView(role);
        return added.leaf.id;
    }

    /// Every pane in tree order, as `roost send` picks from them
    /// (`agent_msg.pick`). Fills `buf`.
    pub fn sendCandidates(self: *Tree, buf: []agent_msg.Candidate) []agent_msg.Candidate {
        var n: usize = 0;
        var it = self.panes.leaves();
        while (it.next()) |node| {
            if (n == buf.len) break;
            buf[n] = .{ .id = node.leaf.id, .role = node.leaf.role };
            n += 1;
        }
        return buf[0..n];
    }

    /// The pane whose id is `id`, as a message it sends names it: its
    /// number from 1, its role, and for an Agent pane the messages between
    /// agents behind its latest turn. Null once it's closed.
    pub const SenderPane = struct { number: u32, role: Role, hops: u8 };

    pub fn senderPane(self: *Tree, id: u32) ?SenderPane {
        var it = self.panes.leaves();
        var i: u32 = 0;
        while (it.next()) |node| : (i += 1) {
            if (node.leaf.id != id) continue;
            return .{ .number = i + 1, .role = node.leaf.role, .hops = if (node.leaf.role == .agent) node.leaf.held.hops else 0 };
        }
        return null;
    }

    /// Hold a message from another agent (`agent_msg`) for the Agent pane
    /// whose id is `id`, carrying `hops`. Says where it stands in the queue.
    pub fn holdMessage(self: *Tree, id: u32, text: []const u8, hops: u8) error{ Full, Gone, OutOfMemory }!agent_msg.Queued {
        var it = self.panes.leaves();
        var i: u32 = 0;
        const node = while (it.next()) |n| : (i += 1) {
            if (n.leaf.id == id) break n;
        } else return error.Gone;
        const leaf = &node.leaf;
        if (leaf.role != .agent or leaf.view.pane != .terminal) return error.Gone;
        const ahead = leaf.held.len;
        _ = try leaf.held.push(self.alloc, "", text, hops);
        refreshAgentLabel(leaf);
        log.info("roost send: holding {d} bytes for agent pane {d} (hops {d}, {d} ahead)", .{ text.len, leaf.id, hops, ahead });
        return .{ .number = i + 1, .ahead = ahead, .state = leaf.agent.state, .hooked = leaf.agent.hooked };
    }

    /// How many texts wait across every Agent pane.
    pub fn heldCount(self: *Tree) usize {
        var n: usize = 0;
        var it = self.panes.leaves();
        while (it.next()) |node| n += node.leaf.held.len;
        return n;
    }

    /// How many waiting texts were dropped with a closed pane since the last
    /// call, for the caller to report.
    pub fn takeHeldDropped(self: *Tree) usize {
        defer self.held_dropped = 0;
        return self.held_dropped;
    }

    /// A reference to one open pane: the leaf node plus its role. Returned by
    /// `collectPanes` so callers can offer "send output to THIS pane" choices.
    pub const PaneRef = struct { node: *Node, role: Role };

    /// Every open pane, in tree order (top/left → bottom/right). Owned by
    /// `alloc` (free the slice; the nodes belong to the tree). Used to build the
    /// action-output "send to pane" dropdown.
    pub fn collectPanes(self: *Tree, alloc: Allocator) Allocator.Error![]PaneRef {
        var list: std.ArrayListUnmanaged(PaneRef) = .empty;
        errdefer list.deinit(alloc);
        var it = self.panes.leaves();
        while (it.next()) |n| try list.append(alloc, .{ .node = n, .role = n.leaf.role });
        return list.toOwnedSlice(alloc);
    }

    /// Route `bytes` to ONE specific open pane (not by role). The node is
    /// verified to still be in the tree first, so a stale reference (pane closed
    /// after the list was built) is a no-op rather than a use-after-free.
    /// Terminals receive it as typed input; the scratchpad appends it as text.
    /// Returns false if the node is gone / not a leaf / `bytes` is empty.
    pub fn routeToPane(self: *Tree, node: *Node, bytes: []const u8) bool {
        if (bytes.len == 0) return false;
        if (!self.panes.contains(node)) return false;
        if (node.* != .leaf) return false;
        switch (node.leaf.view.pane) {
            .scratchpad => |*sp| sp.appendText(bytes),
            .terminal => |*t| {
                const z = self.alloc.dupeSentinel(u8, bytes, 0) catch return false;
                defer self.alloc.free(z);
                t.sendText(z);
            },
        }
        return true;
    }

    /// First terminal leaf whose role == `role` (tree order); if none, the first
    /// terminal leaf of ANY role; null if there are no terminal panes.
    /// The first terminal pane in `dir` with `role`, else the first terminal
    /// pane in `dir`, else null.
    fn terminalIn(self: *Tree, role: Role, dir: []const u8) ?*Node {
        var any: ?*Node = null;
        var it = self.panes.leaves();
        while (it.next()) |n| {
            if (n.leaf.view.pane != .terminal or !std.mem.eql(u8, n.leaf.dir.get(), dir)) continue;
            if (n.leaf.role == role) return n;
            if (any == null) any = n;
        }
        return any;
    }

    fn firstTerminalLeafPreferringRole(self: *Tree, role: Role) ?*Node {
        var any: ?*Node = null;
        var it = self.panes.leaves();
        while (it.next()) |n| {
            if (n.leaf.view.pane != .terminal) continue;
            if (n.leaf.role == role) return n;
            if (any == null) any = n;
        }
        return any;
    }

    /// Which pane `paneText` reads: the first one with a role, or one by its
    /// place in tree order (0-based; Alt+1 is 0).
    pub const PaneWhich = union(enum) { role: Role, index: usize };

    /// A pane's text, owned by `alloc`: a terminal's scrollback and screen, or
    /// a Scratchpad's notes. Null when there's no such pane or it can't be
    /// read.
    pub fn paneText(self: *Tree, alloc: Allocator, which: PaneWhich) ?[]u8 {
        const node = switch (which) {
            .role => |r| self.panes.firstOfRole(r),
            .index => |i| self.panes.leafAt(i),
        } orelse return null;
        return switch (node.leaf.view.pane) {
            .terminal => |*t| {
                const z = t.captureText(alloc) orelse return null;
                defer alloc.free(z);
                return alloc.dupe(u8, z) catch null;
            },
            .scratchpad => |*sp| sp.readText(alloc),
        };
    }

    /// How many panes the tree holds.
    pub fn paneCount(self: *Tree) usize {
        return self.panes.leafCount();
    }

    /// What `roost open` has to work with.
    pub const EditorLink = union(enum) {
        /// No Editor pane.
        none,
        /// An Editor pane whose editor isn't Neovim.
        not_neovim,
        /// The first Editor pane's Neovim address. Borrowed from the leaf, so
        /// copy it before the tree changes.
        addr: []const u8,
    };

    /// Whether the Editor pane `editorLink` names runs in the session
    /// server, so a reload keeps its Neovim and its unsaved changes.
    pub fn editorInServer(self: *Tree) bool {
        const node = self.panes.firstOfRole(.editor) orelse self.panes.popups.get(.editor) orelse return false;
        return node.leaf.live;
    }

    pub fn editorLink(self: *Tree) EditorLink {
        const node = self.panes.firstOfRole(.editor) orelse self.panes.popups.get(.editor) orelse return .none;
        const addr = node.leaf.nvim.get();
        return if (addr.len == 0) .not_neovim else .{ .addr = addr };
    }

    /// Outcome of `captureAgentToScratchpad`, so the caller can give feedback.
    pub const CaptureResult = enum { ok, no_agent, no_scratchpad, empty };

    /// Snapshot the first Agent pane's terminal text (full scrollback + screen)
    /// into the scratchpad, under a heading. The raw markdown is preserved (the
    /// scratchpad styles it live and autosaves it). Returns a status so the
    /// caller can surface "no agent pane", "no scratchpad", etc.
    pub fn captureAgentToScratchpad(self: *Tree) CaptureResult {
        const agent = self.panes.firstOfRole(.agent) orelse return .no_agent;
        if (agent.leaf.view.pane != .terminal) return .no_agent;
        const scratch = self.panes.firstOfRole(.scratchpad) orelse return .no_scratchpad;
        if (scratch.leaf.view.pane != .scratchpad) return .no_scratchpad;

        const text = agent.leaf.view.pane.terminal.captureText(self.alloc) orelse return .empty;
        defer self.alloc.free(text);
        const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
        if (trimmed.len == 0) return .empty;

        const framed = std.fmt.allocPrint(self.alloc, "### Agent output\n\n{s}", .{trimmed}) catch return .empty;
        defer self.alloc.free(framed);
        scratch.leaf.view.pane.scratchpad.appendText(framed);
        return .ok;
    }

    // --- Agent status badge ----------------------------------------------

    /// Update an agent pane's header label to reflect `status`. Used by the
    /// IPC server when an agent's hook reports progress (done / needs-input /
    /// working). `pane` is the sender's `ROOST_PANE`; `Panes.reportStatus`
    /// picks the pane it means and records the event, so screen reading stops
    /// second-guessing it.
    ///
    /// Returns whether an Agent pane took it.
    pub fn setAgentStatus(self: *Tree, pane: ?u32, status: AgentStatus) bool {
        const node = self.panes.reportStatus(pane, status) orelse return false;
        refreshAgentLabel(&node.leaf);
        return true;
    }

    /// The program in Agent pane `pane` took back what it said it was
    /// doing: read its screen again. See `Panes.forgetStatus`.
    pub fn forgetAgentStatus(self: *Tree, pane: u32) void {
        const node = self.panes.forgetStatus(pane) orelse return;
        refreshAgentLabel(&node.leaf);
    }

    /// Remember the Claude session an Agent pane's hooks reported.
    pub fn setAgentSession(self: *Tree, pane: ?u32, session: []const u8) void {
        self.panes.setAgentSession(pane, session);
    }

    /// The agent in Agent pane `pane` ended with an error, and the pane asks
    /// whether to start it again (`resume_cmd.command`): clear what its
    /// hooks last said, so a reload doesn't wait on it, and return the
    /// conversation to pick back up ("" when there's none; the slice lives
    /// in the pane) and whether its hooks reported since it started.
    pub fn agentStopped(self: *Tree, pane: u32) Stopped {
        const s = self.panes.agentStopped(pane) orelse return .{};
        refreshAgentLabel(&s.node.leaf);
        return .{ .session = s.node.leaf.session.get(), .heard = s.heard };
    }

    pub const Stopped = struct { session: []const u8 = "", heard: bool = false };

    /// The question after `agentStopped` was answered: the agent starts
    /// again, and held text can go to it once it's free.
    pub fn agentRestarting(self: *Tree, pane: u32) void {
        self.panes.agentRestarting(pane);
    }

    /// Whether an Agent pane's session changed since the last call.
    pub fn takeSessionsChanged(self: *Tree) bool {
        return self.panes.takeSessionsChanged();
    }

    /// Every Agent pane's session in tree order, comma-separated, for a reload
    /// to resume (see `queueResumes`).
    pub fn agentSessions(self: *Tree, buf: []u8) []const u8 {
        return self.panes.agentSessions(buf);
    }

    /// Save what each Shell pane shows in the folder at `dir`, replacing what
    /// was there, each followed by `footer` (`core/screen_history.zig`).
    /// Named by place in tree order, the order the layout is saved in.
    /// Best-effort: a pane that fails is skipped.
    pub fn saveHistory(self: *Tree, dir: []const u8, footer: []const u8) void {
        screen_history.clear(dir);
        var saved: usize = 0;
        var place: usize = 0;
        var it = self.panes.leaves();
        while (it.next()) |n| : (place += 1) {
            const leaf = &n.leaf;
            if (!screen_history.keeps(leaf.role) or leaf.view.pane != .terminal) continue;
            const text = leaf.view.pane.terminal.history(self.alloc, screen_history.max_rows) orelse continue;
            defer self.alloc.free(text);
            var name_buf: [32]u8 = undefined;
            const name = screen_history.fileName(&name_buf, place, leaf.role) orelse continue;
            const whole = std.mem.concat(self.alloc, u8, &.{ text, footer }) catch continue;
            defer self.alloc.free(whole);
            screen_history.save(dir, name, whole) catch |err| {
                log.warn("could not save the {s} pane's history err={}", .{ leaf.role.key(), err });
                continue;
            };
            saved += 1;
        }
        if (saved > 0) log.info("saved {d} panes' history in {s}", .{ saved, dir });
    }

    /// Poll every live agent pane's screen and update its badge.
    ///
    /// Called on a timer from app.zig. Cheap by construction: panes that are
    /// hook-driven or have no running child are skipped outright, and the
    /// capture is bounded to the visible screen (`captureScreen`, not
    /// `captureText`), so cost tracks window size rather than scrollback depth.
    ///
    /// Returns true when the screen showed Claude finish a turn in a pane no
    /// hook has reported for. With hooks installed, that means they aren't
    /// reaching Roost, which the caller checks and warns about.
    pub fn pollAgents(self: *Tree) bool {
        var any = false;
        var it = self.panes.leaves();
        // Poll every pane, whatever an earlier one returned.
        while (it.next()) |n| {
            if (self.pollLeaf(n)) any = true;
        }
        return any;
    }

    fn pollLeaf(self: *Tree, node: *Node) bool {
        const leaf = &node.leaf;
        if (leaf.role != .agent) return false;
        // Hooks own this pane; scraping would only add flicker.
        if (leaf.agent.hooked) return false;
        const term = switch (leaf.view.pane) {
            .terminal => |*t| t,
            .scratchpad => return false,
        };
        // Nothing running: leave the badge as-is (the pane auto-closes on exit).
        if (!term.hasLiveProcess()) return false;

        const screen = term.captureScreen(self.alloc) orelse return false;
        defer self.alloc.free(screen);

        const changed = leaf.agent.observe(leaf.manifest, .{
            .screen = screen,
            .title = term.title() orelse "",
        });
        if (!changed) return false;
        log.debug("agent pane ({s}): {s} via rule {s}", .{
            leaf.manifest.id,
            @tagName(leaf.agent.state),
            leaf.agent.rule orelse "(edge)",
        });
        refreshAgentLabel(leaf);
        // An agent without hooks has started a conversation worth resuming.
        if (leaf.agent.state == .working and resume_cmd.ruleFor(self.agent_cmd orelse "") != null)
            self.panes.noteConversation(node);
        return leaf.agent.state == .done and std.mem.eql(u8, leaf.manifest.id, "claude");
    }

    /// The state across all agent panes that most wants the user's attention.
    /// Drives the window-title rollup so a Roost window that needs you says so
    /// from the taskbar.
    pub fn agentAttention(self: *Tree) detect.State {
        return self.panes.agentAttention();
    }

    /// What the agent behind `agentAttention` says it's working on, copied
    /// into `buf` (cut short to fit), or "" when it doesn't say. See
    /// `Panes.agentTask`.
    pub fn agentTask(self: *Tree, buf: []u8) []const u8 {
        const task = detect.clipText(self.panes.agentTask({}, leafTitle), buf.len);
        @memcpy(buf[0..task.len], task);
        return buf[0..task.len];
    }

    /// A terminal pane's title, borrowed from its surface, or "" for none.
    fn leafTitle(_: void, leaf: *Leaf) []const u8 {
        return switch (leaf.view.pane) {
            .terminal => |*t| t.title() orelse "",
            .scratchpad => "",
        };
    }

    /// The first Scratchpad pane (tree order), which `roost scratch` reads
    /// and appends to, the way capture does. Null when the window has none.
    pub fn scratchpad(self: *Tree) ?*ScratchpadPane {
        const node = self.panes.firstOfRole(.scratchpad) orelse return null;
        return if (node.leaf.view.pane == .scratchpad) &node.leaf.view.pane.scratchpad else null;
    }

    /// Re-apply the app theme to every terminal pane.
    pub fn setTheme(self: *Tree) void {
        var it = self.panes.leaves();
        while (it.next()) |n| {
            if (n.leaf.view.pane == .terminal) n.leaf.view.pane.terminal.setTheme();
        }
        for (self.panes.popups.values) |p| if (p) |n| n.leaf.view.pane.terminal.setTheme();
    }

    // --- Live-agent detection --------------------------------------------
    // Used to confirm before a destructive op (close-pane / reset) would kill a
    // running agent mid-task. Only an Agent-role pane whose child process is
    // still alive counts — shell/git/editor panes and the scratchpad never do.

    /// Whether `leaf` is an Agent pane with a still-running child (e.g. `claude`).
    fn leafIsLiveAgent(leaf: *Leaf) bool {
        if (leaf.role != .agent) return false;
        return switch (leaf.view.pane) {
            .terminal => |*t| t.hasLiveProcess(),
            .scratchpad => false,
        };
    }

    /// Whether the focused pane is a live agent (so close-pane would kill it).
    /// Callers should `syncFocusFromWindow` first if the user may have clicked
    /// into a different pane than the last programmatic focus.
    pub fn focusedIsLiveAgent(self: *Tree) bool {
        const f = self.panes.active();
        return f.* == .leaf and leafIsLiveAgent(&f.leaf);
    }

    /// Whether ANY pane holds a live agent (so a reset/rebuild that tears the
    /// whole tree down would kill it).
    pub fn hasLiveAgent(self: *Tree) bool {
        var it = self.panes.leaves();
        while (it.next()) |n| {
            if (leafIsLiveAgent(&n.leaf)) return true;
        }
        return false;
    }

    // --- Structural operations -------------------------------------------

    /// Split the focused leaf into two along `orientation`. The focused pane
    /// keeps its role and stays in the START child; a NEW pane (role
    /// `new_role`, default shell) goes in the END child. The new pane is
    /// focused. The new split takes the focused leaf's slot in its parent.
    pub fn splitFocused(self: *Tree, orientation: Orientation, new_role: Role) Allocator.Error!void {
        const leaf = self.panes.focused;
        if (leaf.* != .leaf) return; // defensive; focused is always a leaf
        return self.wrapInSplit(leaf, orientation, new_role);
    }

    /// Split the focused pane's CONTAINING group (its parent column/row) as a
    /// unit: wrap that whole parent subtree in a fresh paned alongside a new
    /// `new_role` leaf, so the new pane spans the full extent of the group and
    /// gets its own divider — instead of nesting inside the focused leaf (which
    /// is what `splitFocused` does, and what produces a shared outer divider).
    ///
    /// Example: from a left column `V[agent, shell]`, splitting the group
    /// horizontally yields `H[ V[agent, shell] | new ]` — the column keeps its
    /// own independent vertical divider, and `new` is a full-height sibling.
    ///
    /// If the focused leaf has no parent (it's the only pane), there is no group
    /// to wrap, so this degenerates to a normal `splitFocused`. The new pane is
    /// focused.
    pub fn splitGroup(self: *Tree, orientation: Orientation, new_role: Role) Allocator.Error!void {
        const leaf = self.panes.focused;
        if (leaf.* != .leaf) return; // defensive; focused is always a leaf
        const group = self.panes.parentOf(leaf) orelse leaf;
        return self.wrapInSplit(group, orientation, new_role);
    }

    /// Add an Agent pane that runs in `dir` (its own worktree) beside the
    /// focused pane, along its longer side, as `addRole` does. Focuses it.
    pub fn addAgentIn(self: *Tree, dir: []const u8) Allocator.Error!void {
        const leaf = self.panes.focused;
        if (leaf.* != .leaf) return;
        return self.wrapInSplitWith(leaf, self.longerSide(), .agent, .{ .dir = dir });
    }

    /// The focused pane's own folder, or "" for the project's: where a pane
    /// added now starts. A pop-up showing counts as the focused pane.
    pub fn focusedDir(self: *Tree) []const u8 {
        const f = self.panes.active();
        return if (f.* == .leaf) f.leaf.dir.get() else "";
    }

    /// The folder of the pane with id `pane`, or "" for the project's (see
    /// `Panes.dirOf`).
    pub fn paneDir(self: *Tree, pane: u32) []const u8 {
        return self.panes.dirOf(pane);
    }

    /// Whether an Agent pane in `dir` ("" for the project's folder) has its
    /// agent running, so another agent there would share its files.
    pub fn agentRunningIn(self: *Tree, dir: []const u8) bool {
        var it = self.panes.leaves();
        while (it.next()) |n| {
            const l = &n.leaf;
            if (l.role != .agent or !std.mem.eql(u8, l.dir.get(), dir)) continue;
            switch (l.view.pane) {
                .terminal => |*t| if (t.hasLiveProcess()) return true,
                .scratchpad => {},
            }
        }
        return false;
    }

    /// The folder a pane with own folder `dir` runs in: `dir`, or the
    /// project's for "".
    pub fn folderOf(self: *Tree, dir: []const u8) []const u8 {
        return if (dir.len > 0) dir else self.cwd orelse "";
    }

    /// The handoff saved for the pane folder `dir` ("" for the project's),
    /// its path written in `buf`, or null when there's none or the agent
    /// can't start from one.
    pub fn handoffFor(self: *Tree, buf: []u8, dir: []const u8) ?resume_cmd.Start.Handoff {
        const rule = resume_cmd.ruleFor(self.agent_cmd orelse return null) orelse return null;
        if (!rule.first_message) return null;
        const folder = self.folderOf(dir);
        if (folder.len == 0) return null;
        const file = handoffFile(buf, folder) orelse return null;
        const saved = handoff.savedAt(file) orelse return null;
        return .{ .path = file, .saved = saved, .now = sys.timestamp() };
    }

    pub const HandoffStart = enum {
        /// The Agent pane there starts over once its agent is free.
        queued,
        /// No agent ran there, so a new Agent pane starts from the handoff.
        opened,
        /// The agent there has no hooks, which starting over in place needs.
        needs_hooks,
        failed,
    };

    /// Start Fresh from Handoff for the pane folder `dir` ("" for the
    /// project's). An Agent pane running there starts its conversation over
    /// once the agent is free (`handoff.Restart`); with none, a new Agent
    /// pane starts from the handoff. The caller checks there is one.
    pub fn startFromHandoff(self: *Tree, dir: []const u8) HandoffStart {
        var it = self.panes.leaves();
        while (it.next()) |n| {
            const l = &n.leaf;
            if (l.role != .agent or !std.mem.eql(u8, l.dir.get(), dir)) continue;
            const live = switch (l.view.pane) {
                .terminal => |*t| t.hasLiveProcess(),
                .scratchpad => false,
            };
            if (!live) continue;
            if (!l.agent.hooked) return .needs_hooks;
            l.restart.begin();
            refreshAgentLabel(l);
            self.focusNode(n);
            log.info("agent pane {d} starts over from its handoff once free", .{l.id});
            return .queued;
        }
        self.next_from_handoff = true;
        defer self.next_from_handoff = false;
        self.addAgentIn(dir) catch return .failed;
        return .opened;
    }

    /// Put `target` (a pane, or a whole group) in a new split with a new
    /// `new_role` pane after it, in `target`'s old slot, and focus the new
    /// pane.
    /// The new pane starts in the focused pane's folder, so a pane opened
    /// beside a worktree's agent shows that worktree.
    fn wrapInSplit(self: *Tree, target: *Node, orientation: Orientation, new_role: Role) Allocator.Error!void {
        return self.wrapInSplitWith(target, orientation, new_role, .{ .dir = self.focusedDir() });
    }

    /// `wrapInSplit`, with what the new pane starts with (an Agent pane's own
    /// folder).
    fn wrapInSplitWith(self: *Tree, target: *Node, orientation: Orientation, new_role: Role, saved: pane_tree.Saved) Allocator.Error!void {
        const new_leaf = try self.makeLeafWith(new_role, saved);
        // On failure, tear down the orphaned, never-parented new leaf.
        errdefer self.destroyFloating(new_leaf);
        try self.hangBeside(target, orientation, new_leaf);
    }

    /// Put `target` (a pane, or a whole group) in a new split with `node`, a
    /// pane outside the layout, after it, in `target`'s old slot, and focus
    /// `node`. On failure the layout is as it was, and `node` is still the
    /// caller's.
    fn hangBeside(self: *Tree, target: *Node, orientation: Orientation, node: *Node) Allocator.Error!void {
        // Detach the target's widget from its current slot so we can reparent
        // it under a fresh paned. Hold a ref so detaching (which drops the
        // parent's reference) doesn't finalize it.
        const obj = widgetOf(target).as(gobject.Object);
        _ = obj.ref();
        defer obj.unref();
        const slot = self.detach(target);

        // If makeSplit's create(Node) OOMs after the detach, restore the target
        // into its slot BEFORE the `defer obj.unref()` above drops our held
        // ref (otherwise that unref is its last → finalize → latent UAF). This
        // errdefer is declared after that defer, so it runs first.
        errdefer self.attach(slot, target);

        // New paned: the target (start) beside/over the node (end).
        const new_split = try self.makeSplit(orientation, target, node, 0.5);

        // Re-attach the new split into the slot the target used to hold.
        self.attach(slot, new_split);

        self.focusNode(node);
    }

    /// Resize the focused pane by nudging the nearest ancestor divider on `dir`'s
    /// axis IN the arrow's direction: Down/Right move the divider down/right
    /// (increase the paned position), Up/Left move it up/left. This is
    /// independent of which side the focused pane sits on — so e.g. Up always
    /// moves the divider up, growing a bottom pane and shrinking a top one, which
    /// is what "press the arrow to push the boundary that way" feels like. No-op
    /// if the focused pane already spans that axis (no ancestor split of that
    /// orientation). `setPosition` marks the divider user-set, so it persists.
    pub fn resizeFocused(self: *Tree, dir: Direction) void {
        // The layout changes: show it.
        if (self.panes.shown != null) self.focusNode(self.panes.focused);
        const leaf = self.panes.focused;
        if (leaf.* != .leaf) return;
        const split = self.panes.ancestorSplit(leaf, dir.axis()) orelse return;
        const paned = split.split.view.paned;
        const max = panedIntProp(paned, "max-position");
        if (max <= 0) return;
        // Proportional step keeps the feel consistent across monitor sizes.
        const step: c_int = @max(@as(c_int, 24), @divTrunc(max, 10));
        const delta: c_int = if (dir.towardEnd()) step else -step;
        paned.setPosition(std.math.clamp(paned.getPosition() + delta, 0, max));
    }

    /// Close the pane with id `id`. Its sibling collapses up to replace the
    /// parent split. Returns `.closed_last` if this was the LAST pane (caller
    /// should quit), else `.collapsed`, or null if no pane has that id (it
    /// closed some other way while the user was asked). Focus moves to a
    /// neighboring leaf only if the pane had it.
    pub const CloseResult = enum { collapsed, closed_last };

    pub fn closeById(self: *Tree, id: u32) ?CloseResult {
        const node = self.panes.byId(id) orelse return null;
        return self.closeNode(node);
    }

    /// The focused pane's id, which `closeById` takes: the pop-up showing,
    /// else the layout's focused pane.
    pub fn focusedId(self: *Tree) u32 {
        return self.panes.active().leaf.id;
    }

    /// The focused pane's role, the pop-up's when one shows.
    pub fn focusedRole(self: *Tree) Role {
        return self.panes.active().leaf.role;
    }

    /// Whether a pop-up shows, and so has the keyboard.
    pub fn popupShown(self: *Tree) bool {
        return self.panes.shown != null;
    }

    /// Close the leaf whose terminal surface is `surface` (its child exited, or
    /// the user clicked the "process exited" Close button). Returns null if the
    /// surface isn't in this tree, else the same `CloseResult` as `closeById`.
    pub fn closeSurface(self: *Tree, surface: *Surface) ?CloseResult {
        const node = self.findLeafForSurface(surface) orelse return null;
        return self.closeNode(node);
    }

    /// Collapse `leaf` out of the tree: its sibling takes over the parent split's
    /// slot. Shared by `closeById` and `closeSurface`.
    fn closeNode(self: *Tree, leaf: *Node) CloseResult {
        if (leaf.* != .leaf) return .collapsed;
        if (self.panes.isPopup(leaf)) {
            self.closePopup(leaf);
            return .collapsed;
        }
        // This leaf IS the root: closing the last pane.
        if (self.panes.parentOf(leaf) == null) return .closed_last;

        // Hold a ref on the CLOSING leaf's widget across the detach:
        // unparenting an idle pane's box can drop the surface's last ref and
        // finalize it, so the pane.destroy()->surface.close() below would run on
        // freed memory. Every other detach in this file is ref-protected too.
        const close_obj = widgetOf(leaf).as(gobject.Object);
        _ = close_obj.ref();
        defer close_obj.unref();

        // Unlink the leaf in the model BEFORE anything is freed, because the
        // model's walks would otherwise dereference the freed node. The sibling
        // now hangs where the parent did, and focus moved to it if (and only
        // if) the closing pane had it: closeNode is shared with closeSurface
        // (a BACKGROUND pane's child exiting), which must not steal focus.
        const removed = self.panes.removeLeaf(leaf).?;
        self.unhang(leaf, removed, .destroy);

        // A pop-up showing keeps the keyboard; the layout's focus moved in
        // the model, for when it hides.
        if (removed.refocus and self.panes.shown == null) self.focusNode(self.panes.focused);
        return .collapsed;
    }

    /// Show a pane's removal from the layout (`Panes.removeLeaf`): empty its
    /// old paned, free that split, and show the sibling where the split hung.
    /// The caller holds a ref on the pane's widget. With `.destroy`, the pane
    /// is torn down too, once it's off the paned.
    fn unhang(self: *Tree, leaf: *Node, removed: Panes.Removed, then: enum { keep, destroy }) void {
        // Hold a ref on the sibling widget so detaching it from the parent's
        // paned doesn't finalize it; we re-parent it below.
        const sib_obj = widgetOf(removed.sibling).as(gobject.Object);
        _ = sib_obj.ref();
        defer sib_obj.unref();

        const paned = removed.parent.split.view.paned;
        switch (then) {
            // Closing keeps the order it has always had: empty the paned, tear
            // the pane down, then remove the paned from wherever it lived
            // (container for the root slot, or the grandparent paned). This
            // is where the NVIDIA close crash happens (development.md), so
            // don't reorder it without a way to test there.
            .destroy => {
                paned.setStartChild(null);
                paned.setEndChild(null);
                self.destroyLeaf(leaf);
                self.hideSlot(removed.slot);
            },
            // Floating unhangs the paned first, then empties it, as
            // `rehangLeaf` does: the window still points its focus at the
            // pane until the next frame, and emptying the paned first leaves
            // its parent unable to find that focus, so GTK warns. Our ref
            // keeps the paned alive across the unhang.
            .keep => {
                const paned_obj = paned.as(gobject.Object);
                _ = paned_obj.ref();
                defer paned_obj.unref();
                self.hideSlot(removed.slot);
                paned.setStartChild(null);
                paned.setEndChild(null);
            },
        }
        // The paned, now childless and unparented, is finalized by GTK.
        self.alloc.destroy(removed.parent);

        // Show the sibling in the slot the parent used to hold.
        self.showInSlot(removed.slot, removed.sibling);
    }

    /// Tear down a leaf that's out of the layout and off its widget parent:
    /// its process and its node. Drops any dangling highlight pointer first
    /// so the next notify never reads a freed node. Guards the destroy:
    /// `pane.destroy()` re-emits the surface's close-request, which must not
    /// re-enter and double-free this node.
    fn destroyLeaf(self: *Tree, leaf: *Node) void {
        self.endSession(&leaf.leaf);
        if (self.highlighted == leaf) self.highlighted = null;
        cancelDwell(&leaf.leaf.view);
        self.held_dropped += leaf.leaf.held.clear(self.alloc);
        const prev = self.tearing_down;
        self.tearing_down = true;
        leaf.leaf.view.pane.destroy();
        self.tearing_down = prev;
        self.alloc.destroy(leaf);
    }

    // --- Pop-ups ----------------------------------------------------------
    //
    // A pop-up is a pane over the layout (`Panes.popups`), at most one per
    // role. Its box is an overlay child, placed by `onPopupPosition`; a
    // hidden one stays there, invisible, and keeps running. While one shows,
    // the backdrop dims the layout and takes its clicks.

    /// The pop-up key for `role` (`Panes.planPopup`): hide the role's pop-up
    /// when it shows, else show it, or open one in the focused pane's
    /// folder.
    pub fn togglePopup(self: *Tree, role: Role) Allocator.Error!void {
        switch (self.panes.planPopup(role)) {
            .none => {},
            .hide => self.focusNode(self.panes.focused),
            .show => self.showPopupView(role),
            .open => {
                const node = try self.makeLeafWith(role, .{ .dir = self.focusedDir() });
                self.mountPopup(node);
                self.hidePopupView();
                self.panes.addPopup(node);
                self.showPopupView(role);
                log.info("{s} pop-up {d} opened", .{ role.key(), node.leaf.id });
            },
        }
    }

    /// Put `node`'s box over the layout, hidden, as a pop-up's.
    fn mountPopup(self: *Tree, node: *Node) void {
        const box = node.leaf.view.box.as(gtk.Widget);
        box.addCssClass(popup_css_class);
        box.setVisible(0);
        self.overlay.addOverlay(box);
    }

    /// Bring back a saved layout's pop-ups (`SerLayout.popups`) whose
    /// programs still run in the session server: after a reload, a crash
    /// or Keep Running. They come back hidden. One whose program ended, or
    /// that a quit ended, stays gone, as does every one when the server
    /// doesn't answer.
    fn restorePopups(self: *Tree, saved: []const pane_tree.SerLeaf) void {
        if (saved.len == 0) return;
        const server = session_client.current() orelse return;
        var buf: [4096]u8 = undefined;
        const running = session_client.running(&server, &buf) orelse {
            log.info("no session server answered; saved pop-ups stay closed", .{});
            return;
        };
        for (saved) |p| {
            const role = Role.fromKey(p.role) orelse continue;
            const id = p.pane orelse continue;
            var name_buf: [16]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{d}", .{id}) catch continue;
            if (!session_proto.listed(running, name) or self.panes.popups.get(role) != null) continue;
            const node = self.makeLeafWith(role, p.saved()) catch continue;
            if (!node.leaf.live) {
                // It started fresh outside the server instead: not the one
                // that was running.
                self.destroyFloating(node);
                continue;
            }
            self.mountPopup(node);
            self.panes.keepPopup(node);
            log.info("{s} pop-up {d} back, hidden", .{ role.key(), id });
        }
    }

    /// Hide the pop-up showing, if any, and focus the layout's pane.
    pub fn hidePopup(self: *Tree) void {
        if (self.panes.shown != null) self.focusNode(self.panes.focused);
    }

    /// The float key, like Hyprland's togglefloating (`Panes.planFloat`):
    /// dock the pop-up showing into the layout beside the focused pane, or
    /// make the focused pane its role's pop-up.
    pub fn toggleFloat(self: *Tree) void {
        switch (self.panes.planFloat()) {
            .none => {},
            .dock => |node| self.dockPopup(node),
            .float => |node| self.floatPane(node),
        }
    }

    /// Hide the pop-up showing, if any, without moving focus: the caller
    /// focuses what comes next.
    fn hidePopupView(self: *Tree) void {
        const node = self.panes.hidePopup() orelse return;
        node.leaf.view.box.as(gtk.Widget).setVisible(0);
        self.backdrop.setVisible(0);
    }

    /// Show `role`'s pop-up over the layout, hiding any other, and focus it.
    fn showPopupView(self: *Tree, role: Role) void {
        self.hidePopupView();
        self.panes.showPopup(role);
        const node = self.panes.shownPopup() orelse return;
        // A pane the pointer just entered mustn't take focus from under the
        // backdrop when its dwell ends.
        var it = self.panes.leaves();
        while (it.next()) |n| cancelDwell(&n.leaf.view);
        self.backdrop.setVisible(1);
        node.leaf.view.box.as(gtk.Widget).setVisible(1);
        node.leaf.view.pane.focus();
    }

    /// Close a pop-up: its program ended, or you closed it. Focus goes back
    /// to the layout if it was showing.
    fn closePopup(self: *Tree, node: *Node) void {
        const box = node.leaf.view.box.as(gtk.Widget);
        const obj = box.as(gobject.Object);
        _ = obj.ref();
        defer obj.unref();
        const was_shown = self.panes.removePopup(node);
        self.overlay.removeOverlay(box);
        log.info("{s} pop-up {d} closed", .{ node.leaf.role.key(), node.leaf.id });
        self.destroyLeaf(node);
        if (was_shown) {
            self.backdrop.setVisible(0);
            self.focusNode(self.panes.focused);
        }
    }

    /// Dock the pop-up showing into the layout, beside the focused pane along
    /// its longer side, as adding a pane does. It keeps running and keeps
    /// focus.
    fn dockPopup(self: *Tree, node: *Node) void {
        const box = node.leaf.view.box.as(gtk.Widget);
        const obj = box.as(gobject.Object);
        _ = obj.ref();
        defer obj.unref();
        const orientation = self.longerSide();
        _ = self.panes.removePopup(node);
        self.backdrop.setVisible(0);
        self.overlay.removeOverlay(box);
        box.removeCssClass(popup_css_class);
        self.hangBeside(self.panes.focused, orientation, node) catch |err| {
            // Put it back as it was.
            log.warn("docking a pop-up failed err={}", .{err});
            box.addCssClass(popup_css_class);
            self.overlay.addOverlay(box);
            self.panes.addPopup(node);
            self.showPopupView(node.leaf.role);
            return;
        };
        log.info("{s} pop-up {d} docked", .{ node.leaf.role.key(), node.leaf.id });
    }

    /// Take the focused pane out of the layout, so its sibling fills its
    /// space, and make it its role's pop-up, showing and focused.
    fn floatPane(self: *Tree, leaf: *Node) void {
        const box = leaf.leaf.view.box.as(gtk.Widget);
        const obj = box.as(gobject.Object);
        _ = obj.ref();
        defer obj.unref();
        const removed = self.panes.floatLeaf(leaf) orelse return;
        self.unhang(leaf, removed, .keep);
        if (self.highlighted == leaf) {
            box.removeCssClass(active_css_class);
            self.highlighted = null;
        }
        self.mountPopup(leaf);
        self.showPopupView(leaf.leaf.role);
        log.info("{s} pane {d} floated", .{ leaf.leaf.role.key(), leaf.leaf.id });
    }

    /// Remove the widget currently occupying `slot` from its GTK parent. Only
    /// touches widgets; the model is unchanged.
    fn hideSlot(self: *Tree, slot: Slot) void {
        switch (slot) {
            .root => {
                // The root widget lives in `container`; remove it so a
                // replacement can be appended by `showInSlot`.
                if (self.has_root) {
                    self.container.remove(self.cur_root_widget);
                    self.has_root = false;
                }
            },
            .start => |parent| parent.split.view.paned.setStartChild(null),
            .end => |parent| parent.split.view.paned.setEndChild(null),
        }
    }

    /// Show `node`'s widget in `slot`. Only touches widgets.
    fn showInSlot(self: *Tree, slot: Slot, node: *Node) void {
        switch (slot) {
            .root => self.setRootWidget(node),
            .start => |parent| parent.split.view.paned.setStartChild(widgetOf(node)),
            .end => |parent| parent.split.view.paned.setEndChild(widgetOf(node)),
        }
    }

    /// Find `node`'s slot and detach its widget. Returns the slot for a later
    /// `attach`. Only safe when no nodes have been freed.
    fn detach(self: *Tree, node: *Node) Slot {
        const slot = self.panes.slotOf(node);
        self.hideSlot(slot);
        return slot;
    }

    /// Hang `node` in `slot`, in the model and on screen.
    fn attach(self: *Tree, slot: Slot, node: *Node) void {
        self.panes.place(slot, node);
        self.showInSlot(slot, node);
    }

    /// Swap two leaves' positions in the tree: exchange their GTK slots and the
    /// node pointers in their parent splits. Sizes travel WITH the panes — a
    /// short pane swapped above a long one stays short — by restoring each
    /// pane's pre-swap extent in its new slot (see `restoreGeo`). Both nodes
    /// must be non-root (always true when found via `inDirection`, which
    /// only returns a target when there are ≥2 panes).
    fn swapNodes(self: *Tree, a: *Node, b: *Node) void {
        if (a == b) return;
        // Capture both slots and geometry BEFORE mutating — these walk the
        // live tree and read live widget allocations.
        const slot_a = self.panes.slotOf(a);
        const slot_b = self.panes.slotOf(b);
        const geo_a = self.captureGeo(a);
        const geo_b = self.captureGeo(b);
        // Hold a ref on each widget so detaching it from its paned (which drops
        // the paned's reference) doesn't finalize it before we re-attach.
        const a_obj = widgetOf(a).as(gobject.Object);
        _ = a_obj.ref();
        defer a_obj.unref();
        const b_obj = widgetOf(b).as(gobject.Object);
        _ = b_obj.ref();
        defer b_obj.unref();
        self.hideSlot(slot_a);
        self.hideSlot(slot_b);
        self.panes.swap(a, b);
        self.showInSlot(slot_a, b);
        self.showInSlot(slot_b, a);

        // Restore sizes so each pane keeps its own. When both panes share one
        // parent (a sibling swap) a single divider set is exact — the start
        // child's size fixes the end child's remainder — so drive it from the
        // start-slot pane only. Otherwise restore each within its own parent.
        const pa = self.panes.parentOf(a);
        const pb = self.panes.parentOf(b);
        if (pa != null and pa == pb) {
            if (pa.?.split.start == a) self.restoreGeo(a, geo_a) else self.restoreGeo(b, geo_b);
        } else {
            self.restoreGeo(a, geo_a);
            self.restoreGeo(b, geo_b);
        }
    }

    /// Pre-swap geometry of a leaf: its parent split's orientation (null if the
    /// node is the tree root) and its pixel extent. Captured before a swap so
    /// `restoreGeo` can make a pane's size follow it across the move.
    const LeafGeo = struct {
        parent_orientation: ?Orientation,
        w: c_int,
        h: c_int,
    };

    fn captureGeo(self: *Tree, node: *Node) LeafGeo {
        const wdg = widgetOf(node);
        const parent = self.panes.parentOf(node);
        return .{
            .parent_orientation = if (parent) |p| p.split.orientation else null,
            .w = wdg.getWidth(),
            .h = wdg.getHeight(),
        };
    }

    /// Set `node`'s new parent divider so the pane regains its captured extent.
    /// Restores ONLY along an orientation the pane keeps across the move (its
    /// old and new parent agree): that covers sibling swaps and same-axis
    /// neighbors, where the moved-into slot's size is exactly what changed.
    /// Cross-orientation moves fall back to slot sizing — "keep size" is
    /// ill-defined there and restoring would squish uninvolved bystanders.
    fn restoreGeo(self: *Tree, node: *Node, geo: LeafGeo) void {
        const parent = self.panes.parentOf(node) orelse return;
        const split = &parent.split;
        const old_o = geo.parent_orientation orelse return;
        if (old_o != split.orientation) return;
        const o = split.orientation;
        const wdg = split.view.paned.as(gtk.Widget);
        const extent: c_int = if (o == .horizontal) wdg.getWidth() else wdg.getHeight();
        const size: c_int = if (o == .horizontal) geo.w else geo.h;
        if (extent <= 1 or size <= 0) return;
        // Divider position = the start child's size; the end child gets the
        // remainder (handle width ignored, matching liveRatio's pos/extent).
        const pos: c_int = if (split.start == node) size else extent - size;
        split.view.paned.setPosition(std.math.clamp(pos, 1, extent - 1));
    }

    // --- Persistence ------------------------------------------------------

    /// Serialize the live tree to JSON bytes (caller owns/frees). Reads each
    /// split's current divider proportion so the saved ratios match the UI.
    pub fn serialize(self: *Tree, alloc: Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        try self.panes.writeJson(&aw.writer, savedRatio);
        return aw.toOwnedSlice();
    }
};

// --- Free functions -------------------------------------------------------

/// A split's live start-child proportion for geometry (which pane lies in a
/// direction), read from its GtkPaned divider so manual drags are honored.
/// Falls back to the share the split was made with before the paned is
/// allocated (divider unset / zero extent), such as right after a move.
fn liveRatio(split: *const Split) f64 {
    const paned = split.view.paned;
    const w = paned.as(gtk.Widget);
    const extent: c_int = if (split.orientation == .horizontal) w.getWidth() else w.getHeight();
    if (extent <= 0) return split.ratio;
    const pos = paned.getPosition();
    if (pos <= 0) return split.ratio;
    const r = @as(f64, @floatFromInt(pos)) / @as(f64, @floatFromInt(extent));
    return std.math.clamp(r, 0.05, 0.95);
}

/// A split's proportion for saving: see `currentRatio`. Until GTK first
/// places the divider, it's the share the split was made with: an action
/// saves the layout right after making a split, before GTK sizes it.
fn savedRatio(split: *const Split) f64 {
    const paned = split.view.paned;
    if (panedIntProp(paned, "position-set") == 0) return split.ratio;
    return currentRatio(paned);
}

/// Read a gtk.Paned's current divider proportion (position / max-position),
/// clamped to a sane range. Falls back to 0.5 if not yet allocated.
fn currentRatio(paned: *gtk.Paned) f64 {
    const pos = paned.getPosition();
    const max = panedIntProp(paned, "max-position");
    if (max <= 0) return 0.5;
    const r = @as(f64, @floatFromInt(pos)) / @as(f64, @floatFromInt(max));
    return std.math.clamp(r, 0.05, 0.95);
}

/// Read an integer GObject property off a gtk.Paned via the generic Value API.
fn panedIntProp(paned: *gtk.Paned, name: [:0]const u8) c_int {
    var val = gobject.ext.Value.new(c_int);
    defer val.unset();
    gobject.Object.getProperty(paned.as(gobject.Object), name, &val);
    return gobject.ext.Value.get(&val, c_int);
}

/// Attach a motion controller to a leaf's `box` so the pointer entering it
/// focuses `node` (focus-follows-mouse, when `follow_mouse` is on). The
/// controller is owned by the widget, so it's torn down with the box on close —
/// which happens before the node is freed in every teardown path, so the `node`
/// passed here is always live when `onLeafEnter` fires.
fn attachFollowMouse(node: *Node, box: *gtk.Box) void {
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.enter.connect(motion, *Node, onLeafEnter, node, .{});
    _ = gtk.EventControllerMotion.signals.leave.connect(motion, *Node, onLeafLeave, node, .{});
    box.as(gtk.Widget).addController(motion.as(gtk.EventController));
}

fn onLeafEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, node: *Node) callconv(.c) void {
    if (!follow_mouse) return;
    if (node.* != .leaf) return; // defensive; a leaf node never changes variant
    // Don't grab focus immediately: arm a dwell timer so a quick pass-through
    // doesn't steal focus. A still-pending timer (re-entered without leaving) is
    // left as-is. The timer is removed on leave and at teardown.
    if (node.leaf.view.dwell_source != 0) return;
    node.leaf.view.dwell_source = glib.timeoutAdd(follow_mouse_dwell_ms, onLeafDwell, node);
}

fn onLeafLeave(_: *gtk.EventControllerMotion, node: *Node) callconv(.c) void {
    if (node.* != .leaf) return;
    if (node.leaf.view.dwell_source != 0) {
        _ = glib.Source.remove(node.leaf.view.dwell_source);
        node.leaf.view.dwell_source = 0;
    }
}

fn onLeafDwell(data: ?*anyopaque) callconv(.c) c_int {
    const node: *Node = @ptrCast(@alignCast(data.?));
    if (node.* == .leaf) node.leaf.view.dwell_source = 0;
    if (!follow_mouse) return 0; // toggled off mid-dwell
    if (node.* != .leaf) return 0;
    node.leaf.view.pane.focus();
    return 0; // G_SOURCE_REMOVE — one-shot
}

/// Intercept a bare Ctrl+Z on an Agent pane and remap it to Claude Code's undo
/// (Ctrl+_, the C0 control byte 0x1F). Claude Code has NO Ctrl+Z binding, so
/// the keystroke otherwise falls through as Unix SIGTSTP — but the Agent pane
/// has no job-control shell, so the suspended `claude` can't be `fg`'d and is
/// stranded. We attach a CAPTURE-phase key controller to the leaf box (an
/// ancestor of the embedded Surface), so it runs BEFORE the Surface's own key
/// handling: swallowing the event keeps the 0x1F byte's SIGTSTP-triggering
/// sibling from ever reaching the PTY, and we inject the undo byte instead.
/// Scoped to Agent panes only — shell/git panes keep real Ctrl+Z suspend (they
/// have a job-control shell that can `fg`). The controller is owned by the box,
/// torn down with it before the node is freed (same lifetime as `onLeafEnter`).
fn attachAgentUndoRemap(node: *Node, box: *gtk.Box) void {
    const key = gtk.EventControllerKey.new();
    key.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(key, *Node, onAgentKeyPressed, node, .{});
    box.as(gtk.Widget).addController(key.as(gtk.EventController));
}

fn onAgentKeyPressed(
    _: *gtk.EventControllerKey,
    keyval: c_uint,
    _: c_uint,
    state: gdk.ModifierType,
    node: *Node,
) callconv(.c) c_int {
    if (node.* == .leaf) noteAgentKey(&node.leaf, keyval, state);
    // A bare Ctrl+Z only. Ctrl+Z carries no shift so the keyval is lowercase
    // 'z' (or 'Z' under Caps Lock); reject any shift/alt/super combo so e.g.
    // Ctrl+Shift+Z is left untouched.
    if (keyval != 'z' and keyval != 'Z') return 0;
    if (!state.control_mask) return 0;
    if (state.shift_mask or state.alt_mask or state.super_mask) return 0;
    // Defensive: only act on a live Agent terminal leaf.
    if (node.* != .leaf or node.leaf.role != .agent or node.leaf.view.pane != .terminal) return 0;
    node.leaf.view.pane.terminal.sendInput("\x1f"); // Ctrl+_ → Claude Code undo
    return 1; // stop propagation: the embedded Surface never sees the Ctrl+Z
}

/// Track whether the agent's input box may hold your draft, so held text
/// waits for you. Maps GDK's key to `held_text.Key`; `Queue.noteKey`
/// decides which keys count.
fn noteAgentKey(leaf: *Leaf, keyval: c_uint, state: gdk.ModifierType) void {
    const kind: held_text.Key.Kind = switch (keyval) {
        0xff0d, 0xff8d => .enter, // Return, KP_Enter
        0xff09 => .tab,
        0xfe20 => .tab, // ISO_Left_Tab: Shift+Tab
        0xff52, 0xff54 => .history, // Up, Down
        else => if (gdk.keyvalToUnicode(keyval) != 0) .char else .other,
    };
    const ch: u21 = if (kind == .char) @intCast(@min(gdk.keyvalToUnicode(keyval), 0x10ffff)) else 0;
    leaf.held.noteKey(.{
        .kind = kind,
        .char = if (ch < 128) std.ascii.toLower(@intCast(ch)) else ch,
        .ctrl = state.control_mask,
        .shift = state.shift_mask or keyval == 0xfe20,
        .alt = state.alt_mask,
        .super = state.super_mask,
    });
}

/// End an Agent pane's draft once Claude's input box shows empty, so text
/// held for it doesn't wait on a draft you deleted. Only for Claude, whose
/// box Roost knows, and only while it's done or idle.
fn clearEmptyDraft(alloc: Allocator, leaf: *Leaf, term: *TerminalPane) void {
    if (!leaf.held.drafting) return;
    if (!std.mem.eql(u8, leaf.manifest.id, "claude")) return;
    if (leaf.agent.state != .done and leaf.agent.state != .idle) return;
    const screen = term.captureScreen(alloc) orelse return;
    defer alloc.free(screen);
    if (held_text.claudeInputEmpty(screen)) leaf.held.noteSent();
}

/// Set an Agent pane's header from its agent's state and its waiting texts.
fn refreshAgentLabel(leaf: *Leaf) void {
    const status = AgentStatus.fromDetect(leaf.agent.state) orelse .idle;
    var buf: [96]u8 = undefined;
    var with_restart: [96]u8 = undefined;
    const badge = if (leaf.restart.pending())
        std.fmt.bufPrint(&with_restart, "{s} · starting fresh", .{status.badge()}) catch status.badge()
    else
        status.badge();
    const base = held_text.label(&buf, badge, leaf.held.len);
    var full: [192]u8 = undefined;
    const text = withBranch(&full, base, leaf);
    log.debug("agent pane {d} header: {s}", .{ leaf.id, text });
    const label = leaf.view.label;
    label.setText(text);
    label.as(gtk.Widget).setTooltipText(if (leaf.held.len == 0)
        null
    else
        "Messages from other agents and output from your actions, waiting until the agent is free. Roost sends them one per turn when the agent finishes, after you press Enter on anything you're typing to it.");
}

/// Where the handoff for `folder` is kept (`handoff.path`), in `buf`.
pub fn handoffFile(buf: []u8, folder: []const u8) ?[]const u8 {
    return handoff.path(buf, sys.getenv("XDG_STATE_HOME"), sys.getenv("HOME"), folder);
}

/// `base`, plus the branch when the pane has its own folder (a worktree):
/// "Git · agent-2". In `buf`, or `base` when it doesn't fit.
fn withBranch(buf: []u8, base: [:0]const u8, leaf: *const Leaf) [:0]const u8 {
    if (leaf.dir.len == 0) return base;
    var branch_buf: [128]u8 = undefined;
    const b = git_head.branch(&branch_buf, leaf.dir.get()) orelse return base;
    return std.fmt.bufPrintSentinel(buf, "{s} · {s}", .{ base, b }, 0) catch base;
}

/// Set a pane's header to `title` plus its worktree's branch.
fn labelWithBranch(leaf: *Leaf, title: [:0]const u8) void {
    var buf: [192]u8 = undefined;
    leaf.view.label.setText(withBranch(&buf, title, leaf));
}

/// Wrap a pane's content widget in a vertical box with a small role header.
/// Returns both the box (parented into the tree) and its header label (kept on
/// the Leaf so the Agent-pane status badge can be updated in place).
fn labeledBox(role: Role, content: *gtk.Widget) struct { box: *gtk.Box, label: *gtk.Label } {
    const box = gtk.Box.new(.vertical, 0);
    // Every pane carries a faint base border; the active pane brightens it (see
    // the app-level CSS provider). The border width is constant, so toggling the
    // active class only changes color and never reflows the terminal grid.
    box.as(gtk.Widget).addCssClass("roost-pane");

    const label = gtk.Label.new(role.title());
    label.setXalign(0.0);
    label.as(gtk.Widget).addCssClass("heading");
    label.as(gtk.Widget).setMarginStart(8);
    label.as(gtk.Widget).setMarginEnd(8);
    label.as(gtk.Widget).setMarginTop(4);
    label.as(gtk.Widget).setMarginBottom(4);
    // Honor the show-pane-titles preference for the pane's initial state; the
    // hidden label keeps no allocated height so the terminal grid uses the space.
    label.as(gtk.Widget).setVisible(@intFromBool(show_pane_titles));

    content.setVexpand(1);
    content.setHexpand(1);

    box.append(label.as(gtk.Widget));
    box.append(content);
    return .{ .box = box, .label = label };
}

/// CSS class on a pop-up's box. app.zig styles it, and `onPopupPosition`
/// knows a pop-up by it.
const popup_css_class = "roost-popup";

/// A pop-up's share of the window, on each axis.
const popup_share: f64 = 0.8;

/// Place a pop-up in the middle of the window, at `popup_share` of it, or its
/// own minimum size if that's larger. Other overlay children (the backdrop)
/// keep the default, which fills the window.
fn onPopupPosition(overlay: *gtk.Overlay, child: *gtk.Widget, rect: *gdk.Rectangle, _: ?*anyopaque) callconv(.c) c_int {
    if (child.hasCssClass(popup_css_class) == 0) return 0;
    const ow = overlay.as(gtk.Widget);
    const w = ow.getWidth();
    const h = ow.getHeight();
    var min_w: c_int = 0;
    var min_h: c_int = 0;
    child.measure(.horizontal, -1, &min_w, null, null, null);
    child.measure(.vertical, -1, &min_h, null, null, null);
    const pw = @max(min_w, @as(c_int, @intFromFloat(@as(f64, @floatFromInt(w)) * popup_share)));
    const ph = @max(min_h, @as(c_int, @intFromFloat(@as(f64, @floatFromInt(h)) * popup_share)));
    rect.* = .{ .f_x = @divTrunc(w - pw, 2), .f_y = @divTrunc(h - ph, 2), .f_width = pw, .f_height = ph };
    return 1;
}

/// The layer between the layout and a pop-up: dims the layout (app.zig's
/// CSS) and hides the pop-up when clicked. Hidden until a pop-up shows.
fn newBackdrop() *gtk.Widget {
    const w = gtk.Box.new(.vertical, 0).as(gtk.Widget);
    w.addCssClass("roost-popup-backdrop");
    w.setVisible(0);
    const click = gtk.GestureClick.new();
    _ = gtk.GestureClick.signals.pressed.connect(click, ?*anyopaque, onBackdropPressed, null, .{});
    w.addController(click.as(gtk.EventController));
    return w;
}

/// A click beside the pop-up hides it, through the window's `hide-popup`
/// action, since the tree's address isn't stable enough to hand GTK.
fn onBackdropPressed(gesture: *gtk.GestureClick, _: c_int, _: f64, _: f64, _: ?*anyopaque) callconv(.c) void {
    const w = gesture.as(gtk.EventController).getWidget() orelse return;
    _ = w.activateActionVariant("win.hide-popup", null);
}

/// An empty paned for a split, with both sides resizable and a wide handle.
fn newPaned(orientation: Orientation) *gtk.Paned {
    const paned = gtk.Paned.new(gtkOrientation(orientation));
    paned.setResizeStartChild(1);
    paned.setResizeEndChild(1);
    paned.setWideHandle(1);
    return paned;
}

/// Arrange for `paned` to set its divider to `ratio` of its extent as soon as
/// GTK allocates it a real size. Mirrors layout.zig's centerOnAllocate but with
/// an arbitrary ratio (used to restore persisted proportions / default 0.5).
fn applyRatioOnAllocate(paned: *gtk.Paned, ratio: f64) void {
    // Stash the desired ratio as a small heap value the handler reads. It lives
    // as long as the signal connection; `freeRatioSlot` (the closure's
    // destroy-notify) frees it when the paned is finalized, so the slot doesn't
    // leak for the session.
    const slot = glib.ext.create(f64);
    slot.* = ratio;
    _ = gobject.Object.signals.notify.connect(
        paned,
        *f64,
        onMaxPositionRatio,
        slot,
        .{ .detail = "max-position", .destroyData = freeRatioSlot },
    );
}

/// Closure destroy-notify for `applyRatioOnAllocate`'s ratio slot: GObject calls
/// this when the paned's signal closure is finalized (i.e. the paned is gone).
fn freeRatioSlot(ratio_ptr: *f64) callconv(.c) void {
    glib.ext.destroy(ratio_ptr);
}

fn onMaxPositionRatio(paned: *gtk.Paned, _: *gobject.ParamSpec, ratio_ptr: *f64) callconv(.c) void {
    // Only set the position once (until the user drags it themselves).
    if (panedIntProp(paned, "position-set") != 0) return;
    const max = panedIntProp(paned, "max-position");
    if (max <= 0) return; // not allocated yet
    const pos: c_int = @intFromFloat(@round(@as(f64, @floatFromInt(max)) * ratio_ptr.*));
    paned.setPosition(pos);
}
