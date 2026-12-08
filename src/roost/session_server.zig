//! `roost server <key>`: keeps Agent panes' programs running while their
//! window reloads or crashes. See docs/session-server.md for the design.
//!
//! One server runs per window, named by `key` (`session_proto.serverKey` of
//! the window's project folder and its slot on it). It owns each session's pty and process, and
//! keeps a mirror of each screen: a Ghostty terminal (libghostty-vt) fed every
//! byte the program prints. The window's pane runs `roost attach`
//! (`session_attach.zig`), which copies bytes both ways. When a new window
//! attaches, the server first sends a snapshot of the mirror, so the pane
//! shows what the program had drawn, then the live output.
//!
//! The server is one thread around `poll`. Every socket and pty is
//! non-blocking, so a slow window never stalls another session: output it
//! can't take yet waits in its queue, and past a limit the server stops
//! reading that program's pty, which makes the program wait, as a terminal
//! would.
//!
//! It has no GTK and none of Ghostty's app code: only the terminal core and
//! the pty helper.
//!
//! The mirror also reads what each program says it's doing (program status,
//! OSC 7501), which Ghostty's app drops. The server keeps each session's
//! records (`core/program_status.zig`) and tells the window when their
//! rollup changes, with a `program-status` request on the window's socket
//! (`core/control.zig`), so a program's own report sets its Agent pane's
//! badge, as a hook's does.
//!
//! It reads each Agent pane's screen too, with the window's rules
//! (`core/agent_detect.zig`), so `roost status --all` can ask what an agent
//! is doing while no window shows it, after Keep Running or a crash
//! (`core/kept_windows.zig`). Hooks can't say: they report to the window.
//!
//! When its window runs a newer build, the server upgrades in place: it
//! re-execs into that build with the same pid, so the programs stay its
//! children, and keeps its socket, ptys and connections open across the exec.
//! The new code gets the rest in a memory file (`core/session_state.zig`)
//! and builds each screen's copy again from a snapshot. Before the exec, the
//! new build rehearses that takeover in a throwaway process (`rehearse`), so a
//! build that would crash while taking over is never run.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const c = std.c;
const Allocator = std.mem.Allocator;

const terminal = @import("../terminal/main.zig");
const ptypkg = @import("../pty.zig");
const Pty = ptypkg.Pty;
const proto = @import("core/session_proto.zig");
const state = @import("core/session_state.zig");
const program_status = @import("core/program_status.zig");
const control = @import("core/control.zig");
const detect = @import("core/agent_detect.zig");
const sys = @import("core/sys.zig");

const log = std.log.scoped(.roost_server);
const alloc = std.heap.c_allocator;

const Handler = terminal.TerminalStream.Handler;

/// Output waiting for one window past this, and the server stops reading the
/// program's pty until the window catches up.
const max_queued = 4 * 1024 * 1024;

/// How long a program gets to end after a hangup before it's killed.
const end_grace_ms = 3000;

/// A server nobody attached to within this long exits.
const idle_start_ms = 10_000;

/// The mirror's scrollback, in bytes of page memory. A new window gets all
/// of it.
const mirror_scrollback = 10 * 1024 * 1024;

/// The most of a history file a new session shows. The window saves at most
/// 10,000 rows (`core/screen_history.zig`), far less than this.
const max_history = 16 * 1024 * 1024;

/// How long a new build gets to rehearse taking over (`rehearse`). The
/// server waits meanwhile, and so do its programs' output and the window's
/// relays. Generous, since only a build that hangs reaches it, and the
/// takeover it stands for would have hung the server for good. A Debug
/// build is far slower than ReleaseSafe at rebuilding screens.
const rehearsal_ms = 30_000;

/// How often an agent's screen is read, at most, while it changes. The
/// window reads its own panes as often.
const agent_read_ms = 600;

/// The most of an agent's task, from its title, that `status` gives.
const max_task = 256;

const Session = struct {
    name: []u8,
    pid: posix.pid_t,
    /// The pty's controlling side, or -1 once closed.
    master: posix.fd_t,
    term: terminal.Terminal,
    stream: terminal.TerminalStream,
    size: proto.Size,
    /// The relay showing this session, if a window is attached.
    client: ?*Client = null,
    /// The window that last attached. Only it may end the session.
    window_pid: posix.pid_t = 0,
    /// Keystrokes and answers waiting for the program to read them.
    to_pty: std.ArrayListUnmanaged(u8) = .empty,
    /// When an end request's hangup turns into SIGKILL.
    kill_at: ?i64 = null,
    /// When the pty, made a row shorter so the shell redraws its prompt,
    /// gets its real size back (`redrawPrompt`).
    unshrink_at: ?i64 = null,
    /// Set when the program has ended and the session can go.
    done: bool = false,
    /// Where its raw output is copied, for test recordings
    /// (`ROOST_SESSION_RECORD`), or -1.
    record_fd: posix.fd_t = -1,
    /// What the program said it's doing (OSC 7501), record by record.
    status: program_status.Records = .{},
    /// The rollup of `status` the window last heard (`Summary.key`), so it
    /// hears only changes.
    status_sent: u64 = 0,
    /// `status` changed while the mirror read the program's output.
    status_changed: bool = false,
    /// An Agent pane's rules for reading its screen, or null for other
    /// panes (`proto.Hello.agent`).
    agent: ?*const detect.Manifest = null,
    /// What its screen showed, last read.
    seen: detect.Tracker = .{},
    /// The program printed something since the screen was last read.
    screen_changed: bool = false,
    /// When the screen may be read again (`readAgents`).
    read_at: i64 = 0,

    fn fromHandler(h: *Handler) *Session {
        const stream: *terminal.TerminalStream = @fieldParentPtr("handler", h);
        return @fieldParentPtr("stream", stream);
    }

    fn closeMaster(self: *Session) void {
        if (self.master < 0) return;
        _ = c.close(self.master);
        self.master = -1;
    }

    fn deinit(self: *Session) void {
        self.closeMaster();
        if (self.record_fd >= 0) _ = c.close(self.record_fd);
        self.stream.deinit();
        self.term.deinit(alloc);
        self.to_pty.deinit(alloc);
        self.status.deinit(alloc);
        alloc.free(self.name);
        alloc.destroy(self);
    }
};

const Client = struct {
    fd: posix.fd_t,
    dec: proto.Decoder = .{},
    out: std.ArrayListUnmanaged(u8) = .empty,
    /// How much of `out` is written.
    sent: usize = 0,
    session: ?*Session = null,
    /// Close once `out` is written.
    closing: bool = false,
    dead: bool = false,

    fn pending(self: *const Client) usize {
        return self.out.items.len - self.sent;
    }

    fn send(self: *Client, kind: proto.Kind, payload: []const u8) void {
        proto.append(&self.out, alloc, kind, payload) catch self.kill();
    }

    fn refuse(self: *Client, why: []const u8) void {
        log.info("refused: {s}", .{why});
        self.send(.refused, why);
        self.closing = true;
    }

    /// Drop the connection, detaching it from its session.
    fn kill(self: *Client) void {
        if (self.dead) return;
        if (self.session) |s| {
            if (s.client == self) s.client = null;
            log.info("session {s}: detached", .{s.name});
        }
        self.session = null;
        _ = c.close(self.fd);
        self.dead = true;
    }

    fn deinit(self: *Client) void {
        self.dec.deinit(alloc);
        self.out.deinit(alloc);
        alloc.destroy(self);
    }
};

const Server = struct {
    listen_fd: posix.fd_t,
    sig_fd: posix.fd_t,
    sessions: std.ArrayListUnmanaged(*Session) = .empty,
    clients: std.ArrayListUnmanaged(*Client) = .empty,
    had_session: bool = false,
    /// The window quit: end every session, take no new ones, then exit.
    quitting: bool = false,
    started_ms: i64,
    /// The build to re-exec into at the end of this round (`upgrade`).
    upgrade_to: ?[:0]u8 = null,

    fn find(self: *Server, name: []const u8) ?*Session {
        for (self.sessions.items) |s| if (!s.done and std.mem.eql(u8, s.name, name)) return s;
        return null;
    }

    fn shouldExit(self: *Server) bool {
        if (self.sessions.items.len > 0) return false;
        // Let goodbyes reach their relays first.
        for (self.clients.items) |cl| if (cl.pending() > 0) return false;
        if (self.quitting or self.had_session) return true;
        return self.clients.items.len == 0 and sys.milliTimestamp() - self.started_ms > idle_start_ms;
    }
};

