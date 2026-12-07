//! ScratchpadPane: a non-terminal pane backed by an editable GtkTextView inside
//! a GtkScrolledWindow, with **Typora-style live markdown styling**.
//!
//! It holds project notes and (when given a path) PERSISTS them: contents are
//! loaded on open and autosaved — debounced — as you type. The default file is
//! per-project (`<project>/.roost/scratchpad.md`, resolved by the caller).
//!
//! Live styling: the SAME editable view is restyled on every edit and cursor
//! move (`md.zig` parses the text into spans; we map each to a GtkTextTag).
//! Markdown markers (`#`, `**`, backticks, `> `) are HIDDEN via an `invisible`
//! tag on every line EXCEPT the one the cursor sits in, which reveals them
//! (dimmed) so they stay editable — Typora's "source on the active block". We
//! only ever apply/remove tags; the buffer text is never mutated, so autosave
//! and `copyTextToSend` always see the raw markdown. Tag colors are derived from
//! the live theme — the foreground (`getColor`) for dim/quote text and the
//! system accent color (`themeAccent`, via libadwaita) for headings and inline
//! code — and are re-derived when the accent or light/dark mode changes, so
//! they follow the system theme; the base font comes from a `.roost-scratchpad`
//! CSS class (see app.zig).

const std = @import("std");
const sys = @import("core/sys.zig");
const Allocator = std.mem.Allocator;

const adw = @import("adw");
const gtk = @import("gtk");
const glib = @import("glib");
const gobject = @import("gobject");
const gdk = @import("gdk");
const gio = @import("gio");

const md = @import("md.zig");
const backups = @import("core/backups.zig");
const scratch_sync = @import("core/scratch_sync.zig");

const log = std.log.scoped(.roost_scratch);

/// Coalesce a burst of keystrokes into one write this many ms after the first
/// unsaved change.
const autosave_debounce_ms = 1000;

/// After a change event on the notes file, wait this long before reading it, so
/// an in-place overwrite (truncate, then write) is seen whole and a burst of
/// events costs one read.
const disk_check_delay_ms = 150;

/// PANGO_STYLE_ITALIC. We can't `@import("pango")` (it isn't a wired build
/// module — only adw/gdk/gio/glib/gobject/gtk/xlib are), so for the one enum
/// property we need (`style`) we fetch its GType via Pango's C registration
/// function and build the GValue by hand.
const PANGO_STYLE_ITALIC: c_int = 2;
extern fn pango_style_get_type() usize;

/// Reusable GtkTextTags applied during `restyle`. Created once per buffer
/// (anonymous; we apply them by pointer). The buffer owns them — they die with
/// the text view. The color-bearing ones (`code`/`quote`/`marker_dim`) have
/// their `*-rgba` refreshed each restyle so they track the live theme.
const Tags = struct {
    h1: *gtk.TextTag,
    h2: *gtk.TextTag,
    h3: *gtk.TextTag,
    bold: *gtk.TextTag,
    italic: *gtk.TextTag,
    code: *gtk.TextTag,
    quote: *gtk.TextTag,
    /// invisible=true — hides markers off the cursor line.
    hidden: *gtk.TextTag,
    /// Dim foreground — revealed markers (on the cursor line) and list bullets.
    marker_dim: *gtk.TextTag,
};

