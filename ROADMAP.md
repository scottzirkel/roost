# Roost roadmap

What's next for Roost, in order. Finished work lives in the git log, and how
things work lives in [docs/architecture.md](docs/architecture.md).

Last updated 2026-12-04.

## Now: ideas from Solo

[Solo](https://soloterm.com) is a desktop app that runs coding agents next to
a project's dev servers. These ideas from it fit Roost's aim of wiring tools
into the agent. Each new `roost` command gets a line in the agent's note
(`agent_note` in `src/roost/core/control.zig`), and its message format goes in
`src/roost/core/`, so the Mac app can reuse it.

- **Hold text meant for a busy agent.** A failed action pastes its output into
  the Agent pane right away. If Claude is showing a permission prompt, Claude
  Code throws the paste away, so the failure never reaches the conversation.
  It can't answer the prompt, because Roost pastes with bracketed paste and
  the prompt ignores pastes (probed with Claude Code on 2026-11-17). When it
  does arrive, it sits in Claude's input box unsent, so Claude doesn't start
  on it until you press Enter. Hold the text until the agent is done or idle,
  then paste it and send Enter, and show in the header that it's waiting.
  Only send Enter when no prompt is showing: an Enter at a permission prompt
  picks "Yes". Never hold your own typing. Follow Moe's queue (its D24): held
  texts go one at a time, oldest first; a few may wait (Moe allows 5) and
  more are refused with a message, never dropped silently; texts still
  waiting when the window reloads are reported as not sent, not replayed.
- **Services see your shell's PATH.** A service runs with the window's
  environment, so a command in a folder your shell's startup files add to
  PATH, like `~/bin`, isn't found unless you give its full path. Read your
  login shell's environment once (`$SHELL -lic env`, with a time limit) and
  start services with it, as Solo does.
- **Show what each agent is working on.** Claude Code names the task in its
  terminal title, such as "✳ Fix login redirect". Add that title to
  `roost status` and the bar widget's list, so you can tell several windows
  apart without opening each. Solo asks a model for a summary instead; the
  title costs nothing.
- **Suggest actions from the project's scripts.** When a project has no
  `actions.json`, list the scripts in its `composer.json`, `package.json`,
  `Makefile` or `justfile` in the action menu, ready to run or save.

## Now: ideas from Rex

[Rex](https://www.superlogical.com/rex) is a terminal and session manager
built on libghostty, from the company of Ghostty's creator. It isn't a coding
workspace, but these parts of it fit Roost.

- **Run a command in the Shell pane.** `roost shell "make test"` types a
  command into the window's Shell pane and runs it there, where you can watch
  it, scroll back through it and stop it. With no Shell pane, it opens one.
  `--wait` returns when the command ends, with its exit status: Ghostty's
  shell integration reports finished commands (`command_finished`), so check
  whether Roost can hear that without patching Ghostty. Rex opens a new pane
  below instead; using the Shell pane keeps your layout. Unlike `roost run`,
  this runs whatever the agent writes. Claude Code's permission prompt still
  shows the command, inside the `roost shell` call, so the agent's note
  should say not to add `roost shell` to Claude's allow list.
- **Let one agent message another.** `roost send <pane> "<text>"` types into
  another pane, such as a second Agent pane. It uses the same rule as the
  held text above: never paste into an agent that is busy or showing a
  prompt. Follow Moe's rules for messages between sessions (its D42): the
  text starts with a label saying which pane sent it and that it isn't from
  you, and agents may pass only a few messages back and forth (Moe allows 6)
  before you write again.
- **Resume agents besides Claude.** A reload brings back only Claude's
  conversation. Rex has resume rules for Codex, opencode, Gemini CLI and
  others. Most of these CLIs can continue the last session in a folder, so
  Roost needs no session id for them. Probe each CLI's flag before adding
  its rule. Do this with the next item.
- **Move what each pane runs into `core/`:** the Agent pane's resume command,
  the Editor pane's Neovim address, and the Files pane's yazi config. They
  are plain data but still live in `tree.zig`, and the Mac app needs them.

## Now: ideas from Moe

Moe (`~/projects/moe`) runs agents headless from a daemon and lets you steer
them from any browser. Roost is the desk: the agent's own terminal beside your
tools. These lessons from Moe fit Roost.

- **A second agent in a folder gets its own worktree.** When you add an Agent
  pane while another agent is running in the same checkout, offer a new
  worktree and branch for it, as Moe does (its D38). One agent per project
  keeps working in the folder itself.

## Next: Ghostty 1.4 and program status

- [ ] Upgrade Ghostty from 1.3.1 to 1.4 or newer. Ghostty 1.4 needs Zig 0.17
      instead of 0.15.2, so Roost's own Zig code moves to the newer standard
      library too. Recheck the "Command failed" workaround in
      [architecture.md](docs/architecture.md), the Arch linker patch, and
      the NVIDIA pane-close crash below.
- [ ] Read the program status protocol (OSC 7501). A program reports idle,
      working, waiting, finished or failed with an escape code, so nothing
      has to read its screen. Ghostty 1.4's terminal stores it but doesn't
      pass it to apps yet; Roost can read it from the terminal, the way it
      reads the screen. Rank it with hooks, above screen reading. Claude Code
      doesn't send it, so this pays off as other agents adopt it.

## Then: decide whether panes outlive the window

A reload or crash ends every pane's process and loses its scrollback. Only
Claude's conversation and services come back. Rex keeps every session in a
server process, so nothing is lost and a reopened window picks up where it
left off.

- [ ] Design spike: a small Roost session server per machine that owns each
      pane's process and keeps its screen with libghostty-vt (Ghostty's
      terminal core, now released as its own library). The window attaches
      to it. It's the biggest change on this list: everything a program
      sends (mouse, graphics, titles, shell integration) has to pass through
      untouched. Decide before building the Mac shell, because the Mac app
      would become a client of that server. It doesn't affect the rule that
      the Linux and Mac installs don't sync: each machine has its own server.
      Keep it local for now: Moe already reaches agents from a phone or
      another computer.

## Later: macOS

A native Mac Roost: a Swift/AppKit shell around libghostty and Roost's shared
core. GTK has no macOS path, so the shell has to be native; see
[macOS](docs/architecture.md#macos). The Linux and Mac installs stay
independent, with no session sync. Build it on Ghostty 1.4 or newer, after
the upgrade above, so `core/` isn't ported to a new Zig twice.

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
  a single pane still can. We're waiting on a GTK or driver fix and not
  reporting upstream for now. Details are in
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