/// This server's name, for the files it shares with the window
/// (`session_proto.sessionPath`).
var server_key: [16]u8 = undefined;

/// `roost server <key>`. Started by the first `roost attach` that finds no
/// server, detached from it.
///
/// Three forms are for upgrades (`upgrade`): `roost server <key> --resume
/// <fd>` is the new build taking over, with the old one's state in `fd`;
/// `roost server --try-resume <fd>` rehearses that and says by its exit code
/// whether it worked (`tryResume`); and `roost server --can-resume <format>`
/// says whether this build reads that state. Builds from before 2026-12-08
/// ask the last one, so it stays.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 3 and std.mem.eql(u8, args[1], "--can-resume")) {
        const f = std.fmt.parseInt(u16, args[2], 10) catch return 1;
        return if (state.reads(f)) 0 else 1;
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "--try-resume")) return tryResume(args[2]);
    const resuming = args.len == 4 and std.mem.eql(u8, args[2], "--resume");
    if ((args.len != 2 and !resuming) or !proto.validKey(args[1])) {
        std.debug.print("usage: roost server <key>\n", .{});
        return 2;
    }
    const key = args[1];
    @memcpy(&server_key, key[0..16]);
    const runtime = sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    var path_buf: [256]u8 = undefined;
    const sock = proto.path(&path_buf, runtime, key, "sock") orelse return 1;

    // SIGCHLD arrives as a readable fd, so the loop has one place to wait.
    // After an upgrade the mask is already set, and a program that ended
    // during the exec is still pending.
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .CHLD);
    posix.sigprocmask(posix.SIG.BLOCK, &mask, null);
    const sig_fd = posix.signalfd(-1, &mask, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC) catch |err| {
        log.err("signalfd: {}", .{err});
        return 1;
    };
    ignore(.PIPE);
    ignore(.HUP);

    var srv: Server = .{ .listen_fd = -1, .sig_fd = sig_fd, .started_ms = sys.milliTimestamp() };
    if (resuming) {
        defer _ = c.unlink(sock);
        if (!resumeFrom(&srv, args[3])) return 1;
        reap(&srv);
        run(&srv);
        log.info("no sessions left; exiting", .{});
        return 0;
    }

    // A server already answering there owns these sessions.
    if (connects(sock)) {
        log.info("a server already runs at {s}", .{sock});
        return 0;
    }
    _ = c.unlink(sock);

    srv.listen_fd = listenOn(sock) catch |err| {
        log.err("could not listen on {s}: {}", .{ sock, err });
        return 1;
    };
    defer _ = c.unlink(sock);

    log.info("listening on {s} (pid {d}, protocol {d})", .{ sock, c.getpid(), proto.version });
    run(&srv);
    log.info("no sessions left; exiting", .{});
    return 0;
}

fn ignore(sig: posix.SIG) void {
    const act: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(sig, &act, null);
}

fn run(srv: *Server) void {
    var fds: std.ArrayListUnmanaged(posix.pollfd) = .empty;
    defer fds.deinit(alloc);
    // What each pollfd after the first two is for.
    const Slot = union(enum) { pty: *Session, client: *Client };
    var slots: std.ArrayListUnmanaged(Slot) = .empty;
    defer slots.deinit(alloc);

    while (!srv.shouldExit()) {
        fds.clearRetainingCapacity();
        slots.clearRetainingCapacity();
        fds.append(alloc, .{ .fd = srv.listen_fd, .events = posix.POLL.IN, .revents = 0 }) catch return;
        fds.append(alloc, .{ .fd = srv.sig_fd, .events = posix.POLL.IN, .revents = 0 }) catch return;
        for (srv.sessions.items) |s| {
            if (s.master < 0) continue;
            var ev: i16 = 0;
            // Stop reading while the window is behind: the program waits.
            const behind = if (s.client) |cl| cl.pending() > max_queued else false;
            if (!behind) ev |= posix.POLL.IN;
            if (s.to_pty.items.len > 0) ev |= posix.POLL.OUT;
            if (ev == 0) continue;
            fds.append(alloc, .{ .fd = s.master, .events = ev, .revents = 0 }) catch return;
            slots.append(alloc, .{ .pty = s }) catch return;
        }
        for (srv.clients.items) |cl| {
            var ev: i16 = posix.POLL.IN;
            if (cl.pending() > 0) ev |= posix.POLL.OUT;
            fds.append(alloc, .{ .fd = cl.fd, .events = ev, .revents = 0 }) catch return;
            slots.append(alloc, .{ .client = cl }) catch return;
        }

        _ = posix.poll(fds.items, timeout(srv)) catch |err| {
            log.err("poll: {}", .{err});
            return;
        };

        if (fds.items[0].revents != 0) accept(srv);
        if (fds.items[1].revents != 0) reap(srv);
        for (fds.items[2..], slots.items) |pfd, slot| {
            if (pfd.revents == 0) continue;
            switch (slot) {
                .pty => |s| {
                    if (s.done) continue;
                    if (pfd.revents & posix.POLL.OUT != 0) flushPty(s);
                    if (pfd.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) != 0) readPty(s);
                },
                .client => |cl| {
                    if (cl.dead) continue;
                    if (pfd.revents & posix.POLL.OUT != 0) flushClient(cl);
                    if (pfd.revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) != 0) readClient(srv, cl);
                },
            }
        }
        // Write what this round queued without waiting a round for POLLOUT.
        for (srv.clients.items) |cl| if (!cl.dead and cl.pending() > 0) flushClient(cl);
        for (srv.sessions.items) |s| if (!s.done and s.to_pty.items.len > 0) flushPty(s);
        killOverdue(srv);
        unshrinkDue(srv);
        readAgents(srv);
        sweep(srv);
        if (srv.upgrade_to) |exe| {
            srv.upgrade_to = null;
            defer alloc.free(exe);
            upgrade(srv, exe);
        }
    }
}

/// Wake for the next forced kill, size change or screen to read, or every
/// second while waiting to exit.
fn timeout(srv: *Server) i32 {
    var t: i32 = -1;
    const now = sys.milliTimestamp();
    for (srv.sessions.items) |s| for ([_]?i64{ s.kill_at, s.unshrink_at, if (s.screen_changed) s.read_at else null }) |when| if (when) |at| {
        const left: i32 = @intCast(std.math.clamp(at - now, 0, 60_000));
        if (t < 0 or left < t) t = left;
    };
    if (srv.sessions.items.len == 0 and (t < 0 or t > 1000)) t = 1000;
    return t;
}

fn killOverdue(srv: *Server) void {
    const now = sys.milliTimestamp();
    for (srv.sessions.items) |s| if (s.kill_at) |at| if (now >= at and !s.done) {
        log.info("session {s}: still running after a hangup; killing it", .{s.name});
        _ = c.kill(-s.pid, .KILL);
        s.kill_at = null;
    };
}

fn unshrinkDue(srv: *Server) void {
    const now = sys.milliTimestamp();
    for (srv.sessions.items) |s| if (s.unshrink_at) |at| if (now >= at) {
        s.unshrink_at = null;
        setPtySize(s, s.size);
    };
}

/// Free clients and sessions that finished this round.
fn sweep(srv: *Server) void {
    var i: usize = 0;
    while (i < srv.clients.items.len) {
        const cl = srv.clients.items[i];
        if (cl.closing and cl.pending() == 0) cl.kill();
        if (cl.dead) {
            cl.deinit();
            _ = srv.clients.swapRemove(i);
        } else i += 1;
    }
    i = 0;
    while (i < srv.sessions.items.len) {
        const s = srv.sessions.items[i];
        if (s.done) {
            s.deinit();
            _ = srv.sessions.swapRemove(i);
        } else i += 1;
    }
}

// --- Sockets ------------------------------------------------------------------

fn connects(path: [:0]const u8) bool {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    var addr = unixAddr(path) orelse return false;
    return c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) == 0;
}

