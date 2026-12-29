#!/usr/bin/env bash
# End-to-end test of the picker and `tssi next` against a throwaway tmux server.
# Usage: tests/integration.sh [path/to/tssi]   (zig build integration passes the built binary)
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tssi=$(realpath "${1:-$root/zig-out/bin/tssi}")
[[ -x $tssi ]] || { echo "tssi binary not found at $tssi (run zig build first)" >&2; exit 1; }
command -v tmux >/dev/null || { echo "tmux not found" >&2; exit 1; }
command -v script >/dev/null || { echo "script (util-linux) not found" >&2; exit 1; }

sock=tssi-int-$$
tmp=$(mktemp -d)
socket_path=
client_pid=

cleanup() {
    tmux -L "$sock" kill-server 2>/dev/null || true
    if [[ -n $client_pid ]]; then
        kill "$client_pid" 2>/dev/null || true
        wait "$client_pid" 2>/dev/null || true
    fi
    [[ -n $socket_path ]] && rm -f "$socket_path"
    exec 9>&- 2>/dev/null || true
    rm -rf "$tmp"
}
trap cleanup EXIT

# nothing in here may reach the user's own server, profile or state
unset TMUX TMUX_PANE
export HOME=$tmp/home XDG_STATE_HOME=$tmp/state SHELL=/bin/bash TERM=xterm-256color
export PATH=$tmp/bin:$PATH
mkdir -p "$HOME" "$tmp/bin"

t() { tmux -L "$sock" -f /dev/null "$@"; }

fail() {
    echo "not ok - $*" >&2
    if [[ -n ${pick_pane:-} ]]; then
        echo "--- picker pane:" >&2
        t capture-pane -p -t "$pick_pane" >&2 || true
    fi
    exit 1
}
pass() { echo "ok - $*"; }

# polls a condition for up to 5 s
wait_until() {
    for _ in $(seq 50); do
        eval "$1" && return 0
        sleep 0.1
    done
    return 1
}

screen() { t capture-pane -p -t "$pick_pane"; }
pane_dead() { t display-message -p -t "$pick_pane" '#{pane_dead}'; }
dead_status() { t display-message -p -t "$pick_pane" '#{pane_dead_status}'; }
client_field() { t list-clients -F "#{client_tty}	$1" | awk -F'\t' -v tty="$tty" '$1 == tty { print $2 }'; }

start_picker() {
    local cmd
    printf -v cmd '%q --socket %q --client %q' "$tssi" "$sock" "$tty"
    t respawn-pane -k -t "$pick_pane" "$cmd"
    wait_until 'screen | grep -q "╭ sessions"' || fail "picker did not draw"
}

# sessions: alpha (bash pane with a stale done), v1.2 (an agent waiting in its second window), beta (runs the picker)
t new-session -d -s alpha -x 200 -y 50 -n main
socket_path=$(t display-message -p '#{socket_path}')
t set-option -p -t alpha:main @agent_state done
t set-option -p -t alpha:main @agent_since "$(($(date +%s) - 30))"
t new-session -d -s v1.2 -x 200 -y 50 -n main
agent_win=$(t new-window -d -P -F '#{window_id}' -t 'v1.2:' -n agent)
agent=$(t split-window -d -h -P -F '#{pane_id}' -t "$agent_win" 'sleep 1000')
t set-option -p -t "$agent" @agent_state needs
t set-option -p -t "$agent" @agent_since "$(($(date +%s) - 60))"
t set-option -p -t "$agent" @agent_kind claude
t set-option -p -t "$agent" @agent_msg "permission please"
pick_win=$(t new-session -d -P -F '#{window_id}' -s beta -x 120 -y 40 -n picker)
pick_pane=$(t display-message -p -t "$pick_win" '#{pane_id}')
t set-option -w -t "$pick_win" remain-on-exit on

# a stand-in user client on alpha; the fifo held open on fd 9 keeps its stdin from ever ending,
# and its output shows what tmux draws on the client's status line
mkfifo "$tmp/client-in"
exec 9<>"$tmp/client-in"
script -qfc "tmux -L $sock attach -t alpha" /dev/null <"$tmp/client-in" >"$tmp/client.out" 2>&1 &
client_pid=$!
wait_until '[[ -n $(t list-clients -F "#{client_tty}") ]]' || fail "stand-in client did not attach"
tty=$(t list-clients -F '#{client_tty}' | head -n1)

# 1: the queue shows the dotted session's agent and ignores the stale done
start_picker
wait_until 'screen | grep -q "NEEDS YOU"' || fail "no NEEDS YOU header"
sleep 1
s=$(screen)
grep -q 'v1.2 › agent' <<<"$s" || fail "agent row missing"
grep -q 'permission please' <<<"$s" || fail "agent message missing"
! grep -q 'DONE' <<<"$s" || fail "stale done on a bash pane is shown"
pass "picker lists the agent of v1.2 and ignores the stale done"

