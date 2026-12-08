<h1 align="center">
  <img src="docs/logo-full.svg" alt="Roost" width="520">
</h1>

<p align="center">
  <strong>An agent command center for the terminal.</strong><br>
  A GTK4 workspace that puts your coding agent, git, shell, and notes in one
  window — built on real <a href="https://ghostty.org">Ghostty</a> terminals.
</p>

<p align="center">
  <img alt="Platform: Linux / Wayland" src="https://img.shields.io/badge/platform-Linux%20%2F%20Wayland-1793D1">
  <img alt="Built on Ghostty" src="https://img.shields.io/badge/built%20on-Ghostty-blueviolet">
  <img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue">
  <img alt="Status: early" src="https://img.shields.io/badge/status-early-orange">
</p>

<p align="center">
  <img src="docs/hero.png" alt="Roost workspace — Agent, Git, Shell, and Scratchpad panes" width="760">
</p>
<p align="center"><sub>The default 2×2: Agent (Claude Code) · Git (lazygit) · Shell · Scratchpad</sub></p>

---

Roost is a single window for the way you actually work with AI coding agents: a
**role-typed, splittable workspace** of real terminal panes — your **agent**
(Claude Code), **lazygit**, a **shell** — alongside a wired **scratchpad**. It
remembers a **layout per project**, turns a branch into a **git worktree** in one
keystroke, and raises a **native notification** when your agent finishes or needs
you.

It's a Linux-native take on [supacode](https://github.com/supabitapp/supacode),
built the same way supacode is on macOS: on top of **real Ghostty terminal
surfaces** — GPU-accelerated, native, no Electron — rather than a web view or a
`tmux` reskin. The panes are just the substrate; the point is everything wired
*around* them.

## Features

- **Role-typed panes** — Agent, Shell, Git, Editor, Files, and an in-app
  Markdown Scratchpad. The Agent pane runs `claude` (or `$ROOST_AGENT`,
  arguments and all — `claude --resume` works); the Git pane runs `lazygit`;
  the Files pane runs [yazi](https://yazi-rs.github.io); each falls back to
  your shell if the tool isn't installed.
- **Free-form pane tree** — split any pane, add a pane by role, close, or reset
  to the default 2×2. Not fixed quadrants — arrange it however you like.
- **Pop-up panes** — `Ctrl+Shift+Alt+G` pops lazygit up over the window for a
  moment, and the same key puts it away, still running, just as you left it.
  Shell, Editor and Files pop up the same way. The layout underneath doesn't
  change; `Ctrl+Shift+Alt+F` docks a pop-up into it, or floats a pane out.
  A reload or a quit ends a pop-up, except a Shell or Editor pop-up with the
  session server on (below): that one keeps running and comes back, hidden.
- **Per-project layouts** — your arrangement (including split sizes) is saved and
  restored *per project directory*. Switch projects and the workspace reshapes to
  that project's own layout.
- **Git worktree command center** — `Ctrl+Shift+B` turns a branch name into
  `git worktree add …` and switches the whole workspace into the new worktree.
  Add an Agent pane while another agent is running in the project, and Roost
  offers the new one its own branch and worktree, so the two don't edit the
  same files: as a pane in this window, or in a new window. A worktree's
  panes name its branch in their header ("Agent · agent-2"). Panes you add
  beside one open in its worktree, so with its agent focused, `Ctrl+Shift+G`
  shows its changes in lazygit. Its `roost shell` and `roost run` commands
  run in the worktree too, and so does an action you start from the menu or
  palette while one of its panes is focused. The output goes to the
  worktree's own Agent or Shell pane.
  `Ctrl+O` opens a chooser across recent projects and the current repo's
  worktrees.
- **One key back to a pull request** — `Ctrl+Shift+O` asks the agent to
  draft a pull request for the focused pane's branch. You check the commit
  message, title and description, then Roost commits, pushes and opens it
  with `gh`, and links to it.
- **Agent-aware notifications** — wire Roost into Claude Code's hooks and the
  Agent pane raises a desktop notification + a status badge when the agent
  finishes (`✓ done`) or needs you (`🔔 needs you`). The popup is titled with
  the project — `acme-checkout — Agent needs you` — so with several Roost
  windows open you know which one is asking without checking each. "Needs
  you" means Claude is asking something, like a permission prompt; its "still
  waiting for your input" reminder a minute after it finishes stays `✓ done`.
  Either clears once the agent starts working again.
- **Agent state without setup** — when hooks aren't wired (or you're running
  something other than Claude), Roost reads the pane's own screen and terminal
  title to work out whether the agent is `● working`, `🔔 needs you`, `✓ done`,
  or idle. Rules are written against the real CLIs (`claude`, `codex`,
  `opencode`, `gemini` — probed, not guessed), and an unrecognised agent still
  gets a live badge from its spinner and prompts. Hooks always win when they're
  reporting — scraping only fills the silence.
