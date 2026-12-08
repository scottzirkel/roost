//! The window's side of the session server (docs/session-server.md): what
//! an Agent pane runs, and the few requests the window itself sends.
//!
//! The window's server is named by its project folder and its slot on it
//! (`session_proto.serverKey`), which `claim` picks, and each session by its
//! pane's id.

const std = @import("std");
const c = std.c;
const posix = std.posix;

const proto = @import("core/session_proto.zig");
const sys = @import("core/sys.zig");

const log = std.log.scoped(.roost_sessions);

/// Whether this window's panes run in the session server: the
/// `session-server` setting, or, with it off, a server that still runs this
/// window's sessions (`claim`).
pub var enabled: bool = false;

/// The `session-server` setting, read once at startup.
var configured: bool = false;

/// This binary's path, for the relay command. Read at startup: after a
/// rebuild, `/proc/self/exe` names a deleted file, while this path then
/// holds the new build, which a reload runs too.
var exe_buf: [std.fs.max_path_bytes:0]u8 = undefined;
var exe: ?[:0]const u8 = null;

pub fn init(on: bool) void {
    configured = on;
    enabled = on;
    const n = c.readlink("/proc/self/exe", &exe_buf, exe_buf.len - 1);
    if (n <= 0) {
        configured = false;
        enabled = false;
        return;
    }
    var len: usize = @intCast(n);
    const deleted = " (deleted)";
    if (std.mem.endsWith(u8, exe_buf[0..len], deleted)) len -= deleted.len;
    exe_buf[len] = 0;
    exe = exe_buf[0..len :0];
    if (on) log.info("Agent panes run in the session server ({s} attach)", .{exe.?});
}

/// This binary's path, as `init` read it, or null when it couldn't. An
/// Agent pane's shell runs it when the agent stops (`core/resume.zig`).
pub fn exePath() ?[:0]const u8 {
    return exe;
}

/// The server this window's new Agent panes go to, once `claim` found one.
var key: ?[16]u8 = null;

/// This window's server, or null when Agent panes run as plain panes.
pub fn current() ?[16]u8 {
    return if (enabled) key else null;
}

fn runtimeDir() []const u8 {
    return sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
}

/// Room for a pane's relay command.
pub const Argv = struct {
    items: [max_items][:0]const u8 = undefined,
    key: [17]u8 = undefined,
    id: [16]u8 = undefined,
    agent: [64]u8 = undefined,

    const max_items = 48;
};

/// The command a pane in the session server runs instead of `program`:
/// `roost attach <server> <pane id> [--agent <id>] [--env NAME=value]... --
/// <program>`. The relay starts `program`, with `env` set, only when the
/// session isn't running yet. `agent`, for an Agent pane, names its agent's
/// rules for reading the screen, so the server can say what it's doing
/// without a window. Null when the binary's path is unknown or it doesn't
/// fit. Borrows from `buf`, `env` and `program`.
pub fn paneArgv(buf: *Argv, server: *const [16]u8, id: u32, agent: []const u8, env: []const [:0]const u8, program: []const [:0]const u8) ?[]const [:0]const u8 {
    const path = exe orelse return null;
    if (7 + 2 * env.len + program.len > Argv.max_items) return null;
    @memcpy(buf.key[0..16], server);
    buf.key[16] = 0;
    const id_str = std.fmt.bufPrintSentinel(&buf.id, "{d}", .{id}, 0) catch return null;
    var n: usize = 0;
    for ([_][:0]const u8{ path, "attach", buf.key[0..16 :0], id_str }) |a| {
        buf.items[n] = a;
        n += 1;
    }
    if (agent.len > 0) {
        buf.items[n] = "--agent";
        buf.items[n + 1] = std.fmt.bufPrintSentinel(&buf.agent, "{s}", .{agent}, 0) catch return null;
        n += 2;
    }
    for (env) |e| {
        buf.items[n] = "--env";
        buf.items[n + 1] = e;
        n += 2;
    }
    buf.items[n] = "--";
    n += 1;
    for (program) |a| {
        buf.items[n] = a;
        n += 1;
    }
    return buf.items[0..n];
}

