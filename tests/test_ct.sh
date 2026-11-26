#!/usr/bin/env bash
# Integration tests for bin/ct, run inside WSL:  bash tests/test_ct.sh [filter]
#
# Each test gets its own tmux server (TMUX_TMPDIR), HOME, state dir and work
# folder, and a stub in place of Windows claude.exe, so it never touches the
# real tmux server, real state, or real Claude.

set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd -P)
CT=$(readlink -f "$HERE/../bin/ct")
STUB=$HERE/stub-claude/claude.exe
FILTER=${1:-}
export TERM=${TERM:-xterm-256color}
# First on PATH, so no test can reach a real cctl.
export PATH=$HERE/stub-cctl:$PATH

pass=0 fail=0 failed_names=()

# --- harness ------------------------------------------------------------------

setup() {
  T=$(mktemp -d)
  export TMUX_TMPDIR=$T/tmux HOME=$T/home
  export CT_STATE_DIR=$T/state CT_TEMPLATE=$T/no-user-template
  export CT_CLAUDE=$STUB STUB_LOG=$T/stub.log CT_SAVE_INTERVAL=3600
  unset TMUX TMUX_PANE
  mkdir -p "$TMUX_TMPDIR" "$HOME"
  W=$T/work; mkdir -p "$W"
  : > "$STUB_LOG"
  CLIENTS=()
}

