#!/usr/bin/env bash
# Uninstall the Hex Omarchy bar panel, dictation adapters, and menu entry.
#
# Order matters so a failure never leaves Omarchy pointing at missing files:
#   1. Stage and validate every config replacement (nothing is changed yet).
#   2. Hand dictation off from Hex while its adapters still exist: discard any
#      active Hex capture, switch or clear the default backend, and restore
#      Hex's Launch at Login setting.
#   3. Atomically publish the staged config files.
#   4. Only then remove the plugin and the adapters.
set -euo pipefail

CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
LOCAL_BIN="$HOME/.local/bin"
PLUGIN_DIR="$CONFIG_HOME/omarchy/plugins/hex.panel"
SHELL_JSON="$CONFIG_HOME/omarchy/shell.json"
MENU_EXT="$CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc"
DICTATION_DEFAULT="$CONFIG_HOME/omarchy/defaults/dictation"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/hex-omarchy"

RESTORE_SUPERWHISPER=0
for arg in "$@"; do
  case "$arg" in
    --restore-superwhisper) RESTORE_SUPERWHISPER=1 ;;
    -h|--help)
      cat <<'USAGE'
Usage: ./scripts/uninstall.sh [OPTIONS]

Removes the Hex Omarchy bar panel, dictation adapters, and menu entry.
Hex stops being Omarchy's dictation backend and its Launch at Login setting
is restored to what it was before the integration enabled it.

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

STAGED_FILES=()
cleanup_staged() {
  local f
  for f in "${STAGED_FILES[@]}"; do
    [[ -n $f ]] && rm -f -- "$f"
  done
}
trap cleanup_staged EXIT

# ---------------------------------------------------------------------------
# 1. Stage and validate. Each helper prints the staged temp file path, or
#    nothing when the file needs no change, and exits non-zero on invalid input.
# ---------------------------------------------------------------------------

stage_shell_json() {
  python3 - "$SHELL_JSON" "$RESTORE_SUPERWHISPER" <<'PY'
import json
import os
import stat
import sys
import tempfile
from pathlib import Path

path = Path(sys.argv[1])
restore = sys.argv[2] == "1"
raw = path.read_text(encoding="utf-8")
try:
    data = json.loads(raw)
except Exception as exc:
    raise SystemExit(f"Refusing to modify invalid shell config {path}: {exc}")

if not isinstance(data, dict):
    raise SystemExit(f"Refusing to modify {path}: root must be a JSON object")

bar = data.get("bar", {})
layout = bar.get("layout", {}) if isinstance(bar, dict) else {}
if not isinstance(layout, dict):
    raise SystemExit(f"Refusing to modify {path}: 'bar.layout' must be a JSON object")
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

rendered = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
validated = json.loads(rendered)
if not isinstance(validated, dict):
    raise SystemExit("Staged shell.json failed validation")

if rendered == raw:
    sys.exit(0)

mode = stat.S_IMODE(path.stat().st_mode)
with tempfile.NamedTemporaryFile(
    mode="w", encoding="utf-8", dir=path.parent,
    prefix=f".{path.name}.", suffix=".tmp", delete=False,
) as tmp:
    tmp.write(rendered)
    tmp.flush()
    os.fsync(tmp.fileno())
os.chmod(tmp.name, mode)
print(tmp.name)
PY
}

stage_menu_ext() {
  python3 - "$MENU_EXT" <<'PY'
import json
import os
import re
import stat
import sys
import tempfile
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


raw = path.read_text(encoding="utf-8")
try:
    existing = json.loads(strip_jsonc(raw))
except Exception as exc:
    raise SystemExit(f"Refusing to modify invalid menu extension {path}: {exc}")

if not isinstance(existing, dict) or "setup.default.dictation.hex" not in existing:
    sys.exit(0)

lines = raw.splitlines(keepends=True)
filtered = [line for line in lines if '"setup.default.dictation.hex"' not in line]
text = "".join(filtered)
# Remove trailing comma before closing brace if we dropped the last entry.
text = re.sub(r",(\s*\n\s*\})", r"\1", text)

try:
    validated = json.loads(strip_jsonc(text))
except Exception as exc:
    raise SystemExit(f"Staged menu extension failed validation after removal: {exc}")
if not isinstance(validated, dict) or "setup.default.dictation.hex" in validated:
    raise SystemExit("Staged menu extension failed validation after removal")

mode = stat.S_IMODE(path.stat().st_mode)
with tempfile.NamedTemporaryFile(
    mode="w", encoding="utf-8", dir=path.parent,
    prefix=f".{path.name}.", suffix=".tmp", delete=False,
) as tmp:
    tmp.write(text)
    tmp.flush()
    os.fsync(tmp.fileno())
os.chmod(tmp.name, mode)
print(tmp.name)
PY
}

