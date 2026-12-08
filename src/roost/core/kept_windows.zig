//! Windows that are gone while their panes keep running.
//!
//! WHY: with the session server on, a window's Agent, Shell and Editor panes
//! run in a server of the window's own (docs/session-server.md). Quitting with
//! Keep Running, or a crash, ends the window but not its server, so an agent
//! can go on working with no window showing it. Opening the project again
//! picks the sessions up. Until then they're easy to forget, and an agent
//! keeps spending tokens, so `roost status --all`, the bar and `roost reopen`
//! list these windows.
//!
//! A server's sessions wait for a window when its socket answers and its
//! `window` link names a window that has died. Its project comes from the
//! `project` file the window wrote when it took the slot, since the server's
//! name is a hash (`session_proto.path`). A window that quits ends its
//! sessions and removes its link, so its server isn't listed while it ends
//! them.
//!
//! Each one also says what its agent is doing: the server reads its Agent
//! panes' screens and keeps what they report with program status, and
//! answers `status` (`session_proto.Kind.status`). Without that, an agent
//! left running would be invisible until you reopened its project: hooks
//! report to the window, which is gone.
//!
//! Plain std, so a Mac Roost can share it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const proto = @import("session_proto.zig");
const control = @import("control.zig");
const sys = @import("sys.zig");
const posix = @import("posix.zig");

/// A window that's gone, whose sessions still run.
pub const Kept = struct {
    /// The window's project folder.
    project: []const u8,
    /// The server's name.
    key: [16]u8,
    /// What its agent is doing: the most urgent across its Agent panes, as
    /// a window's `status` gives it. Unknown when the server didn't say, as
    /// one from before `status` doesn't.
    state: control.State = .unknown,
    /// What that agent says it's working on, or "".
    task: []const u8 = "",
};

/// How to tell what runs, so tests can stand in for the system.
pub const Probe = struct {
    /// Whether the process `pid` runs.
    alive: *const fn (i32) bool,
    /// Whether a server answers at the socket `path`.
    answers: *const fn ([:0]const u8) bool,
    /// What the agents in the server at `path` are doing, or null when it
    /// doesn't say. Allocations live in the arena.
    agents: *const fn (Allocator, [:0]const u8) ?[]const proto.AgentStatus,
};

/// The real system: signal 0 for a process, a connect for a server, and a
/// `status` message for its agents.
pub const system: Probe = .{ .alive = sysAlive, .answers = sysAnswers, .agents = sysAgents };

/// How long a server gets to answer `status`. Short: the bar asks every
/// second, and a server from before `status` never answers.
const status_timeout_ms = 300;

fn sysAlive(pid: i32) bool {
    posix.kill(pid, @enumFromInt(0)) catch |e| return e != error.ProcessNotFound;
    return true;
}

fn sysAnswers(path: [:0]const u8) bool {
    const addr = posix.UnixAddress.init(path) catch return false;
    // Non-blocking: a server too busy to take the connection yet still
    // runs, and a bar asking every second mustn't hang on it.
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK, 0) catch return false;
    defer posix.close(fd);
    posix.connect(fd, addr.any(), addr.len()) catch |e| return e == error.WouldBlock;
    return true;
}

fn sysAgents(arena: Allocator, path: [:0]const u8) ?[]const proto.AgentStatus {
    const addr = posix.UnixAddress.init(path) catch return null;
    const fd = posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0) catch return null;
    defer posix.close(fd);
    // A Unix socket's connect waits at most the send timeout too.
    const timeout: posix.timeval = .{ .sec = 0, .usec = status_timeout_ms * 1000 };
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&timeout)) catch return null;
    posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&timeout)) catch return null;
    posix.connect(fd, addr.any(), addr.len()) catch return null;
    var h: [proto.header_len]u8 = undefined;
    proto.writeHeader(&h, .status, 0);
    _ = posix.send(fd, &h, posix.MSG.NOSIGNAL) catch return null;

    var dec: proto.Decoder = .{};
    var buf: [4096]u8 = undefined;
    const deadline = sys.milliTimestamp() + status_timeout_ms;
    while (sys.milliTimestamp() < deadline) {
        const n = posix.read(fd, &buf) catch return null;
        if (n == 0) return null;
        dec.feed(arena, buf[0..n]) catch return null;
        const f = (dec.next() catch return null) orelse continue;
        if (f.kind != .agents) return null;
        return std.json.parseFromSliceLeaky([]proto.AgentStatus, arena, f.payload, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch null;
    }
    return null;
}

