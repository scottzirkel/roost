//! `roost attach <key> <session> [--agent <id>] [--env NAME=value]... [-- <program> [<arg>...]]`:
//! the relay a pane runs when the session server is on
//! (docs/session-server.md). `--env` sets a variable for the program: the
//! window passes what Ghostty's shell integration would have set for a
//! shell it started itself. `--agent` marks an Agent pane, with its agent's
//! rules for reading the screen (`agent_detect.Manifest.id`), so the server
//! can say what the agent is doing while no window shows it.
//!
//! It connects to the window's server (`roost server <key>`), starting one
//! when none answers, and attaches to the session, which starts the program
//! when it isn't running. Then it copies bytes untouched: keystrokes from
//! Ghostty to the server, the program's output back, and the pane's size
//! when it changes. Ghostty parses and draws everything as if the program
//! were its own child.
//!
//! When the window reloads or crashes, the relay dies with it, and the
//! program keeps running in the server. The next window's relay attaches
//! again, and the server replays the screen.
//!
//! When the server can't be reached or started, the relay runs the program
//! itself, so the pane still works, just without outliving the window.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const c = std.c;

const proto = @import("core/session_proto.zig");
const sys = @import("core/sys.zig");

const alloc = std.heap.c_allocator;

extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn putenv(entry: [*:0]u8) c_int;

/// How long to wait for a server this relay started to listen.
const start_wait_ms = 3000;

pub fn main(args: []const [:0]const u8) u8 {
    // args: "attach" <key> <session> [--agent <id>] [--env NAME=value]... [-- argv...]
    const usage = "usage: roost attach <key> <session> [--agent <id>] [--env NAME=value]... [-- <program> [<arg>...]]\n";
    if (args.len < 3 or !proto.validKey(args[1]) or !proto.validSession(args[2])) {
        std.debug.print(usage, .{});
        return 2;
    }
    const key = args[1];
    const session = args[2];
    var argv: []const [:0]const u8 = &.{};
    var extra_env: std.ArrayListUnmanaged([]const u8) = .empty;
    var agent: []const u8 = "";
    var ai: usize = 3;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--")) {
            argv = args[ai + 1 ..];
            break;
        }
        if (std.mem.eql(u8, args[ai], "--env") and ai + 1 < args.len and std.mem.indexOfScalar(u8, args[ai + 1], '=') != null) {
            extra_env.append(alloc, args[ai + 1]) catch return 1;
            ai += 1;
            continue;
        }
        if (std.mem.eql(u8, args[ai], "--agent") and ai + 1 < args.len) {
            agent = args[ai + 1];
            ai += 1;
            continue;
        }
        std.debug.print(usage, .{});
        return 2;
    }

    const runtime = sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    var sock_buf: [256]u8 = undefined;
    var link_buf: [256]u8 = undefined;
    const sock = proto.path(&sock_buf, runtime, key, "sock") orelse return runDirectly(argv, extra_env.items, "the socket path is too long");
    const link = proto.path(&link_buf, runtime, key, "window") orelse return runDirectly(argv, extra_env.items, "the socket path is too long");

    const fd = connectOrStart(runtime, key, sock) orelse return runDirectly(argv, extra_env.items, "it isn't running and couldn't be started");
    defer _ = c.close(fd);
    ignore(.PIPE);

    // The hello: the session, the pane's size, and what to start.
    const size = paneSize();
    var env: std.ArrayListUnmanaged([]const u8) = .empty;
    var i: usize = 0;
    while (c.environ[i]) |e| : (i += 1) env.append(alloc, std.mem.span(e)) catch return 1;
    // Hooks keep reaching the window after a crash through the link, which
    // the window points at its own socket.
    var entry_buf: [300]u8 = undefined;
    var session_env = proto.withSocket(alloc, env.items, link, &entry_buf) catch return 1;
    for (extra_env.items) |e| session_env = proto.withEntry(alloc, session_env, e) catch return 1;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd: []const u8 = if (c.getcwd(&cwd_buf, cwd_buf.len)) |p| std.mem.span(@as([*:0]u8, @ptrCast(p))) else "";
    const argv_plain = alloc.alloc([]const u8, argv.len) catch return 1;
    for (argv, argv_plain) |a, *o| o.* = a;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    proto.appendJson(&out, alloc, .hello, proto.Hello{
        .session = session,
        .window_pid = c.getppid(),
        .cols = size.cols,
        .rows = size.rows,
        .width_px = size.width_px,
        .height_px = size.height_px,
        .argv = argv_plain,
        .env = session_env,
        .cwd = cwd,
        .agent = agent,
    }) catch return 1;
    if (!writeAll(fd, out.items)) return runDirectly(argv, extra_env.items, "it closed the connection");

    // Until the welcome, nothing goes to the screen.
    var dec: proto.Decoder = .{};
    var buf: [64 * 1024]u8 = undefined;
    welcome: while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) return runDirectly(argv, extra_env.items, "it closed the connection");
        dec.feed(alloc, buf[0..@intCast(n)]) catch return 1;
        while (dec.next() catch return 1) |f| switch (f.kind) {
            .welcome => break :welcome,
            .refused => {
                std.debug.print("roost: {s}\n", .{f.payload});
                return 1;
            },
            else => {},
        };
    }

    // Raw: every key goes to the program as typed, and the program's own
    // terminal (in the server) does the echoing and line editing.
    const saved = getTermios();
    if (saved) |t| setTermios(.NOW, makeRaw(t));
    defer if (saved) |t| setTermios(.FLUSH, t);

    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .WINCH);
    posix.sigprocmask(posix.SIG.BLOCK, &mask, null);
    const sig_fd = posix.signalfd(-1, &mask, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC) catch -1;

    // Messages that came with the welcome.
    if (relayFrames(&dec, saved)) |code| return code;

    var fds = [_]posix.pollfd{
        .{ .fd = 0, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = sig_fd, .events = posix.POLL.IN, .revents = 0 },
    };
    while (true) {
        _ = posix.poll(if (sig_fd >= 0) &fds else fds[0..2], -1) catch continue;
        if (fds[0].revents != 0) {
            const n = c.read(0, &buf, buf.len);
            // The window closed the pane's terminal: detach. The session
            // keeps running; the window ends it if it meant to close it.
            if (n <= 0) return 0;
            out.clearRetainingCapacity();
            proto.append(&out, alloc, .input, buf[0..@intCast(n)]) catch return 1;
            if (!writeAll(fd, out.items)) return serverGone();
        }
        if (fds[1].revents != 0) {
            const n = c.read(fd, &buf, buf.len);
            if (n <= 0) return serverGone();
            dec.feed(alloc, buf[0..@intCast(n)]) catch return 1;
            if (relayFrames(&dec, saved)) |code| return code;
        }
        if (sig_fd >= 0 and fds[2].revents != 0) {
            var info: linux.signalfd_siginfo = undefined;
            while (c.read(sig_fd, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo)) > 0) {}
            out.clearRetainingCapacity();
            proto.append(&out, alloc, .resize, &paneSize().encode()) catch return 1;
            if (!writeAll(fd, out.items)) return serverGone();
        }
    }
}

