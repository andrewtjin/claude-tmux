# rcfile for every ct tab shell (started by `ct _shell` as `bash --rcfile`).
# Keeps the user's normal shell setup, then adds the ct-specific bits.

[ -f ~/.bashrc ] && . ~/.bashrc

# Claude Code is the Windows build, reached through WSL interop, so `claude`
# would otherwise be "command not found". CT_CLAUDE lets tests swap in a stub.
claude() { command "${CT_CLAUDE:-claude.exe}" "$@"; }

# Shown in Claude slots that aren't running Claude.
__ct_hint() {
  printf '\n  \033[1m> Claude tab\033[0m: type \033[36mclaude\033[0m to open Claude here.\n\n'
}

# Restored tab whose Claude was running at the last save: reopen that exact
# conversation. If it can't be resumed (deleted, or Claude exits with an
# error), fall back to the hint so the tab is still obviously a Claude slot.
if [ -n "${CT_RESUME:-}" ]; then
  __ct_id=$CT_RESUME
  unset CT_RESUME
  # Reopened the way it was started, so a cctl session stays under cctl.
  if [ "${CT_VIA:-}" = cctl ]; then
    cctl claude --resume "$__ct_id" || __ct_hint
  else
    claude --resume "$__ct_id" || __ct_hint
  fi
  unset __ct_id
elif [ "${CT_KIND:-}" = claude ]; then
  __ct_hint
fi
# Splits inside this tab must not re-run the resume or re-print the hint.
unset CT_KIND CT_VIA

# Tell ct when the user exits this shell (exit / Ctrl-D) so closing the last
# tab ends the workspace. A hangup (terminal closed, tmux server killed, WSL
# shutting down) must NOT count: that's exactly when the snapshot must survive.
__ct_hup=0
trap '__ct_hup=1; exit 129' HUP
trap '[ "$__ct_hup" = 1 ] || [ -z "${CT_BIN:-}" ] || [ -z "${TMUX_PANE:-}" ] || "$CT_BIN" _closed "$TMUX_PANE" >/dev/null 2>&1' EXIT
