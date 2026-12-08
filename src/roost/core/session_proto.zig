//! The session server's wire protocol, and where its files live.
//!
//! WHY: with the session server on, an Agent pane's program runs under
//! `roost server`, not under the window, so it outlives a reload or a crash
//! of the window (docs/session-server.md). The window's terminal runs
//! `roost attach`, a relay that copies bytes between Ghostty and the server.
//! This file is what the relay, the server and the window agree on: the
//! messages they send over the server's Unix socket, and the paths of the
//! socket and its neighbours.
//!
//! Each message is a 5-byte header (a kind byte, then the payload's length as
//! a little-endian u32) and the payload. `hello` and `welcome` carry JSON;
//! `input` and `output` carry raw terminal bytes. The relay's first message
//! is `hello`, which names a protocol version, so a relay from a newer build
//! can tell it reached an older server instead of misreading it.
//!
//! Plain std, so a Mac Roost can share it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const detect = @import("agent_detect.zig");
const program_status = @import("program_status.zig");
const control = @import("control.zig");

/// Bump when a message changes meaning. The server refuses a hello with
/// another version.
pub const version: u16 = 1;

pub const header_len = 5;

/// The largest payload accepted. Output and input are sent in pieces below
/// this; a `hello` with a huge environment is the biggest single message.
pub const max_payload: u32 = 1 << 20;

/// The most bytes of output in one `output` message.
pub const output_chunk = 64 * 1024;

pub const Kind = enum(u8) {
    // Relay to server.
    /// JSON `Hello`: attach to a session, starting it if it isn't running.
    hello = 1,
    /// Keystrokes and terminal replies for the program.
    input = 2,
    /// `Size`, 8 bytes: the window's pane changed size.
    resize = 3,

    // Window to server. Sent on a connection of their own, from the window's
    // own process: the server checks its pid against the session's window.
    /// A session name: end that session, as closing its pane would.
    end = 4,
    /// End every session of the window: it's quitting.
    end_all = 5,
    /// The path of the Roost binary the window runs: when the server runs
    /// another build, it re-execs into this one in place, keeping every
    /// session (`core/session_state.zig`). Sent after a reload or a crash.
    /// A server from before this message ignores it, as it does any kind it
    /// doesn't know, and keeps its build until its sessions end.
    upgrade = 6,
    /// Which sessions run: the server answers `sessions`. A window asks as
    /// it opens, to bring back the pop-ups whose programs still run. A
    /// server from before this message doesn't answer.
    list = 7,
    /// What each agent is doing: the server answers `agents`. Sent by
    /// `roost status --all` to a server whose window is gone, after Keep
    /// Running or a crash. A server from before this message doesn't answer.
    status = 8,

    // Server to relay.
    /// JSON `Welcome`: attached. Output follows.
    welcome = 16,
    /// What the program printed.
    output = 17,
    /// The program ended: its exit code as a little-endian i32.
    exit = 18,
    /// Text: why the server won't attach, or why it let go.
    refused = 19,
    /// The answer to `list`: each running session's name, one per line.
    sessions = 20,
    /// The answer to `status`: JSON, an array of `AgentStatus`.
    agents = 21,
    _,
};

/// A terminal's size, in cells and in pixels.
pub const Size = struct {
    cols: u16,
    rows: u16,
    width_px: u16 = 0,
    height_px: u16 = 0,

    pub fn encode(self: Size) [8]u8 {
        var out: [8]u8 = undefined;
        std.mem.writeInt(u16, out[0..2], self.cols, .little);
        std.mem.writeInt(u16, out[2..4], self.rows, .little);
        std.mem.writeInt(u16, out[4..6], self.width_px, .little);
        std.mem.writeInt(u16, out[6..8], self.height_px, .little);
        return out;
    }

    pub fn decode(bytes: []const u8) ?Size {
        if (bytes.len != 8) return null;
        const s: Size = .{
            .cols = std.mem.readInt(u16, bytes[0..2], .little),
            .rows = std.mem.readInt(u16, bytes[2..4], .little),
            .width_px = std.mem.readInt(u16, bytes[4..6], .little),
            .height_px = std.mem.readInt(u16, bytes[6..8], .little),
        };
        if (s.cols == 0 or s.rows == 0) return null;
        return s;
    }

    pub fn eql(a: Size, b: Size) bool {
        return a.cols == b.cols and a.rows == b.rows and a.width_px == b.width_px and a.height_px == b.height_px;
    }
};

