# hex-in-omarchy

Native [Omarchy](https://omarchy.org/) desktop integration for [Hex](https://hex.kitlangton.com/) — the same bar widget, popup controls, menu selection, and Hyprland dictation shortcuts that Omarchy ships for Superwhisper, built for local, unlimited dictation with Hex.

## Features

- **Omarchy Bar Widget (`hex.panel`)**: Native Quickshell widget using `qs.Commons` and `qs.Ui`, following your active Omarchy theme, font, animations, and language (`en` and `es` built in).
- **Live Status Icon**: Crisp vector rendering of Hex's nested-hexagon mark in the bar — dims when off, pulses urgent while recording, pulses accent while transcribing/processing.
- **Interactive Popup Panel**:
  - **On/Off Switch**: Starts and stops `hex.service` for the current session without bouncing on stale polls.
  - **Model Switcher**: Switch between installed local models (e.g. Cohere Transcribe, Parakeet) plus quick access to Hex's model manager.
  - **Language Switcher**: Automatically lists every language supported by the active model.
  - **Style Switcher**: Automatically appears when Hex's `dictation-style` Labs feature is enabled (`Polished`, `Casual`, `Notes`, `Verbatim`).
  - **Microphone & Audio Behavior**: Pick system default or any detected input device, and choose audio behavior during dictation (`Do nothing`, `Duck volume`, `Pause media`, `Mute`).
  - **Last Dictation Card**: Preview the latest transcript with word count, duration, and relative time. Click or press `C` to copy, or `P` to paste last dictation.
  - **Quick Actions**: Start/stop dictation (`D` or middle-click the bar icon), open History, Modes, or Settings (right-click the bar icon).
  - **Full Keyboard Navigation**: Arrows / `j`/`k`, `Enter`, `Right` to open subpages, `Left`/`Esc` to go back or close, `Tab` to switch neighboring Omarchy bar panels.
- **Native Omarchy Dictation Backend**:
  - Installs `omarchy-dictation-hex` and `omarchy-install-dictation-hex` into `~/.local/bin/` (never touches `/usr/share/omarchy/`).
  - Hooks directly into Omarchy's default Hyprland bindings: **`Alt + Space`** (toggle) and **hold `Right Alt`** (push-to-talk).
  - Adds **Hex** under **Omarchy Menu → Setup → Defaults → Dictation** via `~/.config/omarchy/extensions/omarchy-menu.jsonc`.
  - Automatically hides Hex's duplicate system tray icon in `omarchy.tray` while `hex.panel` is active.

## Requirements

- [Omarchy](https://omarchy.org/) with `omarchy-shell` (Quickshell)
- [Hex](https://hex.kitlangton.com/) installed (`hex` on `PATH` or `~/.local/bin/hex`)
- `python3` and `wl-copy`

## Installation

Install and enable the bar widget with Omarchy's plugin manager:

```bash
omarchy plugin add https://github.com/Apagafuegos/hex-in-omarchy.git --enable
```

### Optional: Omarchy dictation integration

To also use Hex for Omarchy's dictation shortcuts and menu, run the bundled installer from the installed plugin. It adds the dictation adapters, the Omarchy menu entry, and makes Hex your default dictation backend:

```bash
~/.config/omarchy/plugins/hex.panel/scripts/install.sh
```

Options:
- `--no-activate` — install all files without switching your active dictation backend yet
- `--plugin-only` — when run from a separate checkout, install only the bar widget (`~/.config/omarchy/plugins/hex.panel`)

Switching to Hex stops any Superwhisper recording but leaves Superwhisper installed, so switching back stays instant. To remove it entirely, run `omarchy-remove-dictation-superwhisper`.

## IPC & Shortcuts

Drive the panel from scripts or custom Hyprland bindings:

```bash
omarchy-shell hex toggle       # Open or close the popup panel
omarchy-shell hex page model   # Open directly to the model picker
omarchy-shell hex page language
omarchy-shell hex dictate      # Toggle dictation
omarchy-shell hex pasteLast    # Paste the last dictation
omarchy-shell hex refresh      # Refresh live state
```

## Testing

```bash
omarchy plugin validate .
python3 tests/status_contract.py
python3 tests/qml_logic.py
python3 tests/installer_atomic.py
```

## Uninstall

If you only installed the bar widget:

```bash
omarchy plugin remove hex.panel
```

If you also ran the dictation integration installer, run its uninstaller instead. It first validates `shell.json` and the menu extension (changing nothing if either is invalid), then discards any active Hex dictation, stops Hex being Omarchy's default dictation backend, and puts Hex's Launch at Login setting back to what it was before the integration turned it on. If any of those steps fails it stops with nothing removed, and re-running it picks up where it left off. Only after that does it update the config files and remove the widget, the dictation adapters, and the menu entry. Config files are always rebuilt from their current contents and replaced only if nobody edited them in the meantime:

- **Symlinks are followed.** If `shell.json` or the menu extension is a link into your dotfiles, the real file is updated and the link stays a link.
- **Replacements and backups stay strictly private.** Each replacement is staged inside a private `0700` (no access/default ACL) staging directory as an owner-only (`<= 0600`, no group/other/ACL) file. Because a concurrent permission restriction cannot be distinguished atomically across a separate post-swap ACL restoration, neither the replacement nor any visible backup ever restores or retains broader group, other, or ACL access — regular-file backups are copied into fresh private (`<= 0600`, no ACL) inodes without mutating the displaced inode or any other hard links to it, and non-regular displaced entries (such as symlinks) are handled without following them.
- **No save is lost and failures recover the prior live revision.** Before touching the live file it is pre-checked; then `SIGINT`/`SIGTERM`/`SIGHUP` are deferred across the atomic swap (`renameat2` `RENAME_EXCHANGE`), post-swap verification (inode, bytes, link count, owner, group, mode and ACL), recovery, and cleanup. If verification fails, raises an error, or is interrupted by a signal, the prior live revision is swapped straight back into place (never demoted to a backup while leaving an uncommitted revision live), and any still-newer save that landed meanwhile stays live. Once committed, the original (and any superseded regular-file save) is copied into a fresh private `<name>.bak.<timestamp>`. A kernel write lease proves no other process still has the displaced inode open before it is unlinked; if a writer may still hold it open, the inode itself is preserved untouched in a private `.<name>.recovery.<timestamp>` directory, so its later saves remain recoverable instead of being lost. A first-time creation is likewise tracked as soon as its link becomes live and is withdrawn again if the parent-directory sync or pre-commit check fails.
- **The check runs first.** A config that can't be replaced safely (a hard-linked file, or a filesystem without atomic exchange) is reported before anything is changed. This also applies to `install.sh` and `omarchy-install-dictation-hex`.


```bash
~/.config/omarchy/plugins/hex.panel/scripts/uninstall.sh
# Or also switch back to Superwhisper:
~/.config/omarchy/plugins/hex.panel/scripts/uninstall.sh --restore-superwhisper
```

## License

MIT