pub const ScratchpadPane = struct {
    alloc: Allocator,
    scrolled: *gtk.ScrolledWindow,
    text_view: *gtk.TextView,
    tags: Tags,
    /// Owned persistence path; null disables load/save (e.g. no project).
    path: ?[]u8,
    autosave: bool,
    /// Pending debounced-save GLib source id (0 = none scheduled).
    save_source: c_uint = 0,
    /// Pending theme-change restyle (idle source id, 0 = none scheduled).
    restyle_source: c_uint = 0,
    /// `notify::accent-color` / `notify::dark` handlers on the app-wide
    /// AdwStyleManager, which outlives this pane; disconnected in `destroy`.
    style_handlers: [2]c_ulong = .{ 0, 0 },
    /// Cursor line last styled for; lets `mark-set` skip restyles that don't
    /// change which line reveals its markers. -1 = not yet styled.
    styled_line: c_int = -1,
    /// The bytes last loaded from, or written to, the notes file; null when the
    /// file did not exist. What an outside change is compared against.
    last_disk: ?[]u8 = null,
    /// GIO watch on the notes file, and its `changed` handler id.
    monitor: ?*gio.FileMonitor = null,
    monitor_handler: c_ulong = 0,
    /// Pending debounced disk check (0 = none scheduled).
    check_source: c_uint = 0,
    /// Pending scroll restore after a reload (idle source id, 0 = none).
    scroll_source: c_uint = 0,
    scroll_value: f64 = 0,
    /// True while a reload swaps the buffer text, so it does not count as typing.
    loading: bool = false,

    /// Build the pane. If `path` is non-null and the file exists, its contents
    /// seed the buffer. Signals (autosave + live styling) are wired separately by
    /// `wire` (after the pane reaches its final address), so loading here never
    /// triggers a save or a stale-pointer callback.
    pub fn init(alloc: Allocator, path: ?[]const u8, autosave: bool) ScratchpadPane {
        const text_view = gtk.TextView.new();
        text_view.setEditable(1);
        text_view.setWrapMode(.word_char);
        // Generous internal padding so the notes editor feels like a document,
        // not a cramped terminal.
        text_view.setLeftMargin(18);
        text_view.setRightMargin(18);
        text_view.setTopMargin(16);
        text_view.setBottomMargin(16);
        // Breathing room between lines (and between wrapped rows of one line).
        text_view.setPixelsAboveLines(3);
        text_view.setPixelsBelowLines(3);
        text_view.setPixelsInsideWrap(2);
        // Base font comes from CSS (`.roost-scratchpad`, built from config in
        // app.zig); the default there is monospace, so we drop setMonospace.
        text_view.as(gtk.Widget).addCssClass("roost-scratchpad");
        addTerminalClipboardKeys(text_view);

        const buffer = text_view.getBuffer();
        const tags = buildTags(buffer);

        const owned_path: ?[]u8 = if (path) |p| (alloc.dupe(u8, p) catch null) else null;

        // Load existing contents (if any) before anything is connected.
        var last_disk: ?[]u8 = null;
        if (owned_path) |p| last_disk = loadInto(alloc, buffer, p);

        const scrolled = gtk.ScrolledWindow.new();
        scrolled.setPolicy(.automatic, .automatic);
        scrolled.setChild(text_view.as(gtk.Widget));
        scrolled.as(gtk.Widget).setVexpand(1);
        scrolled.as(gtk.Widget).setHexpand(1);

        // Hold our own ref on the view so `destroy`'s final `saveNow` can still
        // read the buffer: teardown (closeNode/rebuild/window-close) finalizes
        // the widget tree BEFORE Pane.destroy runs, which would otherwise free
        // the buffer out from under that flush. Released in `destroy`.
        _ = text_view.as(gobject.Object).ref();

        return .{
            .alloc = alloc,
            .scrolled = scrolled,
            .text_view = text_view,
            .tags = tags,
            .path = owned_path,
            .autosave = autosave,
            .last_disk = last_disk,
        };
    }

    /// Copy and paste with the terminal keys too: Ctrl+Shift+C and Ctrl+Shift+V.
    ///
    /// A Roost window holds terminals, so a desktop treats the whole window as
    /// one. Omarchy's universal copy/paste (Super+C, Super+V) then sends a
    /// terminal window Ctrl+Shift+C/V, not Ctrl+C/V, and a GTK text view knows
    /// only the latter. Bound to the view's own `clipboard.*` actions, both
    /// cases of the letter, since Shift can deliver either keyval.
    fn addTerminalClipboardKeys(view: *gtk.TextView) void {
        const ctrl = gtk.ShortcutController.new();
        const keys = [_][2][*:0]const u8{
            .{ "<Control><Shift>c", "clipboard.copy" },
            .{ "<Control><Shift>C", "clipboard.copy" },
            .{ "<Control><Shift>v", "clipboard.paste" },
            .{ "<Control><Shift>V", "clipboard.paste" },
        };
        for (keys) |k| {
            const trigger = gtk.ShortcutTrigger.parseString(k[0]) orelse continue;
            ctrl.addShortcut(gtk.Shortcut.new(trigger, gtk.NamedAction.new(k[1]).as(gtk.ShortcutAction)));
        }
        view.as(gtk.Widget).addController(ctrl.as(gtk.EventController));
    }

    /// Connect signals. MUST be called only once the pane sits at its final
    /// address (it is moved into its Node), so callback user-data points at the
    /// stable ScratchpadPane. Wires live styling (always) + debounced autosave
    /// (only with a path and autosave on), then does an initial styling pass.
    pub fn wire(self: *ScratchpadPane) void {
        const buffer = self.text_view.getBuffer();
        // Live styling: re-render on edits and on cursor movement.
        _ = gtk.TextBuffer.signals.changed.connect(buffer, *ScratchpadPane, onChangedRestyle, self, .{});
        _ = gtk.TextBuffer.signals.mark_set.connect(buffer, *ScratchpadPane, onMarkSet, self, .{});
        // Re-style once realized: `getColor` only yields the real theme color
        // after the widget is in a display, so the loaded text gets correct
        // marker/code colors then.
        _ = gtk.Widget.signals.realize.connect(self.text_view.as(gtk.Widget), *ScratchpadPane, onRealize, self, .{});
        // Re-style when the system accent or light/dark mode changes; otherwise
        // headings keep the old theme's colors until the next edit.
        const sm = adw.StyleManager.getDefault();
        self.style_handlers = .{
            gobject.Object.signals.notify.connect(sm, *ScratchpadPane, onStyleChanged, self, .{ .detail = "accent-color" }),
            gobject.Object.signals.notify.connect(sm, *ScratchpadPane, onStyleChanged, self, .{ .detail = "dark" }),
        };
        // Debounced autosave, only when persisting.
        if (self.path != null and self.autosave) {
            _ = gtk.TextBuffer.signals.changed.connect(buffer, *ScratchpadPane, onChanged, self, .{});
            self.startMonitor();
        }
        // Initial pass so the loaded content shows styled immediately (colors are
        // refined on realize).
        self.restyle();
    }

    /// Write a change still waiting on the autosave debounce, if any. Also
    /// called on quit, which exits without destroying panes (`exitNow`).
    pub fn flush(self: *ScratchpadPane) void {
        if (self.save_source == 0) return;
        _ = glib.Source.remove(self.save_source);
        self.save_source = 0;
        self.saveNow();
    }

    /// Flush any pending change and release resources. Called from `Pane.destroy`
    /// (pane close, layout reset, project switch, clean exit) so the last edits
    /// in the debounce window are never lost.
    pub fn destroy(self: *ScratchpadPane) void {
        const sm = adw.StyleManager.getDefault();
        for (self.style_handlers) |id| {
            if (id != 0) gobject.signalHandlerDisconnect(sm.as(gobject.Object), id);
        }
        if (self.restyle_source != 0) _ = glib.Source.remove(self.restyle_source);
        if (self.check_source != 0) _ = glib.Source.remove(self.check_source);
        if (self.scroll_source != 0) _ = glib.Source.remove(self.scroll_source);
        self.stopMonitor();
        self.flush();
        // Release the keepalive ref taken in `init` (after the final saveNow has
        // read the buffer), letting the view + buffer finalize.
        self.text_view.as(gobject.Object).unref();
        if (self.path) |p| self.alloc.free(p);
        if (self.last_disk) |d| self.alloc.free(d);
        self.* = undefined;
    }

    /// Append `bytes` to the end of the buffer (the wired-actions "→ scratchpad"
    /// route). A separator newline goes first when the buffer is non-empty so
    /// routed output starts on its own line. Inserting emits `changed`, so live
    /// styling + debounced autosave run automatically (no manual call needed).
    pub fn appendText(self: *ScratchpadPane, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const buffer = self.text_view.getBuffer();

        var end: gtk.TextIter = undefined;
        buffer.getEndIter(&end);
        if (buffer.getCharCount() > 0) {
            buffer.insert(&end, "\n", 1);
            buffer.getEndIter(&end); // the prior insert invalidated `end`
        }

        const z = self.alloc.dupeSentinel(u8, bytes, 0) catch return;
        defer self.alloc.free(z);
        buffer.insert(&end, z.ptr, @intCast(bytes.len));

        // Keep the freshly-appended text in view.
        buffer.getEndIter(&end);
        _ = self.text_view.scrollToIter(&end, 0.0, 0, 0.0, 0.0);
    }

    /// The whole buffer: the raw Markdown, as the file would hold it. Owned by
    /// `alloc`; null only when out of memory.
    pub fn readText(self: *ScratchpadPane, alloc: Allocator) ?[]u8 {
        const buffer = self.text_view.getBuffer();
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buffer.getBounds(&start, &end);
        const text = buffer.getText(&start, &end, 1);
        defer glib.free(text);
        return alloc.dupe(u8, std.mem.span(text)) catch null;
    }

    /// Append `bytes` as its own paragraph (`roost scratch append`): a blank
    /// line before it unless the buffer is empty, and a newline after. One
    /// user action, so a single Ctrl+Z takes the whole append back.
    pub fn appendBlock(self: *ScratchpadPane, bytes: []const u8) void {
        const text = std.mem.trimEnd(u8, bytes, "\n");
        if (text.len == 0) return;
        const buffer = self.text_view.getBuffer();

        // How many newlines the buffer already ends with (0, 1, or 2 = enough).
        var tail: usize = 0;
        if (buffer.getCharCount() > 0) {
            var end: gtk.TextIter = undefined;
            buffer.getEndIter(&end);
            while (tail < 2 and end.backwardChar() != 0 and end.getChar() == '\n') tail += 1;
        } else {
            tail = 2;
        }
        const lead = "\n\n"[0 .. 2 - tail];

        const z = std.fmt.allocPrintSentinel(self.alloc, "{s}{s}\n", .{ lead, text }, 0) catch return;
        defer self.alloc.free(z);

        buffer.beginUserAction();
        var end: gtk.TextIter = undefined;
        buffer.getEndIter(&end);
        buffer.insert(&end, z.ptr, @intCast(z.len));
        buffer.endUserAction();

        buffer.getEndIter(&end);
        _ = self.text_view.scrollToIter(&end, 0.0, 0, 0.0, 0.0);
    }

    /// Save the current text as a backup before a replace (see
    /// `core/backups.zig`). Returns the backup's path, owned by `alloc`, or
    /// null when there's nothing to keep: the pane is empty, or has no file.
    pub fn backup(self: *ScratchpadPane, alloc: Allocator) !?[]u8 {
        const path = self.path orelse return null;
        const text = self.readText(alloc) orelse return error.OutOfMemory;
        defer alloc.free(text);
        if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return null;
        const dir = try backups.dirFor(alloc, path);
        defer alloc.free(dir);
        return try backups.save(alloc, dir, text, sys.milliTimestamp());
    }

    /// Swap the whole buffer for `bytes` (`roost scratch replace`), ending in
    /// one newline, or empty it when `bytes` is empty. One user action, so a
    /// single Ctrl+Z brings the old text back.
    pub fn replaceAll(self: *ScratchpadPane, bytes: []const u8) void {
        const text = std.mem.trimEnd(u8, bytes, "\n");
        const z = std.fmt.allocPrintSentinel(self.alloc, "{s}{s}", .{ text, if (text.len > 0) "\n" else "" }, 0) catch return;
        defer self.alloc.free(z);
        const buffer = self.text_view.getBuffer();

        buffer.beginUserAction();
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buffer.getBounds(&start, &end);
        buffer.delete(&start, &end);
        buffer.getEndIter(&end);
        buffer.insert(&end, z.ptr, @intCast(z.len));
        buffer.endUserAction();

        buffer.getStartIter(&start);
        buffer.placeCursor(&start);
        _ = self.text_view.scrollToIter(&start, 0.0, 0, 0.0, 0.0);
    }

    // --- live styling -----------------------------------------------------

    /// Re-derive and re-apply all markdown styling over the whole buffer. Cheap
    /// for a notes-sized document; runs on every edit and on cursor-line change.
    /// Applying/removing tags does not emit `changed`/`mark-set`, so this never
    /// re-enters.
    fn restyle(self: *ScratchpadPane) void {
        const buffer = self.text_view.getBuffer();

        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buffer.getBounds(&start, &end);
        buffer.removeAllTags(&start, &end);

        // include_hidden_chars=1 is REQUIRED: markers currently under the
        // `invisible` tag are otherwise omitted, which would corrupt the parse.
        const c_text = buffer.getText(&start, &end, 1);
        defer glib.free(c_text);
        const text = std.mem.span(c_text);

        // The cursor's line reveals its markers; everything else hides them.
        var cur: gtk.TextIter = undefined;
        buffer.getIterAtMark(&cur, buffer.getInsert());
        const cursor_line = cur.getLine();
        self.styled_line = cursor_line;

        // Refresh theme-derived colors so a light/dark switch is picked up.
        var fg: gdk.RGBA = undefined;
        self.text_view.as(gtk.Widget).getColor(&fg);
        // The system accent color — used to tint headings and inline code so
        // the scratchpad tracks the system theme.
        var accent = themeAccent();
        var dim = fg;
        dim.f_alpha = 0.40;
        var quote_fg = fg;
        quote_fg.f_alpha = 0.65;
        // Inline code gets a faint accent-tinted background (vs. a flat grey).
        var code_bg = accent;
        code_bg.f_alpha = 0.13;
        setRgba(self.tags.h1, "foreground-rgba", &accent);
        setRgba(self.tags.h2, "foreground-rgba", &accent);
        setRgba(self.tags.h3, "foreground-rgba", &accent);
        setRgba(self.tags.marker_dim, "foreground-rgba", &dim);
        setRgba(self.tags.quote, "foreground-rgba", &quote_fg);
        setRgba(self.tags.code, "background-rgba", &code_bg);

        const spans = md.parse(self.alloc, text) catch return;
        defer self.alloc.free(spans);

        for (spans) |sp| {
            var a: gtk.TextIter = undefined;
            var b: gtk.TextIter = undefined;
            buffer.getIterAtOffset(&a, @intCast(sp.start));
            buffer.getIterAtOffset(&b, @intCast(sp.end));
            const tag: *gtk.TextTag = switch (sp.kind) {
                .h1 => self.tags.h1,
                .h2 => self.tags.h2,
                .h3 => self.tags.h3,
                .bold => self.tags.bold,
                .italic => self.tags.italic,
                .code => self.tags.code,
                .quote => self.tags.quote,
                // List bullets stay visible but dimmed (never hidden).
                .list_marker => self.tags.marker_dim,
                // Syntax markers: revealed (dim) on the cursor line, hidden off it.
                .marker => if (a.getLine() == cursor_line) self.tags.marker_dim else self.tags.hidden,
            };
            buffer.applyTag(tag, &a, &b);
        }
    }

    fn onChangedRestyle(_: *gtk.TextBuffer, self: *ScratchpadPane) callconv(.c) void {
        self.restyle();
    }

    fn onMarkSet(_: *gtk.TextBuffer, _: *gtk.TextIter, mark: *gtk.TextMark, self: *ScratchpadPane) callconv(.c) void {
        const buffer = self.text_view.getBuffer();
        if (mark != buffer.getInsert()) return; // ignore selection-bound moves
        var cur: gtk.TextIter = undefined;
        buffer.getIterAtMark(&cur, mark);
        if (cur.getLine() == self.styled_line) return; // same line: nothing reveals/hides
        self.restyle();
    }

    fn onRealize(_: *gtk.Widget, self: *ScratchpadPane) callconv(.c) void {
        self.restyle();
    }

    /// Accent or light/dark change. Restyles from idle rather than right here,
    /// so `getColor` reads the text color after the new stylesheet applies.
    fn onStyleChanged(_: *adw.StyleManager, _: *gobject.ParamSpec, self: *ScratchpadPane) callconv(.c) void {
        if (self.restyle_source != 0) return;
        self.restyle_source = glib.idleAdd(onRestyleIdle, self);
    }

    fn onRestyleIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *ScratchpadPane = @ptrCast(@alignCast(data.?));
        self.restyle_source = 0;
        self.restyle();
        return 0; // G_SOURCE_REMOVE — one-shot.
    }

    // --- autosave ---------------------------------------------------------

    fn onChanged(_: *gtk.TextBuffer, self: *ScratchpadPane) callconv(.c) void {
        // A reload from disk is not typing.
        if (self.loading) return;
        // Debounce: schedule one save per burst; ignore changes while pending.
        if (self.save_source != 0) return;
        self.save_source = glib.timeoutAdd(autosave_debounce_ms, onSaveTimer, self);
    }

    fn onSaveTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *ScratchpadPane = @ptrCast(@alignCast(data.?));
        self.save_source = 0;
        self.saveNow();
        return 0; // G_SOURCE_REMOVE — one-shot.
    }

    fn saveNow(self: *ScratchpadPane) void {
        const path = self.path orelse return;
        const buffer = self.text_view.getBuffer();
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buffer.getBounds(&start, &end);
        const c_text = buffer.getText(&start, &end, 1);
        defer glib.free(c_text);
        const text = std.mem.span(c_text);
        // An outside program may have written the file since we last loaded or
        // saved it. Keep its text as a backup before we overwrite it.
        if (readDisk(self.alloc, path)) |disk| {
            defer self.alloc.free(disk);
            if (scratch_sync.needsBackupBeforeWrite(self.last_disk, disk, text)) {
                if (backups.dirFor(self.alloc, path)) |dir| {
                    defer self.alloc.free(dir);
                    if (backups.save(self.alloc, dir, disk, sys.milliTimestamp())) |b| {
                        defer self.alloc.free(b);
                        log.warn("scratchpad '{s}' changed on disk while it had unsaved typing; old text saved to '{s}'", .{ path, b });
                    } else |err| log.warn("could not back up outside change to '{s}' err={}", .{ path, err });
                } else |_| {}
            }
        }
        writeScratch(self.alloc, path, text) catch |err| {
            log.warn("scratchpad save failed '{s}' err={}", .{ path, err });
            return;
        };
        self.setLastDisk(text);
    }

    fn setLastDisk(self: *ScratchpadPane, text: []const u8) void {
        const copy = self.alloc.dupe(u8, text) catch return;
        if (self.last_disk) |d| self.alloc.free(d);
        self.last_disk = copy;
    }

    // --- outside changes --------------------------------------------------

    fn startMonitor(self: *ScratchpadPane) void {
        const path = self.path orelse return;
        // The watch is on the folder entry, so the folder must exist.
        if (std.fs.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(sys.io(), dir) catch {};
        const z = self.alloc.dupeSentinel(u8, path, 0) catch return;
        defer self.alloc.free(z);
        const file = gio.File.newForPath(z.ptr);
        defer file.as(gobject.Object).unref();
        var gerr: ?*glib.Error = null;
        const mon = file.monitorFile(.{}, null, &gerr) orelse {
            if (gerr) |e| {
                log.warn("cannot watch scratchpad '{s}': {s}", .{ path, e.f_message orelse "?" });
                e.free();
            }
            return;
        };
        self.monitor = mon;
        self.monitor_handler = gio.FileMonitor.signals.changed.connect(mon, *ScratchpadPane, onFileEvent, self, .{});
    }

    fn stopMonitor(self: *ScratchpadPane) void {
        const mon = self.monitor orelse return;
        if (self.monitor_handler != 0) gobject.signalHandlerDisconnect(mon.as(gobject.Object), self.monitor_handler);
        _ = mon.cancel();
        mon.as(gobject.Object).unref();
        self.monitor = null;
        self.monitor_handler = 0;
    }

    fn onFileEvent(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, _: gio.FileMonitorEvent, self: *ScratchpadPane) callconv(.c) void {
        if (self.check_source != 0) return;
        self.check_source = glib.timeoutAdd(disk_check_delay_ms, onCheckTimer, self);
    }

    fn onCheckTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *ScratchpadPane = @ptrCast(@alignCast(data.?));
        self.check_source = 0;
        self.checkDisk();
        return 0;
    }

    /// Compare the file with what we last knew, and reload, hold or ignore.
    fn checkDisk(self: *ScratchpadPane) void {
        const path = self.path orelse return;
        const disk = readDisk(self.alloc, path);
        defer if (disk) |d| self.alloc.free(d);
        const text = self.readText(self.alloc) orelse return;
        defer self.alloc.free(text);
        const dirty = self.save_source != 0;
        switch (scratch_sync.onDiskChange(dirty, self.last_disk, disk, text)) {
            .ignore => {
                // Disk already equals the buffer: remember it, so the next save
                // does not mistake it for an outside change.
                if (disk) |d| if (std.mem.eql(u8, d, text)) self.setLastDisk(d);
            },
            .hold => log.warn("scratchpad '{s}' changed on disk while it has unsaved typing; kept the typing, the next save backs up the disk text", .{path}),
            .reload => {
                log.info("scratchpad '{s}' changed on disk; reloading", .{path});
                self.setLastDisk(disk.?);
                self.reloadText(disk.?);
            },
        }
    }

    /// Swap the buffer for `bytes`, keeping the cursor line and column as near
    /// as possible and the scroll position.
    fn reloadText(self: *ScratchpadPane, bytes: []const u8) void {
        const buffer = self.text_view.getBuffer();
        var it: gtk.TextIter = undefined;
        buffer.getIterAtMark(&it, buffer.getInsert());
        const line: usize = @intCast(@max(it.getLine(), 0));
        const col: usize = @intCast(@max(it.getLineOffset(), 0));
        const vadj = self.scrolled.getVadjustment();
        self.scroll_value = vadj.getValue();

        const z = self.alloc.dupeSentinel(u8, bytes, 0) catch return;
        defer self.alloc.free(z);
        self.loading = true;
        buffer.setText(z.ptr, @intCast(z.len));
        self.loading = false;

        const c = scratch_sync.clampCursor(bytes, line, col);
        _ = buffer.getIterAtLineOffset(&it, @intCast(c.line), @intCast(c.col));
        buffer.placeCursor(&it);
        // The view has not laid out the new text yet, so restore the scroll in
        // an idle, once its height is known.
        if (self.scroll_source == 0) self.scroll_source = glib.idleAdd(onScrollIdle, self);
    }

    fn onScrollIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *ScratchpadPane = @ptrCast(@alignCast(data.?));
        self.scroll_source = 0;
        self.scrolled.getVadjustment().setValue(self.scroll_value);
        return 0;
    }

    /// The GtkWidget to parent into a container.
    pub fn widget(self: *ScratchpadPane) *gtk.Widget {
        return self.scrolled.as(gtk.Widget);
    }

    /// Move keyboard focus into the text view.
    pub fn focus(self: *ScratchpadPane) void {
        _ = self.text_view.as(gtk.Widget).grabFocus();
    }

    /// Extract the text the user wants to "send": the current SELECTION if the
    /// buffer has one, otherwise the CURRENT LINE (the line the cursor sits on,
    /// from line start to line end, NOT including the trailing newline).
    ///
    /// Returns a glib-allocated, NUL-terminated C string suitable for
    /// `TerminalPane.sendText` ([:0]const u8). The caller OWNS it and must free
    /// it with `glib.free`. Returns null if there's nothing to send (empty
    /// selection collapses to the current-line path, so null only happens if the
    /// current line is itself empty). Always the RAW markdown — styling never
    /// changes the underlying characters.
    pub fn copyTextToSend(self: *ScratchpadPane) ?[:0]u8 {
        const buffer = self.text_view.getBuffer();

        // GtkTextIter is a by-value struct used as an out-param: we hand the
        // buffer pointers to undefined locals for it to fill in.
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;

        if (buffer.getSelectionBounds(&start, &end) != 0) {
            // There's a real (non-empty) selection: send exactly that.
            return spanOrNull(buffer.getText(&start, &end, 1));
        }

        // No selection: send the current line. Find the cursor (the "insert"
        // mark), then build [line-start, line-end] around it.
        const insert = buffer.getInsert();
        var cursor: gtk.TextIter = undefined;
        buffer.getIterAtMark(&cursor, insert);

        // Line start: copy the cursor iter (extern struct -> value copy) and
        // snap to the first char of its line.
        start = cursor;
        start.setLineOffset(0);

        // Line end: copy the cursor iter and walk to the end of the line. If the
        // cursor is already at line end, forwardToLineEnd leaves it put.
        end = cursor;
        _ = end.forwardToLineEnd();

        return spanOrNull(buffer.getText(&start, &end, 1));
    }
};