/// The relay's first message.
pub const Hello = struct {
    version: u16 = version,
    /// The session's name: the pane's `ROOST_PANE`.
    session: []const u8,
    /// The window's pid. Only the window showing a session may end it, so a
    /// window that lost a session to another (two windows on one project)
    /// can't end it by closing its pane.
    window_pid: i32 = 0,
    cols: u16,
    rows: u16,
    width_px: u16 = 0,
    height_px: u16 = 0,
    /// What to run when the session isn't running. Empty means attach only.
    argv: []const []const u8 = &.{},
    /// `NAME=value` entries for the program.
    env: []const []const u8 = &.{},
    cwd: []const u8 = "",
    /// For an Agent pane, its agent's ruleset (`agent_detect.Manifest.id`),
    /// so the server reads its screen and can say what it's doing without a
    /// window. Empty for other panes. A server from before this field
    /// ignores it.
    agent: []const u8 = "",

    pub fn size(self: Hello) Size {
        return .{ .cols = self.cols, .rows = self.rows, .width_px = self.width_px, .height_px = self.height_px };
    }
};

/// The server's answer to a hello it accepts.
pub const Welcome = struct {
    version: u16 = version,
    /// True when the hello started the session, false when it was running.
    started: bool,
};

/// One agent session in the answer to `status`.
pub const AgentStatus = struct {
    session: []const u8,
    state: control.State = .unknown,
    /// What the agent says it's working on, from its terminal title
    /// (`agent_detect.titleTask`), or "".
    task: []const u8 = "",
};

/// An agent session's state, as a window's `status` would give it. What the
/// program says with program status (OSC 7501), `reported`, wins: it ranks
/// with hooks in the window, and screen reading only fills the gaps. Else
/// what the server read on its screen, `seen`.
pub fn agentState(seen: detect.State, reported: ?program_status.State) control.State {
    if (reported) |r| return switch (r) {
        .blocked => .needs_input,
        .working => .working,
        .done, .@"error" => .done,
        .idle => .idle,
    };
    return switch (seen) {
        .blocked => .needs_input,
        .done => .done,
        .working => .working,
        .idle => .idle,
        .unknown => .unknown,
    };
}

pub fn writeHeader(out: *[header_len]u8, kind: Kind, len: usize) void {
    out[0] = @intFromEnum(kind);
    std.mem.writeInt(u32, out[1..5], @intCast(len), .little);
}

/// Append one message to `list`.
pub fn append(list: *std.ArrayListUnmanaged(u8), alloc: Allocator, kind: Kind, payload: []const u8) Allocator.Error!void {
    var h: [header_len]u8 = undefined;
    writeHeader(&h, kind, payload.len);
    try list.ensureUnusedCapacity(alloc, header_len + payload.len);
    list.appendSliceAssumeCapacity(&h);
    list.appendSliceAssumeCapacity(payload);
}

/// Append `bytes` as `output` messages, split to `output_chunk`.
pub fn appendOutput(list: *std.ArrayListUnmanaged(u8), alloc: Allocator, bytes: []const u8) Allocator.Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = @min(rest.len, output_chunk);
        try append(list, alloc, .output, rest[0..n]);
        rest = rest[n..];
    }
}