fn unixAddr(path: []const u8) ?c.sockaddr.un {
    var addr: c.sockaddr.un = .{ .family = c.AF.UNIX, .path = undefined };
    if (path.len >= addr.path.len) return null;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

fn listenOn(path: [:0]const u8) !posix.fd_t {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC | c.SOCK.NONBLOCK, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    var addr = unixAddr(path) orelse return error.NameTooLong;
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.BindFailed;
    if (c.listen(fd, 16) != 0) return error.ListenFailed;
    return fd;
}

fn accept(srv: *Server) void {
    while (true) {
        const fd = c.accept4(srv.listen_fd, null, null, c.SOCK.NONBLOCK | c.SOCK.CLOEXEC);
        if (fd < 0) return;
        const cl = alloc.create(Client) catch {
            _ = c.close(fd);
            return;
        };
        cl.* = .{ .fd = fd };
        srv.clients.append(alloc, cl) catch {
            _ = c.close(fd);
            alloc.destroy(cl);
            return;
        };
    }
}

fn readClient(srv: *Server, cl: *Client) void {
    var buf: [64 * 1024]u8 = undefined;
    const n = posix.read(cl.fd, &buf) catch |err| switch (err) {
        error.WouldBlock => return,
        else => return cl.kill(),
    };
    if (n == 0) return cl.kill();
    cl.dec.feed(alloc, buf[0..n]) catch return cl.kill();
    while (true) {
        if (cl.dead) return;
        const f = (cl.dec.next() catch return cl.kill()) orelse return;
        handle(srv, cl, f);
    }
}

/// Whether the window `pid` may end session `s`: it's the session's window,
/// or that window is gone, as after a crash when the session was never
/// shown again.
fn mayEnd(s: *const Session, pid: posix.pid_t) bool {
    if (s.window_pid == pid) return true;
    if (s.window_pid <= 0) return true;
    return c.kill(s.window_pid, @enumFromInt(0)) != 0 and posix.errno(-1) == .SRCH;
}

/// The pid of the process on the other end of `fd`, or -1.
fn peerPid(fd: posix.fd_t) posix.pid_t {
    const Cred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Cred = .{ .pid = -1, .uid = 0, .gid = 0 };
    var len: c.socklen_t = @sizeOf(Cred);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.PEERCRED, &cred, &len) != 0) return -1;
    return cred.pid;
}

fn flushClient(cl: *Client) void {
    while (cl.pending() > 0) {
        const rest = cl.out.items[cl.sent..];
        const rc = c.send(cl.fd, rest.ptr, rest.len, c.MSG.NOSIGNAL);
        if (rc < 0) switch (posix.errno(rc)) {
            .AGAIN, .INTR => return,
            else => return cl.kill(),
        };
        cl.sent += @intCast(rc);
    }
    cl.out.clearRetainingCapacity();
    cl.sent = 0;
}

fn handle(srv: *Server, cl: *Client, f: proto.Frame) void {
    switch (f.kind) {
        .hello => hello(srv, cl, f.payload),
        .input => if (cl.session) |s| {
            s.to_pty.appendSlice(alloc, f.payload) catch return;
        },
        .resize => if (cl.session) |s| {
            if (proto.Size.decode(f.payload)) |size| resize(s, size);
        },
        .end => if (srv.find(f.payload)) |s| {
            if (mayEnd(s, peerPid(cl.fd))) end(s) else log.info("session {s}: not ending it for a window it moved away from", .{s.name});
        },
        .end_all => {
            const pid = peerPid(cl.fd);
            log.info("window {d} quit; ending its sessions", .{pid});
            var others = false;
            for (srv.sessions.items) |s| {
                if (mayEnd(s, pid)) end(s) else others = true;
            }
            if (!others) srv.quitting = true;
        },
        .upgrade => requestUpgrade(srv, f.payload),
        .list => {
            // Not the ones ending: a window must not show a pane for them.
            var names: std.ArrayListUnmanaged(u8) = .empty;
            defer names.deinit(alloc);
            for (srv.sessions.items) |s| {
                if (s.done or s.kill_at != null) continue;
                names.appendSlice(alloc, s.name) catch return cl.kill();
                names.append(alloc, '\n') catch return cl.kill();
            }
            cl.send(.sessions, names.items);
            cl.closing = true;
        },
        .status => {
            agents(srv, cl);
            cl.closing = true;
        },
        else => {},
    }
}

fn hello(srv: *Server, cl: *Client, payload: []const u8) void {
    if (cl.session != null) return cl.refuse("Already attached.");
    const parsed = std.json.parseFromSlice(proto.Hello, alloc, payload, .{ .ignore_unknown_fields = true }) catch
        return cl.refuse("Roost's session server couldn't read the request.");
    defer parsed.deinit();
    const h = parsed.value;
    if (h.version != proto.version) return cl.refuse("Roost's session server is from another build of Roost. Restart this window's sessions to pick up the new one.");
    if (!proto.validSession(h.session)) return cl.refuse("That isn't a session name.");
    if (srv.quitting) return cl.refuse("The window is quitting.");
    const size = proto.Size.decode(&h.size().encode()) orelse return cl.refuse("The pane has no size.");

    var started = false;
    const s = srv.find(h.session) orelse s: {
        if (h.argv.len == 0) return cl.refuse("That session isn't running.");
        const s = start(h, size) catch |err| {
            var buf: [128]u8 = undefined;
            return cl.refuse(std.fmt.bufPrint(&buf, "Roost's session server couldn't start the program: {s}", .{@errorName(err)}) catch "Roost's session server couldn't start the program.");
        };
        srv.sessions.append(alloc, s) catch {
            s.deinit();
            return cl.refuse("Out of memory.");
        };
        srv.had_session = true;
        started = true;
        break :s s;
    };

    // Another window showed it: a newer window wins, as after a crash.
    if (s.client) |old| {
        old.session = null;
        old.refuse("This session was opened in another window.");
    }
    s.client = cl;
    s.window_pid = h.window_pid;
    cl.session = s;
    // A session from an older build learns it's an agent here.
    if (h.agent.len > 0) s.agent = detect.manifestFor(h.agent);
    // A window shows it again: a turn it finished meanwhile is seen.
    if (!started and s.seen.state == .done) s.seen.state = .idle;
    proto.appendJson(&cl.out, alloc, .welcome, proto.Welcome{ .started = started }) catch return cl.kill();
    log.info("session {s}: attached ({s})", .{ s.name, if (started) "started" else "running" });
    // What a Shell pane showed before its window quit: shown above a new
    // session's output, and part of its mirror, so a later window gets it
    // too. A running session shows its own.
    const history = takeHistory(s.name);
    defer if (history) |b| alloc.free(b);
    if (started) {
        if (history) |b| {
            s.stream.nextSlice(b);
            proto.appendOutput(&cl.out, alloc, b) catch return cl.kill();
        }
        return;
    }

    // The pane's size first, so the snapshot is laid out for it.
    const same_size = s.size.eql(size);
    resize(s, size);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    snapshot(&s.term, &s.stream, &aw.writer) catch return cl.kill();
    proto.appendOutput(&cl.out, alloc, aw.written()) catch return cl.kill();
    log.info("session {s}: replayed {d} bytes", .{ s.name, aw.written().len });
    // The window's badge starts over after a reload or a crash.
    tellStatus(s, true);
    // Programs redraw on a size change. With the same size, the kernel
    // sends no SIGWINCH, so nudge them.
    if (!same_size or s.master < 0) return;
    if (s.term.screens.active_key == .alternate) {
        // A full-screen program: in case the snapshot missed something. Not
        // on the main screen, where a program such as Claude Code may print
        // its whole output again.
        var pgrp: posix.pid_t = 0;
        if (linux.ioctl(s.master, linux.T.IOCGPGRP, @intFromPtr(&pgrp)) == 0 and pgrp > 0) _ = c.kill(-pgrp, .WINCH);
    } else if (s.term.cursorIsAtPrompt()) redrawPrompt(s);
}

/// Have the shell draw its prompt again. The snapshot has the prompt's text
/// but not its marks (OSC 133), which the window needs to tell the shell is
/// at its prompt, for `roost shell` and the reload wait. zsh and bash redraw
/// the prompt, marks included, only when the size really changes: a
/// SIGWINCH alone does nothing. So the pty gets a row shorter, and its size
/// back a moment later (`unshrinkDue`). The pause lets the shell see the
/// shorter size first: two changes at once read as none.
fn redrawPrompt(s: *Session) void {
    if (s.size.rows < 2 or s.unshrink_at != null) return;
    var shorter = s.size;
    shorter.rows -= 1;
    setPtySize(s, shorter);
    s.unshrink_at = sys.milliTimestamp() + 150;
}

