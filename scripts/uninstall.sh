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
  python3 - "$SHELL_JSON" "$RESTORE_SUPERWHISPER" <<'PY'
import json
import os
import shutil
import stat
import sys
import tempfile
import time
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

rendered = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
validated = json.loads(rendered)
if not isinstance(validated, dict):
    raise SystemExit("Staged shell.json failed validation")

if rendered == raw:
    sys.exit(0)

shutil.copy2(path, path.with_name(f"{path.name}.bak.{int(time.time())}"))

mode = stat.S_IMODE(path.stat().st_mode)
tmp_path = None
try:
    with tempfile.NamedTemporaryFile(
        mode="w",
        encoding="utf-8",
        dir=path.parent,
        prefix=f".{path.name}.",
        suffix=".tmp",
        delete=False,
    ) as tmp:
        tmp_path = Path(tmp.name)
        tmp.write(rendered)
        tmp.flush()
        os.fsync(tmp.fileno())
    os.chmod(tmp_path, mode)
    os.replace(tmp_path, path)
    tmp_path = None
finally:
    if tmp_path is not None and tmp_path.exists():
        tmp_path.unlink(missing_ok=True)
PY
fi

if [[ -f $MENU_EXT ]] && grep -q '"setup.default.dictation.hex"' "$MENU_EXT"; then
  python3 - "$MENU_EXT" <<'PY'
import json
import os
import re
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

validated = json.loads(strip_jsonc(text))
if not isinstance(validated, dict) or "setup.default.dictation.hex" in validated:
    raise SystemExit("Staged menu extension failed validation after removal")

shutil.copy2(path, path.with_name(f"{path.name}.bak.{int(time.time())}"))

mode = stat.S_IMODE(path.stat().st_mode)
tmp_path = None
try:
    with tempfile.NamedTemporaryFile(
        mode="w",
        encoding="utf-8",
        dir=path.parent,
        prefix=f".{path.name}.",
        suffix=".tmp",
        delete=False,
    ) as tmp:
        tmp_path = Path(tmp.name)
        tmp.write(text)
        tmp.flush()
        os.fsync(tmp.fileno())
    os.chmod(tmp_path, mode)
    os.replace(tmp_path, path)
    tmp_path = None
finally:
    if tmp_path is not None and tmp_path.exists():
        tmp_path.unlink(missing_ok=True)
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