/// Act on the messages in `dec`. Returns the exit code once the relay
/// should exit.
fn relayFrames(dec: *proto.Decoder, saved: ?linux.termios) ?u8 {
    while (dec.next() catch return 1) |f| switch (f.kind) {
        .output => if (!writeAll(1, f.payload)) return 1,
        .exit => {
            if (f.payload.len != 4) return 1;
            const code = std.mem.readInt(i32, f.payload[0..4], .little);
            return @truncate(@as(u32, @bitCast(code)));
        },
        .refused => {
            // Another window took the session over. Say so and stay, so
            // this pane doesn't close on its own: closing it ends nothing,
            // since the session now belongs to the other window.
            if (saved) |t| setTermios(.FLUSH, t);
            var msg_buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "\r\n\x1b[2m[roost: {s}]\x1b[0m\r\n", .{f.payload}) catch "\r\n";
            _ = writeAll(1, msg);
            var b: [256]u8 = undefined;
            while (c.read(0, &b, b.len) > 0) {}
            return 0;
        },
        else => {},
    };
    return null;
}

// The pane's terminal settings come straight from the kernel. Zig 0.17's
// `std.posix.tcgetattr` calls glibc's, which fills glibc's 60-byte termios,
// while `std.posix.termios` is the kernel's 44-byte one: glibc writes past
// the end of it, and a ReleaseSafe build crashes on the damage.

fn getTermios() ?linux.termios {
    var t: linux.termios = undefined;
    if (linux.errno(linux.tcgetattr(0, &t)) != .SUCCESS) return null;
    return t;
}

fn setTermios(when: linux.TCSA, t: linux.termios) void {
    _ = linux.tcsetattr(0, when, &t);
}

/// `t` in raw mode, as glibc's `cfmakeraw` makes it.
fn makeRaw(t: linux.termios) linux.termios {
    var r = t;
    r.iflag.IGNBRK = false;
    r.iflag.BRKINT = false;
    r.iflag.PARMRK = false;
    r.iflag.ISTRIP = false;
    r.iflag.INLCR = false;
    r.iflag.IGNCR = false;
    r.iflag.ICRNL = false;
    r.iflag.IXON = false;
    r.oflag.OPOST = false;
    r.lflag.ECHO = false;
    r.lflag.ECHONL = false;
    r.lflag.ICANON = false;
    r.lflag.ISIG = false;
    r.lflag.IEXTEN = false;
    r.cflag.CSIZE = .CS8;
    r.cflag.PARENB = false;
    r.cc[@intFromEnum(linux.V.MIN)] = 1;
    r.cc[@intFromEnum(linux.V.TIME)] = 0;
    return r;
}