/// The history file the window left for session `name`, removed once read.
fn takeHistory(name: []const u8) ?[]u8 {
    var buf: [256]u8 = undefined;
    const p = proto.sessionPath(&buf, sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp", &server_key, name, "history") orelse return null;
    defer _ = c.unlink(p);
    const fd = c.open(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, @as(c.mode_t, 0));
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var chunk: [64 * 1024]u8 = undefined;
    while (out.items.len < max_history) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n <= 0) break;
        out.appendSlice(alloc, chunk[0..@intCast(n)]) catch {
            out.deinit(alloc);
            return null;
        };
    }
    return out.toOwnedSlice(alloc) catch null;
}

/// End a session as closing its terminal would: hang up, then kill it if it
/// hasn't ended in `end_grace_ms`.
fn end(s: *Session) void {
    if (s.done or s.kill_at != null) return;
    log.info("session {s}: ending", .{s.name});
    _ = c.kill(-s.pid, .HUP);
    s.closeMaster();
    s.kill_at = sys.milliTimestamp() + end_grace_ms;
}

// --- Sessions -------------------------------------------------------------------

fn start(h: proto.Hello, size: proto.Size) !*Session {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try arena.allocSentinel(?[*:0]const u8, h.argv.len, null);
    for (h.argv, 0..) |a, i| argv[i] = try arena.dupeSentinel(u8, a, 0);
    const envp = try arena.allocSentinel(?[*:0]const u8, h.env.len, null);
    for (h.env, 0..) |e, i| envp[i] = try arena.dupeSentinel(u8, e, 0);
    const program = findProgram(arena, h.argv[0], h.env) orelse return error.ProgramNotFound;
    const cwd: ?[*:0]const u8 = if (h.cwd.len > 0) try arena.dupeSentinel(u8, h.cwd, 0) else null;

    const s = try alloc.create(Session);
    errdefer alloc.destroy(s);
    s.* = .{
        .name = try alloc.dupe(u8, h.session),
        .pid = 0,
        .master = -1,
        .term = undefined,
        .stream = undefined,
        .size = size,
        .agent = if (h.agent.len > 0) detect.manifestFor(h.agent) else null,
    };
    errdefer alloc.free(s.name);
    s.term = try newMirror(size);
    errdefer s.term.deinit(alloc);
    s.stream = newStream(&s.term);
    errdefer s.stream.deinit();
    answerQueries(s);

    var pty = try Pty.open(winsize(size));
    errdefer pty.deinit();
    const pid = c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) child(pty, program, argv, envp, cwd);
    _ = c.close(pty.slave);
    s.pid = pid;
    s.master = pty.master;
    // Non-blocking, so one slow program never stalls the loop.
    const flags = c.fcntl(s.master, c.F.GETFL);
    _ = c.fcntl(s.master, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
    s.record_fd = openRecording(s.name);
    log.info("session {s}: started pid {d}: {s}", .{ s.name, pid, h.argv[0] });
    return s;
}

/// Have the mirror answer the program's questions (see `onWritePty`), and
/// read its status reports and its shell's prompts (`onProgramStatus`).
fn answerQueries(s: *Session) void {
    s.stream.handler.effects.write_pty = &onWritePty;
    s.stream.handler.effects.device_attributes = &onDeviceAttributes;
    s.stream.handler.effects.xtversion = &onXtversion;
    s.stream.handler.effects.size = &onSize;
    s.stream.handler.effects.program_status = &onProgramStatus;
    s.stream.handler.effects.semantic_prompt = &onSemanticPrompt;
}

/// A new mirror for a session of `size`.
fn newMirror(size: proto.Size) !terminal.Terminal {
    return terminal.Terminal.init(sys.io(), alloc, .{
        .cols = size.cols,
        .rows = size.rows,
        .max_scrollback_bytes = mirror_scrollback,
        // Images aren't replayed (docs/session-server.md), so keep few.
        .kitty_image_storage_limit = 16 * 1024 * 1024,
    });
}

/// A stream into `t` that keeps any escape sequence it's in the middle of,
/// so a snapshot can end with it (`snapshot`).
fn newStream(t: *terminal.Terminal) terminal.TerminalStream {
    return .init(.{
        .allocator = alloc,
        .handler = Handler.init(t),
        .continuation_max_bytes = 64 * 1024,
    });
}

/// With `ROOST_SESSION_RECORD` set to a folder, copy each session's raw
/// output to `<folder>/<session>.out`, for the round-trip test
/// (`roost session-check`).
fn openRecording(name: []const u8) posix.fd_t {
    const dir = sys.getenv("ROOST_SESSION_RECORD") orelse return -1;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&buf, "{s}/{s}.out", .{ dir, name }, 0) catch return -1;
    return c.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
}

fn winsize(size: proto.Size) ptypkg.winsize {
    return .{ .ws_row = size.rows, .ws_col = size.cols, .ws_xpixel = size.width_px, .ws_ypixel = size.height_px };
}

fn setPtySize(s: *Session, size: proto.Size) void {
    if (s.master < 0) return;
    var pty: Pty = .{ .master = s.master, .slave = -1 };
    pty.setSize(winsize(size)) catch {};
}

/// The forked child: make the pty its terminal and run the program. Only
/// calls that are safe after `fork`.
fn child(pty: Pty, program: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, cwd: ?[*:0]const u8) noreturn {
    var none = posix.sigemptyset();
    posix.sigprocmask(posix.SIG.SETMASK, &none, null);
    _ = c.dup2(pty.slave, 0);
    _ = c.dup2(pty.slave, 1);
    _ = c.dup2(pty.slave, 2);
    // New session, the pty as its controlling terminal, default signals.
    pty.childPreExec() catch c._exit(126);
    if (cwd) |d| _ = c.chdir(d);
    _ = c.execve(program, argv, envp);
    const msg = "roost server: could not run the program\r\n";
    _ = c.write(2, msg, msg.len);
    c._exit(127);
}

/// `name` itself when it has a slash, else the first match on the `PATH` in
/// `env`, or the server's own.
fn findProgram(arena: Allocator, name: []const u8, env: []const []const u8) ?[*:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return arena.dupeSentinel(u8, name, 0) catch null;
    var path_var: []const u8 = sys.getenv("PATH") orelse "/usr/bin:/bin";
    for (env) |e| if (std.mem.startsWith(u8, e, "PATH=")) {
        path_var = e["PATH=".len..];
    };
    var it = std.mem.tokenizeScalar(u8, path_var, ':');
    while (it.next()) |d| {
        const full = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ d, name }, 0) catch return null;
        if (c.access(full, c.X_OK) == 0) return full;
    }
    return null;
}

fn readPty(s: *Session) void {
    var buf: [64 * 1024]u8 = undefined;
    const n = posix.read(s.master, &buf) catch |err| switch (err) {
        error.WouldBlock => return,
        // EIO: every program holding the terminal closed it. The program's
        // exit, from `reap`, ends the session.
        else => return s.closeMaster(),
    };
    if (n == 0) return s.closeMaster();
    output(s, buf[0..n]);
}

/// The program printed `bytes`: into the mirror, and on to the window.
fn output(s: *Session, bytes: []const u8) void {
    if (s.record_fd >= 0) _ = c.write(s.record_fd, bytes.ptr, bytes.len);
    s.stream.nextSlice(bytes);
    if (s.client) |cl| proto.appendOutput(&cl.out, alloc, bytes) catch cl.kill();
    if (s.status_changed) tellStatus(s, false);
    if (s.agent != null) s.screen_changed = true;
}

fn flushPty(s: *Session) void {
    if (s.master < 0) {
        s.to_pty.clearRetainingCapacity();
        return;
    }
    while (s.to_pty.items.len > 0) {
        const rc = c.write(s.master, s.to_pty.items.ptr, s.to_pty.items.len);
        if (rc < 0) switch (posix.errno(rc)) {
            .AGAIN, .INTR => return,
            else => {
                s.to_pty.clearRetainingCapacity();
                return;
            },
        };
        const n: usize = @intCast(rc);
        const rest = s.to_pty.items[n..];
        std.mem.copyForwards(u8, s.to_pty.items[0..rest.len], rest);
        s.to_pty.shrinkRetainingCapacity(rest.len);
    }
}

