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

### Full Integration (Recommended)

Installs the bar panel, dictation adapters, Omarchy menu entry, and activates Hex as your default dictation backend:

```bash
git clone https://github.com/Apagafuegos/hex-in-omarchy.git
cd hex-in-omarchy
./scripts/install.sh
```

Options:
- `./scripts/install.sh --plugin-only` — install only the Quickshell bar widget (`~/.config/omarchy/plugins/hex.panel`)
- `./scripts/install.sh --no-activate` — install all files without switching your active dictation backend yet

### Plugin Only via `omarchy plugin add`

Because `manifest.json` lives at the repository root, you can also install the bar widget directly with Omarchy's plugin manager:

```bash
omarchy plugin add https://github.com/Apagafuegos/hex-in-omarchy.git --enable
```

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
```

## Uninstall

```bash
./scripts/uninstall.sh
# Or also switch back to Superwhisper:
./scripts/uninstall.sh --restore-superwhisper
```

## License

MIT