# 2: enter lands the client on the agent's pane and quits
t send-keys -t "$pick_pane" Enter
wait_until '[[ $(client_field "#{pane_id}") == "$agent" ]]' || fail "client is on $(client_field '#{pane_id}'), not $agent"
wait_until '[[ $(pane_dead) == 1 ]]' || fail "picker did not exit after enter"
[[ $(dead_status) == 0 ]] || fail "picker exited with $(dead_status)"
pass "enter switches the client to the agent pane"

# 3: a 40x10 pane renders without crashing
t resize-window -t "$pick_win" -x 40 -y 10
start_picker
sleep 1
[[ $(pane_dead) == 0 ]] || fail "picker died at 40x10"
t send-keys -t "$pick_pane" C-c
wait_until '[[ $(pane_dead) == 1 ]]' || fail "C-c did not quit"
[[ $(dead_status) == 0 ]] || fail "picker exited with $(dead_status) at 40x10"
pass "40x10 renders and quits cleanly"

# 4: tssi next jumps to the agent, and does nothing when no agent needs you
"$tssi" next --socket "$sock" --client "$tty" || fail "tssi next failed"
wait_until '[[ $(client_field "#{pane_id}") == "$agent" ]]' || fail "next left the client on $(client_field '#{pane_id}')"
t set-option -p -t "$agent" @agent_state working
before=$(client_field '#{pane_id}')
"$tssi" next --socket "$sock" --client "$tty" || fail "tssi next with no agents exited $?"
sleep 0.3
[[ $(client_field '#{pane_id}') == "$before" ]] || fail "next switched although no agent needs you"
pass "tssi next jumps to the agent and is quiet without one"

# 5: M-d on the client's own session logs, switches away, runs amux and the picker keeps running
cat >"$tmp/bin/amux" <<EOF
#!/bin/sh
printf 'amux %s\n' "\$*" >>"$tmp/amux.log"
tmux -L "$sock" kill-session -t "\$2:"
EOF
chmod +x "$tmp/bin/amux"
# an installed amux has its state dir, which is where the event log goes
mkdir -p "$XDG_STATE_HOME/amux"
t switch-client -c "$tty" -t alpha:
t resize-window -t "$pick_win" -x 120 -y 40
start_picker
t send-keys -t "$pick_pane" -l alpha
sleep 0.3
t send-keys -t "$pick_pane" M-d
log=$XDG_STATE_HOME/amux/session-events.log
wait_until '[[ -s $tmp/amux.log ]]' || fail "amux stub was not called"
[[ $(cat "$tmp/amux.log") == "amux rm alpha" ]] || fail "amux stub got: $(cat "$tmp/amux.log")"
line=$(cat "$log")
[[ $line =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\ picker:M-d\ amux-rm\ session=alpha$ ]] || fail "event log line: $line"
drift=$(($(date +%s) - $(date -d "${line%% *}" +%s)))
((drift > -120 && drift < 120)) || fail "event log time is not local time: $line"
[[ $(client_field '#{session_name}') == beta ]] || fail "client was not switched away from alpha"
! t has-session -t alpha: 2>/dev/null || fail "alpha still exists"
sleep 1
[[ $(pane_dead) == 0 ]] || fail "picker died after its own session was removed"
t send-keys -t "$pick_pane" C-u
sleep 0.5
s=$(screen)
grep -q 'beta' <<<"$s" || fail "picker stopped refreshing"
! grep -q ' alpha' <<<"$s" || fail "alpha still listed"
t send-keys -t "$pick_pane" Escape
wait_until '[[ $(pane_dead) == 1 ]]' || fail "esc did not quit"
[[ $(dead_status) == 0 ]] || fail "picker exited with $(dead_status) after M-d"
pass "M-d logs, switches away, runs amux rm and the picker survives"

# 6: from a frozen queue row, its session's row goes live although both show the same pane
misc_pane=$(t new-session -d -P -F '#{pane_id}' -s misc -x 200 -y 50 -n main 'seq 300; exec sleep 1000')
t set-option -p -t "$misc_pane" @agent_state needs
t set-option -p -t "$misc_pane" @agent_since "$(($(date +%s) - 10))"
t set-option -p -t "$misc_pane" @agent_kind claude
t set-option -p -t "$misc_pane" @agent_msg "review please"
start_picker
t send-keys -t "$pick_pane" -l misc
wait_until 'screen | grep -q "review please"' || fail "misc agent row missing"
t send-keys -t "$pick_pane" PPage
wait_until 'screen | grep -q "frozen · -"' || fail "PgUp did not freeze the preview"
t send-keys -t "$pick_pane" Down
wait_until '! screen | grep -q "frozen · -"' || fail "the session row stayed frozen"
screen | grep -q 'misc › main' || fail "preview title missing after going live"
t send-keys -t "$pick_pane" Escape
wait_until '[[ $(pane_dead) == 1 ]]' || fail "esc did not quit"
pass "a new selection on the same pane returns to live"

