#!/usr/bin/env bash
# Uninstall the Hex Omarchy bar panel, dictation adapters, and menu entry.
#
# Order matters so a failure never leaves Omarchy pointing at missing files:
#   1. Build and validate every config change (nothing is written yet).
#   2. Hand dictation off from Hex while its adapters still exist: discard any
#      active Hex capture, restore Hex's Launch at Login setting, then switch or
#      clear the default backend. Any failure stops here, adapters intact, and
#      re-running the uninstaller resumes safely.
#   3. Rebuild the config changes from the current files and publish them with
#      a compare-and-swap, keeping owner, group, mode and ACL.
#   4. Only then remove the plugin and the adapters.
set -euo pipefail

CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
LOCAL_BIN="$HOME/.local/bin"
PLUGIN_DIR="$CONFIG_HOME/omarchy/plugins/hex.panel"
SHELL_JSON="$CONFIG_HOME/omarchy/shell.json"
MENU_EXT="$CONFIG_HOME/omarchy/extensions/omarchy-menu.jsonc"
DICTATION_DEFAULT="$CONFIG_HOME/omarchy/defaults/dictation"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/hex-omarchy"
LOGIN_STATE="$STATE_DIR/launch-at-login.before"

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

config_tool() {
  python3 - "$1" "$SHELL_JSON" "$MENU_EXT" "$RESTORE_SUPERWHISPER" <<'PY'
import json
import os
import re
import stat
import sys
import tempfile
import time
from pathlib import Path

mode, shell_path, menu_path, restore = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4] == "1"

# >>> safe-publish (keep identical in scripts/install.sh, scripts/uninstall.sh, bin/omarchy-install-dictation-hex)
ACL_XATTR = "system.posix_acl_access"


class ConfigChanged(Exception):
    """The live file no longer matches the snapshot the replacement was built from."""


def read_config(path):
    """Return the file's exact text (no newline translation), or None if it does not exist."""
    try:
        return Path(path).read_bytes().decode("utf-8")
    except FileNotFoundError:
        return None


def _fsync_dir(directory):
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _copy_access(fd, src_path, src_stat):
    """Give a staged file the live file's owner, group, mode and access ACL.

    Staged files are created owner-only (0600). If owner, group or ACL cannot be
    reproduced exactly, access falls back to owner-only rather than widening.
    """
    if src_stat is None:
        umask = os.umask(0)
        os.umask(umask)
        os.fchmod(fd, 0o666 & ~umask)
        return
    mode = stat.S_IMODE(src_stat.st_mode)
    try:
        acl = os.getxattr(src_path, ACL_XATTR)
    except OSError:
        acl = None
    try:
        os.fchown(fd, src_stat.st_uid, src_stat.st_gid)
    except OSError:
        os.fchmod(fd, mode & 0o700)
        return
    os.fchmod(fd, mode)
    if acl is not None:
        try:
            os.setxattr(fd, ACL_XATTR, acl)
        except OSError:
            os.fchmod(fd, mode & 0o700)


def _stage(path, data, src_stat):
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view):]
        _copy_access(fd, path, src_stat)
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        os.unlink(tmp)
        raise
    os.close(fd)
    return tmp


def safe_publish(path, new_text, expected):
    """Atomically replace `path` with `new_text`, only if it still holds `expected`.

    `expected=None` means the file must not exist yet. Existing files get a
    timestamped backup with the same owner, group, mode and ACL.
    """
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    src_stat = path.stat() if expected is not None else None
    staged = []
    try:
        tmp = _stage(path, new_text.encode("utf-8"), src_stat)
        staged.append(tmp)
        backup = None
        if expected is not None:
            backup = _stage(path, expected.encode("utf-8"), src_stat)
            staged.append(backup)
        # Compare-and-swap: refuse to overwrite edits made since the snapshot.
        if read_config(path) != expected:
            raise ConfigChanged(str(path))
        if expected is None:
            os.link(tmp, path)  # fails if the file appeared meanwhile
        else:
            os.replace(backup, path.with_name(f"{path.name}.bak.{int(time.time())}"))
            os.replace(tmp, path)
        _fsync_dir(path.parent)
    except FileExistsError:
        raise ConfigChanged(str(path))
    finally:
        for leftover in staged:
            try:
                os.unlink(leftover)
            except FileNotFoundError:
                pass


def update_config(path, transform, attempts=3):
    """Re-read, transform, validate and publish `path`, retrying if it changes underneath."""
    for _ in range(attempts):
        raw = read_config(path)
        new_text = transform(raw)
        if new_text is None or new_text == raw:
            return False
        try:
            safe_publish(path, new_text, raw)
            return True
        except ConfigChanged:
            continue
    raise SystemExit(f"{path} kept changing while it was being updated; it was left untouched")
# <<< safe-publish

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



