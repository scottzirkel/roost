//! The process-wide handles Roost reads from everywhere: the I/O instance,
//! environment variables and the clock.
//!
//! WHY: since Zig 0.16 the standard library keeps no global I/O. Files,
//! processes, sleeping and the clock all take a `std.Io`, and the environment
//! comes in through `main` instead of a global. Roost sets one `std.Io` here at
//! startup and every file reads it, so function signatures stay as they were.
//! Tests get `std.testing.io` without setting anything.

const std = @import("std");
const builtin = @import("builtin");

var io_value: ?std.Io = null;
var args_value: []const [*:0]const u8 = &.{};

/// Sets the I/O instance that `io()` returns. `main` calls it before anything
/// else, and the app calls it again with Ghostty's once Ghostty starts.
pub fn setIo(value: std.Io) void {
    io_value = value;
}

/// The process's I/O instance, or the testing one in tests.
pub fn io() std.Io {
    if (builtin.is_test) return std.testing.io;
    return io_value orelse @panic("sys.io() called before sys.setIo()");
}

/// Keeps the command-line arguments `main` was given, for `args()`.
pub fn setArgs(value: []const [*:0]const u8) void {
    args_value = value;
}

/// The command-line arguments, program name first: what `std.os.argv` was.
pub fn args() []const [*:0]const u8 {
    return args_value;
}

/// An environment variable, read live from the process, so a variable Roost
/// set with `setenv` shows up. Every Roost binary links libc; std-only tests
/// don't, and read the environment the test started with.
pub fn getenv(name: [:0]const u8) ?[:0]const u8 {
    if (comptime builtin.link_libc) {
        const value = std.c.getenv(name.ptr) orelse return null;
        return std.mem.span(value);
    }
    if (comptime builtin.is_test) return std.testing.environ.getPosix(name);
    @compileError("sys.getenv needs libc outside tests");
}

/// A copy of the live process environment, for a child process that needs
/// a changed one. Owned by `alloc`.
pub fn envMap(alloc: std.mem.Allocator) !std.process.Environ.Map {
    if (comptime builtin.link_libc) {
        var len: usize = 0;
        while (std.c.environ[len]) |_| len += 1;
        const env: std.process.Environ = .{ .block = .{ .slice = std.c.environ[0..len :null] } };
        return env.createMap(alloc);
    }
    if (comptime builtin.is_test) return std.testing.environ.createMap(alloc);
    @compileError("sys.envMap needs libc outside tests");
}

/// Runs `argv` with its input and output on /dev/null, waits for it, and
/// says how it ended. In `cwd` when given, with `env` when given.
pub fn spawnAndWait(
    argv: []const []const u8,
    cwd: ?[]const u8,
    env: ?*const std.process.Environ.Map,
) !std.process.Child.Term {
    var child = try std.process.spawn(io(), .{
        .argv = argv,
        .cwd = if (cwd) |c| .{ .path = c } else .inherit,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    return child.wait(io());
}

/// The absolute, symlink-free path of `sub_path` in `dir`, written into `buf`.
pub fn realpath(dir: std.Io.Dir, sub_path: []const u8, buf: []u8) ![]u8 {
    return buf[0..try dir.realPathFile(io(), sub_path, buf)];
}

/// A random number, for ids that only need to be hard to guess.
pub fn randomU32() u32 {
    var bytes: [4]u8 = undefined;
    io().random(&bytes);
    return std.mem.readInt(u32, &bytes, .little);
}

/// Milliseconds since the Unix epoch, by the wall clock.
pub fn milliTimestamp() i64 {
    return std.Io.Clock.real.now(io()).toMilliseconds();
}

/// Seconds since the Unix epoch, by the wall clock.
pub fn timestamp() i64 {
    return std.Io.Clock.real.now(io()).toSeconds();
}

/// Blocks the calling thread for `ns` nanoseconds.
pub fn sleep(ns: u64) void {
    std.Io.sleep(io(), .fromNanoseconds(ns), .awake) catch {};
}

test "getenv reads the environment" {
    try std.testing.expect(getenv("PATH") != null);
    try std.testing.expect(getenv("ROOST_SURELY_UNSET_VARIABLE") == null);
}

test "milliTimestamp is after 2026" {
    try std.testing.expect(milliTimestamp() > 1_767_225_600_000);
}