/// Leave what a Shell pane showed before its window quit for session `id`.
/// The server shows it when it starts that session, and drops it when the
/// session is already running, since its own copy of the screen has it.
pub fn leaveHistory(server: *const [16]u8, id: u32, text: []const u8) void {
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{d}", .{id}) catch return;
    var buf: [256]u8 = undefined;
    const path = proto.sessionPath(&buf, runtimeDir(), server, name, "history") orelse return;
    // Scrollback can hold secrets: private to you, as the window's own
    // history files are.
    const fd = c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = c.close(fd);
    var rest = text;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

/// Where the Editor pane with session `id` has Neovim listen: fixed for the
/// session, so a window started after a crash still reaches it. Borrows
/// from `buf`.
pub fn nvimAddress(buf: []u8, server: *const [16]u8, id: u32) ?[]const u8 {
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{d}", .{id}) catch return null;
    const path = proto.sessionPath(buf, runtimeDir(), server, name, "nvim") orelse return null;
    // A Unix socket's path must fit in 108 bytes.
    return if (path.len < 108) path else null;
}

/// Connect to the server `server`, or null when none runs.
fn connect(server: *const [16]u8) ?posix.fd_t {
    var buf: [256]u8 = undefined;
    const path = proto.path(&buf, runtimeDir(), server, "sock") orelse return null;
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
    if (fd < 0) return null;
    var addr: c.sockaddr.un = .{ .family = c.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

fn request(server: *const [16]u8, kind: proto.Kind, payload: []const u8) void {
    const fd = connect(server) orelse return;
    defer _ = c.close(fd);
    var h: [proto.header_len]u8 = undefined;
    proto.writeHeader(&h, kind, payload.len);
    _ = c.send(fd, &h, h.len, c.MSG.NOSIGNAL);
    if (payload.len > 0) _ = c.send(fd, payload.ptr, payload.len, c.MSG.NOSIGNAL);
}

/// End pane `id`'s session in `server`: its pane closed. A no-op when it
/// isn't running.
pub fn end(server: *const [16]u8, id: u32) void {
    var buf: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{d}", .{id}) catch return;
    log.info("ending session {s}", .{name});
    request(server, .end, name);
}

/// End every session of this window: it's quitting.
pub fn endAll() void {
    if (current()) |*k| request(k, .end_all, "");
}

/// The sessions running in `server`, one name per line
/// (`session_proto.listed`), read into `buf`. Null when no server runs, or
/// when it doesn't answer within a second: a server from before `list`
/// never does.
pub fn running(server: *const [16]u8, buf: []u8) ?[]const u8 {
    const fd = connect(server) orelse return null;
    defer _ = c.close(fd);
    var h: [proto.header_len]u8 = undefined;
    proto.writeHeader(&h, .list, 0);
    if (c.send(fd, &h, h.len, c.MSG.NOSIGNAL) != h.len) return null;
    const deadline = sys.milliTimestamp() + 1000;
    if (!readFull(fd, &h, deadline)) return null;
    if (h[0] != @intFromEnum(proto.Kind.sessions)) return null;
    const len = std.mem.readInt(u32, h[1..5], .little);
    if (len > buf.len) return null;
    if (!readFull(fd, buf[0..len], deadline)) return null;
    return buf[0..len];
}

/// Fill `out` from `fd` by `deadline` (`sys.milliTimestamp`), or false.
fn readFull(fd: posix.fd_t, out: []u8, deadline: i64) bool {
    var got: usize = 0;
    while (got < out.len) {
        const left = deadline - sys.milliTimestamp();
        if (left <= 0) return false;
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&fds, @intCast(left)) catch return false;
        if (ready == 0) return false;
        const n = c.recv(fd, out[got..].ptr, out.len - got, 0);
        if (n == 0) return false;
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return false;
        }
        got += @intCast(n);
    }
    return true;
}

/// The server's pid, from the socket, or null when none runs. The window
/// takes `roost shell` and `roost run` from the processes below it too,
/// since they are this window's panes (`core/caller.zig`).
pub fn serverPid() ?i32 {
    const k = current() orelse return null;
    const fd = connect(&k) orelse return null;
    defer _ = c.close(fd);
    const Cred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Cred = .{ .pid = 0, .uid = 0, .gid = 0 };
    var len: c.socklen_t = @sizeOf(Cred);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.PEERCRED, &cred, &len) != 0 or cred.pid <= 0) return null;
    return cred.pid;
}

