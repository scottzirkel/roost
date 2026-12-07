//! Suggested actions: the scripts a project already has, in its
//! `package.json`, `composer.json`, `Makefile` or `justfile`, as commands the
//! action menu can run or save as wired actions.
//!
//! Reading never fails: a missing or malformed file adds nothing. Saving
//! appends one entry to `<project>/.roost/actions.json` as text, so the rest
//! of the file stays exactly as written, fields Roost doesn't know included.
//!
//! Suggestions are never runnable by label (`roost run`) and never run on
//! their own: they run only when you pick one, until you save it.

const std = @import("std");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

/// One script found in a project's files.
pub const Script = struct {
    /// The file it came from, as named on disk: "package.json", "Makefile".
    file: []const u8,
    /// Its name in that file: "test", "build:prod".
    name: []const u8,
    /// The shell command that runs it from the project root.
    command: []const u8,
};

/// The most bytes read from one file, and the most scripts taken from one.
/// A generated Makefile can hold hundreds of targets nobody runs by hand.
const max_file_bytes = 256 * 1024;
pub const max_per_file = 40;

/// Make's own search order, and the names `just` finds.
const makefile_names = [_][]const u8{ "GNUmakefile", "makefile", "Makefile" };
const justfile_names = [_][]const u8{ "justfile", "Justfile", ".justfile", "JUSTFILE" };

/// Every script in the project at `project`, in the order package.json,
/// composer.json, Makefile, justfile, each in its file's own order.
/// Everything is allocated in `arena`.
pub fn find(arena: Allocator, project: []const u8) []const Script {
    if (project.len == 0) return &.{};
    var dir = std.Io.Dir.cwd().openDir(sys.io(), project, .{}) catch return &.{};
    defer dir.close(sys.io());

    var all: std.ArrayListUnmanaged(Script) = .empty;
    if (readFile(arena, dir, "package.json")) |bytes| {
        const found = fromPackageJson(arena, bytes, packageRunner(arena, dir, bytes)) catch &.{};
        all.appendSlice(arena, found) catch {};
    }
    if (readFile(arena, dir, "composer.json")) |bytes| {
        const found = fromComposerJson(arena, bytes) catch &.{};
        all.appendSlice(arena, found) catch {};
    }
    for (makefile_names) |name| {
        const bytes = readFile(arena, dir, name) orelse continue;
        const found = fromMakefile(arena, name, bytes) catch &.{};
        all.appendSlice(arena, found) catch {};
        break;
    }
    for (justfile_names) |name| {
        const bytes = readFile(arena, dir, name) orelse continue;
        const found = fromJustfile(arena, name, bytes) catch &.{};
        all.appendSlice(arena, found) catch {};
        break;
    }
    return all.items;
}

fn readFile(arena: Allocator, dir: std.Io.Dir, name: []const u8) ?[]const u8 {
    return dir.readFileAlloc(sys.io(), name, arena, .limited(max_file_bytes)) catch null;
}

/// The scripts no saved action runs already, matched by command.
pub fn unsaved(arena: Allocator, scripts: []const Script, saved_commands: []const []const u8) Allocator.Error![]const Script {
    var out: std.ArrayListUnmanaged(Script) = .empty;
    for (scripts) |s| {
        const taken = for (saved_commands) |c| {
            if (std.mem.eql(u8, std.mem.trim(u8, c, " \t\r\n"), s.command)) break true;
        } else false;
        if (!taken) try out.append(arena, s);
    }
    return out.items;
}

// --- package.json ----------------------------------------------------------

/// The package manager a JavaScript project uses: its lockfile says, then
/// package.json's `packageManager` field, else npm.
fn packageRunner(arena: Allocator, dir: std.Io.Dir, package_json: []const u8) []const u8 {
    const lockfiles = [_]struct { file: []const u8, runner: []const u8 }{
        .{ .file = "pnpm-lock.yaml", .runner = "pnpm" },
        .{ .file = "yarn.lock", .runner = "yarn" },
        .{ .file = "bun.lock", .runner = "bun" },
        .{ .file = "bun.lockb", .runner = "bun" },
        .{ .file = "package-lock.json", .runner = "npm" },
    };
    for (lockfiles) |l| {
        dir.access(sys.io(), l.file, .{}) catch continue;
        return l.runner;
    }
    const root = parseObject(arena, package_json) orelse return "npm";
    const field = root.get("packageManager") orelse return "npm";
    if (field != .string) return "npm";
    for ([_][]const u8{ "pnpm", "yarn", "bun" }) |r| {
        if (std.mem.startsWith(u8, field.string, r) and
            (field.string.len == r.len or field.string[r.len] == '@')) return r;
    }
    return "npm";
}