fn resize(s: *Session, size: proto.Size) void {
    if (s.size.eql(size)) return;
    s.size = size;
    s.unshrink_at = null;
    setPtySize(s, size);
    s.stream.handler.resize(.{
        .cols = size.cols,
        .rows = size.rows,
        .cell_size_px = if (size.width_px > 0 and size.height_px > 0)
            .{ .width = size.width_px / size.cols, .height = size.height_px / size.rows }
        else
            null,
    }) catch |err| log.warn("session {s}: mirror resize failed: {}", .{ s.name, err });
}

/// Collect ended programs. Each one's last output is read before its
/// session ends, so the window sees all of it.
fn reap(srv: *Server) void {
    var info: linux.signalfd_siginfo = undefined;
    while (c.read(srv.sig_fd, @ptrCast(&info), @sizeOf(linux.signalfd_siginfo)) > 0) {}
    while (true) {
        var status: c_int = 0;
        const pid = c.waitpid(-1, &status, linux.W.NOHANG);
        if (pid <= 0) return;
        for (srv.sessions.items) |s| if (s.pid == pid and !s.done) {
            while (s.master >= 0) {
                var buf: [64 * 1024]u8 = undefined;
                const n = posix.read(s.master, &buf) catch break;
                if (n == 0) break;
                output(s, buf[0..n]);
            }
            const code = proto.exitCode(@bitCast(status));
            log.info("session {s}: ended, code {d}", .{ s.name, code });
            // Whatever it left running in its process group gets the hangup
            // a closing terminal gives.
            _ = c.kill(-s.pid, .HUP);
            s.closeMaster();
            if (s.client) |cl| {
                var b: [4]u8 = undefined;
                std.mem.writeInt(i32, &b, code, .little);
                cl.send(.exit, &b);
                cl.closing = true;
                cl.session = null;
                s.client = null;
            }
            s.done = true;
        };
    }
}

// --- Upgrades -----------------------------------------------------------------

/// A window asked this server to run `path`, the build the window runs: after
/// a reload into a new build, or when a window started after a crash. Done at
/// the end of the round (`upgrade`), when nothing is half handled.
fn requestUpgrade(srv: *Server, path: []const u8) void {
    if (srv.quitting) return;
    if (path.len == 0 or path[0] != '/' or path.len >= std.fs.max_path_bytes) return;
    const exe = alloc.dupeSentinel(u8, path, 0) catch return;
    const target = fileId(exe);
    const own = fileId("/proc/self/exe");
    if (target == null or own == null or std.meta.eql(target.?, own.?)) {
        // Missing, or the build this server runs already.
        alloc.free(exe);
        return;
    }
    if (srv.upgrade_to) |old| alloc.free(old);
    srv.upgrade_to = exe;
}

const FileId = struct { dev_major: u32, dev_minor: u32, ino: u64 };

/// Which file `path` is, following links. `/proc/self/exe` gives the file
/// this process runs, even once a build has replaced it.
fn fileId(path: [*:0]const u8) ?FileId {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return .{ .dev_major = st.dev_major, .dev_minor = st.dev_minor, .ino = st.ino };
}

/// Re-exec into the build at `exe`, keeping every session. The pid stays,
/// so the programs stay this process's children, and the socket, the ptys
/// and the connections stay open across the exec. The rest goes to the new
/// code in a memory file (`core/session_state.zig`), which it reads in
/// `resumeFrom`. Returns only when the upgrade didn't happen: this build
/// then goes on as before.
fn upgrade(srv: *Server, exe: [:0]const u8) void {
    // The window quit in the same round: its sessions are ending.
    if (srv.quitting) return;
    const fd = writeState(srv) catch |err| {
        log.warn("could not save the sessions for an upgrade: {}; keeping this build", .{err});
        return;
    };
    defer _ = c.close(fd);
    if (!rehearse(exe, fd)) {
        log.warn("{s} can't take over these sessions; keeping this build", .{exe});
        return;
    }

    var key_z: [17]u8 = undefined;
    @memcpy(key_z[0..16], &server_key);
    key_z[16] = 0;
    var fd_buf: [16]u8 = undefined;
    const fd_z = std.fmt.bufPrintSentinel(&fd_buf, "{d}", .{fd}, 0) catch return;
    const argv = [_:null]?[*:0]const u8{ "roost", "server", @ptrCast(&key_z), "--resume", fd_z.ptr };

    log.info("upgrading to {s}: {d} sessions, {d} connections", .{ exe, srv.sessions.items.len, srv.clients.items.len });
    inheritFiles(srv, true);
    _ = c.execve(exe, &argv, @ptrCast(c.environ));
    log.warn("could not run {s}: {s}; keeping this build", .{ exe, @tagName(posix.errno(-1)) });
    inheritFiles(srv, false);
}

/// Whether the build at `exe` can take over: it rehearses the takeover on
/// the state in `fd` in a throwaway process (`roost server --try-resume`,
/// `tryResume`). Asked before the exec, since after it there's no going
/// back: a build that crashed while taking over would end every program in
/// the window, an agent mid-answer included.
///
/// The rehearsal gets none of the server's ptys, sockets or connections,
/// which close on exec until `inheritFiles`; only the state's memory file,
/// which it reads with `pread`, so the real takeover still reads it whole.
fn rehearse(exe: [:0]const u8, fd: posix.fd_t) bool {
    var fd_buf: [16]u8 = undefined;
    const fd_z = std.fmt.bufPrintSentinel(&fd_buf, "{d}", .{fd}, 0) catch return false;
    const argv = [_:null]?[*:0]const u8{ "roost", "server", "--try-resume", fd_z.ptr };
    const started = sys.milliTimestamp();
    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        var none = posix.sigemptyset();
        posix.sigprocmask(posix.SIG.SETMASK, &none, null);
        _ = c.execve(exe, &argv, @ptrCast(c.environ));
        c._exit(127);
    }
    while (sys.milliTimestamp() - started < rehearsal_ms) {
        var status: c_int = 0;
        const r = c.waitpid(pid, &status, linux.W.NOHANG);
        if (r < 0) return false;
        if (r == pid) {
            const code = proto.exitCode(@bitCast(status));
            if (code == 0) {
                log.info("{s} rehearsed taking over in {d} ms", .{ exe, sys.milliTimestamp() - started });
                return true;
            }
            // 128 and up: ended by a signal, such as a crash (SIGSEGV, 139)
            // or a failed safety check (SIGABRT, 134). 2: a build from
            // before 2026-12-08, which doesn't know the rehearsal.
            log.warn("{s} failed its rehearsal of taking over (exit code {d})", .{ exe, code });
            return false;
        }
        sys.sleep(5 * std.time.ns_per_ms);
    }
    log.warn("{s} didn't finish its rehearsal of taking over within {d} ms", .{ exe, rehearsal_ms });
    _ = c.kill(pid, .KILL);
    _ = c.waitpid(pid, null, 0);
    return false;
}

/// `roost server --try-resume <fd>`: the new build's rehearsal of taking
/// over, run by the old build before it execs (`rehearse`). It reads the
/// state in `fd` and builds every screen's copy from its snapshot, with the
/// same code as `resumeFrom`, then takes a snapshot of each, as the first
/// window to attach afterwards would. It takes over nothing: the sessions
/// it builds get no pty or recording file, so it never writes to a program
/// or resizes its pty, and it ends no program when one fails. Exits 0 when
/// every session came back.
fn tryResume(fd_arg: []const u8) u8 {
    const fd = std.fmt.parseInt(posix.fd_t, fd_arg, 10) catch return 1;
    const bytes = readState(fd) orelse {
        log.err("rehearsal: could not read the old build's state", .{});
        return 1;
    };
    defer alloc.free(bytes);
    var parsed = state.parse(alloc, bytes) catch |err| {
        log.err("rehearsal: the old build's state is unreadable: {}", .{err});
        return 1;
    };
    defer parsed.deinit();
    for (parsed.state().sessions) |ss| {
        var dry = ss;
        dry.master = -1;
        dry.record_fd = -1;
        const s = restoreSession(dry, parsed.blob(ss.screen) orelse "", parsed.blob(ss.to_pty) orelse "") catch |err| {
            log.err("rehearsal: session {s} would be lost: {}", .{ ss.name, err });
            return 1;
        };
        defer s.deinit();
        var snap: std.Io.Writer.Allocating = .init(alloc);
        defer snap.deinit();
        snapshot(&s.term, &s.stream, &snap.writer) catch |err| {
            log.err("rehearsal: session {s} can't be shown again: {}", .{ ss.name, err });
            return 1;
        };
    }
    return 0;
}