/// Take this window's server slot on `project`, and point the slot's window
/// link at `window_sock`, this window's socket. The slot is its own after a
/// reload, else one where a gone window's sessions wait (a crash, or Keep
/// Running), else the first free one (`session_proto.pickSlot`). A
/// session's programs reach the window through the link (`ROOST_SOCK`), so
/// their hooks still arrive after the window restarts with a new pid.
/// Called when the window opens a project, before its panes are built.
///
/// With the setting off, the window still takes a slot whose server runs
/// sessions it should pick up (`stillRuns`), and its panes run there until
/// it quits. So turning the setting off takes effect at the next window
/// start after a quit, the way a reload never ends what runs in the server.
pub fn claim(project: []const u8, window_sock: []const u8) void {
    if (exe == null) return;
    const runtime = runtimeDir();
    var dir_buf: [256:0]u8 = undefined;
    const d = proto.dir(&dir_buf, runtime) orelse return;
    dir_buf[d.len] = 0;
    if (configured) _ = c.mkdir(&dir_buf, 0o700);

    // Under a lock, so two windows opening on one folder at once don't both
    // take the same slot.
    var lock_buf: [256]u8 = undefined;
    const lock_path = std.fmt.bufPrintSentinel(&lock_buf, "{s}/claim.lock", .{d}, 0) catch return;
    const lock_fd = c.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
    defer if (lock_fd >= 0) {
        _ = c.close(lock_fd);
    };
    if (lock_fd >= 0) _ = c.flock(lock_fd, c.LOCK.EX);

    const previous = key;
    key = null;
    enabled = configured;
    var slots: [proto.max_slots]proto.Slot = undefined;
    for (&slots, 0..) |*s, i| s.* = slotState(runtime, &proto.serverKey(project, @intCast(i)));
    if (proto.pickSlot(&slots)) |slot| {
        const k = proto.serverKey(project, @intCast(slot));
        if (configured or stillRuns(&k, slots[slot])) {
            if (!linkTo(&k, window_sock)) return;
            key = k;
            enabled = true;
            writeProject(&k, project);
            log.info("session server {s} (slot {d} on {s}{s})", .{ &k, slot, project, if (slots[slot] == .waiting) ", where sessions wait" else "" });
            if (!configured) log.info("session-server is off, but this window's sessions still run in {s}: its panes stay there until the window quits", .{&k});
            upgradeServer(&k);
        } else if (slots[slot] == .own) {
            // Off after a reload, with nothing left running: let the slot go.
            var own_buf: [256]u8 = undefined;
            if (proto.path(&own_buf, runtime, &k, "window")) |p| _ = c.unlink(p);
            if (proto.path(&own_buf, runtime, &k, "project")) |p| _ = c.unlink(p);
        }
    } else if (configured) log.warn("{d} windows already hold {s}'s session servers; Agent panes run as plain panes", .{ proto.max_slots, project });

    // A project switch: the old project's link would keep its slot taken.
    if (previous) |*old| if (key == null or !std.mem.eql(u8, old, &key.?)) {
        var old_buf: [256]u8 = undefined;
        if (proto.path(&old_buf, runtime, old, "window")) |p| _ = c.unlink(p);
        if (proto.path(&old_buf, runtime, old, "project")) |p| _ = c.unlink(p);
    };
}

/// With the setting off, whether the window should still take slot `slot`'s
/// server `k`: it's this window's own after a reload, or a gone window's
/// after a crash or Keep Running, and sessions still run there. Starting
/// those panes outside it would run each program twice: a second agent on
/// the same conversation, a second Neovim on the same file.
fn stillRuns(k: *const [16]u8, slot: proto.Slot) bool {
    if (slot != .own and slot != .waiting) return false;
    var buf: [4096]u8 = undefined;
    // No list in time: assume it runs sessions if it answers at all.
    const names = running(k, &buf) orelse return answers(k);
    return names.len > 0;
}

