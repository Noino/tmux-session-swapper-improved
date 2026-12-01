# tssi

A tmux session picker with an agent attention queue, written in Zig with
[libvaxis](https://github.com/rockorager/libvaxis).

`tssi` runs in a tmux popup and shows:

- every session with a colour-coded role tag (`[B] [T] [R] [S] [P] [M]`) and native fuzzy filtering with match
  highlighting
- at the top, the agents (claude, opencode) that need you, then the ones that finished and you have not looked at yet
- a live preview of the selected window, drawn with its real split layout (only the zoomed pane when it is zoomed) and
  cropped to fit, never resizing the real session; scroll up to freeze a snapshot with history, scroll back down (or
  press End) to go live again

Enter takes you to the agent's window and pane, not only its session.

Outside the picker, `tssi next` jumps to the next agent that needs attention.

```tmux
bind s display-popup -EE -w 90% -h 90% tssi
bind a run-shell -b 'tssi next --client "#{client_tty}"'
```

`-EE` keeps the popup open when `tssi` exits with an error, so the message stays readable until you close it with
Esc or `C-c`.

```
tssi [--client <tty>] [--socket <name>]
tssi next [--client <tty>] [--socket <name>]
tssi --version
```

`tssi` must run inside tmux (`$TMUX` set). `--client` picks the client to switch (default: the one that opened the
popup) and `--socket` the server (`tmux -L <name>`).

Needs tmux 3.6 or newer: the picker's control connection survives removing its own session only with the
`no-detach-on-destroy` client flag that tmux 3.6 added. Older tmux ignores the flag. `M-d` and `M-D` also need
`setsid` (util-linux).

## Keys

| key | action |
|---|---|
| typing, Backspace, `C-u` (clear), `C-w` (delete word) | edit query |
| Up/Down, `C-p`/`C-n`, `C-k`/`C-j` | move selection |
| Enter | switch the popup's client to the target: queue row → the agent's window and pane; session row → the session. Then exit. |
| `M-d` | log `picker:M-d amux-rm`, switch away if it is the current session, run `bash -lc 'amux rm <name>'` in the background; refresh |
| `M-D` | in-TUI prompt `FORCE delete '<name>'? uncommitted/unpushed work is lost. [y/N]`; on `y`: log `picker:M-D amux-rm-force`, switch away, `amux rm <name> --force` in the background |
| `M-x` | in-TUI prompt `RAW kill '<name>'? worktrees are NOT cleaned up. [y/N]`; on `y`: log `picker:M-x raw-kill-session`, switch away, `kill-session` by session id, refresh |
| PgUp/PgDn, wheel over preview, End | preview scroll / go live |
| `M-←→↑↓`, click a split | focus that split of the preview; the wheel scrolls the split under the mouse, Enter lands on the focused split |
| Esc, `C-c`, `C-g` | quit |

On a queue row, `M-d`/`M-D`/`M-x` act on that agent's session. Destructive actions append a line to
`${XDG_STATE_HOME:-~/.local/state}/amux/session-events.log` before acting. Its time is local time from
`/etc/localtime`; `$TZ` is not read, and past the zone file's last listed transition the last offset is kept.

`amux rm` runs in its own session, so it keeps going when you quit the picker or the popup closes. While it runs the
footer shows `removing <name>…`, and another `M-d`/`M-D` on that session is refused. A failure shows its stderr in the
footer, or, once the picker has quit, as a message on your client's status line until you press a key.

If the list moves the selection to another session on its own (the selected session or agent went away), the next
`M-d` only says so; press it again to remove the newly selected session. An agent row that leaves the queue hands
the selection to its session's row.

## Build

Needs Zig 0.17.

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

installs `~/.local/bin/tssi`. `zig build test` runs the unit tests and `zig build integration` the end-to-end test
(needs `script` and `setsid` from util-linux). Both start their own tmux server (`tmux -L <unique> -f /dev/null`) and
never touch yours. Tests that need tmux skip themselves on tmux older than 3.6.

`tssi --version` prints the version baked in with `-Dversion=<string>` (default `0.0.0-dev`).

## Release

Push a `vX.Y.Z` tag. The release workflow runs the tests, builds a static `x86_64-linux-musl` binary with
`-Dversion=vX.Y.Z` and attaches `tssi-x86_64-linux` and `tssi-x86_64-linux.sha256` to a GitHub release.

## Agent state contract

Agents report their state through tmux pane user options on their own pane (`$TMUX_PANE`). The hooks that set them
live in hyprlander: [`tmux/agent-state`](https://github.com/noino/hyprlander/tree/master/tmux/agent-state).

| option | values |
|---|---|
| `@agent_state` | `working`, `needs`, `done`, `idle` (unset = no agent known) |
| `@agent_since` | epoch seconds of the last state change |
| `@agent_msg` | for `needs`: the agent's message, ≤ 200 chars; empty otherwise |
| `@agent_kind` | `claude` or `opencode` |

- A pane's state counts only while its `pane_current_command` is not a shell (`bash`, `zsh`, `fish`, `sh`, `dash`),
  so options left behind by an agent that exited are ignored.
- Attention order: `needs` before `done`, oldest `@agent_since` first within each. `working` and `idle` are not queued.
- A `done` pane becomes `idle` once its window is the active window of a session a real (non-control) client is
  attached to.
- The global option `@agent_summary` holds a status-line snippet such as `! 2 ✓ 1`, empty when nothing needs you.
