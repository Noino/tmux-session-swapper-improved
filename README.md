# tssi

**t**mux **s**ession **s**wapper, **i**mproved: a fast tmux session picker that also tells you which of your coding
agents is waiting on you. Written in Zig with [libvaxis](https://github.com/rockorager/libvaxis), one static binary.

## hyprlander and plain tmux

tssi started out as part of [hyprlander](https://github.com/noino/hyprlander), my dotfiles, and makes use of what that
setup keeps around tmux: amux to manage sessions and their git worktrees, hooks that report what Claude Code and
opencode are doing, and tmux-resurrect to bring sessions back after a restart. It is meant to work just as well on
plain tmux 3.6 or newer. None of those pieces is required: where one is missing, tssi falls back to plain tmux or
leaves out the feature it feeds, and does not fail.

| feature | on plain tmux | what adds the rest |
|---|---|---|
| session list, fuzzy filter, live preview, `M-x` | all there | |
| recent order (`M-s`) | sorted by when you last used each session | sessions restored after a tmux restart need their old times put back: hyprlander's `last-worked` does it with tmux-resurrect, see [Last worked](#last-worked) |
| agent queue: NEEDS YOU, DONE, the spinners, `tssi next` | no queue, and `tssi next` does nothing | something that reports what your agents are doing, such as hyprlander's `agent-state` with Claude Code and opencode hooks, see [Telling tssi about your agents](#telling-tssi-about-your-agents) |
| role tags `[B] [T] [R] …` | a dim `·` in front of every name | amux, or a `@role` you set yourself: `tmux set -t <session> @role B` |
| `M-d`, `M-D` | `tmux kill-session`, `M-d` straight away and `M-D` after its prompt | amux: `amux rm` removes the session's worktree along with it and refuses to lose work unless forced |

The screen below shows tssi with all of hyprlander around it:

```
╭ sessions ─────────────────────────╮╭ v1.2 › agent ───────────────────────────────────────────────────────────╮
│ ❯ type to filter              5/5 ││$ zig build test                    │> fix the login timeout             │
├───────────────────────────────────┤│Build Summary: 7/7 steps succeeded  │                                    │
│ NEEDS YOU                         ││188/188 tests passed                │Reading src/login.zig               │
│▶ ! v1.2 › agent                1m ││$ git status --short                │The token expires before the refresh│
│    Claude needs your permission t…││ M src/login.zig                    │                                    │
│ DONE                              ││                                    │Edit src/login.zig?                 │
│  ✓ beta › main                10m ││                                    │  1. Yes                            │
│    refactor the parser            ││                                    │  2. No                             │
│───────────────────────────────────││                                    │                                    │
│ [S] DEV-1234 ◒ 4m                 ││                                    │                                    │
│ [B] alpha                         ││                                    │                                    │
│ [R] beta     ✓                    ││                                    │                                    │
│  ·  scratch                       ││                                    │                                    │
│ [T] v1.2     !                    ││                                    │                                    │
╰───────────────────────────────────╯╰─────────────────────────────────────────────────────────────────────────╯
 enter switch · M-d rm · M-D force rm · M-x kill · M-s sort · M-arrows/click focus pane · pgup/wheel scroll · esc quit
```

## What it does

- **Attention queue.** Agents (Claude Code, opencode) that need you are listed first, oldest first, with their
  message. Below them the ones that finished and you have not looked at yet. Working agents show a spinner and how
  long they have been at it.
- **Enter lands on the agent**, in its window and pane, not just its session. `tssi next` (bind it to a key) jumps
  straight to the next agent that needs you without opening anything.
- **Fuzzy filter** over sessions and queued agents, with the matched letters highlighted.
- **Recent order.** `M-s` lists the sessions you or your agents worked in most recently first, each with its age.
- **Live preview** of the selected window in its real split layout, cropped to fit and never resizing the real
  session. Move between splits with `M-←→↑↓` or the mouse; scroll up to freeze a snapshot with history.
- **Role tags** `[B] [T] [R] [S] [P] [M]` from a session's `@role` option (base, task, review, support, private,
  misc), each in its own colour.
- **Session cleanup** from the list: remove a session's worktree with `amux rm`, or kill the session outright.

## Requirements

- Linux. Release binaries are x86-64; build from source for other architectures.
- tmux 3.6 or newer. The picker's control connection relies on the `no-detach-on-destroy` client flag tmux 3.6 added
  to survive removing its own session.
- `setsid` (util-linux) for `M-d` and `M-D`

## Install

From a release:

```sh
base=https://github.com/Noino/tmux-session-swapper-improved/releases/latest/download
cd "$(mktemp -d)"
curl -fL -O "$base/tssi-x86_64-linux" -O "$base/tssi-x86_64-linux.sha256"
sha256sum -c tssi-x86_64-linux.sha256
install -Dm755 tssi-x86_64-linux ~/.local/bin/tssi
```

From source, with Zig 0.17:

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

## tmux setup

```tmux
# pick a session, falling back to tmux's own chooser while tssi is not installed
bind s if-shell 'command -v tssi >/dev/null' {
    run-shell -b "tmux display-popup -c '#{client_name}' -EE -w 90% -h 90% \"tssi --client '#{client_tty}'\""
} {
    choose-tree -Zs
}
# jump to the next agent that needs you
bind a run-shell -b 'tssi next --client "#{client_tty}"'
```

`-EE` keeps the popup open when `tssi` exits with an error, so the message stays readable until you close it with
Esc or `C-c`. tmux does not expand formats in a popup's command, so `run-shell` fills in `#{client_tty}`: with
several clients on one server, the one that pressed the key is the one that switches.

```
tssi [--client <tty>] [--socket <name>]
tssi next [--client <tty>] [--socket <name>]
tssi --version
```

`tssi` runs inside tmux (`$TMUX` set). `--client` picks the client to switch (default: the one tmux thinks is
current, which can be another client sharing the session) and `--socket` the server (`tmux -L <name>`). It refuses
to start when the tmux server is older than 3.6.

## Keys

| key | action |
|---|---|
| typing, Backspace, `C-u` (clear), `C-w` (delete word) | edit the filter |
| Up/Down, `C-p`/`C-n`, `C-k`/`C-j` | move the selection |
| Enter | switch to the target and quit: an agent row lands on the agent's pane, a session row on the session, a split focused in the preview on that split |
| `M-←→↑↓`, click a split | focus a split of the preview; the wheel scrolls the split under the mouse |
| PgUp/PgDn, wheel, End | scroll the preview / go live again |
| `M-d` | remove the session with `amux rm`, switching away first if you are in it; without amux, `kill-session` straight away |
| `M-D` | the same with `amux rm --force`, after a `[y/N]` prompt: uncommitted and unpushed work is lost |
| `M-x` | `kill-session` after a `[y/N]` prompt; worktrees are not cleaned up |
| `M-s` | switch the session order between tmux's own (by name) and most recently worked first; while filtering, equal scores keep that order |
| Esc, `C-c`, `C-g` | quit |

On an agent row, `M-d`, `M-D` and `M-x` act on that agent's session.

`M-d` and `M-D` call `amux`, the session manager in [hyprlander](https://github.com/noino/hyprlander/tree/master/tmux),
when it is on your `PATH`, and plain `tmux kill-session` when it is not. The removal runs in its own session, so it
keeps going after the picker quits. While it runs the footer shows `removing <name>…`, and a failure shows its stderr
in the footer, or on your status line once the picker has quit. Where amux keeps its state dir, each destructive
action first appends a line to `${XDG_STATE_HOME:-~/.local/state}/amux/session-events.log`, and does not run if that
fails.

## Telling tssi about your agents

Agents report their state through tmux user options on their own pane (`$TMUX_PANE`):

| option | values |
|---|---|
| `@agent_state` | `working`, `needs`, `done`, `idle` (unset = no agent) |
| `@agent_since` | epoch seconds of the last state change |
| `@agent_msg` | for `needs`: the agent's message, at most 200 characters; empty otherwise |
| `@agent_kind` | `claude` or `opencode` |

- A pane's state counts only while its `pane_current_command` is not a shell (`bash`, `zsh`, `fish`, `sh`, `dash`),
  so options left behind by an agent that exited are ignored. A wrapper script that starts an agent has to `exec`
  it, or tmux sees the shell running the script.
- `needs` comes before `done`, oldest `@agent_since` first within each. `working` and `idle` are not queued.
- A `done` pane turns `idle` once its window is the active window of a session a real (non-control) client is
  attached to.
- The global option `@agent_summary` holds a status-line snippet such as `! 2 ✓ 1`, empty when nothing needs you.

[`agent-state`](https://github.com/noino/hyprlander/blob/master/tmux/agent-state) in hyprlander implements all of
this; put it on your `PATH`. For Claude Code, in `~/.claude/settings.json` (the `Notification` hook needs `jq`):

```json
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "command": "agent-state set idle --kind claude" }] }],
    "UserPromptSubmit": [{ "hooks": [{ "type": "command", "command": "agent-state set working --kind claude" }] }],
    "PostToolUse": [{ "hooks": [{ "type": "command", "command": "agent-state set working --kind claude" }] }],
    "Notification": [{
      "matcher": "permission_prompt|elicitation_dialog",
      "hooks": [{ "type": "command", "command": "agent-state set needs --kind claude --msg \"$(jq -r .message)\"" }]
    }],
    "Stop": [{ "hooks": [{ "type": "command", "command": "agent-state set done --kind claude" }] }],
    "SessionEnd": [{ "hooks": [{ "type": "command", "command": "agent-state clear" }] }]
  }
}
```

For opencode, link [`tmux/opencode/agent-state.js`](https://github.com/noino/hyprlander/blob/master/tmux/opencode/agent-state.js)
into `~/.config/opencode/plugin/`.

In `tmux.conf`, hooks that mark done agents as seen and keep the summary current, and the summary on the status line:

```tmux
set-hook -g after-select-window "run-shell -b 'agent-state seen #{window_id} 2>/dev/null || true'"
set-hook -g after-select-pane "run-shell -b 'agent-state seen #{window_id} 2>/dev/null || true'"
set-hook -g client-session-changed "run-shell -b 'agent-state seen #{window_id} 2>/dev/null || true'"
set-hook -g session-window-changed "run-shell -b 'agent-state seen #{window_id} 2>/dev/null || true'"
set-hook -ga session-closed "run-shell -b 'agent-state summary 2>/dev/null || true'"
set-hook -g pane-exited "run-shell -b 'agent-state summary 2>/dev/null || true'"
set-hook -g after-kill-pane "run-shell -b 'agent-state summary 2>/dev/null || true'"
set-hook -g window-unlinked "run-shell -b 'agent-state summary 2>/dev/null || true'"
set -g status-right '#{@agent_summary}%H:%M'
```

## Last worked

The recent order (`M-s`) ranks a session by the later of:

- tmux's `session_activity`: your last key press, mouse click or switch into the session
- the newest `@agent_since` of its agents in `working`, `needs` or `done`. `idle` is left out because a restarted
  agent comes back `idle`.

tmux resets `session_activity` whenever the server starts, so a restore makes every session look just used. Two
options carry the old times over:

| option | scope | value |
|---|---|---|
| `@last_worked` | session | epoch seconds the session was last worked in before the restore |
| `@restored_at` | global | epoch seconds the restore finished |

While a session's `session_activity` is not after `@restored_at`, tssi uses its `@last_worked` instead.
[`last-worked`](https://github.com/noino/hyprlander/blob/master/tmux/last-worked) in hyprlander saves the times on
every tmux-resurrect save and sets both options after a restore:

```tmux
set -g @resurrect-hook-post-save-all 'last-worked save'
set -g @resurrect-hook-post-restore-all 'last-worked restore'
```

`M-s` stores the order in the global option `@tssi_sort` (`name` or `recent`) so the next popup opens with it; set
it in `tmux.conf` to pick the default.

## Development

```sh
zig build test          # unit tests
zig build integration   # end-to-end, needs script and setsid from util-linux
```

Both start their own tmux server (`tmux -L <unique> -f /dev/null`) and never touch yours. Tests that need tmux skip
themselves on tmux older than 3.6, and some expect 3.7 or newer, which keeps dots in session names where 3.6 turns
them into underscores. CI builds tmux 3.8 from its release. `tssi --version` prints the version baked in with
`-Dversion=<string>` (default `0.0.0-dev`).

To release, push a `vX.Y.Z` tag. The release workflow runs the tests, builds a static `x86_64-linux-musl` binary and
attaches `tssi-x86_64-linux` and `tssi-x86_64-linux.sha256` to a GitHub release.

## License

[MIT](LICENSE)
