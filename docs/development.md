# Developing Roost

How to build, test and debug Roost. For how it's designed, see
[architecture.md](architecture.md).

## Toolchain

- **Zig 0.17.** Ghostty 1.4 needs the 0.17 line: 0.17.0 or a later 0.17
  release. Use the official tarball if your distribution's `zig` is another
  version. `build.sh` and `scripts/test.sh` run the `zig` on your `PATH`, or
  the one named in `ZIG`.
- **Build tools:** `blueprint-compiler` and `gobject-introspection`, plus the
  GTK4 and libadwaita development files. The icon script needs `rsvg-convert`.

## Build

```sh
./build.sh                                      # release build -> vendor/ghostty/zig-out/bin/roost
./build.sh -p /tmp/roost-test -Doptimize=Debug  # scratch debug build; leaves the main binary alone
```

`build.sh`:
1. checks the Ghostty submodule is at its pinned commit,
2. runs `scripts/check-core.sh`,
3. symlinks `src/roost/` and `src/main_roost.zig` into `vendor/ghostty/src/`,
4. resets and re-applies `patches/build.zig.patch`,
5. compiles the bundled icons into a GResource,
6. writes `src/roost/build_info.zig` with the clone's path, and
7. runs `zig build roost` with the system font and image libraries. That
   also installs Ghostty's shell integration, terminfo and themes under
   `share/`, next to `bin/roost`, where Ghostty looks for them. Without them a
   pane gets no shell integration, and `roost shell` can't follow it.

Edit source in the parent repo's `src/roost/`; the submodule only holds
symlinks. The submodule shows as dirty after a build, which is expected.

### Build modes

A plain `./build.sh` makes a **ReleaseSafe** build, for daily use. It's fast,
and a bug in Roost still stops with a panic and a stack trace instead of
quietly corrupting memory, which ReleaseFast would allow. It logs at info
level and above.

Pass `-Doptimize=Debug` for a **debug** build. It's noticeably slower, but it
prints `log.debug` lines to stderr, which most of the debugging below relies
on, so test instances use one. Any `-Doptimize=` you pass replaces the
default.

A window started from the desktop launcher sends its stderr to `/dev/null`,
so its logs are gone whatever the mode. Run the binary from a terminal to see
them.

### Picking up a new build

Running windows keep the code they started with. A rebuild replaces the file on
disk, and `Ctrl+Shift+Q` in a window reloads it into the new build, keeping the
layout. Claude Code picks up its conversation in each Agent pane, if Roost's
hooks are installed. Other pane processes and scrollback start fresh.

## Checks

Run these before committing:

```sh
scripts/test.sh                                  # core check + every unit test
git -C vendor/ghostty diff --name-only v1.4.0    # must print only build.zig
./build.sh -p /tmp/roost-test -Doptimize=Debug   # it still compiles
```

`scripts/test.sh` runs `check-core.sh`, then `zig test` on everything in
`src/roost/core/` and the other std-only files. A GitHub Action
(`.github/workflows/ci.yml`) runs the same script on every push, with stock
Zig 0.17.0 on Ubuntu. Stock Zig builds debug tests with its own x86_64 backend,
not LLVM; `zig test -fno-llvm -fno-lld <file>` reproduces that locally.

Only the std-only files have unit tests. Everything that touches GTK is checked
by building it and running it in an isolated instance.

## Isolated test instances

Never test in someone's live Roost windows, and never stop Roost by name
(`pkill roost`, `killall roost`). People run several windows at once, holding
real sessions, and an agent may itself be running inside one. Start your own
instance, track its PID, and stop only that PID.

A good isolated instance:

- **Runs on a private bus that can't start services:**
  `dbus-run-session --config-file=scripts/test-session-bus.conf -- <roost>`.
  Its app registration and notifications stay off the real session bus. The
  stock session config would let that bus start real services, including
  xdg-desktop-portal-hyprland, which crashes when the private bus shuts down
  at the end of the test (version 1.4.1), leaving a core dump every run. With
  this config GTK finds no portal and carries on. To see notifications, start
  a small fake `org.freedesktop.Notifications` service on the private bus
  yourself and log what it receives.
- **Uses scratch XDG directories:** `XDG_CONFIG_HOME`, `XDG_STATE_HOME` and
  `XDG_CACHE_HOME`.