echo "==> Validating Omarchy configuration"
staged_shell=""
if [[ -f $SHELL_JSON ]]; then
  staged_shell=$(stage_shell_json)
  STAGED_FILES+=("$staged_shell")
fi

staged_menu=""
if [[ -f $MENU_EXT ]] && grep -q '"setup.default.dictation.hex"' "$MENU_EXT"; then
  staged_menu=$(stage_menu_ext)
  STAGED_FILES+=("$staged_menu")
fi

if (( RESTORE_SUPERWHISPER )) && ! command -v omarchy-install-dictation-superwhisper >/dev/null 2>&1; then
  echo "Cannot restore Superwhisper: omarchy-install-dictation-superwhisper is not available. Nothing was changed." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 2. Hand dictation off from Hex while the adapters are still installed.
# ---------------------------------------------------------------------------

hex_bin=""
if command -v hex >/dev/null 2>&1; then
  hex_bin=$(command -v hex)
elif [[ -x "$HOME/.local/bin/hex" ]]; then
  hex_bin="$HOME/.local/bin/hex"
fi

if [[ -n $hex_bin ]]; then
  echo "==> Discarding any active Hex dictation"
  # Exit 3 means Hex is not running, so there is nothing to discard.
  "$hex_bin" dictation cancel >/dev/null 2>&1 || true
fi

current_backend=""
if [[ -s $DICTATION_DEFAULT ]]; then
  read -r current_backend < "$DICTATION_DEFAULT" || true
fi

if (( RESTORE_SUPERWHISPER )); then
  echo "==> Switching Omarchy's dictation backend to Superwhisper"
  if ! omarchy-install-dictation-superwhisper --background; then
    echo "Could not switch dictation to Superwhisper; Hex integration left installed. Nothing else was changed." >&2
    exit 1
  fi
elif [[ $current_backend == "hex" ]]; then
  echo "==> Clearing Hex as Omarchy's default dictation backend"
  mkdir -p "${DICTATION_DEFAULT%/*}"
  exec 9> "$DICTATION_DEFAULT.lock"
  if ! flock -w 5 9; then
    echo "Dictation is busy; try again. Nothing was changed." >&2
    exit 1
  fi
  # Re-check under the lock in case another backend was selected meanwhile.
  locked_backend=""
  [[ -s $DICTATION_DEFAULT ]] && read -r locked_backend < "$DICTATION_DEFAULT" || true
  if [[ $locked_backend == "hex" ]]; then
    rm -f -- "$DICTATION_DEFAULT"
  fi
  exec 9>&-
fi

if [[ -n $hex_bin ]]; then
  login_before="off"
  if [[ -s $STATE_DIR/launch-at-login.before ]]; then
    read -r login_before < "$STATE_DIR/launch-at-login.before" || true
  fi
  [[ $login_before == "on" ]] || login_before="off"
  echo "==> Restoring Hex Launch at Login ($login_before)"
  if ! "$hex_bin" launch-at-login "$login_before" >/dev/null 2>&1; then
    echo "    Warning: could not set Hex Launch at Login to $login_before; run 'hex launch-at-login $login_before'." >&2
  fi
fi
rm -rf -- "$STATE_DIR"

# ---------------------------------------------------------------------------
# 3. Publish the staged config files atomically (with timestamped backups).
# ---------------------------------------------------------------------------

publish_args=()
[[ -n $staged_shell ]] && publish_args+=("$staged_shell" "$SHELL_JSON")
[[ -n $staged_menu ]] && publish_args+=("$staged_menu" "$MENU_EXT")

if (( ${#publish_args[@]} )); then
  echo "==> Updating Omarchy configuration"
  python3 - "${publish_args[@]}" <<'PY'
import os
import shutil
import sys
import time
from pathlib import Path

args = sys.argv[1:]
stamp = int(time.time())
for staged, target in zip(args[0::2], args[1::2]):
    target = Path(target)
    shutil.copy2(target, target.with_name(f"{target.name}.bak.{stamp}"))
    os.replace(staged, target)
    dir_fd = os.open(target.parent, os.O_RDONLY)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)
PY
fi

# ---------------------------------------------------------------------------
# 4. Nothing references Hex any more: remove the plugin and adapters.
# ---------------------------------------------------------------------------

echo "==> Removing dictation adapters from $LOCAL_BIN"
rm -f "$LOCAL_BIN/omarchy-dictation-hex" "$LOCAL_BIN/omarchy-install-dictation-hex"

echo "==> Removing $PLUGIN_DIR"
rm -rf "$PLUGIN_DIR"

if command -v omarchy-shell >/dev/null 2>&1; then
  omarchy-shell shell rescanPlugins >/dev/null 2>&1 || true
fi
if command -v hyprctl >/dev/null 2>&1; then
  hyprctl reload >/dev/null 2>&1 || true
fi

echo "Done! Hex Omarchy integration removed."
