# Panes that outlive the window

Status: built, for Agent, Shell and Editor panes, and on by default;
`session-server = false` turns it off. It met every go/no-go measure (see
[As built](#as-built)), and the go-ahead for the next steps came on
2026-12-07. Since 2026-12-08 a reload also moves the server
onto the new build (see [Moving to a new build](#moving-to-a-new-build)),
the Quit dialog offers Keep Running (see [Keep Running](#keep-running)),
Shell and Editor pop-ups run in the server too (see [Pop-ups](#pop-ups)),
the server reads program status (OSC 7501; see
[architecture](architecture.md#program-status-osc-7501)), and it reads
Agent panes' screens, so `roost status --all` says what an agent left
running without a window is doing (see
[A kept agent's state](#a-kept-agents-state)). What's left is in the
[Plan](#plan).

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
  A window started after a crash finds its server again without saving
  anything (see [Which server is a window's](#which-server-is-a-windows)).

### Starting a pane

The window builds the pane with `roost attach <server> <session>
[--env NAME=value]... -- <command>`. The relay runs inside Ghostty, so it
already has Ghostty's environment (`TERM`, `TERMINFO`, `ROOST_PANE`,
`GHOSTTY_SHELL_FEATURES` and so on). It sends the command, environment,
folder and size to the server, which starts the command unless that session
is already running.

A Shell pane's shell needs Ghostty's shell integration: the prompt marks
(OSC 133) behind `roost shell` and the reload wait, the cursor shape, the
title and more. Ghostty applies it only to a shell it starts itself, and the
pane's command is now the relay, which it doesn't recognize. So the window
applies it, with Ghostty's own `shell_integration.setup`, to the shell from
Ghostty's config (`shellLaunch` in `terminal_pane.zig`). The result is the
shell's command line plus the variables integration sets, such as zsh's
`ZDOTDIR` or bash's `ENV`, which go to the relay as `--env`. The window does
it, not the relay, because that code needs Ghostty's global state, which
only the window sets up: setting it up loads shader and regex libraries and
logs to stderr, which in the relay is the pane itself. Agent and Editor
panes run `/bin/sh -c <command>`, which Ghostty never integrates.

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
Never both, or the program reads two answers. The one exception is the
program status query (`OSC 7501 ; ?`): Ghostty's app doesn't answer it, so
the mirror always does.

### Ending a session

- **The program exits:** the session ends, and the relay exits with its code.
- **You close a pane:** the window tells the server to end that session.
- **You quit the window:** its sessions end, as today. When it has panes in
  the server, the Quit dialog also offers Keep Running, and opening the
  project again attaches to the sessions it kept (decided 2026-12-07, built
  2026-12-08). Ending is the default because a kept session is invisible:
  an agent mid-task keeps spending tokens, and a dev server keeps its port.
  Keeping them doesn't help a reboot, which ends every process anyway;
  Shell text and agent resume cover that.
- **Reload or crash:** the relay dies with the window, which only detaches.
  The sessions keep running.
- **Nobody reopens the project** after a crash, or after Keep Running: the
  sessions keep running until it's reopened or the machine restarts, with
  no timer, since a timer would end work silently. `roost status --all` and
  the bar list the windows waiting to be reopened, and count them with the
  closed windows (decided 2026-12-07, built 2026-12-08).
- **The machine restarts:** every session ends, server included. No design
  keeps a process alive through a restart. What comes back is the layout,
  each agent's conversation (resume), and, if saved to disk, each pane's
  screen history (see below).

## As built

Built 2026-12-07, for Agent, Shell and Editor panes, on Linux, and on by
default after a week of daily use. `session-server = false` in
`~/.config/roost/config` turns it off. A window reads it when it starts,
and turning it off takes effect once the window has quit (see
[Which server is a window's](#which-server-is-a-windows)). Git and Files
panes run as before, popped up or not.

### The pieces as built

- **`core/session_proto.zig`:** the protocol, server names and file paths.
  Plain std, with tests.
- **`session_server.zig`:** `roost server <key>`. One thread around `poll`.
  The mirror is libghostty-vt's `Terminal` with 10 MiB of scrollback. When the
  window falls more than 4 MiB behind, the server stops reading the
  program's output until it catches up, which slows the program the way a
  slow terminal does. The server exits once its last session ends.
- **`core/kept_windows.zig`:** finds the windows that are gone while their
  sessions run on, for `roost status --all`, `roost reopen` and the bar.
  Plain std, with tests.
- **`core/session_state.zig`:** what the server hands to a new build of
  itself when it upgrades in place (see
  [Moving to a new build](#moving-to-a-new-build)). Plain std, with tests.
- **`session_attach.zig`:** `roost attach`, the relay. When no server
  answers, it starts one, detached in its own session, under a lock so two
  relays don't both start one. When none can start, it runs the command
  itself, so the pane still works. An Agent pane's relay gets
  `--agent <rules>`, which it passes on in its `hello`.
- **`session_client.zig`:** the window's side. It picks the window's server,
  builds the relay command, asks which sessions run, ends sessions, and
  leaves Shell panes' history for the server.
- **`shellLaunch` in `terminal_pane.zig`:** the shell's command and
  environment, with Ghostty's shell integration applied (see
  [Starting a pane](#starting-a-pane)).

### The protocol

Each message is a 5-byte header (a kind byte and a little-endian 32-bit
length) and up to 1 MiB of payload. The relay's first message, `hello`, is
JSON and carries the protocol version (1). The server answers with a JSON
`welcome`, or `refused` with a reason. After that, program output and
keystrokes go as raw bytes. Sizes are 8 bytes: columns, rows, and the
pixel width and height. `exit` carries the program's exit code, or 128 plus
the signal that ended it, as shells report it. `upgrade`, from the window,
carries the path of the build it runs (see
[Moving to a new build](#moving-to-a-new-build)). `list`, from the window,
asks which sessions run, and the server answers `sessions`: each name on a
line of its own, leaving out sessions that are ending (see
[Pop-ups](#pop-ups)). `status`, from `roost status --all`, asks what each
agent is doing, and the server answers `agents`, a JSON array of each Agent
pane's session, state and task (see
[A kept agent's state](#a-kept-agents-state)). A `hello` for an Agent pane
names its agent's rules for reading the screen (`agent`), and the server
ignores a field it doesn't know, so an older server reads it as before.

### Which server is a window's

A server's name is 16 hex digits hashed from the window's project folder and
a slot number. Its files live in `$XDG_RUNTIME_DIR/roost-sessions/`, a 0700
folder: `<name>.sock`, `.log`, `.lock`, and `.window`, a link to the window's
own socket.

When a window opens a project, it takes its own slot, then one whose
`.window` link points at a window that has died while its server still
answers, then the first slot no window holds (`pickSlot` in
`core/session_proto.zig`). A reload keeps the window's pid, so it gets its
own slot back. A window started after a crash, or after Keep Running, gets
the dead window's slot, and with it the server and its sessions, even when
a lower slot came free meanwhile. A second window open on the same folder
finds slot 0 held by a live window and takes slot 1, so it gets its own
server. The window also writes its project folder to `<name>.project`, since
the server's name is a hash, so `roost status --all` can name the project
while its sessions wait. A window that quits ends its sessions, then removes
its `.window` link and `.project` file, so its slot is free and its server
isn't listed while it ends them. Each session
is named by its pane's id, which the layout file now keeps for these panes
(`"pane"` on the leaf), and the layout is saved as soon as the window opens.

The server also records which window each session belongs to. Closing a
pane or quitting ends only the caller's own sessions, plus those of a
window that has died. When another window attaches to a running session,
the session moves to it, and the old pane says so and stays open, so
closing it ends nothing.

Turning the setting off takes effect once the window has quit. With it
off, a window still takes its own slot after a reload, or a dead window's
slot after a crash or Keep Running, when that server still runs sessions,
and keeps using it until it quits. Starting those panes outside the server
would run each program twice: a second agent on the same conversation, a
second Neovim on the same file. Quit ends them, as always, and the next
window starts its panes as plain panes.

### What replaced the design's gaps

- **`ROOST_SOCK` after a crash:** each session's program gets the server's
  `.window` link as `ROOST_SOCK`, not the window's socket. The window points
  the link at itself when it opens, so hooks reach whichever window holds
  the session. `ROOST_PANE` stays right, because the session keeps its
  pane's id.
- **The caller check:** `roost shell` and `roost run` are also accepted from
  processes below the window's server, found by its socket's peer pid. The
  server is the window's alone, so that's as strict as the window's own
  check.
- **The snapshot:** the formatter's output for the main screen and its
  scrollback, then the alternate screen when it's active. The cursor's
  shape and the title are added. When the size hasn't changed, the server
  sends a full-screen program `SIGWINCH` itself, so it redraws.
- **Prompt marks:** the formatter writes no OSC 133 marks, so after a
  snapshot the window couldn't tell its shell sits at a prompt, and
  `roost shell` would wait. A shell redraws its prompt, marks included, when
  its size changes, but not on a bare `SIGWINCH` (zsh and bash both checked).
  So when a new window attaches at the same size and the server's copy says
  the shell is at a prompt, the server makes the pty one row shorter, and
  gives the row back 150 ms later. The pause matters: two changes before the
  shell looks read as none. Older prompts higher up keep no marks, which
  only affects jumping between prompts there.
- **Shell pane history:** a quit saves each Shell pane's text, as without the
  server. When the project opens again, the window leaves a Shell pane's
  text in `<server>-<pane>.history` next to the server's socket, instead of
  writing it into the pane. If the server starts that session, it shows the
  text above the shell's first prompt and keeps it in its copy of the
  screen, so a later reload still shows it. If the session is already
  running, as after a reload, the server deletes the file, since its own
  copy has the text. Without this, a reload would show the history twice.
- **Neovim's address:** an Editor pane's Neovim listens at
  `<server>-<pane>.nvim` next to the server's socket, not at an address with
  the window's pid in it, so `roost open` still reaches it from a window
  started after a crash. Neovim takes over a stale socket file there by
  itself.
- **The reload wait:** a pane in the server no longer holds a reload up,
  since its program keeps running: not an agent in a turn or asking you
  something, a command in a Shell pane, or the Editor's unsaved work. What
  the window keeps for an agent still holds it: its note that you're
  typing a draft, which stops held text going in on top of it, and held
  text, which a reload reports as not sent.
- **New panes:** adding or closing a pane in the server saves the layout
  within 600 ms, so a window started after a crash knows its sessions.

### Keep Running

The Quit dialog offers Keep Running (`Alt+K`) when the window has panes in
the server. It names what they are (the agent, the shell, the editor) and
says first what's busy: the agent in a turn, or a command in the Shell pane.
Quit stays the default.

Keep Running quits the way a crash does, on purpose: the window saves its
layout and Shell text, stops its actions and services as on any quit, and
exits without sending `end_all`. Its `.window` link stays, pointing at a
window that's gone, which is how its sessions are found. Pop-ups in the
server stay too, and the next window brings them back (see
[Pop-ups](#pop-ups)). The dialog counts them with the layout's panes.

The sessions are then listed until a window picks them up:

- **`roost status --all`** prints `↺ <project> — working: <task>, running
  without a window`, and its JSON gets
  `"kept": [{"project", "name", "state", "task"}]`
  (`core/kept_windows.zig`). A server is listed when its socket answers and
  its `.window` link names a window that has died. The check connects
  without blocking, so a bar asking every second never hangs on a busy
  server. The state and task are the server's answer to `status` (see
  [A kept agent's state](#a-kept-agents-state)).
- **The bar** counts them with the closed windows under ↺, and lists each
  one with what its agent is doing. A click runs `roost reopen <folder>`.
  Their agents count in the bar's totals, so one that needs you turns the
  bar urgent, and a right click opens it.
- **`roost reopen`** opens a window for each, even when the project has
  another window open, since the new window takes the slot where they wait.
  With a folder, it opens only that one.
- **The window menu, the project chooser and a desktop launch** count them
  with the closed windows, so Reopen brings them back too.

Opening the project any other way, such as `cd && roost`, picks them up as
well.

### A kept agent's state

An agent left running without a window reports to nobody: its hooks go to
the window's link, which leads nowhere until a window takes the slot. So
the server tracks each Agent pane's state itself (since 2026-12-08), and
`roost status --all` asks it.

- **Which panes are agents.** The window gives an Agent pane's relay
  `--agent <rules>`, the id of the agent's rules for reading the screen
  (`agent_detect.Manifest`, picked from the agent's command as the window
  picks it). The relay passes it in its `hello`, and the server keeps it
  with the session, through an upgrade too. A session that an older build
  started learns it when a window attaches it again.
- **Its screen, read as the window reads it.** When an agent's program has
  printed something, the server reads its visible screen and title at most
  every 600 ms, with the same rules and the same tracker as the window
  (`core/agent_detect.zig`), so a turn that ends reads done. It reads
  whether or not a window is attached, so when the window goes, the state is
  already known. When a window attaches again, a done turn counts as seen and
  goes back to idle, as the window's own badge starts over.
- **Program status wins.** When the program reports with OSC 7501, its
  records decide the state, as they rank with hooks in the window
  (`session_proto.agentState`).
- **`status` answers** with each agent session's state, in the window's
  words (needs you, done, working, idle), and its task from the title
  (`agent_detect.titleTask`). `roost status --all` asks each server that
  `core/kept_windows.zig` lists, waiting at most 300 ms, and shows the most
  urgent state across its agents, with that agent's task. A server from
  before `status` doesn't answer, and its project is listed without a state.

### Pop-ups

Shell and Editor pop-ups run in the server, like the layout's panes, since
2026-12-08. A pane floated out of the layout keeps its session, and a
pop-up docked into it keeps its own.

- **Saved apart from the tree.** The layout file gains `"popups"` on its
  root object: each pop-up in the server, with its role, folder and pane
  id (`writeJson` in `core/pane_tree.zig`). An older build ignores the
  field. The user's default layout drops them, as it drops sessions.
- **Brought back only while they run.** A quit ends a pop-up's program but
  leaves it in the saved layout, so the file alone can't say whether one
  still runs. As it opens, the window sends its server `list`, and builds
  only the saved pop-ups whose sessions are named in the answer
  (`restorePopups` in `tree.zig`). So a pop-up comes back after a reload, a
  crash or Keep Running, and stays gone after a quit, after its program
  exits, or after a restart. With no answer within a second, none comes
  back, and their sessions wait in the server until the window quits.
- **Hidden.** A pop-up comes back behind its key, not showing. Ghostty
  creates a pane's terminal on its first resize, so a hidden pop-up's
  relay starts, and attaches, when it first shows. Until then its program
  runs on in the server, detached, as after a crash.

### Moving to a new build

A reload re-execs only the window, so the server would keep running the
build it started with until its last session ended. Now the window asks it
to move. When the window takes its server slot (`claim`), before it builds
any pane, it sends `upgrade` with the path of its own binary, unless its own
binary has been replaced on disk, since a window on an older build mustn't
move its server past itself. That happens after a reload, after a crash, and
on a project switch.

The server re-execs into that build in place:

- **Only when needed.** It compares the file at the path with the one it
  runs (`/proc/self/exe`, which still names the old file after a rebuild),
  by device and inode. The same file, or a missing one, and nothing
  happens.
- **At a clean point.** At the end of a round of the loop, when every
  message read has been handled, and never once the window has quit.
- **Only to a build that rehearsed taking over.** It first writes the
  state (below), then runs `<path> server --try-resume <fd>` in a throwaway
  process. That reads the state and builds each screen's copy from it with
  the same code as the real takeover, then takes a snapshot of each, as the
  first window to attach would. It gets none of the server's ptys, sockets
  or connections, and the copies it builds get no pty, so it can't reach a
  program. A build that fails, crashes or takes over 30 s is refused: the
  server logs why, with the exit code, and keeps its build. WHY: after the
  exec there's no going back, and since `roost reload` no longer waits for
  agents in the server, a crash there would cut off an agent mid-answer.
  With 150,000 lines of scrollback, the rehearsal took 36 ms on ReleaseSafe
  and 11 s on a Debug build. A build from before 2026-12-08 doesn't know
  the rehearsal, so a server never moves onto one. `--can-resume <format>`
  stays, for older servers, which ask it instead.
- **Keeping what can't be copied.** The pid stays, so the programs stay its
  children and it still gets their exit codes. The listening socket, each
  pty and each connection stay open across the exec, so a relay attached at
  that moment keeps relaying and never notices, and a relay that connects
  meanwhile waits in the socket's queue.
- **Handing over the rest** in a memory file (`memfd_create`), as a line of
  JSON and the bytes it points to (`core/session_state.zig`): which open
  file is which, each session's name, program, size, window and timers, the
  keystrokes and output not yet delivered, and a snapshot of each screen.
  The new build starts as `roost server <key> --resume <fd>`, builds each
  copy of the screen again from its snapshot, and takes it from there.
- **Prompt marks.** A snapshot has none, so a shell that was at its prompt
  gets the one-row-shorter nudge (`redrawPrompt`), and its redrawn prompt
  puts the marks back in the server's copy and in an attached window.
- **If the exec fails,** `execve` returns, the server closes those files on
  exec again, and goes on with its old build.

The format must keep working across builds: add fields with defaults, never
rename or drop one, and change `format` only when that can't be done.

A server started before 2026-12-08 ignores `upgrade`, as it ignores any kind
it doesn't know, so it keeps its build until a quit.

The design first planned to pass each pty to a new server process over the
socket (`SCM_RIGHTS`). That loses the programs' exit codes, since they would
stay children of the old process, and needs a second socket path while both
run. Re-exec in place has neither problem.

### Results

- **The gate holds:** `git -C vendor/ghostty diff --name-only v1.4.0` lists
  only `build.zig`.
- **Round-trip:** `roost session-check` replays recordings of Claude Code,
  Neovim, lazygit, yazi and bash. It cuts each recording at nine points,
  attaches a fresh terminal from the snapshot there, and feeds both
  terminals the rest. Every cut matched in text on both screens, styles,
  modes, cursor and title. The Claude Code recording is short: its start
  screen and typing at its prompt, not a streamed answer.
- **Keystrokes:** about 10 µs longer to echo (median 13 µs against 4 µs
  direct, p99 under 60 µs), against a limit of 1 ms. Measured on the
  ReleaseSafe build, with `cat` echoing through a pty.
- **Large output:** 60 MB of colored text, read by a Python loop, took 5%
  to 14% longer through the server than direct, against a limit of 20%. In
  a real window's Agent pane on Xvfb, where Ghostty itself is the
  bottleneck at 15 to 21 MB/s with software drawing, the same file showed
  no slower with the server than without (two runs each).
- **Survival:** in an isolated window on Xvfb, Claude Code (Haiku) kept
  writing an answer through `roost reload --now`, and another through
  `kill -9` of the window and a new window opening. The same Claude process
  ran throughout, its hooks set the new window's state to working and then
  done, and the new window showed the answer's end. A stand-in agent also
  ran `roost shell --wait` from the new window, and it ran in that window's
  Shell pane. Quit ended Claude and the server. Two windows on one folder
  each got their own server, and each window's hooks reached only that
  window.
- **Shell and Editor panes:** in the same kind of window, with zsh and
  again with bash, the shell got Ghostty's integration
  (`GHOSTTY_SHELL_FEATURES`, and `roost shell --wait` reported `false`'s
  exit code). A loop running in the Shell pane went on through
  `roost reload`, which no longer waited for it. The same shell and Neovim
  processes ran through a reload and a `kill -9`, and right after each, at
  an idle prompt, `roost shell --wait` ran at once, so the prompt marks came
  back. `roost open` moved the surviving Neovim from the new window. After
  a quit and reopen, the Shell pane showed its earlier text, once, and still
  did after a reload.
- **Upgrades:** in the same kind of window, on ReleaseSafe builds, with an
  Agent, a Shell and an Editor pane in the server. Build B, which logged an
  extra line, replaced build A, and `roost reload` moved the server onto it:
  the same server pid and the same programs, `/proc/<pid>/exe` no longer
  marked deleted, and B's line in the log. A loop in the Shell pane kept
  counting, and Neovim and the agent kept their screens. Right after a
  reload at an idle prompt, `roost shell --wait` ran at once, so the prompt
  marks came back. An upgrade asked for by hand, without a reload, kept
  three attached relays relaying. With 150,000 lines of scrollback in the
  Shell pane, an upgrade took 180 ms, including the check of the new build.
  An upgrade to `/bin/false` was refused and the server kept running, and a
  missing path was ignored. Quit still ended every program and the server.
- **Rehearsal:** in a window on Xvfb (2026-12-08), with a stand-in agent
  holding 150,000 lines of scrollback. Builds that crashed (SIGSEGV), hung,
  or exited 1 when rehearsing were refused, each time with the same server
  pid, build and agent. The rehearsal had only its standard files and the
  state's memory file open. A working build rehearsed, took over through
  `roost reload` while the agent was working, and kept the same server and
  agent: in 36 ms on ReleaseSafe, and 11 s on a Debug build.
- **Pop-ups:** in a window on Xvfb (2026-12-08, debug build). A Shell
  pop-up running a counting loop, and an Editor pop-up with unsaved text,
  came back hidden through `roost reload --now`, through `kill -9` of the
  window and a new one opening, and through Keep Running and reopening.
  Each time the same shell and Neovim processes ran on, the loop kept
  counting, and showing a pop-up showed its screen from before.
  `roost open` reached the Editor pop-up's Neovim after the crash. The
  Quit dialog named the editor when it was only a hidden pop-up. After a
  plain Quit and reopening, neither came back, and the saved layout dropped
  them. A Shell pane floated into a pop-up came back as a pop-up after a
  reload, with the same shell, and docked back into the layout.
- **Keep Running:** in a window on Xvfb (2026-12-08, debug build), with a
  stand-in agent counting in the Agent pane and `sleep 300` in the Shell
  pane. Ctrl+Q showed Keep Running, said a command was running and named
  the agent and the shell, and Alt+K closed the window. The server, the
  agent and `sleep` kept running, and `roost status --all` listed the
  project, in text and JSON. `roost reopen`, and `roost reopen <folder>`,
  opened a window that attached to the same processes. Quit from there
  ended them, the server exited, and its `.window` and `.project` files
  were gone. After `kill -9` of a window the project was listed too. With
  two windows on one folder, Keep Running in the second (slot 1) and Quit
  in the first (slot 0), the reopened window took slot 1, where the
  sessions waited.
- **A kept agent's state:** in a window on Xvfb (2026-12-08, debug build),
  with a stand-in agent named `claude` that changed its title and screen
  on command. After `kill -9` of the window, `roost status --all` said the
  agent was working, with its task, then done when its title showed the
  turn's end, needs you for a permission menu, and done again once the menu
  went. An OSC 7501 `blocked` report read as needs you, and clearing it
  went back to the screen's state. An upgrade in place kept the done state,
  and the server went on reading the screen. A new window that attached and
  was then killed left the agent idle, since the window had shown the
  finished turn.

### Known gaps

- **Not Git or Files panes,** popped up or not.
- **A hidden pop-up brought back isn't attached** until it first shows, so
  until then the Quit dialog can't say whether it's running a command.
- **Keep Running keeps only the server's panes.** Actions and services stop
  as on any quit, since they're the window's own children. Git and Files
  panes end too.
- **A kept agent's state comes from its screen,** unless it reports with
  program status, which Claude Code doesn't: its hooks report to the
  window. So a Claude Code release that changes its screen misleads the
  server as it misleads the window's screen reading (see
  [probing an agent CLI](development.md#probing-an-agent-cli)). And a
  session started by a build from before 2026-12-08 isn't known as an agent
  until a window attaches it again.
- **A server started by a window from before 2026-12-08** has no
  `.project` file, so `roost status --all` doesn't list it after a crash.
- **An upgrade loses what a snapshot loses:** Kitty graphics images and
  the prompt marks above the shell's current prompt.
- **Ghostty logs "shell could not be detected"** for each pane in the
  server: it tries its shell integration on the relay. Harmless.
- **Kitty graphics images** aren't in the snapshot.
- **Ghostty's password lock icon goes dark** in these panes, because the
  window's pty belongs to the relay, which is always raw.
- **Two windows on one folder share one layout file,** as before, so a window
  started after a crash may get the other window's pane ids. Its sessions
  then wait in its server until it quits.

## What the server gives Roost besides survival

The mirror's libghostty-vt terminal calls back on events, whether or not a
window is attached:

- **Program status (OSC 7501).** Read since 2026-12-08 (see
  [architecture](architecture.md#program-status-osc-7501)).
- **Shell integration marks (OSC 133) with exit codes.** `roost shell --wait`
  could read them from the server, instead of the copy of Ghostty's mailbox
  loop in `tickApp`.
- **Title, folder and progress (OSC 9;4) changes,** so agent state needs no
  screen reading in the window.

Reload no longer waits for agents in the server to be free (since
2026-12-08). And the Mac app would become another client: its libghostty
terminal runs `roost attach` the same way.

## What changes in Roost

- **`ROOST_SOCK` after a crash.** Each pane's processes keep the environment
  they started with. A reload keeps the window's pid, so the socket path
  stays right. A crash doesn't: the new window has a new pid, and hooks in a
  re-attached agent would write to a dead socket. The prototype points
  `ROOST_SOCK` at a link the window renews (see above).
- **The caller check** (`core/caller.zig`) accepts `roost shell` and
  `roost run` only from processes below the window's pid. Pane processes
  are the server's children, so the prototype accepts those below the
  window's own server too.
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
   old running server, so the protocol has a version from the first day.
   Handled since 2026-12-08: the server re-execs into its window's build in
   place, keeping its programs (see
   [Moving to a new build](#moving-to-a-new-build)). The new build
   rehearses taking over first, so one that can't read the state or crashes
   rebuilding the screens is refused. What can still go wrong is a new
   build that crashes later, in its loop, which ends the window's programs
   like any server crash.
3. **A server crash ends every pane in its window,** which is no worse than a
   window crash today, and should be rarer with no GTK or GPU code in it.
4. **Speed.** Two more hops per keystroke, and every byte is parsed twice.
   The prototype measures both.
5. **Environment drift.** A program keeps what it saw at start (`TERM`,
   colors). Low risk while the server and window run on the same machine
   with the same Ghostty.

## Plan

**Prototype** (built; see [Results](#results)): `roost server` and
`roost attach`, Agent panes only, on Linux, behind a setting that is off by
default. It's a go when all of these hold:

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

1. Shell and Editor panes, with Ghostty's shell integration (done
   2026-12-07); Keep Running in the Quit dialog (done 2026-12-08); pop-up
   panes (done 2026-12-08).
2. Program status (done 2026-12-08); drop the reload wait for agents too
   (done 2026-12-08); an agent's state from the mirror's screen, so a kept
   agent's state is known without a window (done 2026-12-08).
3. Server upgrades, so a reload also moves the sessions onto the new
   build (done 2026-12-08, by re-exec in place).
4. On by default, after a week of daily use in real windows (done). Then
   the Mac app, as a client (see [ROADMAP](../ROADMAP.md)).

## Screen history after a restart

A restart ends every process, so the server can't help there. What can come
back is what each pane showed. That's built, without the server: Shell
panes save their text on quit, reload and project switch, and show it again
when the project opens (see
[Windows and processes](architecture.md#windows-and-processes)). Once the
server exists, it can save the files instead, from its mirror.
