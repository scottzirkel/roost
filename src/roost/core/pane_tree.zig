//! The pane layout as plain data: a binary tree of splits and role-typed
//! panes, and the decisions Roost makes about it. Which pane lies in a
//! direction, where a closed pane's neighbor moves, which Agent pane a hook
//! means, and how a layout is saved and read back. A window only shows the
//! tree: `tree.zig` with GTK widgets, and the Mac app with AppKit views.
//!
//! `PaneTree(LeafView, SplitView)` makes the tree type. Each node carries the
//! platform's own data in `view` (GTK keeps a pane's widgets there), so one
//! allocation holds both. The platform allocates and frees nodes; the tree
//! only links them.

const std = @import("std");
const Allocator = std.mem.Allocator;

const detect = @import("agent_detect.zig");
const held_text = @import("held_text.zig");
const handoff = @import("handoff.zig");
const hook_msg = @import("hook_msg.zig");
const resume_cmd = @import("resume.zig");

/// The roles a pane can have. To add one, add a variant and its `title`;
/// the platform decides what the pane runs.
pub const Role = enum {
    agent,
    shell,
    git,
    editor,
    /// A file manager: yazi, like the Git pane runs lazygit.
    files,
    scratchpad,

    pub fn title(self: Role) [:0]const u8 {
        return switch (self) {
            .agent => "Agent",
            .shell => "Shell",
            .git => "Git",
            .editor => "Editor",
            .files => "Files",
            .scratchpad => "Scratchpad",
        };
    }

    /// Stable string key used in the saved layout JSON.
    pub fn key(self: Role) []const u8 {
        return @tagName(self);
    }

    pub fn fromKey(s: []const u8) ?Role {
        return std.meta.stringToEnum(Role, s);
    }

    /// Whether a pane with this role can pop up over the layout (see
    /// `PaneTree.popups`). An Agent pane stays in the layout, where its
    /// badge, hooks and saved session are. The Scratchpad is one file, so it
    /// isn't shown twice.
    pub fn popsUp(self: Role) bool {
        return switch (self) {
            .shell, .git, .editor, .files => true,
            .agent, .scratchpad => false,
        };
    }
};

/// The agent's state as an Agent pane's header shows it. `idle` is the resting
/// state (plain "Agent"); hooks and screen reading drive the others.
pub const AgentStatus = enum {
    idle,
    working,
    needs_input,
    done,

    /// The header text for this status.
    pub fn badge(self: AgentStatus) [:0]const u8 {
        return switch (self) {
            .idle => "Agent",
            .working => "Agent — ● working",
            .needs_input => "Agent — 🔔 needs you",
            .done => "Agent — ✓ done",
        };
    }

    /// The status for a detected state, or null when detection was
    /// inconclusive (`.unknown`) and the badge should be left alone.
    pub fn fromDetect(s: detect.State) ?AgentStatus {
        return switch (s) {
            .unknown => null,
            .idle => .idle,
            .working => .working,
            .blocked => .needs_input,
            .done => .done,
        };
    }

    /// The detected state this status stands for, so hook events feed the
    /// same per-pane tracker that screen reading drives.
    pub fn toDetect(self: AgentStatus) detect.State {
        return switch (self) {
            .idle => .idle,
            .working => .working,
            .needs_input => .blocked,
            .done => .done,
        };
    }
};

/// Which way a split divides its space. `horizontal` puts its panes side by
/// side, `vertical` one above the other, as GTK and AppKit both use the words.
pub const Orientation = enum {
    horizontal,
    vertical,

    pub fn key(self: Orientation) []const u8 {
        return @tagName(self);
    }

    pub fn fromKey(s: []const u8) ?Orientation {
        return std.meta.stringToEnum(Orientation, s);
    }

    pub fn flipped(self: Orientation) Orientation {
        return if (self == .horizontal) .vertical else .horizontal;
    }

    /// How to split a pane of this size for a new one: beside it when it's
    /// wider than tall, else below, the way Hyprland's dwindle layout does.
    pub fn longerSide(width: i64, height: i64) Orientation {
        return if (width > height) .horizontal else .vertical;
    }
};

/// A direction for moving focus, swapping and resizing.
pub const Direction = enum {
    left,
    right,
    up,
    down,

    /// The split orientation whose divider moves along this direction.
    pub fn axis(self: Direction) Orientation {
        return switch (self) {
            .left, .right => .horizontal,
            .up, .down => .vertical,
        };
    }

    /// Whether this direction points toward a split's end child (right or
    /// down), which is where the divider moves when resizing.
    pub fn towardEnd(self: Direction) bool {
        return self == .right or self == .down;
    }
};

/// An Agent pane's session: a Claude Code session id, or `resume.last` for
/// an agent without hooks. Kept inline so a leaf needs no extra freeing.
pub const Session = struct {
    buf: [hook_msg.max_session_len]u8 = undefined,
    len: u8 = 0,

    pub fn get(self: *const Session) []const u8 {
        return self.buf[0..self.len];
    }

    /// Ignores an id that isn't one (see `hook_msg.validSession`).
    pub fn set(self: *Session, id: []const u8) void {
        if (!hook_msg.validSession(id)) return;
        @memcpy(self.buf[0..id.len], id);
        self.len = @intCast(id.len);
    }
};

/// A Neovim listen address, kept inline like `Session`. A Unix socket path is
/// at most 108 bytes.
pub const NvimAddr = struct {
    buf: [108]u8 = undefined,
    len: u8 = 0,

    pub fn get(self: *const NvimAddr) []const u8 {
        return self.buf[0..self.len];
    }

    /// An address holding `addr`, or an empty one when it won't fit.
    pub fn of(addr: []const u8) NvimAddr {
        var self: NvimAddr = .{};
        if (addr.len > self.buf.len) return self;
        @memcpy(self.buf[0..addr.len], addr);
        self.len = @intCast(addr.len);
        return self;
    }
};

/// The folder a pane runs in when it isn't the project's: a git worktree, so
/// a second agent doesn't edit the same files as the first, and the panes
/// opened beside it to watch its work. Kept inline like `Session`, with room
/// for the terminating zero the platform's spawn needs.
pub const PaneDir = struct {
    buf: [1024]u8 = undefined,
    len: u16 = 0,

    pub fn get(self: *const PaneDir) []const u8 {
        return self.buf[0..self.len];
    }

    /// The folder, zero-terminated for spawning, or null for the project's.
    pub fn getZ(self: *const PaneDir) ?[:0]const u8 {
        if (self.len == 0) return null;
        return self.buf[0..self.len :0];
    }

    /// Ignores a path that isn't absolute or won't fit.
    pub fn set(self: *PaneDir, path: []const u8) void {
        if (!valid(path)) return;
        @memcpy(self.buf[0..path.len], path);
        self.buf[path.len] = 0;
        self.len = @intCast(path.len);
    }

    /// Whether `path` can be a pane's folder: absolute, with no zero byte,
    /// and short enough to keep.
    pub fn valid(path: []const u8) bool {
        return path.len > 0 and path.len < 1024 and std.fs.path.isAbsolute(path) and
            std.mem.indexOfScalar(u8, path, 0) == null;
    }
};

// --- Saved layouts ----------------------------------------------------------

/// What a saved layout keeps for one pane besides its role.
pub const Saved = struct {
    /// An Agent pane's last session (see `Session`), or "".
    session: []const u8 = "",
    /// A pane's own folder (see `PaneDir`), or "" for the project's.
    dir: []const u8 = "",
    /// The id of a pane whose program runs in the session server (`live`),
    /// to keep it: the program's `ROOST_PANE` and its session's name.
    pane: ?u32 = null,
};

/// A saved layout as read from JSON: the tree, and the pop-ups whose
/// programs run in the session server.
pub const SerLayout = struct {
    root: *SerNode,
    /// Pop-ups in the session server, each with its `pane`, at most one per
    /// role, each a role that pops up. A window brings back the ones whose
    /// programs still run. Saved as `"popups"` on the root object, which an
    /// older build ignores.
    popups: []const SerLeaf = &.{},
};

/// A saved pane: a leaf of the layout, or a pop-up.
pub const SerLeaf = struct {
    role: []const u8,
    /// An Agent pane's last session (see `Session`), or "". Offered for
    /// resuming when the project opens (see `core/resume.zig`).
    session: []const u8 = "",
    /// A pane's own folder (see `PaneDir`), or "".
    dir: []const u8 = "",
    /// See `Saved.pane`.
    pane: ?u32 = null,

    pub fn saved(self: SerLeaf) Saved {
        return .{ .session = self.session, .dir = self.dir, .pane = self.pane };
    }
};

/// A saved layout's tree as read from JSON. Recursive via heap pointers.
/// Strings are kept as read; `PaneTree.build` checks the role and
/// orientation names.
pub const SerNode = union(enum) {
    leaf: SerLeaf,
    split: struct {
        orientation: []const u8, // "horizontal" | "vertical"
        ratio: f64, // start child's share, 0..1
        start: *SerNode,
        end: *SerNode,
    },
};

pub const ParseError = error{Invalid} || Allocator.Error;

/// Parse layout JSON into a `SerLayout` allocated in `arena`, which the
/// caller owns. Walks a generic JSON value, so a malformed file is only an
/// error, never a crash, and the caller falls back to the default layout.
pub fn parse(arena: Allocator, bytes: []const u8) ParseError!*SerLayout {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        bytes,
        .{ .allocate = .alloc_if_needed },
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
    const root = try serFromValue(arena, value);
    const layout = try arena.create(SerLayout);
    layout.* = .{ .root = root, .popups = try popupsFromValue(arena, value.object.get("popups")) };
    return layout;
}

/// The saved pop-ups worth bringing back. One that's broken, isn't in the
/// session server, or repeats a role is dropped: the layout is still good.
fn popupsFromValue(arena: Allocator, value: ?std.json.Value) Allocator.Error![]const SerLeaf {
    const items = switch (value orelse return &.{}) {
        .array => |a| a.items,
        else => return &.{},
    };
    var out: std.ArrayListUnmanaged(SerLeaf) = .empty;
    var seen: std.EnumSet(Role) = .empty;
    for (items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const type_str = stringField(obj, "type") orelse continue;
        if (!std.mem.eql(u8, type_str, "leaf")) continue;
        const leaf = leafFromObject(arena, obj) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => continue,
        };
        const role = Role.fromKey(leaf.role).?;
        if (!role.popsUp() or leaf.pane == null or seen.contains(role)) continue;
        seen.insert(role);
        try out.append(arena, leaf);
    }
    return out.items;
}

