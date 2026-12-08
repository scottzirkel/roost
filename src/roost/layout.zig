//! Workspace: the free-form, role-aware, persistent pane tree (Phase 2.4).
//!
//! This used to be a hardcoded 2x2. It is now a thin owner around a dynamic
//! pane `Tree` (see tree.zig): a binary tree of Split / Leaf nodes rendered
//! into nested `gtk.Paned`s. The Workspace exposes the operations the app/
//! shortcuts drive (split / add-by-role / close / focus) plus persistence.
//!
//! Default layout (first run / no saved state) is the SAME 2x2 as before:
//!
//!     Agent | Git
//!     ------+-----------
//!     Shell | Scratchpad
//!
//! so nothing regresses.

const std = @import("std");
const Allocator = std.mem.Allocator;

const gtk = @import("gtk");

const tree = @import("tree.zig");
const reload_wait = @import("core/reload_wait.zig");
const shell_run = @import("core/shell_run.zig");
const agent_msg = @import("core/agent_msg.zig");
const resume_cmd = @import("core/resume.zig");
const TerminalPane = @import("terminal_pane.zig").TerminalPane;
const Tree = tree.Tree;
const Surface = @import("../apprt/gtk/class/surface.zig").Surface;

const log = std.log.scoped(.roost_layout);

/// Re-export the role + direction + agent-status enums so callers (app.zig,
/// ipc.zig) keep one import.
pub const Role = tree.Role;
pub const Direction = tree.Direction;
pub const Orientation = tree.Orientation;
pub const AgentStatus = tree.AgentStatus;
pub const PaneRef = tree.Tree.PaneRef;

