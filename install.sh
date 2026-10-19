#!/usr/bin/env bash
# Install ct into the current WSL user's home. Run inside WSL (install.ps1
# calls it for you):
#   ./install.sh                     install / update
#   ./install.sh --uninstall         remove ct, keep your template and saved tabs
#   ./install.sh --uninstall --purge also delete the template and saved tabs
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
bin=$HOME/.local/bin
share=$HOME/.local/share/ct
conf=${XDG_CONFIG_HOME:-$HOME/.config}/ct
state=${XDG_STATE_HOME:-$HOME/.local/state}/ct

case "${1:-} ${2:-}" in
  " ")
    install -Dm755 "$here/bin/ct" "$bin/ct"
    install -Dm644 -t "$share" "$here/share/ct/tab.bashrc" "$here/share/ct/template" \
      "$here/share/ct/keys.tmux.conf"
    # Never overwrite the user's edited template on update.
    [ -f "$conf/template" ] || install -Dm644 "$here/share/ct/template" "$conf/template"
    command -v tmux >/dev/null || echo "warning: tmux not found (sudo apt install tmux)" >&2
    # Apply new settings to workspaces that are open right now, in place:
    # nothing is restarted, and no tmux server is started if none runs.
    if command -v tmux >/dev/null; then
      "$bin/ct" _refresh || echo "warning: couldn't update open workspaces; reopen them with ct" >&2
    fi
    echo "ct installed: $bin/ct (tab template: $conf/template)"
    ;;
  "--uninstall "|"--uninstall --purge")
    rm -f "$bin/ct"
    rm -rf "$share"
    # Put a running server's PgUp and wheel back to tmux's defaults, but only
    # where ct's bindings are still in place. list-sessions first: querying
    # keys with no server running would leave a stale socket behind.
    if tmux list-sessions >/dev/null 2>&1; then
      ct_owns() { tmux list-keys -T root "$1" 2>/dev/null | grep -qF '@ct_key'; }
      # Keys tmux leaves unbound by default.
      for k in PPage WheelDownPane MouseDragEnd1Pane MouseDragEnd1Border MouseDragEnd1Status \
        MouseDragEnd1StatusLeft MouseDragEnd1StatusRight MouseDragEnd1StatusDefault; do
        if ct_owns "$k"; then tmux unbind -n "$k"; fi
      done
      if ct_owns WheelUpPane; then
        tmux bind -n WheelUpPane if -F '#{||:#{alternate_on},#{pane_in_mode},#{mouse_any_flag}}' \
          'send-keys -M' 'copy-mode -e'
      fi
    fi
    if [ "${2:-}" = --purge ]; then
      rm -rf "$conf" "$state"
      echo "ct removed, including template and saved tabs"
    else
      echo "ct removed (kept $conf and $state; --purge deletes them)"
    fi
    ;;
  *)
    echo "usage: install.sh [--uninstall [--purge]]" >&2
    exit 2
    ;;
esac
