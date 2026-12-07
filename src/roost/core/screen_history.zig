//! Screen history: what each pane showed, kept through a quit, a reload or a
//! restart.
//!
//! WHY: quitting or reloading a window ends the processes in its panes, and a
//! restart ends every process. The agent's conversation comes back (resume),
//! but every other pane came back empty. So when a window quits, reloads or
//! switches project, each terminal pane's main screen and scrollback is saved
//! with its colors, and when the project opens again, its new pane shows that
//! text before its program starts.
//!
//! HOW: one folder per project, `$XDG_STATE_HOME/roost/screens/<hash of
//! path>/`, with one file per pane named for its place in the layout and its
//! role (`3-shell.vt`). The layout is saved at the same moment, so the places
//! match when it's built again, and the role in the name keeps one role's
//! history out of another's pane if the layout couldn't be read. Opening the
//! project removes the folder once its panes are built, so history shows
//! once: a crash saves nothing, and the history before it must not come back
//! a second time. The folder and files are the user's alone (0700 and 0600),
//! since a shell's scrollback can hold secrets.
//!
//! The platform writes the text: escape codes for the text and its colors,
//! but no terminal modes, since a new program starts below it.
//!
//! Only Shell panes keep history. An Agent pane's conversation comes back by
//! resuming it, which draws it again. The Git, Editor and Files panes run
//! full-screen programs on the alternate screen, so their main screen holds
//! only leftovers, such as lazygit's "Not in a git repository" question,
//! which would show twice.
//!
//! Plain std, so a Mac Roost can use it too.
const std = @import("std");
const sys = @import("sys.zig");
const pane_tree = @import("pane_tree.zig");

const Allocator = std.mem.Allocator;
const Role = pane_tree.Role;

/// How many rows of a pane's screen and scrollback are kept.
pub const max_rows = 10_000;

/// The largest history file read back. A file this big is far more than
/// `max_rows` rows; a bigger one isn't Roost's and is skipped.
pub const max_file_bytes = 16 * 1024 * 1024;

/// Whether panes of `role` keep their history.
pub fn keeps(role: Role) bool {
    return role == .shell;
}

/// The folder for `project`'s screen history, written in `buf`:
/// `$XDG_STATE_HOME/roost/screens/<hash>`, else under `~/.local/state`. Null
/// without a state folder, or when it doesn't fit.
pub fn dir(buf: []u8, state_home: ?[]const u8, home: ?[]const u8, project: []const u8) ?[]const u8 {
    if (project.len == 0) return null;
    const hash = std.hash.Wyhash.hash(0, project);
    if (state_home) |s| if (s.len > 0)
        return std.fmt.bufPrint(buf, "{s}/roost/screens/{x:0>16}", .{ s, hash }) catch null;
    const h = home orelse return null;
    if (h.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/roost/screens/{x:0>16}", .{ h, hash }) catch null;
}

/// The folder for `project`, from this process's environment.
pub fn dirFromEnv(buf: []u8, project: []const u8) ?[]const u8 {
    return dir(buf, sys.getenv("XDG_STATE_HOME"), sys.getenv("HOME"), project);
}

/// The file name for the pane at `index` in tree order, with `role`.
pub fn fileName(buf: []u8, index: usize, role: Role) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{d}-{s}.vt", .{ index, role.key() }) catch null;
}

/// Remove the folder at `path` and the history in it. Best-effort: a folder
/// that's already gone is fine.
pub fn clear(path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(sys.io(), path) catch {};
}

/// Save one pane's history as `name` in the folder at `path`, creating the
/// folder. Written beside the file and moved into place, so a crash never
/// leaves half of one.
pub fn save(path: []const u8, name: []const u8, text: []const u8) !void {
    const io = sys.io();
    const cwd = std.Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, path, .fromMode(0o700));
    var d = try cwd.openDir(io, path, .{});
    defer d.close(io);
    var af = try d.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600), .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, text);
    try af.replace(io);
}