teardown() {
  local saver
  saver=$(tmux show -gqv @ct_saver 2>/dev/null)
  tmux kill-server 2>/dev/null
  [ -n "$saver" ] && kill "$saver" 2>/dev/null
  # A test whose server ended on its own (last tab exited, reset) leaves its
  # saver asleep; find this test's by its private TMUX_TMPDIR, never by name
  # alone (that would hit other runs and the real one).
  local p
  for p in $(pgrep -f ' _saver$'); do
    tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -qxF "TMUX_TMPDIR=$TMUX_TMPDIR" && kill "$p"
  done
  # Only this test's clients: a pattern would also hit other runs' clients.
  [ ${#CLIENTS[@]} -gt 0 ] && kill "${CLIENTS[@]}" 2>/dev/null
  sleep 0.2
  rm -rf "$T"
}

FAILED=0
bad() { echo "    $*"; FAILED=1; }
assert_eq() { [ "$1" = "$2" ] || bad "${3:-value}: expected [$2], got [$1]"; }
assert_ne() { [ "$1" != "$2" ] || bad "${3:-value}: expected something other than [$2]"; }
assert_has() { grep -qF -- "$2" <<<"$1" || bad "${3:-text}: missing [$2] in [$1]"; }
assert_lacks() { grep -qF -- "$2" <<<"$1" && bad "${3:-text}: unexpected [$2] in [$1]"; return 0; }

# Poll a shell condition for up to 10s.
wait_for() {
  local i
  for i in $(seq 1 100); do eval "$1" >/dev/null 2>&1 && return 0; sleep 0.1; done
  bad "timed out waiting for: $1"; return 1
}

wins() { tmux list-windows -t "=$1" -F '#{window_name}' | paste -sd' '; }
idx() { tmux list-windows -t "=$1" -F '#{window_index}' | paste -sd' '; }
# Every pane of a session as "window pane pid": same output = same tabs, in
# the same order, with nothing restarted.
panes_of() { tmux list-panes -s -t "=$1" -F '#{window_id} #{pane_id} #{pane_pid}' | paste -sd' '; }
wid() { tmux list-windows -t "=$1" -F '#{window_id} #{window_name}' | awk -v n="$2" '$2==n{print $1}'; }
tab_of() { tmux show -wqv -t "$1" @ct_tab; }
screen() { tmux capture-pane -p -t "$1"; }
active() { tmux display -p -t "=$1:" '#{window_name}'; }
rows() { wc -l < "$CT_STATE_DIR/$1/tabs.tsv"; }
cwd_of() { tmux display -p -t "$(wid "$1" "$2")" '#{pane_current_path}'; }

# Wait until a tab's shell has finished its rcfile and shows a prompt.
prompt() { wait_for "screen '$1' | grep -q '\\\$ *\$'"; }
send() { prompt "$1"; tmux send-keys -t "$1" "$2" Enter; }

# Start (stub) Claude in a tab and wait until the "hook" recorded its id.
start_claude() {
  local w; w=$(wid "$1" "$2")
  send "$w" "${3:-claude}"
  wait_for "[ -s '$CT_STATE_DIR/$1/$(tab_of "$w").claude' ]"
}
claude_id() { cat "$CT_STATE_DIR/$1/$(tab_of "$(wid "$1" "$2")").claude"; }

kill_server() {
  local saver; saver=$(tmux show -gqv @ct_saver 2>/dev/null)
  tmux kill-server
  [ -n "$saver" ] && kill "$saver" 2>/dev/null
  wait_for "! tmux list-sessions"
}

# Attach a real client (through a pty) the way a terminal window would.
attach_client() {
  # script turns EOF on its stdin into a ^D typed into the client, which the
  # active tab's shell reads as "exit". A FIFO opened read-write never hits
  # EOF and dies with script, so it leaves nothing behind.
  [ -p "$T/client.in" ] || mkfifo "$T/client.in"
  script -qfc "tmux attach -t =$1" /dev/null 0<>"$T/client.in" >/dev/null 2>&1 &
  CLIENTS+=($!)
  wait_for "[ \"\$(tmux list-clients | wc -l)\" -ge 1 ]"
}

run_test() {
  local name=$1
  [ -n "$FILTER" ] && [[ $name != *$FILTER* ]] && return
  setup; FAILED=0
  "$name"
  if [ "$FAILED" = 0 ]; then pass=$((pass+1)); echo "ok   ${name#test_}"
  else fail=$((fail+1)); failed_names+=("$name"); echo "FAIL ${name#test_}"; fi
  teardown
}

# --- new workspace ------------------------------------------------------------

test_new_folder_gets_template() {
  local key; key=$("$CT" -d "$W")
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 claude4" tabs
  assert_eq "$(tmux list-windows -t "=$key" -F '#{@ct_kind}' | paste -sd' ')" \
    "shell shell claude claude claude claude" kinds
  assert_eq "$(active "$key")" term1 "active tab"
  assert_eq "$(rows "$key")" 6 "saved rows"
  assert_eq "$(cat "$CT_STATE_DIR/$key/dir")" "$W" "saved dir"
  assert_eq "$(cwd_of "$key" claude3)" "$W" "tab cwd"
}

test_status_bar_fits_all_tabs_at_80_columns() {
  mkdir -p "$W/my-project"
  local key; key=$("$CT" -d "$W/my-project")
  assert_has "$(tmux display -p -t "=$key:" '#{T:status-left}')" "my-project" "folder name shown"
  assert_eq "$(tmux show -v -t "=$key:" status-right)" "" "status-right"
  # Widest default suite: left + "1:term1* 2:term2 ... 6:claude4" must fit in 80.
  local left tabs
  left=$(tmux display -p -t "=$key:" '#{T:status-left}' | sed 's/#\[[^]]*\]//g')
  tabs=$(tmux list-windows -t "=$key" -F '#I:#W#F' | paste -sd' ')
  [ $(( ${#left} + ${#tabs} )) -le 80 ] || bad "status too wide: ${#left}+${#tabs} > 80"
}

test_tabs_and_splits_count_from_1() {
  local key w; key=$("$CT" -d "$W")
  assert_eq "$(idx "$key")" "1 2 3 4 5 6" "tab numbers"
  assert_eq "$(active "$key")" term1 "active tab"
  w=$(wid "$key" term1)
  tmux split-window -d -t "$w"
  assert_eq "$(tmux list-panes -t "$w" -F '#{pane_index}' | paste -sd' ')" "1 2" "split numbers"
  # A tab opened by hand (prefix c) comes next; its shell numbers its splits.
  tmux new-window -d -t "=$key:" -n extra
  w=$(wid "$key" extra)
  wait_for "[ \"\$(tmux show -wqv -t '$w' pane-base-index)\" = 1 ]"
  assert_eq "$(idx "$key")" "1 2 3 4 5 6 7" "hand-opened tab number"
  "$CT" save; kill_server
  "$CT" -d "$W" >/dev/null
  assert_eq "$(idx "$key")" "1 2 3 4 5 6 7" "restored tab numbers"
  assert_eq "$(active "$key")" term1 "restored active tab"
}

test_reopen_renumbers_session_made_by_older_ct() {
  local key w before; key=$("$CT" -d "$W")
  tmux select-window -t "$(wid "$key" claude2)"
  # What an older ct left behind: tabs and splits counted from 0.
  tmux set -t "=$key:" base-index 0; tmux move-window -r -t "=$key:"
  for w in $(tmux list-windows -t "=$key" -F '#{window_id}'); do tmux set -w -t "$w" pane-base-index 0; done
  assert_eq "$(idx "$key")" "0 1 2 3 4 5" "older numbering"
  before=$(panes_of "$key")
  "$CT" -d "$W" >/dev/null
  assert_eq "$(idx "$key")" "1 2 3 4 5 6" "renumbered"
  assert_eq "$(panes_of "$key")" "$before" "same tabs, same order, nothing restarted"
  assert_eq "$(active "$key")" claude2 "active tab kept"
  assert_eq "$(tmux list-panes -s -t "=$key" -F '#{pane_index}' | sort -u | paste -sd' ')" 1 "splits from 1"
}

# Renumbering is only the upgrade from 0: a gap left by a closed tab stays
# (tmux's own default), so a tab never changes number under the user.
test_reopen_leaves_tab_numbers_alone() {
  local key; key=$("$CT" -d "$W")
  tmux kill-window -t "$(wid "$key" claude1)"
  "$CT" -d "$W" >/dev/null
  assert_eq "$(idx "$key")" "1 2 4 5 6" "tab numbers"
}

# --- scrolling ----------------------------------------------------------------

# Type raw bytes into the attached client, as the terminal would.
# Opened read-write: a plain >> would block forever if the client had died.
type_keys() { printf "$1" 1<>"$T/client.in"; sleep 0.3; }
in_mode() { tmux display -p -t "$1" '#{pane_in_mode}'; }
scroll_pos() { tmux display -p -t "$1" '#{scroll_position}'; }
PGUP='\033[5~' PGDN='\033[6~' WHEEL_UP='\033[<64;10;5M'

# A ct tab with a screenful of history, attached, ready for scroll keys.
scroll_setup() {
  key=$("$CT" -d "$W"); w=$(wid "$key" term1)
  send "$w" 'seq 1 200'
  prompt "$w"
  attach_client "$key"
}

test_mouse_on_only_in_ct_sessions() {
  local key; key=$("$CT" -d "$W")
  tmux new-session -d -s plain
  assert_eq "$(tmux show -v -t "=$key:" mouse)" on "ct session mouse"
  assert_eq "$(tmux show -v -t =plain: mouse 2>/dev/null)" "" "plain session mouse (inherits)"
  assert_eq "$(tmux show -gv mouse)" off "global mouse untouched"
}

test_wheel_scrolls_history_instead_of_arrow_keys() {
  local key w p1; scroll_setup
  type_keys "$WHEEL_UP"
  assert_eq "$(in_mode "$w")" 1 "copy mode after wheel"
  p1=$(scroll_pos "$w")
  [ "$p1" -gt 0 ] || bad "first notch didn't scroll"
  type_keys "$WHEEL_UP"
  [ "$(scroll_pos "$w")" -gt "$p1" ] || bad "second notch didn't scroll further"
}

test_wheel_reaches_fullscreen_apps() {
  local key w; scroll_setup
  # Claude fullscreen asks for mouse reporting and scrolls itself.
  send "$w" "printf '\\033[?1049h\\033[?1000h\\033[?1006h'; cat -v"
  wait_for "[ \"\$(tmux display -p -t '$w' '#{mouse_any_flag}')\" = 1 ]"
  type_keys "$WHEEL_UP"
  assert_eq "$(in_mode "$w")" 0 "no copy mode in mouse app"
  wait_for "screen '$w' | grep -qF '^[[<64;'"
}

test_wheel_stock_in_non_ct_sessions() {
  local key; key=$("$CT" -d "$W")
  tmux new-session -d -s plain -c "$W" 'bash --norc'
  tmux set -t =plain: mouse on
  tmux send-keys -t =plain: 'seq 1 200' Enter
  attach_client plain
  type_keys "$WHEEL_UP"
  assert_eq "$(in_mode =plain:)" 1 "stock: wheel enters copy mode"
  assert_eq "$(scroll_pos =plain:)" 0 "stock: first notch doesn't scroll"
}

test_pgup_scrolls_and_pgdn_returns() {
  local key w p1 p2; scroll_setup
  type_keys "$PGUP"
  assert_eq "$(in_mode "$w")" 1 "copy mode after PgUp"
  p1=$(scroll_pos "$w")
  [ "$p1" -gt 0 ] || bad "PgUp didn't scroll"
  type_keys "$PGUP"; p2=$(scroll_pos "$w")
  [ "$p2" -gt "$p1" ] || bad "2nd PgUp didn't scroll further ($p2 <= $p1)"
  type_keys "$PGDN"
  assert_eq "$(scroll_pos "$w")" "$p1" "PgDn pages back down"
  type_keys "$PGDN$PGDN$PGDN"
  assert_eq "$(in_mode "$w")" 0 "PgDn past the bottom leaves copy mode"
  # Back in the shell, typing works again.
  send "$w" 'echo back-$((40+2))'
  wait_for "screen '$w' | grep -q back-42"
}

test_pgup_reaches_fullscreen_apps() {
  local key w; scroll_setup
  # An app on the alternate screen (like Claude fullscreen, less, vim) gets
  # the key itself; cat -v shows it arrived as ^[[5~.
  send "$w" "printf '\\033[?1049h'; cat -v"
  wait_for "[ \"\$(tmux display -p -t '$w' '#{alternate_on}')\" = 1 ]"
  type_keys "$PGUP"
  assert_eq "$(in_mode "$w")" 0 "no copy mode in fullscreen app"
  wait_for "screen '$w' | grep -qF '^[[5~'"
}

test_pgup_reaches_mouse_apps() {
  local key w; scroll_setup
  # An app that asked for mouse reporting (normal screen) keeps PgUp too.
  send "$w" "printf '\\033[?1000h'; cat -v"
  wait_for "[ \"\$(tmux display -p -t '$w' '#{mouse_any_flag}')\" = 1 ]"
  type_keys "$PGUP"
  assert_eq "$(in_mode "$w")" 0 "no copy mode in mouse app"
  wait_for "screen '$w' | grep -qF '^[[5~'"
}

test_pgup_untouched_in_non_ct_sessions() {
  local key; key=$("$CT" -d "$W")
  tmux new-session -d -s plain -c "$W" 'bash --norc'
  tmux send-keys -t =plain: 'cat -v' Enter
  attach_client plain
  type_keys "$PGUP"
  assert_eq "$(in_mode =plain:)" 0 "no copy mode in plain session"
  wait_for "screen =plain: | grep -qF '^[[5~'"
}

test_pgup_reaches_normal_screen_programs() {
  local key w; scroll_setup
  # Pagers like `git log` (less -X) and other programs stay on the normal
  # screen; only a shell prompt or Claude gets PgUp turned into scrolling.
  send "$w" "cat -v"
  wait_for "[ \"\$(tmux display -p -t '$w' '#{pane_current_command}')\" = cat ]"
  type_keys "$PGUP"
  assert_eq "$(in_mode "$w")" 0 "no copy mode under cat"
  wait_for "screen '$w' | grep -qF '^[[5~'"
}

test_pgup_reaches_less_without_alternate_screen() {
  command -v less >/dev/null || return 0
  local key w top; scroll_setup
  seq 1 500 > "$T/f"
  send "$w" "LESS=FRX less +G '$T/f'"
  wait_for "screen '$w' | grep -q '^500\$'"
  top=$(screen "$w" | head -1)
  type_keys "$PGUP"
  assert_eq "$(in_mode "$w")" 0 "no copy mode under less -X"
  wait_for "[ \"\$(screen '$w' | head -1)\" != '$top' ]"
}

test_pgup_without_history_keeps_typing_working() {
  local key w; key=$("$CT" -d "$W"); w=$(wid "$key" term1)
  prompt "$w"; tmux clear-history -t "$w"
  attach_client "$key"
  type_keys "$PGUP"
  assert_eq "$(in_mode "$w")" 0 "nothing to scroll: no copy mode"
  type_keys 'echo typed-$((40+2))\r'
  wait_for "screen '$w' | grep -q typed-42"
}

test_wheel_sends_arrows_to_fullscreen_programs_without_mouse() {
  local key w; scroll_setup
  # less, man: alternate screen, no mouse reporting. The terminal used to
  # send arrows here; tmux's default would drop the wheel entirely.
  send "$w" "printf '\033[?1049h'; cat -v"
  wait_for "[ \"\$(tmux display -p -t '$w' '#{alternate_on}')\" = 1 ]"
  type_keys "$WHEEL_UP"
  type_keys '\033[<65;10;5M'
  assert_eq "$(in_mode "$w")" 0 "no copy mode"
  wait_for "screen '$w' | grep -qF '^[[A^[[A^[[A^[[B^[[B^[[B'"
}

# --- select-to-copy in shell tabs ---------------------------------------------

# Drag in term1 from (3,5), released at (x,y). The client is 80x24, so row 24
# is the status line (folder name at its left, then the tab list).
drag_to() {
  type_keys '\033[<0;3;5M'; type_keys '\033[<32;10;8M'
  type_keys "\\033[<32;$1;$2M"; type_keys "\\033[<0;$1;$2m"; sleep 0.5
}
copied() { tmux show-buffer 2>/dev/null; }

test_drag_in_pane_copies() {
  local key w; scroll_setup
  drag_to 15 10
  assert_eq "$(in_mode "$w")" 0 "copy mode left"
  [ -n "$(copied)" ] || bad "nothing copied"
}

test_drag_released_on_status_line_still_copies() {
  local key w x; scroll_setup
  for x in 20 3; do   # over the tab list, then over the folder name
    drag_to "$x" 24
    assert_eq "$(in_mode "$w")" 0 "copy mode left (x=$x)"
    [ -n "$(copied)" ] || bad "nothing copied (x=$x)"
    tmux delete-buffer 2>/dev/null
  done
}

test_drag_released_in_other_split_still_copies() {
  local key w left; scroll_setup
  tmux split-window -h -t "$w"; prompt "$(tmux display -p -t "$w" '#{pane_id}')"
  left=$(tmux list-panes -t "$w" -F '#{pane_id}' | head -1)
  tmux select-pane -t "$left"
  # Start in the left pane, release over the right one.
  type_keys '\033[<0;3;5M'; type_keys '\033[<32;10;8M'
  type_keys '\033[<32;60;8M'; type_keys '\033[<0;60;8m'; sleep 0.5
  assert_eq "$(tmux list-panes -t "$w" -F '#{pane_in_mode}' | sort -u | paste -sd' ')" 0 "no pane left in copy mode"
  [ -n "$(copied)" ] || bad "nothing copied"
}

test_drag_end_still_reaches_mouse_apps() {
  local key w; scroll_setup
  send "$w" "printf '\\033[?1049h\\033[?1002h\\033[?1006h'; cat -v"
  wait_for "[ \"\$(tmux display -p -t '$w' '#{mouse_any_flag}')\" = 1 ]"
  drag_to 15 10
  assert_eq "$(in_mode "$w")" 0 "no copy mode in mouse app"
  wait_for "screen '$w' | grep -qF '^[[<0;15;10m'"
}

test_reopen_upgrades_session_made_by_older_ct() {
  local key; key=$("$CT" -d "$W")
  # What an older ct left behind: no mouse, no PgUp binding.
  tmux set -t "=$key:" -u mouse; tmux unbind -n PPage
  "$CT" -d "$W" >/dev/null
  assert_eq "$(tmux show -v -t "=$key:" mouse)" on "mouse after reopen"
  assert_has "$(tmux list-keys -T root PPage)" "copy-mode -eu" "PgUp binding"
}

test_refresh_upgrades_live_sessions_in_place() {
  local key k2 before; key=$("$CT" -d "$W"); mkdir -p "$W/b"; k2=$("$CT" -d "$W/b")
  tmux new-session -d -s plain
  for k in "$key" "$k2"; do tmux set -t "=$k:" -u mouse; done
  tmux set -t "=$key:" base-index 0; tmux move-window -r -t "=$key:"
  tmux unbind -n PPage
  before=$(tmux list-windows -a -F '#{window_id}' | paste -sd' ')
  "$CT" _refresh || bad "refresh failed"
  assert_eq "$(tmux show -v -t "=$key:" mouse)" on "first session"
  assert_eq "$(tmux show -v -t "=$k2:" mouse)" on "second session"
  assert_eq "$(idx "$key")" "1 2 3 4 5 6" "first session renumbered"
  assert_eq "$(tmux show -v -t =plain: mouse 2>/dev/null)" "" "plain session untouched"
  assert_eq "$(idx plain)" 0 "plain session numbering untouched"
  assert_has "$(tmux list-keys -T root PPage)" "copy-mode -eu" "PgUp binding"
  assert_has "$(tmux list-keys -T root WheelUpPane)" "@ct_key" "wheel binding"
  assert_eq "$(tmux list-windows -a -F '#{window_id}' | paste -sd' ')" "$before" "no tab rebuilt"
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 claude4" "tabs intact"
}

test_installer_updates_open_workspaces_and_uninstall_restores_keys() {
  local key stock_wheel out
  # tmux's own default, from a separate throwaway server.
  # tmux lists its built-in commands as { cmd }, rebound ones as "cmd".
  stock_wheel=$(tmux -L stock -f /dev/null start-server \; list-keys -T root WheelUpPane |
    sed 's/{ \([^}]*\) }/"\1"/g')
  key=$("$CT" -d "$W")
  tmux set -t "=$key:" -u mouse; tmux unbind -n PPage
  out=$(bash "$HERE/../install.sh" 2>&1) || bad "install failed: $out"
  assert_eq "$(tmux show -v -t "=$key:" mouse)" on "mouse after install"
  assert_has "$(tmux list-keys -T root PPage)" "@ct_key" "PgUp after install"
  out=$(bash "$HERE/../install.sh" --uninstall 2>&1) || bad "uninstall failed: $out"
  assert_eq "$(tmux list-keys -T root PPage 2>/dev/null)" "" "PgUp unbound"
  assert_eq "$(tmux list-keys -T root WheelDownPane 2>/dev/null)" "" "wheel-down unbound"
  assert_eq "$(tmux list-keys -T root MouseDragEnd1Pane 2>/dev/null)" "" "drag-end unbound"
  assert_eq "$(tmux list-keys -T root MouseDragEnd1StatusLeft 2>/dev/null)" "" "status drag-end unbound"
  assert_eq "$(tmux list-keys -T root WheelUpPane)" "$stock_wheel" "stock wheel binding"
  tmux has-session -t "=$key" || bad "uninstall killed the workspace"
}

test_missing_key_config_still_opens_workspace() {
  local key out
  mkdir -p "$T/share"; cp "$HERE/../share/ct/tab.bashrc" "$HERE/../share/ct/template" "$T/share/"
  out=$(CT_SHARE=$T/share "$CT" -d "$W" 2>&1 >/dev/null) || bad "ct failed: $out"
  assert_has "$out" "keys.tmux.conf" warning
  key=$(CT_SHARE=$T/share "$CT" -d "$W" 2>/dev/null)
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 claude4" tabs
  # A broken one: tmux prints its parse error on stdout; ct must not pass it on.
  printf 'bind -n PPage {\n' > "$T/share/keys.tmux.conf"
  out=$(CT_SHARE=$T/share "$CT" -d "$W" 2>/dev/null) || bad "ct failed with broken file"
  assert_eq "$out" "$key" "stdout is just the session name"
}

test_refresh_without_server_starts_nothing() {
  "$CT" _refresh || bad "refresh failed"
  tmux list-sessions >/dev/null 2>&1 && bad "refresh started a tmux server"
  return 0
}

# --- Claude renderer / hook failures -------------------------------------------

test_claude_runs_fullscreen_in_ct_tabs() {
  local key env; key=$("$CT" -d "$W")
  start_claude "$key" claude1
  env=$(tail -1 "$STUB_LOG.env")
  assert_eq "${env%%|*}" 1 "CLAUDE_CODE_NO_FLICKER"
  # Both variables reach Windows, each listed once.
  assert_eq "$(tr ':' '\n' <<<"${env#*|}" | grep -cx CLAUDE_CODE_NO_FLICKER)" 1 "WSLENV renderer entry"
  assert_eq "$(tr ':' '\n' <<<"${env#*|}" | grep -cx CT_TAB_FILE/p)" 1 "WSLENV tab-file entry"
}

test_resumed_claude_runs_fullscreen() {
  local key; key=$("$CT" -d "$W")
  start_claude "$key" claude1
  "$CT" save; kill_server; : > "$STUB_LOG"; : > "$STUB_LOG.env"
  "$CT" -d "$W" >/dev/null
  wait_for "[ \$(grep -c -- --resume '$STUB_LOG') -eq 1 ]"
  wait_for "[ -s '$STUB_LOG.env' ]"
  assert_eq "$(cut -d'|' -f1 "$STUB_LOG.env")" 1 "resumed CLAUDE_CODE_NO_FLICKER"
}

test_user_can_keep_claude_default_renderer() {
  echo 'export CLAUDE_CODE_NO_FLICKER=0' > "$HOME/.bashrc"
  local key; key=$("$CT" -d "$W")
  start_claude "$key" claude1
  assert_eq "$(tail -1 "$STUB_LOG.env" | cut -d'|' -f1)" 0 "user's choice wins"
}

test_exec_ct_shell_upgrades_a_tab_opened_before_the_update() {
  local key w tab; key=$("$CT" -d "$W"); w=$(wid "$key" claude1); tab=$(tab_of "$w")
  # A tab shell from an older ct: no renderer setting in its environment.
  send "$w" 'unset CLAUDE_CODE_NO_FLICKER; export WSLENV=CT_TAB_FILE/p'
  send "$w" "exec $(printf %q "$CT") _shell"
  start_claude "$key" claude1
  assert_eq "$(tail -1 "$STUB_LOG.env" | cut -d'|' -f1)" 1 "renderer after reload"
  assert_eq "$(tab_of "$w")" "$tab" "same tab id"
  assert_eq "$(tail -1 "$STUB_LOG" | cut -d'|' -f1)" "$CT_STATE_DIR/$key/$tab.claude" "same conversation slot"
}

test_save_always_succeeds() {
  local key; key=$("$CT" -d "$W")
  # A non-ct session listed last used to make `ct save` exit 1.
  tmux new-session -d -s zzz-plain
  "$CT" save || bad "save exited $?"
  return 0
}

test_save_hooks_never_put_a_tab_in_view_mode() {
  local key; key=$("$CT" -d "$W")
  tmux new-session -d -s zzz-plain
  attach_client "$key"
  # Fire the snapshot hooks: new tab, rename, close.
  tmux new-window -t "=$key:" -n extra; prompt "$(wid "$key" extra)"
  tmux rename-window -t "$(wid "$key" extra)" extra2
  tmux kill-window -t "$(wid "$key" extra2)"
  sleep 1
  assert_eq "$(tmux list-panes -a -F '#{pane_in_mode}' | sort -u | paste -sd' ')" 0 "no pane in a mode"
}

test_hint_only_in_claude_tabs() {
  local key; key=$("$CT" -d "$W")
  prompt "$(wid "$key" claude2)"; prompt "$(wid "$key" term1)"
  assert_has "$(screen "$(wid "$key" claude2)")" "type claude to open Claude here" "claude tab"
  assert_lacks "$(screen "$(wid "$key" term1)")" "open Claude here" "shell tab"
}

test_claude_command_works_in_tab() {
  local key; key=$("$CT" -d "$W")
  start_claude "$key" claude1
  assert_has "$(screen "$(wid "$key" claude1)")" "STUB CLAUDE RUNNING" "claude function"
}

test_reopen_reuses_live_session() {
  local k1 k2; k1=$("$CT" -d "$W"); k2=$("$CT" -d "$W")
  assert_eq "$k2" "$k1" key
  assert_eq "$(tmux list-sessions | wc -l)" 1 sessions
  assert_eq "$(tmux list-windows -t "=$k1" | wc -l)" 6 windows
}

test_concurrent_open_makes_one_session() {
  "$CT" -d "$W" >/dev/null & "$CT" -d "$W" >/dev/null & wait
  assert_eq "$(tmux list-sessions | wc -l)" 1 sessions
  assert_eq "$(tmux list-windows -a | wc -l)" 6 windows
}

# --- restore after the server dies --------------------------------------------

test_restore_resumes_each_tabs_own_conversation() {
  local key id1 id2 t1 t2 log
  key=$("$CT" -d "$W")
  start_claude "$key" claude1; start_claude "$key" claude2
  id1=$(claude_id "$key" claude1); id2=$(claude_id "$key" claude2)
  t1=$(tab_of "$(wid "$key" claude1)"); t2=$(tab_of "$(wid "$key" claude2)")
  assert_ne "$id1" "$id2" "per-tab ids"
  "$CT" save; kill_server; : > "$STUB_LOG"
  "$CT" -d "$W" >/dev/null
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 claude4" tabs
  assert_eq "$(tab_of "$(wid "$key" claude1)")" "$t1" "tab id kept"
  wait_for "[ \$(grep -c -- --resume '$STUB_LOG') -ge 2 ]"
  log=$(cat "$STUB_LOG")
  assert_has "$log" "$t1.claude|--resume $id1" "claude1 resumed its own id"
  assert_has "$log" "$t2.claude|--resume $id2" "claude2 resumed its own id"
  assert_eq "$(wc -l < "$STUB_LOG")" 2 "only the two Claude tabs launched Claude"
  prompt "$(wid "$key" claude3)"
  assert_has "$(screen "$(wid "$key" claude3)")" "open Claude here" "idle slot shows hint"
}

test_quit_claude_restores_as_plain_slot() {
  local key w; key=$("$CT" -d "$W")
  start_claude "$key" claude1
  w=$(wid "$key" claude1)
  tmux send-keys -t "$w" q Enter
  wait_for "! pgrep -P \$(tmux display -p -t $w '#{pane_pid}') -x claude.exe"
  "$CT" save; kill_server; : > "$STUB_LOG"
  "$CT" -d "$W" >/dev/null
  prompt "$(wid "$key" claude1)"
  assert_eq "$(wc -l < "$STUB_LOG")" 0 "no Claude relaunched"
  assert_has "$(screen "$(wid "$key" claude1)")" "open Claude here" hint
}

test_restore_resumes_through_the_launcher_each_tab_used() {
  local key id1 id2 t1 t2 log
  key=$("$CT" -d "$W")
  start_claude "$key" claude1; start_claude "$key" claude2 'cctl claude'
  id1=$(claude_id "$key" claude1); id2=$(claude_id "$key" claude2)
  t1=$(tab_of "$(wid "$key" claude1)"); t2=$(tab_of "$(wid "$key" claude2)")
  "$CT" save; kill_server; : > "$STUB_LOG"
  "$CT" -d "$W" >/dev/null
  wait_for "[ \$(grep -c -- --resume '$STUB_LOG') -ge 2 ]"
  log=$(cat "$STUB_LOG")
  assert_has "$log" "$t1.claude|--resume $id1" "claude tab resumed by claude"
  assert_has "$log" "$t2.claude|cctl claude --resume $id2" "cctl tab resumed by cctl"
}

test_quit_claude_under_cctl_restores_as_plain_slot() {
  local key w; key=$("$CT" -d "$W")
  start_claude "$key" claude1 'cctl claude'; start_claude "$key" claude2 'cctl claude'
  w=$(wid "$key" claude1)
  tmux send-keys -t "$w" q Enter
  wait_for "! pgrep -P \$(tmux display -p -t $w '#{pane_pid}') -x node.exe"
  "$CT" save; kill_server; : > "$STUB_LOG"
  "$CT" -d "$W" >/dev/null
  wait_for "grep -q -- --resume '$STUB_LOG'"
  prompt "$(wid "$key" claude1)"
  assert_eq "$(wc -l < "$STUB_LOG")" 1 "only the tab still running Claude relaunched it"
  assert_has "$(screen "$(wid "$key" claude1)")" "open Claude here" hint
}

test_restore_keeps_cwd_names_and_active_tab() {
  local key; key=$("$CT" -d "$W"); mkdir -p "$W/sub"
  send "$(wid "$key" term2)" "cd sub"
  wait_for "[ \"\$(cwd_of $key term2)\" = '$W/sub' ]"
  tmux rename-window -t "$(wid "$key" claude4)" notes
  tmux select-window -t "$(wid "$key" term2)"
  "$CT" save; kill_server
  "$CT" -d "$W" >/dev/null
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 notes" names
  assert_eq "$(cwd_of "$key" term2)" "$W/sub" cwd
  assert_eq "$(active "$key")" term2 "active tab"
}

test_missing_cwd_falls_back_to_folder() {
  local key; key=$("$CT" -d "$W"); mkdir -p "$W/gone"
  send "$(wid "$key" term1)" "cd gone"
  wait_for "[ \"\$(cwd_of $key term1)\" = '$W/gone' ]"
  "$CT" save; kill_server; rm -rf "$W/gone"
  "$CT" -d "$W" >/dev/null
  assert_eq "$(cwd_of "$key" term1)" "$W" cwd
}

test_server_kill_keeps_state() {
  local key; key=$("$CT" -d "$W")
  kill_server
  assert_eq "$(rows "$key")" 6 "rows after kill"
}

# --- hooks keep the snapshot current ------------------------------------------

test_hand_opened_tab_is_tracked() {
  local key; key=$("$CT" -d "$W")
  tmux new-window -t "=$key:" -n extra
  wait_for "[ \$(wc -l < '$CT_STATE_DIR/$key/tabs.tsv') -eq 7 ]"
  start_claude "$key" extra
  "$CT" save; kill_server; : > "$STUB_LOG"
  "$CT" -d "$W" >/dev/null
  assert_has "$(wins "$key")" extra tabs
  wait_for "grep -q -- --resume '$STUB_LOG'"
}

test_closing_tab_saves_and_forgets_its_conversation() {
  local key f; key=$("$CT" -d "$W")
  start_claude "$key" claude1
  f=$CT_STATE_DIR/$key/$(tab_of "$(wid "$key" claude1)").claude
  tmux kill-window -t "$(wid "$key" claude1)"
  wait_for "[ \$(wc -l < '$CT_STATE_DIR/$key/tabs.tsv') -eq 5 ]"
  wait_for "[ ! -e '$f' ]"
}

test_detach_snapshot_catches_unhooked_changes() {
  local key; key=$("$CT" -d "$W"); mkdir -p "$W/sub"
  attach_client "$key"
  send "$(wid "$key" term1)" "cd sub"
  wait_for "[ \"\$(cwd_of $key term1)\" = '$W/sub' ]"
  kill -HUP "${CLIENTS[@]}"                   # terminal window closed
  wait_for "grep -qF '$W/sub' '$CT_STATE_DIR/$key/tabs.tsv'"
}

test_background_saver_catches_unhooked_changes() {
  export CT_SAVE_INTERVAL=1
  local key; key=$("$CT" -d "$W"); mkdir -p "$W/sub"
  send "$(wid "$key" term1)" "cd sub"
  wait_for "grep -qF '$W/sub' '$CT_STATE_DIR/$key/tabs.tsv'"
}

test_non_ct_sessions_are_never_saved() {
  tmux new-session -d -s plain
  local key; key=$("$CT" -d "$W")
  "$CT" save
  assert_eq "$(ls "$CT_STATE_DIR" | paste -sd' ')" "$key" "state dirs"
}

# --- ending a workspace -------------------------------------------------------

test_exit_in_one_tab_keeps_workspace() {
  local key; key=$("$CT" -d "$W")
  send "$(wid "$key" term1)" exit
  wait_for "[ \$(wc -l < '$CT_STATE_DIR/$key/tabs.tsv') -eq 5 ]"
  assert_eq "$(wins "$key")" "term2 claude1 claude2 claude3 claude4" tabs
}

test_exit_in_last_tab_forgets_workspace() {
  printf 'only shell\n' > "$CT_TEMPLATE"
  local key t1; key=$("$CT" -d "$W")
  t1=$(tab_of "$(wid "$key" only)")
  send "$(wid "$key" only)" exit
  wait_for "! tmux has-session -t '=$key'"
  wait_for "[ ! -d '$CT_STATE_DIR/$key' ]"
  "$CT" -d "$W" >/dev/null
  assert_ne "$(tab_of "$(wid "$key" only)")" "$t1" "fresh tab id"
}

test_reset_closes_and_forgets() {
  local key out; key=$("$CT" -d "$W")
  out=$("$CT" reset "$W")
  assert_has "$out" "reset $W" message
  tmux has-session -t "=$key" 2>/dev/null && bad "session still alive"
  [ -e "$CT_STATE_DIR/$key" ] && bad "state still present"
  return 0
}

test_ls_shows_live_and_saved() {
  mkdir -p "$W/a" "$W/b"
  local ka kb out; ka=$("$CT" -d "$W/a"); kb=$("$CT" -d "$W/b")
  tmux kill-session -t "=$kb"
  out=$("$CT" ls)
  assert_has "$out" "live    6 tabs  $W/a" live
  assert_has "$out" "saved   6 tabs  $W/b" saved
}

# --- identity -----------------------------------------------------------------

test_same_basename_different_folders_are_separate() {
  mkdir -p "$W/x/app" "$W/y/app"
  local k1 k2; k1=$("$CT" -d "$W/x/app"); k2=$("$CT" -d "$W/y/app")
  assert_ne "$k1" "$k2" keys
  [[ $k1 == app-* && $k2 == app-* ]] || bad "names should start with the folder name: $k1 $k2"
  assert_eq "$(tmux list-sessions | wc -l)" 2 sessions
}

test_windows_paths_and_drive_case_are_one_workspace() {
  [ -d /mnt/c/Windows ] || { echo "    (skipped: no /mnt/c)"; return; }
  local k1 k2 k3
  k1=$("$CT" -d /mnt/c/Windows); k2=$("$CT" -d /mnt/c/windows); k3=$("$CT" -d 'C:\Windows')
  assert_eq "$k2" "$k1" "case variant"
  assert_eq "$k3" "$k1" "Windows path"
  assert_eq "$(tmux list-sessions | wc -l)" 1 sessions
}

test_paths_with_spaces_and_quotes() {
  local d="$W/my dir/it's \$here" key
  mkdir -p "$d/sub dir"
  key=$("$CT" -d "$d")
  send "$(wid "$key" term1)" "cd 'sub dir'"
  wait_for "[ \"\$(cwd_of $key term1)\" = \"\$d/sub dir\" ]"
  "$CT" save; kill_server
  "$CT" -d "$d" >/dev/null
  assert_eq "$(cwd_of "$key" term1)" "$d/sub dir" cwd
  assert_eq "$(cat "$CT_STATE_DIR/$key/dir")" "$d" "saved dir"
}

test_relative_dir_argument() {
  mkdir -p "$W/rel"
  local k1 k2; k1=$(cd "$W" && "$CT" -d rel); k2=$("$CT" -d "$W/rel")
  assert_eq "$k1" "$k2" key
}

# --- bad or odd state ---------------------------------------------------------

test_corrupt_state_falls_back_to_template() {
  local key err; key=$("$CT" -d "$W"); kill_server
  printf 'garbage\n\x01\x02\n' > "$CT_STATE_DIR/$key/tabs.tsv"
  err=$("$CT" -d "$W" 2>&1 >/dev/null)
  assert_has "$err" "unreadable" warning
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 claude4" tabs
}

test_partially_corrupt_state_keeps_valid_rows() {
  local key err; key=$("$CT" -d "$W"); kill_server
  printf 'junk line\nabcdef12\tweird\t0\t0\tx\t/\n' >> "$CT_STATE_DIR/$key/tabs.tsv"
  err=$("$CT" -d "$W" 2>&1 >/dev/null)
  assert_eq "$err" "" warnings
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 claude4" tabs
}

test_missing_or_invalid_conversation_id_does_not_resume() {
  local key; key=$("$CT" -d "$W")
  start_claude "$key" claude1; start_claude "$key" claude2
  "$CT" save
  local f1 f2
  f1=$CT_STATE_DIR/$key/$(tab_of "$(wid "$key" claude1)").claude
  f2=$CT_STATE_DIR/$key/$(tab_of "$(wid "$key" claude2)").claude
  kill_server; : > "$STUB_LOG"
  rm -f "$f1"; printf 'x; rm -rf ~\n' > "$f2"
  "$CT" -d "$W" >/dev/null
  prompt "$(wid "$key" claude1)"; prompt "$(wid "$key" claude2)"
  assert_eq "$(wc -l < "$STUB_LOG")" 0 "no Claude launched"
  assert_has "$(screen "$(wid "$key" claude2)")" "open Claude here" hint
}

test_custom_template_and_bad_lines() {
  printf '# mine\na shell\nb bogus\n\nc claude\n' > "$CT_TEMPLATE"
  local key err; err=$("$CT" -d "$W" 2>&1 >/dev/null)
  key=$("$CT" -d "$W")
  assert_eq "$(wins "$key")" "a c" tabs
  assert_has "$err" "ignoring 'b bogus'" warning
}

test_empty_user_template_uses_shipped_one() {
  : > "$CT_TEMPLATE"
  local key; key=$("$CT" -d "$W")
  assert_eq "$(wins "$key")" "term1 term2 claude1 claude2 claude3 claude4" tabs
}

# --- entry points -------------------------------------------------------------

test_inside_tmux_switches_client() {
  mkdir -p "$W/a" "$W/b"
  local ka kb; ka=$("$CT" -d "$W/a")
  # Expected name computed, not created, so the pane's ct builds it itself.
  kb=b-$(printf %s "$W/b" | sha1sum | cut -c1-6)
  attach_client "$ka"
  send "$(wid "$ka" term1)" "$(printf %q "$CT") $(printf %q "$W/b")"
  wait_for "[ \"\$(tmux list-clients -F '#{session_name}')\" = '$kb' ]"
  assert_eq "$(tmux list-windows -t "=$kb" | wc -l)" 6 "new workspace built"
}

# Regression: `new-session -e` leaked the first tab's id/resume into the
# session environment, so every hand-opened tab inherited them.
test_hand_opened_tab_never_inherits_first_tabs_resume() {
  local key; key=$("$CT" -d "$W")
  start_claude "$key" term1
  "$CT" save; kill_server; : > "$STUB_LOG"
  "$CT" -d "$W" >/dev/null
  wait_for "[ \$(grep -c -- --resume '$STUB_LOG') -eq 1 ]"
  tmux new-window -t "=$key:" -n extra
  prompt "$(wid "$key" extra)"
  assert_ne "$(tab_of "$(wid "$key" extra)")" "$(tab_of "$(wid "$key" term1)")" "extra tab id"
  assert_eq "$(grep -c -- --resume "$STUB_LOG")" 1 "resume ran once only"
  assert_eq "$(tmux show-environment -t "=$key" 2>/dev/null | grep -c '^CT_')" 0 "session env"
}

test_errors_are_reported() {
  local out
  out=$("$CT" -d "$W/nope" 2>&1) && bad "missing dir should fail"
  assert_has "$out" "not a directory" "missing dir"
  out=$("$CT" --bogus 2>&1) && bad "unknown option should fail"
  assert_has "$out" "unknown option" option
  out=$("$CT" -d "$W" "$W" 2>&1) && bad "two dirs should fail"
  assert_has "$out" "too many arguments" args
  return 0
}

test_help() {
  local out; out=$("$CT" --help)
  assert_has "$out" "ct reset [dir]" usage
}

# --- run ----------------------------------------------------------------------

for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do run_test "$t"; done
echo
if [ "$fail" = 0 ]; then echo "all $pass passed"; else echo "$fail failed: ${failed_names[*]}"; exit 1; fi