- **Looks normal.** Symlink the real `~/.config/ghostty` into the scratch config
  directory. Without it, the window uses Ghostty's default colors and fonts,
  which is confusing next to real windows.
- **Skips first-run prompts** with an empty `<scratch config>/roost/first-run-done`.
- **Leaves real notes alone.** Set `scratchpad-path` and
  `scratchpad-autosave = false` in `<scratch config>/roost/config`.
- **Picks its project and agent** with `ROOST_PROJECT` and `ROOST_AGENT`, and
  unsets any inherited `ROOST_SOCK` and `ROOST_PANE`. Every Roost pane exports
  `ROOST_PROJECT`, so a test that leaves it unset on purpose (a simulated
  desktop launch: `GIO_LAUNCHED_DESKTOP_FILE_PID` set to the process's own
  pid) must `unset ROOST_PROJECT`. Otherwise the test opens a real window on
  the user's project, and the window rule, which matches the test title,
  doesn't hide it.
- **Runs its `roost` commands against the test window.** An agent's shell
  inherits `ROOST_SOCK` and `ROOST_PANE` from its pane, so a bare
  `roost send` or `roost status` in a test talks to the window you're
  working in. Set both for the test window, or unset them.
- **Never pops up the folder picker.** Roost's own dialogs open inside the
  window (it's a libadwaita window), so the rule that hides the test window
  hides them too. The folder picker (Open Folder…) is the exception: GTK
  opens it as its own window, which the test window's rule doesn't catch, so
  it would show on the user's screen and take their typing. Don't open it
  from a test. To see a dialog or press its buttons, use Xvfb (below).
- **Turns the session server off** unless it's testing it:
  `session-server = false` in `<scratch config>/roost/config`. Otherwise
  its panes run in a server that outlives a test window stopped by pid,
  in your real runtime folder unless the instance has its own (see
  [Testing the session server](#testing-the-session-server)).
- **Has its own runtime folder when testing `roost close --all`.** The CLI
  finds windows by their sockets in `$XDG_RUNTIME_DIR`, so in the real one
  it would close the user's windows too. Set `XDG_RUNTIME_DIR` to a short
  private folder (mode 700; socket paths max out at 108 bytes) and
  `WAYLAND_DISPLAY` to the compositor's socket by absolute path, such as
  `/run/user/1000/wayland-1`, for the test windows and the CLI alike. Link
  `<private folder>/hypr` to the real `$XDG_RUNTIME_DIR/hypr`, so `hyprctl`
  still reaches Hyprland. To test workspaces without touching visible ones,
  spread the test windows over special workspaces. For
  windows that `roost reopen` starts, which outlive one `dbus-run-session`,
  start the private bus yourself: `dbus-daemon
  --config-file=scripts/test-session-bus.conf --fork --print-address=1
  --print-pid=1`, export its address, and stop its pid afterwards. A fake
  agent named `claude` that pipes `{"session_id":"..."}` to
  `scripts/roost-notify session` stands in for Claude's hooks.
- **Never shows, and never takes focus.** On Hyprland, a window rule has to
  catch it as it opens. Moving it afterwards is too late: a new window takes
  focus for up to a second, which makes every other window's header flash.
  Name the scratch project `roost-hidden-test`, since the title is set before
  the window first shows, and switch the rule on with `hyprctl eval`. A rule
  handle's `set_enabled` turns it off again:

  ```sh
  hyprctl eval 'if not roost_test_window then roost_test_window = hl.window_rule({ match = { class = "dev.scottzirkel.Roost", initial_title = ".*roost-hidden-test.*" }, workspace = "special:roosttest silent", no_initial_focus = true }) end roost_test_window:set_enabled(true)'
  # … run the test …
  hyprctl eval 'roost_test_window:set_enabled(false)'
  ```

Synthetic key presses (`hl.dsp.send_key_state`) didn't reach a parked window
in testing, and a hidden window is never drawn. To press keys and see the
result, run the window on a private X server instead (2026-12-07, testing
pop-ups): `Xvfb :87 -screen 0 1400x900x24 -nolisten tcp`, then start Roost
with `DISPLAY=:87 GDK_BACKEND=x11 LIBGL_ALWAYS_SOFTWARE=1` and with
`WAYLAND_DISPLAY` and `HYPRLAND_INSTANCE_SIGNATURE` unset, so it never
reaches the compositor. Nothing shows on the real screen and nothing takes
focus there. `xdotool windowfocus --sync <window>` then `xdotool key`
presses Roost's own keys, `xdotool type` types into a pane, and `import
-window root shot.png` (ImageMagick) takes a screenshot. Panes added after
the window opens start there, since the window is laid out. Stop Xvfb by its
pid afterwards.

To test the pull-request key (2026-12-07), give the project a local bare
repository as `origin` and put a fake `gh` first on `PATH`, one that logs
its arguments and stdin and prints a pull request URL. Commits and pushes
run with your login shell's environment, so also start the window with a
scratch `HOME` and `SHELL=/bin/bash`: that login shell keeps the fake `gh`
first, where your own startup files might not. A test must never reach
GitHub.

Other ways to drive behavior:
- a fake agent on `ROOST_AGENT`, a script that prints terminal titles with
  `\e]0;<title>\a` and calls `scripts/roost-notify`. Name it `claude` to get
  Claude's detection rules;
- writing to the instance's socket directly
  (`$XDG_RUNTIME_DIR/roost-<pid>.sock`);
- the accessibility API, which works on a parked window. Python's
  `gi.repository.Atspi` can walk the widget tree, read labels and click buttons
  (GTK's role name is `button`). The registry normally starts through systemd,
  which a private bus can't do, so start `/usr/lib/at-spi-bus-launcher
  --launch-immediately` and then `/usr/lib/at-spi2-registryd` inside the
  session before Roost;
- reading its debug log from stderr.

A pane added after a hidden test window opens never starts: Ghostty creates
a surface's terminal on its first resize, and a window on a hidden special
workspace isn't laid out again. The panes of the layout it opens with start
fine. So test what needs a new pane, such as `roost shell` opening a Shell
pane, from a layout that already has it, or on Xvfb (above).

A window run with `dbus-run-session` doesn't own `dev.scottzirkel.Roost` on
the private bus, since it runs non-unique. To call its actions through
`org.gtk.Actions` (path `/dev/scottzirkel/Roost/window/1`), find its unique
name: list the bus's names and match `GetConnectionUnixProcessID` to its
pid.

Unix socket paths are limited to 108 bytes, and scratch directories are often
longer. Put test sockets in `$XDG_RUNTIME_DIR`, and don't name them
`roost-*.sock`: Roost sweeps those at startup.

## Testing the session server

The [session server](session-server.md) is on unless the instance's config
has `session-server = false`. Give the instance its own `XDG_RUNTIME_DIR`
(mode 0700, with a short path), so its servers, in
`$XDG_RUNTIME_DIR/roost-sessions/`, never mix with your live windows'. A
server outlives the window that started it until its last session ends, so
after a test check for a leftover `roost server <key>` and stop it by pid.
A reload moves the server onto the new build too, so a change to the server
takes effect on reload, as long as the binary really changed: copy it and
move the copy over it (`cp $BIN $BIN.new && mv $BIN.new $BIN`), or
`roost reload` says "Already on the latest build."

- **Survival:** in an isolated window on Xvfb, run `roost reload --now`
  and `kill -9` the window, then start a new one with the same
  `ROOST_PROJECT` and runtime folder. The agent's pid should stay the same.
  `roost status --json` on the new window's socket shows its hooks arrive.
  A small script that prints a line every second and calls `roost-notify`
  stands in for the agent (`ROOST_AGENT`) without spending tokens. One that
  runs `roost shell` and `roost open` from lines the test appends to a file
  drives the Shell and Editor panes without typing into the window, and
  passes the check that only the window's own panes may send those.
- **Turning it off:** with a fake agent running in the server, set
  `session-server = false` in the instance's config and reload. The agent
  keeps its pid, no second one starts, and the window's log says its
  sessions still run in the server. After `roost close --all --yes` (with
  the instance's `XDG_RUNTIME_DIR`), a new window runs its panes without a
  server. A `kill -9` of the window instead, then a new window, picks the
  waiting agent up.
- **Try a server change in a test window first.** A reload now runs the
  new server code under the programs already running. The new build first
  rehearses taking over (`roost server --try-resume`), which catches a
  build that can't read the state or crashes rebuilding the screens. It
  doesn't catch one that crashes later, in its loop, and that ends every
  program in that window, an agent mid-answer included. Your own windows
  run the server, so test a change to it in an isolated instance before
  `roost reload --all`.
- **Upgrade:** build A, open a window, and start a loop in its Shell pane.
  Build B with a change you can see, such as an extra line in the server's
  log, move it over A's binary as above, and run `roost reload`. The server
  keeps its pid and its programs, `readlink /proc/<server pid>/exe` no longer
  ends in " (deleted)", and its log (`roost-sessions/<key>.log`) says
  "upgraded in place". The loop goes on, and `roost shell --wait` runs at
  once at an idle prompt. To upgrade a server without reloading the window,
  so its relays stay attached through it, send the message yourself: kind
  byte 6, the path's length as a little-endian u32, then the path, on the
  server's socket.
- **A refused upgrade:** send that message naming a script, which the
  server runs as `<script> server --try-resume <fd>`. One that sends itself
  SIGSEGV, sleeps past 30 s, or exits 1 must be refused, with "failed its
  rehearsal" or "didn't finish its rehearsal" in the log, and the server's
  pid and build unchanged. One that `exec`s a copy of the binary with
  `"$@"` passes, and takes over. A Debug build rehearses about 300 times
  slower than ReleaseSafe: 11 s with 150,000 lines of scrollback.
- **Program status (OSC 7501):** a fake agent (`ROOST_AGENT`) that prints
  `\e]7501;<report>\e\\` for each line appended to a file stands in for an
  agent that reports; `msg` and `title` are base64. `roost status --json`
  on the window's socket shows the badge's state, the server's log says
  "program status", and a fake `org.freedesktop.Notifications` on the
  private bus can log the popups. A fake agent that reads the support
  query's reply must read `/dev/tty`: inside a `tail -F | while read` loop,
  its stdin is the pipe.
- **A kept agent's state:** a fake agent named `claude` that sets its
  title (`\e]0;◐ <task>\a` working, `\e]0;✳ <task>\a` at rest) and prints
  a `❯ 1. Yes` menu for lines appended to a file stands in for Claude Code.
  Kill the window with `kill -9`, then run `roost status --all` with the
  instance's `XDG_RUNTIME_DIR`: the project's line says what the agent is
  doing. A debug build's server log says which rule read each state.
- **Round-trip:** record a program's raw output by running it in a server
  started with `ROOST_SESSION_RECORD=<folder>` in its environment (the relay
  that starts a server passes its own on), which writes
  `<folder>/<session>.out`. Then `roost session-check <cols>x<rows>
  <files>` cuts each file at nine points, attaches a fresh terminal from the
  snapshot at each, and reports any difference. Record at the size you
  check at.
- **Speed:** measure on a ReleaseSafe build. Debug builds of the terminal
  code are many times slower.

## Probing an agent CLI

Detection rules must match what a tool really shows. To probe one, run it in a
fixed-size tmux pane, for example 120×32, and read back what Roost would see:
`tmux capture-pane -p` for the screen and `#{pane_title}` for the title. Turn
real captures into "captured …" tests in `core/agent_detect.zig`. Re-probe
whenever a tool updates; Claude Code 2.1.308 changed its spinner without
notice.

