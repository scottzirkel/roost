//! What a session server hands to a newer build of itself when it upgrades
//! in place.
//!
//! WHY: a reload re-execs the window into a new build, but the window's
//! session server (docs/session-server.md) would keep running the build it
//! started with until its last session ended. So the window asks its server
//! to upgrade (`session_proto.Kind.upgrade`), and the server re-execs itself
//! into the new build in place. The pid stays the same, so the programs stay
//! its children, and the open files it needs stay open across the exec: the
//! listening socket, each pty and each relay's connection. Everything else
//! it knew goes to the new code in a memory file, in this format: which file
//! is which, each session's size and timers, the bytes not yet delivered,
//! and a snapshot of each screen, from which the new code builds its copy
//! of the screen again.
//!
//! The format is a line of JSON, then the bytes it refers to (`Blob`). A new
//! build must keep reading what an older one writes: add fields with
//! defaults, never rename or drop one, and bump `format` only when that
//! can't be done. Before it execs, the old server has the new build
//! rehearse the takeover on this state in a throwaway process (`roost
//! server --try-resume <fd>`), so a build that can't read it, or crashes
//! building the screens from it, is never run.
//!
//! Plain std, so it's tested without Ghostty.

const std = @import("std");
const Allocator = std.mem.Allocator;
const program_status = @import("program_status.zig");
const detect = @import("agent_detect.zig");

/// The format this build writes.
pub const format: u16 = 1;

/// Whether this build reads state written in format `f`.
pub fn reads(f: u16) bool {
    return f == 1;
}

/// Bytes after the JSON line, by their offset into that area.
pub const Blob = struct {
    off: u64 = 0,
    len: u64 = 0,
};

pub const Session = struct {
    name: []const u8,
    pid: i32,
    /// The pty's controlling side, or -1 once it closed.
    master: i32,
    cols: u16,
    rows: u16,
    width_px: u16 = 0,
    height_px: u16 = 0,
    window_pid: i32 = 0,
    /// When an end request's hangup turns into a kill, in ms since the epoch.
    kill_at: ?i64 = null,
    /// When the pty gets its real size back after a prompt redraw.
    unshrink_at: ?i64 = null,
    /// The shell was at its prompt. The snapshot doesn't carry prompt marks,
    /// so the new code has the shell draw its prompt again.
    at_prompt: bool = false,
    /// A test recording's file, or -1.
    record_fd: i32 = -1,
    /// The snapshot of the screen.
    screen: Blob = .{},
    /// Keystrokes the program hasn't read yet.
    to_pty: Blob = .{},
    /// What the program said it's doing (OSC 7501), record by record. A
    /// build from before 2026-12-08 leaves it out.
    status: []const program_status.Record = &.{},
    /// An Agent pane's ruleset (`session_proto.Hello.agent`), or "" for
    /// other panes. A build from before 2026-12-08 leaves it out, and a
    /// window that attaches again says.
    agent: []const u8 = "",
    /// What the server last read on an agent's screen.
    agent_state: detect.State = .idle,
};

/// A connection: a relay, or a window's request.
pub const Client = struct {
    fd: i32,
    /// The session it shows, if it's an attached relay.
    session: ?[]const u8 = null,
    /// Close it once `out` is written.
    closing: bool = false,
    /// Bytes queued for it and not yet sent.
    out: Blob = .{},
    /// Bytes read from it that aren't a whole message yet.
    in: Blob = .{},
};

pub const State = struct {
    format: u16 = format,
    listen_fd: i32,
    started_ms: i64,
    had_session: bool,
    sessions: []const Session = &.{},
    clients: []const Client = &.{},
};

/// Builds the state's bytes: add each blob, then `finish`.
pub const Writer = struct {
    blobs: std.ArrayListUnmanaged(u8) = .empty,

    pub fn deinit(self: *Writer, alloc: Allocator) void {
        self.blobs.deinit(alloc);
    }

    pub fn add(self: *Writer, alloc: Allocator, bytes: []const u8) Allocator.Error!Blob {
        const off = self.blobs.items.len;
        try self.blobs.appendSlice(alloc, bytes);
        return .{ .off = off, .len = bytes.len };
    }

    /// The JSON line, then the blobs. Caller frees.
    pub fn finish(self: *Writer, alloc: Allocator, state: State) Allocator.Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        std.json.Stringify.value(state, .{}, &aw.writer) catch return error.OutOfMemory;
        aw.writer.writeByte('\n') catch return error.OutOfMemory;
        aw.writer.writeAll(self.blobs.items) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }
};

pub const Parsed = struct {
    json: std.json.Parsed(State),
    blobs: []const u8,

    pub fn state(self: *const Parsed) State {
        return self.json.value;
    }

    /// A blob's bytes, or null when it points outside the state.
    pub fn blob(self: *const Parsed, b: Blob) ?[]const u8 {
        if (b.off > self.blobs.len or b.len > self.blobs.len - b.off) return null;
        return self.blobs[@intCast(b.off)..][0..@intCast(b.len)];
    }

    pub fn deinit(self: *Parsed) void {
        self.json.deinit();
    }
};

pub const ParseError = error{ NotState, UnknownFormat } || Allocator.Error;