/// The state that most wants you across `agents`, and the task of the first
/// agent in that state that names one, so the two describe the same agent.
/// The order is a window's (`agent_detect.State.attention`).
pub fn rollup(agents: []const proto.AgentStatus) struct { state: control.State, task: []const u8 } {
    var state: control.State = .unknown;
    var task: []const u8 = "";
    for (agents) |a| {
        if (urgency(a.state) > urgency(state)) {
            state = a.state;
            task = a.task;
        } else if (a.state == state and task.len == 0) task = a.task;
    }
    return .{ .state = state, .task = task };
}

fn urgency(s: control.State) u8 {
    return switch (s) {
        .needs_input => 4,
        .done => 3,
        .working => 2,
        .idle => 1,
        .unknown => 0,
    };
}

/// Every window whose sessions wait in a server under `runtime_dir`, sorted
/// by project folder, with what its agent is doing. A project shows once,
/// even when two of its windows are gone, with the more urgent of their
/// states. Allocations live in `arena`.
pub fn list(arena: Allocator, runtime_dir: []const u8, probe: Probe) ![]Kept {
    var out: std.ArrayListUnmanaged(Kept) = .empty;
    var dir_buf: [256]u8 = undefined;
    const dir_path = proto.dir(&dir_buf, runtime_dir) orelse return out.items;
    var dir = std.Io.Dir.openDirAbsolute(sys.io(), dir_path, .{ .iterate = true }) catch return out.items;
    defer dir.close(sys.io());
    var it = dir.iterate();
    while (it.next(sys.io()) catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".sock")) continue;
        const key = entry.name[0 .. entry.name.len - ".sock".len];
        if (!proto.validKey(key)) continue;
        const k = (try waiting(arena, dir, runtime_dir, key, probe)) orelse continue;
        const dup = for (out.items) |*o| {
            if (std.mem.eql(u8, o.project, k.project)) break o;
        } else null;
        if (dup) |o| {
            if (urgency(k.state) > urgency(o.state)) o.* = k;
        } else try out.append(arena, k);
    }
    std.mem.sort(Kept, out.items, {}, before);
    return out.items;
}

fn before(_: void, a: Kept, b: Kept) bool {
    return std.mem.order(u8, a.project, b.project) == .lt;
}

/// The server `key`, when a gone window's sessions wait in it.
fn waiting(arena: Allocator, dir: std.Io.Dir, runtime_dir: []const u8, key: []const u8, probe: Probe) !?Kept {
    var name_buf: [32]u8 = undefined;
    const link = std.fmt.bufPrint(&name_buf, "{s}.window", .{key}) catch return null;
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = dir.readLink(sys.io(), link, &target_buf) catch return null;
    if (proto.holder(target_buf[0..n], 0, probe.alive) != .gone) return null;

    var sock_buf: [256]u8 = undefined;
    const sock = proto.path(&sock_buf, runtime_dir, key, "sock") orelse return null;
    if (!probe.answers(sock)) return null;

    const project_name = std.fmt.bufPrint(&name_buf, "{s}.project", .{key}) catch return null;
    const text = dir.readFileAlloc(sys.io(), project_name, arena, .limited(std.fs.max_path_bytes)) catch return null;
    const project = std.mem.trim(u8, text, " \t\r\n");
    if (project.len == 0 or project[0] != '/') return null;
    var k: Kept = .{ .project = project, .key = undefined };
    @memcpy(&k.key, key[0..16]);
    if (probe.agents(arena, sock)) |agents| {
        const r = rollup(agents);
        k.state = r.state;
        k.task = r.task;
    }
    return k;
}