/// The system accent color in its "standalone" form, the variant meant for
/// text on the window background (ideal for headings), for the current light
/// or dark mode. Comes from libadwaita's style manager, which follows the
/// desktop's accent setting.
///
/// Not `GtkStyleContext.lookupColor("accent_color")`, which this used before:
/// libadwaita 1.6+ defines that named color through a CSS variable the lookup
/// can't resolve, so it reported success and returned opaque black. Headings
/// turned black on a dark theme.
fn themeAccent() gdk.RGBA {
    const sm = adw.StyleManager.getDefault();
    var rgba: gdk.RGBA = undefined;
    sm.getAccentColor().toStandaloneRgba(sm.getDark(), &rgba);
    return rgba;
}

/// Create the reusable styling tags on `buffer`'s tag table. Anonymous (we apply
/// by pointer). Color-bearing tags get their `*-rgba` set per restyle.
fn buildTags(buffer: *gtk.TextBuffer) Tags {
    const h1 = anonTag(buffer);
    setF64(h1, "scale", 1.6);
    setI32(h1, "weight", 700);
    const h2 = anonTag(buffer);
    setF64(h2, "scale", 1.4);
    setI32(h2, "weight", 700);
    const h3 = anonTag(buffer);
    setF64(h3, "scale", 1.2);
    setI32(h3, "weight", 700);

    const bold = anonTag(buffer);
    setI32(bold, "weight", 700);

    const italic = anonTag(buffer);
    setItalic(italic);

    const code = anonTag(buffer);
    setStr(code, "family", "monospace");

    const quote = anonTag(buffer);
    setI32(quote, "left-margin", 18);

    const hidden = anonTag(buffer);
    setBool(hidden, "invisible", true);

    const marker_dim = anonTag(buffer);

    return .{
        .h1 = h1,
        .h2 = h2,
        .h3 = h3,
        .bold = bold,
        .italic = italic,
        .code = code,
        .quote = quote,
        .hidden = hidden,
        .marker_dim = marker_dim,
    };
}