fn serFromValue(arena: Allocator, value: std.json.Value) ParseError!*SerNode {
    const obj = switch (value) {
        .object => |o| o,
        else => return error.Invalid,
    };
    const type_str = stringField(obj, "type") orelse return error.Invalid;

    const node = try arena.create(SerNode);
    if (std.mem.eql(u8, type_str, "leaf")) {
        node.* = .{ .leaf = try leafFromObject(arena, obj) };
        return node;
    }
    if (std.mem.eql(u8, type_str, "split")) {
        const orient_str = stringField(obj, "orientation") orelse return error.Invalid;
        _ = Orientation.fromKey(orient_str) orelse return error.Invalid;
        const ratio: f64 = switch (obj.get("ratio") orelse std.json.Value{ .float = 0.5 }) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => 0.5,
        };
        const start = try serFromValue(arena, obj.get("start") orelse return error.Invalid);
        const end = try serFromValue(arena, obj.get("end") orelse return error.Invalid);
        node.* = .{ .split = .{
            .orientation = try arena.dupe(u8, orient_str),
            .ratio = ratio,
            .start = start,
            .end = end,
        } };
        return node;
    }
    return error.Invalid;
}

fn leafFromObject(arena: Allocator, obj: std.json.ObjectMap) ParseError!SerLeaf {
    const role_str = stringField(obj, "role") orelse return error.Invalid;
    // Check the role now so a bad one fails the parse (-> default).
    _ = Role.fromKey(role_str) orelse return error.Invalid;
    // A session that isn't one is dropped, not an error: the layout is
    // still good.
    const session: []const u8 = if (stringField(obj, "session")) |s|
        (if (hook_msg.validSession(s)) try arena.dupe(u8, s) else "")
    else
        "";
    // So is a folder that can't be one: the pane runs in the project's.
    const dir: []const u8 = if (stringField(obj, "dir")) |d|
        (if (PaneDir.valid(d)) try arena.dupe(u8, d) else "")
    else
        "";
    // A pane id that isn't one is dropped too: the pane gets a new id.
    const pane: ?u32 = if (obj.get("pane")) |v| switch (v) {
        .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    } else null;
    return .{ .role = try arena.dupe(u8, role_str), .session = session, .dir = dir, .pane = pane };
}

fn stringField(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (obj.get(name) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// Forget a parsed layout's sessions, pane folders and pop-ups, for a
/// layout that isn't the project's own (the user's default layout): they
/// belong to another project.
pub fn dropSessions(layout: *SerLayout) void {
    dropNodeSessions(layout.root);
    layout.popups = &.{};
}

fn dropNodeSessions(node: *SerNode) void {
    switch (node.*) {
        .leaf => |*l| {
            l.session = "";
            l.dir = "";
            l.pane = null;
        },
        .split => |*sp| {
            dropNodeSessions(sp.start);
            dropNodeSessions(sp.end);
        },
    }
}

/// The highest pane id a parsed layout keeps (`Saved.pane`), its pop-ups'
/// included, or 0. New panes get ids above it, so they never take a kept
/// one.
pub fn maxSavedPane(layout: *const SerLayout) u32 {
    var max = maxNodePane(layout.root);
    for (layout.popups) |p| max = @max(max, p.pane orelse 0);
    return max;
}

fn maxNodePane(node: *const SerNode) u32 {
    return switch (node.*) {
        .leaf => |l| l.pane orelse 0,
        .split => |sp| @max(maxNodePane(sp.start), maxNodePane(sp.end)),
    };
}

/// A parsed layout's Agent sessions, comma-separated in tree order, with an
/// empty slot for an Agent pane that has none. The format a reload queues, so
/// `roost reopen` can resume them without asking.
pub fn savedSessions(layout: *const SerLayout, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var first = true;
    savedSessionsWalk(layout.root, &w, &first) catch return "";
    return w.buffered();
}

fn savedSessionsWalk(node: *const SerNode, w: *std.Io.Writer, first: *bool) std.Io.Writer.Error!void {
    switch (node.*) {
        .leaf => |l| {
            if (!std.mem.eql(u8, l.role, "agent")) return;
            if (!first.*) try w.writeByte(',');
            first.* = false;
            try w.writeAll(l.session);
        },
        .split => |sp| {
            try savedSessionsWalk(sp.start, w, first);
            try savedSessionsWalk(sp.end, w, first);
        },
    }
}

// --- Geometry ---------------------------------------------------------------

/// A rectangle in the unit square, the whole window being 0..1 on each axis
/// (x right, y down).
pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub const unit: Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 };

    fn cx(r: Rect) f64 {
        return r.x + r.w / 2.0;
    }
    fn cy(r: Rect) f64 {
        return r.y + r.h / 2.0;
    }

    /// The (start, end) halves of `rect` for a split with `orientation`,
    /// giving the start child `ratio` of the space.
    pub fn divide(rect: Rect, orientation: Orientation, ratio: f64) struct { Rect, Rect } {
        if (orientation == .horizontal) {
            const lw = rect.w * ratio;
            return .{
                .{ .x = rect.x, .y = rect.y, .w = lw, .h = rect.h },
                .{ .x = rect.x + lw, .y = rect.y, .w = rect.w - lw, .h = rect.h },
            };
        }
        const th = rect.h * ratio;
        return .{
            .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = th },
            .{ .x = rect.x, .y = rect.y + th, .w = rect.w, .h = rect.h - th },
        };
    }
};

fn overlapLen(a0: f64, a1: f64, b0: f64, b1: f64) f64 {
    return @max(0.0, @min(a1, b1) - @max(a0, b0));
}

// --- The tree ---------------------------------------------------------------

pub const BuildError = error{Invalid} || Allocator.Error;

