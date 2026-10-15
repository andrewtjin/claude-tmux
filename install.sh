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
    install -Dm644 -t "$share" "$here/share/ct/tab.bashrc" "$here/share/ct/template"
    # Never overwrite the user's edited template on update.
    [ -f "$conf/template" ] || install -Dm644 "$here/share/ct/template" "$conf/template"
    command -v tmux >/dev/null || echo "warning: tmux not found (sudo apt install tmux)" >&2
    echo "ct installed: $bin/ct (tab template: $conf/template)"
    ;;
  "--uninstall "|"--uninstall --purge")
    rm -f "$bin/ct"
    rm -rf "$share"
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