fn serverGone() u8 {
    const msg = "\r\n\x1b[2m[roost: the session server stopped, and the program with it]\x1b[0m\r\n";
    _ = writeAll(1, msg);
    return 1;
}

fn paneSize() proto.Size {
    var ws: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    _ = linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&ws));
    return .{
        .cols = if (ws.col > 0) ws.col else 80,
        .rows = if (ws.row > 0) ws.row else 24,
        .width_px = ws.xpixel,
        .height_px = ws.ypixel,
    };
}

fn ignore(sig: posix.SIG) void {
    const act: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(sig, &act, null);
}

fn writeAll(fd: posix.fd_t, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return false;
        }
        rest = rest[@intCast(n)..];
    }
    return true;
}

fn connectTo(path: []const u8) ?posix.fd_t {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
    if (fd < 0) return null;
    var addr: c.sockaddr.un = .{ .family = c.AF.UNIX, .path = undefined };
    if (path.len >= addr.path.len) {
        _ = c.close(fd);
        return null;
    }
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

/// Connect to the server, starting it first when none answers. A lock keeps
/// two relays from starting two servers.
fn connectOrStart(runtime: []const u8, key: []const u8, sock: []const u8) ?posix.fd_t {
    if (connectTo(sock)) |fd| return fd;
    var dir_buf: [256]u8 = undefined;
    const dir = proto.dir(&dir_buf, runtime) orelse return null;
    var dir_z: [257]u8 = undefined;
    @memcpy(dir_z[0..dir.len], dir);
    dir_z[dir.len] = 0;
    _ = c.mkdir(@ptrCast(&dir_z), 0o700);

    var lock_buf: [256]u8 = undefined;
    const lock = proto.path(&lock_buf, runtime, key, "lock") orelse return null;
    const lock_fd = c.open(lock, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
    if (lock_fd < 0) return null;
    defer _ = c.close(lock_fd);
    _ = c.flock(lock_fd, c.LOCK.EX);
    if (connectTo(sock)) |fd| return fd;

    var log_buf: [256]u8 = undefined;
    const log_path = proto.path(&log_buf, runtime, key, "log") orelse return null;
    if (!startServer(key, log_path)) return null;
    var waited: u32 = 0;
    while (waited < start_wait_ms) : (waited += 10) {
        sys.sleep(10 * std.time.ns_per_ms);
        if (connectTo(sock)) |fd| return fd;
    }
    return null;
}

/// Start `roost server <key>` in its own session, detached from this relay
/// and from the window, so it outlives both. Its stderr goes to `log_path`.
fn startServer(key: []const u8, log_path: [:0]const u8) bool {
    var exe_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &exe_buf, exe_buf.len - 1);
    if (n <= 0) return false;
    exe_buf[@intCast(n)] = 0;
    var key_z: [17]u8 = undefined;
    @memcpy(key_z[0..16], key[0..16]);
    key_z[16] = 0;
    const argv = [_:null]?[*:0]const u8{ "roost", "server", @ptrCast(&key_z) };

    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        _ = c.setsid();
        if (c.fork() != 0) c._exit(0);
        const null_fd = c.open("/dev/null", .{ .ACCMODE = .RDWR });
        const log_fd = c.open(log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c.mode_t, 0o600));
        if (null_fd >= 0) _ = c.dup2(null_fd, 0);
        const err_fd = if (log_fd >= 0) log_fd else null_fd;
        if (err_fd >= 0) {
            _ = c.dup2(err_fd, 1);
            _ = c.dup2(err_fd, 2);
        }
        // Nothing of the window's, such as its pane's terminal, stays open in
        // the server.
        var fd: c_int = 3;
        while (fd < 1024) : (fd += 1) _ = c.close(fd);
        _ = c.chdir("/");
        var none = posix.sigemptyset();
        posix.sigprocmask(posix.SIG.SETMASK, &none, null);
        _ = execv(@ptrCast(&exe_buf), &argv);
        c._exit(127);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    return true;
}

/// Without a server: run the program in this pane, as Roost does with the
/// session server off.
fn runDirectly(argv: []const [:0]const u8, env: []const []const u8, why: []const u8) u8 {
    std.debug.print("\x1b[2m[roost: the session server isn't reachable ({s}); running here instead]\x1b[0m\r\n", .{why});
    if (argv.len == 0) return 1;
    // The `--env` entries are argument strings, which live as long as the
    // process, as `putenv` needs.
    for (env) |e| _ = putenv(@constCast(@ptrCast(e.ptr)));
    const z = alloc.allocSentinel(?[*:0]const u8, argv.len, null) catch return 1;
    for (argv, 0..) |a, i| z[i] = a.ptr;
    _ = execvp(argv[0].ptr, z.ptr);
    std.debug.print("roost: could not run {s}\n", .{argv[0]});
    return 127;
}
