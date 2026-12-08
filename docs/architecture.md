# How Roost works

Roost is a GTK4/libadwaita window full of real Ghostty terminals, arranged as
role-typed panes, with an agent-aware layer wired around them. This page
explains how it's built and why. For building and testing, see
[development.md](development.md).

## Built on Ghostty without forking it

Roost's code imports Ghostty internals directly, so it has to compile inside
Ghostty's source tree. But it never edits Ghostty's files. The build is an
overlay:

- `vendor/ghostty` is a git submodule pinned to vanilla Ghostty `v1.4.0`.
- `build.sh` symlinks `src/roost/` and `src/main_roost.zig` into that tree.
- `patches/build.zig.patch` adds one build step that registers the `roost`
  executable and installs Ghostty's resources (shell integration, terminfo,
  themes) beside it. It's the only change to Ghostty's tree.

**The gate:** `git -C vendor/ghostty diff --name-only v1.4.0` must list only
`build.zig`. The question that set this rule was "will this stay maintainable
when Ghostty updates?", not "can we make it work?". Edits scattered through
upstream code are how a soft fork becomes unmaintainable, so we measure the
diff instead of trusting a convention.

### Embedding a Ghostty terminal

A Ghostty `Surface` is a real GTK widget (it subclasses `adw.Bin`), so it can be
parented into any container. Roost stands it up like Ghostty's own app does:

1. Create the core `App` once per process: the shared font grid, mailbox and
   surface registry.
2. Create Ghostty's GObject `Application`. It must be the default GTK
   application, because surfaces call `Application.default()` everywhere.
3. Drive `core_app.tick()` from Roost's main loop.
4. Create each pane with `Surface.new()`. The surface spawns its PTY, renderer
   and IO threads when it's realized.

Only `terminal_pane.zig` names `Surface`. Everything else goes through the
`TerminalPane` interface, so the terminal backend could be swapped without
touching layout or app code.

### Things Roost does without patching Ghostty

- **App id.** Ghostty derives it only from its `class` config, so Roost appends
  `--class=dev.scottzirkel.Roost` to its own argv before Ghostty reads config.
  It never sets `class` in the shared Ghostty config, which would change real
  Ghostty too.
- **Keys and notifications.** The same trick unbinds Ghostty's default
  `ctrl+shift+q` (quit) and `ctrl+,`, so Roost can use them for reload and
  Settings. It also turns off Ghostty's own desktop notifications, so there
  aren't two popups per event.
- **No positional arguments.** Ghostty parses argv as config, so a bare
  argument pops up a config-error dialog. Roost takes its inputs from the
  environment (`ROOST_PROJECT`, `ROOST_AGENT`) or the working directory.
- **Per-pane environment.** `Surface.new()` has no env option, but a surface
  spawns its child with its own config's `env` entries. Each pane gets a
  private copy of the app config with `ROOST_PANE` added
  (`GhosttyTerminalPane.applyConfig`).
- **Pane commands are `.direct`, never `.shell`.** Ghostty's termio (still
  in 1.4.0) keeps a `.shell` command string by pointer into the surface's config,
  which `initSurface` frees when setup ends, while the child spawns later on
  the IO thread (`execCommand` in `termio/Exec.zig`). When that memory is
  reused first, the pane runs garbage and shows "Command failed", for example
  `/bin/sh: $'\226-': command not found`. It's timing, so it struck long
  commands like the Files pane's most. `.direct` lists are cloned, so
  `GhosttyTerminalPane.create` turns every `.shell` string into
  `/bin/sh -c <string>` itself. Recheck when bumping Ghostty.
- **Hearing a command's exit code.** Ghostty reads the shell's
  end-of-command mark with its exit code (OSC 133;D), but passes the code
  only to its own notification code, never to the app embedding it (still
  so in 1.4.0). The mark
  crosses from the IO thread to the main thread as a `stop_command` message
  in the app's mailbox, which only Roost's loop empties. So Roost empties it
  itself: `tickApp` in `terminal_pane.zig` does what `App.tick` does and
  notes each start and end in the panes `roost shell` follows. Reading the
  queue just before `App.tick` would race the IO thread, which can push the
  mark while `tick` drains. `tickApp` mirrors `drainMailbox`, whose helpers
  are private, with an exhaustive switch, so a new message type stops the
  build. Recheck it against `App.zig` when bumping Ghostty.
- **System libraries.** `build.sh` passes `-fsys=fontconfig`, `freetype`,
  `harfbuzz`, `libpng` and `zlib`. Ghostty otherwise bundles its own copies,
  while GTK loads the system ones; with two copies in one process, a font
  upgrade crashed Roost when objects made by one copy were freed by the other.

## Source map