/// Everything the new build needs, in a memory file that stays open across
/// the exec.
fn writeState(srv: *Server) !posix.fd_t {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: state.Writer = .{};
    defer w.deinit(alloc);

    const sessions = try arena.alloc(state.Session, srv.sessions.items.len);
    for (srv.sessions.items, sessions) |s, *o| {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        try snapshot(&s.term, &s.stream, &aw.writer);
        o.* = .{
            .name = s.name,
            .pid = s.pid,
            .master = s.master,
            .cols = s.size.cols,
            .rows = s.size.rows,
            .width_px = s.size.width_px,
            .height_px = s.size.height_px,
            .window_pid = s.window_pid,
            .kill_at = s.kill_at,
            .unshrink_at = s.unshrink_at,
            .at_prompt = s.term.cursorIsAtPrompt(),
            .record_fd = s.record_fd,
            .screen = try w.add(alloc, aw.written()),
            .to_pty = try w.add(alloc, s.to_pty.items),
            .status = s.status.items.items,
            .agent = if (s.agent) |m| m.id else "",
            .agent_state = s.seen.state,
        };
    }
    var clients: std.ArrayListUnmanaged(state.Client) = .empty;
    for (srv.clients.items) |cl| {
        if (cl.dead) continue;
        try clients.append(arena, .{
            .fd = cl.fd,
            .session = if (cl.session) |s| s.name else null,
            .closing = cl.closing,
            .out = try w.add(alloc, cl.out.items[cl.sent..]),
            .in = try w.add(alloc, cl.dec.buf.items[cl.dec.start..]),
        });
    }
    const bytes = try w.finish(alloc, .{
        .listen_fd = srv.listen_fd,
        .started_ms = srv.started_ms,
        .had_session = srv.had_session,
        .sessions = sessions,
        .clients = clients.items,
    });
    defer alloc.free(bytes);

    // Not close-on-exec: the new build reads it.
    const fd = c.memfd_create("roost-server-state", 0);
    if (fd < 0) return error.MemfdFailed;
    errdefer _ = c.close(fd);
    var rest: []const u8 = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        rest = rest[@intCast(n)..];
    }
    return fd;
}

/// Keep the server's files open across an exec, or, when the exec failed,
/// close them on the next one again, so no program started later gets them.
fn inheritFiles(srv: *Server, on: bool) void {
    setCloseOnExec(srv.listen_fd, !on);
    for (srv.sessions.items) |s| {
        setCloseOnExec(s.master, !on);
        setCloseOnExec(s.record_fd, !on);
    }
    for (srv.clients.items) |cl| if (!cl.dead) setCloseOnExec(cl.fd, !on);
}

fn setCloseOnExec(fd: posix.fd_t, on: bool) void {
    if (fd < 0) return;
    const flags = c.fcntl(fd, c.F.GETFD);
    if (flags < 0) return;
    _ = c.fcntl(fd, c.F.SETFD, if (on) flags | posix.FD_CLOEXEC else flags & ~@as(c_int, posix.FD_CLOEXEC));
}

/// The new build's start: take over the sessions and connections the old
/// build left in the memory file `fd_arg`.
fn resumeFrom(srv: *Server, fd_arg: []const u8) bool {
    const fd = std.fmt.parseInt(posix.fd_t, fd_arg, 10) catch return false;
    const bytes = readState(fd) orelse {
        log.err("upgrade: could not read the old build's state", .{});
        return false;
    };
    defer alloc.free(bytes);
    var parsed = state.parse(alloc, bytes) catch |err| {
        log.err("upgrade: the old build's state is unreadable: {}", .{err});
        return false;
    };
    defer parsed.deinit();
    const st = parsed.state();

    srv.listen_fd = st.listen_fd;
    srv.started_ms = st.started_ms;
    srv.had_session = st.had_session;
    setCloseOnExec(srv.listen_fd, true);
    for (st.sessions) |ss| {
        const s = restoreSession(ss, parsed.blob(ss.screen) orelse "", parsed.blob(ss.to_pty) orelse "") catch |err| {
            // Its program can't be shown again: end it as a closed pane.
            log.err("upgrade: session {s} lost: {}", .{ ss.name, err });
            if (ss.master >= 0) _ = c.close(ss.master);
            _ = c.kill(-ss.pid, .HUP);
            continue;
        };
        srv.sessions.append(alloc, s) catch {
            s.deinit();
            continue;
        };
    }
    for (st.clients) |cs| restoreClient(srv, cs, parsed.blob(cs.out) orelse "", parsed.blob(cs.in) orelse "");
    log.info("upgraded in place (pid {d}, protocol {d}): kept {d} sessions and {d} connections", .{ c.getpid(), proto.version, srv.sessions.items.len, srv.clients.items.len });
    return true;
}

fn readState(fd: posix.fd_t) ?[]u8 {
    defer _ = c.close(fd);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        // From the start: the old build's writes left the offset at the end.
        const n = c.pread(fd, &chunk, chunk.len, @intCast(out.items.len));
        if (n < 0) {
            if (posix.errno(n) == .INTR) continue;
            out.deinit(alloc);
            return null;
        }
        if (n == 0) break;
        out.appendSlice(alloc, chunk[0..@intCast(n)]) catch {
            out.deinit(alloc);
            return null;
        };
    }
    return out.toOwnedSlice(alloc) catch null;
}

/// A session the old build ran, with its mirror rebuilt from `screen`.
fn restoreSession(ss: state.Session, screen: []const u8, to_pty: []const u8) !*Session {
    if (!proto.validSession(ss.name)) return error.BadName;
    const size: proto.Size = .{ .cols = ss.cols, .rows = ss.rows, .width_px = ss.width_px, .height_px = ss.height_px };
    if (size.cols == 0 or size.rows == 0) return error.BadSize;
    const s = try alloc.create(Session);
    errdefer alloc.destroy(s);
    s.* = .{
        .name = try alloc.dupe(u8, ss.name),
        .pid = ss.pid,
        .master = ss.master,
        .term = undefined,
        .stream = undefined,
        .size = size,
        .window_pid = ss.window_pid,
        .kill_at = ss.kill_at,
        .unshrink_at = ss.unshrink_at,
        .record_fd = ss.record_fd,
        .agent = if (ss.agent.len > 0) detect.manifestFor(ss.agent) else null,
        .seen = .{ .state = ss.agent_state },
    };
    s.screen_changed = s.agent != null;
    errdefer alloc.free(s.name);
    s.term = try newMirror(size);
    errdefer s.term.deinit(alloc);
    s.stream = newStream(&s.term);
    errdefer s.stream.deinit();
    // The snapshot first, so nothing in it gets an answer.
    s.stream.nextSlice(screen);
    answerQueries(s);
    try s.to_pty.appendSlice(alloc, to_pty);
    // The window heard these from the old build already.
    try s.status.restore(alloc, ss.status);
    s.status_sent = s.status.summary().key();
    setCloseOnExec(s.master, true);
    setCloseOnExec(s.record_fd, true);
    // The snapshot has no prompt marks, so the new copy of the screen can't
    // tell the shell sits at its prompt. The shell's redraw puts them back,
    // here and in an attached window.
    if (ss.at_prompt) redrawPrompt(s);
    return s;
}

/// A connection the old build had open: a relay keeps relaying, without
/// noticing the upgrade.
fn restoreClient(srv: *Server, cs: state.Client, out: []const u8, in: []const u8) void {
    setCloseOnExec(cs.fd, true);
    const cl = alloc.create(Client) catch {
        _ = c.close(cs.fd);
        return;
    };
    cl.* = .{ .fd = cs.fd, .closing = cs.closing };
    cl.out.appendSlice(alloc, out) catch return dropClient(cl);
    cl.dec.feed(alloc, in) catch return dropClient(cl);
    srv.clients.append(alloc, cl) catch return dropClient(cl);
    if (cs.session) |name| if (srv.find(name)) |s| {
        cl.session = s;
        s.client = cl;
    };
}

fn dropClient(cl: *Client) void {
    _ = c.close(cl.fd);
    cl.deinit();
}

// --- The mirror's answers ---------------------------------------------------------

