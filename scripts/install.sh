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
import stat
import sys
import tempfile
import time
from pathlib import Path

path = Path(sys.argv[1])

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


ENTRY = (
    '  "setup.default.dictation.hex": {'
    '"icon":"",'
    '"label":"Hex",'
    '"checked":"[[ \\"$(omarchy-default-dictation)\\" == \\"hex\\" ]]",'
    '"action":"omarchy-default-dictation hex"'
    '}'
)


def add_hex_entry(raw):
    text = raw if raw is not None else "{\n}\n"
    try:
        existing = parse_jsonc(text)
    except Exception as exc:
        raise SystemExit(f"Refusing to modify invalid menu extension {path}: {exc}")

    if "setup.default.dictation.hex" in existing:
        return None

    idx = text.rfind("}")
    if idx == -1:
        raise SystemExit(f"Refusing to modify {path}: missing closing brace")

    before = text[:idx]
    after = text[idx:]
    if existing:
        last_idx = last_code_index(before)
        if last_idx >= 0 and before[last_idx] not in (",", "{"):
            before = before[: last_idx + 1] + "," + before[last_idx + 1 :]

    new_text = before.rstrip() + "\n" + ENTRY + "\n" + after
    if not new_text.endswith("\n"):
        new_text += "\n"

    # Validate the staged replacement before touching the live file.
    validated = parse_jsonc(new_text)
    if not isinstance(validated.get("setup.default.dictation.hex"), dict):
        raise SystemExit("Staged menu extension failed validation")
    return new_text


update_config(path, add_hex_entry)
PY

if (( ! SKIP_ACTIVATE )); then
  echo "==> Activating Hex as the default Omarchy dictation backend"
  "$LOCAL_BIN/omarchy-install-dictation-hex"
fi

echo "Done! Hex is now integrated into Omarchy."
echo "  - Panel: click the Hex icon in the bar (or run 'omarchy-shell hex toggle')"
echo "  - Dictate: Alt + Space (toggle) or hold Right Alt (push-to-talk)"
echo "  - Switch anytime: Omarchy Menu > Setup > Defaults > Dictation > Hex"