/// Scripts the package manager runs by itself, around installs and
/// publishing, rather than ones you run by name.
const npm_lifecycle = [_][]const u8{
    "preinstall",     "install",    "postinstall", "prepublish", "preprepare",
    "prepare",        "postprepare", "prepublishOnly", "prepack", "postpack",
    "publish",        "postpublish", "preversion", "version",    "postversion",
    "dependencies",   "preuninstall", "uninstall", "postuninstall",
};

/// The `scripts` of a package.json, each run with `runner` ("npm", "pnpm"…).
/// Skips lifecycle scripts, and `pre<name>` / `post<name>` when `<name>` is
/// a script too: the package manager runs those around it.
pub fn fromPackageJson(arena: Allocator, bytes: []const u8, runner: []const u8) Allocator.Error![]const Script {
    const root = parseObject(arena, bytes) orelse return &.{};
    const scripts_v = root.get("scripts") orelse return &.{};
    if (scripts_v != .object) return &.{};
    const scripts = scripts_v.object;

    var out: std.ArrayListUnmanaged(Script) = .empty;
    var it = scripts.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        if (e.value_ptr.* != .string or name.len == 0) continue;
        if (isOneOf(name, &npm_lifecycle)) continue;
        if (wrapsScript(name, "pre", scripts) or wrapsScript(name, "post", scripts)) continue;
        const command = try std.fmt.allocPrint(arena, "{s} run {s}", .{ runner, try shellWord(arena, name) });
        try out.append(arena, .{ .file = "package.json", .name = name, .command = command });
        if (out.items.len >= max_per_file) break;
    }
    return out.items;
}

fn wrapsScript(name: []const u8, prefix: []const u8, scripts: std.json.ObjectMap) bool {
    if (!std.mem.startsWith(u8, name, prefix) or name.len == prefix.len) return false;
    return scripts.contains(name[prefix.len..]);
}

// --- composer.json ---------------------------------------------------------

/// The `scripts` of a composer.json, run with `composer run-script`. Skips
/// Composer's event hooks (`pre-install-cmd`, `post-autoload-dump` and the
/// rest), which all start with `pre-` or `post-`.
pub fn fromComposerJson(arena: Allocator, bytes: []const u8) Allocator.Error![]const Script {
    const root = parseObject(arena, bytes) orelse return &.{};
    const scripts_v = root.get("scripts") orelse return &.{};
    if (scripts_v != .object) return &.{};

    var out: std.ArrayListUnmanaged(Script) = .empty;
    var it = scripts_v.object.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        if (name.len == 0) continue;
        if (e.value_ptr.* != .string and e.value_ptr.* != .array) continue;
        if (std.mem.startsWith(u8, name, "pre-") or std.mem.startsWith(u8, name, "post-")) continue;
        const command = try std.fmt.allocPrint(arena, "composer run-script {s}", .{try shellWord(arena, name)});
        try out.append(arena, .{ .file = "composer.json", .name = name, .command = command });
        if (out.items.len >= max_per_file) break;
    }
    return out.items;
}

fn parseObject(arena: Allocator, bytes: []const u8) ?std.json.ObjectMap {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return null;
    return if (v == .object) v.object else null;
}

// --- Makefile --------------------------------------------------------------

/// Make's directives: a line starting with one isn't a rule.
const make_directives = [_][]const u8{
    "include", "-include", "sinclude", "override", "export", "unexport", "vpath",
    "ifeq",    "ifneq",    "ifdef",    "ifndef",   "else",   "endif",    "undefine",
    "private",
};