- **Agents that report their own state** — with the session server on (see
  [Configuration](#configuration)), an agent that sends the program status
  protocol (OSC 7501, from Ghostty 1.4) sets its badge and popups directly,
  as hooks do: working, needs you (with what it needs), done, or failed.
  Claude Code doesn't send it yet; it pays off as other agents adopt it.
- **Conversations survive a restart** — each project remembers its Agent
  pane's conversation and offers to resume it when you open the project.
  That works for Claude, Codex, opencode, Gemini CLI, Qwen Code, Crush,
  Cursor's agent and Amp. `roost close --all` and `roost reopen` close every window and bring
  them all back, conversations included. `roost reload --all` moves every
  window to a new build, each once its agent is done.
- **Start fresh from a handoff** — when a conversation has run long, the
  agent saves where things stand with `roost handoff save`, and **Start Fresh
  from Handoff** begins a new conversation from it.
- **Many agents at once** — every Agent pane tracks its own state, and the
  window title rolls up whichever one most wants you (`🔔` > `✓` > `●`), so a
  Roost window that needs you says so from the taskbar.
- **Every window from the bar** — `roost status --all` lists every Roost
  window's project, branch, agent state and what its agent is working on. On
  Omarchy, a bar widget shows the counts and jumps to any window in one click.
- **Wired actions** — define commands like "run the tests" per project, run them
  from the header menu or `Ctrl+Shift+P`, and route the output by result:
  failures to the Agent pane, a passing run to a notification. The scripts a
  project already has, in `package.json`, `composer.json`, a `Makefile` or a
  `justfile`, are listed too, ready to run or save as actions.
- **Services** — actions that keep running, like a dev server: they start with
  the window (after your OK, for a project's own), restart if they crash,
  survive a reload, and log where the agent can read them.
- **The agent drives the window** — `roost output`, `roost run`,
  `roost open` and `roost shell` let the agent read another pane (that dev
  server error), run one of your wired actions and get its exit code, show
  you a line of code in the Editor pane, or run a command in your Shell pane
  where you can watch it. With `roost send`, it can message another agent,
  in the same window or in another project's window.
- **Scratchpad ↔ Agent** — select text (or just a line) in the Scratchpad and
  `Ctrl+Enter` sends it straight to the Agent pane; `Ctrl+Shift+Y` captures the
  Agent pane's output back into the Scratchpad. With `roost scratch`, the agent
  can read your notes, add a plan to them, and tidy them when you ask. The Scratchpad renders Markdown
  live (Typora-style) as you type and autosaves per project.
- **Inherits your Ghostty config** — fonts, theme, keybinds, and (on Omarchy)
  your current theme are read from your existing `~/.config/ghostty`. A built-in
  **Settings** dialog (`Ctrl+,`) covers the Roost-specific options.

## Requirements

- **Linux with a Wayland compositor.** Developed on
  [Omarchy](https://omarchy.org) / Hyprland; any GTK4 + Wayland setup should
  work.
- **GTK4 + libadwaita** (Ghostty's runtime deps).
- **fontconfig, FreeType, HarfBuzz, libpng and zlib** from your system. Any
  GTK4 desktop already has them. Roost links these instead of Ghostty's bundled
  copies, so it shares one copy of each with GTK.
- **[Zig](https://ziglang.org) 0.17** to build (0.17.0 or a later 0.17 release).
- Optional but recommended: **[lazygit](https://github.com/jesseduffield/lazygit)**
  (Git pane) and **[Claude Code](https://claude.com/claude-code)** (`claude`, the
  Agent pane).

## Install

Roost is an *additive overlay* on Ghostty, so Ghostty comes in as a git
submodule:

```sh
git clone --recurse-submodules https://github.com/scottzirkel/roost
cd roost

# Build: overlays our source onto the pinned Ghostty checkout and compiles.
./build.sh                       # -> vendor/ghostty/zig-out/bin/roost
```

Put it on your `PATH`:

```sh
ln -s "$PWD/vendor/ghostty/zig-out/bin/roost" ~/.local/bin/roost
```

Optional — install the desktop launcher (edit `Exec=` to point at your clone
first) and the app icon:

```sh
cp scripts/roost.desktop ~/.local/share/applications/
scripts/install-icon.sh                 # Roost logo icon → your hicolor theme
```

## Usage

```sh
cd ~/code/my-project && roost     # open Roost in this project (its own window)
roost                             # open Roost in the current directory
ROOST_PROJECT=~/code/my-project roost
```

The project directory is resolved from `$ROOST_PROJECT`, else the current
directory — every pane (including lazygit) launches there. Every window is its
own process, so one can't take down another. The **desktop entry** opens your
last project, or the project chooser if Roost is already running.

### Window status

`roost status` shows a window's project, branch and agent state, and what its
agent is working on, without opening a window:

```sh
roost status                 # the window this pane is in
roost status --all           # every running window, and projects whose
                             # panes run on without one (Keep Running)
roost status --all --json    # the same, as one line of JSON
roost status --all --watch   # JSON now and on every change, for a desktop bar
```

```text
🔔 roost · main — needs you: Add a status command
● my-app · fix-login — working: Fix login redirect
```

The task is the one Claude Code names in its terminal title. A window with
several Agent panes shows the task of the one that wants you most, the same
pane its state comes from. Other agents don't name a task there, so their
windows show none.

A window running an older build doesn't answer; it's listed until you reload
it.

### Picking a conversation back up

Each project remembers its Agent pane's last conversation, saved as soon as
it starts, so it survives a quit or a crash. When you open the
project again, the Agent pane asks first:

```text
Resume your last conversation in this pane? [Y/n]
```

Enter resumes it; `n` starts a fresh one. A reload (`Ctrl+Shift+Q`) and
`roost reopen` resume without asking.

If the agent crashes, or its install breaks under it, the pane stays and
keeps the conversation:

```text
The agent stopped (exit code 1).
  Enter: start it again, picking its conversation back up
  n: start a new conversation
  Ctrl+D: close this pane
```

Quitting the agent normally, with `/exit` or Ctrl+C, still closes the pane.

### Shell panes keep their text

When a window quits, reloads or switches project, each Shell pane's text is
saved, with its colors: the last 10,000 lines. Opening the project shows it
again, above a dim line saying when it was saved, and the new shell starts
below it. So after a reboot, or a quit and reopen, you can still scroll back
through what you ran. The shells themselves don't come back, and a crash
saves nothing.

It shows once: Roost removes the saved copy as the project opens. It's kept
in `~/.local/state/roost/screens/`, readable only by you, since scrollback
can hold secrets.

With Roost's Claude Code hooks, Roost knows exactly which conversation the
pane had. Other agents, and Claude without the hooks, pick up the last
conversation in the project folder with their own flag, such as `codex resume
--last` or `opencode --continue`. Roost offers that once the agent has
worked in the pane. Agents it supports: `claude`, `codex`, `opencode`,
`gemini`, `qwen`, `crush`, `cursor-agent` and `amp`.

### Starting fresh from a handoff

A long conversation gets slow and loses its early detail, so it's worth
ending one once a stretch of work is done. Ask the agent to write a handoff:
where things stand, what to read first and the next steps. It saves it with
`roost handoff save`, which keeps it for the folder the agent runs in (the
project's, or its worktree's), outside the repo. Saving again replaces it.

Then start a new conversation from it, either way:

- **Start Fresh from Handoff**, in the action menu or the palette
  (`Ctrl+Shift+P`). Once the agent is free, Roost types `/clear` in the
  Agent pane and sends the handoff as the new conversation's first message.
  With no agent running in that folder, a new Agent pane starts from it.
- When you open the project, the question gains a choice:

  ```text
  Resume your last conversation in this pane?
    Enter: resume it
    h: start a new one from the handoff saved 3 hours ago
    n: start a new one
  ```

Either way the first message is the handoff, after a line saying when it was
saved and to check it against the code. It works with Claude Code, and
starting over in the pane needs Roost's hooks. The agent learns about
`roost handoff save` with the other commands, and saves one only when you
ask.

### Opening a pull request

`Ctrl+Shift+B` takes you from a branch to a worktree. `Ctrl+Shift+O` takes
the work back: it commits it, pushes the branch and opens a pull request on
GitHub. It works in the focused pane's folder, so with a worktree's agent
focused, it's that worktree's branch.

1. Roost asks the agent running there to draft the pull request. The agent
   knows why the changes were made, so it writes the commit message, the
   title and the description, and hands them back with `roost pr draft`.
   With no agent in that folder, Roost fills a draft from the branch's
   commits instead.
2. A dialog shows the draft and what will be committed. Edit anything you
   like. Nothing has been committed or pushed yet.
3. `Alt+P` goes ahead: Roost commits, pushes the branch and runs `gh pr
   create`. The output opens in the Action Output view, like a wired
   action's, with a link to the pull request. `Esc` cancels.

The commit takes your changes to files git already tracks. New files are
listed apart, and go in only if you tick **Commit the new files too**
(`Alt+N`). That way a log or a secrets file that isn't in `.gitignore`
doesn't get pushed by accident. When new files are all the branch has, the
box starts ticked.

Enter never pushes, since the agent's draft can arrive while you're typing
somewhere else. If the branch already has an open pull request, Roost pushes
to it and links to it rather than opening another. It needs the
[GitHub CLI](https://cli.github.com), signed in with `gh auth login`, and it
won't run on the branch pull requests go into, such as `main`. From a pane,
`roost pr` does the same as the key.

### Closing and reopening every window

To restart with several windows open, close them all at once and bring them
back the same way. In any Roost window, `Ctrl+Shift+Alt+Q` (or **Close All
Windows…** in the window menu, ☰) lists the windows and asks. The Quit dialog
(`Ctrl+Q`) offers **Close All Windows** too, next to Quit.

To bring them back, start Roost from the desktop launcher: with no Roost
window open, it reopens them all instead of only your last project. With a
window open, use **Reopen Closed Windows** in the window menu, or **Reopen N
Closed Windows** in the project chooser (`Ctrl+O`). On Omarchy, the bar
widget's list has both buttons, and it stays on the bar while there are
windows to reopen. From a terminal:

```sh
roost close --all            # lists the windows, asks, then closes them all
roost reopen                 # a window for each, resuming each conversation
roost reopen ~/code/app      # only that project's window
roost close --all --reopen   # both at once, even from inside a Roost window
```

`roost close --all` saves each window's layout and conversations, and the
list of projects, which survives a reboot. On Hyprland it notes each window's
workspace too, and `roost reopen` puts each window back there without taking
focus. `roost reopen` skips projects that already have a window. Add `--yes`
to close without asking, for a script or a keybinding.

`roost reopen`, and each way to reopen above, also brings back a window for
each project whose panes kept running without one: quit with **Keep
Running**, or a window that crashed, with the session server on. The new
window picks those panes up where they are.

Run in a Roost pane, `roost close --all` closes that pane's window too, which
ends its shell. So `roost close --all && roost reopen` never gets to the
reopen. Use `roost close --all --reopen` instead: it starts the reopen in the
background before its own window closes. To move every window to a new build
once each is free, `roost reload --all` (below) is gentler.

### Reloading every window after an update

After `./build.sh`, every open window still runs the old build until it
reloads. `roost reload --all` asks each one to reload once nothing in it
would be cut off:

```sh
roost reload --all           # each window reloads when it's free
roost reload --all --cancel  # call off the ones still waiting
roost reload                 # just this pane's window
```

A window waits until its agent has finished its turn and isn't asking you
anything, you've sent or cleared what you were typing to it, no action is
running, the Shell pane is back at its prompt, and the Editor has no unsaved
changes. Then it reloads by itself, on its own workspace, and Claude picks
its conversation back up. While it waits, a **Reload waiting** button shows in the header; hover
for what it's waiting on, click to cancel. A window already on the latest
build stays as it is. `--now` reloads without waiting.

### The agent and your notes

The agent can read your Scratchpad and change it, from its own pane:

```sh
roost scratch read                  # print the Scratchpad's Markdown
roost scratch append "- try a cache"
roost scratch append <<'EOF'        # or pipe it in
## Plan
- fix the login bug
EOF
roost scratch replace < notes.md    # swap all of it for new Markdown
roost scratch clear                 # empty it
```

An append goes at the end as its own paragraph, and never changes what's
already there. So you can ask Claude to "put the plan in my notes" or "check
my notes". Claude replaces or clears only when you ask it to remove or rewrite
something, and it keeps the rest as it was. One `Ctrl+Z` in the Scratchpad
undoes any of these while the window is open. Before a replace or clear, Roost
also saves the old notes in `.roost/scratchpad-backups/`, keeping the last 10,
so they survive a reload or a close.

The Scratchpad also watches its file. If another program changes the notes
while the pane is open, the pane loads the new text, keeping your cursor
place. If you have typing that is not saved yet, the pane keeps it, and its
next save first copies the other program's text into the same backup folder.

You don't have to tell Claude about these commands. When a conversation
starts, the `SessionStart` hook asks the window for a short note on them, and
Claude Code adds that note to the conversation.

### The agent and the rest of the window

The agent, or you, can also read other panes, run your wired actions, point
the Editor pane at code, and run commands in the Shell pane:

```sh
roost output shell             # the end of the Shell pane's screen
roost output 3 -n 100          # the third pane (counted like Alt+3), last 100 lines
roost output "Run tests"       # a wired action's latest output
roost run                      # list this window's wired actions
roost run "Run tests" --wait   # run one, print its output, exit with its code
roost open src/app.zig:42      # show line 42 in the Editor pane
roost shell "make test"        # type a command into the Shell pane and run it
roost shell --wait "make test" # the same, then print its output and exit with its code
roost send agent "The API is on /v2 now."  # message the other Agent pane in this window
roost send myapp "Is the build green?"     # message the agent in myapp's Roost window
roost pr                       # ask the agent to draft a pull request, like Ctrl+Shift+O
```

So you can ask Claude about "the error in the shell", or to "run the tests
action". `roost run` only runs actions you defined, never other commands. With
`--wait`, the output goes to the caller instead of where the action's routes
send it. Without it, the action runs as if you'd picked it from the menu.
`roost run` and `roost shell` take requests only from the window's own
panes, so an agent in another Roost window can't run anything in yours. It
can message your agent with `roost send`, and your agent decides.

`roost open` needs the Editor pane to run Neovim, which it does when `$EDITOR`
is `nvim` or unset. Roost starts that Neovim listening on a private socket,
and moves it there without taking focus from the pane you're typing in.

`roost shell` runs the command where you can see it: in the Shell pane, which
keeps its scrollback, and where `Ctrl+C` stops it. Unlike `roost run`, it runs
whatever it's given, so Claude Code still asks you first, and the agent is
told never to add it to Claude's allow list. It types only into a Shell pane
at an empty prompt, so it won't type into a running program or onto
something you're typing; it says why instead. It uses a Shell pane in the
asking agent's folder, so an agent in a worktree runs commands in its
worktree. With no Shell pane there, it opens one beside the focused pane,
leaving your focus where it is. It needs the
shell integration Ghostty adds to bash, zsh and fish, which is on by
default.

`roost send` lets one agent message another: the other Agent pane in this
window, a pane by its number, or the agent in another Roost window, named by
its project (`myapp`, or `myapp:2` for its second pane). Roost holds the
message until that agent is free, then types it in and presses Enter, the
way action output waits. The message starts with a label saying which pane
sent it, that it isn't from you, and how to answer. Agents may pass 6
messages back and forth; after that, `roost send` refuses until you write to
one of them, which means pressing Enter in its pane.

### On the Omarchy bar

On Omarchy, Roost can add a widget to the bar: 󱗆, plus how many windows have
an agent that needs you (󰂚), is working (●) or is done (✓). Left-click it to
list every Roost window with its project, branch, state and task, then click
one to jump to it. Right-click jumps straight to the window that needs you. The list
also has **Close all windows** (click twice) and **Reopen N closed windows**;
after a close-all the widget shows ↺ and the count until you reopen. A
project whose panes run on without a window (Keep Running, or a crash) is
counted there too, and listed with what its agent is doing: click it to
open its window again. Its agent counts in the bar's totals, so one that
needs you while no window shows it still turns the bar urgent.

```sh
scripts/install-omarchy-widget.sh                           # add it to the bar
scripts/install-omarchy-widget.sh --before omarchy.agents   # or choose where
```

Run the script again after pulling to update the widget. To remove it, run
`omarchy plugin disable dev.scottzirkel.roost`. It needs `roost` on your PATH
(see [`scripts/README.md`](scripts/README.md#roost-launch--the-cli-launcher)).
Any other bar can run `roost status --all --watch` and read its JSON lines.

### Keybindings

| Key | Action |
| --- | --- |
| `Ctrl+O` | Open the project / worktree chooser (recents, worktrees, open folder; **New Worktree…** opens in a new window) |
| `Ctrl+Shift+B` | Create a git worktree from a branch name and switch the workspace into it |
| `Ctrl+Shift+O` | Commit, push and open a pull request for the focused pane's branch, after you check the agent's draft (see [Opening a pull request](#opening-a-pull-request)) |
| `Ctrl+Enter` | Send the Scratchpad's selection (or current line) to the Agent pane |
| `Ctrl+Shift+Y` | Capture the Agent pane's output into the Scratchpad |
| `Alt+1` … `Alt+9` | Focus pane by index |
| `Ctrl+Alt+←/→/↑/↓` | Focus pane by direction (`hjkl` aliases too) |
| `Ctrl+Shift+←/→/↑/↓` | Resize the focused pane |
| `Alt+Shift+←/→/↑/↓` | Move the focused pane into the pane that way, which splits to make room. With nothing beside it that way, it runs along that whole edge of the window (`HJKL` too) |
| `Ctrl+Shift+Alt+←/→/↑/↓` | Swap the focused pane with its neighbor, keeping the layout's shape (`HJKL` too) |
| `Ctrl+Shift+R` / `D` | Split the focused pane right / down |
| `Ctrl+Shift+T` | Flip the focused pane between beside and below its neighbor |
| `Ctrl+Shift+Alt+R` / `D` | Split the focused pane's whole column / row |
| `Ctrl+Shift+A` / `S` / `G` / `E` / `N` / `X` | Add an Agent / Shell / Git / Editor / Scratchpad / Files pane, beside a wide pane or below a tall one. With an agent already running here, Agent asks first: **Worktree Here** (Enter), **New Window**, or **Same Folder** (Esc) |
| `Ctrl+Shift+Alt+S` / `G` / `E` / `X` | Pop up a Shell / Git / Editor / Files pane over the layout. The same key hides it, and it keeps running until you show it again. Any key that goes to the layout, or a click beside the pop-up, hides it too |
| `Ctrl+Shift+Alt+F` | Dock the pop-up into the layout beside the focused pane, or float the focused pane out as a pop-up |
| `Ctrl+W` | Close the focused pane or pop-up, after asking: `Alt+C` closes it, `Enter` or `Esc` keeps it |
| `Ctrl+Alt+R` | Reset to the default 2×2 layout |
| `Ctrl+Shift+P` | Run a wired action |
| `Ctrl+Shift+M` | Toggle focus-follows-mouse |
| `Ctrl+,` | Open Settings |
| `Ctrl+Shift+/` | Show the keyboard cheat-sheet |
| `Ctrl+Shift+Q` | Reload — restart into the latest build; the agent resumes its conversation |
| `Ctrl+Shift+Alt+Q` | Close every Roost window, saving them to reopen later |
| `Ctrl+Q` | Quit (saves the layout) |

> Note: shifted-digit accelerators don't fire in GTK, which is why splits/roles
> use letters rather than numbers.

### Agent notifications

Roost exports `ROOST_SOCK` into every pane, plus a per-pane `ROOST_PANE` so
each event updates the badge of the pane it came from. Wiring
`scripts/roost-notify` into Claude Code's hooks lets the agent ping Roost.

The easy way is **Settings → Claude Code hooks** (`Ctrl+,`). It shows whether
each hook is installed and whether it has run in this window. **Add Missing
Hooks…** adds any that are missing to `~/.claude/settings.json`, after asking,
and keeps a backup of the old file. By hand, the hooks look like this:

```jsonc
// ~/.claude/settings.json  (see scripts/claude-hooks.json for the full snippet)
"hooks": {
  "Stop":             [{ "hooks": [{ "type": "command", "command": "/path/to/roost/scripts/roost-notify done" }] }],
  "Notification":     [{ "hooks": [{ "type": "command", "command": "/path/to/roost/scripts/roost-notify needs-input" }] }],
  "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "/path/to/roost/scripts/roost-notify working", "async": true }] }],
  "PostToolBatch":    [{ "hooks": [{ "type": "command", "command": "/path/to/roost/scripts/roost-notify working", "async": true }] }],
  "SessionStart":     [{ "hooks": [{ "type": "command", "command": "/path/to/roost/scripts/roost-notify session" }] }]
}
```

The two `working` hooks matter: once a hook has reported, Roost stops reading
that pane's screen, so without them the badge would stay on `✓ done` through
the next run. `SessionStart` tells Roost which conversation the pane holds, so
Reload can resume it, even right after a `/resume`. It also teaches the agent
the `roost` commands.

Full setup is in [`scripts/README.md`](scripts/README.md). If `ROOST_SOCK` is
unset (not running under Roost), the helper does nothing and exits 0 — it can
never break your agent.

If installed hooks stop reaching Roost, for example after a Claude Code update,
Roost says so once with a notification instead of quietly falling back.

Hooks are optional. Without them, Roost reads the Agent pane's screen and title
to work out its state, so the badge and the window title still work. Only the
desktop notification needs hooks.

### Wired actions

Define actions in `~/.config/roost/actions.json`, or per project in
`<project>/.roost/actions.json` (project entries replace global ones with the
same label):

```json
{ "actions": [
  { "label": "Run tests", "command": "composer test",
    "on_success": "notify", "on_failure": "agent" }
] }
```

A route is `agent`, `shell`, `scratchpad`, `notify` or `none`. `route` sets the
default, and `on_success` / `on_failure` override it by exit code. Actions run
in the background with live output and a Stop button, so a long test suite
never blocks the window.

The action menu and the palette also list the scripts the project already
has, under the file they come from:

- `scripts` in `package.json`, run with the package manager its lockfile
  names (pnpm, yarn, bun, else npm);
- `scripts` in `composer.json`, run with `composer run-script`;
- targets in the `Makefile`, run with `make`;
- recipes in the `justfile`, run with `just`.

Pick one to run it once, with its output in the progress view. In the
palette, Up and Down highlight a row and Enter runs it. Without a
highlight, Enter runs a script only once you've typed its whole name, so a
few letters can't start `deploy` when you meant `dev`. To keep one,
press its Save button in the palette, which opens with `Ctrl+Shift+P` or the
menu's "Save as Action…". Roost adds it to the project's `.roost/actions.json`
and leaves the rest of that file as it was. A saved test script sends failures to the
agent. Once an action runs a script, the script leaves the list. Scripts that
run by themselves are left out: npm and Composer hooks, Make's special and
file targets, private just recipes, and recipes that need arguments. A script
you haven't saved runs only when you pick it: `roost run` and the agent see
only your actions.

Output for the agent waits until the agent is free. While it works or asks
you something, the pane's header shows how many texts are waiting. When it
finishes, Roost pastes the oldest and, with [hooks](#agent-notifications)
installed, presses Enter, so the agent starts on it. Roost doesn't press
Enter without hooks: only a hook can say for sure that no permission prompt
is showing, and Enter there would answer "Yes". A newer run of the same
action replaces its waiting output. Up to 5 texts can wait; past that, and
whenever waiting text is dropped by a reload or a closed pane, a notification
says so. While you're typing to the agent, the text waits until you send or
clear what you typed.

### The Files pane

`Ctrl+Shift+X` adds a Files pane running [yazi](https://yazi-rs.github.io). It
opens in the project folder, or where the project's `.roost/config` says:

```ini
files-dir = output/router   # relative to the project, or absolute
files-sort = newest         # newest | modified | name
```

`newest` lists the newest-created first and shows each file's creation time;
`modified` does the same by last change. yazi only sorts from its config, so
for these Roost gives that pane its own copy of your yazi config with the sort
added, and yazi elsewhere keeps yours. To sort that way everywhere, put
`sort_by` and `sort_reverse` under `[mgr]` in your own `yazi.toml` instead.

### Services

A service is an action that keeps running, such as a dev server. Add
`"service": true`:

```json
{ "actions": [
  { "label": "Comfy Router", "command": "comfy-router --no-browser", "service": true }
] }
```

- **It starts with the window,** and stops when the window closes. A service
  in a project's `.roost/actions.json` waits for your OK the first time, and
  again whenever its command changes, so opening a cloned repo can't run its
  commands. Services in your own `~/.config/roost/actions.json` just start.
- **The header's Services menu** shows each one's state, with Start, Stop,
  Restart and its live output. It shows "Approve and Start", with the exact
  command, for one waiting for your OK.
- **It restarts if it stops on its own,** waiting 1 s, then 2 s, and so on up
  to a minute while it keeps failing fast. You get a notification if it
  crashes after running fine.
- **Stop works like Ctrl+C in a terminal:** it sends SIGINT to everything the
  service started, so the service's own cleanup runs, then SIGTERM after 5
  seconds and SIGKILL after 3 more.
- **It survives a reload.** The reloaded window picks it back up, so a reload
  doesn't restart your dev server. One you stopped stays stopped.
- **One copy at a time.** If Roost crashes, the service keeps running, and
  the window takes it over when you reopen the project instead of starting a
  second copy on the same ports. A second window on the same project leaves
  it to the first.
- **Its output goes to a log** under `~/.local/state/roost/services/`, so the
  agent can read it with `roost output "Comfy Router"`.
- **It runs with your shell's environment.** Each window starts your login
  shell once, without a terminal, and asks it for its environment, so a
  service or an action finds what your startup files add to PATH, such as
  `~/bin` or mise's tools. If your shell takes over 5 seconds to start, the
  window uses its own environment instead, and the service's log says so.
  The environment stays in memory; nothing is written to disk.

## Configuration

- **Terminal look & feel** is your existing Ghostty config (`~/.config/ghostty`),
  including the Omarchy theme — Roost reads it directly.
- **Roost options** (agent command, focus-follows-mouse, scratchpad, etc.) live
  in `~/.config/roost/config` and are editable in the **Settings** dialog
  (`Ctrl+,`).
- **Wired actions** live in `actions.json` files; see [Wired actions](#wired-actions).
- **Panes that survive a reload or crash** (a prototype, off by default):
  add `session-server = true` to `~/.config/roost/config`, then open a new
  window. Agent, Shell and Editor panes, and Shell and Editor pop-ups, then
  keep running through `Ctrl+Shift+Q` and through a crash, and the next
  window picks them up where they are: a running build, Neovim with unsaved
  edits, an agent mid-answer. Pop-ups come back hidden, behind their key. Quit still ends them, but the Quit dialog (`Ctrl+Q`) then
  also offers **Keep Running** (`Alt+K`): the window closes, and its agent,
  shell and editor keep running until you open the project again, which
  picks them up. Until then, `roost status --all` and the bar list the
  project as running without a window, with whether its agent is working
  or waiting for you, and `roost reopen` brings it back. To turn it off,
  set `session-server = false`, then quit each window (`Ctrl+Q`) and open
  it again: a reload keeps what runs in the server.
  See [docs/session-server.md](docs/session-server.md).
- **Layouts & recents** live in `~/.config/roost/` (one layout file per project,
  keyed by path).
- **App id** is `dev.scottzirkel.Roost` (set so Roost never collides with a real
  Ghostty instance).

## How it works

Roost's code imports Ghostty internals, so it compiles inside Ghostty's source
tree, but it never edits Ghostty's files. `./build.sh` symlinks Roost's source
into a pinned, vanilla Ghostty submodule, adds one build step, and builds. The
diff against upstream Ghostty is only that one build step.

```
src/roost/            the workspace: panes, tree, layout, git, IPC, scratchpad
src/roost/core/       portable logic: std-only, no GTK (groundwork for macOS)
src/main_roost.zig    thin entry point
patches/              the one additive build.zig step
scripts/              roost-notify (agent hooks), launcher, icon, checks
vendor/ghostty/       Ghostty submodule (pinned, vanilla upstream)
build.sh              overlay + build
```

More in [docs/architecture.md](docs/architecture.md).

## Status

Roost is **early but usable**, and in daily use. What's next — reading
program status from agents, and a native macOS version — is in
[ROADMAP.md](ROADMAP.md).

## Contributing

Issues and PRs welcome. [docs/development.md](docs/development.md) covers
building, testing and conventions. Keep the **additive gate** intact — Roost
adds files and never edits Ghostty's source, so
`git -C vendor/ghostty diff --name-only v1.4.0` should only ever show
`build.zig`.

## License

Roost's own code is **MIT** (see [LICENSE](LICENSE)). Ghostty is a separate
project (also MIT), consumed unmodified as a submodule.

## Acknowledgments

- [Ghostty](https://github.com/ghostty-org/ghostty) — the terminal that makes
  this possible.
- [supacode](https://github.com/supabitapp/supacode) — the macOS app that
  inspired the shape of this one.

## Logo

The Roost logo and brand marks were designed by **[Scott Zirkel](https://github.com/scottzirkel)**,
by hand — no AI involved.