pub fn PaneTree(comptime LeafView: type, comptime SplitView: type) type {
    return struct {
        const Self = @This();

        pub const Node = union(enum) {
            leaf: Leaf,
            split: Split,
        };

        pub const Leaf = struct {
            role: Role,
            /// The pane's `ROOST_PANE`, exported into its terminal so an
            /// agent's hooks can say which pane they came from. Unique within
            /// the process; the platform hands them out.
            id: u32,
            /// Agent-state tracking. Per leaf, so several agents can run side
            /// by side, each with its own badge. Left at its default for every
            /// other role.
            agent: detect.Tracker = .{},
            /// The agent ended with an error, and the pane's shell asks
            /// whether to start it again (`resume.command`). Held text waits
            /// meanwhile: typed into that question, it would answer it.
            stopped: bool = false,
            /// A hook reported for this pane since its agent last started.
            /// Claude's SessionStart hook runs as soon as a resumed
            /// conversation loads, and not at all when there's none to
            /// resume, so a resume that ends without one found nothing.
            heard: bool = false,
            /// The rules for reading this pane's screen, chosen from its
            /// launch command, so panes running different agent CLIs coexist.
            manifest: *const detect.Manifest = &detect.generic,
            /// The Claude Code session in an Agent pane, from its hooks, so a
            /// reload can resume it. Empty until a hook reports one.
            session: Session = .{},
            /// The pane's own folder, such as a worktree, or empty when it
            /// runs in the project's. Never set on a Scratchpad.
            dir: PaneDir = .{},
            /// Its program runs in the window's session server, named by
            /// `id`, so it outlives a reload or a crash of the window
            /// (docs/session-server.md). The id is saved with the layout, so
            /// the next window attaches to the same session.
            live: bool = false,
            /// Where an Editor pane's Neovim listens, so `roost open` can
            /// steer it. Empty for other roles, and when the editor isn't
            /// Neovim.
            nvim: NvimAddr = .{},
            /// Text waiting for an Agent pane's agent to be free; see
            /// `held_text`. The platform frees what's left when the pane
            /// goes.
            held: held_text.Queue = .{},
            /// Start Fresh from Handoff, waiting for the agent to be free
            /// (`handoff.Restart`).
            restart: handoff.Restart = .{},
            view: LeafView,
        };

        pub const Split = struct {
            orientation: Orientation,
            /// The start child's share it was made with. A platform whose
            /// divider moves on its own reads the live share with a `RatioFn`.
            ratio: f64 = 0.5,
            start: *Node,
            end: *Node,
            view: SplitView,
        };

        /// Where a node hangs: the root, or one side of a split.
        pub const Slot = union(enum) {
            root,
            start: *Node,
            end: *Node,
        };

        /// Reads a split's divider as the start child's share, 0..1. Lets the
        /// platform answer with its live divider, which the user may have
        /// dragged since the split was made.
        pub const RatioFn = *const fn (*const Split) f64;

        /// The stored share, for a platform that keeps `ratio` current.
        pub fn storedRatio(split: *const Split) f64 {
            return split.ratio;
        }

        root: *Node,
        /// The focused leaf. Always a leaf in the tree, never a pop-up: while
        /// a pop-up shows it has the keyboard (`active`), and this is the
        /// pane that gets it back.
        focused: *Node,
        /// Set when an Agent pane's session changes, or a pane in the session
        /// server comes or goes, so the platform saves the layout and a crash
        /// can't lose it. Cleared by `takeSessionsChanged`.
        sessions_changed: bool = false,
        /// Panes that pop up over the layout instead of sitting in it, at
        /// most one per role (`Role.popsUp`). They hang outside `root`, so
        /// walking the leaves, numbering panes and saving the layout all skip
        /// them; `byId` still finds them. A hidden one keeps running.
        popups: std.EnumArray(Role, ?*Node) = .initFill(null),
        /// The role of the pop-up showing over the layout, or null.
        shown: ?Role = null,

        /// A tree of `root`, focused on its first leaf.
        pub fn init(root: *Node) Self {
            return .{ .root = root, .focused = firstLeaf(root) };
        }

        // --- Building ---------------------------------------------------

        /// Build the nodes of a saved layout, depth first, start before end.
        /// `factory` makes them, with these methods:
        ///   `leaf(Role, Saved) Allocator.Error!*Node`
        ///   `split(Orientation, start: *Node, end: *Node, ratio: f64) Allocator.Error!*Node`
        ///   `discard(*Node) void`, for a subtree built before a later part
        ///   failed.
        /// Returns error.Invalid for a role or orientation it doesn't know.
        pub fn build(ser: *const SerNode, factory: anytype) BuildError!*Node {
            switch (ser.*) {
                .leaf => |l| {
                    const role = Role.fromKey(l.role) orelse return error.Invalid;
                    return factory.leaf(role, l.saved());
                },
                .split => |s| {
                    const orientation = Orientation.fromKey(s.orientation) orelse return error.Invalid;
                    const start = try build(s.start, factory);
                    errdefer factory.discard(start);
                    const end = try build(s.end, factory);
                    errdefer factory.discard(end);
                    return factory.split(orientation, start, end, std.math.clamp(s.ratio, 0.05, 0.95));
                },
            }
        }

        /// The first-run layout: Agent over Shell beside Git over Scratchpad,
        /// all halves. Its first leaf is the Agent pane.
        pub fn buildDefault(factory: anytype) BuildError!*Node {
            var agent: SerNode = .{ .leaf = .{ .role = "agent" } };
            var shell: SerNode = .{ .leaf = .{ .role = "shell" } };
            var git: SerNode = .{ .leaf = .{ .role = "git" } };
            var scratch: SerNode = .{ .leaf = .{ .role = "scratchpad" } };
            var left: SerNode = .{ .split = .{ .orientation = "vertical", .ratio = 0.5, .start = &agent, .end = &shell } };
            var right: SerNode = .{ .split = .{ .orientation = "vertical", .ratio = 0.5, .start = &git, .end = &scratch } };
            const outer: SerNode = .{ .split = .{ .orientation = "horizontal", .ratio = 0.5, .start = &left, .end = &right } };
            return build(&outer, factory);
        }

        // --- Finding nodes ----------------------------------------------

        /// The split holding `target`, or null when `target` is the root.
        pub fn parentOf(self: *const Self, target: *const Node) ?*Node {
            return parentIn(self.root, target);
        }

        fn parentIn(node: *Node, target: *const Node) ?*Node {
            switch (node.*) {
                .leaf => return null,
                .split => |*s| {
                    if (s.start == target or s.end == target) return node;
                    return parentIn(s.start, target) orelse parentIn(s.end, target);
                },
            }
        }

        /// Where `node` hangs in the tree.
        pub fn slotOf(self: *const Self, node: *const Node) Slot {
            const parent = self.parentOf(node) orelse return .root;
            return if (parent.split.start == node) .{ .start = parent } else .{ .end = parent };
        }

        /// The node hanging in `slot`.
        pub fn atSlot(self: *const Self, slot: Slot) *Node {
            return switch (slot) {
                .root => self.root,
                .start => |p| p.split.start,
                .end => |p| p.split.end,
            };
        }

        /// Hang `node` in `slot`, replacing what was there. Only links: the
        /// caller frees whatever it replaced.
        pub fn place(self: *Self, slot: Slot, node: *Node) void {
            switch (slot) {
                .root => self.root = node,
                .start => |p| p.split.start = node,
                .end => |p| p.split.end = node,
            }
        }

        /// Whether `target` is in the tree. Guards against a reference to a
        /// pane that has since closed.
        pub fn contains(self: *const Self, target: *const Node) bool {
            return containsIn(self.root, target);
        }

        fn containsIn(node: *Node, target: *const Node) bool {
            if (node == target) return true;
            return switch (node.*) {
                .leaf => false,
                .split => |*s| containsIn(s.start, target) or containsIn(s.end, target),
            };
        }

        /// The first leaf in tree order under `node`.
        pub fn firstLeaf(node: *Node) *Node {
            var cur = node;
            while (cur.* == .split) cur = cur.split.start;
            return cur;
        }

        /// The last leaf in tree order under `node`.
        pub fn lastLeaf(node: *Node) *Node {
            var cur = node;
            while (cur.* == .split) cur = cur.split.end;
            return cur;
        }

        /// Walks the leaves in tree order: left to right, top to bottom, the
        /// order Alt+1..9 numbers them. Don't change the tree while walking.
        pub const LeafIterator = struct {
            tree: *const Self,
            next_leaf: ?*Node,

            pub fn next(it: *LeafIterator) ?*Node {
                const cur = it.next_leaf orelse return null;
                it.next_leaf = it.tree.leafAfter(cur);
                return cur;
            }
        };

        pub fn leaves(self: *const Self) LeafIterator {
            return .{ .tree = self, .next_leaf = firstLeaf(self.root) };
        }

        /// The leaf after `leaf` in tree order, or null at the end. Climbs to
        /// the nearest split `leaf` is a start child of. Pane trees are small,
        /// so finding each parent from the root costs nothing worth keeping
        /// parent links for.
        fn leafAfter(self: *const Self, leaf: *const Node) ?*Node {
            var child = leaf;
            while (self.parentOf(child)) |p| {
                if (p.split.start == child) return firstLeaf(p.split.end);
                child = p;
            }
            return null;
        }

        /// The leaf at `index` in tree order (0-based), or null past the end.
        pub fn leafAt(self: *const Self, index: usize) ?*Node {
            var it = self.leaves();
            var i: usize = 0;
            while (it.next()) |n| : (i += 1) {
                if (i == index) return n;
            }
            return null;
        }

        pub fn leafCount(self: *const Self) usize {
            var it = self.leaves();
            var n: usize = 0;
            while (it.next()) |_| n += 1;
            return n;
        }

        /// The first leaf in tree order with `role`, or null.
        pub fn firstOfRole(self: *const Self, role: Role) ?*Node {
            var it = self.leaves();
            while (it.next()) |n| {
                if (n.leaf.role == role) return n;
            }
            return null;
        }

        /// The leaf whose `id` is `id`, in the layout or a pop-up, or null.
        pub fn byId(self: *const Self, id: u32) ?*Node {
            var it = self.leaves();
            while (it.next()) |n| {
                if (n.leaf.id == id) return n;
            }
            for (self.popups.values) |p| {
                const n = p orelse continue;
                if (n.leaf.id == id) return n;
            }
            return null;
        }

        // --- Pop-ups ----------------------------------------------------

        /// The pop-up showing, or null.
        pub fn shownPopup(self: *const Self) ?*Node {
            const role = self.shown orelse return null;
            return self.popups.get(role);
        }

        /// The pane that has the keyboard: the pop-up showing, else
        /// `focused`.
        pub fn active(self: *const Self) *Node {
            return self.shownPopup() orelse self.focused;
        }

        /// Whether `node` is a pop-up, showing or hidden.
        pub fn isPopup(self: *const Self, node: *const Node) bool {
            if (node.* != .leaf) return false;
            return self.popups.get(node.leaf.role) == node;
        }

        /// What the pop-up key for a role does (see `planPopup`).
        pub const PopupKey = enum {
            /// Nothing: the role doesn't pop up.
            none,
            /// Hide the pop-up showing, which is this role's.
            hide,
            /// Show the role's hidden pop-up, hiding any other.
            show,
            /// Open a new pop-up for the role, hiding any other.
            open,
        };

        /// What the pop-up key for `role` does. It toggles: it hides the
        /// role's pop-up when it's showing, and shows it, or opens one, when
        /// it isn't.
        pub fn planPopup(self: *const Self, role: Role) PopupKey {
            if (!role.popsUp()) return .none;
            if (self.shown == role) return .hide;
            return if (self.popups.get(role) != null) .show else .open;
        }

        /// Keep `node`, a new leaf outside the layout, as its role's pop-up,
        /// and show it. The role must pop up and have no pop-up yet.
        pub fn addPopup(self: *Self, node: *Node) void {
            self.keepPopup(node);
            self.shown = node.leaf.role;
        }

        /// Keep `node`, a new leaf outside the layout, as its role's pop-up,
        /// hidden: one a saved layout brings back. The role must pop up and
        /// have no pop-up yet.
        pub fn keepPopup(self: *Self, node: *Node) void {
            const role = node.leaf.role;
            std.debug.assert(role.popsUp() and self.popups.get(role) == null);
            self.popups.set(role, node);
        }

        /// Show `role`'s pop-up, hiding any other. No-op when it has none.
        pub fn showPopup(self: *Self, role: Role) void {
            if (self.popups.get(role) != null) self.shown = role;
        }

        /// Hide the pop-up showing, and return it, or null when none was.
        /// It keeps running.
        pub fn hidePopup(self: *Self) ?*Node {
            defer self.shown = null;
            return self.shownPopup();
        }

        /// Forget `node` as a pop-up, as it closes or docks into the layout.
        /// Returns whether it was showing. No-op for a pane that isn't one.
        pub fn removePopup(self: *Self, node: *const Node) bool {
            if (!self.isPopup(node)) return false;
            const role = node.leaf.role;
            self.popups.set(role, null);
            if (self.shown != role) return false;
            self.shown = null;
            return true;
        }

        /// What the float key does, like Hyprland's togglefloating.
        pub const Float = union(enum) {
            /// Nothing (see `planFloat`).
            none,
            /// Dock this pop-up, the one showing, into the layout beside the
            /// focused pane.
            dock: *Node,
            /// Take this pane, the focused one, out of the layout and make it
            /// its role's pop-up (`floatLeaf`).
            float: *Node,
        };

        /// What the float key does. With a pop-up showing, it docks it.
        /// Otherwise it floats the focused pane, unless its role doesn't pop
        /// up, the role has a pop-up already, or it's the only pane.
        pub fn planFloat(self: *const Self) Float {
            if (self.shownPopup()) |p| return .{ .dock = p };
            const f = self.focused;
            if (f.* != .leaf or f == self.root) return .none;
            const role = f.leaf.role;
            if (!role.popsUp() or self.popups.get(role) != null) return .none;
            return .{ .float = f };
        }

        /// Take `leaf` out of the layout, so its sibling fills its space, and
        /// make it its role's pop-up, showing. Focus in the layout moves to
        /// the sibling's first pane if `leaf` had it. Null, with nothing
        /// changed, when `planFloat` wouldn't float it.
        pub fn floatLeaf(self: *Self, leaf: *Node) ?Removed {
            if (leaf.* != .leaf) return null;
            const role = leaf.leaf.role;
            if (!role.popsUp() or self.popups.get(role) != null) return null;
            const removed = self.removeLeaf(leaf) orelse return null;
            self.addPopup(leaf);
            return removed;
        }

        // --- Agents -----------------------------------------------------

        /// The Agent pane a hook's `ROOST_PANE` names. Null when that pane is
        /// gone, or isn't an Agent pane (an agent run in a Shell pane): those
        /// panes have no badge, and guessing would repaint some other agent's.
        /// A null `pane`, from a pane an older Roost build spawned, means the
        /// first Agent pane.
        pub fn agentFor(self: *const Self, pane: ?u32) ?*Node {
            const node = if (pane) |id| self.byId(id) else self.firstOfRole(.agent);
            const n = node orelse return null;
            return if (n.leaf.role == .agent) n else null;
        }

        /// Record a status an agent's hook reported, on the pane it came from
        /// (see `agentFor`). Returns that pane, for the platform to repaint
        /// its badge, or null when no badge changes. Marks the pane as hook
        /// driven, which stops screen reading from second-guessing it: an
        /// agent that says what it's doing outranks us reading its footer.
        pub fn reportStatus(self: *Self, pane: ?u32, status: AgentStatus) ?*Node {
            const node = self.agentFor(pane) orelse return null;
            node.leaf.agent.report(status.toDetect());
            // A hook ran, so an agent runs again.
            node.leaf.stopped = false;
            node.leaf.heard = true;
            return node;
        }

        /// The program in Agent pane `pane` took back all it said about
        /// what it's doing (program status, OSC 7501): the pane reads its
        /// screen again, as a new pane does. Returns that pane, for the
        /// platform to repaint its badge, or null when it isn't an Agent
        /// pane.
        pub fn forgetStatus(self: *Self, pane: u32) ?*Node {
            const node = self.agentFor(pane) orelse return null;
            node.leaf.agent = .{};
            return node;
        }

        /// The agent in this Agent pane ended with an error, and the pane
        /// asks whether to start it again (`resume.command`). Nothing runs
        /// there now, so what its hooks last said no longer holds: the pane
        /// starts over as a new one would, idle and read from its screen
        /// until the agent's hooks report again. Held text waits until
        /// `agentRestarting`. Returns the pane, whose session is the
        /// conversation to pick back up, and whether its hooks reported
        /// since the agent started; or null when it isn't an Agent pane.
        pub fn agentStopped(self: *Self, pane: u32) ?Stopped {
            const node = self.byId(pane) orelse return null;
            if (node.leaf.role != .agent) return null;
            const heard = node.leaf.heard;
            node.leaf.agent = .{};
            node.leaf.stopped = true;
            node.leaf.heard = false;
            return .{ .node = node, .heard = heard };
        }

        pub const Stopped = struct { node: *Node, heard: bool };

        /// The agent starts again, after `agentStopped`: held text can go
        /// to it once it's free, and its hooks count from now.
        pub fn agentRestarting(self: *Self, pane: u32) void {
            const node = self.byId(pane) orelse return;
            if (node.leaf.role != .agent) return;
            node.leaf.stopped = false;
            node.leaf.heard = false;
        }

        /// Remember the Claude session an Agent pane's hooks reported. The
        /// latest wins: `/clear` starts a new one.
        pub fn setAgentSession(self: *Self, pane: ?u32, session: []const u8) void {
            const node = self.agentFor(pane) orelse return;
            node.leaf.stopped = false;
            node.leaf.heard = true;
            if (std.mem.eql(u8, node.leaf.session.get(), session)) return;
            node.leaf.session.set(session);
            self.sessions_changed = true;
        }

        /// The folder of the pane with this id: its own (see `PaneDir`), or ""
        /// for the project's, also when there's no such pane.
        pub fn dirOf(self: *const Self, pane: u32) []const u8 {
            const node = self.byId(pane) orelse return "";
            return node.leaf.dir.get();
        }

        /// Mark an Agent pane as having a conversation to continue, for an
        /// agent whose hooks don't name its session: the platform calls it
        /// once screen reading sees the agent working. The pane then picks
        /// the conversation up with the agent's continue-the-last flag
        /// (`resume.last`). A session a hook names later replaces it.
        pub fn noteConversation(self: *Self, node: *Node) void {
            if (node.leaf.role != .agent or node.leaf.session.len > 0) return;
            node.leaf.session.set(resume_cmd.last);
            self.sessions_changed = true;
        }

        /// Whether an Agent pane's session changed since the last call.
        pub fn takeSessionsChanged(self: *Self) bool {
            defer self.sessions_changed = false;
            return self.sessions_changed;
        }

        /// Every Agent pane's session in tree order, comma-separated, for a
        /// reload to resume. Empty entries for panes without one; "" when no
        /// pane has one.
        pub fn agentSessions(self: *const Self, buf: []u8) []const u8 {
            var w: std.Io.Writer = .fixed(buf);
            var first = true;
            var any = false;
            var it = self.leaves();
            while (it.next()) |n| {
                const l = &n.leaf;
                if (l.role != .agent) continue;
                if (!first) w.writeByte(',') catch return "";
                first = false;
                w.writeAll(l.session.get()) catch return "";
                any = any or l.session.len > 0;
            }
            return if (any) w.buffered() else "";
        }

        /// The state across all Agent panes that most wants the user
        /// (blocked > done > working > idle), or `.unknown` with no Agent
        /// pane. Drives the window title's rollup.
        pub fn agentAttention(self: *const Self) detect.State {
            var best: detect.State = .unknown;
            var it = self.leaves();
            while (it.next()) |n| {
                const l = &n.leaf;
                if (l.role != .agent) continue;
                if (l.agent.state.attention() > best.attention()) best = l.agent.state;
            }
            return best;
        }

        /// What the agent behind `agentAttention` is working on, from its
        /// title (`detect.titleTask`), or "" when it doesn't say. Of the
        /// Agent panes in the most urgent state, the first that names a task,
        /// so the task and the state describe the same agent. `titleOf` gives
        /// a pane's current title; the task borrows from it.
        pub fn agentTask(
            self: *const Self,
            ctx: anytype,
            comptime titleOf: fn (@TypeOf(ctx), *Leaf) []const u8,
        ) []const u8 {
            var best: detect.State = .unknown;
            var task: []const u8 = "";
            var it = self.leaves();
            while (it.next()) |n| {
                const l = &n.leaf;
                if (l.role != .agent) continue;
                const rank = l.agent.state.attention();
                if (rank < best.attention()) continue;
                if (rank == best.attention() and task.len > 0) continue;
                best = l.agent.state;
                task = detect.titleTask(l.manifest, titleOf(ctx, l)) orelse "";
            }
            return task;
        }

        // --- Direction --------------------------------------------------

        /// Where `target` sits in the window, from each split's share as
        /// `ratio` reads it. Null when it isn't in the tree.
        pub fn rectOf(self: *const Self, target: *const Node, ratio: RatioFn) ?Rect {
            return rectIn(self.root, target, Rect.unit, ratio);
        }

        fn rectIn(node: *Node, target: *const Node, rect: Rect, ratio: RatioFn) ?Rect {
            if (node == target) return rect;
            switch (node.*) {
                .leaf => return null,
                .split => |*s| {
                    const a, const b = rect.divide(s.orientation, ratio(s));
                    return rectIn(s.start, target, a, ratio) orelse rectIn(s.end, target, b, ratio);
                },
            }
        }

        /// The pane `dir` points at from the focused one, Hyprland style, or
        /// null at an edge. Of the panes whose center lies past the focused
        /// pane's center in `dir`, it picks the one overlapping it most on the
        /// other axis, then the nearest. So moving right from the bottom-left
        /// pane lands on the bottom-right one, not the top-right. Moving focus
        /// and swapping both use it, so they agree on "the pane that way".
        pub fn inDirection(self: *const Self, dir: Direction, ratio: RatioFn) ?*Node {
            const from = self.focused;
            if (from.* != .leaf) return null;
            const from_rect = self.rectOf(from, ratio) orelse return null;
            var search: Search = .{ .dir = dir, .from = from_rect, .from_node = from };
            search.walk(self.root, Rect.unit, ratio);
            return search.best;
        }

        /// The running pick for `inDirection`: the best leaf so far and the
        /// scores that beat it.
        const Search = struct {
            dir: Direction,
            from: Rect,
            from_node: *const Node,
            best: ?*Node = null,
            best_overlap: f64 = -1,
            best_axial: f64 = 0,
            best_perp: f64 = 0,

            fn walk(s: *Search, node: *Node, rect: Rect, ratio: RatioFn) void {
                switch (node.*) {
                    .leaf => s.consider(node, rect),
                    .split => |*sp| {
                        const a, const b = rect.divide(sp.orientation, ratio(sp));
                        s.walk(sp.start, a, ratio);
                        s.walk(sp.end, b, ratio);
                    },
                }
            }

            fn consider(s: *Search, node: *Node, r: Rect) void {
                if (node == s.from_node) return;
                const f = s.from;
                const eps = 1e-6;

                var axial: f64 = undefined;
                var overlap: f64 = undefined;
                var perp: f64 = undefined;
                switch (s.dir) {
                    .left, .right => {
                        // Must be ahead on x; overlap counts on y.
                        if (s.dir == .right) {
                            if (r.cx() <= f.cx() + eps) return;
                            axial = r.cx() - f.cx();
                        } else {
                            if (r.cx() >= f.cx() - eps) return;
                            axial = f.cx() - r.cx();
                        }
                        overlap = overlapLen(f.y, f.y + f.h, r.y, r.y + r.h);
                        perp = @abs(r.cy() - f.cy());
                    },
                    .up, .down => {
                        // Must be ahead on y; overlap counts on x.
                        if (s.dir == .down) {
                            if (r.cy() <= f.cy() + eps) return;
                            axial = r.cy() - f.cy();
                        } else {
                            if (r.cy() >= f.cy() - eps) return;
                            axial = f.cy() - r.cy();
                        }
                        overlap = overlapLen(f.x, f.x + f.w, r.x, r.x + r.w);
                        perp = @abs(r.cx() - f.cx());
                    },
                }

                // Most overlap on the other axis wins, then the nearest along
                // the axis, then the nearest center across it.
                const better = if (s.best == null)
                    true
                else if (overlap > s.best_overlap + eps)
                    true
                else if (overlap < s.best_overlap - eps)
                    false
                else if (axial < s.best_axial - eps)
                    true
                else if (axial > s.best_axial + eps)
                    false
                else
                    perp < s.best_perp;

                if (better) {
                    s.best = node;
                    s.best_overlap = overlap;
                    s.best_axial = axial;
                    s.best_perp = perp;
                }
            }
        };

        /// The nearest split above `node` with `orientation`: the divider a
        /// keyboard resize moves. Null when the pane already spans that axis.
        pub fn ancestorSplit(self: *const Self, node: *const Node, orientation: Orientation) ?*Node {
            var child = node;
            while (self.parentOf(child)) |p| {
                if (p.split.orientation == orientation) return p;
                child = p;
            }
            return null;
        }

        // --- Changing the tree ------------------------------------------

        /// What closing a leaf did. The platform frees `leaf` and `parent`
        /// and shows `sibling` in `slot`, where `parent` used to hang.
        pub const Removed = struct {
            parent: *Node,
            sibling: *Node,
            slot: Slot,
            /// Whether the closed leaf had focus. If so, focus moved to the
            /// first leaf of `sibling`, and the platform should focus it.
            refocus: bool,
        };

        /// Take `leaf` out: its sibling takes the parent split's place. Null
        /// when `leaf` is the last pane, which leaves the tree as it was.
        /// Focus moves only if `leaf` had it, so a background pane closing
        /// never pulls focus away from where the user is typing.
        pub fn removeLeaf(self: *Self, leaf: *Node) ?Removed {
            const parent = self.parentOf(leaf) orelse return null;
            const sibling = if (parent.split.start == leaf) parent.split.end else parent.split.start;
            const slot = self.slotOf(parent);
            self.place(slot, sibling);
            const refocus = self.focused == leaf;
            if (refocus) self.focused = firstLeaf(sibling);
            return .{ .parent = parent, .sibling = sibling, .slot = slot, .refocus = refocus };
        }

        /// Swap two leaves' places. Leaves the focus pointer alone, so it
        /// travels with the pane it was on.
        pub fn swap(self: *Self, a: *Node, b: *Node) void {
            if (a == b) return;
            const slot_a = self.slotOf(a);
            const slot_b = self.slotOf(b);
            self.place(slot_a, b);
            self.place(slot_b, a);
        }

        /// Turn `split` between side by side and one above the other.
        pub fn flip(split: *Node) void {
            split.split.orientation = split.split.orientation.flipped();
        }

        // --- Moving a pane ----------------------------------------------

        /// What moving the focused pane does (see `planMove`).
        pub const Move = union(enum) {
            /// Nothing: it's the only pane, or it already runs along that
            /// whole edge.
            none,
            /// Trade places with this pane, its sibling in the same split.
            swap: *Node,
            /// Take the pane out and hang it in a new split (`rehang`).
            rehang: Rehang,
        };

        /// Where `rehang` puts a pane.
        pub const Rehang = struct {
            /// The pane it goes beside, or null for the whole layout, which
            /// puts it along an edge of the window.
            beside: ?*Node,
            orientation: Orientation,
            /// Whether the moved pane takes the start side (left or top).
            first: bool,
            /// The moved pane's share of the new split.
            share: f64,
        };

        /// What moving the focused pane toward `dir` does, like Hyprland's
        /// movewindow. Unlike a swap, the layout changes shape around it.
        ///
        /// - Into the pane that way (`inDirection`): that pane splits along
        ///   its longer side. Along the move, the moved pane takes the near
        ///   half; across it, the half on its own side. So the bottom-right
        ///   pane moved left into a full-height pane lands below it.
        /// - Into its own sibling, it just trades places with it.
        /// - With no pane beside it that way, it runs along that whole edge of
        ///   the window, up to half of it.
        ///
        /// `aspect` is the window's width over its height, so the longer side
        /// is the one on screen.
        pub fn planMove(self: *const Self, dir: Direction, ratio: RatioFn, aspect: f64) Move {
            const from = self.focused;
            if (from.* != .leaf) return .none;
            const parent = self.parentOf(from) orelse return .none;
            const f = self.rectOf(from, ratio) orelse return .none;
            const eps = 1e-6;

            // A pane that way, and beside this one rather than only diagonal
            // to it: a pane overlapping it on the other axis.
            if (self.inDirection(dir, ratio)) |to| {
                const r = self.rectOf(to, ratio).?;
                const beside = switch (dir.axis()) {
                    .horizontal => overlapLen(f.y, f.y + f.h, r.y, r.y + r.h),
                    .vertical => overlapLen(f.x, f.x + f.w, r.x, r.x + r.w),
                };
                if (beside > eps) {
                    if (parent.split.start == to or parent.split.end == to) return .{ .swap = to };
                    const o: Orientation = if (r.w * aspect > r.h) .horizontal else .vertical;
                    const first = if (o == dir.axis())
                        dir.towardEnd()
                    else if (o == .horizontal)
                        f.cx() < r.cx() - eps
                    else
                        f.cy() < r.cy() - eps;
                    return .{ .rehang = .{ .beside = to, .orientation = o, .first = first, .share = 0.5 } };
                }
            }

            // Nothing beside it that way: run along that edge, unless it
            // already does.
            const spans = switch (dir.axis()) {
                .horizontal => f.h >= 1 - eps,
                .vertical => f.w >= 1 - eps,
            };
            const at_edge = switch (dir) {
                .left => f.x <= eps,
                .right => f.x + f.w >= 1 - eps,
                .up => f.y <= eps,
                .down => f.y + f.h >= 1 - eps,
            };
            if (spans and at_edge) return .none;
            const extent = if (dir.axis() == .horizontal) f.w else f.h;
            return .{ .rehang = .{
                .beside = null,
                .orientation = dir.axis(),
                .first = !dir.towardEnd(),
                .share = std.math.clamp(extent, 0.2, 0.5),
            } };
        }

        /// What `rehang` changed, for the platform to show.
        pub const Rehung = struct {
            /// The pane's old split, reused: it now holds the pane and
            /// `target`, and hangs in `slot`, where `target` was.
            split: *Node,
            target: *Node,
            slot: Slot,
            /// The pane's old sibling, which now hangs in `collapsed`, where
            /// the old split was.
            sibling: *Node,
            collapsed: Slot,
        };

        /// Do a `Rehang` planned for `leaf`, which isn't the root: take it
        /// out, so its sibling takes its split's place, then hang that split
        /// where the target was, holding the target and `leaf`. Reusing the
        /// split means nothing is made or freed. Focus stays on `leaf` if it
        /// had it.
        pub fn rehang(self: *Self, leaf: *Node, plan: Rehang) Rehung {
            const had_focus = self.focused == leaf;
            const removed = self.removeLeaf(leaf).?;
            const target = plan.beside orelse self.root;
            const slot = self.slotOf(target);
            const s = &removed.parent.split;
            s.orientation = plan.orientation;
            s.ratio = if (plan.first) plan.share else 1 - plan.share;
            s.start = if (plan.first) leaf else target;
            s.end = if (plan.first) target else leaf;
            self.place(slot, removed.parent);
            if (had_focus) self.focused = leaf;
            return .{
                .split = removed.parent,
                .target = target,
                .slot = slot,
                .sibling = removed.sibling,
                .collapsed = removed.slot,
            };
        }

        // --- Saving -----------------------------------------------------

        /// Write the tree as layout JSON, with each split's share as `ratio`
        /// reads it, so the saved layout matches what's on screen. Pop-ups
        /// in the session server go in the root object's `"popups"`, so a
        /// window started after a reload or a crash finds their sessions.
        pub fn writeJson(self: *const Self, w: *std.Io.Writer, ratio: RatioFn) std.Io.Writer.Error!void {
            try writeNodeOpen(w, self.root, ratio);
            var first = true;
            for (self.popups.values) |p| {
                const n = p orelse continue;
                if (!n.leaf.live) continue;
                try w.writeAll(if (first) ",\"popups\":[" else ",");
                first = false;
                try writeNode(w, n, ratio);
            }
            if (!first) try w.writeAll("]");
            try w.writeAll("}");
        }

        fn writeNode(w: *std.Io.Writer, node: *const Node, ratio: RatioFn) std.Io.Writer.Error!void {
            try writeNodeOpen(w, node, ratio);
            try w.writeAll("}");
        }

        /// `writeNode` without the closing brace, so the root can take more.
        fn writeNodeOpen(w: *std.Io.Writer, node: *const Node, ratio: RatioFn) std.Io.Writer.Error!void {
            switch (node.*) {
                .leaf => |*l| {
                    try w.print("{{\"type\":\"leaf\",\"role\":\"{s}\"", .{l.role.key()});
                    // A session id is letters, digits and dashes, so it needs
                    // no JSON escaping; a folder might.
                    const session = l.session.get();
                    if (l.role == .agent and session.len > 0) try w.print(",\"session\":\"{s}\"", .{session});
                    if (l.dir.len > 0) {
                        try w.writeAll(",\"dir\":");
                        try std.json.Stringify.value(l.dir.get(), .{}, w);
                    }
                    if (l.live) try w.print(",\"pane\":{d}", .{l.id});
                },
                .split => |*s| {
                    try w.print(
                        "{{\"type\":\"split\",\"orientation\":\"{s}\",\"ratio\":{d:.4},\"start\":",
                        .{ s.orientation.key(), ratio(s) },
                    );
                    try writeNode(w, s.start, ratio);
                    try w.writeAll(",\"end\":");
                    try writeNode(w, s.end, ratio);
                },
            }
        }
    };
}