/// The targets of a Makefile, run with `make <target>`, in file order.
/// Skips recipe lines, variable assignments, `define` blocks, pattern rules
/// (`%`), special targets like `.PHONY`, targets built from variables, and
/// file targets (a name with a `.` or `/`, like `main.o`).
pub fn fromMakefile(arena: Allocator, file: []const u8, bytes: []const u8) Allocator.Error![]const Script {
    var out: std.ArrayListUnmanaged(Script) = .empty;
    var in_define = false;
    var continued = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        // A line after one ending in a backslash continues it.
        const was_continued = continued;
        continued = endsWithBackslash(line);
        if (was_continued) continue;
        if (line.len == 0 or line[0] == '\t') continue; // recipe line

        const text = std.mem.trim(u8, stripMakeComment(line), " \t");
        if (text.len == 0) continue;
        var words = std.mem.tokenizeAny(u8, text, " \t");
        const first = words.next() orelse continue;
        const second = words.next() orelse "";
        if (in_define) {
            if (std.mem.eql(u8, first, "endef")) in_define = false;
            continue;
        }
        if (std.mem.eql(u8, first, "define") or std.mem.eql(u8, second, "define")) {
            in_define = true;
            continue;
        }
        if (isOneOf(first, &make_directives)) continue;

        const colon = colonOutsideRefs(text) orelse continue;
        // `FOO = a:b`, `FOO ?= x`: an assignment with a colon in its value.
        if (std.mem.indexOfScalar(u8, text[0..colon], '=') != null) continue;
        const after = text[colon + 1 ..];
        // `FOO := x`, `FOO ::= x`, `FOO :::= x`.
        if (std.mem.startsWith(u8, after, "=") or std.mem.startsWith(u8, after, ":=") or
            std.mem.startsWith(u8, after, "::=")) continue;

        var targets = std.mem.tokenizeAny(u8, text[0..colon], " \t");
        while (targets.next()) |name| {
            if (!plainTarget(name) or hasName(out.items, name)) continue;
            const command = try std.fmt.allocPrint(arena, "make {s}", .{name});
            try out.append(arena, .{ .file = file, .name = name, .command = command });
            if (out.items.len >= max_per_file) return out.items;
        }
    }
    return out.items;
}

/// A line ends in a backslash that isn't itself escaped.
fn endsWithBackslash(line: []const u8) bool {
    var n: usize = 0;
    var i = line.len;
    while (i > 0 and line[i - 1] == '\\') : (i -= 1) n += 1;
    return n % 2 == 1;
}

/// `line` up to its comment, if any. Make has no quoting, only `\#`.
fn stripMakeComment(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\') {
            i += 1;
            continue;
        }
        if (line[i] == '#') return line[0..i];
    }
    return line;
}

/// The first `:` outside `$(...)` and `${...}`.
fn colonOutsideRefs(text: []const u8) ?usize {
    var depth: usize = 0;
    for (text, 0..) |c, i| switch (c) {
        '(', '{' => if (depth > 0 or (i > 0 and text[i - 1] == '$')) {
            depth += 1;
        },
        ')', '}' => depth -|= 1,
        ':' => if (depth == 0) return i,
        else => {},
    };
    return null;
}

/// A target you'd run by name: letters, digits, `_` and `-`, not starting
/// with `-`.
fn plainTarget(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-') return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

// --- justfile --------------------------------------------------------------

/// The recipes of a justfile, run with `just <recipe>`, in file order.
/// Skips private recipes (a leading `_`, or `[private]`), and recipes that
/// need arguments, since running them bare would fail.
pub fn fromJustfile(arena: Allocator, file: []const u8, bytes: []const u8) Allocator.Error![]const Script {
    var out: std.ArrayListUnmanaged(Script) = .empty;
    // Set by a `[private]` attribute line, for the recipe it comes before.
    var private_next = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') continue; // recipe body
        if (line[0] == '#') continue; // comment or doc comment

        // Attributes: `[private]`, `[group('x'), private]`, one or more,
        // alone on a line or before the recipe.
        while (line.len > 0 and line[0] == '[') {
            const close = std.mem.indexOfScalar(u8, line, ']') orelse break;
            var items = std.mem.splitScalar(u8, line[1..close], ',');
            while (items.next()) |item| {
                if (std.mem.eql(u8, std.mem.trim(u8, item, " \t"), "private")) private_next = true;
            }
            line = std.mem.trimStart(u8, line[close + 1 ..], " \t");
        }
        if (line.len == 0) continue;
        defer private_next = false;

        const recipe = justRecipe(line) orelse continue;
        if (recipe.name[0] == '_' or private_next or recipe.needs_args) continue;
        if (hasName(out.items, recipe.name)) continue;
        const command = try std.fmt.allocPrint(arena, "just {s}", .{recipe.name});
        try out.append(arena, .{ .file = file, .name = recipe.name, .command = command });
        if (out.items.len >= max_per_file) break;
    }
    return out.items;
}

