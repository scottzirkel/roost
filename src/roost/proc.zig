//! Shared subprocess runner — spawn an argv, capture stdout+stderr + exit code.
//!
//! ADDITIVE: our own file. Extracted from `git.zig`'s proven blueprint-compiler
//! invocation (spawn -> collectOutput -> wait) so the git helpers AND the
//! wired-actions runner share one implementation. `run` BLOCKS until the child
//! exits; callers that must not stall the GTK main loop (actions) run it on a
//! worker thread and marshal the result back via `glib.idleAdd`.

const std = @import("std");
const sys = @import("core/sys.zig");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.roost_proc);

/// Captured result of a finished child process. `stdout`/`stderr` are owned by
/// the caller's allocator.
pub const Output = struct {
    /// Process exit code; non-`Exited` termination (signal/stopped) maps to 1.
    code: u8,
    stdout: []u8,
    stderr: []u8,

    /// Free both captured buffers with the allocator they were produced by.
    pub fn deinit(self: *const Output, alloc: Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

/// Run `argv` to completion in `cwd` (null = inherit the caller's cwd), capturing
/// stdout+stderr (both owned by `alloc`). Returns an error only if the process
/// could not be spawned or its pipes could not be read.
pub fn run(alloc: Allocator, argv: []const []const u8, cwd: ?[]const u8) !Output {
    // std's run reaps the child on any failure, and fails past 1 MiB of
    // either stream.
    const r = try std.process.run(alloc, sys.io(), .{
        .argv = argv,
        .cwd = if (cwd) |c| .{ .path = c } else .inherit,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    const code: u8 = switch (r.term) {
        .exited => |c| c,
        else => 1,
    };
    return .{ .code = code, .stdout = r.stdout, .stderr = r.stderr };
}