// --- Tests ------------------------------------------------------------------

const testing = std.testing;
const T = PaneTree(void, void);

/// Makes plain nodes for tests, numbering leaves 1, 2, 3, ... as it goes.
const TestFactory = struct {
    alloc: Allocator,
    next_id: u32 = 1,
    /// Fail with OutOfMemory on this leaf number, to test cleanup.
    fail_at: ?u32 = null,

    fn leaf(f: *TestFactory, role: Role, saved: Saved) Allocator.Error!*T.Node {
        if (f.fail_at) |n| if (n == f.next_id) return error.OutOfMemory;
        const n = try f.alloc.create(T.Node);
        n.* = .{ .leaf = .{ .role = role, .id = f.next_id, .view = {} } };
        n.leaf.session.set(saved.session);
        n.leaf.dir.set(saved.dir);
        if (saved.pane) |id| {
            n.leaf.id = id;
            n.leaf.live = true;
        }
        f.next_id += 1;
        return n;
    }

    fn split(f: *TestFactory, o: Orientation, start: *T.Node, end: *T.Node, ratio: f64) Allocator.Error!*T.Node {
        const n = try f.alloc.create(T.Node);
        n.* = .{ .split = .{ .orientation = o, .ratio = ratio, .start = start, .end = end, .view = {} } };
        return n;
    }

    fn discard(f: *TestFactory, node: *T.Node) void {
        freeTree(f.alloc, node);
    }
};

