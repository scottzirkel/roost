//! The POSIX calls Roost makes directly, under the names they had in Zig
//! 0.15's `std.posix`.
//!
//! WHY: Zig 0.16 moved files, sockets and processes behind `std.Io` and took
//! these thin wrappers out of `std.posix`. Roost's window socket, its forked
//! helpers and its tests still want plain file descriptors, so the few calls
//! it needs live here: each makes the raw call and turns errno into an error.
//! What `std.posix` still has is passed straight through.

const std = @import("std");
const sys = @import("sys.zig");

const p = std.posix;
const system = p.system;

pub const AF = p.AF;
pub const SOCK = p.SOCK;
pub const SOL = p.SOL;
pub const SO = p.SO;
pub const MSG = p.MSG;
pub const POLL = p.POLL;
pub const SIG = p.SIG;
pub const O = p.O;
pub const fd_t = p.fd_t;
pub const pid_t = p.pid_t;
pub const mode_t = p.mode_t;
pub const socket_t = p.socket_t;
pub const sockaddr = p.sockaddr;
pub const socklen_t = p.socklen_t;
pub const pollfd = p.pollfd;
pub const timeval = p.timeval;

pub const read = p.read;
pub const kill = p.kill;
pub const poll = p.poll;
pub const setsockopt = p.setsockopt;
pub const getenv = sys.getenv;

pub const Error = error{
    AccessDenied,
    AddressInUse,
    BrokenPipe,
    ConnectionRefused,
    FileNotFound,
    WouldBlock,
    SystemResources,
    Unexpected,
};

fn fail(e: p.E) Error {
    return switch (e) {
        .ACCES, .PERM => error.AccessDenied,
        .ADDRINUSE => error.AddressInUse,
        .PIPE => error.BrokenPipe,
        .CONNREFUSED => error.ConnectionRefused,
        .NOENT => error.FileNotFound,
        .AGAIN => error.WouldBlock,
        .NOMEM, .NOBUFS, .MFILE, .NFILE => error.SystemResources,
        else => error.Unexpected,
    };
}

/// Closes `fd`, ignoring errors, as std's `close` did.
pub fn close(fd: fd_t) void {
    _ = system.close(fd);
}

pub fn write(fd: fd_t, bytes: []const u8) Error!usize {
    while (true) {
        const rc = system.write(fd, bytes.ptr, bytes.len);
        switch (p.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |e| return fail(e),
        }
    }
}

pub fn openZ(path: [*:0]const u8, flags: O, mode: mode_t) Error!fd_t {
    while (true) {
        const rc = system.open(path, flags, mode);
        switch (p.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |e| return fail(e),
        }
    }
}

pub fn pipe2(flags: O) Error![2]fd_t {
    var fds: [2]fd_t = undefined;
    switch (p.errno(system.pipe2(&fds, flags))) {
        .SUCCESS => return fds,
        else => |e| return fail(e),
    }
}

pub fn fork() Error!pid_t {
    const rc = system.fork();
    switch (p.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        else => |e| return fail(e),
    }
}

pub fn socket(domain: u32, socket_type: u32, protocol: u32) Error!socket_t {
    const rc = system.socket(domain, socket_type, protocol);
    switch (p.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        else => |e| return fail(e),
    }
}

pub fn bind(fd: socket_t, addr: *const sockaddr, len: socklen_t) Error!void {
    switch (p.errno(system.bind(fd, addr, len))) {
        .SUCCESS => {},
        else => |e| return fail(e),
    }
}

pub fn listen(fd: socket_t, backlog: u31) Error!void {
    switch (p.errno(system.listen(fd, backlog))) {
        .SUCCESS => {},
        else => |e| return fail(e),
    }
}

pub fn connect(fd: socket_t, addr: *const sockaddr, len: socklen_t) Error!void {
    while (true) {
        switch (p.errno(system.connect(fd, addr, len))) {
            .SUCCESS => return,
            .INTR => continue,
            else => |e| return fail(e),
        }
    }
}

pub fn accept(fd: socket_t, addr: ?*sockaddr, len: ?*socklen_t, flags: u32) Error!socket_t {
    while (true) {
        const rc = system.accept4(fd, addr, len, flags);
        switch (p.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |e| return fail(e),
        }
    }
}

pub fn send(fd: socket_t, bytes: []const u8, flags: u32) Error!usize {
    while (true) {
        const rc = system.sendto(fd, bytes.ptr, bytes.len, flags, null, 0);
        switch (p.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |e| return fail(e),
        }
    }
}

pub fn getsockopt(fd: socket_t, level: i32, name: u32, opt: []u8) Error!void {
    var len: socklen_t = @intCast(opt.len);
    switch (p.errno(system.getsockopt(fd, level, name, opt.ptr, &len))) {
        .SUCCESS => {},
        else => |e| return fail(e),
    }
}

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

/// Replaces this process with `file`, found on PATH, keeping the environment.
/// Returns only on failure. Needs libc.
pub fn execvpZ(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) Error {
    return fail(p.errno(execvp(file, argv)));
}

/// A Unix socket address for `path`, as `std.net.Address.initUnix` made.
pub const UnixAddress = struct {
    un: sockaddr.un,

    pub fn init(path: []const u8) error{NameTooLong}!UnixAddress {
        var un: sockaddr.un = .{ .family = AF.UNIX, .path = undefined };
        if (path.len >= un.path.len) return error.NameTooLong;
        @memset(&un.path, 0);
        @memcpy(un.path[0..path.len], path);
        return .{ .un = un };
    }

    pub fn any(self: *const UnixAddress) *const sockaddr {
        return @ptrCast(&self.un);
    }

    pub fn len(_: *const UnixAddress) socklen_t {
        return @sizeOf(sockaddr.un);
    }
};

test "a socket that listens takes a connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try sys.realpath(tmp.dir, ".", &buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/t.sock", .{dir});
    if (path.len >= 108) return error.SkipZigTest;
    const addr = try UnixAddress.init(path);

    const server = try socket(AF.UNIX, SOCK.STREAM | SOCK.CLOEXEC, 0);
    defer close(server);
    try bind(server, addr.any(), addr.len());
    try listen(server, 1);

    const client = try socket(AF.UNIX, SOCK.STREAM | SOCK.CLOEXEC, 0);
    defer close(client);
    try connect(client, addr.any(), addr.len());
    const conn = try accept(server, null, null, SOCK.CLOEXEC);
    defer close(conn);

    try std.testing.expectEqual(@as(usize, 2), try send(client, "hi", MSG.NOSIGNAL));
    var got: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try read(conn, &got));
    try std.testing.expectEqualStrings("hi", &got);
    try std.testing.expectEqual(@as(usize, 3), try write(conn, "bye"));
}