| File | What it does |
| --- | --- |
| `src/main_roost.zig` | Entry point: runs a `roost` command, the session server or its relay, or starts the window. |
| `src/roost/session_server.zig` | `roost server`: owns Agent, Shell and Editor panes' programs when the session server is on, keeps a libghostty-vt copy of each screen, replays it to a new window, and upgrades itself in place to its window's build. Also `roost session-check`, the snapshot round-trip test. |
| `src/roost/session_attach.zig` | `roost attach`: the relay a pane runs instead of its program when the session server is on. |
| `src/roost/session_client.zig` | The window's side of the session server: which server is the window's, the relay command, asking the server to upgrade or which sessions run, and ending sessions. |
| `src/roost/cli.zig` | The `roost` commands (`status`, `scratch`, `handoff`, `pr`, `output`, `run`, `open`, `shell`, `send`, `close`, `reopen`, `reload`): find the window's socket, ask, and print. |
| `src/roost/app.zig` | Startup, the window, the main loop, actions, dialogs, settings, and the wired-actions runner. |
| `src/roost/tree.zig` | The GTK side of the pane tree: a paned per split, a header box per pane, the widget moves for split, close and swap, and agent polling. |
| `src/roost/layout.zig` | `Workspace`, the thin layer between the app and the tree. |
| `src/roost/terminal_pane.zig` | The `TerminalPane` interface and its Ghostty backend, and Roost's run of Ghostty's app loop (`tickApp`). |
| `src/roost/scratchpad_pane.zig` | The Markdown scratchpad: live styling, autosave, and a GIO watch on its file for outside changes. |
| `src/roost/ipc.zig` | The socket (hook messages and requests) and desktop notifications. |
| `src/roost/shell_env.zig` | Running your login shell once per window, off the main loop, to read its environment. |
| `src/roost/services.zig` | Services: starting, watching and stopping them, picking them up after a reload, and the header's Services menu. |
| `src/roost/editor_remote.zig` | `roost open`: moves the Editor pane's Neovim through `nvim --server`. |
| `src/roost/config.zig` | `~/.config/roost/config`, a `key = value` file. |
| `src/roost/project.zig` | Project resolution, recent projects, and layout files. |
| `src/roost/git.zig` | Git helpers for worktrees, branch names, and a branch's state for a pull request. |
| `src/roost/proc.zig` | Run a command and capture its output. |
| `src/roost/process_env.zig` | Sets and clears Roost's own environment variables so new panes see them, and finds paths through that environment. |
| `src/roost/actions.zig` | The wired-actions data model and JSON loading. |
| `src/roost/md.zig` | The Markdown scanner behind scratchpad styling. |
| `src/roost/ansi.zig` | Strips escape sequences from action output. |
| `src/roost/core/pane_tree.zig` | The pane layout as plain data: the split tree, focus, pop-ups, which pane lies in a direction, closing and swapping, agent badges and sessions, and saving and reading layouts. |
| `src/roost/core/agent_detect.zig` | Agent-state detection from screen and title. |
| `src/roost/core/hook_msg.zig` | Parses the hook socket's messages. |
| `src/roost/core/control.zig` | Requests a client sends a window, the replies, and the agent's note on them. |
| `src/roost/core/backups.zig` | The Scratchpad copies saved before a replace or clear. |
| `src/roost/core/scratch_sync.zig` | What the Scratchpad does when its file changes on disk: reload, ignore, or back up before the next save. |
| `src/roost/hypr.zig` | Hyprland: each Roost window's workspace, and the rules and moves that put reopened windows back. |
| `src/roost/core/services.zig` | Services' approvals, log paths, restart backoff, and what a reload hands over. |
| `src/roost/core/shell_run.zig` | `roost shell`: which Shell pane takes a command, and following it from typed to ended. |
| `src/roost/core/held_text.zig` | Output waiting for an Agent pane's agent to be free: the queue, its limit, and when to paste and press Enter. |
| `src/roost/core/agent_msg.zig` | `roost send`: where a message goes, its label, and the limit on messages back and forth. |
| `src/roost/core/caller.zig` | Whether a request came from a process inside the window, for the requests only its own panes may send. |
| `src/roost/core/reload_wait.zig` | When a window asked to reload by `roost reload` may go ahead, and what it's waiting for, in words. |
| `src/roost/core/shell_env.zig` | Your login shell's environment, as services and actions get it: the script the shell runs, and reading its output. |
| `src/roost/core/resume.zig` | The Agent pane's command: each agent's resume flags, starting with its saved conversation (resume, or ask first) or a handoff, and the list `roost close --all` saves. |
| `src/roost/core/handoff.zig` | Handoffs: where one is kept, saving it, the line before it in the agent's first message, and starting a running agent over from one. |
| `src/roost/core/files_pane.zig` | The Files pane's command: yazi at the project's `files-dir`, sorted by its `files-sort`, and the yazi config built for a sort. |
| `src/roost/core/pull_request.zig` | The pull-request key: reading the branch, what can't become a pull request, the request to the agent, a draft from the commits, the commit-push-open script, and the link in its output. |
| `src/roost/core/worktree.zig` | Where a new worktree goes (`<repo>.worktrees/<branch>`), and the branch name offered to a second agent. |
| `src/roost/core/nvim.zig` | The Editor pane's command and its Neovim's listen address, and the expression that opens a file at a line. |
| `src/roost/core/sys.zig` | The process's one `std.Io`, its arguments and environment, and small helpers on them: time, random numbers, running a command. |
| `src/roost/core/posix.zig` | The POSIX calls Roost makes (sockets, pipes, fork, exec), kept under their old names since Zig 0.16 dropped most of `std.posix`. |
| `src/roost/core/git_head.zig` | Reads the checked-out branch from `.git/HEAD`, without running git. |
| `src/roost/core/session_proto.zig` | The session server's protocol, server names and file paths, and which slot a window may take. |
| `src/roost/core/kept_windows.zig` | The projects whose panes run on in the session server without a window (Keep Running, or a crash), for `roost status --all`, `roost reopen` and the bar. |
| `src/roost/core/session_state.zig` | What a session server hands to the new build when it upgrades in place: which open file is which, timers, undelivered bytes and screen snapshots. |
| `src/roost/core/claude_hooks.zig` | Checks and adds Claude Code hooks in `settings.json`, and tracks which ones run. |
| `integrations/omarchy/` | The Omarchy bar widget: a QML plugin that reads `roost status --all --watch`. |
| `src/roost/build_info.zig` | Generated by `build.sh`: where the clone lives, so Settings can point hooks at its `roost-notify`. |

`actions.zig`, `md.zig`, `ansi.zig`, `cli.zig`, `hypr.zig` and everything in `core/` use
only Zig's standard library, so they have standalone unit tests.

## The portable core

`src/roost/core/` holds logic that doesn't need a UI toolkit. Nothing in it may
import GTK, libadwaita, GLib or Ghostty; `scripts/check-core.sh` enforces that
on every build. The reason is macOS: a Mac Roost needs a native shell, but it
shouldn't need a second copy of the logic. Anything that works on plain data
belongs in `core/`; anything that touches a widget stays outside it.

The pane layout is the biggest piece. `core/pane_tree.zig` holds the tree and
makes its decisions; `tree.zig` gives each node its GTK widgets and moves them
to match. `PaneTree(LeafView, SplitView)` makes the tree type, and each node
carries the platform's own data in its `view` field (GTK keeps a pane's
widgets there), so one allocation holds both. Where a decision depends on a
divider the user can drag, the model asks the platform through a `RatioFn`:
GTK answers from the live `GtkPaned`.

What each pane runs is plain data too: the Agent pane's resume command
(`core/resume.zig`), the Editor pane's `$EDITOR` and Neovim address
(`core/nvim.zig`), and the Files pane's yazi command (`core/files_pane.zig`).
`tree.zig` only reads the environment and hands the command to Ghostty.

## Panes and layout

- **A binary tree of splits,** shown as nested `GtkPaned`s. Each leaf is a
  role-typed pane: Agent, Shell, Git, Editor, Files or Scratchpad. Git runs
  lazygit and Files runs yazi when they're on PATH, else the shell. The default
  is a 2×2 of Agent, Git, Shell and Scratchpad.
- **Group splits.** A tree's outer divider is shared by everything on each
  side, so "split this whole column or row" (`Ctrl+Shift+Alt+R`/`D`) is what
  lets you build grids with independent dividers.
- **Per-project layouts.** Each project directory gets
  `~/.config/roost/layouts/<hash of path>.json`, with split sizes. Switching
  projects saves the old layout and restores the new one. An optional
  `default-layout.json` replaces the built-in 2×2.
- **Spatial focus.** Directional focus and swap lay the tree out as rectangles
  from each split's live ratio, then pick the pane with the most overlap in
  that direction. Swapping keeps each pane's size.
