# Roost roadmap

What's next for Roost, in order. Finished work lives in the git log, and how
things work lives in [docs/architecture.md](docs/architecture.md).

Last updated 2026-12-08.

## Now: panes that outlive the window

With `session-server = true` in the config (off by default while it's a
prototype), Agent, Shell and Editor panes run in a small server per window,
which keeps a copy of each screen with libghostty-vt (Ghostty's terminal
core as a library). The pane's terminal runs `roost attach`, which relays
bytes untouched, so nothing in Ghostty changed. A reload or a killed window
only detaches the pane's program, and the next window attaches again and
gets its screen back. It met every go/no-go measure, with real Claude Code,
and got the go-ahead on 2026-12-07: see
[docs/session-server.md](docs/session-server.md#the-prototype). The Mac app
would become a client of that server. Keep it local: Moe already reaches
agents from a phone or another computer.

- [ ] Keep Running in the Quit dialog, and a count of the windows waiting
      to be reopened in `roost status --all` and the bar (decided
      2026-12-07). Quitting ends the window's sessions until then.
- [ ] Pop-up panes in the server. They run outside it today, since a pop-up
      isn't saved with the layout.
- [ ] Drop the reload wait for agents in the server too: they survive a
      reload. Shell and Editor panes in the server no longer hold it up.
- [ ] Move sessions to a new server after an upgrade, by passing each pty
      over the socket. Until then a reload keeps the old server's code, so
      a change to the server takes effect only after a quit. Needed before
      the setting is on by default.
- [ ] Read the program status protocol (OSC 7501) in that server. A
      program reports idle, working, waiting, finished or failed with an
      escape code, so nothing has to read its screen. Ghostty's app drops
      it (still so on Ghostty's main branch in December 2026), so Roost
      can't see it today without editing Ghostty. libghostty-vt hands it to
      a callback, so a server built on it gets it for free. Rank it with
      hooks, above screen reading. Claude Code doesn't send it, so this pays
      off as other agents adopt it.

## Fixes

- [ ] The action palette (Ctrl+Shift+P) doesn't pick rows with the arrow
      keys. The arrows leave the Close button focused, so Enter closes the
      palette instead of running the row you moved to (reported
      2026-12-08). Up and Down in the search field should move the list's
      highlight, and Enter should run the highlighted row.

## Later: macOS

A native Mac Roost: a Swift/AppKit shell around libghostty and Roost's shared
core. GTK has no macOS path, so the shell has to be native; see
[macOS](docs/architecture.md#macos). The Linux and Mac installs stay
independent, with no session sync. Build it on Ghostty 1.4 or newer, which
Roost now runs on, so `core/` isn't ported to a new Zig twice.

- [ ] Wrap `core/` in a C library (`roost.h`), the way Ghostty packages its
      terminal as libghostty.
- [ ] Spike: one Mac window with a Ghostty terminal running Claude, plus hook
      notifications. Start from the terminal view in Ghostty's Mac app (MIT
      licensed), which already handles keys, mouse and input methods. Check
      that libghostty and Roost's core link into one app: two Zig-built
      libraries may clash on Zig's runtime symbols, and the fallback is to
      build them as one library.
- [ ] Parity: splits and roles, the scratchpad, the worktree chooser, and
      actions.
- [ ] Ship it as a Homebrew cask in a tap. The app is for one person, so it
      stays unsigned: macOS quarantines a cask's download, and the user clears
      that once per install.

GitHub's macOS runners can build it, free for this public repo. Testing still
needs a Mac.

## Known issues

- **Icons and text flash in a window that's out of focus.** The header
  bar's icons and the pane names sometimes flash while a Roost window isn't
  focused, and focusing it sometimes stops it. Seen 2026-12-04 on NVIDIA
  (driver 615.78.08), GTK 4.24.1 and Hyprland 0.56.2. Not reproduced yet: a
  hidden test window is never drawn. Two leads. Omarchy fades unfocused
  windows to 96% opacity, so that's the only time Roost is see-through. And
  libadwaita fades an unfocused window's header bar with a CSS filter, which
  GTK draws off screen, but that can't explain the pane names. Next: keep
  unfocused Roost windows opaque for a while with a Hyprland rule (`opacity
  = "1 1"`), and separately run one window with `GSK_DEBUG=full-redraw`,
  which makes GTK redraw the whole window every frame. Whichever stops it
  points at the cause.

- **A change in how an agent's screen looks goes unnoticed.** The hook
  checks catch hooks that stop running, and CI replays saved screens, so
  neither sees a new Claude Code release change its spinner or prompts.
  Re-probe after updates; see
  [probing an agent CLI](docs/development.md#probing-an-agent-cli).
- **Closing a pane can crash Roost on NVIDIA.** The crash happens while GTK
  frees a terminal's GL texture, inside the NVIDIA driver. Vanilla Ghostty
  crashes the same way
  ([ghostty discussion #14803](https://github.com/ghostty-org/ghostty/discussions/14803)).
  It started after the 2026-10-13 graphics-driver update and still happens:
  six times from 2026-10-14 to 2026-11-16. Closing the window no longer
  triggers it, because quitting now exits before GTK frees anything. Closing
  a single pane still could on Ghostty 1.3.1. Ghostty 1.4 no longer draws
  terminals with `GtkGLArea`, whose teardown is where it crashed, so this may
  be gone. If closing panes on NVIDIA stays crash-free until 2027-01-07, drop
  this entry. Details are in
  [development](docs/development.md#the-pane-close-crash).

## Not planned

- **Detached, remote or SSH sessions**, the way herdr does them. They need a
  server that streams terminal cells, while Roost's value is real in-process
  GPU terminals. You can't have both.
- **Features for several agents in one window.** Roost supports it, but the
  usual setup is one agent per window, so it isn't a priority. That includes
  Solo's shared to-do lists, locks, and agents that start other agents.
- **Prompt templates,** as Solo has. Claude Code's own slash commands and
  skills already cover them.