/// The projects in `projects` that have no entry in `kept`. `roost reopen`
/// opens each kept window, so a project both closed and kept opens once.
pub fn without(arena: Allocator, projects: []const []const u8, kept: []const Kept) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (projects) |p| {
        const found = for (kept) |k| {
            if (std.mem.eql(u8, k.project, p)) break true;
        } else false;
        if (!found) try out.append(arena, p);
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Tests (run with `zig test src/roost/core/kept_windows.zig`)
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testAlive(pid: i32) bool {
    return pid == 200;
}

fn testAnswers(path: [:0]const u8) bool {
    // The server for "dddd…" has ended, leaving its socket file behind.
    return std.mem.indexOf(u8, path, "dddddddddddddddd") == null;
}

fn testAgents(_: Allocator, path: [:0]const u8) ?[]const proto.AgentStatus {
    // "aaaa…" has an agent waiting for you and one working; "1111…", app's
    // second gone window, one that's done; "bbbb…" is from before `status`.
    if (std.mem.indexOf(u8, path, "aaaaaaaaaaaaaaaa") != null) return &.{
        .{ .session = "2", .state = .working, .task = "Write tests" },
        .{ .session = "5", .state = .needs_input, .task = "Fix login" },
    };
    if (std.mem.indexOf(u8, path, "1111111111111111") != null) return &.{
        .{ .session = "2", .state = .done },
    };
    return null;
}

const test_probe: Probe = .{ .alive = testAlive, .answers = testAnswers, .agents = testAgents };

fn addServer(dir: std.Io.Dir, key: []const u8, window: ?[]const u8, project: ?[]const u8) !void {
    var buf: [64]u8 = undefined;
    try dir.writeFile(sys.io(), .{ .sub_path = try std.fmt.bufPrint(&buf, "roost-sessions/{s}.sock", .{key}), .data = "" });
    if (window) |w| try dir.symLink(sys.io(), w, try std.fmt.bufPrint(&buf, "roost-sessions/{s}.window", .{key}), .{});
    if (project) |p| try dir.writeFile(sys.io(), .{ .sub_path = try std.fmt.bufPrint(&buf, "roost-sessions/{s}.project", .{key}), .data = p });
}

test "lists the servers whose window is gone, by project" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const runtime = try tmp.dir.realPathFileAlloc(sys.io(), ".", a);
    try tmp.dir.createDirPath(sys.io(), "roost-sessions");
    const d = try tmp.dir.openDir(sys.io(), "roost-sessions", .{});
    defer d.close(sys.io());

    // Gone windows, with their projects: listed, sorted.
    try addServer(tmp.dir, "aaaaaaaaaaaaaaaa", "/run/user/1/roost-300.sock", "/home/me/web\n");
    try addServer(tmp.dir, "bbbbbbbbbbbbbbbb", "/run/user/1/roost-301.sock", "/home/me/app");
    // A second gone window on the same project: listed once.
    try addServer(tmp.dir, "1111111111111111", "/run/user/1/roost-302.sock", "/home/me/app");
    // A live window's server: not waiting.
    try addServer(tmp.dir, "cccccccccccccccc", "/run/user/1/roost-200.sock", "/home/me/live");
    // A server that has ended: not waiting.
    try addServer(tmp.dir, "dddddddddddddddd", "/run/user/1/roost-303.sock", "/home/me/ended");
    // A window that quit and removed its link, while its server ends.
    try addServer(tmp.dir, "eeeeeeeeeeeeeeee", null, "/home/me/quit");
    // A server from before windows wrote their project: nothing to open.
    try addServer(tmp.dir, "ffffffffffffffff", "/run/user/1/roost-304.sock", null);
    // Not a server's socket.
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "roost-sessions/claim.lock", .data = "" });

    const kept = try list(a, runtime, test_probe);
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expectEqualStrings("/home/me/app", kept[0].project);
    try testing.expectEqualStrings("/home/me/web", kept[1].project);
    try testing.expectEqualStrings("aaaaaaaaaaaaaaaa", &kept[1].key);
    // What their agents do: the most urgent, with its own task.
    try testing.expectEqual(control.State.needs_input, kept[1].state);
    try testing.expectEqualStrings("Fix login", kept[1].task);
    // Of app's two gone windows, the one whose agent is done; the other's
    // server didn't say.
    try testing.expectEqual(control.State.done, kept[0].state);
    try testing.expectEqualStrings("1111111111111111", &kept[0].key);
}

