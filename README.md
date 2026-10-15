# ct: a persistent tmux workspace per folder

Go to a folder, type `ct`, and get that folder's tmux tabs:

- **First time in a folder:** 2 terminal tabs (`term1`, `term2`), then 4 Claude tabs (`claude1`–`claude4`).
  The Claude tabs are empty shells showing *"type `claude` to open Claude here"*.
- **Seen before:** the same tabs as last time, with the same order, names, directories and active tab.
  **Each tab that had Claude open resumes its own conversation**, even after WSL shut down or Windows rebooted.

Works from a WSL shell, from PowerShell/cmd (`ct`), and from Explorer (right-click → *Show more options* → **Open ct here**,
which opens Windows Terminal + PowerShell).

## Install / uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1              # install or update
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall   # remove (keeps saved tabs + template)
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall -Purge   # remove everything
```

Restart already-running Claude sessions after installing so they pick up the hook.

What gets installed (all of it is removed by `-Uninstall`):

| Where | What |
|---|---|
| WSL `~/.local/bin/ct`, `~/.local/share/ct/` | the tool |
| WSL `~/.config/ct/template` | your editable default tab suite (never overwritten on update) |
| WSL `~/.local/state/ct/` | saved tabs and conversation ids |
| `%USERPROFILE%\.local\bin\ct.cmd` | `ct` for PowerShell / cmd |
| `%USERPROFILE%\.claude\hooks\ct-tab-hook.js` + one `SessionStart` entry in `settings.json` | records which conversation each tab holds (backup: `settings.json.ct-backup`) |
| `HKCU\Software\Classes\Directory\{shell,Background\shell}\ct` | the Explorer menu entry |

## Commands

```
ct [dir]        open dir's workspace (default: current folder); accepts C:\ paths
ct -d [dir]     create/restore it but don't attach (prints the session name)
ct ls           list known workspaces (live or saved)
ct reset [dir]  close dir's workspace and forget its saved tabs
```

Inside a workspace, tmux works as usual. Tabs you add (`prefix c`) are tracked too. Typing `exit` in the **last** tab
ends the workspace, so the next `ct` starts fresh from the template. Closing the terminal window, or WSL shutting down,
keeps it.

To change the default tabs, edit `~/.config/ct/template` (one `name kind` per line, kind = `shell` or `claude`).

## How it works

- **One tmux session per folder**, named `<folder>-<6 hex of path hash>` (e.g. `misc-1a2b3c`). `C:\Foo`, `/mnt/c/Foo`
  and `/mnt/c/foo` are the same folder.
- **Snapshots** go to `~/.local/state/ct/<session>/tabs.tsv`, written atomically. They're taken when a terminal closes or
  detaches, when tabs are added, closed or renamed, and every 60 s by a background saver.
- **Per-tab Claude conversations:** every tab gets a `CT_TAB_FILE`, which reaches Windows `claude.exe` via
  `WSLENV=CT_TAB_FILE/p`. The Claude `SessionStart` hook writes the current conversation id into it, covering startup,
  `/clear` and `/resume`. On restore, a tab where Claude was running reopens it with `claude --resume <id>`. Outside ct
  tabs the hook does nothing.
- ct sessions get a compact status bar (folder name, then tabs) so all six tabs fit. Other tmux sessions are untouched,
  and no `~/.tmux.conf` is needed.

## Known limits

- A new folder shows Claude's one-time *"trust this folder?"* prompt the first time you run `claude` there. Until you
  answer it, Claude runs no hooks, so that tab has nothing to resume yet.
- A tab where Claude was opened but never sent a message can't be resumed. Claude prints *"No conversation found"* and
  the tab falls back to the hint.
- Only one Claude per tab is tracked. If two splits in the same tab both run Claude, the last one to start wins.
- Folders on the WSL filesystem (`/home/...`) work for shell tabs. Windows `claude.exe` sees them as `\\wsl.localhost`
  paths, so Claude tabs there are best-effort.

## Tests

```bash
bash tests/test_ct.sh            # inside WSL: 33 integration tests (isolated tmux server + stub claude)
node tests/test_hook.js          # Claude hook
node tests/test_settings_hook.js # settings.json editor
```