const JustRecipe = struct { name: []const u8, needs_args: bool };

/// The recipe a justfile line starts, or null for anything else: an
/// assignment (`x := y`), `alias`, `set`, `import`, `mod` or `export`.
fn justRecipe(line: []const u8) ?JustRecipe {
    var rest = line;
    if (rest[0] == '@') rest = rest[1..];
    var n: usize = 0;
    while (n < rest.len and (std.ascii.isAlphanumeric(rest[n]) or rest[n] == '_' or rest[n] == '-')) n += 1;
    if (n == 0 or std.ascii.isDigit(rest[0]) or rest[0] == '-') return null;
    const name = rest[0..n];

    // The header's `:` sits after the parameters, outside their quoted or
    // bracketed default values.
    const params = rest[n..];
    var quote: u8 = 0;
    var depth: usize = 0;
    const colon = for (params, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '\'', '"', '`' => quote = c,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ':' => if (depth == 0) break i,
            else => {},
        }
    } else return null;
    // `x := y`, and `alias`, `set` and `export` lines, which all assign.
    if (colon + 1 < params.len and params[colon + 1] == '=') return null;

    // A parameter needs an argument unless it has a default (`x='a'`) or is
    // a `*` variadic one, which takes zero or more.
    var needs_args = false;
    var p: usize = 0;
    const plist = params[0..colon];
    while (p < plist.len) {
        while (p < plist.len and (plist[p] == ' ' or plist[p] == '\t')) p += 1;
        if (p >= plist.len) break;
        const start = p;
        var has_default = false;
        quote = 0;
        depth = 0;
        while (p < plist.len) : (p += 1) {
            const c = plist[p];
            if (quote != 0) {
                if (c == quote) quote = 0;
                continue;
            }
            switch (c) {
                '\'', '"', '`' => quote = c,
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => depth -|= 1,
                '=' => has_default = true,
                ' ', '\t' => if (depth == 0) break,
                else => {},
            }
        }
        if (!has_default and plist[start] != '*') needs_args = true;
    }
    return .{ .name = name, .needs_args = needs_args };
}

// --- Shared helpers --------------------------------------------------------

fn isOneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn hasName(scripts: []const Script, name: []const u8) bool {
    for (scripts) |s| if (std.mem.eql(u8, s.name, name)) return true;
    return false;
}

/// `word` as one shell word: bare when it's safe, else single-quoted.
fn shellWord(arena: Allocator, word: []const u8) Allocator.Error![]const u8 {
    const safe = for (word) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_-.:/@%+=,", c) == null) break false;
    } else word.len > 0;
    if (safe) return word;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.append(arena, '\'');
    for (word) |c| {
        if (c == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, c);
    }
    try out.append(arena, '\'');
    return out.items;
}

// --- Saving a suggestion as an action --------------------------------------

/// What gets written for a saved suggestion.
pub const Entry = struct {
    label: []const u8,
    command: []const u8,
    /// Send a failed run's output to the agent (`"on_failure": "agent"`),
    /// as for tests. Otherwise every run notifies.
    failure_to_agent: bool = false,
};

/// The entry to save for `script`: labeled by its name, or by its name and
/// file ("test (Makefile)") when an action already has that label, since a
/// project action replaces any of yours with the same label. Null when both
/// are taken. A test script sends its failures to the agent.
pub fn entryFor(arena: Allocator, script: Script, labels: []const []const u8) Allocator.Error!?Entry {
    const long = try std.fmt.allocPrint(arena, "{s} ({s})", .{ script.name, script.file });
    const label = for ([_][]const u8{ script.name, long }) |candidate| {
        const taken = for (labels) |l| {
            if (std.ascii.eqlIgnoreCase(l, candidate)) break true;
        } else false;
        if (!taken) break candidate;
    } else return null;
    return .{
        .label = label,
        .command = script.command,
        .failure_to_agent = isTestScript(script.name),
    };
}

/// A name with a word starting with "test": "test", "tests", "test:unit",
/// "e2e-test". Not "latest".
fn isTestScript(name: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, name, ":-_./ ");
    while (words.next()) |w| {
        if (std.ascii.startsWithIgnoreCase(w, "test")) return true;
    }
    return false;
}

pub const SaveError = error{
    /// The actions file isn't JSON Roost can add to; it's left as it is.
    InvalidActionsFile,
} || Allocator.Error;