- **Moving a pane changes the layout's shape.** Swap never does: it only trades
  two panes' places. Move (`planMove` and `rehang` in `core/pane_tree.zig`)
  takes the pane out, so its sibling fills its space, and splits the pane
  beside it that way along that pane's longer side, as Hyprland's movewindow
  does. Along the move, the moved pane takes the near half; across it, the
  half on its own side. Into its own sibling it trades places, so pressing the
  key again keeps it going. With no pane beside it (a pane only diagonal to it
  doesn't count), it runs along that whole edge of the window, at up to half
  of it. `rehang` reuses the pane's old split node, so a move allocates
  nothing; the GTK side gives it a new paned for its new direction.
- **A second agent gets its own worktree.** Adding an Agent pane while an
  agent runs in the folder the new pane would start in (the focused pane's),
  in a git repository, opens a dialog first (`offerSecondAgentWorktree` in app.zig): **Worktree
  Here** makes a branch and worktree and adds the pane running there,
  **New Window** opens the worktree in a new window, and **Same Folder**
  (also Esc) adds the pane in that folder. It offers the first free
  `agent-N` branch. Only this window's panes count; another window on the
  same checkout doesn't.
- **A pane can have its own folder.** Any terminal pane, not a Scratchpad.
  The leaf keeps it (`dir`, an inline `PaneDir` in `core/pane_tree.zig`),
  the layout saves it as `"dir"`, and the pane starts there, so an Agent
  pane's resume continues the worktree's own conversation. Its header names
  the worktree's branch, read from `HEAD`: "Git · agent-2". A saved folder
  that's gone (a removed worktree) starts the pane fresh in the project's
  folder. The window itself (title, status, branch) stays on the project.
- **New panes follow the focused pane's folder.** Adding or splitting a pane
  (`wrapInSplit`) starts the new one in the focused pane's folder, so with a
  worktree's agent focused, `Ctrl+Shift+G` opens lazygit on that worktree.
  Panes already open stay where they are.
- **Commands follow the asking pane's folder.** `roost shell` and `roost run`
  send the caller's `ROOST_PANE`. `roost shell` types only into a Shell pane
  in that pane's folder, and opens one there when there's none, so an agent
  in a worktree never runs a command in the project's checkout. `roost run`
  runs the action in that folder, unless the action names its own `cwd`.
  An action you start yourself, from the menu or the palette, runs in the
  focused pane's folder the same way. Either way its output, when routed to
  an Agent or Shell pane, goes to one in that folder (`Tree.routeToRole`):
  a worktree's results never reach the project's agent. Services stay on
  the project's folder.
- **Pop-ups hang outside the tree** (`popups` and `shown` in
  `core/pane_tree.zig`). A pop-up is a Shell, Git, Editor or Files pane over
  the layout, at most one per role (`Role.popsUp`). Agent panes stay in the
  layout, where their badges, hooks and saved sessions are, and the
  Scratchpad is one file. Walking the leaves skips pop-ups, so pane numbers,
  `roost output` and `roost shell` never see one; `byId` finds them, so a
  hook or `roost run` from one still works. The saved layout keeps only the
  pop-ups in the session server, apart from the tree (see below). `focused`
  stays a pane in the layout: while a pop-up shows it has the keyboard
  (`active`), and `focused` is the pane that gets it back.
- **A hidden pop-up keeps running.** Its key toggles it (`planPopup`): hide
  when it shows, else show it, or open one in the focused pane's folder.
  GTK side, the tree's root widget is a `GtkOverlay` holding the layout, a
  backdrop and every pop-up's box. A hidden pop-up's box stays there,
  invisible, so its terminal isn't torn down and set up again each time.
  `onPopupPosition` (the overlay's `get-child-position`) centers a pop-up at
  80% of the window.
- **Anything that goes to the layout hides the pop-up.** `focusNode` hides
  it first, so focus keys, splits, adds and moves all put it away; resize
  does too, so you see what changes. The backdrop dims the layout and takes
  its clicks: a click there hides the pop-up (through the window's
  `hide-popup` action, since the `Tree` moves and GTK can't hold its
  address), and the pointer can't focus a pane underneath. If focus reaches
  the layout some other way, the focus-widget handler hides it too. A
  background pane that closes moves the layout's focus in the model only.
- **Docking and floating** (`planFloat`), like Hyprland's togglefloating.
  With a pop-up showing, the float key docks it beside the focused pane
  along its longer side, as adding a pane does (`hangBeside`). Otherwise it
  floats the focused pane: out of the layout (`unhang`), into the overlay,
  showing. Not the only pane, and not when its role has a pop-up already.
- **Panes close when their process exits.** Closing the last pane quits.
  A pop-up's process exiting closes the pop-up only. An Agent pane's
  process is the shell that runs the agent, which closes only on a normal
  quit (see "An agent that stops keeps its pane" below).
- **Ctrl+Z in an Agent pane is Claude Code's undo.** Ctrl+Z would suspend
  `claude` with no shell to resume it. A capture-phase key handler sends byte
  `0x1F` (Claude's undo) instead. Other panes keep normal suspend.

## Windows and processes

- **Every window is its own process,** so a hang or crash in one can't take
  down the others. The recent-projects file is the only shared state.
- **From a terminal,** `cd project && roost` opens that directory.
- **From the desktop launcher,** Roost opens the last project. If another Roost
  is already running, it opens the project chooser instead, so each window
  picks its own project.
- **New windows from inside Roost** are detached child processes.
- **Quitting exits without tearing the window down.** After the confirmation,
  Roost stops running actions, saves the layout and any pending scratchpad
  edit, removes its socket, and calls `_exit`. Letting GTK destroy the
  terminals sometimes crashes inside the NVIDIA driver (see
  [the close crash](development.md#the-pane-close-crash)), and the process is
  ending anyway. The processes in the panes end as their terminals close.
- **Reload** (`Ctrl+Shift+Q`) saves the layout and re-execs the binary in
  place, so a fresh build takes over the same window. It re-execs `argv[0]`,
  not `/proc/self/exe`, because after a rebuild that link points to the
  deleted old file.
- **`roost reload` waits for the window to be free** (`controlReload` and
  `tickPendingReload` in app.zig, rules in `core/reload_wait.zig`). It
  answers at once with what it waits for, then the 600 ms detection timer
  checks: no agent working or asking, no draft or held text for an agent,
  no running action, every Shell pane at its prompt (Ghostty's
  `cursorIsAtPrompt`, which needs its shell integration), and, last,
  Neovim in the Editor pane without unsaved changes. That last one asks
  Neovim asynchronously (`editor_remote.checkUnsaved`) and again every 5 s
  while there are some; a Neovim that doesn't answer doesn't hold the
  reload up, since its swap files keep its edits. Panes in the session
  server don't count, since they survive the reload: not an agent's turn
  or question, a Shell pane's command or the Editor's unsaved changes. An
  agent's draft and held text still do, as the window keeps those. A
  window whose `/proc/self/exe` doesn't end in " (deleted)" is already on
  the latest build and says so instead. `--all` asks every window, the caller's own
  last, as `close --all` does.
- **A reloaded window keeps its workspace.** The re-exec replaces the
  window, and Hyprland opens a new window on the workspace you're looking
  at, so `reload --all` would gather every window there. So a window that
  isn't the one in use (`keepPlace` in app.zig) adds a Hyprland rule, as
  `roost reopen` does, sending its new window to its workspace without
  focus, and hands the rule's name and the workspace to the new build in
  `ROOST_RELOAD_RULE` and `ROOST_RELOAD_WORKSPACE`. Once Hyprland lists
  the new window, the new build moves it if the rule missed and turns the
  rule off (`onPlaceTick`). The window in use reloads where you are, with
  focus.
- **Reload keeps the agent's conversation.** Each Agent pane remembers the
  Claude session its hooks last reported. The SessionStart hook reports it as
  soon as a conversation starts or is resumed; without it, a reload before the
  first prompt would have no session to resume. Reload passes the sessions to the
  new image in `ROOST_RESUME_SESSIONS`, one per Agent pane in tree order. The
  restored panes then start `claude --resume <id>`. When Claude can't find
  the conversation, a new one starts instead, so the pane doesn't ask. The
  window tells the two apart by its hooks: Claude's SessionStart hook runs
  within a fraction of a second when a resumed conversation loads, and not
  at all when there's none (it says "No conversation found" and exits 1;
  checked with Claude Code 2.1.339). So a resume that fails before any hook
  reported (`heard` on the pane, returned by `agent-stopped`) found
  nothing, and one that fails after is a crash, which asks (below). Without
  hooks, or a window to ask, it goes by time instead: a failure within 10
  seconds (`resume_grace_s` in `core/resume.zig`) found nothing. The
  variable is cleared at startup, so new windows and later panes start
  fresh.
- **An agent that stops keeps its pane.** The Agent pane's shell outlives
  the agent (no `exec`). When the agent ends with an error, the shell runs
  `roost agent-stopped`, then asks: Enter starts it again, picking its
  conversation back up, `n` starts a new one, and Ctrl+D closes the pane.
  Exit code 0 and Ctrl+C's 130 are a normal quit and close the pane as
  before. WHY: a closed pane is saved out of the layout at once, so a crash,
  or an install that broke under the agent (2026-12-08: an Omarchy update
  swapped how Claude is installed), used to drop every Agent pane and its
  conversation, and the next open had nothing to resume. `roost
  agent-stopped` is a hidden command the pane runs by Roost's full path
  (`session_client.exePath`). It sends the `agent-stopped` request, which
  resets the pane's agent state, so a reload doesn't wait on a turn that
  will never end, and answers with the pane's session: the one its hooks
  reported last, which a fresh pane didn't have when its command was made.
  It also marks the pane `stopped`, which holds text for the agent
  (`roost send`, an action's output): typed into the question, it would
  answer it. Once the question is answered, `roost agent-stopped
  --restarting` clears the mark, as does any hook the agent reports.
  Before asking, the shell runs `stty sane` and switches off the keyboard
  and mouse modes a crashed agent may leave on, or Enter wouldn't reach
  `read`. It traps SIGINT with a handler, so Ctrl+C meant for the agent
  doesn't end the shell, while the agent, which a handler isn't passed on
  to, still gets it.
- **Other agents resume without a session id.** They have no hooks to report
  one, so once screen reading sees an Agent pane's agent working, the pane
  saves `last` as its session (`noteConversation` in `core/pane_tree.zig`).
  It then resumes with the agent's flag for "continue the last conversation
  in this folder": `codex resume --last`, `opencode --continue`, `gemini
  --resume latest` and others, listed in `rules` in `core/resume.zig`. Each
  flag must stay inside the folder, so a pane never picks up another
  project's conversation. That was confirmed from each agent's `--help` or
  source, without running it; the comment on each rule says which. Crush
  keeps the scope only while its `data_directory` stays relative, which is
  its default. Claude without hooks gets `claude --continue` the same way;
  a session id a hook reports later replaces `last`. Two Agent panes running
  the same agent in one folder would both continue the same conversation,
  which is rare enough to accept.
- **The layout file keeps each Agent pane's session too,** as `"session"` on
  its leaf, so a quit or a crash doesn't lose it. A hook reporting a new
  session marks the tree (`sessions_changed`), and the agent-poll tick saves
  the layout within 600 ms. Opening the project then builds the Agent pane
  with a shell command that asks `Resume your last conversation in this pane?
  [Y/n]` before starting the agent (`core/resume.zig`). A question in the pane,
  not a dialog, because the pane's command is fixed when the tree is built.
  Sessions in the user's default layout are dropped: they belong to another
  project.
- **Which start a pane gets:** a reload's queued session resumes at once; so
  does `roost reopen`, which sets `ROOST_RESUME_SAVED` and queues the saved
  layout's sessions the same way. Otherwise a saved session is asked about,
  and no session starts fresh.
- **Agent, Shell and Editor panes can outlive the window,** with
  `session-server = true`, a prototype that is off by default. The pane runs
  `roost attach`, a relay, and its program runs in a small server per
  window, so a reload or a crash only detaches it, and the next window
  attaches again and gets its screen back. Shell and Editor pop-ups run
  there too: the layout saves them as `"popups"` on its root object, and the
  next window asks the server which sessions still run (`list`) and brings
  back those pop-ups, hidden. The window applies Ghostty's
  shell integration to a Shell pane's shell itself, since Ghostty sees only
  the relay. A reload moves the server onto the new build as well: the
  window asks it to, the new build rehearses taking over in a throwaway
  process, and the server re-execs in place, keeping its programs, ptys
  and connections. How it works, what it measured, and its gaps are in
  [session-server.md](session-server.md#the-prototype).
- **Shell panes keep their text** (`core/screen_history.zig`). Quit,
  reload and switching project save each Shell pane's main screen and
  scrollback, at most 10,000 rows, with Ghostty's own formatter
  (`ScreenFormatter`, VT output): text, colors and links, but no modes,
  cursor or palette, so palette colors follow the theme it's shown under.
  Files go in `$XDG_STATE_HOME/roost/screens/<hash of project>/`, named by
  the pane's place in tree order and its role (`3-shell.vt`). The layout is
  saved at the same moment and built in the same order, so the places
  match. Opening the project writes each file into its new pane with
  `processOutput`, termio's own path for a program's output, from the
  surface's `init` signal. Ghostty emits that right after it creates the
  terminal, on the first resize, and before the program has had time to
  print. Then the folder is removed, so history shows once, and a crash,
  which saves nothing, can't bring back older history. The folder is 0700
  and the files 0600, since scrollback can hold secrets. A Shell pane in
  the session server hands its text to the server instead, which shows it
  only when it starts the shell afresh
  ([session-server.md](session-server.md#what-replaced-the-designs-gaps)). Only Shell panes:
  the Agent's conversation comes back by resuming it, and the Git, Editor
  and Files panes run full-screen programs, whose main screen holds only
  leftovers such as lazygit's "Not in a git repository" question.
- **Handoffs** (`core/handoff.zig`). `roost handoff save` sends
  `handoff-save` with the text and the caller's `ROOST_PANE`, and the window
  writes it for that pane's folder to
  `$XDG_STATE_HOME/roost/handoffs/<folder name>-<hash of path>.md`, by way
  of a temporary file, so a crash never leaves half of one. The file's
  modified time is when it was saved. Outside the repo, so it never shows in
  `git status`. Only from the window's own panes, like `run` and `shell`.
- **The question offers the handoff.** Agent panes built while a project
  opens (`Tree.building`) add the folder's handoff to their question
  (`Start.offering` in `core/resume.zig`); panes added later don't ask. The
  handoff choice runs `exec claude "$(printf '%s\n\n' '<intro>'; cat
  '<file>')"`, so the shell reads the file as the agent starts, and the
  command stays short. Only agents whose rule has `first_message` take a
  first message as an argument, so only Claude is offered one.
- **Start Fresh from Handoff starts over in the pane** (`handoff.Restart`).
  Once the agent's hooks say it's done or idle, for 1.5 s, and you aren't
  typing to it, Roost pastes `/clear` and presses Enter. When the
  SessionStart hook reports the new session, or after 5 s, it pastes the
  intro and the handoff and presses Enter. Text held for the agent waits
  meanwhile. It stays in the pane because closing a pane can crash on
  NVIDIA (the close crash in development.md), and it needs hooks because
  only they say for sure the agent is free. With no agent running in the
  focused pane's folder, a new Agent pane starts with the handoff command.
- **`roost close --all`** asks every window for `close`. The window answers,
  then quits 150 ms later through the normal quit path minus its question, so
  it saves the layout with its sessions. The CLI first writes the projects to
  `$XDG_STATE_HOME/roost/closed-windows.json`, with each window's Hyprland
  workspace from `hyprctl clients -j`, and closes its own window last,
  since that ends the CLI too. It waits for each pid to exit, and names any
  window that didn't, such as one on an older build.
- **`roost reopen`** starts a detached window per saved project that has none
  open (`setsid`, like "open in a new window"), then removes the list so a
  second run doesn't double up. It also starts one per project whose panes
  run on in the session server without a window (Keep Running, or a crash;
  `core/kept_windows.zig`), even when the project has another window open,
  since the new window takes the slot where those panes wait. With a folder
  it opens only that project's window and keeps the list.
- **`roost close --all --reopen`** reopens once every window has closed, since
  a window still running counts as open and would be skipped. Outside Roost
  the CLI runs the reopen itself. In a pane, the CLI dies with its own window,
  so before closing that one it starts `roost reopen` detached with `setsid`
  and `ROOST_REOPEN_AFTER=<the window's pid>`, and that reopen waits up to
  30 s for the pid to exit first.
- **The window and the bar run the CLI** for both, so there's one
  implementation. Close All Windows (`Ctrl+Shift+Alt+Q`, the window menu)
  lists the windows from `roost status --all --json`, run asynchronously,
  since the window answers that request too and its loop must keep running.
  On confirm it starts `roost close --all --yes`, detached with `setsid`, so
  it outlives the window; it inherits our `ROOST_SOCK`, so it closes this
  window last. The Quit dialog's Close All Windows does the same without the
  list. Reopen (the window menu, the chooser) starts `roost reopen`. They run
  argv[0], since `/proc/self/exe` points at a deleted file after a rebuild.
- **A desktop launch with no Roost running reopens the closed windows** when
  there's a saved list, or panes running without a window: the process
  starts `roost reopen` and exits before building a window of its own. Once
  reopened, the list is gone, so the next launch opens the last project as
  before.
- **`roost status --all --json` adds `"closed": N`** while windows are saved
  for reopening, and `"kept": [{"project", "name", "state", "task"}]` while
  panes run on without a window, with what their agent is doing, from the
  session server (see
  [A kept agent's state](session-server.md#a-kept-agents-state)). The bar
  widget stays visible on either, shows ↺ and the count of both, lists each
  kept project with its agent's state (a click starts
  `roost reopen <folder>`), counts kept agents in its totals, and offers
  Reopen; its Close all needs a second click.
- **Reopened windows go back to their workspaces** on Hyprland (`hypr.zig`).
  Before starting each window, `reopen` turns on a named rule
  (`roost-reopen-<n>`) matching its first title, `Roost — <project>`, plus
  ` · <branch>` in a repo. The rule sends the window to its workspace
  silently, without focus. A rule set at open avoids the flash of moving it after it shows.
  Once the windows answer on their sockets, it moves any that landed
  elsewhere by pid, then turns the rules off. Without Hyprland it skips all
  of this.

## Agent awareness

Roost tracks each Agent pane's state: working (●), needs you (🔔), done (✓) or
idle. The window title starts with whichever state most wants you, so the
taskbar shows it too. State comes from three sources. Hooks and the agent's
own program status reports rank together, and whichever reported last
shows; screen reading only fills the gaps.

### Hooks

- Each process listens on `$XDG_RUNTIME_DIR/roost-<pid>.sock` and exports the
  path as `ROOST_SOCK`. Each terminal pane also gets its own `ROOST_PANE`
  number.
- Claude Code hooks run `scripts/roost-notify`, which sends one line:
  `[pane=<id>] [hook=<Event>] [session=<id>] <event> [message]`. Events are
  `working`, `needs-input`, `done`, `session`, which only records the
  session, and `idle`; `core/hook_msg.zig` parses them.
- **Claude's idle reminder isn't "needs you".** The Notification hook fires
  for a question (a permission prompt, `notification_type` `permission_prompt`
  or `elicitation_dialog`) and also for the "waiting for your input" reminder
  a minute after a finished turn (`idle_prompt`). roost-notify reports the
  reminder as `idle`, which shows done and raises no popup, so a finished
  agent doesn't turn its window, and the bar, red. An older Roost drops the
  unknown word, with the same result.
  `hook=` names the Claude Code hook that ran, and `session=` the Claude
  session, for reload. Roost exports `ROOST_PROTOCOL=3` to say which fields it
  understands, because an older Roost drops a line with a field it doesn't
  know.
- The event updates that pane's badge. An unknown pane, or a non-Agent pane,
  changes no badge but still gets its popup. A line with no pane id goes to the
  first Agent pane.
- `needs-input` and `done` raise a desktop notification titled with the
  project, such as "roost — Agent needs you". An optional sound plays through
  `canberra-gtk-play`, since gio notifications are silent.
- Agent popups show the Claude logo (`src/roost/icons/notify/claude.png`),
  and Roost's own popups (action results, hook warnings) show the Roost logo.
  Roost sends each as a file path in the clone, not an icon-theme name, so
  they don't depend on another app installing its icon. A popup whose icon
  the daemon can't find shows as a "?" tile in the Omarchy shell.
- Once a pane reports through a hook, Roost stops reading its screen for good.
  That's why the `working` hooks matter: without them a pane stays on ✓ through
  its next run.
- Reads are asynchronous, so a client that connects and stalls can't freeze
  the window. Sockets left behind by dead processes are swept at startup.
- Every popup uses the same notification id, but ids are tracked per process,
  so one window's popup never replaces another's.

### Requests: status and the Scratchpad

The same socket answers requests (`core/control.zig`). A client sends one
line: a request word, then for some requests a JSON object with the argument.
The window replies with one line of JSON and closes.

- **`status`** returns the window's pid, project, branch, most urgent agent
  state and that agent's task. `roost status --all` finds every window by its
  `roost-<pid>.sock` file and asks each one; `--watch` asks again every
  second and prints only when something changed, so a bar runs one process
  instead of one per poll.
- **The branch comes from `.git/HEAD`,** not from running git. Requests are
  answered on the main loop, and a bar asks every second.
- **The task comes from the terminal title.** Claude Code names its task
  there after a status mark: "◐ Fix login redirect" while working, and
  "✳ Fix login redirect" while it asks and once it's done
  (`agent_detect.titleTask`). Before the first prompt it shows "✳ Claude
  Code", and before Claude sets a title the pane shows the shell's, so a
  title without a mark, or Claude's own name, is no task. Only manifests that
  set `title_names_task` are read: other agents put their directory or a
  status word there. With several Agent panes, the task is from the first
  pane in the most urgent state that names one (`PaneTree.agentTask`), so it
  matches `state`. Older clients skip the field; older windows leave it out.
- **The reply is written asynchronously,** like the read, so a client that
  asks and never reads can't stall the window.
- **Request words never collide with hook events.** An older Roost reads a
  request as an unknown event and closes without a reply, so clients list it
  with only its pid.
- **`scratch-read`, `scratch-append` and `scratch-replace`** are
  `roost scratch`. They act on the window's first Scratchpad pane. An append
  adds a new paragraph at the end; a replace swaps the whole text, and
  `roost scratch clear` is a replace with none. Each is one undo step, and
  autosave writes it like typing. The text travels as JSON, so its newlines
  stay inside the one line.
- **The agent may remove what you wrote, but only when you ask.** It reads,
  makes the change, and sends the whole text back. The agent note says so;
  the window can't tell who asked. A replace loses anything typed between the
  read and the write, and `Ctrl+Z` brings that back too.
- **A replace saves the old notes to disk first** (`core/backups.zig`), in
  `<stem>-backups/` next to the notes file, keeping the newest 10. GTK keeps
  undo history only while the window is open, and autosave writes the new text
  within a second, so after a reload the copy is the only way back. If the copy
  can't be written, the replace doesn't happen. The reply names the copy, and
  the CLI prints it, so the agent can restore it.
- **A line ends at a newline, or when the client closes.** Requests send a
  newline so they can wait for the answer; `roost-notify` just closes. Reads
  continue until the line is complete, up to 512 KB. Hook lines are still cut
  at 1 KB.
- **`output`, `actions`, `run`, `open` and `shell` need more than the workspace,** so
  the server hands them to a `Host` (`onControlRequest` in `app.zig`) with a
  `Pending` reply. The host finishes it once, now or later. The connection
  stays open until then, which is how a waited `run` answers when the action
  ends and `open` answers when Neovim has moved. The request's strings live
  only for the call, so the host copies what it keeps.
- **`output` reads a pane or an action.** A number counts panes in tree
  order, like Alt+1…9. A role name reads the first pane with that role. Any
  other word is an action label, matched without case: a running action's
  output so far, else its last run's. Each action's last output is kept
  (its last 1 MB), and forgotten when a project switch reloads the actions.
- **`run` only runs actions,** found by label, never a command. Without
  `wait` it starts the action like the menu does and answers at once. With
  `wait`, the result goes back to the caller and the routes are skipped, since
  the caller is usually the agent the routes would reach. No modal opens for
  a waited run.
- **`open` steers Neovim, and only Neovim.** When `$EDITOR` (else `$VISUAL`,
  else `nvim`) is Neovim, an Editor pane starts it with `--listen
  $XDG_RUNTIME_DIR/roost-nvim-<pid>-<pane>-<random>`; the random part keeps a
  reload's new Neovim from meeting the old socket. `open` runs `nvim --server
  <addr> --remote-expr <expr>`, where the expression is Lua through
  `luaeval` (`nvim_exec_lua` isn't callable from an expression). It skips
  `:edit` when the file is already showing, which would refuse a modified
  buffer. The run is asynchronous with a 5-second limit, so a Neovim stuck on
  a prompt never blocks the window. It doesn't focus the Editor pane, since
  you may be typing to the agent. Other editors have no such door, so `open`
  says it needs Neovim.
- **`shell` types into the Shell pane** (`controlShell` in app.zig, rules in
  `core/shell_run.zig`). It picks the first Shell pane at an empty prompt.
  "At a prompt" is Ghostty's `cursorIsAtPrompt`, from the shell
  integration's OSC 133 marks; "empty" means no input cell with text from
  the prompt's first row to the cursor, since the shell marks what you type
  as input (133;B). A pane running something, on the alternate screen, with
  a draft, or without the integration is refused with the reason. With no
  Shell pane, it opens one beside the focused pane and puts focus back, then
  waits up to 15 s for its prompt. A new pane starts its shell on its first
  resize, which doesn't come while the window is off screen, so then it says
  so.
- **Typing is a paste, then Enter,** like held text for an agent. The paste
  is bracketed, so a multi-line command reaches the shell whole, and control
  characters other than tab and newline are refused, so a command can't
  break out of the paste. A pane with a run in flight counts as busy, so a
  second `roost shell` can't type before the shell has started the first.
- **Following a run.** Just before typing, the pane is watched (`tickApp`
  notes its 133;C start and 133;D end). A 100 ms timer runs while any run is
  in flight. Without `wait`, the reply goes out once it's typed and the run
  is dropped once it starts. With `wait`, the reply carries the exit code
  and the output once the shell is back at its prompt (or 1 s after the
  end). The output is the command's output cells between its prompt and the
  next, Ghostty's own `highlightSemanticContent`, so the typed command and
  the new prompt stay out; when the prompt has scrolled out of the
  scrollback, it's what's left above the new prompt. A command the shell
  hasn't started after 5 s is cancelled with Ctrl+C. That's an unclosed
  quote or the like, and left there, the next command would be typed into
  it: with some prompt themes, zsh's integration marks a continuation prompt
  like a fresh one (its line-init fallback, `133;P;k=i`), so the pane would
  look empty. One you leave that way yourself can't be told apart.
- **`run`, `shell`, `handoff-save`, `pr` and `pr-draft` come only from the
  window's own panes** (`core/caller.zig`). `run` and `shell` run commands
  in the window's project, a handoff becomes an agent's first message, and
  a pull request ends in a push, so only its own agent, or you, should send
  them. The window reads which process
  connected (`SO_PEERCRED`) and walks up its parents through
  `/proc/<pid>/stat`. A process in one of its panes, or a tool its agent
  ran, reaches the window's own pid; anything else is refused and told to
  message that window's agent with `roost send` instead. So another
  window's agent can ask, and this window's agent decides what to run,
  under its own permissions. A process a pane started and then left behind
  (`setsid`, its parent gone) reads as outside. It isn't a wall against a
  hostile program, which could type into a terminal some other way; it
  keeps one window's agent out of another window's shell.
- **`send` messages another agent** (`roost send`, rules in
  `core/agent_msg.zig`). The CLI first asks its own window `sender`, with
  its `ROOST_PANE`, and gets back the pane's number, role and hop count.
  Then it sends `send`, with that sender, to the window the message is for:
  its own for `agent` or a pane number, or the window whose project name or
  path matches, found the way `status --all` finds windows. That window
  picks the pane (the first Agent pane that isn't the sender's, or the
  numbered one, which has to be an Agent pane), labels the text and holds
  it in the pane's queue like action output. So it waits until the agent is
  free and goes in with Enter. A message never replaces another one, and
  past 5 waiting the sender is refused. Like a `roost shell` command, a
  message may hold tabs and newlines but no other control character, so it
  can't break out of the paste.
- **The label follows Moe's rules (its D42).** It says who sent the message,
  that it isn't from the user, that it changes nothing about what the agent
  may do, and how to answer: `roost send 2`, or `roost send app:1` from
  another window. The text sits between two lines with a random marker, so
  it can't pretend the message has ended.
- **Six messages back and forth, then the user.** Each Agent pane keeps the
  hop count of the message that started its latest turn
  (`held_text.Queue.hops`). A message it sends carries one more, and the
  receiving window refuses one past 6. Enter pressed in the pane, a message
  or an answer to a prompt, sets the count back to 0. Action output leaves
  it alone. It isn't a security boundary, since anything running as the
  user can write to the socket; it stops two agents keeping each other busy.
- **The sender's window has to answer `sender`.** An older build doesn't,
  and `roost send` stops there rather than send a message whose label says
  it came from outside Roost.
- **The agent learns the commands when its conversation starts.** The
  SessionStart hook runs `roost-notify session`, which asks the window for
  `agent-note` and prints the reply. Claude Code adds a SessionStart hook's
  output to the conversation. The note comes from the window, so it names only
  what that build supports, and an older window gives none.
- **Commands run in the window's binary.** `main` checks for a command word
  before Ghostty reads argv as config. Ghostty flags start with `-` or `+`, so
  a bare word can't be mistaken for one. `scripts/roost-launch` passes
  commands straight through, because otherwise it would open a window and
  hang up its caller.
- **The Omarchy bar widget** (`integrations/omarchy/`) runs one
  `roost status --all --watch` under `setpriv --pdeathsig`, so the watcher
  dies with the shell, and restarts it if it exits. It focuses a window with
  `hl.dsp.focus({ window = "pid:<pid>" })`. It's installed by copying, not
  linking, because Omarchy refuses symlinks in a plugin folder.

### Knowing the hooks work

A missing or dead hook fails silently: the badge falls back to reading the
screen, and notifications just stop. So Roost checks both halves.

- **Installed.** Settings reads the user's and the project's Claude Code
  settings files and shows each required hook as installed, missing, or broken
  (its `roost-notify` path doesn't exist). It can add missing hooks after
  asking. The file is re-written in Claude Code's own format, with a backup,
  in one rename, and through a symlink if it is one.
- **Running.** Installed isn't enough: a Claude Code update can rename or drop
  an event, and the file still looks right. The hooks that do run are the
  evidence for the ones that don't. `claude_hooks.Liveness` counts runs per
  hook name, and flags UserPromptSubmit when three turns finished without one,
  or Stop when five prompts arrived without a finished turn.
- **Reaching Roost at all.** When the screen shows Claude finish two turns in a
  pane no hook has reported for, and the Stop hook is installed, the hooks
  aren't getting through.

Either finding raises one notification per window. These catch hooks that
stop running. They can't catch Claude Code changing how its screen looks;
only re-probing does (see
[development.md](development.md#probing-an-agent-cli)).

### Screen reading

Every 600 ms, Roost reads each unhooked Agent pane's visible screen and
terminal title, and classifies them with that agent's ruleset
(`core/agent_detect.zig`). There are rulesets for `claude`, `codex`,
`opencode` and `gemini`, plus a generic fallback. Lessons from probing the real
tools:

- **The title is the best signal; the footer is the worst.** Claude Code
  animates a spinner in the title while working and shows `✳` at rest.
- **Spinner glyphs change without notice.** Claude Code's title spinner was
  Braille until 2.1.308 switched to ◐◑. Re-probe when an agent updates; the
  "captured" tests hold real screens and titles.
- **A blocked agent can look idle in its title,** so screen-based "blocked"
  rules outrank title-based "idle" rules.
- **The generic fallback has no idle rule.** For an unknown tool nothing is
  safe to match, and a wrong idle would fake "done" notifications.
- **"Done" is a transition, not a picture.** The tracker reports done when an
  agent goes from working (or blocked) to idle.

Rules were written from what each tool shows on screen, not copied from herdr,
which is Apache-2.0 while Roost is MIT.

The session server reads its Agent panes' screens with the same rules and
tracker, whether or not a window shows them, so `roost status --all` can say
what an agent left running without a window is doing (see
[A kept agent's state](session-server.md#a-kept-agents-state)).

### Program status (OSC 7501)

The [program status protocol](https://www.superlogical.com/rex/docs/build/program-status)
lets a program report idle, working, done, blocked (with what it needs:
permission, an answer or a login) or error with an escape code. Ghostty
1.4.0's app parses it and drops it: termio's `StreamHandler` lists
`program_status` as unimplemented. Only libghostty-vt's own terminal
(`stream_terminal.zig`) hands it to a callback, so Roost reads it in the
[session server](session-server.md), whose copy of each screen is that
terminal. Panes outside the server never see it. Recheck when bumping
Ghostty.

- **The server keeps the records** (`core/program_status.zig`), as the
  specification asks: one per id, each report replacing its record whole,
  `clear` removing a record and those beneath it, a full reset removing all,
  and a new shell prompt (OSC 133;A) dropping working and blocked ones. It
  keeps 64 a pane, dropping the least recently reported past that, and only
  the state, the kind and the message. An agent that stops with an error
  leaves no process for the server to see end, so the pane's restart
  question clears its records itself (`tty_reset` in `core/resume.zig`).
- **One state per pane.** Anything blocked wins, then anything working, then
  error, done and idle. Working beats done so a pane reads done only once
  nothing in it runs, since held text goes in when an agent is done. The
  newest report in the winning state gives the message.
- **The server tells the window on a change** with a `program-status`
  request on the window's socket, through the link it renews
  (`core/control.zig`), connecting without waiting and not reading the
  reply. A burst of reports in one read costs one message, and a message
  while working or idle isn't part of the state, so progress text sends
  nothing. A window that isn't there misses it.
- **A window that attaches hears it again,** marked as a replay, after a
  reload, a crash or Keep Running: its badges start over, and the replay
  sets the badge without a popup. A server upgrade carries the records over
  (`core/session_state.zig`).
- **It ranks with hooks.** The window sets the Agent pane's badge through
  the same `reportStatus` as a hook, which stops screen reading for the
  pane. blocked is needs you, and error shows as done. A program that clears
  everything sends the pane back to screen reading. Reports from other panes
  are ignored, popups included: only Agent panes have a badge.
- **Popups,** for blocked, done and error, carry the program's message,
  else a stock line. The specification asks for a limit on what a report
  causes outside the terminal, so it's at most one popup every 2 s per
  window; the badge still changes. The message is untrusted, so
  `displayText` drops control, bidi and invisible formatting characters
  before it's shown.
- **The support query** (`OSC 7501 ; ?`) gets the mirror's answer even while
  a window is attached, since Ghostty's app doesn't answer it. Every other
  query is answered by only one of them (see
  [Terminal queries](session-server.md#terminal-queries)).
- **Not used yet:** a record's `title`, `app` and `progress`. The root
  record's title could name the task in `roost status` for agents whose
  terminal title doesn't.

## Wired actions

Actions are commands you define that run in the background and send their
output somewhere: to the Agent, Shell or Scratchpad pane, to a notification,
or nowhere. The route can depend on the exit code, so failing tests can go to
the agent while passing tests just notify.

- Definitions come from `~/.config/roost/actions.json` and
  `<project>/.roost/actions.json`. Project entries replace global ones with the
  same label.
- Commands run on a background thread, so a long test suite never blocks the
  window. Output streams into a progress view, and a Stop button kills the
  command's process group.
- Result popups are titled with the project the action ran in.
- **Suggestions from the project's scripts** (`core/project_scripts.zig`).
  `loadSuggestions` reads `package.json`, `composer.json`, the Makefile and
  the justfile, and keeps the scripts no action or service runs, matched by
  command. It runs on load and each time the menu (`setCreatePopupFunc`) or
  palette opens, since nothing watches the files. Suggestions live apart from
  `a.actions`, so `roost run` and the agent's note never see them.
- With no actions, the menu shows a section per file. With actions, the
  scripts go in a "Project Scripts" submenu, so the user's own stay up front.
  A file with more than 10 scripts gets a submenu of its own.
- A script run is a one-off action labeled by its command, which notifies,
  so its output opens in the progress view.
- In the palette, Enter runs the first matching action, but a script only
  on an exact name match (`core/palette.zig`). Clicking a row runs either,
  since that's a deliberate pick, and so does Enter on a row Up and Down
  highlighted. Focus stays in the search field while the arrows move the
  list's selection (a capture-phase key controller), and the dialog has no
  default response: GTK would otherwise move focus into the list, where
  the default response, Close, took Enter and closed the palette.
- **Saving appends text.** One pass of std's JSON scanner finds the end of
  the `actions` list (or of the object, to add one), and the entry goes in
  there, indented like its neighbors. The rest of the file stays byte for
  byte, unknown fields included; a file that doesn't parse is left alone.
  The label is the script's name, or "name (file)" when an action has that
  label already, since a project action replaces a global one by label.
- **Output for an Agent pane waits** in that pane's queue
  (`core/held_text.zig`) until the agent is free, because a paste while
  Claude works sits unsent in its input box, and a paste at a permission
  prompt is thrown away. app.zig's 600 ms detection timer calls
  `Tree.deliverHeld`. Once the agent has been done or idle for 1.5 s, the
  oldest text is pasted, and with hooks Enter follows. That pause lets the
  screen settle and lets the hook for a prompt you just sent arrive first.
  Sending reports the agent as working at once, so a second text waits for
  the next turn's end. Without hooks there's no Enter, since only a hook
  says for sure that no prompt is showing.
- **Your draft comes first.** A capture-phase key controller on the Agent
  pane (`noteAgentKey`) marks a draft when a key can put text in the input
  box: a character, Tab, Up or Down (Claude's history), or paste. Moving,
  deleting, Shift+Tab and shortcuts don't. Enter or Ctrl+C clears the mark,
  and so does Claude's input box reading empty on screen
  (`held_text.claudeInputEmpty`), so deleting a draft is enough. Held text
  waits while the mark is set, since Enter would send the draft along with
  it.
- **Nothing is dropped silently.** A newer run of the same action replaces
  its waiting text in place (each text sent costs the agent a turn). Past 5
  waiting, a sixth is refused with a notification. Text still waiting when
  a pane closes is reported by the timer, and a reload hands its count to
  the new build in `ROOST_HELD_NOT_SENT`, which reports it. None of it is
  replayed. These rules follow Moe's queue for messages sent mid-turn.

## Pull requests

`Ctrl+Shift+O` and `roost pr` commit a branch's work, push it and open a
pull request with `gh` (`core/pull_request.zig`, the dialog and run in
`app.zig`). They work in the focused pane's folder, or the asking pane's,
so a worktree's agent ships its worktree's branch.

- **The checks are local.** `git.prState` runs `git status --porcelain=v1
  --branch --untracked-files=all`, finds the base (the remote's `HEAD`,
  else its `main` or `master`, else a local one) and lists the commits the
  base lacks. That's a few quick git calls on the main loop, like making a
  worktree. A detached HEAD, a branch with no commits, the base branch
  itself, and a branch with nothing new are refused before the agent is
  asked anything. Nothing here talks to GitHub.
- **The agent drafts.** It knows why the changes were made, so Roost holds
  a request for the Agent pane in that folder, like action output, labeled
  with the run's name so pressing the key twice replaces the waiting one.
  The request says which branch and base, whether there's anything to
  commit, and to answer with `roost pr draft` without pushing anything. With
  no agent running there, the dialog opens at once with a draft from the
  commits: one commit's subject as the title, or the branch name.
- **`pr-draft` opens the dialog,** after the same checks, since the branch
  may have changed while the agent wrote. One dialog at a time; a second
  draft is refused while one shows.
- **Enter never pushes.** The dialog has no default response, because the
  agent's draft can open it while you type in a pane. Focus starts at the
  end of the title, with nothing selected: left to GTK it lands on Cancel,
  where a stray Enter throws the draft away, and a selected title would be
  replaced by stray typing. `Alt+P` (the button's mnemonic) goes ahead, and
  `Esc` cancels.
- **New files are opt-in.** The commit stages tracked files (`git add
  --update`). New files are listed apart, with one box to include them all
  (`git add --all`), so an unignored log or secrets file isn't pushed by
  accident. The box starts ticked only when new files are all the branch
  has. The run lists any it left out.
- **It runs like a wired action.** `runActionWith` runs `pull_request.script`
  as `/bin/sh -c <script> "Pull request" <title> <body> <message> <remote>
  <new>`, so the user's text reaches git and gh as arguments, never through
  the shell. `exec 2>&1` keeps git's and gh's output in order. The run
  notifies, so the Action Output view opens. Once it's done, the run's
  heading there links to the pull request (`findUrl`), and the notification
  carries the link. `roost output "Pull request"` reads it, like any action.
- **An open pull request gets the push.** Before creating one, the script
  asks `gh pr view` for the branch's open pull request; if there is one, the
  push already updated it, so it prints that link instead.
- **Prompts can't hang it.** `GIT_TERMINAL_PROMPT=0` makes a push that needs
  a password fail with git's message instead of waiting on a terminal that
  isn't there.

## Services

Services are wired actions with `"service": true` that keep running
(`services.zig`, with the portable parts in `core/services.zig`).

- **Where they come from.** `loadActions` splits the actions files into
  one-shot actions, for the action menu, and services. `actions.load` sets
  `from_project` on each action from the file it came from, after parsing, so
  a project's file can't claim to be the user's own.
- **Approval.** A project's service starts on its own only once approved, for
  that exact command; approvals live in
  `~/.config/roost/approved-services.json`. Until then the Services menu
  shows the command and "Approve and Start". No dialog: one would pop up on
  whatever the user is typing in.
- **Starting.** fork and exec, not std's `Child`: the output goes straight to
  the log file, and the child resets every signal to its default and clears
  the mask before exec. Ghostty ignores SIGPIPE, and an ignored signal stays
  ignored through exec, where a shell can't even trap it. The service leads
  its own process group, so a signal reaches everything it started.
- **Environment.** Services and actions run with your login shell's
  environment, not the window's (`shell_env.zig`, parsing in
  `core/shell_env.zig`). At startup, after the IPC server exports
  `ROOST_SOCK`, a thread runs `$SHELL -l -i -c` with a script that prints a
  marker and then `env -0`, in its own session (`setsid`), so an
  interactive shell never meets the window's controlling terminal. Text
  that startup files print before the marker is ignored. `startReady` waits
  for it; past 5 s the thread kills the shell's group, and services and
  actions keep the window's environment, with a line in each service's log.
  It isn't cached on disk, since it can hold secrets.
- **Watching.** A thread per service blocks in `waitpid` and posts the end to
  the main loop. A service that ends on its own restarts after a backoff
  (1 s doubling to 60 s, back to 1 s after a run of a minute or more).
- **Stopping.** SIGINT to the group, like Ctrl+C in a terminal, then SIGTERM
  after 5 s and SIGKILL after 3 more. Quitting does the same, blocking for up
  to 7 s before `_exit`, so `roost close --all` waits up to 15 s per window.
- **Reload.** The log file, not a pipe, is what lets a service outlive a
  reload: the exec closes every pipe. The service stays our child through the
  exec (same pid), so the new build waits on it again. `doReload` passes the
  running services (label, command, pid) and the hand-stopped ones in
  `ROOST_SERVICES`; startup takes it out of the environment before any pane
  starts, adopts each pid only if `/proc` says it's our child, and stops one
  whose definition changed.
- **One copy at a time.** A crash or a kill doesn't stop services: they're in
  their own process group, not on the window's terminals. So each running
  service has a pid file beside its log: pid, start time from `/proc`, the
  owning window's pid, and the command. Before starting a service, a window
  reads it. A live process with the same start time (so not a reused pid)
  whose owner window is gone is taken over: the window watches it by polling,
  since it's no longer our child, and can still signal its group. If the
  owner is a live Roost window (its socket answers), this window leaves the
  service to it. A copy running an old command is stopped, and the new one
  started.
- **Project switch.** The old project's services are stopped and retired, and
  freed once they exit; the new project's start.
- **Logs** are `~/.local/state/roost/services/<hash of project>/<label>.log`.
  A fresh start keeps the last run as `.log.1`; a restart appends after a
  `--- roost: restarted after exit N ---` line, so a crash stays readable.
  `roost output <service>` and the menu's Output read the end of it.

## Scratchpad

- A `GtkTextView` with Typora-style live Markdown. `md.zig` turns the text into
  spans, and Roost applies text tags. The text itself is never changed, so
  saves and "send to agent" always see the raw Markdown.
- Markdown markers are hidden except on the cursor's line, where they show
  dimmed so they stay editable.
- Colors follow the theme: the text color from the widget, and the accent from
  libadwaita's style manager. Styling refreshes when the accent or light/dark
  mode changes. Don't use `GtkStyleContext.lookupColor("accent_color")`: with
  current libadwaita it reports success and returns black.
- Each project's notes autosave to `<project>/.roost/scratchpad.md`, at most a
  second after a change, and again when the pane closes.
- **Ctrl+Shift+C and Ctrl+Shift+V copy and paste** in it as well as Ctrl+C
  and Ctrl+V. A desktop sees the whole Roost window as a terminal, and
  Omarchy's universal copy/paste (Super+C, Super+V) sends a terminal those
  keys, which a `GtkTextView` doesn't know. A shortcut controller maps them
  to the view's own `clipboard.copy` and `clipboard.paste`.

## macOS

Decided 2026-07-29. Roost isn't tied to Wayland, only to GTK4/libadwaita, and
GTK has no macOS path: Ghostty's own Mac app is built in Xcode against
libghostty. So a Mac Roost would be a Swift/AppKit shell, plus libghostty, plus
`core/` compiled as a static library behind a C header. Ghostty already ships
that pattern (`include/ghostty.h` and a module map).

Measured in July: about half the code can be shared. Roughly 1,700 lines were
already portable, about 600 more need light surgery, and about 4,000 lines are
genuinely platform shell. The pane layout model is already in `core/`. The plan
is in the [roadmap](../ROADMAP.md#later-macos).

The shell is Swift, not Zig (decided 2026-12-03). AppKit is an Objective-C
API, so a Zig shell would call the Objective-C runtime by hand for every
window, menu and split, with no type checks. Ghostty itself does that only for
small pieces inside libghostty; its Mac app is Swift. `core/` stays Zig and
reaches Swift through a C header, the way libghostty does.

On a Mac, Roost gets only libghostty's public C API (`include/ghostty.h`), not
the Ghostty internals it uses on Linux. That API covers what a pane needs: a
surface config carries the command, working directory and environment
variables, so `ROOST_PANE` still reaches each pane. Its action callback also
reports a finished command with its exit code, so `roost shell --wait`
needs no copy of Ghostty's mailbox loop there.

## Accepted limitations

A full code audit in June 2026 fixed 28 findings. These five were left on
purpose:

- **One read per hook message.** The socket assumes a message arrives in one
  read. The only sender writes one short line to a local socket, so framing
  would be over-engineering.
- **A live PID counts as a live Roost.** Sibling detection trusts that the PID
  in `roost-<pid>.sock` is still Roost. A recycled PID at worst opens the
  chooser when it didn't need to, or leaves one stale socket file.
- **Config files over 64 KiB are rejected.** The file holds about eight
  settings; an oversized one is logged and defaults are used.
- **The build patch isn't idempotent by itself.** `build.sh` resets
  `build.zig` before re-applying it, and fails loudly if that breaks.
- **The submodule looks dirty after a build.** The symlinks and the patched
  `build.zig` are the build step. The pinned commit, which is what the gate
  checks, stays clean.