fn freeTree(alloc: Allocator, node: *T.Node) void {
    if (node.* == .split) {
        freeTree(alloc, node.split.start);
        freeTree(alloc, node.split.end);
    }
    alloc.destroy(node);
}

fn defaultTree(f: *TestFactory) !T {
    return T.init(try T.buildDefault(f));
}

fn roles(t: *const T, buf: []Role) []Role {
    var it = t.leaves();
    var i: usize = 0;
    while (it.next()) |n| : (i += 1) buf[i] = n.leaf.role;
    return buf[0..i];
}

test "the default layout: Agent and Shell beside Git and Scratchpad, focus on Agent" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);

    var buf: [8]Role = undefined;
    try testing.expectEqualSlices(Role, &.{ .agent, .shell, .git, .scratchpad }, roles(&t, &buf));
    try testing.expectEqual(Role.agent, t.focused.leaf.role);
    try testing.expectEqual(@as(usize, 4), t.leafCount());
    try testing.expectEqual(Orientation.horizontal, t.root.split.orientation);
    // Leaves are made in tree order, so ids follow it.
    try testing.expectEqual(@as(u32, 3), t.byId(3).?.leaf.id);
    try testing.expectEqual(Role.git, t.byId(3).?.leaf.role);
    try testing.expectEqual(Role.git, t.leafAt(2).?.leaf.role);
    try testing.expect(t.leafAt(4) == null);
}

test "moving focus keeps the position on the other axis" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);
    const ratio = T.storedRatio;

    // Agent (top left): right is Git, down is Shell, nothing left or up.
    try testing.expectEqual(Role.git, t.inDirection(.right, ratio).?.leaf.role);
    try testing.expectEqual(Role.shell, t.inDirection(.down, ratio).?.leaf.role);
    try testing.expect(t.inDirection(.left, ratio) == null);
    try testing.expect(t.inDirection(.up, ratio) == null);

    // Shell (bottom left): right is the Scratchpad, not Git.
    t.focused = t.firstOfRole(.shell).?;
    try testing.expectEqual(Role.scratchpad, t.inDirection(.right, ratio).?.leaf.role);
    try testing.expectEqual(Role.agent, t.inDirection(.up, ratio).?.leaf.role);
}

test "moving focus picks the pane overlapping most, then the nearest" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    // Agent fills the left half. The right half has a short Git pane on
    // top (30%) and Editor | Files below it.
    const agent = try f.leaf(.agent, .{});
    const git = try f.leaf(.git, .{});
    const editor = try f.leaf(.editor, .{});
    const files = try f.leaf(.files, .{});
    const bottom = try f.split(.horizontal, editor, files, 0.5);
    const right = try f.split(.vertical, git, bottom, 0.3);
    var t = T.init(try f.split(.horizontal, agent, right, 0.5));
    defer freeTree(testing.allocator, t.root);

    // From Agent, right: Editor and Files overlap it more than Git does,
    // and Editor is nearer.
    try testing.expectEqual(editor, t.inDirection(.right, T.storedRatio).?);
    // From Files, left is Editor (nearest), not Agent.
    t.focused = files;
    try testing.expectEqual(editor, t.inDirection(.left, T.storedRatio).?);
    // From Editor, up is Git.
    t.focused = editor;
    try testing.expectEqual(git, t.inDirection(.up, T.storedRatio).?);
}