/// `existing` (an actions file's text, or null for none) with `entry` added
/// at the end of its `actions` list. Only the added text is new: everything
/// else, unknown fields and formatting included, stays byte for byte.
pub fn addEntry(arena: Allocator, existing: ?[]const u8, entry: Entry) SaveError![]u8 {
    var obj: std.Io.Writer.Allocating = .init(arena);
    writeEntry(&obj.writer, entry) catch return error.OutOfMemory;
    const e = obj.written();

    const text = existing orelse "";
    if (std.mem.trim(u8, text, " \t\r\n").len == 0)
        return std.fmt.allocPrint(arena, "{{ \"actions\": [\n  {s}\n] }}\n", .{e});

    const spots = findSpots(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidActionsFile,
    };
    if (spots.actions) |arr| {
        if (arr.last_start) |start| {
            // After the last action: on the same line when the list is all
            // on one line, else on a new line indented like it.
            const insert = if (sameLine(text, arr.open, start))
                try std.fmt.allocPrint(arena, ", {s}", .{e})
            else
                try std.fmt.allocPrint(arena, ",\n{s}{s}", .{ indentOf(text, start), e });
            return splice(arena, text, arr.last_end, arr.last_end, insert);
        }
        // An empty list: put the entry on its own line inside it.
        const outer = indentOf(text, arr.open);
        const insert = try std.fmt.allocPrint(arena, "\n{s}  {s}\n{s}", .{ outer, e, outer });
        return splice(arena, text, arr.open + 1, arr.close, insert);
    }
    // No `actions` list yet: add one as the object's last member.
    if (spots.last_member) |m| {
        const insert = if (sameLine(text, spots.root_open, m.start))
            try std.fmt.allocPrint(arena, ", \"actions\": [ {s} ]", .{e})
        else blk: {
            const ind = indentOf(text, m.start);
            break :blk try std.fmt.allocPrint(arena, ",\n{s}\"actions\": [\n{s}  {s}\n{s}]", .{ ind, ind, e, ind });
        };
        return splice(arena, text, m.end, m.end, insert);
    }
    const insert = try std.fmt.allocPrint(arena, " \"actions\": [\n  {s}\n] ", .{e});
    return splice(arena, text, spots.root_open + 1, spots.root_close, insert);
}

/// `{ "label": "…", "command": "…" }` on one line, like the README's example.
fn writeEntry(w: *std.Io.Writer, entry: Entry) std.Io.Writer.Error!void {
    try w.print("{{ \"label\": {f}, \"command\": {f}", .{ std.json.fmt(entry.label, .{}), std.json.fmt(entry.command, .{}) });
    if (entry.failure_to_agent) try w.writeAll(", \"on_failure\": \"agent\"");
    try w.writeAll(" }");
}

/// Byte offsets in an actions file, from one pass of the JSON scanner.
const Spots = struct {
    root_open: usize,
    root_close: usize,
    /// The top-level member written last, when there is one.
    last_member: ?struct { start: usize, end: usize } = null,
    actions: ?struct {
        open: usize,
        close: usize,
        last_start: ?usize = null,
        last_end: usize = 0,
    } = null,
};

fn findSpots(arena: Allocator, text: []const u8) !Spots {
    var sc = std.json.Scanner.initCompleteInput(arena, text);
    defer sc.deinit();
    if (try sc.peekNextTokenType() != .object_begin) return error.NotAnObject;
    const root_open = sc.cursor;
    _ = try sc.next();
    var spots: Spots = .{ .root_open = root_open, .root_close = 0 };
    while (true) {
        if (try sc.peekNextTokenType() == .object_end) {
            spots.root_close = sc.cursor;
            _ = try sc.next();
            break;
        }
        const start = sc.cursor;
        const key: []const u8 = switch (try sc.nextAlloc(arena, .alloc_if_needed)) {
            .string => |s| s,
            .allocated_string => |s| s,
            else => return error.SyntaxError,
        };
        if (std.mem.eql(u8, key, "actions")) {
            // A second `actions` makes the file invalid for Roost anyway.
            if (spots.actions != null) return error.DuplicateField;
            if (try sc.peekNextTokenType() != .array_begin) return error.NotAList;
            const open = sc.cursor;
            _ = try sc.next();
            var last_start: ?usize = null;
            var last_end: usize = 0;
            while (try sc.peekNextTokenType() != .array_end) {
                last_start = sc.cursor;
                try sc.skipValue();
                last_end = sc.cursor;
            }
            const close = sc.cursor;
            _ = try sc.next();
            spots.actions = .{ .open = open, .close = close, .last_start = last_start, .last_end = last_end };
        } else try sc.skipValue();
        spots.last_member = .{ .start = start, .end = sc.cursor };
    }
    if (try sc.next() != .end_of_document) return error.SyntaxError;
    return spots;
}