/// Have the server `server` run this window's build, keeping its sessions.
/// After a reload into a new build, or in a window started after a crash, the
/// server may still run an older one, and it keeps that build until its last
/// session ends unless asked. It re-execs in place and the panes' relays wait
/// meanwhile, so this goes before the panes are built. Only when this window
/// runs the file at its path: a window still on an older build mustn't move
/// its server past itself. The server does nothing when it runs this build
/// already, and nothing happens when no server runs.
fn upgradeServer(server: *const [16]u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &buf, buf.len);
    if (n <= 0) return;
    const path = buf[0..@intCast(n)];
    if (std.mem.endsWith(u8, path, " (deleted)")) return;
    request(server, .upgrade, path);
}

/// How a window opening a project sees the slot of server `k`.
fn slotState(runtime: []const u8, k: *const [16]u8) proto.Slot {
    var link_buf: [256]u8 = undefined;
    const link = proto.path(&link_buf, runtime, k, "window") orelse return .taken;
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = c.readlink(link, &target_buf, target_buf.len);
    const target: ?[]const u8 = if (n > 0) target_buf[0..@intCast(n)] else null;
    return switch (proto.holder(target, c.getpid(), alive)) {
        .self => .own,
        .other => .taken,
        .nobody => .free,
        .gone => if (answers(k)) .waiting else .free,
    };
}

/// Whether the server `k` runs.
fn answers(k: *const [16]u8) bool {
    const fd = connect(k) orelse return false;
    _ = c.close(fd);
    return true;
}

/// Note which project the server `k` is for, so `roost status --all` and
/// `roost reopen` can name it while its sessions wait for a window
/// (`core/kept_windows.zig`).
fn writeProject(k: *const [16]u8, project: []const u8) void {
    var buf: [256]u8 = undefined;
    const p = proto.path(&buf, runtimeDir(), k, "project") orelse return;
    var tmp_buf: [256]u8 = undefined;
    const tmp = proto.path(&tmp_buf, runtimeDir(), k, "project.new") orelse return;
    const fd = c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return;
    var rest = project;
    while (rest.len > 0) {
        const w = c.write(fd, rest.ptr, rest.len);
        if (w <= 0) break;
        rest = rest[@intCast(w)..];
    }
    _ = c.close(fd);
    if (rest.len > 0 or c.rename(tmp, p) != 0) _ = c.unlink(tmp);
}

/// Let go of this window's slot as it quits, after `endAll`: its sessions
/// are ending, so nothing waits there for a window, and the slot is free for
/// the next one. Keep Running and a crash skip this, which is how the
/// sessions they leave behind are found.
pub fn release() void {
    const k = current() orelse return;
    var buf: [256]u8 = undefined;
    if (proto.path(&buf, runtimeDir(), &k, "window")) |p| _ = c.unlink(p);
    if (proto.path(&buf, runtimeDir(), &k, "project")) |p| _ = c.unlink(p);
}

fn alive(pid: i32) bool {
    return c.kill(pid, @enumFromInt(0)) == 0 or posix.errno(-1) != .SRCH;
}

fn linkTo(server: *const [16]u8, window_sock: []const u8) bool {
    var link_buf: [256]u8 = undefined;
    const link = proto.path(&link_buf, runtimeDir(), server, "window") orelse return false;
    var tmp_buf: [256]u8 = undefined;
    const tmp = proto.path(&tmp_buf, runtimeDir(), server, "window.new") orelse return false;
    var target_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (window_sock.len >= target_buf.len) return false;
    @memcpy(target_buf[0..window_sock.len], window_sock);
    target_buf[window_sock.len] = 0;
    _ = c.unlink(tmp);
    if (c.symlink(&target_buf, tmp) != 0 or c.rename(tmp, link) != 0) {
        log.warn("could not link {s} to this window", .{link});
        return false;
    }
    log.info("{s} -> {s}", .{ link, window_sock });
    return true;
}
