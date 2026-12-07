//! Reads your login shell's environment once per window, off the main loop,
//! for the services and actions Roost starts (see `core/shell_env.zig`).
//!
//! The shell runs in its own session, with no terminal: an interactive
//! shell that found the window's controlling terminal could stop on it, or
//! read from it. Its startup files get `core.timeout_ms`; past that, or if
//! anything fails, services and actions keep the window's environment.
//!
//! Start it after the window exports `ROOST_SOCK`, so the shell, and so the
//! commands, inherit it. Nothing is written to disk: the environment can
//! hold secrets your startup files export.

const std = @import("std");
const sys = @import("core/sys.zig");
const posix = @import("core/posix.zig");
const linux = std.os.linux;
const glib = @import("glib");
const core = @import("core/shell_env.zig");

const log = std.log.scoped(.roost_shell_env);

pub const State = enum(u8) { pending, ready, failed };

var state: std.atomic.Value(State) = .init(.pending);
/// Set by the worker before it publishes `.ready`, then never changed.
var env: ?[:null]?[*:0]const u8 = null;
var env_map: std.process.Environ.Map = undefined;
var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var on_done: ?*const fn () void = null;

/// Start reading the environment. `done` runs on the main loop when it's
/// ready or has failed.
pub fn start(done: *const fn () void) void {
    on_done = done;
    const t = std.Thread.spawn(.{}, worker, .{}) catch |e| {
        log.warn("couldn't start reading the shell's environment: {}", .{e});
        state.store(.failed, .release);
        return;
    };
    t.detach();
}

pub fn current() State {
    return state.load(.acquire);
}

/// The environment for `execve`, once ready.
pub fn environ() ?[*:null]const ?[*:0]const u8 {
    if (current() != .ready) return null;
    return env.?.ptr;
}

/// The environment for `std.process.Child`, once ready. Read-only.
pub fn envMap() ?*const std.process.Environ.Map {
    if (current() != .ready) return null;
    return &env_map;
}

fn worker() void {
    const a = arena.allocator();
    const started = sys.milliTimestamp();
    const result = read(a) catch |e| blk: {
        log.warn("couldn't read the shell's environment: {}", .{e});
        break :blk null;
    };
    if (result) |e| {
        env_map = .init(a);
        for (e) |entry| {
            const s = std.mem.span(entry.?);
            const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
            env_map.put(s[0..eq], s[eq + 1 ..]) catch {};
        }
        env = e;
        state.store(.ready, .release);
        log.info("read the shell's environment in {d} ms ({d} variables)", .{ sys.milliTimestamp() - started, e.len });
    } else {
        state.store(.failed, .release);
        log.warn("using the window's environment for services and actions", .{});
    }
    _ = glib.idleAdd(onIdle, null);
}

fn onIdle(_: ?*anyopaque) callconv(.c) c_int {
    if (on_done) |f| f();
    return 0;
}

/// Run `$SHELL -l -i -c core.script` and parse what it prints. Null when
/// there's no usable shell, it timed out, or it printed no environment.
fn read(a: std.mem.Allocator) !?[:null]?[*:0]const u8 {
    const shell = posix.getenv("SHELL") orelse return null;
    if (shell.len == 0 or shell[0] != '/') return null;
    const shell_z = try a.dupeSentinel(u8, shell, 0);
    const home_z = try a.dupeSentinel(u8, posix.getenv("HOME") orelse "/", 0);
    const argv = [_:null]?[*:0]const u8{ shell_z.ptr, "-l", "-i", "-c", core.script };

    const pipe = try posix.pipe2(.{ .CLOEXEC = true });
    var read_end_open = true;
    defer if (read_end_open) posix.close(pipe[0]);
    const null_fd = posix.openZ("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0) catch |e| {
        posix.close(pipe[1]);
        return e;
    };
    defer posix.close(null_fd);

    const pid = posix.fork() catch |e| {
        posix.close(pipe[1]);
        return e;
    };
    if (pid == 0) {
        // Its own session, so no controlling terminal; and its own group,
        // so a timeout can stop everything it started.
        _ = linux.setsid();
        var dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
        var n: u8 = 1;
        while (n < 32) : (n += 1) {
            const sig: linux.SIG = @enumFromInt(n);
            if (sig == .KILL or sig == .STOP) continue;
            _ = linux.sigaction(sig, &dfl, null);
        }
        const empty = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
        _ = linux.dup2(null_fd, 0);
        _ = linux.dup2(pipe[1], 1);
        _ = linux.dup2(null_fd, 2);
        _ = linux.chdir(home_z.ptr);
        _ = linux.execve(shell_z.ptr, &argv, @ptrCast(std.c.environ));
        linux.exit(127);
    }
    posix.close(pipe[1]);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    const deadline = sys.milliTimestamp() + core.timeout_ms;
    var timed_out = false;
    while (out.items.len < core.max_output) {
        const left = deadline - sys.milliTimestamp();
        if (left <= 0) {
            timed_out = true;
            break;
        }
        var fds = [_]posix.pollfd{.{ .fd = pipe[0], .events = posix.POLL.IN, .revents = 0 }};
        const n = posix.poll(&fds, @intCast(left)) catch break;
        if (n == 0) {
            timed_out = true;
            break;
        }
        var buf: [16 * 1024]u8 = undefined;
        const got = posix.read(pipe[0], &buf) catch break;
        if (got == 0) break;
        try out.appendSlice(a, buf[0..got]);
    }
    posix.close(pipe[0]);
    read_end_open = false;
    if (timed_out) {
        log.warn("your shell ({s}) took over {d} ms to start", .{ shell, core.timeout_ms });
        posix.kill(-pid, posix.SIG.KILL) catch {};
    }
    // The raw call: std's waitpid treats "no such child" as unreachable.
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
    if (timed_out) return null;
    return core.parse(a, out.items);
}