pub const Workspace = struct {
    t: Tree,

    /// The root widget to set as the window's child (a stable container box).
    root: *gtk.Widget,

    /// The toplevel window, used to read the live GTK focus before a structural
    /// op so it targets the pane the user is actually in (set by app.zig after
    /// init, and after a project-switch rebuild).
    window: ?*gtk.Window = null,

    /// Build the workspace. If `saved` is non-null AND structurally valid, the
    /// tree is rebuilt from it (each leaf spawned by role in `cwd`, split
    /// ratios restored); otherwise the default 2x2 is built. A malformed saved
    /// layout never crashes — it silently falls back to the default.
    pub fn init(
        alloc: Allocator,
        git_cmd: ?[:0]const u8,
        agent_cmd: ?[:0]const u8,
        cwd: ?[:0]const u8,
        saved: ?*const tree.SerLayout,
        scratch: tree.ScratchCfg,
    ) Workspace {
        const t: Tree = buildTree(alloc, git_cmd, agent_cmd, cwd, saved, scratch);
        return .{ .t = t, .root = t.root_widget };
    }

    fn buildTree(
        alloc: Allocator,
        git_cmd: ?[:0]const u8,
        agent_cmd: ?[:0]const u8,
        cwd: ?[:0]const u8,
        saved: ?*const tree.SerLayout,
        scratch: tree.ScratchCfg,
    ) Tree {
        if (saved) |ser| {
            if (Tree.initFromSer(alloc, ser, git_cmd, agent_cmd, cwd, scratch)) |t| {
                return t;
            } else |err| {
                log.warn("saved layout invalid, using default 2x2 err={}", .{err});
            }
        }
        // The default build only fails on OOM; at startup that is fatal anyway.
        return Tree.initDefault(alloc, git_cmd, agent_cmd, cwd, scratch) catch
            @panic("out of memory building default layout");
    }

    pub fn deinit(self: *Workspace) void {
        self.t.deinit();
    }

    /// Connect every terminal pane's close-request to the given handler, and
    /// remember it so panes created later (via split/add) get it too.
    pub fn connectCloseRequests(
        self: *Workspace,
        callback: *const fn (*Surface, ?*anyopaque) callconv(.c) void,
        data: ?*anyopaque,
    ) void {
        self.t.connectCloseRequests(callback, data);
    }

    /// Move focus to the first leaf whose role matches `role` (tree order), or
    /// no-op if none. Used by the app on present to focus an initial pane.
    pub fn focusRole(self: *Workspace, role: Role) void {
        self.t.focusRole(role);
    }

    /// Focus the Nth (0-based) leaf in tree order (Alt+1..9).
    pub fn focusIndex(self: *Workspace, idx: usize) void {
        self.t.focusIndex(idx);
    }

    /// Move focus one step directionally across the tree.
    pub fn moveFocus(self: *Workspace, dir: Direction) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.moveFocus(dir);
    }

    /// Swap the focused pane with the pane in `dir` (Hyprland's swapwindow).
    /// Sync live focus first so it operates on the pane the user is actually in.
    pub fn swapPane(self: *Workspace, dir: Direction) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.swapFocused(dir);
    }

    /// Move the focused pane toward `dir`, changing the layout's shape around
    /// it (Hyprland's movewindow; see `Tree.moveFocused`).
    pub fn movePane(self: *Workspace, dir: Direction) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.moveFocused(dir);
    }

    /// The focused pane's role, the pop-up's when one shows. Syncs live
    /// focus first, like `focusedIsLiveAgent`.
    pub fn focusedRole(self: *Workspace) Role {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        return self.t.focusedRole();
    }

    /// Whether a pop-up shows, and so is the focused pane.
    pub fn popupShown(self: *Workspace) bool {
        return self.t.popupShown();
    }

    /// Whether closing the focused pane right now would kill a running agent.
    /// Syncs live focus first (the user may have clicked into another pane).
    pub fn focusedIsLiveAgent(self: *Workspace) bool {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        return self.t.focusedIsLiveAgent();
    }

    /// Whether any pane currently holds a running agent (for reset/rebuild).
    pub fn hasLiveAgent(self: *Workspace) bool {
        return self.t.hasLiveAgent();
    }

    /// Close the pane backed by `surface` (its process exited). Returns null if
    /// the surface isn't in this workspace, else how the close resolved.
    pub fn closeSurface(self: *Workspace, surface: *Surface) ?Tree.CloseResult {
        return self.t.closeSurface(surface);
    }

    /// Whether we're mid-teardown — the surface close-request handler uses this
    /// to ignore the close-requests our own `pane.destroy()` re-emits.
    pub fn isTearingDown(self: *Workspace) bool {
        return self.t.tearing_down;
    }

    /// Split the focused leaf; the new pane defaults to `shell`.
    pub fn split(self: *Workspace, orientation: Orientation) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.splitFocused(orientation, .shell) catch |err| {
            log.warn("split failed err={}", .{err});
        };
    }

    /// Split the focused pane's whole containing column/row as a unit (so the
    /// new pane spans the group with its own divider); new pane defaults to
    /// `shell`. Lets the user build independent-divider grids.
    pub fn splitGroup(self: *Workspace, orientation: Orientation) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.splitGroup(orientation, .shell) catch |err| {
            log.warn("split-group failed err={}", .{err});
        };
    }

    /// Resize the focused pane by nudging the nearest divider in `dir`'s
    /// direction (keyboard resize).
    pub fn resizePane(self: *Workspace, dir: Direction) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.resizeFocused(dir);
    }

    /// Add a new pane in the given role by splitting the focused leaf along its
    /// longer side: beside a wide pane, below a tall one (Hyprland's dwindle).
    /// Ctrl+Shift+T flips it after.
    /// "Add a pane by role" reuses the split machinery so the new pane lands in
    /// a real slot in the tree.
    pub fn addRole(self: *Workspace, role: Role) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.splitFocused(self.t.longerSide(), role) catch |err| {
            log.warn("add-role failed err={}", .{err});
        };
    }

    /// Add an Agent pane that runs in its own folder, `dir` (a worktree),
    /// where `addRole` would put it. See `Tree.addAgentIn`.
    pub fn addAgentIn(self: *Workspace, dir: []const u8) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.addAgentIn(dir) catch |err| {
            log.warn("add agent in {s} failed err={}", .{ dir, err });
        };
    }

    /// Whether an agent is already running in the folder a pane added now
    /// would start in: the focused pane's (`Tree.focusedDir`).
    /// Whether an agent runs in the pane folder `dir` ("" for the
    /// project's). See `Tree.agentRunningIn`.
    pub fn agentRunningIn(self: *Workspace, dir: []const u8) bool {
        return self.t.agentRunningIn(dir);
    }

    pub fn agentRunningHere(self: *Workspace) bool {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        return self.t.agentRunningIn(self.t.focusedDir());
    }

    /// The folder of the pane with id `pane`, or "" for the project's
    /// (`Tree.paneDir`).
    pub fn paneDir(self: *Workspace, pane: u32) []const u8 {
        return self.t.paneDir(pane);
    }

    /// The Shell panes in `dir` that `roost shell` can pick from
    /// (`Tree.shellCandidates`).
    pub fn shellCandidates(self: *Workspace, buf: []shell_run.Candidate, dir: []const u8) []shell_run.Candidate {
        return self.t.shellCandidates(buf, dir);
    }

    /// The terminal of the pane with this id, or null once it's closed.
    pub fn terminalById(self: *Workspace, id: u32) ?*TerminalPane {
        return self.t.terminalById(id);
    }

    /// Open a Shell pane in `dir` ("" for the project's folder) beside the
    /// focused one without moving focus, and return its id.
    pub fn openShell(self: *Workspace, dir: []const u8) ?u32 {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        return self.t.openShellIn(dir);
    }

    /// Flip the focused pane's split between beside and below.
    pub fn toggleSplit(self: *Workspace) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.toggleSplit();
    }

    /// The pop-up key for `role`: show its pop-up over the layout, opening
    /// one if needed, or hide it when it shows (`Tree.togglePopup`).
    pub fn togglePopup(self: *Workspace, role: Role) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.togglePopup(role) catch |err| {
            log.warn("{s} pop-up failed err={}", .{ role.key(), err });
        };
    }

    /// Dock the pop-up showing into the layout, or float the focused pane
    /// (`Tree.toggleFloat`).
    pub fn toggleFloat(self: *Workspace) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.toggleFloat();
    }

    /// Hide the pop-up showing, if any, and focus the layout.
    pub fn hidePopup(self: *Workspace) void {
        self.t.hidePopup();
    }

    /// The focused pane's id, for `closePane`. Syncs live focus first.
    pub fn focusedPaneId(self: *Workspace) u32 {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        return self.t.focusedId();
    }

    /// Close the pane with id `id`, collapsing its sibling up. Returns true if
    /// that was the LAST pane (the caller should quit the app), or null if
    /// it's already gone.
    pub fn closePane(self: *Workspace, id: u32) ?bool {
        const result = self.t.closeById(id) orelse return null;
        return result == .closed_last;
    }

    /// Phase 3a "Send to Agent": send the focused scratchpad's text (selection
    /// or current line) into the first agent terminal pane (falling back to the
    /// first terminal of any role), then focus that pane. No-op if the focused
    /// pane isn't a scratchpad or there's no terminal to receive it.
    pub fn sendToAgent(self: *Workspace) void {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        self.t.sendFocusedScratchpadToAgent();
    }

    /// Update an Agent pane's header badge to reflect `status`: the pane whose
    /// `ROOST_PANE` is `pane`, or the first Agent pane when that's null. Driven
    /// by the IPC server on agent events; see `Tree.setAgentStatus`.
    pub fn setAgentStatus(self: *Workspace, pane: ?u32, status: AgentStatus) bool {
        return self.t.setAgentStatus(pane, status);
    }

    /// See `Tree.forgetAgentStatus`.
    pub fn forgetAgentStatus(self: *Workspace, pane: u32) void {
        self.t.forgetAgentStatus(pane);
    }

    /// Remember the Claude session an Agent pane's hooks reported. See
    /// `Tree.setAgentSession`.
    pub fn setAgentSession(self: *Workspace, pane: ?u32, session: []const u8) void {
        self.t.setAgentSession(pane, session);
    }

    /// The agent in Agent pane `pane` stopped with an error. Returns the
    /// conversation to pick back up. See `Tree.agentStopped`.
    pub fn agentStopped(self: *Workspace, pane: u32) Tree.Stopped {
        return self.t.agentStopped(pane);
    }

    /// The agent in Agent pane `pane` starts again. See
    /// `Tree.agentRestarting`.
    pub fn agentRestarting(self: *Workspace, pane: u32) void {
        self.t.agentRestarting(pane);
    }

    /// Every Agent pane's session, for a reload to resume. See
    /// `Tree.agentSessions`.
    pub fn agentSessions(self: *Workspace, buf: []u8) []const u8 {
        return self.t.agentSessions(buf);
    }

    /// Save what each Shell pane shows. See `Tree.saveHistory`.
    pub fn saveHistory(self: *Workspace, dir: []const u8, footer: []const u8) void {
        self.t.saveHistory(dir, footer);
    }

    /// Poll every live agent pane's screen and refresh its badge. Driven by a
    /// timer in app.zig; see `Tree.pollAgents`.
    pub fn pollAgents(self: *Workspace) bool {
        return self.t.pollAgents();
    }

    /// The most attention-worthy state across all agent panes, for the window-
    /// title rollup. See `Tree.agentAttention`.
    pub fn agentAttention(self: *Workspace) tree.DetectState {
        return self.t.agentAttention();
    }

    /// What that agent is working on, copied into `buf`. See
    /// `Tree.agentTask`.
    pub fn agentTask(self: *Workspace, buf: []u8) []const u8 {
        return self.t.agentTask(buf);
    }

    /// Route wired-action output into the first pane of `role` (agent/shell →
    /// terminal injection; scratchpad → append). An Agent pane holds it until
    /// its agent is free, in place of any text waiting from the same
    /// `source`. See `Tree.routeToRole`.
    pub fn routeToRole(self: *Workspace, role: tree.Role, source: []const u8, bytes: []const u8, dir: []const u8) tree.Tree.Routed {
        return self.t.routeToRole(role, source, bytes, dir);
    }

    /// The focused pane's folder, or "" for the project's: where an action
    /// you start, or a pane you add, works (`Tree.focusedDir`).
    pub fn focusedDir(self: *Workspace) []const u8 {
        if (self.window) |w| self.t.syncFocusFromWindow(w);
        return self.t.focusedDir();
    }

    /// The handoff saved for the focused pane's folder, its path in `buf`
    /// (`Tree.handoffFor`).
    pub fn focusedHandoff(self: *Workspace, buf: []u8) ?resume_cmd.Start.Handoff {
        return self.t.handoffFor(buf, self.focusedDir());
    }

    /// Start Fresh from Handoff in the focused pane's folder
    /// (`Tree.startFromHandoff`).
    pub fn startFromHandoff(self: *Workspace) tree.Tree.HandoffStart {
        return self.t.startFromHandoff(self.focusedDir());
    }

    /// The folder a pane with own folder `dir` runs in (`Tree.folderOf`).
    pub fn folderOf(self: *Workspace, dir: []const u8) []const u8 {
        return self.t.folderOf(dir);
    }

    /// Every pane, for `roost send` to pick from. See `Tree.sendCandidates`.
    pub fn sendCandidates(self: *Workspace, buf: []agent_msg.Candidate) []agent_msg.Candidate {
        return self.t.sendCandidates(buf);
    }

    /// The pane a message comes from. See `Tree.senderPane`.
    pub fn senderPane(self: *Workspace, id: u32) ?tree.Tree.SenderPane {
        return self.t.senderPane(id);
    }

    /// Hold a message for an Agent pane. See `Tree.holdMessage`.
    pub fn holdMessage(self: *Workspace, id: u32, text: []const u8, hops: u8) error{ Full, Gone, OutOfMemory }!agent_msg.Queued {
        return self.t.holdMessage(id, text, hops);
    }

    /// Send held text to agents that are free. See `Tree.deliverHeld`.
    pub fn deliverHeld(self: *Workspace, now_ms: i64) void {
        self.t.deliverHeld(now_ms);
    }

    /// What a reload would cut off in the panes. See `Tree.reloadBusy`.
    pub fn reloadBusy(self: *Workspace) reload_wait.Busy {
        return self.t.reloadBusy();
    }

    /// How many texts wait for agents. See `Tree.heldCount`.
    pub fn heldCount(self: *Workspace) usize {
        return self.t.heldCount();
    }

    /// How many waiting texts went with a closed pane. See
    /// `Tree.takeHeldDropped`.
    pub fn takeHeldDropped(self: *Workspace) usize {
        return self.t.takeHeldDropped();
    }

    /// Every open pane in tree order, for the "send output to pane" dropdown.
    /// Owned by `alloc` (free the slice; the nodes belong to the workspace).
    pub fn collectPanes(self: *Workspace, alloc: std.mem.Allocator) std.mem.Allocator.Error![]PaneRef {
        return self.t.collectPanes(alloc);
    }

    /// Route wired-action output to ONE specific open pane (see Tree.routeToPane).
    pub fn routeToPane(self: *Workspace, node: *tree.Node, bytes: []const u8) bool {
        return self.t.routeToPane(node, bytes);
    }

    /// Whether an Agent pane's session changed since the last call, so the
    /// layout (which keeps sessions) needs saving.
    pub fn takeSessionsChanged(self: *Workspace) bool {
        return self.t.takeSessionsChanged();
    }

    /// A pane's text, for `roost output`. See `Tree.paneText`.
    pub fn paneText(self: *Workspace, alloc: std.mem.Allocator, which: tree.Tree.PaneWhich) ?[]u8 {
        return self.t.paneText(alloc, which);
    }

    pub fn paneCount(self: *Workspace) usize {
        return self.t.paneCount();
    }

    /// The Editor pane's Neovim, for `roost open`. See `Tree.editorLink`.
    pub fn editorLink(self: *Workspace) tree.Tree.EditorLink {
        return self.t.editorLink();
    }

    pub fn editorInServer(self: *Workspace) bool {
        return self.t.editorInServer();
    }

    /// See `Tree.keepable`.
    pub fn keepable(self: *Workspace) tree.Tree.Keepable {
        return self.t.keepable();
    }

    /// Snapshot the Agent pane's terminal text into the scratchpad. Returns a
    /// status the caller can surface (ok / no agent / no scratchpad / empty).
    pub fn captureAgentToScratchpad(self: *Workspace) tree.Tree.CaptureResult {
        return self.t.captureAgentToScratchpad();
    }

    pub fn scratchpad(self: *Workspace) ?*tree.ScratchpadPane {
        return self.t.scratchpad();
    }

    /// Recompute the active-pane highlight from the window's live GTK focus.
    /// Driven by the window `notify::focus-widget` handler (mouse + keyboard +
    /// programmatic focus all route through it). No-op if no window is attached.
    pub fn updateHighlight(self: *Workspace) void {
        if (self.window) |w| self.t.updateHighlightFromWindow(w);
    }

    /// Serialize the current tree to JSON bytes (caller frees with `alloc`).
    pub fn serialize(self: *Workspace, alloc: Allocator) ![]u8 {
        return self.t.serialize(alloc);
    }

    /// Apply the current show-pane-titles preference to every open pane (live
    /// toggle from Settings). Set `tree.setShowPaneTitles` first.
    pub fn applyTitleVisibility(self: *Workspace) void {
        self.t.applyTitleVisibility();
    }

    /// Re-apply the app theme to all terminal panes (best-effort).
    pub fn setTheme(self: *Workspace) void {
        self.t.setTheme();
    }
};