def entry_id(item):
    if isinstance(item, str):
        return item
    if isinstance(item, dict):
        return str(item.get("id") or "")
    return ""


def remove_from_shell(raw):
    if raw is None:
        return None
    try:
        data = json.loads(raw)
    except Exception as exc:
        raise SystemExit(f"Refusing to modify invalid shell config {shell_path}: {exc}")
    if not isinstance(data, dict):
        raise SystemExit(f"Refusing to modify {shell_path}: root must be a JSON object")

    bar = data.get("bar", {})
    layout = bar.get("layout", {}) if isinstance(bar, dict) else {}
    if not isinstance(layout, dict):
        raise SystemExit(f"Refusing to modify {shell_path}: 'bar.layout' must be a JSON object")

    for sec in ("left", "centerBegin", "center", "centerEnd", "right", "tray"):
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
    if not isinstance(json.loads(rendered), dict):
        raise SystemExit("Staged shell.json failed validation")
    return rendered


def remove_from_menu(raw):
    if raw is None:
        return None
    try:
        existing = json.loads(strip_jsonc(raw))
    except Exception as exc:
        raise SystemExit(f"Refusing to modify invalid menu extension {menu_path}: {exc}")
    if not isinstance(existing, dict) or "setup.default.dictation.hex" not in existing:
        return None

    lines = raw.splitlines(keepends=True)
    text = "".join(line for line in lines if '"setup.default.dictation.hex"' not in line)
    # Remove trailing comma before closing brace if we dropped the last entry.
    text = re.sub(r",(\s*\n\s*\})", r"\1", text)

    try:
        validated = json.loads(strip_jsonc(text))
    except Exception as exc:
        raise SystemExit(f"Staged menu extension failed validation after removal: {exc}")
    if not isinstance(validated, dict) or "setup.default.dictation.hex" in validated:
        raise SystemExit("Staged menu extension failed validation after removal")
    return text


jobs = ((shell_path, remove_from_shell), (menu_path, remove_from_menu))
if mode == "check":
    # Build and validate every replacement without writing anything.
    for path, transform in jobs:
        transform(read_config(path))
elif mode == "apply":
    # Rebuild from the files as they are now, so edits made meanwhile are kept.
    for path, transform in jobs:
        update_config(path, transform)
else:
    raise SystemExit(f"unknown mode {mode}")
PY
}

# ---------------------------------------------------------------------------
# 1. Validate.
# ---------------------------------------------------------------------------

echo "==> Validating Omarchy configuration"
config_tool check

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
  cancel_status=0
  "$hex_bin" dictation cancel >/dev/null 2>&1 || cancel_status=$?
  # 0: discarded or nothing to discard; 3: Hex is not running, so nothing is recording.
  if (( cancel_status != 0 && cancel_status != 3 )); then
    echo "Could not stop the active Hex dictation (hex exited $cancel_status). Nothing was removed; try again." >&2
    exit 1
  fi

  login_before="off"
  if [[ -s $LOGIN_STATE ]]; then
    read -r login_before < "$LOGIN_STATE" || true
  fi
  [[ $login_before == "on" ]] || login_before="off"
  echo "==> Restoring Hex Launch at Login ($login_before)"
  if ! "$hex_bin" launch-at-login "$login_before" >/dev/null 2>&1; then
    echo "Could not set Hex Launch at Login to $login_before. Nothing was removed and the saved setting was kept; try again." >&2
    exit 1
  fi
fi

current_backend=""
if [[ -s $DICTATION_DEFAULT ]]; then
  read -r current_backend < "$DICTATION_DEFAULT" || true
fi

if (( RESTORE_SUPERWHISPER )); then
  echo "==> Switching Omarchy's dictation backend to Superwhisper"
  if ! omarchy-install-dictation-superwhisper --background; then
    echo "Could not switch dictation to Superwhisper; Hex integration left installed." >&2
    exit 1
  fi
elif [[ $current_backend == "hex" ]]; then
  echo "==> Clearing Hex as Omarchy's default dictation backend"
  mkdir -p "${DICTATION_DEFAULT%/*}"
  exec 9> "$DICTATION_DEFAULT.lock"
  if ! flock -w 5 9; then
    echo "Dictation is busy; try again." >&2
    exit 1
  fi
  # Re-check under the lock in case another backend was selected meanwhile.
  locked_backend=""
  if [[ -s $DICTATION_DEFAULT ]]; then
    read -r locked_backend < "$DICTATION_DEFAULT" || true
  fi
  if [[ $locked_backend == "hex" ]]; then
    rm -f -- "$DICTATION_DEFAULT"
  fi
  exec 9>&-
fi

# ---------------------------------------------------------------------------
# 3. Publish config changes against the files as they are now.
# ---------------------------------------------------------------------------

echo "==> Updating Omarchy configuration"
config_tool apply

# Hex settings are restored and configs published: the saved state is spent.
rm -rf -- "$STATE_DIR"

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