test "rollup: the most urgent state, with its own task" {
    const none = rollup(&.{});
    try testing.expectEqual(control.State.unknown, none.state);
    try testing.expectEqualStrings("", none.task);

    const r = rollup(&.{
        .{ .session = "1", .state = .idle, .task = "Old" },
        .{ .session = "2", .state = .done },
        .{ .session = "3", .state = .working, .task = "Busy" },
        .{ .session = "4", .state = .done, .task = "Finished" },
    });
    try testing.expectEqual(control.State.done, r.state);
    try testing.expectEqualStrings("Finished", r.task);
}

test "no sessions folder: nothing waits" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const runtime = try tmp.dir.realPathFileAlloc(sys.io(), ".", arena.allocator());
    try testing.expectEqual(@as(usize, 0), (try list(arena.allocator(), runtime, test_probe)).len);
}

test "without: closed projects that aren't kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const kept = [_]Kept{.{ .project = "/home/me/app", .key = "aaaaaaaaaaaaaaaa".* }};
    const rest = try without(arena.allocator(), &.{ "/home/me/web", "/home/me/app" }, &kept);
    try testing.expectEqual(@as(usize, 1), rest.len);
    try testing.expectEqualStrings("/home/me/web", rest[0]);
}

/// A pretend server: takes one connection on `fd`, reads a `status`
/// message, and answers `reply` as `agents`, or says nothing when it's
/// null, as a server from before `status` does.
fn fakeServer(fd: posix.socket_t, reply: ?[]const u8) void {
    const conn = posix.accept(fd, null, null, posix.SOCK.CLOEXEC) catch return;
    defer posix.close(conn);
    var h: [proto.header_len]u8 = undefined;
    var got: usize = 0;
    while (got < h.len) {
        const n = posix.read(conn, h[got..]) catch return;
        if (n == 0) return;
        got += n;
    }
    if (h[0] != @intFromEnum(proto.Kind.status)) return;
    const r = reply orelse {
        // Hold the connection open past the client's wait.
        sys.sleep(2 * status_timeout_ms * std.time.ns_per_ms);
        return;
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(testing.allocator);
    proto.append(&out, testing.allocator, .agents, r) catch return;
    _ = posix.write(conn, out.items) catch {};
}

test "the system probe asks a server what its agents do" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(sys.io(), ".", a);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/s.sock", .{dir}, 0);
    if (path.len >= 108) return error.SkipZigTest;
    const addr = try posix.UnixAddress.init(path);
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer posix.close(fd);
    try posix.bind(fd, addr.any(), addr.len());
    try posix.listen(fd, 1);

    {
        const t = try std.Thread.spawn(.{}, fakeServer, .{ fd, @as(?[]const u8, "[{\"session\":\"2\",\"state\":\"working\",\"task\":\"Fix login\",\"later\":1}]") });
        defer t.join();
        const agents = system.agents(a, path).?;
        try testing.expectEqual(@as(usize, 1), agents.len);
        try testing.expectEqual(control.State.working, agents[0].state);
        try testing.expectEqualStrings("Fix login", agents[0].task);
    }
    {
        // A server from before `status`: no answer, and no long wait.
        const t = try std.Thread.spawn(.{}, fakeServer, .{ fd, @as(?[]const u8, null) });
        defer t.join();
        const started = sys.milliTimestamp();
        try testing.expect(system.agents(a, path) == null);
        try testing.expect(sys.milliTimestamp() - started < 2 * status_timeout_ms);
    }
}

test "the system probe" {
    // init runs, though we may not signal it.
    try testing.expect(system.alive(1));
    try testing.expect(!system.answers("/nonexistent/roost-sessions/0000000000000000.sock"));
    try testing.expect(system.agents(testing.allocator, "/nonexistent/roost-sessions/0000000000000000.sock") == null);
}
