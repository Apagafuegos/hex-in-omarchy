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

python3 - "$MENU_EXT" <<'PY'
import json
import os
import shutil
import stat
import sys
import tempfile
import time
from pathlib import Path

path = Path(sys.argv[1])


def strip_jsonc(src: str) -> str:
    out = []
    i = 0
    n = len(src)
    in_str = False
    escaped = False
    while i < n:
        ch = src[i]
        if in_str:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
        elif ch == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
        elif ch == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                i += 1
            if i + 1 >= n:
                raise ValueError("unterminated block comment in JSONC")
            i += 2
        else:
            out.append(ch)
            i += 1
    no_comments = "".join(out)
    # Remove trailing commas before } or ] outside strings.
    cleaned = []
    in_str = False
    escaped = False
    m = len(no_comments)
    i = 0
    while i < m:
        ch = no_comments[i]
        if in_str:
            cleaned.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            cleaned.append(ch)
            i += 1
        elif ch == ",":
            j = i + 1
            while j < m and no_comments[j] in " \t\r\n":
                j += 1
            if j < m and no_comments[j] in "}]":
                i += 1
                continue
            cleaned.append(ch)
            i += 1
        else:
            cleaned.append(ch)
            i += 1
    return "".join(cleaned)


def parse_jsonc(src: str) -> dict:
    parsed = json.loads(strip_jsonc(src))
    if not isinstance(parsed, dict):
        raise ValueError("JSONC root must be an object")
    return parsed


def last_code_index(src: str) -> int:
    """Return index of the last non-whitespace, non-comment character in src."""
    last = -1
    i = 0
    n = len(src)
    in_str = False
    escaped = False
    while i < n:
        ch = src[i]
        if in_str:
            last = i
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            last = i
            i += 1
        elif ch == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
        elif ch == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                i += 1
            i += 2
        elif ch in " \t\r\n":
            i += 1
        else:
            last = i
            i += 1
    return last


def atomic_write(target: Path, content: str) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    mode = stat.S_IMODE(target.stat().st_mode) if target.exists() else 0o644
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=target.parent,
            prefix=f".{target.name}.",
            suffix=".tmp",
            delete=False,
        ) as tmp:
            tmp_path = Path(tmp.name)
            tmp.write(content)
            tmp.flush()
            os.fsync(tmp.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, target)
        tmp_path = None
    finally:
        if tmp_path is not None and tmp_path.exists():
            tmp_path.unlink(missing_ok=True)


existed = path.exists()
text = path.read_text(encoding="utf-8") if existed else "{\n}\n"

try:
    existing = parse_jsonc(text)
except Exception as exc:
    raise SystemExit(f"Refusing to modify invalid menu extension {path}: {exc}")

if "setup.default.dictation.hex" in existing:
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
    raise SystemExit(f"Refusing to modify {path}: missing closing brace")

before = text[:idx]
after = text[idx:]

if existing:
    last_idx = last_code_index(before)
    if last_idx >= 0 and before[last_idx] not in (",", "{"):
        before = before[: last_idx + 1] + "," + before[last_idx + 1 :]

before_stripped = before.rstrip()
new_text = before_stripped + "\n" + entry + "\n" + after
if not new_text.endswith("\n"):
    new_text += "\n"

# Validate the staged replacement before touching the live file.
validated = parse_jsonc(new_text)
if not isinstance(validated.get("setup.default.dictation.hex"), dict):
    raise SystemExit("Staged menu extension failed validation")

if existed:
    shutil.copy2(path, path.with_name(f"{path.name}.bak.{int(time.time())}"))

atomic_write(path, new_text)
PY

if (( ! SKIP_ACTIVATE )); then
  echo "==> Activating Hex as the default Omarchy dictation backend"
  "$LOCAL_BIN/omarchy-install-dictation-hex"
fi

echo "Done! Hex is now integrated into Omarchy."
echo "  - Panel: click the Hex icon in the bar (or run 'omarchy-shell hex toggle')"
echo "  - Dictate: Alt + Space (toggle) or hold Right Alt (push-to-talk)"
echo "  - Switch anytime: Omarchy Menu > Setup > Defaults > Dictation > Hex"