fn sameLine(text: []const u8, a: usize, b: usize) bool {
    const lo = @min(a, b);
    const hi = @max(a, b);
    return std.mem.indexOfScalar(u8, text[lo..hi], '\n') == null;
}

/// The spaces and tabs that start the line holding `pos`.
fn indentOf(text: []const u8, pos: usize) []const u8 {
    const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..pos], '\n')) |i| i + 1 else 0;
    var end = line_start;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
    return text[line_start..end];
}

/// `text` with `text[from..to]` replaced by `insert`.
fn splice(arena: Allocator, text: []const u8, from: usize, to: usize, insert: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(arena, u8, &.{ text[0..from], insert, text[to..] });
}

/// Add `entry` to `<project>/.roost/actions.json`, creating the file and its
/// folder when needed. The file is replaced in one step, so a crash can't
/// leave half of it.
pub fn save(gpa: Allocator, project: []const u8, entry: Entry) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(arena, &.{ project, ".roost", "actions.json" });
    const existing: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(sys.io(), path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const updated = try addEntry(arena, existing, entry);
    const io = sys.io();
    var af = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, updated);
    try af.replace(io);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectNames(scripts: []const Script, names: []const []const u8) !void {
    try testing.expectEqual(names.len, scripts.len);
    for (scripts, names) |s, n| try testing.expectEqualStrings(n, s.name);
}

test "package.json: scripts in order, run by the package manager, hooks skipped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const json =
        \\{ "name": "app", "scripts": {
        \\  "dev": "vite", "pretest": "lint", "test": "vitest",
        \\  "postinstall": "patch-package", "build:prod": "vite build",
        \\  "prefix": "keep me", "odd name": "x", "notastring": 3
        \\} }
    ;
    const s = try fromPackageJson(arena.allocator(), json, "pnpm");
    try expectNames(s, &.{ "dev", "test", "build:prod", "prefix", "odd name" });
    try testing.expectEqualStrings("pnpm run dev", s[0].command);
    try testing.expectEqualStrings("pnpm run build:prod", s[2].command);
    try testing.expectEqualStrings("pnpm run 'odd name'", s[4].command);
    try testing.expectEqualStrings("package.json", s[0].file);

    // No scripts, not an object, or not JSON: nothing.
    try expectNames(try fromPackageJson(arena.allocator(), "{}", "npm"), &.{});
    try expectNames(try fromPackageJson(arena.allocator(), "{\"scripts\": []}", "npm"), &.{});
    try expectNames(try fromPackageJson(arena.allocator(), "not json", "npm"), &.{});
}

test "composer.json: run-script, event hooks skipped, lists allowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const json =
        \\{ "scripts": {
        \\  "post-autoload-dump": "Illuminate\\Foundation\\ComposerScripts::postAutoloadDump",
        \\  "pre-install-cmd": "x",
        \\  "test": ["@php artisan config:clear", "@php artisan test"],
        \\  "lint": "pint --test", "dev": { "not": "a script" }
        \\} }
    ;
    const s = try fromComposerJson(arena.allocator(), json);
    try expectNames(s, &.{ "test", "lint" });
    try testing.expectEqualStrings("composer run-script test", s[0].command);
}

test "Makefile: targets, without assignments, recipes, dot and pattern rules" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const mk =
        "# Build things\n" ++
        "CC := gcc\n" ++
        "FLAGS = -a:b\n" ++
        "PREFIX ?= /usr\n" ++
        "SRCS = a.c \\\n" ++
        "  b.c: c.c\n" ++
        ".PHONY: all test clean\n" ++
        "\n" ++
        "all: build ## the default\n" ++
        "build test: deps\n" ++
        "\t$(CC) -o x main.c\n" ++
        "\techo done: ok\n" ++
        "main.o: main.c\n" ++
        "%.o: %.c\n" ++
        "$(OBJS): config.h\n" ++
        "lint::\n" ++
        "\ttrue\n" ++
        "define RECIPE\n" ++
        "inside: block\n" ++
        "endef\n" ++
        "ifeq ($(OS),Linux)\n" ++
        "linux-only:\n" ++
        "endif\n" ++
        "export PATH := bin:$(PATH)\n" ++
        "build: again\n" ++
        "-bad: x\n" ++
        "dist/app: y\n";
    const s = try fromMakefile(arena.allocator(), "Makefile", mk);
    try expectNames(s, &.{ "all", "build", "test", "lint", "linux-only" });
    try testing.expectEqualStrings("make build", s[1].command);
    try testing.expectEqualStrings("Makefile", s[1].file);
}