test "a dragged divider changes what lies in a direction" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    // Agent fills the left half. The right column's divider sits at 0.9,
    // so Shell is a thin strip below Git.
    const agent = try f.leaf(.agent, .{});
    const git = try f.leaf(.git, .{});
    const shell = try f.leaf(.shell, .{});
    var t = T.init(try f.split(.horizontal, agent, try f.split(.vertical, git, shell, 0.9), 0.5));
    defer freeTree(testing.allocator, t.root);

    try testing.expectEqual(git, t.inDirection(.right, T.storedRatio).?);
    t.focused = shell;
    try testing.expectEqual(agent, t.inDirection(.left, T.storedRatio).?);
    try testing.expectEqual(git, t.inDirection(.up, T.storedRatio).?);
    const rect = t.rectOf(shell, T.storedRatio).?;
    try testing.expectApproxEqAbs(@as(f64, 0.9), rect.y, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.5), rect.x, 1e-9);
}

test "closing a pane promotes its sibling and moves focus only if it had it" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);

    // Close Shell while Agent has focus: Agent takes the left column's place,
    // and focus stays put.
    const shell = t.firstOfRole(.shell).?;
    const agent = t.firstOfRole(.agent).?;
    const r = t.removeLeaf(shell).?;
    try testing.expect(!r.refocus);
    try testing.expectEqual(agent, r.sibling);
    try testing.expectEqual(agent, t.root.split.start);
    try testing.expectEqual(agent, t.focused);
    testing.allocator.destroy(r.parent);
    testing.allocator.destroy(shell);

    // Close the focused Agent: the right column becomes the root, and focus
    // moves to its first leaf, Git.
    const r2 = t.removeLeaf(agent).?;
    try testing.expect(r2.refocus);
    try testing.expect(r2.slot == .root);
    try testing.expectEqual(r2.sibling, t.root);
    try testing.expectEqual(Role.git, t.focused.leaf.role);
    testing.allocator.destroy(r2.parent);
    testing.allocator.destroy(agent);

    var buf: [8]Role = undefined;
    try testing.expectEqualSlices(Role, &.{ .git, .scratchpad }, roles(&t, &buf));

    // Down to one pane, which can't close.
    const scratch = t.firstOfRole(.scratchpad).?;
    const r3 = t.removeLeaf(scratch).?;
    testing.allocator.destroy(r3.parent);
    testing.allocator.destroy(scratch);
    try testing.expect(t.removeLeaf(t.root) == null);
    try testing.expectEqual(@as(usize, 1), t.leafCount());
}

test "swapping panes, as siblings and across columns" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);
    var buf: [8]Role = undefined;

    const agent = t.firstOfRole(.agent).?;
    const shell = t.firstOfRole(.shell).?;
    t.swap(agent, shell);
    try testing.expectEqualSlices(Role, &.{ .shell, .agent, .git, .scratchpad }, roles(&t, &buf));
    try testing.expectEqual(agent, t.focused);

    const scratch = t.firstOfRole(.scratchpad).?;
    t.swap(agent, scratch);
    try testing.expectEqualSlices(Role, &.{ .shell, .scratchpad, .git, .agent }, roles(&t, &buf));
    try testing.expectEqual(Role.agent, t.leafAt(3).?.leaf.role);
}

/// Plan a move of the focused pane in a 16:9 window and do it, as the
/// platform would.
fn moveFocusedPane(t: *T, dir: Direction) T.Move {
    const plan = t.planMove(dir, T.storedRatio, 16.0 / 9.0);
    switch (plan) {
        .none => {},
        .swap => |to| t.swap(t.focused, to),
        .rehang => |r| _ = t.rehang(t.focused, r),
    }
    return plan;
}

test "moving a pane into its neighbor splits the neighbor, then swaps within it" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);
    var buf: [8]Role = undefined;

    // The Scratchpad (bottom right) moves left into Shell. A quarter of a
    // 16:9 window is wider than tall, so Shell splits side by side, and the
    // Scratchpad takes its right half, the one nearer where it came from.
    // Git fills the right column.
    const scratch = t.firstOfRole(.scratchpad).?;
    const shell = t.firstOfRole(.shell).?;
    const git = t.firstOfRole(.git).?;
    t.focused = scratch;
    const plan = moveFocusedPane(&t, .left);
    try testing.expect(plan == .rehang);
    try testing.expectEqualSlices(Role, &.{ .agent, .shell, .scratchpad, .git }, roles(&t, &buf));
    try testing.expectEqual(git, t.root.split.end);
    const pair = t.parentOf(scratch).?;
    try testing.expectEqual(Orientation.horizontal, pair.split.orientation);
    try testing.expectEqual(shell, pair.split.start);
    try testing.expectEqual(scratch, t.focused);

    // Left again: Shell is now its sibling, so they trade places.
    try testing.expect(moveFocusedPane(&t, .left) == .swap);
    try testing.expectEqualSlices(Role, &.{ .agent, .scratchpad, .shell, .git }, roles(&t, &buf));
    try testing.expectEqual(scratch, t.focused);
}

test "moving a pane across a tall pane puts it on its own side" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    // Agent fills the left half: taller than wide in a 16:9 window. Git is
    // above Shell on the right.
    const agent = try f.leaf(.agent, .{});
    const git = try f.leaf(.git, .{});
    const shell = try f.leaf(.shell, .{});
    var t = T.init(try f.split(.horizontal, agent, try f.split(.vertical, git, shell, 0.5), 0.5));
    defer freeTree(testing.allocator, t.root);
    var buf: [8]Role = undefined;

    // Git, the top one, would land above Agent.
    t.focused = git;
    const up = t.planMove(.left, T.storedRatio, 16.0 / 9.0).rehang;
    try testing.expectEqual(agent, up.beside.?);
    try testing.expectEqual(Orientation.vertical, up.orientation);
    try testing.expect(up.first);

    // Shell, the bottom one, lands below it, and Git fills the right half.
    t.focused = shell;
    const plan = t.planMove(.left, T.storedRatio, 16.0 / 9.0).rehang;
    try testing.expect(!plan.first);
    const done = t.rehang(shell, plan);
    try testing.expectEqualSlices(Role, &.{ .agent, .shell, .git }, roles(&t, &buf));
    try testing.expectEqual(git, t.root.split.end);
    try testing.expectEqual(git, done.sibling);
    try testing.expect(done.collapsed == .end);
    try testing.expectEqual(agent, done.target);
    try testing.expectEqual(Orientation.vertical, done.split.split.orientation);
    try testing.expectEqual(t.root.split.start, done.split);
    try testing.expectEqual(shell, t.focused);
}

test "moving a pane with nothing beside it runs it along that edge" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);
    var buf: [8]Role = undefined;

    // The Scratchpad moves down: nothing is below it, so it becomes a
    // full-width row along the bottom, keeping its half of the height.
    const scratch = t.firstOfRole(.scratchpad).?;
    t.focused = scratch;
    const plan = moveFocusedPane(&t, .down).rehang;
    try testing.expect(plan.beside == null);
    try testing.expectEqual(Orientation.vertical, t.root.split.orientation);
    try testing.expectEqual(scratch, t.root.split.end);
    try testing.expectApproxEqAbs(@as(f64, 0.5), t.root.split.ratio, 1e-9);
    try testing.expectEqualSlices(Role, &.{ .agent, .shell, .git, .scratchpad }, roles(&t, &buf));

    // It already runs along the bottom, so down again does nothing.
    try testing.expect(moveFocusedPane(&t, .down) == .none);

    // Git is up and to the right of it, but not beside it: right makes it a
    // full-height column on the right instead, no wider than half.
    const right = moveFocusedPane(&t, .right).rehang;
    try testing.expect(right.beside == null);
    try testing.expectApproxEqAbs(@as(f64, 0.5), right.share, 1e-9);
    try testing.expectEqual(Orientation.horizontal, t.root.split.orientation);
    try testing.expectEqual(scratch, t.root.split.end);
    try testing.expectEqual(@as(usize, 4), t.leafCount());
}

test "moving the only pane, or two panes, needs no new split" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    const agent = try f.leaf(.agent, .{});
    var t = T.init(agent);
    try testing.expect(t.planMove(.left, T.storedRatio, 1.0) == .none);

    // Agent beside Git: Git moved up goes above Agent, at half height.
    const git = try f.leaf(.git, .{});
    t.root = try f.split(.horizontal, agent, git, 0.5);
    defer freeTree(testing.allocator, t.root);
    t.focused = git;
    try testing.expect(moveFocusedPane(&t, .left) == .swap);
    try testing.expectEqual(git, t.root.split.start);
    const plan = moveFocusedPane(&t, .up).rehang;
    try testing.expect(plan.first);
    try testing.expectEqual(Orientation.vertical, t.root.split.orientation);
    try testing.expectEqual(git, t.root.split.start);
    try testing.expectEqual(agent, t.root.split.end);
}

test "a split put in a pane's slot wraps it" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);

    const git = t.firstOfRole(.git).?;
    const slot = t.slotOf(git);
    const editor = try f.leaf(.editor, .{});
    t.place(slot, try f.split(.horizontal, git, editor, 0.5));
    var buf: [8]Role = undefined;
    try testing.expectEqualSlices(Role, &.{ .agent, .shell, .git, .editor, .scratchpad }, roles(&t, &buf));
    try testing.expectEqual(editor, t.atSlot(slot).split.end);
}

test "resizing finds the nearest divider on the axis" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);

    const shell = t.firstOfRole(.shell).?;
    const left = t.parentOf(shell).?;
    try testing.expectEqual(left, t.ancestorSplit(shell, Direction.up.axis()).?);
    try testing.expectEqual(t.root, t.ancestorSplit(shell, Direction.right.axis()).?);
    try testing.expect(t.ancestorSplit(t.root, .horizontal) == null);

    T.flip(left);
    try testing.expectEqual(Orientation.horizontal, left.split.orientation);
    try testing.expectEqual(left, t.ancestorSplit(shell, .horizontal).?);
    try testing.expect(t.ancestorSplit(shell, .vertical) == null);
}