Nothing automatic catches that kind of change. CI replays saved screens, so
it keeps passing after a tool's look changes, and the hook checks only watch
hooks. After a Claude Code update, check that an un-hooked Agent pane's badge
still changes, or re-probe.

## Debugging crashes

- `coredumpctl list roost` and `coredumpctl info <pid>` give the stack. If a
  system library was replaced on disk since the crash, symbols may not
  resolve; read the stack memory instead (`x/12000gx $sp` and `info symbol`
  in gdb).
- Match the crash time against `/var/log/pacman.log`. Both 2026 crash bugs lined
  up with system updates.

### The pane-close crash

Open for closing a pane; see the [roadmap](../ROADMAP.md#known-issues).

- **Stack:** `Tree.closeNode` → `gtk_paned_set_start_child(null)` →
  `GtkGLArea` unrealize → `delete_one_texture` → `gdk_gl_texture_release` →
  `gdk_memory_texture_from_texture` → `gdk_gl_context_download`
  (`glGetTexImage`), which faults inside the NVIDIA driver. Closing the window
  used to reach the same code as GTK destroyed it.
- **Seen with:** driver 610.57.04 and GTK 4.22.4, and still on driver
  615.78.08 and GTK 4.24.1. Vanilla Ghostty hits the same stack on 615.78.08
  and 4.24.1 (ghostty discussion #14803).
- **Window close is fixed** by not tearing down: a confirmed quit saves what
  it needs to and calls `_exit` (`exitNow` in `app.zig`). Reload's `execve`
  skipped teardown the same way and never hit the crash.
- **Reading these dumps:** `coredumpctl info` shows only the first 64 frames,
  which stop inside nested `gtk_widget_unrealize` calls before reaching
  Roost's code. Use gdb for the rest, against the binary that crashed: once
  `./build.sh` has replaced it, gdb can't unwind the stack.
- **Ghostty 1.4 draws another way.** Its terminals no longer use
  `GtkGLArea`. The renderer hands each frame to GTK as a DMABUF texture, or as
  plain memory when GTK can't import one, so closing a pane no longer runs the
  texture download that crashed. Not yet confirmed on NVIDIA.
- **Ruled out:** deferring the close to an idle callback, as Ghostty does.
  Ghostty's idle rebuild also unrealizes, and Ghostty still crashes.
- **Untested ideas:** hide panes for a few frames before unparenting them, or
  avoid reparenting the pane that survives.

## Gotchas

- **GTK accelerators with Shift need the uppercase key:** `<Ctrl><Shift>Q`, not
  `<Ctrl><Shift>q`. Shift plus a digit never matches at all, so Roost's
  shortcuts use letters.
- **Ghostty claims keys first.** A terminal surface handles a chord before the
  window's accelerator sees it, so a chord Ghostty binds by default has to be
  unbound (see the injected flags in `app.zig`).
- **Sync focus before tree operations.** `Tree.focused` only follows
  programmatic focus, so structural operations call
  `tree.syncFocusFromWindow()` first to catch mouse clicks.
- **zig-gobject's stream-read binding** types the buffer as `*[*]u8`. Pass
  `@ptrCast(&buf)` of a pointer-aligned buffer.
- **Ghostty's path expansion** returns any string containing `/` unchanged,
  without checking it exists. The agent-command check is a convenience, not a
  guarantee.
- **Theme colors:** use libadwaita's `StyleManager` for the accent color.
  `GtkStyleContext.lookupColor` returns black for libadwaita's colors.
- **Zig's std needs an `Io`** for files, processes, time and sleeping. Roost
  keeps one for the whole process: call `sys.io()` from `core/sys.zig`. It's
  set at startup, and becomes Ghostty's own once Ghostty starts. Zig 0.16
  also dropped most of `std.posix`, so `core/posix.zig` keeps the calls Roost
  uses, with the old names.
- **Change Roost's environment only through `process_env.zig`.** Ghostty 1.4
  builds each pane's environment from its own view of the process's, fixed
  at startup. A bare `setenv` never reaches new panes, and can leave that
  view pointing at freed memory. `process_env.set` calls `setenv`, then
  `global.syncEnviron` to renew the view.
- **Don't use `std.posix.tcgetattr` or `tcsetattr`.** In Zig 0.17 they call
  glibc's, which fills glibc's 60-byte `termios`, while `std.posix.termios`
  on Linux is the kernel's 44-byte one. glibc writes past the end of it.
  Debug builds survived it, and the ReleaseSafe relay crashed. Use
  `std.os.linux.tcgetattr` and `tcsetattr`, which ask the kernel directly
  with the kernel's struct (`session_attach.zig`).
- **Hyprland tiles the window,** so default sizes and maximize calls do
  nothing. With no title bar, the window title is invisible inside the window,
  so in-app context belongs in pane headers.
- **Keep the window a libadwaita window** (`adw.ApplicationWindow`). In a plain
  GTK window, every libadwaita dialog opens as its own small window, which
  Hyprland floats and Omarchy gives a title bar. A libadwaita window has no
  title bar slot and refuses `setChild`: the header bar and the workspace go
  in its toolbar view (`AppContext.frame`), and a rebuild swaps the workspace
  with `frame.setContent`.

## Conventions

- **Commits:** `area: outcome`, lowercase, such as
  `ipc: send each agent's hook events to the pane it runs in`. The body says
  what changed and why, and how it was tested.
- **Docs:** README is for users, `docs/` explains the code, and
  [ROADMAP.md](../ROADMAP.md) holds plans and known issues. History belongs in
  commit messages, not in docs.
- **Comments** explain why. The code already says what.