/// Append a JSON-encoded value as one message.
pub fn appendJson(list: *std.ArrayListUnmanaged(u8), alloc: Allocator, kind: Kind, value: anytype) Allocator.Error!void {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    std.json.Stringify.value(value, .{}, &aw.writer) catch return error.OutOfMemory;
    try append(list, alloc, kind, aw.written());
}

pub const Frame = struct {
    kind: Kind,
    payload: []const u8,
};

/// Splits a byte stream into messages. Feed it what the socket gave; take
/// messages with `next`. A message's payload stays valid until the next
/// `feed`.
pub const Decoder = struct {
    buf: std.ArrayListUnmanaged(u8) = .empty,
    start: usize = 0,

    pub fn deinit(self: *Decoder, alloc: Allocator) void {
        self.buf.deinit(alloc);
        self.* = undefined;
    }

    pub fn feed(self: *Decoder, alloc: Allocator, bytes: []const u8) Allocator.Error!void {
        // Drop what was taken, so the buffer holds at most one partial
        // message plus what just came.
        if (self.start > 0) {
            const rest = self.buf.items[self.start..];
            std.mem.copyForwards(u8, self.buf.items[0..rest.len], rest);
            self.buf.shrinkRetainingCapacity(rest.len);
            self.start = 0;
        }
        try self.buf.appendSlice(alloc, bytes);
    }

    /// The next whole message, or null until more arrives. error.TooBig for
    /// a length past `max_payload`, which only a broken peer sends.
    pub fn next(self: *Decoder) error{TooBig}!?Frame {
        const rest = self.buf.items[self.start..];
        if (rest.len < header_len) return null;
        const len = std.mem.readInt(u32, rest[1..5], .little);
        if (len > max_payload) return error.TooBig;
        if (rest.len < header_len + len) return null;
        self.start += header_len + len;
        return .{ .kind = @enumFromInt(rest[0]), .payload = rest[header_len..][0..len] };
    }
};

/// Whether `list`, a `sessions` answer, names session `name`.
pub fn listed(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, '\n');
    while (it.next()) |line| if (line.len > 0 and std.mem.eql(u8, line, name)) return true;
    return false;
}

/// A session name: a pane id, or another short word. Names go into file
/// paths and logs, so only letters, digits, `-` and `_`.
pub fn validSession(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

// --- Where the files live ---------------------------------------------------

/// How many windows can each have their own server on one folder at once.
pub const max_slots = 8;

/// A server's name: 16 hex digits from the window's project folder and the
/// window's slot on it.
///
/// The server is one per window, and a window started after a crash must find
/// the server its sessions are in. It knows its project folder, and it takes
/// the slot its sessions wait in, or else the first slot no live window holds
/// (`pickSlot`). The first window on a folder takes slot 0, and so does its
/// replacement after a crash, so nothing needs saving to find the server. A second window open on the same folder
/// at the same time takes slot 1, and so gets a server of its own.
pub fn serverKey(project: []const u8, slot: u8) [16]u8 {
    const h = std.hash.Wyhash.hash(0x726f6f7374 +% @as(u64, slot), project);
    var out: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>16}", .{h}) catch unreachable;
    return out;
}

/// The pid in a window socket's path, `<dir>/roost-<pid>.sock`.
pub fn windowPid(sock: []const u8) ?i32 {
    const base = if (std.mem.lastIndexOfScalar(u8, sock, '/')) |i| sock[i + 1 ..] else sock;
    if (!std.mem.startsWith(u8, base, "roost-") or !std.mem.endsWith(u8, base, ".sock")) return null;
    const pid = std.fmt.parseInt(i32, base["roost-".len .. base.len - ".sock".len], 10) catch return null;
    return if (pid > 0) pid else null;
}

/// Who holds a slot, by its `window` link's `target` (null: there's no
/// link), as the window `own_pid` sees it.
pub const Holder = enum {
    /// No window: there's no link, or it names no window.
    nobody,
    /// The window asking: a reload keeps the pid.
    self,
    /// Another window that runs.
    other,
    /// A window that has died, after a crash or Keep Running. Its server
    /// may still run its sessions, waiting for a window to show them.
    gone,
};