test "hook events land on the Agent pane they name" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    const a1 = try f.leaf(.agent, .{});
    const shell = try f.leaf(.shell, .{});
    const a2 = try f.leaf(.agent, .{});
    var t = T.init(try f.split(.horizontal, a1, try f.split(.vertical, shell, a2, 0.5), 0.5));
    defer freeTree(testing.allocator, t.root);

    try testing.expectEqual(a2, t.reportStatus(a2.leaf.id, .needs_input).?);
    try testing.expect(a2.leaf.agent.hooked);
    try testing.expect(!a1.leaf.agent.hooked);
    // A Shell pane, or one that's gone, changes no badge.
    try testing.expect(t.reportStatus(shell.leaf.id, .working) == null);
    try testing.expect(t.reportStatus(99, .working) == null);
    // No pane id: the first Agent pane.
    try testing.expectEqual(a1, t.agentFor(null).?);
    try testing.expectEqual(detect.State.blocked, t.agentAttention());

    // A stopped agent no longer counts, keeps its conversation, and is read
    // from its screen until its hooks report again.
    t.setAgentSession(a2.leaf.id, "abc-1");
    const stop = t.agentStopped(a2.leaf.id).?;
    try testing.expectEqual(a2, stop.node);
    try testing.expect(stop.heard);
    try testing.expect(!a2.leaf.agent.hooked);
    try testing.expectEqual(detect.State.idle, a2.leaf.agent.state);
    try testing.expectEqualStrings("abc-1", a2.leaf.session.get());
    try testing.expect(a2.leaf.stopped);
    t.agentRestarting(a2.leaf.id);
    try testing.expect(!a2.leaf.stopped);
    // Started again, it ends before any hook: it never got going.
    try testing.expect(!t.agentStopped(a2.leaf.id).?.heard);
    // A hook reporting means an agent runs again, whatever the shell said.
    _ = t.reportStatus(a2.leaf.id, .working);
    try testing.expect(!a2.leaf.stopped);
    try testing.expect(t.agentStopped(a2.leaf.id).?.heard);
    try testing.expect(t.agentStopped(shell.leaf.id) == null);
    try testing.expect(t.agentStopped(99) == null);
}

test "the task shown is the most urgent agent's" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    const a1 = try f.leaf(.agent, .{});
    const a2 = try f.leaf(.agent, .{});
    const a3 = try f.leaf(.agent, .{});
    const shell = try f.leaf(.shell, .{});
    var t = T.init(try f.split(.horizontal, try f.split(.vertical, a1, a2, 0.5), try f.split(.vertical, a3, shell, 0.5), 0.5));
    defer freeTree(testing.allocator, t.root);
    for ([_]*T.Node{ a1, a2, a3 }) |a| a.leaf.manifest = &detect.claude;

    const Titles = struct {
        by_id: []const []const u8,
        fn of(self: @This(), l: *T.Leaf) []const u8 {
            return self.by_id[l.id];
        }
    };
    const titles: Titles = .{ .by_id = &.{ "", "\u{25D0} Fix login redirect", "\u{2733} Claude Code", "\u{2733} Add tests", "\u{2733} a shell" } };

    // Nothing reported yet: every pane ties, so the first that names a task.
    try testing.expectEqualStrings("Fix login redirect", t.agentTask(titles, Titles.of));
    // The pane that needs you wins, even though another names a task first.
    a1.leaf.agent.state = .working;
    a2.leaf.agent.state = .blocked;
    a3.leaf.agent.state = .blocked;
    try testing.expectEqualStrings("Add tests", t.agentTask(titles, Titles.of));
    // When the urgent pane names none, the window shows none.
    a3.leaf.agent.state = .idle;
    try testing.expectEqualStrings("", t.agentTask(titles, Titles.of));
    a2.leaf.agent.state = .idle;
    try testing.expectEqualStrings("Fix login redirect", t.agentTask(titles, Titles.of));
    // An agent whose title doesn't name tasks.
    a1.leaf.manifest = &detect.codex;
    try testing.expectEqualStrings("", t.agentTask(titles, Titles.of));
}

test "Agent sessions: change flag, list in tree order" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    const a1 = try f.leaf(.agent, .{});
    const a2 = try f.leaf(.agent, .{});
    var t = T.init(try f.split(.horizontal, a1, a2, 0.5));
    defer freeTree(testing.allocator, t.root);

    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("", t.agentSessions(&buf));
    t.setAgentSession(a2.leaf.id, "abc-123");
    try testing.expect(t.takeSessionsChanged());
    try testing.expect(!t.takeSessionsChanged());
    t.setAgentSession(a2.leaf.id, "abc-123");
    try testing.expect(!t.takeSessionsChanged());
    try testing.expectEqualStrings(",abc-123", t.agentSessions(&buf));
    // Not a session id: ignored.
    t.setAgentSession(a1.leaf.id, "no spaces allowed");
    try testing.expectEqualStrings(",abc-123", t.agentSessions(&buf));
}

test "Agent sessions: a working agent without hooks saves the last one" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    const a1 = try f.leaf(.agent, .{});
    const a2 = try f.leaf(.agent, .{});
    var t = T.init(try f.split(.horizontal, a1, a2, 0.5));
    defer freeTree(testing.allocator, t.root);

    var buf: [256]u8 = undefined;
    t.setAgentSession(a2.leaf.id, "abc-123");
    _ = t.takeSessionsChanged();
    t.noteConversation(a1);
    t.noteConversation(a2); // a hook named its session: kept
    try testing.expect(t.takeSessionsChanged());
    try testing.expectEqualStrings("last,abc-123", t.agentSessions(&buf));
    t.noteConversation(a1);
    try testing.expect(!t.takeSessionsChanged());
    // A hook naming one later wins.
    t.setAgentSession(a1.leaf.id, "def-456");
    try testing.expectEqualStrings("def-456,abc-123", t.agentSessions(&buf));
}

test "a layout saves and reads back the same" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);
    t.setAgentSession(null, "s-1");
    t.root.split.start.split.ratio = 0.3;

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try t.writeJson(&aw.writer, T.storedRatio);
    const json = aw.written();
    try testing.expectEqualStrings(
        "{\"type\":\"split\",\"orientation\":\"horizontal\",\"ratio\":0.5000,\"start\":" ++
            "{\"type\":\"split\",\"orientation\":\"vertical\",\"ratio\":0.3000,\"start\":" ++
            "{\"type\":\"leaf\",\"role\":\"agent\",\"session\":\"s-1\"},\"end\":{\"type\":\"leaf\",\"role\":\"shell\"}}," ++
            "\"end\":{\"type\":\"split\",\"orientation\":\"vertical\",\"ratio\":0.5000,\"start\":" ++
            "{\"type\":\"leaf\",\"role\":\"git\"},\"end\":{\"type\":\"leaf\",\"role\":\"scratchpad\"}}}",
        json,
    );

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ser = try parse(arena.allocator(), json);
    try testing.expectEqual(@as(usize, 0), ser.popups.len);
    var f2: TestFactory = .{ .alloc = testing.allocator };
    var t2 = T.init(try T.build(ser.root, &f2));
    defer freeTree(testing.allocator, t2.root);
    var buf: [8]Role = undefined;
    try testing.expectEqualSlices(Role, &.{ .agent, .shell, .git, .scratchpad }, roles(&t2, &buf));
    try testing.expectEqualStrings("s-1", t2.firstOfRole(.agent).?.leaf.session.get());
    try testing.expectApproxEqAbs(@as(f64, 0.3), t2.root.split.start.split.ratio, 1e-9);

    var sbuf: [64]u8 = undefined;
    try testing.expectEqualStrings("s-1", savedSessions(ser, &sbuf));
    dropSessions(ser);
    try testing.expectEqualStrings("", savedSessions(ser, &sbuf));
}

test "an Agent pane's own folder saves, reads back, and is checked" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    const a1 = try f.leaf(.agent, .{});
    const a2 = try f.leaf(.agent, .{ .session = "last", .dir = "/p/app.worktrees/my \"fix\"" });
    var t = T.init(try f.split(.horizontal, a1, a2, 0.5));
    defer freeTree(testing.allocator, t.root);
    try testing.expectEqual(@as(?[:0]const u8, null), a1.leaf.dir.getZ());
    try testing.expectEqualStrings("/p/app.worktrees/my \"fix\"", a2.leaf.dir.getZ().?);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try t.writeJson(&aw.writer, T.storedRatio);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "{\"type\":\"leaf\",\"role\":\"agent\"},") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"session\":\"last\",\"dir\":\"/p/app.worktrees/my \\\"fix\\\"\"}") != null);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ser = try parse(arena.allocator(), aw.written());
    try testing.expectEqualStrings("/p/app.worktrees/my \"fix\"", ser.root.split.end.leaf.dir);
    var f2: TestFactory = .{ .alloc = testing.allocator };
    const t2 = T.init(try T.build(ser.root, &f2));
    defer freeTree(testing.allocator, t2.root);
    try testing.expectEqualStrings("/p/app.worktrees/my \"fix\"", t2.root.split.end.leaf.dir.get());
    dropSessions(ser);
    try testing.expectEqualStrings("", ser.root.split.end.leaf.dir);

    // A relative folder is dropped; the pane runs in the project's.
    const rel = try parse(arena.allocator(), "{\"type\":\"leaf\",\"role\":\"agent\",\"dir\":\"wt/x\"}");
    try testing.expectEqualStrings("", rel.root.leaf.dir);
    var d: PaneDir = .{};
    const long: [2000]u8 = @splat('x');
    d.set(&long);
    try testing.expectEqual(@as(u16, 0), d.len);
}

test "any pane can have its own folder, and dirOf finds it" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    const a1 = try f.leaf(.agent, .{ .dir = "/p/wt/a2" });
    const g = try f.leaf(.git, .{ .dir = "/p/wt/a2" });
    const sh = try f.leaf(.shell, .{});
    var t = T.init(try f.split(.horizontal, a1, try f.split(.vertical, g, sh, 0.5), 0.5));
    defer freeTree(testing.allocator, t.root);
    try testing.expectEqualStrings("/p/wt/a2", t.dirOf(g.leaf.id));
    try testing.expectEqualStrings("", t.dirOf(sh.leaf.id));
    try testing.expectEqualStrings("", t.dirOf(999));

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try t.writeJson(&aw.writer, T.storedRatio);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "{\"type\":\"leaf\",\"role\":\"git\",\"dir\":\"/p/wt/a2\"}") != null);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "{\"type\":\"leaf\",\"role\":\"shell\"}") != null);
}

test "a broken layout fails to parse instead of crashing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{
        "",
        "not json",
        "[]",
        "{\"type\":\"leaf\"}",
        "{\"type\":\"leaf\",\"role\":\"wizard\"}",
        "{\"type\":\"split\",\"orientation\":\"diagonal\",\"start\":{\"type\":\"leaf\",\"role\":\"shell\"},\"end\":{\"type\":\"leaf\",\"role\":\"shell\"}}",
        "{\"type\":\"split\",\"orientation\":\"vertical\",\"start\":{\"type\":\"leaf\",\"role\":\"shell\"}}",
        "{\"type\":\"tab\"}",
    };
    for (bad) |b| try testing.expectError(error.Invalid, parse(a, b));

    // A bad session is dropped, and a missing ratio is a half.
    const ser = try parse(a, "{\"type\":\"split\",\"orientation\":\"vertical\",\"start\":{\"type\":\"leaf\",\"role\":\"agent\",\"session\":\"has space\"},\"end\":{\"type\":\"leaf\",\"role\":\"shell\"}}");
    try testing.expectEqualStrings("", ser.root.split.start.leaf.session);
    try testing.expectEqual(@as(f64, 0.5), ser.root.split.ratio);
}

