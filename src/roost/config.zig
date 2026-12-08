//! Roost user configuration — a tiny `key = value` text file at
//! `<xdg-config>/roost/config`.
//!
//! ADDITIVE and entirely our own. This is NOT Ghostty's config (the embedded
//! Surfaces still read `~/.config/ghostty/config` for terminal/font/theme); it
//! holds only Roost-level UI settings. One flat namespace, `#` line comments,
//! whitespace-insensitive around `=`, booleans accept true/false/1/0/yes/no/
//! on/off. Unknown keys are warned-and-ignored so an older binary tolerates a
//! newer file. The settings UI (`app.zig`) reads/writes this same file via
//! `load`/`save`.

const std = @import("std");
const sys = @import("core/sys.zig");
const process_env = @import("process_env.zig");
const Allocator = std.mem.Allocator;
const internal_os = @import("../os/main.zig");

const log = std.log.scoped(.roost_config);

/// The `session-server` setting's default. A saved file holds the line only
/// when it differs, so it keeps your choice when the default changes.
const session_server_default = true;

pub const Config = struct {
    alloc: Allocator,

    /// The agent program the Agent pane runs (default `claude`). `$ROOST_AGENT`
    /// still overrides this at launch. NUL-terminated. The default is a static
    /// literal (not heap-owned); once replaced from the file or Settings it's an
    /// owned dup — `agent_owned` tracks which, so `deinit`/`setAgent` only free
    /// the owned form (freeing the literal would be UB).
    agent: [:0]const u8 = "claude",
    agent_owned: bool = false,
    /// Focus a pane when the pointer enters it (Hyprland-style). Default on;
    /// the Ctrl+Shift+M toggle / header button / Settings switch all persist here.
    focus_follows_mouse: bool = true,
    /// Show the per-pane role title (the small header label above each pane).
    /// Default on; the Settings switch toggles it live across all panes.
    show_pane_titles: bool = true,
    /// Play a sound on agent events (done / needs-input). Default off so a fresh
    /// install is quiet; pairs with the silent `gio.Notification` in `ipc.zig`.
    audio_notifications: bool = false,
    /// Persist the scratchpad pane's contents to its file (load on open, autosave
    /// on edit). Default on.
    scratchpad_autosave: bool = true,
    /// Optional explicit scratchpad file path (owned). When null the path is
    /// per-project: `<project>/.roost/scratchpad.md` (see `scratchpadPathFor`).
    /// Set this to share one scratchpad across all projects instead.
    scratchpad_override: ?[]const u8 = null,
    /// Scratchpad editor font family, applied as CSS (e.g. "JetBrains Mono").
    /// null → the default `monospace`. Owned.
    scratchpad_font_family: ?[]const u8 = null,
    /// Scratchpad editor font size in points. null → inherit the GTK default.
    scratchpad_font_size: ?u8 = null,
    /// Run Agent, Shell and Editor panes in the session server, so they keep
    /// running through a reload or a crash of the window
    /// (docs/session-server.md). On by default. Read at startup; turning it
    /// off takes effect once the window quits (`session_client.claim`).
    session_server: bool = session_server_default,

    /// Load the config, applying file overrides on top of the defaults. Never
    /// fails: a missing/unreadable file yields the defaults. The returned Config
    /// owns its heap strings and must be `deinit`'d.
    pub fn load(alloc: Allocator) Config {
        // `agent` defaults to the static literal (agent_owned = false); no eager
        // dupe, so there's no OOM path that could store an unowned literal into an
        // "owned" field. `parse`/`setAgent` replace it with an owned dup if set.
        var cfg: Config = .{ .alloc = alloc };

        const path = configPath(alloc) catch return cfg;
        defer alloc.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(sys.io(), path, alloc, .limited(64 * 1024)) catch |err| {
            if (err != error.FileNotFound) log.warn("could not read config '{s}' err={}", .{ path, err });
            return cfg;
        };
        defer alloc.free(bytes);

        cfg.parse(bytes);
        log.info("config: agent='{s}' focus_follows_mouse={} show_pane_titles={} audio_notifications={} scratchpad_autosave={} scratchpad_override='{s}' scratchpad_font='{s}' scratchpad_font_size={?d}", .{
            cfg.agent,                                      cfg.focus_follows_mouse,
            cfg.show_pane_titles,                           cfg.audio_notifications,
            cfg.scratchpad_autosave,                        cfg.scratchpad_override orelse "(per-project)",
            cfg.scratchpad_font_family orelse "(monospace)", cfg.scratchpad_font_size,
        });
        return cfg;
    }

    pub fn deinit(self: *Config) void {
        if (self.agent_owned) self.alloc.free(self.agent);
        if (self.scratchpad_override) |o| self.alloc.free(o);
        if (self.scratchpad_font_family) |f| self.alloc.free(f);
        self.* = undefined;
    }

    /// The effective scratchpad file for `project_path`: the explicit
    /// `scratchpad_override` if set, else `<project>/.roost/scratchpad.md`. Returns
    /// null (no persistence) when there is no override AND no project. Caller owns
    /// the result.
    pub fn scratchpadPathFor(self: *const Config, alloc: Allocator, project_path: []const u8) ?[]u8 {
        if (self.scratchpad_override) |o| return alloc.dupe(u8, o) catch null;
        if (project_path.len == 0) return null;
        return std.fs.path.join(alloc, &.{ project_path, ".roost", "scratchpad.md" }) catch null;
    }

    /// Replace `agent` with an owned NUL-terminated copy of `new_agent`, freeing
    /// the previous value. No-op on empty input or OOM. Used by the settings UI.
    pub fn setAgent(self: *Config, new_agent: []const u8) void {
        const trimmed = std.mem.trim(u8, new_agent, " \t");
        if (trimmed.len == 0) return;
        const dup = self.alloc.dupeSentinel(u8, trimmed, 0) catch return;
        if (self.agent_owned) self.alloc.free(self.agent);
        self.agent = dup;
        self.agent_owned = true;
    }

    /// Set (or clear) the explicit scratchpad override. An empty value clears it
    /// → back to the per-project default. A non-empty value is stored resolved
    /// (`~` + relative expanded). Frees any previous override. Used by the
    /// settings UI before `save`.
    pub fn setScratchpadPath(self: *Config, new_path: []const u8) void {
        const trimmed = std.mem.trim(u8, new_path, " \t");
        if (trimmed.len == 0) {
            if (self.scratchpad_override) |o| self.alloc.free(o);
            self.scratchpad_override = null;
            return;
        }
        const resolved = resolvePath(self.alloc, trimmed) orelse return;
        if (self.scratchpad_override) |o| self.alloc.free(o);
        self.scratchpad_override = resolved;
    }

    /// Set (or clear) the scratchpad font family. Empty → null (default
    /// monospace). Frees any previous value. Used by the settings UI.
    pub fn setScratchFontFamily(self: *Config, new_family: []const u8) void {
        const trimmed = std.mem.trim(u8, new_family, " \t");
        if (trimmed.len == 0) {
            if (self.scratchpad_font_family) |f| self.alloc.free(f);
            self.scratchpad_font_family = null;
            return;
        }
        const dup = self.alloc.dupe(u8, trimmed) catch return;
        if (self.scratchpad_font_family) |f| self.alloc.free(f);
        self.scratchpad_font_family = dup;
    }

    /// Set (or clear) the scratchpad font size (points). Empty or unparseable or
    /// zero → null (inherit the GTK default). Used by the settings UI.
    pub fn setScratchFontSize(self: *Config, new_size: []const u8) void {
        const trimmed = std.mem.trim(u8, new_size, " \t");
        if (trimmed.len == 0) {
            self.scratchpad_font_size = null;
            return;
        }
        const v = std.fmt.parseInt(u8, trimmed, 10) catch return;
        self.scratchpad_font_size = if (v == 0) null else v;
    }

    fn parse(self: *Config, bytes: []const u8) void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
                log.warn("ignoring malformed config line '{s}'", .{line});
                continue;
            };
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            self.setKV(key, val);
        }
    }

    fn setKV(self: *Config, key: []const u8, val: []const u8) void {
        if (std.mem.eql(u8, key, "agent")) {
            self.setAgent(val);
        } else if (std.mem.eql(u8, key, "focus-follows-mouse")) {
            self.focus_follows_mouse = parseBool(val) orelse self.focus_follows_mouse;
        } else if (std.mem.eql(u8, key, "show-pane-titles")) {
            self.show_pane_titles = parseBool(val) orelse self.show_pane_titles;
        } else if (std.mem.eql(u8, key, "audio-notifications")) {
            self.audio_notifications = parseBool(val) orelse self.audio_notifications;
        } else if (std.mem.eql(u8, key, "scratchpad-autosave")) {
            self.scratchpad_autosave = parseBool(val) orelse self.scratchpad_autosave;
        } else if (std.mem.eql(u8, key, "scratchpad-path")) {
            self.setScratchpadPath(val);
        } else if (std.mem.eql(u8, key, "scratchpad-font-family")) {
            self.setScratchFontFamily(val);
        } else if (std.mem.eql(u8, key, "scratchpad-font-size")) {
            self.setScratchFontSize(val);
        } else if (std.mem.eql(u8, key, "session-server")) {
            self.session_server = parseBool(val) orelse self.session_server;
        } else {
            log.warn("unknown config key '{s}'", .{key});
        }
    }

    /// Serialize the current values to the config file (creating the dir). Best-
    /// effort: logs and returns on error so a failed save never crashes the UI.
    pub fn save(self: *const Config) void {
        self.saveImpl() catch |err| log.warn("could not save config err={}", .{err});
    }

    fn saveImpl(self: *const Config) !void {
        const path = try configPath(self.alloc);
        defer self.alloc.free(path);
        if (std.fs.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(sys.io(), dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        }

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.alloc);
        try buf.appendSlice(self.alloc, "# Roost configuration (key = value). Edit here or via Settings.\n\n");
        try buf.print(self.alloc, "agent = {s}\n", .{self.agent});
        try buf.print(self.alloc, "focus-follows-mouse = {s}\n", .{boolStr(self.focus_follows_mouse)});
        try buf.print(self.alloc, "show-pane-titles = {s}\n", .{boolStr(self.show_pane_titles)});
        try buf.print(self.alloc, "audio-notifications = {s}\n", .{boolStr(self.audio_notifications)});
        try buf.print(self.alloc, "scratchpad-autosave = {s}\n", .{boolStr(self.scratchpad_autosave)});
        // Empty = per-project default (<project>/.roost/scratchpad.md).
        try buf.print(self.alloc, "scratchpad-path = {s}\n", .{self.scratchpad_override orelse ""});
        // Empty = default monospace.
        try buf.print(self.alloc, "scratchpad-font-family = {s}\n", .{self.scratchpad_font_family orelse ""});
        // Empty = inherit the GTK default size.
        if (self.scratchpad_font_size) |sz| {
            try buf.print(self.alloc, "scratchpad-font-size = {d}\n", .{sz});
        } else {
            try buf.appendSlice(self.alloc, "scratchpad-font-size = \n");
        }
        // Written only when it isn't the default (`session_server_default`).
        if (self.session_server != session_server_default)
            try buf.print(self.alloc, "session-server = {s}\n", .{boolStr(self.session_server)});

        // Write atomically (temp + rename) so a torn write — crash, power loss,
        // or ENOSPC mid-write — can't truncate the live config and silently
        // revert every setting to defaults on the next launch.
        const tmp = try std.fmt.allocPrint(self.alloc, "{s}.tmp", .{path});
        defer self.alloc.free(tmp);
        errdefer std.Io.Dir.cwd().deleteFile(sys.io(), tmp) catch {};
        try std.Io.Dir.cwd().writeFile(sys.io(), .{ .sub_path = tmp, .data = buf.items });
        try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, sys.io());
        log.info("saved config ({d} bytes)", .{buf.items.len});
    }
};