pub fn holder(target: ?[]const u8, own_pid: i32, alive: *const fn (i32) bool) Holder {
    const t = target orelse return .nobody;
    const pid = windowPid(t) orelse return .nobody;
    if (pid == own_pid) return .self;
    return if (alive(pid)) .other else .gone;
}

/// A slot, as a window opening a project weighs it.
pub const Slot = enum {
    /// Its own, after a reload.
    own,
    /// A window that's gone left sessions running there.
    waiting,
    /// No window holds it, and no sessions wait there.
    free,
    /// Another window holds it.
    taken,
};

/// The slot a window opening a project takes: its own, then one whose
/// sessions wait for a window, then the first free one. Waiting sessions go
/// before a free slot, so reopening the project shows them even when a
/// lower slot came free meanwhile, as when another window on the folder
/// quit. Null when every slot is taken.
pub fn pickSlot(slots: []const Slot) ?usize {
    inline for (.{ Slot.own, Slot.waiting, Slot.free }) |want| {
        for (slots, 0..) |s, i| if (s == want) return i;
    }
    return null;
}

pub fn validKey(key: []const u8) bool {
    if (key.len != 16) return false;
    for (key) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// The folder for servers' files: `<runtime dir>/roost-sessions`. Not
/// `roost-*.sock`, which windows list and sweep as their own sockets.
pub fn dir(buf: []u8, runtime_dir: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/roost-sessions", .{runtime_dir}) catch null;
}

/// A file of the server `key`: `<dir>/<key>.<ext>`.
///   - `sock`: the server's socket.
///   - `window`: a link to the window's own socket. A session's programs get
///     it as `ROOST_SOCK`, because a window started after a crash has a new
///     pid, and so a new socket, while the programs keep the environment they
///     started with.
///   - `lock`: held while a relay starts the server, so two don't.
///   - `log`: the server's stderr.
///   - `project`: the window's project folder, written when it takes the
///     slot. The name is a hash, so this is how `roost status --all` and
///     `roost reopen` know which project's sessions wait in a server whose
///     window is gone (`core/kept_windows.zig`).
pub fn path(buf: []u8, runtime_dir: []const u8, key: []const u8, ext: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/roost-sessions/{s}.{s}", .{ runtime_dir, key, ext }, 0) catch null;
}

/// A file of session `session` in the server `key`:
/// `<dir>/<key>-<session>.<ext>`.
///   - `history`: what a Shell pane showed before its window quit. The
///     window leaves it, and the server shows it above the program's output
///     when it starts that session, or removes it when the session already
///     runs (and so shows its own).
///   - `nvim`: where an Editor pane's Neovim listens. It must not change
///     while the session runs, so a new window can still reach it.
pub fn sessionPath(buf: []u8, runtime_dir: []const u8, key: []const u8, session: []const u8, ext: []const u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/roost-sessions/{s}-{s}.{s}", .{ runtime_dir, key, session, ext }, 0) catch null;
}

/// `env` with `ROOST_SOCK` pointed at `sock`, for a session's program. Other
/// entries are kept as they are. Slices borrow from `env` and `entry_buf`.
pub fn withSocket(alloc: Allocator, env: []const []const u8, sock: []const u8, entry_buf: []u8) Allocator.Error![]const []const u8 {
    const entry = std.fmt.bufPrint(entry_buf, "ROOST_SOCK={s}", .{sock}) catch return alloc.dupe([]const u8, env);
    return withEntry(alloc, env, entry);
}

/// `env` with `entry`, a `NAME=value` string, in place of the first entry
/// for the same name (dropping any later ones), or added at the end. Other
/// entries are kept as they are. Slices borrow from `env` and `entry`.
pub fn withEntry(alloc: Allocator, env: []const []const u8, entry: []const u8) Allocator.Error![]const []const u8 {
    const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return alloc.dupe([]const u8, env);
    const prefix = entry[0 .. eq + 1];
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var found = false;
    for (env) |e| {
        if (std.mem.startsWith(u8, e, prefix)) {
            if (!found) try out.append(alloc, entry);
            found = true;
            continue;
        }
        try out.append(alloc, e);
    }
    if (!found) try out.append(alloc, entry);
    return out.toOwnedSlice(alloc);
}

/// The exit code a shell would report for a `waitpid` status: the code, or
/// 128 plus the signal that ended it.
pub fn exitCode(status: u32) i32 {
    const sig = status & 0x7f;
    if (sig == 0) return @intCast((status >> 8) & 0xff);
    return 128 + @as(i32, @intCast(sig));
}

// --- Tests --------------------------------------------------------------------

const testing = std.testing;

test "messages survive being split anywhere" {
    const a = testing.allocator;
    var wire: std.ArrayListUnmanaged(u8) = .empty;
    defer wire.deinit(a);
    try append(&wire, a, .input, "hi");
    try append(&wire, a, .resize, &(Size{ .cols = 80, .rows = 24 }).encode());
    try appendJson(&wire, a, .welcome, Welcome{ .started = true });
    try append(&wire, a, .end_all, "");

    // Feed one byte at a time; every message comes out whole and in order.
    var d: Decoder = .{};
    defer d.deinit(a);
    var kinds: std.ArrayListUnmanaged(Kind) = .empty;
    defer kinds.deinit(a);
    for (wire.items) |b| {
        try d.feed(a, &.{b});
        while (try d.next()) |f| {
            try kinds.append(a, f.kind);
            switch (f.kind) {
                .input => try testing.expectEqualStrings("hi", f.payload),
                .resize => try testing.expectEqual(@as(u16, 24), Size.decode(f.payload).?.rows),
                .welcome => {
                    const w = try std.json.parseFromSlice(Welcome, a, f.payload, .{});
                    defer w.deinit();
                    try testing.expect(w.value.started);
                },
                else => {},
            }
        }
    }
    try testing.expectEqualSlices(Kind, &.{ .input, .resize, .welcome, .end_all }, kinds.items);
}

test "a length past the limit is refused" {
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    var h: [header_len]u8 = undefined;
    writeHeader(&h, .output, max_payload + 1);
    try d.feed(testing.allocator, &h);
    try testing.expectError(error.TooBig, d.next());
}

test "output is split into chunks" {
    const a = testing.allocator;
    var wire: std.ArrayListUnmanaged(u8) = .empty;
    defer wire.deinit(a);
    const big = try a.alloc(u8, output_chunk * 2 + 10);
    defer a.free(big);
    @memset(big, 'x');
    try appendOutput(&wire, a, big);
    var d: Decoder = .{};
    defer d.deinit(a);
    try d.feed(a, wire.items);
    var total: usize = 0;
    var n: usize = 0;
    while (try d.next()) |f| {
        try testing.expectEqual(Kind.output, f.kind);
        total += f.payload.len;
        n += 1;
    }
    try testing.expectEqual(big.len, total);
    try testing.expectEqual(@as(usize, 3), n);
}

test "hello round-trips through JSON" {
    const a = testing.allocator;
    var wire: std.ArrayListUnmanaged(u8) = .empty;
    defer wire.deinit(a);
    try appendJson(&wire, a, .hello, Hello{
        .session = "7",
        .cols = 120,
        .rows = 32,
        .argv = &.{ "/bin/sh", "-c", "claude \"x\"" },
        .env = &.{"A=b=c"},
        .cwd = "/p",
        .agent = "claude",
    });
    var d: Decoder = .{};
    defer d.deinit(a);
    try d.feed(a, wire.items);
    const f = (try d.next()).?;
    const h = try std.json.parseFromSlice(Hello, a, f.payload, .{});
    defer h.deinit();
    try testing.expectEqualStrings("7", h.value.session);
    try testing.expectEqualStrings("claude \"x\"", h.value.argv[2]);
    try testing.expectEqualStrings("A=b=c", h.value.env[0]);
    try testing.expectEqual(@as(u16, 120), h.value.size().cols);
    try testing.expectEqual(version, h.value.version);
    try testing.expectEqualStrings("claude", h.value.agent);

    // A relay from before `agent`: not an agent, as far as the server knows.
    const old = try std.json.parseFromSlice(Hello, a, "{\"session\":\"3\",\"cols\":80,\"rows\":24}", .{ .ignore_unknown_fields = true });
    defer old.deinit();
    try testing.expectEqualStrings("", old.value.agent);
}

test "an agent's state: its own report wins, else its screen" {
    try testing.expectEqual(control.State.working, agentState(.working, null));
    try testing.expectEqual(control.State.needs_input, agentState(.blocked, null));
    try testing.expectEqual(control.State.done, agentState(.done, null));
    try testing.expectEqual(control.State.idle, agentState(.idle, null));
    try testing.expectEqual(control.State.unknown, agentState(.unknown, null));
    try testing.expectEqual(control.State.needs_input, agentState(.idle, .blocked));
    try testing.expectEqual(control.State.done, agentState(.working, .@"error"));
    try testing.expectEqual(control.State.idle, agentState(.working, .idle));
}

test "agents answer round-trips through JSON" {
    const a = testing.allocator;
    var wire: std.ArrayListUnmanaged(u8) = .empty;
    defer wire.deinit(a);
    const sent = [_]AgentStatus{
        .{ .session = "3", .state = .needs_input, .task = "Fix login" },
        .{ .session = "9", .state = .idle },
    };
    try appendJson(&wire, a, .agents, &sent);
    var d: Decoder = .{};
    defer d.deinit(a);
    try d.feed(a, wire.items);
    const f = (try d.next()).?;
    try testing.expectEqual(Kind.agents, f.kind);
    try testing.expectEqualStrings("[{\"session\":\"3\",\"state\":\"needs-input\",\"task\":\"Fix login\"},{\"session\":\"9\",\"state\":\"idle\",\"task\":\"\"}]", f.payload);
    const got = try std.json.parseFromSlice([]AgentStatus, a, f.payload, .{ .ignore_unknown_fields = true });
    defer got.deinit();
    try testing.expectEqual(@as(usize, 2), got.value.len);
    try testing.expectEqual(control.State.needs_input, got.value[0].state);
    try testing.expectEqualStrings("Fix login", got.value[0].task);
}

test "a size with no cells is not one" {
    try testing.expect(Size.decode(&(Size{ .cols = 0, .rows = 5 }).encode()) == null);
    try testing.expect(Size.decode("short") == null);
}

test "session names and server keys" {
    try testing.expect(validSession("12"));
    try testing.expect(validSession("agent_2-b"));
    try testing.expect(!validSession(""));
    try testing.expect(!validSession("../x"));
    try testing.expect(!validSession("a b"));

    const k = serverKey("/home/me/project", 0);
    try testing.expect(validKey(&k));
    try testing.expectEqualSlices(u8, &k, &serverKey("/home/me/project", 0));
    try testing.expect(!std.mem.eql(u8, &k, &serverKey("/home/me/other", 0)));
    try testing.expect(!std.mem.eql(u8, &k, &serverKey("/home/me/project", 1)));
    try testing.expect(!validKey("../../etc/passwd"));
}

test "a sessions answer names whole sessions" {
    try testing.expect(listed("3\n12\n", "12"));
    try testing.expect(listed("3\n12", "3"));
    try testing.expect(!listed("3\n12\n", "1"));
    try testing.expect(!listed("3\n123\n", "12"));
    try testing.expect(!listed("", "3"));
    try testing.expect(!listed("\n\n", ""));
}

fn testAlive(pid: i32) bool {
    return pid == 200;
}

test "who holds a slot" {
    try testing.expectEqual(@as(?i32, 4242), windowPid("/run/user/1/roost-4242.sock"));
    try testing.expectEqual(@as(?i32, null), windowPid("/run/user/1/roost-x.sock"));
    try testing.expectEqual(@as(?i32, null), windowPid("/run/user/1/other-4242.sock"));
    try testing.expectEqual(@as(?i32, null), windowPid("/run/user/1/roost-0.sock"));

    // No link: nobody holds it.
    try testing.expectEqual(Holder.nobody, holder(null, 100, testAlive));
    // Its own: a reload re-execs in the same process.
    try testing.expectEqual(Holder.self, holder("/run/user/1/roost-100.sock", 100, testAlive));
    // A live window's: a second window on the folder moves on.
    try testing.expectEqual(Holder.other, holder("/run/user/1/roost-200.sock", 100, testAlive));
    // A dead window's: picked up after a crash or Keep Running.
    try testing.expectEqual(Holder.gone, holder("/run/user/1/roost-300.sock", 100, testAlive));
    // A link Roost didn't make.
    try testing.expectEqual(Holder.nobody, holder("/somewhere/else", 100, testAlive));
}

test "a window takes its own slot, then waiting sessions, then a free slot" {
    try testing.expectEqual(@as(?usize, 0), pickSlot(&.{ .free, .taken }));
    try testing.expectEqual(@as(?usize, 1), pickSlot(&.{ .taken, .free, .free }));
    // Sessions left running in slot 2 go before free slot 0.
    try testing.expectEqual(@as(?usize, 2), pickSlot(&.{ .free, .taken, .waiting }));
    // A reload keeps its own slot, whatever waits elsewhere.
    try testing.expectEqual(@as(?usize, 1), pickSlot(&.{ .waiting, .own }));
    try testing.expectEqual(@as(?usize, null), pickSlot(&.{ .taken, .taken }));
}

test "paths" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/run/user/1/roost-sessions/0123456789abcdef.sock", path(&buf, "/run/user/1", "0123456789abcdef", "sock").?);
    try testing.expectEqualStrings("/run/user/1/roost-sessions", dir(&buf, "/run/user/1").?);
    try testing.expectEqualStrings("/run/user/1/roost-sessions/0123456789abcdef-3.history", sessionPath(&buf, "/run/user/1", "0123456789abcdef", "3", "history").?);
}

