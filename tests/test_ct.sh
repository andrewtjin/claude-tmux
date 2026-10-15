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
}

teardown() {
  local saver
  saver=$(tmux show -gqv @ct_saver 2>/dev/null)
  tmux kill-server 2>/dev/null
  [ -n "$saver" ] && kill "$saver" 2>/dev/null
  pkill -f "script -qfc tmux attach" 2>/dev/null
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
  send "$w" claude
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
  # Widest default suite: left + "0:term1* 1:term2 ... 5:claude4" must fit in 80.
  local left tabs
  left=$(tmux display -p -t "=$key:" '#{T:status-left}' | sed 's/#\[[^]]*\]//g')
  tabs=$(tmux list-windows -t "=$key" -F '#I:#W#F' | paste -sd' ')
  [ $(( ${#left} + ${#tabs} )) -le 80 ] || bad "status too wide: ${#left}+${#tabs} > 80"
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
  pkill -HUP -f "script -qfc tmux attach"     # terminal window closed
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
