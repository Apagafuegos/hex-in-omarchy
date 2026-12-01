#!/usr/bin/env bash
# Uninstall the Hex Omarchy bar panel, dictation adapters, and menu entry.
set -euo pipefail

CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
LOCAL_BIN="$HOME/.local/bin"
PLUGIN_DIR="$CONFIG_HOME/omarchy/plugins/hex.panel"
SHELL_JSON="$CONFIG_HOME/omarchy/shell.json"
MENU_EXT="$CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc"

RESTORE_SUPERWHISPER=0
for arg in "$@"; do
  case "$arg" in
    --restore-superwhisper) RESTORE_SUPERWHISPER=1 ;;
    -h|--help)
      cat <<'USAGE'
Usage: ./scripts/uninstall.sh [OPTIONS]

Removes the Hex Omarchy bar panel, dictation adapters, and menu entry.

Options:
  --restore-superwhisper  Switch Omarchy's default dictation backend back to Superwhisper
  -h, --help              Show this help
USAGE
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "==> Removing $PLUGIN_DIR"
rm -rf "$PLUGIN_DIR"

echo "==> Removing dictation adapters from $LOCAL_BIN"
rm -f "$LOCAL_BIN/omarchy-dictation-hex" "$LOCAL_BIN/omarchy-install-dictation-hex"

if [[ -f $SHELL_JSON ]]; then
  cp "$SHELL_JSON" "$SHELL_JSON.bak.$(date +%s)"
  python3 - "$SHELL_JSON" "$RESTORE_SUPERWHISPER" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
restore = sys.argv[2] == "1"
data = json.loads(path.read_text(encoding="utf-8"))
layout = data.get("bar", {}).get("layout", {})
sections = ("left", "centerBegin", "center", "centerEnd", "right", "tray")

def entry_id(item):
    if isinstance(item, str):
        return item
    if isinstance(item, dict):
        return str(item.get("id") or "")
    return ""

for sec in sections:
    entries = layout.get(sec)
    if not isinstance(entries, list):
        continue
    new_entries = []
    for item in entries:
        if entry_id(item) == "hex.panel":
            if restore:
                new_entries.append({"id": "superwhisper.panel"})
            continue
        if entry_id(item) == "omarchy.tray" and isinstance(item, dict) and isinstance(item.get("hidden"), list):
            item["hidden"] = [x for x in item["hidden"] if x != "hex"]
        new_entries.append(item)
    layout[sec] = new_entries

path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
PY
fi

if [[ -f $MENU_EXT ]] && grep -q '"setup.default.dictation.hex"' "$MENU_EXT"; then
  cp "$MENU_EXT" "$MENU_EXT.bak.$(date +%s)"
  python3 - "$MENU_EXT" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
filtered = [line for line in lines if '"setup.default.dictation.hex"' not in line]
text = "".join(filtered)
# Remove trailing comma before closing brace if we dropped the last entry.
text = re.sub(r",(\s*\n\s*\})", r"\1", text)
path.write_text(text, encoding="utf-8")
PY
fi

if (( RESTORE_SUPERWHISPER )) && command -v omarchy-install-dictation-superwhisper >/dev/null 2>&1; then
  omarchy-install-dictation-superwhisper --background || true
fi

if command -v omarchy-shell >/dev/null 2>&1; then
  omarchy-shell shell rescanPlugins >/dev/null 2>&1 || true
fi
if command -v hyprctl >/dev/null 2>&1; then
  hyprctl reload >/dev/null 2>&1 || true
fi

echo "Done! Hex Omarchy integration removed."