test "withSocket replaces ROOST_SOCK, or adds it" {
    const a = testing.allocator;
    var buf: [128]u8 = undefined;
    const out = try withSocket(a, &.{ "A=1", "ROOST_SOCK=/old", "B=2" }, "/new", &buf);
    defer a.free(out);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("ROOST_SOCK=/new", out[1]);
    try testing.expectEqualStrings("B=2", out[2]);

    var buf2: [128]u8 = undefined;
    const added = try withSocket(a, &.{"A=1"}, "/new", &buf2);
    defer a.free(added);
    try testing.expectEqualStrings("ROOST_SOCK=/new", added[1]);
}

test "withEntry matches the whole name" {
    const a = testing.allocator;
    const out = try withEntry(a, &.{ "ZDOTDIR_X=1", "ZDOTDIR=/home/me", "B=2" }, "ZDOTDIR=/ghostty/zsh");
    defer a.free(out);
    try testing.expectEqual(@as(usize, 3), out.len);
    try testing.expectEqualStrings("ZDOTDIR_X=1", out[0]);
    try testing.expectEqualStrings("ZDOTDIR=/ghostty/zsh", out[1]);
}

test "exit codes: normal and by signal" {
    try testing.expectEqual(@as(i32, 0), exitCode(0));
    try testing.expectEqual(@as(i32, 3), exitCode(3 << 8));
    try testing.expectEqual(@as(i32, 128 + 9), exitCode(9));
    try testing.expectEqual(@as(i32, 128 + 1), exitCode(1));
}