/// The mirror answers the program's questions (its cursor position, the
/// terminal's type) only while no window is attached. An attached window's
/// own terminal answers them, and two answers would confuse the program.
///
/// Except whether program status is supported (`OSC 7501 ; ?`): Ghostty's
/// app doesn't answer that, so the mirror always does, since it's what
/// reads the reports. Recheck when bumping Ghostty.
fn onWritePty(h: *Handler, data: []const u8) void {
    const s = Session.fromHandler(h);
    if (s.client != null and !std.mem.startsWith(u8, data, "\x1b]7501;")) return;
    s.to_pty.appendSlice(alloc, data) catch {};
}

// --- Agents' state ----------------------------------------------------------------

/// Read the screen of each agent whose program printed something, at most
/// every `agent_read_ms`, as the window reads its Agent panes. The tracker
/// turns a turn's end into done, so this runs whether or not a window
/// shows the agent: when the window goes, the state is already known.
fn readAgents(srv: *Server) void {
    const now = sys.milliTimestamp();
    for (srv.sessions.items) |s| {
        if (!s.screen_changed or s.done or now < s.read_at) continue;
        s.screen_changed = false;
        s.read_at = now + agent_read_ms;
        readAgent(s);
    }
}

fn readAgent(s: *Session) void {
    const m = s.agent orelse return;
    // The visible screen only, as the window reads it
    // (`TerminalPane.captureScreen`): the cost follows the pane's height,
    // not its scrollback.
    const screen = s.term.screens.active;
    const br = screen.pages.getBottomRight(.active) orelse return;
    const sel = terminal.Selection.init(screen.pages.getTopLeft(.active), br, false);
    const text = screen.selectionString(alloc, .{ .sel = sel, .trim = true }) catch return;
    defer alloc.free(text);
    if (s.seen.observe(m, .{ .screen = text, .title = s.term.getTitle() orelse "" }))
        log.debug("session {s}: agent {s} via {s}", .{ s.name, @tagName(s.seen.state), s.seen.rule orelse "(edge)" });
}

/// Answer `status`: what each agent session is doing, as JSON.
fn agents(srv: *Server, cl: *Client) void {
    var list: std.ArrayListUnmanaged(proto.AgentStatus) = .empty;
    defer list.deinit(alloc);
    for (srv.sessions.items) |s| {
        const m = s.agent orelse continue;
        if (s.done or s.kill_at != null) continue;
        // What it printed since the last read counts.
        if (s.screen_changed) {
            s.screen_changed = false;
            readAgent(s);
        }
        const task = detect.titleTask(m, s.term.getTitle() orelse "") orelse "";
        list.append(alloc, .{
            .session = s.name,
            .state = proto.agentState(s.seen.state, s.status.summary().state),
            .task = detect.clipText(task, max_task),
        }) catch return cl.kill();
    }
    proto.appendJson(&cl.out, alloc, .agents, list.items) catch return cl.kill();
}

// --- Program status ---------------------------------------------------------------

/// The program sent a status report (OSC 7501), already checked against the
/// specification by libghostty-vt. Its text lives only for this call, and
/// `Records.apply` copies what it keeps. The window hears once the mirror
/// has read the rest of the output (`output`), so a burst of reports costs
/// one message.
fn onProgramStatus(h: *Handler, report: terminal.osc.Command.ProgramStatus.Report) void {
    const s = Session.fromHandler(h);
    var msg_buf: [terminal.osc.program_status.max_msg_bytes]u8 = undefined;
    var msg: std.Io.Writer = .fixed(&msg_buf);
    report.writeText(.msg, &msg) catch {};
    const r: program_status.Report = .{
        .id = report.readOption(.id) orelse "",
        .state = switch (report.state) {
            .idle => .idle,
            .working => .working,
            .done => .done,
            .blocked => .blocked,
            .@"error" => .@"error",
            .clear => null,
        },
        .kind = if (report.readOption(.kind)) |k| switch (k) {
            .permission => .permission,
            .question => .question,
            .auth => .auth,
        } else null,
        .msg = msg.buffered(),
    };
    if (s.status.apply(alloc, r) catch false) s.status_changed = true;
}

/// A shell drew a new prompt, so the program it ran has ended: its working
/// and blocked records go, as the specification asks.
fn onSemanticPrompt(h: *Handler, event: Handler.SemanticPrompt) void {
    if (event.kind != .prompt_start or event.prompt_kind != .primary) return;
    const s = Session.fromHandler(h);
    if (s.status.promptStarted(alloc)) s.status_changed = true;
}

/// Tell the window what session `s`'s program says now, if that changed
/// since it last heard. With `replay`, a window just attached and its badge
/// starts over, so it hears again, without a popup; a program that never
/// reported has nothing to replay. The window may be gone or reloading:
/// then it misses this, and hears on its next attach.
fn tellStatus(s: *Session, replay: bool) void {
    s.status_changed = false;
    const sum = s.status.summary();
    const key = sum.key();
    if (replay) {
        if (sum.state == null) return;
    } else if (key == s.status_sent) return;
    s.status_sent = key;
    // Sessions are named by their pane's `ROOST_PANE`.
    const pane = std.fmt.parseInt(u32, s.name, 10) catch return;
    var line: std.Io.Writer.Allocating = .init(alloc);
    defer line.deinit();
    (control.Request{ .program_status = .{
        .pane = pane,
        .state = sum.state,
        .kind = sum.kind,
        .msg = sum.msg,
        .replay = replay,
    } }).write(&line.writer) catch return;
    log.info("session {s}: program status {s}{s}", .{ s.name, if (sum.state) |st| @tagName(st) else "cleared", if (replay) " (again)" else "" });
    sendWindow(line.written());
}

/// Send one line to the window's socket, through the link it renews
/// (`session_client.claim`), without waiting: connecting to a Unix socket
/// that listens doesn't block, and the line fits its buffer. The window's
/// answer isn't read. Nothing happens when no window listens.
fn sendWindow(line: []const u8) void {
    var buf: [256]u8 = undefined;
    const p = proto.path(&buf, sys.getenv("XDG_RUNTIME_DIR") orelse "/tmp", &server_key, "window") orelse return;
    var addr = unixAddr(p) orelse return;
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC | c.SOCK.NONBLOCK, 0);
    if (fd < 0) return;
    defer _ = c.close(fd);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return;
    _ = c.send(fd, line.ptr, line.len, c.MSG.NOSIGNAL);
}

fn onDeviceAttributes(_: *Handler) terminal.device_attributes.Attributes {
    return .{};
}

fn onXtversion(_: *Handler) []const u8 {
    return "roost";
}

fn onSize(h: *Handler) ?terminal.size_report.Size {
    const s = Session.fromHandler(h);
    return .{
        .rows = s.size.rows,
        .columns = s.size.cols,
        .cell_width = if (s.size.cols > 0) s.size.width_px / s.size.cols else 0,
        .cell_height = if (s.size.rows > 0) s.size.height_px / s.size.rows else 0,
    };
}

// --- The snapshot -------------------------------------------------------------

