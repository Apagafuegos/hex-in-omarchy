#!/usr/bin/env bash
# Install the Hex Omarchy bar panel, dictation backend adapters, and Omarchy menu entry.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
LOCAL_BIN="$HOME/.local/bin"
PLUGIN_DIR="$CONFIG_HOME/omarchy/plugins/hex.panel"
MENU_EXT="$CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc"

PLUGIN_ONLY=0
SKIP_ACTIVATE=0

for arg in "$@"; do
  case "$arg" in
    --plugin-only) PLUGIN_ONLY=1 ;;
    --no-activate) SKIP_ACTIVATE=1 ;;
    -h|--help)
      cat <<'USAGE'
Usage: ./scripts/install.sh [OPTIONS]

Installs the Hex bar widget (hex.panel), Omarchy dictation adapters
(omarchy-dictation-hex, omarchy-install-dictation-hex), and the
Setup > Defaults > Dictation > Hex menu entry.

Options:
  --plugin-only   Install only the Quickshell bar widget (~/.config/omarchy/plugins/hex.panel)
  --no-activate   Install files without switching the active dictation backend yet
  -h, --help      Show this help
USAGE
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [[ -d $PLUGIN_DIR && $(cd -- "$PLUGIN_DIR" && pwd -P) == "$(cd -- "$REPO_DIR" && pwd -P)" ]]; then
  # Running from the copy `omarchy plugin add` installed: the widget is already in place.
  echo "==> hex.panel already installed at $PLUGIN_DIR"
else
  echo "==> Installing hex.panel to $PLUGIN_DIR"
  mkdir -p "$PLUGIN_DIR/i18n"
  # Copy files (no symlinks) so `omarchy plugin validate` accepts the installed plugin.
  install -m 0644 "$REPO_DIR/manifest.json" "$PLUGIN_DIR/manifest.json"
  install -m 0644 "$REPO_DIR/LICENSE" "$PLUGIN_DIR/LICENSE"
  install -m 0644 "$REPO_DIR/README.md" "$PLUGIN_DIR/README.md"
  install -m 0644 "$REPO_DIR/Panel.qml" "$PLUGIN_DIR/Panel.qml"
  install -m 0644 "$REPO_DIR/Service.qml" "$PLUGIN_DIR/Service.qml"
  install -m 0644 "$REPO_DIR/HexGlyph.qml" "$PLUGIN_DIR/HexGlyph.qml"
  install -m 0644 "$REPO_DIR/Model.js" "$PLUGIN_DIR/Model.js"
  install -m 0755 "$REPO_DIR/status.py" "$PLUGIN_DIR/status.py"
  install -m 0644 "$REPO_DIR/i18n/en.json" "$PLUGIN_DIR/i18n/en.json"
  install -m 0644 "$REPO_DIR/i18n/es.json" "$PLUGIN_DIR/i18n/es.json"
fi

if command -v omarchy-plugin-validate >/dev/null 2>&1; then
  omarchy-plugin-validate "$PLUGIN_DIR"
  echo "    Validated hex.panel manifest and files."
fi

if (( PLUGIN_ONLY )); then
  if command -v omarchy-shell >/dev/null 2>&1; then
    omarchy-shell shell rescanPlugins >/dev/null 2>&1 || true
  fi
  echo "Done (plugin only). Enable it with: omarchy plugin enable hex.panel"
  exit 0
fi

echo "==> Installing Omarchy dictation adapters to $LOCAL_BIN"
mkdir -p "$LOCAL_BIN"
install -m 0755 "$REPO_DIR/bin/omarchy-dictation-hex" "$LOCAL_BIN/omarchy-dictation-hex"
install -m 0755 "$REPO_DIR/bin/omarchy-install-dictation-hex" "$LOCAL_BIN/omarchy-install-dictation-hex"

echo "==> Adding Hex to Omarchy menu (Setup > Defaults > Dictation > Hex)"
mkdir -p "$(dirname "$MENU_EXT")"
if [[ ! -f $MENU_EXT ]]; then
  printf '{\n}\n' > "$MENU_EXT"
else
  cp "$MENU_EXT" "$MENU_EXT.bak.$(date +%s)"
fi

python3 - "$MENU_EXT" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

if '"setup.default.dictation.hex"' in text:
    sys.exit(0)

entry = (
    '  "setup.default.dictation.hex": {'
    '"icon":"",'
    '"label":"Hex",'
    '"checked":"[[ \\"$(omarchy-default-dictation)\\" == \\"hex\\" ]]",'
    '"action":"omarchy-default-dictation hex"'
    '}'
)

idx = text.rfind("}")
if idx == -1:
    path.write_text("{\n" + entry + "\n}\n", encoding="utf-8")
    sys.exit(0)

before = text[:idx].rstrip()
after = text[idx:]

# Strip single-line comments to determine if there is already a key before '}'.
uncommented = "\n".join(
    line for line in before.splitlines() if not re.match(r"^\s*//", line)
).strip()
has_existing_entries = len(uncommented) > 1  # more than just '{'

sep = ",\n" if (has_existing_entries and not before.endswith(",")) else "\n"
new_text = before + sep + entry + "\n" + after
path.write_text(new_text, encoding="utf-8")
PY

if (( ! SKIP_ACTIVATE )); then
  echo "==> Activating Hex as the default Omarchy dictation backend"
  "$LOCAL_BIN/omarchy-install-dictation-hex"
fi

echo "Done! Hex is now integrated into Omarchy."
echo "  - Panel: click the Hex icon in the bar (or run 'omarchy-shell hex toggle')"
echo "  - Dictate: Alt + Space (toggle) or hold Right Alt (push-to-talk)"
echo "  - Switch anytime: Omarchy Menu > Setup > Defaults > Dictation > Hex"