fn anonTag(buffer: *gtk.TextBuffer) *gtk.TextTag {
    return buffer.createTag(null, null);
}

fn setBool(tag: *gtk.TextTag, name: [*:0]const u8, v: bool) void {
    var val = gobject.ext.Value.newFrom(v);
    defer val.unset();
    tag.as(gobject.Object).setProperty(name, &val);
}

fn setI32(tag: *gtk.TextTag, name: [*:0]const u8, v: c_int) void {
    var val = gobject.ext.Value.newFrom(v);
    defer val.unset();
    tag.as(gobject.Object).setProperty(name, &val);
}

fn setF64(tag: *gtk.TextTag, name: [*:0]const u8, v: f64) void {
    var val = gobject.ext.Value.newFrom(v);
    defer val.unset();
    tag.as(gobject.Object).setProperty(name, &val);
}

fn setStr(tag: *gtk.TextTag, name: [*:0]const u8, v: [*:0]const u8) void {
    var val = gobject.ext.Value.newFrom(v);
    defer val.unset();
    tag.as(gobject.Object).setProperty(name, &val);
}

fn setRgba(tag: *gtk.TextTag, name: [*:0]const u8, v: *gdk.RGBA) void {
    var val = gobject.ext.Value.newFrom(v);
    defer val.unset();
    tag.as(gobject.Object).setProperty(name, &val);
}