/// Write escape codes that make a fresh terminal of the same size look like
/// `t`: both screens with their scrollback, the modes, cursor, title and the
/// colors the program changed.
///
/// Ghostty's `TerminalFormatter` with `Extra.all` does most of it, for the
/// screen showing. When a full-screen program shows the alternate screen,
/// the main screen goes first, so that leaving the program shows the main
/// screen as it was. The formatter's mode codes then switch to the alternate
/// screen.
///
/// The palette is left out unless the program changed it: the mirror's
/// defaults are libghostty-vt's, not the user's theme.
pub fn snapshot(t: *terminal.Terminal, stream: *const terminal.TerminalStream, w: *std.Io.Writer) std.Io.Writer.Error!void {
    // `trim = false` keeps the screen's blank rows, so rows line up and the
    // cursor lands where it was. `unwrap` lets the new terminal wrap long
    // lines itself, so they still reflow when it's resized.
    const opts: terminal.formatter.Options = .{ .emit = .vt, .unwrap = true, .trim = false };
    if (t.screens.active_key == .alternate) if (t.screens.get(.primary)) |primary| {
        var f: terminal.formatter.ScreenFormatter = .init(primary, opts);
        f.content = .{ .selection = null };
        f.extra = .{ .cursor = true, .style = true, .hyperlink = false, .protection = false, .kitty_keyboard = true, .charsets = true };
        try f.format(w);
    };
    var tf: terminal.formatter.TerminalFormatter = .init(t, opts);
    tf.content = .{ .selection = null };
    tf.extra = .all;
    tf.extra.palette = false;
    try tf.format(w);

    const colors = &t.colors;
    var it = colors.palette.mask.iterator(.{});
    while (it.next()) |i| {
        const rgb = colors.palette.current[i];
        try w.print("\x1b]4;{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{ i, rgb.r, rgb.g, rgb.b });
    }
    inline for (.{ .{ "foreground", 10 }, .{ "background", 11 }, .{ "cursor", 12 } }) |pair| {
        if (@field(colors, pair[0]).override) |rgb| {
            try w.print("\x1b]{d};rgb:{x:0>2}/{x:0>2}/{x:0>2}\x1b\\", .{ pair[1], rgb.r, rgb.g, rgb.b });
        }
    }
    if (t.getTitle()) |title| try w.print("\x1b]2;{s}\x1b\\", .{title});
    // The cursor's shape, unless it follows the user's settings. Blinking
    // came with the modes above.
    if (!t.cursor.is_default) {
        const blink = t.modes.get(.cursor_blinking);
        const shape: u8 = switch (t.screens.active.cursor.cursor_style) {
            .block, .block_hollow => if (blink) 1 else 2,
            .underline => if (blink) 3 else 4,
            .bar => if (blink) 5 else 6,
        };
        try w.print("\x1b[{d} q", .{shape});
    }
    // Last, the start of an escape sequence the program is in the middle of
    // printing, so the rest of it, which comes next, still makes sense.
    stream.writeContinuation(w) catch |err| switch (err) {
        error.WriteFailed => return error.WriteFailed,
        error.ContinuationDisabled, error.ContinuationUnavailable => {},
    };
}

// --- Round-trip check -------------------------------------------------------------

/// `roost session-check <cols>x<rows> <recording>...`: for each file of raw
/// program output, feed it to a terminal, replay that terminal's snapshot
/// into a fresh one of the same size, and compare the two. Prints one line
/// per file and exits non-zero when any differ.
pub fn checkMain(args: []const [:0]const u8) u8 {
    if (args.len < 3) {
        std.debug.print("usage: roost session-check <cols>x<rows> <recording>...\n", .{});
        return 2;
    }
    const x = std.mem.indexOfScalar(u8, args[1], 'x') orelse return 2;
    const cols = std.fmt.parseInt(u16, args[1][0..x], 10) catch return 2;
    const rows = std.fmt.parseInt(u16, args[1][x + 1 ..], 10) catch return 2;
    var failed = false;
    for (args[2..]) |file| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io(), file, alloc, .limited(256 * 1024 * 1024)) catch |err| {
            std.debug.print("{s}: can't read: {}\n", .{ file, err });
            failed = true;
            continue;
        };
        defer alloc.free(bytes);
        const result = roundTrip(bytes, cols, rows) catch |err| {
            std.debug.print("{s}: error {}\n", .{ file, err });
            failed = true;
            continue;
        };
        std.debug.print("{s}: {s}\n", .{ file, result });
        if (!std.mem.startsWith(u8, result, "same")) failed = true;
    }
    return if (failed) 1 else 0;
}

const Probe = struct {
    term: terminal.Terminal,
    stream: terminal.TerminalStream,

    fn init(self: *Probe, cols: u16, rows: u16) !void {
        self.term = try terminal.Terminal.init(sys.io(), alloc, .{ .cols = cols, .rows = rows, .max_scrollback_bytes = mirror_scrollback });
        self.stream = newStream(&self.term);
    }

    fn deinit(self: *Probe) void {
        self.stream.deinit();
        self.term.deinit(alloc);
    }
};

var round_trip_note: [512]u8 = undefined;

/// Cut the recording at several points. At each, replay a snapshot into a
/// fresh terminal, as a window attaching then would, feed both terminals the
/// rest of the recording, and compare them at the end: a window that
/// attached partway must end up showing what one attached all along shows.
/// The cut points fall anywhere, including inside an escape sequence.
fn roundTrip(bytes: []const u8, cols: u16, rows: u16) ![]const u8 {
    const cuts = 9;
    var snap_len: usize = 0;
    var active: terminal.ScreenSet.Key = .primary;
    for (0..cuts) |i| {
        // Spread over the recording, offset so they don't land on line ends.
        const cut = if (i == cuts - 1) bytes.len else (bytes.len * (i + 1)) / cuts + i * 7 % 13;
        const at = @min(cut, bytes.len);
        var a: Probe = undefined;
        try a.init(cols, rows);
        defer a.deinit();
        a.stream.nextSlice(bytes[0..at]);

        var snap: std.Io.Writer.Allocating = .init(alloc);
        defer snap.deinit();
        try snapshot(&a.term, &a.stream, &snap.writer);

        var b: Probe = undefined;
        try b.init(cols, rows);
        defer b.deinit();
        b.stream.nextSlice(snap.written());

        a.stream.nextSlice(bytes[at..]);
        b.stream.nextSlice(bytes[at..]);
        if (try compare(&a, &b)) |diff| {
            return std.fmt.bufPrint(&round_trip_note, "cut at {d}/{d}: {s}", .{ at, bytes.len, diff });
        }
        snap_len = snap.written().len;
        active = a.term.screens.active_key;
    }
    return std.fmt.bufPrint(&round_trip_note, "same at {d} cuts ({d} bytes in, last snapshot {d} bytes, ends on the {s} screen)", .{ cuts, bytes.len, snap_len, @tagName(active) });
}

var diff_note: [400]u8 = undefined;

/// Null when the two terminals look the same, else what differs.
fn compare(a: *Probe, b: *Probe) !?[]const u8 {
    var diffs: std.Io.Writer = .fixed(&diff_note);
    var n: usize = 0;
    // The formatter's view of each: text, styles, cursor and modes, on both
    // screens.
    var sa: std.Io.Writer.Allocating = .init(alloc);
    defer sa.deinit();
    try snapshot(&a.term, &a.stream, &sa.writer);
    var sb: std.Io.Writer.Allocating = .init(alloc);
    defer sb.deinit();
    try snapshot(&b.term, &b.stream, &sb.writer);
    if (!std.mem.eql(u8, sa.written(), sb.written())) {
        n += 1;
        const at = std.mem.indexOfDiff(u8, sa.written(), sb.written()) orelse 0;
        const lo = at -| 30;
        diffs.print("snapshot differs at byte {d}/{d} ({f} vs {f}); ", .{
            at,                                                         sa.written().len,
            std.ascii.hexEscape(sa.written()[lo..@min(at + 30, sa.written().len)], .lower),
            std.ascii.hexEscape(sb.written()[lo..@min(at + 30, sb.written().len)], .lower),
        }) catch {};
    }
    inline for (.{ .primary, .alternate }) |key| {
        const ta = try screenText(&a.term, key);
        defer alloc.free(ta);
        const tb = try screenText(&b.term, key);
        defer alloc.free(tb);
        if (!std.mem.eql(u8, ta, tb)) {
            n += 1;
            diffs.print("{s} text differs; ", .{@tagName(key)}) catch {};
        }
    }
    if (a.term.screens.active_key != b.term.screens.active_key) {
        n += 1;
        diffs.print("active screen differs; ", .{}) catch {};
    }
    if (!std.meta.eql(a.term.modes.values, b.term.modes.values)) {
        n += 1;
        diffs.print("modes differ; ", .{}) catch {};
    }
    const ca = a.term.screens.active.cursor;
    const cb = b.term.screens.active.cursor;
    if (ca.x != cb.x or ca.y != cb.y or ca.pending_wrap != cb.pending_wrap or ca.cursor_style != cb.cursor_style) {
        n += 1;
        diffs.print("cursor {d},{d} vs {d},{d}; ", .{ ca.x, ca.y, cb.x, cb.y }) catch {};
    }
    if (!std.mem.eql(u8, a.term.getTitle() orelse "", b.term.getTitle() orelse "")) {
        n += 1;
        diffs.print("title differs; ", .{}) catch {};
    }
    if (n == 0) return null;
    return diffs.buffered();
}

fn screenText(t: *terminal.Terminal, key: terminal.ScreenSet.Key) ![]u8 {
    const screen = t.screens.get(key) orelse return alloc.dupe(u8, "");
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var f: terminal.formatter.ScreenFormatter = .init(screen, .{ .emit = .plain, .unwrap = true, .trim = true });
    f.content = .{ .selection = null };
    try f.format(&out.writer);
    return out.toOwnedSlice();
}
