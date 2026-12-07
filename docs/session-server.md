# Panes that outlive the window: design spike

Status: proposal, 2026-12-07. Nothing here is built yet. The decision it asks
for is at the end: whether to build the prototype.

## The problem

Every pane's process is a child of the window. When the window reloads or
crashes, every pane's process ends and its scrollback is gone.

- **Agents lose a turn in progress.** Reload brings the conversation back
  with `claude --resume`, but work in the middle of a turn is lost. That's
  why `roost reload` waits until every agent is free (`core/reload_wait.zig`).
- **A crash loses everything at once.** The NVIDIA pane-close crash in
  [development.md](development.md#the-pane-close-crash) takes every agent in
  the window down mid-turn.
- **Shell panes lose what they were running,** such as a dev server or a long
  build, plus their scrollback. Services survive, because reload re-execs in
  place and they aren't attached to a terminal.

## Recommendation

Move each pane's process into a small server process, and have the window's
Ghostty terminal run a relay that attaches to it. The relay copies bytes
untouched, so Ghostty still parses and draws everything in-process, on the
GPU, as today. The server keeps a copy of each screen with libghostty-vt
(Ghostty's terminal core as a library), and replays it when a new window
attaches. It needs no change to Ghostty.

Build a time-boxed prototype first, for Agent panes only, behind a setting.
Its measurements decide go or no-go.

## Two ways to build it

**The server sends screen state, and the window draws it.** This is how
WezTerm's mux server works, and probably Rex (unconfirmed). The window
would need a Ghostty terminal that draws a screen it doesn't own: a terminal
backend without a pty. Ghostty has none. A pull request that sketched one
for tmux panes (ghostty-org/ghostty#14277) was closed unmerged. Building it
means editing Ghostty, which the zero-diff gate forbids. WezTerm's users
also hit the costs: client and server versions must match, and colors and
scrolling had bugs of their own. Ruled out.

**The server relays bytes and replays a snapshot.** This is shpool's model.
The window's terminal runs `roost attach` as its command. Ghostty sees an
ordinary program writing to its pty, and everything a program sends (mouse,
graphics, titles, shell integration) reaches Ghostty unchanged. Only a new
attach depends on the snapshot. It works with zero Ghostty edits.

## How the relay design works

### The pieces

- **`roost server`** owns each pane's pty and process. It feeds every byte
  the program writes into a libghostty-vt terminal (the mirror), and passes
  the same bytes to the attached relay. It has no GTK and none of Ghostty's
  app code, so it stays small.
- **`roost attach`** is the pane's command in the window. It puts its own
  terminal in raw mode, copies keystrokes to the server and output back,
  forwards size changes, and exits with the program's exit code when the
  program ends. Ghostty then shows its usual "process exited" overlay.
- **One server per window, not per machine.** Roost runs each window as its
  own process so one crash can't take down the others. A server per machine
  would undo that: one server crash would end every pane in every window.
  The window saves its server's id in its layout file, so a window started
  after a crash finds the server again. (The roadmap said per machine; this
  changes it.)

### Starting a pane

The window builds the pane with `roost attach --new <session> -- <command>`.
The relay runs inside Ghostty, so it already has Ghostty's environment
(`TERM`, `TERMINFO`, `ROOST_PANE` and so on). It applies Ghostty's own shell
integration to the command (`shell_integration.setup` in Ghostty's termio,
which Ghostty would have run had it started the shell itself), then sends
the command, environment, folder and size to the server, which starts it.

### Attaching again

After a reload or crash, the window builds the pane with
`roost attach <session>`. The server sends a snapshot of the mirror, then
the live bytes, with nothing lost or doubled between them. Then it sets the
program's terminal size again, so full-screen programs redraw themselves.
shpool learned that last step the hard way: Neovim stops listening for the
resize signal once it turns on in-band size reports (mode 2048), so it needs
the report too.

### The snapshot

Ghostty already ships a formatter meant for this: `TerminalFormatter` with
`.vt` output and `Extra.all`, which its docs say "reconstructs the terminal
state as closely as possible". It writes the palette, the foreground and
background colors, every mode that differs from the default (mouse
reporting, bracketed paste, focus events, in-band resize, the alternate
screen), the scrolling region, tab stops, the folder (OSC 7), Kitty keyboard
flags, the cursor's position and style, links, and character sets.

The server adds what it leaves out:

- The window title and the cursor's shape.
- Both screens. The formatter writes only the active one, so a program on
  the alternate screen needs the main screen and its scrollback first, then
  the switch, then the alternate screen.
- Shell prompt marks (OSC 133), if that proves easy. Without them, Roost's
  "at a prompt" check is wrong until the next prompt.

Kitty graphics images are lost, as in shpool. Most programs draw them again
on resize.

shpool's restore bugs, such as lost keyboard modes and clipped output, came
from its terminal library, and its maintainers are replacing it. Roost's
mirror would be libghostty-vt, the same terminal code the window runs, which
is the best case for a faithful snapshot.

### Terminal queries

Programs ask the terminal questions, such as its type (DA) or the cursor
position (DSR), and wait for answers. While a window is attached, the
window's Ghostty answers, and the answer reaches the program as input. While
none is, the mirror answers, through libghostty-vt's `write_pty` callback.
Never both, or the program reads two answers.

### Ending a session

- **The program exits:** the session ends, and the relay exits with its code.
- **You close a pane:** the window tells the server to end that session.
- **You quit the window:** its sessions end, as today. When something is
  still running, the Quit dialog also offers Keep Running, and opening the
  project again attaches to the sessions it kept (decided 2026-12-07).
  Ending is the default because a kept session is invisible: an agent
  mid-task keeps spending tokens, and a dev server keeps its port. Keeping
  them doesn't help a reboot, which ends every process anyway; Shell text
  and agent resume cover that.
- **Reload or crash:** the relay dies with the window, which only detaches.
  The sessions keep running.
- **Nobody reopens the project** after a crash, or after Keep Running: the
  sessions keep running until it's reopened or the machine restarts, with no timer, since a timer would end
  work silently. `roost status --all` and the bar count the windows waiting
  to be reopened, the way they count closed windows today (decided
  2026-12-07).
- **The machine restarts:** every session ends, server included. No design
  keeps a process alive through a restart. What comes back is the layout,
  each agent's conversation (resume), and, if saved to disk, each pane's
  screen history (see below).

## What the server gives Roost besides survival

The mirror's libghostty-vt terminal calls back on events, whether or not a
window is attached:

- **Program status (OSC 7501).** The roadmap item that's waiting on this.
- **Shell integration marks (OSC 133) with exit codes.** `roost shell --wait`
  could read them from the server, instead of the copy of Ghostty's mailbox
  loop in `tickApp`.
- **Title, folder and progress (OSC 9;4) changes,** so agent state needs no
  screen reading in the window.

Reload also no longer needs to wait for agents to be free. And the Mac app
would become another client: its libghostty terminal runs `roost attach`
the same way.

## What changes in Roost

- **`ROOST_SOCK` after a crash.** Each pane's processes keep the environment
  they started with. A reload keeps the window's pid, so the socket path
  stays right. A crash doesn't: the new window has a new pid, and hooks in a
  re-attached agent would write to a dead socket. Fix: point `ROOST_SOCK` at
  a path that doesn't change, such as the server's socket, which passes
  each message on to the attached window. `ROOST_PANE` must stay the same
  per session for the same reason.
- **The caller check** (`core/caller.zig`) accepts `roost shell` and
  `roost run` only from processes below the window's pid. Pane processes
  would be the server's children. The window would ask the server which
  session a process belongs to, and accept it only if that session is
  attached to it.
- **Pane checks keep working.** `hasLiveProcess`, `atPrompt` and
  `promptState` read the window's own Ghostty terminal, which sees every
  byte. Only the prompt-mark gap after a snapshot affects them.
- **Ghostty's password lock icon goes dark.** Ghostty shows it by reading
  the pty's echo flag, and the window's pty would belong to the relay, which
  is always raw.
- **Resume stays,** for when the server itself ends: a machine restart or a
  server crash.

## Risks

1. **Snapshot gaps.** The biggest source of bugs for shpool. A round-trip
   test (below) measures it.
2. **Upgrading the server.** After a rebuild, the new window talks to the
   old running server. The protocol needs a version from the first day. To
   move sessions onto a new server, the old one can pass each pty to it over
   the socket (`SCM_RIGHTS`, which hands an open file to another process),
   along with a snapshot for its mirror. Needed before this ships, not for
   the prototype.
3. **A server crash ends every pane in its window,** which is no worse than a
   window crash today, and should be rarer with no GTK or GPU code in it.
4. **Speed.** Two more hops per keystroke, and every byte is parsed twice.
   The prototype measures both.
5. **Environment drift.** A program keeps what it saw at start (`TERM`,
   colors). Low risk while the server and window run on the same machine
   with the same Ghostty.

## Plan

**Prototype** (about 2 to 3 days): `roost server` and `roost attach`, Agent
panes only, on Linux, behind a setting that is off by default. It's a go
when all of these hold:

- The gate still holds: `git -C vendor/ghostty diff --name-only v1.4.0`
  lists only `build.zig`.
- **Round-trip test:** feed recorded output from Claude Code, Neovim,
  lazygit, yazi and a shell into a mirror; replay its snapshot into a fresh
  terminal; both match in text, styles, cursor and modes, on both screens.
- A keystroke takes under 1 ms longer to echo, and dumping a large file to
  the screen is no more than 20% slower.
- In an isolated test instance, Claude keeps working through a reload and
  through killing the window with `kill -9`, and its hooks still reach the
  window afterwards.

**Then**, if it's a go:

1. Shell and Editor panes; reload and crash both re-attach.
2. The stable `ROOST_SOCK`, the caller check, program status and state from
   the mirror; drop most of the reload wait.
3. Server upgrades by passing ptys over the socket. Then the Mac app, as a
   client.

## Screen history after a restart

A restart ends every process, so the server can't help there. What can come
back is what each pane showed. That's built, without the server: Shell
panes save their text on quit, reload and project switch, and show it again
when the project opens (see
[Windows and processes](architecture.md#windows-and-processes)). Once the
server exists, it can save the files instead, from its mirror.
