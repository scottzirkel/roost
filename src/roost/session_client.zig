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

/// Whether Agent panes run in the session server. Set once at startup from
/// the `session-server` setting.
pub var enabled: bool = false;

/// This binary's path, for the relay command. Read at startup: after a
/// rebuild, `/proc/self/exe` names a deleted file, while this path then
/// holds the new build, which a reload runs too.
var exe_buf: [std.fs.max_path_bytes:0]u8 = undefined;
var exe: ?[:0]const u8 = null;

pub fn init(on: bool) void {
    enabled = on;
    const n = c.readlink("/proc/self/exe", &exe_buf, exe_buf.len - 1);
    if (n <= 0) {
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

/// The server this window's new Agent panes go to, once `claim` found one.
var key: ?[16]u8 = null;

/// This window's server, or null when Agent panes run as plain panes.
pub fn current() ?[16]u8 {
    return if (enabled) key else null;
}

fn runtimeDir() []const u8 {
    return sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
}

/// Room for an Agent pane's relay command.
pub const Argv = struct {
    items: [8][:0]const u8 = undefined,
    key: [17]u8 = undefined,
    id: [16]u8 = undefined,
};

/// The command an Agent pane runs instead of `/bin/sh -c <command>`:
/// `roost attach <server> <pane id> -- /bin/sh -c <command>`. The relay
/// starts the command only when the session isn't running yet. Null when
/// the binary's path is unknown. Borrows from `buf` and `command`.
pub fn paneArgv(buf: *Argv, server: *const [16]u8, id: u32, command: [:0]const u8) ?[]const [:0]const u8 {
    const path = exe orelse return null;
    @memcpy(buf.key[0..16], server);
    buf.key[16] = 0;
    const id_str = std.fmt.bufPrintSentinel(&buf.id, "{d}", .{id}, 0) catch return null;
    buf.items = .{ path, "attach", buf.key[0..16 :0], id_str, "--", "/bin/sh", "-c", command };
    return &buf.items;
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
/// link at `window_sock`, this window's socket. A session's programs reach
/// the window through the link (`ROOST_SOCK`), so their hooks still arrive
/// after the window restarts with a new pid. Called when the window opens a
/// project, before its panes are built.
pub fn claim(project: []const u8, window_sock: []const u8) void {
    if (!enabled) return;
    const runtime = runtimeDir();
    var dir_buf: [256:0]u8 = undefined;
    const d = proto.dir(&dir_buf, runtime) orelse return;
    dir_buf[d.len] = 0;
    _ = c.mkdir(&dir_buf, 0o700);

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
    var slot: u8 = 0;
    while (slot < proto.max_slots) : (slot += 1) {
        const k = proto.serverKey(project, slot);
        var link_buf: [256]u8 = undefined;
        const link = proto.path(&link_buf, runtime, &k, "window") orelse return;
        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = c.readlink(link, &target_buf, target_buf.len);
        const target: ?[]const u8 = if (n > 0) target_buf[0..@intCast(n)] else null;
        if (!proto.claimable(target, c.getpid(), alive)) continue;
        if (!linkTo(&k, window_sock)) return;
        key = k;
        log.info("session server {s} (slot {d} on {s})", .{ &k, slot, project });
        break;
    } else log.warn("{d} windows already hold {s}'s session servers; Agent panes run as plain panes", .{ proto.max_slots, project });

    // A project switch: the old project's link would keep its slot taken.
    if (previous) |*old| if (key == null or !std.mem.eql(u8, old, &key.?)) {
        var old_buf: [256]u8 = undefined;
        if (proto.path(&old_buf, runtime, old, "window")) |p| _ = c.unlink(p);
    };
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