fn boolStr(b: bool) []const u8 {
    return if (b) "true" else "false";
}

/// Parse a boolean from the common spellings; null if unrecognized (caller
/// keeps the existing value).
fn parseBool(v: []const u8) ?bool {
    const t = [_][]const u8{ "true", "1", "yes", "on" };
    const f = [_][]const u8{ "false", "0", "no", "off" };
    for (t) |s| if (std.ascii.eqlIgnoreCase(v, s)) return true;
    for (f) |s| if (std.ascii.eqlIgnoreCase(v, s)) return false;
    return null;
}

/// Resolve a user-supplied path to an owned absolute path: expand a leading
/// `~/` to $HOME, leave already-absolute paths as-is, and make relative paths
/// absolute against the cwd. Returns null on OOM.
fn resolvePath(alloc: Allocator, path: []const u8) ?[]const u8 {
    // Expand a leading `~/`. With $HOME unset there's no shell to do it, so treat
    // the remainder as cwd-relative rather than duping the literal `~/…` (which
    // would be used verbatim as a real path → a directory literally named "~").
    var rel = path;
    if (std.mem.startsWith(u8, path, "~/")) {
        if (sys.getenv("HOME")) |home| {
            return std.fs.path.join(alloc, &.{ home, path[2..] }) catch null;
        }
        rel = path[2..];
    }
    if (std.fs.path.isAbsolute(rel)) return alloc.dupe(u8, rel) catch null;
    // Relative: make absolute against the cwd (fall back to the raw path).
    const cwd = std.Io.Dir.cwd().realPathFileAlloc(sys.io(), ".", alloc) catch return alloc.dupe(u8, rel) catch null;
    defer alloc.free(cwd);
    return std.fs.path.join(alloc, &.{ cwd, rel }) catch alloc.dupe(u8, rel) catch null;
}

/// `<xdg-config>/roost/config`. Caller frees.
fn configPath(alloc: Allocator) ![]u8 {
    const dir = try process_env.configDir(alloc);
    defer alloc.free(dir);
    return std.fs.path.join(alloc, &.{ dir, "config" });
}