/// The history saved for the pane at `index` with `role` in the folder at
/// `path`, or null when there's none. Caller frees it with `alloc`.
pub fn load(alloc: Allocator, path: []const u8, index: usize, role: Role) ?[]u8 {
    if (!keeps(role)) return null;
    var name_buf: [32]u8 = undefined;
    const name = fileName(&name_buf, index, role) orelse return null;
    var d = std.Io.Dir.cwd().openDir(sys.io(), path, .{}) catch return null;
    defer d.close(sys.io());
    const text = d.readFileAlloc(sys.io(), name, alloc, .limited(max_file_bytes)) catch return null;
    if (text.len == 0) {
        alloc.free(text);
        return null;
    }
    return text;
}

/// The line written after a pane's history, so it reads as earlier output:
/// dim, with when it was saved (`when`, such as "Dec 7 14:05"). It starts on
/// a new line and leaves the cursor at the start of the next one.
pub fn footer(buf: []u8, when: []const u8) []const u8 {
    if (when.len == 0) return "\x1b[0m\r\n\x1b[2m── earlier output ──\x1b[0m\r\n";
    return std.fmt.bufPrint(buf, "\x1b[0m\r\n\x1b[2m── earlier output, saved {s} ──\x1b[0m\r\n", .{when}) catch
        "\x1b[0m\r\n\x1b[2m── earlier output ──\x1b[0m\r\n";
}

const testing = std.testing;

test "dir: under XDG_STATE_HOME, else ~/.local/state, one folder per project" {
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    const one = dir(&a, "/st", "/home/me", "/p/one").?;
    try testing.expect(std.mem.startsWith(u8, one, "/st/roost/screens/"));
    const other = dir(&b, "/st", "/home/me", "/p/two").?;
    try testing.expect(!std.mem.eql(u8, one, other));
    try testing.expect(std.mem.startsWith(u8, dir(&a, "", "/home/me", "/p/one").?, "/home/me/.local/state/roost/screens/"));
    try testing.expect(dir(&a, null, null, "/p/one") == null);
    try testing.expect(dir(&a, "/st", null, "") == null);
}

test "keeps: only Shell panes" {
    try testing.expect(keeps(.shell));
    try testing.expect(!keeps(.git));
    try testing.expect(!keeps(.agent));
    try testing.expect(!keeps(.scratchpad));
}

test "save and load: by place and role, private, and gone after clear" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try sys.realpath(tmp.dir, ".", &root_buf);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/screens/abc", .{root});

    var name_buf: [32]u8 = undefined;
    try save(path, fileName(&name_buf, 1, .shell).?, "\x1b[31mhi\x1b[0m");

    const got = load(testing.allocator, path, 1, .shell).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\x1b[31mhi\x1b[0m", got);
    // Another place, or the same place with another role, has none.
    try testing.expect(load(testing.allocator, path, 0, .shell) == null);
    try testing.expect(load(testing.allocator, path, 1, .git) == null);

    const st = try std.Io.Dir.cwd().statFile(sys.io(), path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), st.permissions.toMode() & 0o777);
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrint(&file_buf, "{s}/1-shell.vt", .{path});
    const fst = try std.Io.Dir.cwd().statFile(sys.io(), file, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), fst.permissions.toMode() & 0o777);

    clear(path);
    try testing.expect(load(testing.allocator, path, 1, .shell) == null);
    clear(path); // already gone
}

test "footer: dim, on its own line, with the time when there is one" {
    var buf: [128]u8 = undefined;
    const f = footer(&buf, "Dec 7 14:05");
    try testing.expect(std.mem.startsWith(u8, f, "\x1b[0m\r\n"));
    try testing.expect(std.mem.indexOf(u8, f, "saved Dec 7 14:05") != null);
    try testing.expect(std.mem.endsWith(u8, f, "\r\n"));
    try testing.expect(std.mem.indexOf(u8, footer(&buf, ""), "saved") == null);
}