/// Set the `style` property to PANGO_STYLE_ITALIC via a hand-built GValue (the
/// enum's GType comes from `pango_style_get_type` since pango isn't importable).
fn setItalic(tag: *gtk.TextTag) void {
    var val: gobject.Value = std.mem.zeroes(gobject.Value);
    _ = val.init(pango_style_get_type());
    val.setEnum(PANGO_STYLE_ITALIC);
    defer val.unset();
    tag.as(gobject.Object).setProperty("style", &val);
}

/// Read `path` into `buffer` if it exists. Missing file => leave the buffer
/// empty. Best-effort: logs and returns on any other error.
/// Returns a copy of what it loaded (null when the file is missing), the
/// baseline for spotting outside changes later.
fn loadInto(alloc: Allocator, buffer: *gtk.TextBuffer, path: []const u8) ?[]u8 {
    const bytes = readDisk(alloc, path) orelse return null;
    defer alloc.free(bytes);
    buffer.setText(bytes.ptr, @intCast(bytes.len));
    // A plain copy: `last_disk` is freed as a plain slice, and `bytes` holds
    // one more byte, its NUL end, so freeing it that way is a wrong-size free.
    return alloc.dupe(u8, bytes) catch null;
}

/// The file's bytes, or null when it is missing or unreadable.
fn readDisk(alloc: Allocator, path: []const u8) ?[:0]u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(sys.io(), path, alloc, .limited(8 * 1024 * 1024), .of(u8), 0) catch |err| {
        if (err != error.FileNotFound) log.warn("could not read scratchpad '{s}' err={}", .{ path, err });
        return null;
    };
}