/// Read state written by `Writer`. Borrows from `bytes`.
pub fn parse(alloc: Allocator, bytes: []const u8) ParseError!Parsed {
    const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.NotState;
    const json = std.json.parseFromSlice(State, alloc, bytes[0..nl], .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotState,
    };
    if (!reads(json.value.format)) {
        json.deinit();
        return error.UnknownFormat;
    }
    return .{ .json = json, .blobs = bytes[nl + 1 ..] };
}

// --- Tests --------------------------------------------------------------------

const testing = std.testing;

test "state round-trips, blobs included" {
    const a = testing.allocator;
    var w: Writer = .{};
    defer w.deinit(a);
    // Screens hold raw escape codes and any bytes at all.
    const screen = "\x1b[2J\x1b[1;1Hhello\n\xff\x00world";
    const sessions = [_]Session{
        .{ .name = "3", .pid = 100, .master = 7, .cols = 120, .rows = 32, .window_pid = 50, .at_prompt = true, .screen = try w.add(a, screen), .to_pty = try w.add(a, "ls\r"), .agent = "claude", .agent_state = .done },
        .{ .name = "4", .pid = 101, .master = -1, .cols = 80, .rows = 24, .kill_at = 1_765_000_000_000, .status = &.{
            .{ .state = .working, .seq = 2 },
            .{ .id = "deploy/us", .state = .blocked, .kind = .auth, .msg = "Log in", .seq = 3 },
        } },
    };
    const clients = [_]Client{
        .{ .fd = 9, .session = "3", .out = try w.add(a, "queued") },
        .{ .fd = 10, .closing = true, .in = try w.add(a, "\x04\x02") },
    };
    const bytes = try w.finish(a, .{ .listen_fd = 3, .started_ms = 42, .had_session = true, .sessions = &sessions, .clients = &clients });
    defer a.free(bytes);

    var p = try parse(a, bytes);
    defer p.deinit();
    const st = p.state();
    try testing.expectEqual(@as(i32, 3), st.listen_fd);
    try testing.expect(st.had_session);
    try testing.expectEqual(@as(usize, 2), st.sessions.len);
    try testing.expectEqualStrings("3", st.sessions[0].name);
    try testing.expectEqual(@as(i32, 7), st.sessions[0].master);
    try testing.expect(st.sessions[0].at_prompt);
    try testing.expectEqualStrings(screen, p.blob(st.sessions[0].screen).?);
    try testing.expectEqualStrings("ls\r", p.blob(st.sessions[0].to_pty).?);
    try testing.expectEqual(@as(?i64, 1_765_000_000_000), st.sessions[1].kill_at);
    try testing.expectEqualStrings("", p.blob(st.sessions[1].screen).?);
    try testing.expectEqual(@as(usize, 0), st.sessions[0].status.len);
    try testing.expectEqualStrings("claude", st.sessions[0].agent);
    try testing.expectEqual(detect.State.done, st.sessions[0].agent_state);
    // Not an agent, as a build from before `agent` writes every session.
    try testing.expectEqualStrings("", st.sessions[1].agent);
    try testing.expectEqual(detect.State.idle, st.sessions[1].agent_state);
    const status = st.sessions[1].status;
    try testing.expectEqual(@as(usize, 2), status.len);
    try testing.expectEqual(program_status.State.working, status[0].state);
    try testing.expectEqualStrings("deploy/us", status[1].id);
    try testing.expectEqual(program_status.Kind.auth, status[1].kind.?);
    try testing.expectEqualStrings("Log in", status[1].msg);
    try testing.expectEqual(@as(u64, 3), status[1].seq);
    try testing.expectEqualStrings("3", st.clients[0].session.?);
    try testing.expectEqualStrings("queued", p.blob(st.clients[0].out).?);
    try testing.expect(st.clients[1].session == null);
    try testing.expectEqualStrings("\x04\x02", p.blob(st.clients[1].in).?);
}

test "a newer build's extra fields are ignored" {
    const a = testing.allocator;
    var p = try parse(a, "{\"format\":1,\"listen_fd\":3,\"started_ms\":0,\"had_session\":false,\"later\":true}\n");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 0), p.state().sessions.len);
}

test "unknown formats and broken state are refused" {
    const a = testing.allocator;
    try testing.expectError(error.UnknownFormat, parse(a, "{\"format\":99,\"listen_fd\":3,\"started_ms\":0,\"had_session\":false}\n"));
    try testing.expectError(error.NotState, parse(a, "no newline"));
    try testing.expectError(error.NotState, parse(a, "{not json\n"));
    try testing.expect(reads(format));
}

test "a blob outside the state is refused" {
    const a = testing.allocator;
    var p = try parse(a, "{\"listen_fd\":3,\"started_ms\":0,\"had_session\":false}\nabc");
    defer p.deinit();
    try testing.expectEqualStrings("bc", p.blob(.{ .off = 1, .len = 2 }).?);
    try testing.expect(p.blob(.{ .off = 2, .len = 5 }) == null);
    try testing.expect(p.blob(.{ .off = 9, .len = 0 }) == null);
    try testing.expect(p.blob(.{ .off = std.math.maxInt(u64), .len = 1 }) == null);
}