test "Makefile: caps the number of targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayListUnmanaged(u8) = .empty;
    for (0..100) |i| try text.appendSlice(a, try std.fmt.allocPrint(a, "t{d}:\n", .{i}));
    const s = try fromMakefile(a, "Makefile", text.items);
    try testing.expectEqual(@as(usize, max_per_file), s.len);
}

test "justfile: recipes, without private ones, assignments or required args" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const just =
        \\set shell := ["bash", "-c"]
        \\set dotenv-load
        \\alias b := build
        \\export RUST_LOG := "info"
        \\version := `git describe`
        \\import 'other.just'
        \\
        \\# Build it
        \\build:
        \\    cargo build
        \\
        \\@test filter='' *args: build
        \\    cargo test {{filter}} {{args}}
        \\
        \\[private]
        \\helper:
        \\    echo hidden
        \\
        \\[group('ci'), private]
        \\ci-helper:
        \\    echo hidden
        \\
        \\_also-hidden:
        \\    echo hidden
        \\
        \\deploy target:
        \\    echo {{target}}
        \\
        \\release +tags:
        \\    echo {{tags}}
        \\
        \\[confirm]
        \\clean dir='a b:c':
        \\    rm -rf {{dir}}
        \\[no-cd] fmt:
        \\    cargo fmt
    ;
    const s = try fromJustfile(arena.allocator(), "justfile", just);
    try expectNames(s, &.{ "build", "test", "clean", "fmt" });
    try testing.expectEqualStrings("just test", s[1].command);
}

test "unsaved: drops scripts a saved action already runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scripts = [_]Script{
        .{ .file = "Makefile", .name = "test", .command = "make test" },
        .{ .file = "Makefile", .name = "lint", .command = "make lint" },
    };
    const left = try unsaved(arena.allocator(), &scripts, &.{ " make test\n", "npm test" });
    try expectNames(left, &.{"lint"});
}

test "entryFor: label by name, else name and file; tests go to the agent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const test_script: Script = .{ .file = "Makefile", .name = "test:unit", .command = "make test:unit" };
    const e = (try entryFor(a, test_script, &.{"Lint"})).?;
    try testing.expectEqualStrings("test:unit", e.label);
    try testing.expect(e.failure_to_agent);

    const lint: Script = .{ .file = "package.json", .name = "lint", .command = "npm run lint" };
    const e2 = (try entryFor(a, lint, &.{"LINT"})).?;
    try testing.expectEqualStrings("lint (package.json)", e2.label);
    try testing.expect(!e2.failure_to_agent);

    try testing.expect(try entryFor(a, lint, &.{ "lint", "lint (package.json)" }) == null);

    for ([_][]const u8{ "test", "Tests", "test:unit", "e2e-test", "run_testing" }) |name|
        try testing.expect(isTestScript(name));
    for ([_][]const u8{ "deploy:latest", "lint", "contest" }) |name|
        try testing.expect(!isTestScript(name));
}

test "addEntry: a new file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try addEntry(arena.allocator(), null, .{ .label = "test", .command = "npm run test", .failure_to_agent = true });
    try testing.expectEqualStrings(
        \\{ "actions": [
        \\  { "label": "test", "command": "npm run test", "on_failure": "agent" }
        \\] }
        \\
    , out);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), out, .{});
}

test "addEntry: appends after the last action, keeping everything else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before =
        \\{
        \\  "future": { "x": [1, 2] },
        \\  "actions": [
        \\    { "label": "Run tests", "command": "composer test",
        \\      "on_success": "notify", "on_failure": "agent", "pin": true },
        \\    {
        \\      "label": "Lint",
        \\      "command": "pint"
        \\    }
        \\  ]
        \\}
        \\
    ;
    const out = try addEntry(a, before, .{ .label = "say \"hi\"", .command = "echo 'hi'" });
    try testing.expectEqualStrings(
        \\{
        \\  "future": { "x": [1, 2] },
        \\  "actions": [
        \\    { "label": "Run tests", "command": "composer test",
        \\      "on_success": "notify", "on_failure": "agent", "pin": true },
        \\    {
        \\      "label": "Lint",
        \\      "command": "pint"
        \\    },
        \\    { "label": "say \"hi\"", "command": "echo 'hi'" }
        \\  ]
        \\}
        \\
    , out);
}