/// Write `text` to `path`, creating the parent dir. When that dir is named
/// `.roost`, drop a self-ignoring `.gitignore` (`*`) so the scratchpad (and
/// anything else Roost stows there) never shows up in the project's git status.
fn writeScratch(alloc: Allocator, path: []const u8, text: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(sys.io(), dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        if (std.mem.eql(u8, std.fs.path.basename(dir), ".roost")) ensureSelfIgnore(alloc, dir);
    }
    // Write atomically: a torn write (crash / power loss / ENOSPC) must not
    // destroy the user's prior notes. Write a sibling temp, then rename(2) over
    // the target so readers only ever see a complete file.
    const tmp = try std.fmt.allocPrint(alloc, "{s}.tmp", .{path});
    defer alloc.free(tmp);
    errdefer std.Io.Dir.cwd().deleteFile(sys.io(), tmp) catch {};
    try std.Io.Dir.cwd().writeFile(sys.io(), .{ .sub_path = tmp, .data = text });
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, sys.io());
}

/// Ensure `<dir>/.gitignore` exists containing `*` (so the dir ignores its own
/// contents). Only writes when absent — never clobbers a user's edits.
fn ensureSelfIgnore(alloc: Allocator, dir: []const u8) void {
    const gi = std.fs.path.join(alloc, &.{ dir, ".gitignore" }) catch return;
    defer alloc.free(gi);
    std.Io.Dir.cwd().access(sys.io(), gi, .{}) catch {
        std.Io.Dir.cwd().writeFile(sys.io(), .{ .sub_path = gi, .data = "*\n" }) catch {};
    };
}

/// Turn the glib C string returned by `getText` into an owned `[:0]u8`, or null
/// if it's empty (nothing meaningful to send). Empty strings are still freed.
fn spanOrNull(c_str: [*:0]u8) ?[:0]u8 {
    const slice = std.mem.span(c_str);
    if (slice.len == 0) {
        glib.free(c_str);
        return null;
    }
    return slice;
}