# 7: a failed rm shows its message; a running rm shows progress, refuses a repeat and does not hold the picker
cat >"$tmp/bin/amux" <<'EOF'
#!/bin/sh
echo 'refused: dirty worktree' >&2
exit 1
EOF
start_picker
t send-keys -t "$pick_pane" -l misc
wait_until 'screen | grep -q "review please"' || fail "misc agent row missing"
t send-keys -t "$pick_pane" M-d
wait_until 'screen | grep -q "refused: dirty worktree"' || fail "amux rm failure not shown"
cat >"$tmp/bin/amux" <<EOF
#!/bin/sh
sleep 3
printf 'amux %s\n' "\$*" >>"$tmp/slow.log"
EOF
t send-keys -t "$pick_pane" M-d
wait_until 'screen | grep -q "removing misc…"' || fail "no progress shown while amux rm runs"
! screen | grep -q "refused: dirty worktree" || fail "old amux rm failure still shown"
t send-keys -t "$pick_pane" M-d
wait_until 'screen | grep -q "already removing misc"' || fail "a second M-d on the same session was not refused"
t send-keys -t "$pick_pane" Escape
wait_until '[[ $(pane_dead) == 1 ]]' || fail "picker did not quit while amux rm ran"
[[ ! -e $tmp/slow.log ]] || fail "picker waited for amux rm before quitting"
[[ $(dead_status) == 0 ]] || fail "picker exited with $(dead_status) while amux rm ran"
# the picker's exit hung up its terminal, amux rm must not go with it
wait_until '[[ -s $tmp/slow.log ]]' || fail "amux rm did not outlive the picker"
[[ $(cat "$tmp/slow.log") == "amux rm misc" ]] || fail "amux rm ran as: $(cat "$tmp/slow.log")"
pass "rm shows progress, refuses a repeat, and quitting leaves it running"

# 8: a failure after the picker quit reaches the client's status line, with # kept literal
cat >"$tmp/bin/amux" <<'EOF'
#!/bin/sh
sleep 1
echo 'refused: #{pane_id} is dirty' >&2
exit 1
EOF
start_picker
t send-keys -t "$pick_pane" -l misc
wait_until 'screen | grep -q "review please"' || fail "misc agent row missing"
t send-keys -t "$pick_pane" M-d
wait_until 'screen | grep -q "removing misc…"' || fail "no progress shown while amux rm runs"
t send-keys -t "$pick_pane" Escape
wait_until '[[ $(pane_dead) == 1 ]]' || fail "picker did not quit while amux rm ran"
wait_until 'grep -aqF "removing misc failed: refused: #{pane_id} is dirty" "$tmp/client.out"' ||
    fail "late amux rm failure did not reach the client"
pass "a late amux rm failure is shown on the client"

# 9: a zoomed window previews only its zoomed pane, not the panes the zoom hides
fill() { printf 'for i in $(seq 60); do echo %s; done; exec sleep 1000' "$1"; }
zoomed=$(t new-session -d -P -F '#{pane_id}' -s DEV-1234 -x 200 -y 50 -n main "$(fill ZOOMED)")
t split-window -d -h -t "$zoomed" "$(fill HIDDEN-RIGHT)"
t split-window -d -v -t "$zoomed" "$(fill HIDDEN-BELOW)"
t resize-pane -Z -t "$zoomed"
[[ $(t display-message -p -t "$zoomed" '#{window_zoomed_flag}') == 1 ]] || fail "the window did not zoom"
start_picker
t send-keys -t "$pick_pane" -l DEV
wait_until 'screen | grep -q "ZOOMED"' || fail "zoomed pane not previewed"
sleep 0.5
! screen | grep -q "HIDDEN" || fail "panes hidden by the zoom are drawn"
t send-keys -t "$pick_pane" Escape
wait_until '[[ $(pane_dead) == 1 ]]' || fail "esc did not quit"
pass "a zoomed window previews only its zoomed pane"

# 10: M-arrows move the preview focus between splits and enter lands on the focused one
t select-window -t "$agent_win"
t select-pane -t "$agent"
left=$(t list-panes -t "$agent_win" -F '#{pane_id} #{pane_left}' | awk '$2 == 0 { print $1 }')
start_picker
t send-keys -t "$pick_pane" -l v1.2
wait_until 'screen | grep -q "v1.2 › agent"' || fail "v1.2's agent window not previewed"
t send-keys -t "$pick_pane" M-Left
t send-keys -t "$pick_pane" Enter
wait_until '[[ $(client_field "#{pane_id}") == "$left" ]]' || fail "client is on $(client_field '#{pane_id}'), not the focused split $left"
wait_until '[[ $(pane_dead) == 1 ]]' || fail "picker did not exit after enter"
pass "M-Left focuses the left split and enter lands on it"

echo "all integration tests passed"