test "building clamps ratios and cleans up after a failure" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ser = try parse(arena.allocator(), "{\"type\":\"split\",\"orientation\":\"horizontal\",\"ratio\":2," ++
        "\"start\":{\"type\":\"leaf\",\"role\":\"agent\"},\"end\":{\"type\":\"split\",\"orientation\":\"vertical\",\"ratio\":0.5," ++
        "\"start\":{\"type\":\"leaf\",\"role\":\"shell\"},\"end\":{\"type\":\"leaf\",\"role\":\"git\"}}}");

    var f: TestFactory = .{ .alloc = testing.allocator };
    const root = try T.build(ser.root, &f);
    try testing.expectEqual(@as(f64, 0.95), root.split.ratio);
    freeTree(testing.allocator, root);

    // The third leaf fails: the two built before it are freed (the testing
    // allocator reports a leak otherwise).
    var failing: TestFactory = .{ .alloc = testing.allocator, .fail_at = 3 };
    try testing.expectError(error.OutOfMemory, T.build(ser.root, &failing));
}

test "a pop-up key opens, hides and shows its role's pop-up" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);

    // Agent and Scratchpad don't pop up.
    try testing.expectEqual(T.PopupKey.none, t.planPopup(.agent));
    try testing.expectEqual(T.PopupKey.none, t.planPopup(.scratchpad));

    // Git: open, then the same key hides it, then shows it again.
    try testing.expectEqual(T.PopupKey.open, t.planPopup(.git));
    const git = try f.leaf(.git, .{});
    defer testing.allocator.destroy(git);
    t.addPopup(git);
    try testing.expectEqual(git, t.shownPopup().?);
    try testing.expectEqual(git, t.active());
    try testing.expectEqual(Role.agent, t.focused.leaf.role);
    try testing.expectEqual(T.PopupKey.hide, t.planPopup(.git));
    try testing.expectEqual(git, t.hidePopup().?);
    try testing.expect(t.shownPopup() == null);
    try testing.expectEqual(t.focused, t.active());
    try testing.expectEqual(T.PopupKey.show, t.planPopup(.git));

    // A Shell pop-up opens beside the hidden Git one, and showing Git hides
    // the Shell.
    try testing.expectEqual(T.PopupKey.open, t.planPopup(.shell));
    const shell = try f.leaf(.shell, .{});
    defer testing.allocator.destroy(shell);
    t.addPopup(shell);
    t.showPopup(.git);
    try testing.expectEqual(git, t.shownPopup().?);
    try testing.expectEqual(T.PopupKey.show, t.planPopup(.shell));

    // Pop-ups aren't layout panes: not walked, numbered or counted, but
    // found by id, for a hook or `roost run` from one.
    try testing.expectEqual(@as(usize, 4), t.leafCount());
    try testing.expectEqual(shell, t.byId(shell.leaf.id).?);
    try testing.expect(t.isPopup(shell));
    try testing.expect(!t.isPopup(t.focused));
    try testing.expect(t.agentFor(git.leaf.id) == null);

    // Closing the showing one leaves nothing showing; the hidden one stays.
    try testing.expect(t.removePopup(git));
    try testing.expect(t.shownPopup() == null);
    try testing.expect(!t.removePopup(shell));
    try testing.expect(t.byId(shell.leaf.id) == null);
    try testing.expectEqual(T.PopupKey.open, t.planPopup(.shell));
}

test "the float key docks a pop-up, or floats the focused pane" {
    var f: TestFactory = .{ .alloc = testing.allocator };
    var t = try defaultTree(&f);
    defer freeTree(testing.allocator, t.root);

    // The Agent pane stays in the layout.
    try testing.expectEqual(T.Float.none, t.planFloat());

    // Shell floats: Agent takes the left column, and focus stays on it in
    // the layout while the Shell shows.
    const shell = t.firstOfRole(.shell).?;
    t.focused = shell;
    try testing.expectEqual(T.Float{ .float = shell }, t.planFloat());
    const r = t.floatLeaf(shell).?;
    testing.allocator.destroy(r.parent);
    try testing.expect(r.refocus);
    try testing.expectEqual(Role.agent, t.focused.leaf.role);
    try testing.expectEqual(shell, t.shownPopup().?);
    try testing.expectEqual(@as(usize, 3), t.leafCount());

    // With it showing, the key docks it.
    try testing.expectEqual(T.Float{ .dock = shell }, t.planFloat());

    // Hidden, a second Shell can't float: the role has its pop-up.
    _ = t.hidePopup();
    const shell2 = try f.leaf(.shell, .{});
    const s = try f.split(.vertical, t.root.split.start, shell2, 0.5);
    t.root.split.start = s;
    t.focused = shell2;
    try testing.expectEqual(T.Float.none, t.planFloat());
    try testing.expect(t.floatLeaf(shell2) == null);
    try testing.expect(t.removePopup(shell) == false);
    testing.allocator.destroy(shell);

    // The only pane can't float.
    var one = T.init(try f.leaf(.shell, .{}));
    defer freeTree(testing.allocator, one.root);
    try testing.expectEqual(T.Float.none, one.planFloat());
    try testing.expect(one.floatLeaf(one.root) == null);
}

test "directions and orientations" {
    try testing.expectEqual(Orientation.horizontal, Direction.left.axis());
    try testing.expectEqual(Orientation.vertical, Direction.down.axis());
    try testing.expect(Direction.right.towardEnd());
    try testing.expect(!Direction.up.towardEnd());
    try testing.expectEqual(Orientation.horizontal, Orientation.longerSide(1200, 800));
    try testing.expectEqual(Orientation.vertical, Orientation.longerSide(800, 800));
    try testing.expectEqual(@as(?Orientation, .vertical), Orientation.fromKey("vertical"));
    try testing.expect(Orientation.fromKey("Vertical") == null);
}

test "agent status and detected state map both ways" {
    for (std.enums.values(AgentStatus)) |s| {
        try testing.expectEqual(s, AgentStatus.fromDetect(s.toDetect()).?);
    }
    try testing.expect(AgentStatus.fromDetect(.unknown) == null);
}

test "a pane in the session server keeps its id through a save" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: TestFactory = .{ .alloc = a };
    const agent = try f.leaf(.agent, .{ .session = "s-1", .pane = 7 });
    const shell = try f.leaf(.shell, .{});
    var t: T = .init(try f.split(.vertical, agent, shell, 0.5));
    var aw: std.Io.Writer.Allocating = .init(a);
    try t.writeJson(&aw.writer, struct {
        fn r(s: *const T.Split) f64 {
            return s.ratio;
        }
    }.r);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"session\":\"s-1\",\"pane\":7}") != null);
    // A pane that isn't in the server saves no id.
    try testing.expect(std.mem.indexOf(u8, aw.written(), "\"role\":\"shell\"}") != null);

    const ser = try parse(a, aw.written());
    try testing.expectEqual(@as(?u32, 7), ser.root.split.start.leaf.pane);
    try testing.expectEqual(@as(u32, 7), maxSavedPane(ser));
    dropSessions(ser);
    try testing.expectEqual(@as(u32, 0), maxSavedPane(ser));

    // Not an id: dropped.
    const bad = try parse(a, "{\"type\":\"leaf\",\"role\":\"agent\",\"pane\":-3}");
    try testing.expectEqual(@as(?u32, null), bad.root.leaf.pane);
}

test "pop-ups in the session server save with the layout and read back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: TestFactory = .{ .alloc = a };
    const agent = try f.leaf(.agent, .{ .pane = 1 });
    const scratch = try f.leaf(.scratchpad, .{});
    var t: T = .init(try f.split(.vertical, agent, scratch, 0.5));
    // A Shell pop-up in the server, hidden; an Editor one showing; a Git
    // one, which never runs in the server.
    const shell = try f.leaf(.shell, .{ .dir = "/p/wt", .pane = 9 });
    t.keepPopup(shell);
    try testing.expect(t.shownPopup() == null);
    try testing.expect(t.isPopup(shell));
    t.addPopup(try f.leaf(.editor, .{ .pane = 4 }));
    t.addPopup(try f.leaf(.git, .{}));

    var aw: std.Io.Writer.Allocating = .init(a);
    try t.writeJson(&aw.writer, T.storedRatio);
    try testing.expect(std.mem.endsWith(u8, aw.written(), "\"end\":{\"type\":\"leaf\",\"role\":\"scratchpad\"}," ++
        "\"popups\":[{\"type\":\"leaf\",\"role\":\"shell\",\"dir\":\"/p/wt\",\"pane\":9}," ++
        "{\"type\":\"leaf\",\"role\":\"editor\",\"pane\":4}]}"));

    const ser = try parse(a, aw.written());
    try testing.expectEqual(@as(usize, 2), ser.popups.len);
    try testing.expectEqualStrings("shell", ser.popups[0].role);
    try testing.expectEqualStrings("/p/wt", ser.popups[0].dir);
    try testing.expectEqual(@as(?u32, 9), ser.popups[0].pane);
    try testing.expectEqualStrings("editor", ser.popups[1].role);
    try testing.expectEqual(@as(u32, 9), maxSavedPane(ser));
    // The layout's tree is as before.
    try testing.expectEqualStrings("scratchpad", ser.root.split.end.leaf.role);
    dropSessions(ser);
    try testing.expectEqual(@as(usize, 0), ser.popups.len);
    try testing.expectEqual(@as(u32, 0), maxSavedPane(ser));

    // No pop-ups in the server: no "popups" at all, as before.
    var t2: T = .init(try f.leaf(.agent, .{}));
    t2.addPopup(try f.leaf(.files, .{}));
    var aw2: std.Io.Writer.Allocating = .init(a);
    try t2.writeJson(&aw2.writer, T.storedRatio);
    try testing.expectEqualStrings("{\"type\":\"leaf\",\"role\":\"agent\"}", aw2.written());
}

test "a broken saved pop-up is dropped, and the layout still reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ser = try parse(a, "{\"type\":\"leaf\",\"role\":\"agent\",\"popups\":[" ++
        "7,{\"type\":\"split\"},{\"type\":\"leaf\",\"role\":\"wizard\",\"pane\":3}," ++
        // Doesn't pop up; not in the server; a bad id.
        "{\"type\":\"leaf\",\"role\":\"agent\",\"pane\":3},{\"type\":\"leaf\",\"role\":\"shell\"}," ++
        "{\"type\":\"leaf\",\"role\":\"shell\",\"pane\":0}," ++
        // Good; then a second Shell pop-up, dropped.
        "{\"type\":\"leaf\",\"role\":\"shell\",\"pane\":5},{\"type\":\"leaf\",\"role\":\"shell\",\"pane\":6}]}");
    try testing.expectEqualStrings("agent", ser.root.leaf.role);
    try testing.expectEqual(@as(usize, 1), ser.popups.len);
    try testing.expectEqual(@as(?u32, 5), ser.popups[0].pane);

    // "popups" that isn't a list is ignored.
    const odd = try parse(a, "{\"type\":\"leaf\",\"role\":\"agent\",\"popups\":{}}");
    try testing.expectEqual(@as(usize, 0), odd.popups.len);
}