test "addEntry: one-line lists, empty lists, and no list yet" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e: Entry = .{ .label = "b", .command = "make b" };

    try testing.expectEqualStrings(
        \\{ "actions": [ { "label": "a", "command": "x" }, { "label": "b", "command": "make b" } ] }
    , try addEntry(a, "{ \"actions\": [ { \"label\": \"a\", \"command\": \"x\" } ] }", e));

    try testing.expectEqualStrings(
        \\{
        \\  "actions": [
        \\    { "label": "b", "command": "make b" }
        \\  ]
        \\}
    , try addEntry(a, "{\n  \"actions\": []\n}", e));

    try testing.expectEqualStrings(
        \\{
        \\  "other": 1,
        \\  "actions": [
        \\    { "label": "b", "command": "make b" }
        \\  ]
        \\}
    , try addEntry(a, "{\n  \"other\": 1\n}", e));

    try testing.expectEqualStrings(
        \\{ "other": 1, "actions": [ { "label": "b", "command": "make b" } ] }
    , try addEntry(a, "{ \"other\": 1 }", e));

    try testing.expectEqualStrings(
        \\{ "actions": [
        \\  { "label": "b", "command": "make b" }
        \\] }
    , try addEntry(a, "{}", e));

    try testing.expectEqualStrings(
        \\{ "actions": [
        \\  { "label": "b", "command": "make b" }
        \\] }
        \\
    , try addEntry(a, "  \n", e));
}

test "addEntry: refuses a file it can't add to" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e: Entry = .{ .label = "b", .command = "make b" };
    for ([_][]const u8{
        "not json",
        "[1, 2]",
        "{ \"actions\": {} }",
        "{ \"actions\": [] } trailing",
        "{ \"actions\": [], \"actions\": [] }",
        "{ \"actions\": [ ",
    }) |bad| {
        try testing.expectError(error.InvalidActionsFile, addEntry(a, bad, e));
    }
}

test "find and save: reads the project's files, writes .roost/actions.json" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "package.json", .data =
        \\{ "scripts": { "test": "vitest" }, "packageManager": "yarn@4.1.0" }
    });
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "bun.lockb", .data = "" });
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "Makefile", .data = "lint:\n\ttrue\n" });
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "makefile", .data = "other:\n\ttrue\n" });
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = "justfile", .data = "fmt:\n    true\n" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try sys.realpath(tmp.dir, ".", &buf);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const s = find(a, root);
    // make reads `makefile` before `Makefile`; the lockfile beats packageManager.
    try expectNames(s, &.{ "test", "other", "fmt" });
    try testing.expectEqualStrings("bun run test", s[0].command);
    try testing.expectEqualStrings("makefile", s[1].file);

    try save(testing.allocator, root, (try entryFor(a, s[0], &.{})).?);
    try save(testing.allocator, root, (try entryFor(a, s[2], &.{})).?);
    const written = try tmp.dir.readFileAlloc(sys.io(), ".roost/actions.json", a, .limited(4096));
    try testing.expectEqualStrings(
        \\{ "actions": [
        \\  { "label": "test", "command": "bun run test", "on_failure": "agent" },
        \\  { "label": "fmt", "command": "just fmt" }
        \\] }
        \\
    , written);

    // Without a lockfile, packageManager decides.
    try tmp.dir.deleteFile(sys.io(), "bun.lockb");
    try testing.expectEqualStrings("yarn run test", find(a, root)[0].command);

    // A broken actions file is left alone.
    try tmp.dir.writeFile(sys.io(), .{ .sub_path = ".roost/actions.json", .data = "{ oops" });
    try testing.expectError(error.InvalidActionsFile, save(testing.allocator, root, .{ .label = "x", .command = "y" }));
    const kept = try tmp.dir.readFileAlloc(sys.io(), ".roost/actions.json", a, .limited(4096));
    try testing.expectEqualStrings("{ oops", kept);
}
