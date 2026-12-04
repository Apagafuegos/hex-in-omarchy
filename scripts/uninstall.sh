#!/usr/bin/env bash
# Uninstall the Hex Omarchy bar panel, dictation adapters, and menu entry.
#
# Order matters so a failure never leaves Omarchy pointing at missing files:
#   1. Build and validate every config change (nothing is written yet).
#   2. Hand dictation off from Hex while its adapters still exist: discard any
#      active Hex capture, restore Hex's Launch at Login setting, then switch or
#      clear the default backend. Any failure stops here, adapters intact, and
#      re-running the uninstaller resumes safely.
#   3. Rebuild the config changes from the current files and publish them: each
#      file is swapped atomically with its replacement, and the swap is undone
#      and redone from the newer contents if anyone saved it meanwhile. Symlinks
#      are followed, and owner, group, mode and ACL are kept.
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
import time
from pathlib import Path

mode, shell_path, menu_path, restore = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4] == "1"

# >>> safe-publish (keep identical in scripts/install.sh, scripts/uninstall.sh, bin/omarchy-install-dictation-hex)
#
# How a config file is replaced:
#   * Symlinks are resolved first, so the real file is updated and the user's
#     link stays a link.
#   * The live file is opened once. Its inode and revision (size, mtime) are
#     recorded, and the change is built from what that open file holds.
#   * The replacement is staged in the same directory. The staged file gets its
#     final owner, group, ACL and mode while it is still empty, so its contents
#     are never readable by anyone who cannot already read the live file. If any
#     of that cannot be read or reproduced exactly, nothing is changed.
#   * The staged file and the live file are swapped in one step with
#     renameat2(RENAME_EXCHANGE). The file swapped out must be the exact inode
#     and revision the change was built from. If it is not, someone saved in
#     between: the swap is undone (their save goes back in place) and the change
#     is rebuilt from their version. Nothing written by anyone else is deleted.
#   * The swapped-out original is kept, untouched, as <name>.bak.<timestamp>.
import ctypes
import errno
import os
import secrets
import stat
import time
from pathlib import Path

ACL_XATTR = "system.posix_acl_access"
_AT_FDCWD = -100
_RENAME_EXCHANGE = 2
_NO_ACL = {errno.ENODATA, errno.EOPNOTSUPP, errno.ENOTSUP}
_NO_EXCHANGE = {errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP, errno.ENOTSUP}
_LIBC = ctypes.CDLL(None, use_errno=True)


class ConfigChanged(Exception):
    """The live file changed while an update was being prepared or published."""


def _fail(path, why):
    raise SystemExit(f"{path}: {why}. It was left untouched.")


def _resolve(path):
    """The file a write to `path` would really change, following any symlinks."""
    return Path(os.path.realpath(path))


def _exchange(a, b):
    """Atomically swap two directory entries (Linux renameat2 RENAME_EXCHANGE)."""
    renameat2 = getattr(_LIBC, "renameat2", None)
    if renameat2 is None:
        raise OSError(errno.ENOSYS, "renameat2 is not available")
    if renameat2(_AT_FDCWD, os.fsencode(a), _AT_FDCWD, os.fsencode(b), _RENAME_EXCHANGE) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(a))


def _fsync_dir(directory):
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _read_all(fd):
    chunks, offset = [], 0
    while True:
        chunk = os.pread(fd, 1 << 16, offset)
        if not chunk:
            return b"".join(chunks)
        chunks.append(chunk)
        offset += len(chunk)


def _write_all(fd, data):
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]


def _revision(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns)


class _Snapshot:
    """The live file, opened once: its identity, revision and exact bytes."""

    def __init__(self, target):
        self.target, self.fd, self.stat, self.data = target, None, None, None
        try:
            self.fd = os.open(target, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
        except FileNotFoundError:
            return
        except OSError as exc:
            if exc.errno == errno.ELOOP:  # replaced by a symlink after it was resolved
                raise ConfigChanged(str(target))
            raise
        st = os.fstat(self.fd)
        if not stat.S_ISREG(st.st_mode):
            self.close()
            _fail(target, "is not a regular file")
        data = _read_all(self.fd)
        if _revision(os.fstat(self.fd)) != _revision(st):  # written to while being read
            self.close()
            raise ConfigChanged(str(target))
        self.stat, self.data = st, data

    def text(self):
        if self.data is None:
            return None
        try:
            return self.data.decode("utf-8")
        except UnicodeDecodeError:
            _fail(self.target, "is not valid UTF-8")

    def unchanged(self, st):
        """True if `st` is this snapshot's inode and it still holds exactly what was read."""
        return (
            (st.st_dev, st.st_ino) == (self.stat.st_dev, self.stat.st_ino)
            and _revision(os.fstat(self.fd)) == _revision(self.stat)
            and _read_all(self.fd) == self.data
        )

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def _open_snapshot(target, attempts=5):
    for _ in range(attempts):
        try:
            return _Snapshot(target)
        except ConfigChanged:
            continue
    _fail(target, "kept changing while it was being read")


def _create_temp(directory, name, mode):
    for _ in range(100):
        tmp = directory / f".{name}.{secrets.token_hex(6)}.tmp"
        try:
            return os.open(tmp, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, mode), tmp
        except FileExistsError:
            continue
    raise FileExistsError(f"no free temporary name in {directory}")


def _read_acl(fd, label):
    try:
        return os.getxattr(fd, ACL_XATTR)
    except OSError as exc:
        if exc.errno in _NO_ACL:
            return None
        _fail(label, f"its access ACL could not be read ({exc.strerror})")


def _copy_access(fd, snap):
    """Give the still-empty staged file exactly the live file's owner, group, ACL and mode.

    The staged file starts 0600, so every step only moves it towards the live
    file's access, never past it. Anything that cannot be reproduced exactly
    aborts the update instead of leaving different access behind.
    """
    src = snap.stat
    acl = _read_acl(snap.fd, snap.target)
    try:
        os.fchown(fd, src.st_uid, src.st_gid)
        if acl is not None:
            # One step: sets the ACL and the matching permission bits together.
            os.setxattr(fd, ACL_XATTR, acl)
        else:
            try:
                os.removexattr(fd, ACL_XATTR)  # drop an ACL inherited from the directory
            except OSError as exc:
                if exc.errno not in _NO_ACL:
                    raise
            os.fchmod(fd, stat.S_IMODE(src.st_mode))
    except OSError as exc:
        _fail(snap.target, f"its owner, group, mode and ACL could not be reproduced ({exc.strerror})")
    st = os.fstat(fd)
    if (
        (st.st_uid, st.st_gid) != (src.st_uid, src.st_gid)
        or stat.S_IMODE(st.st_mode) & 0o777 != stat.S_IMODE(src.st_mode) & 0o777
        or _read_acl(fd, snap.target) != acl
    ):
        _fail(snap.target, "its owner, group, mode and ACL could not be reproduced exactly")


def _stage(snap, data):
    """Write `data` to a new file beside the target, with the target's access set first."""
    directory, name = snap.target.parent, snap.target.name
    if snap.stat is None:
        # A brand-new file gets what any newly created file there would get
        # (umask or the directory's default ACL).
        fd, tmp = _create_temp(directory, name, 0o666)
    else:
        fd, tmp = _create_temp(directory, name, 0o600)
    try:
        if snap.stat is not None:
            _copy_access(fd, snap)
        _write_all(fd, data)
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        os.unlink(tmp)
        raise
    return fd, tmp


def _holds(path, fd, data):
    """True if `path` is the file open as `fd` and it still holds exactly `data`."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return False
    mine = os.fstat(fd)
    return (st.st_dev, st.st_ino) == (mine.st_dev, mine.st_ino) and _read_all(fd) == data


def _keep_as_backup(path, target):
    stamp = int(time.time())
    for n in range(1000):
        backup = target.with_name(f"{target.name}.bak.{stamp}" + (f".{n}" if n else ""))
        try:
            os.link(path, backup)
        except FileExistsError:
            continue
        os.unlink(path)
        return
    raise FileExistsError(f"no free backup name for {target}")


def _check_publishable(snap):
    if snap.stat is not None and snap.stat.st_nlink != 1:
        _fail(snap.target, f"has {snap.stat.st_nlink} hard links, which replacing it would break")


def _probe(snap):
    """Prove, without changing the target, that it can be replaced as _publish would."""
    _check_publishable(snap)
    if snap.stat is None:
        return
    fd, staged = _stage(snap, b"")
    os.close(fd)
    temps = [staged]
    try:
        other_fd, other = _create_temp(snap.target.parent, snap.target.name, 0o600)
        os.close(other_fd)
        temps.append(other)
        _exchange(staged, other)
    except OSError as exc:
        if exc.errno in _NO_EXCHANGE:
            _fail(snap.target, "its filesystem cannot swap files atomically (renameat2 RENAME_EXCHANGE)")
        raise
    finally:
        for leftover in temps:
            os.unlink(leftover)


def _publish(snap, data):
    _check_publishable(snap)
    target = snap.target
    fd, tmp = _stage(snap, data)
    try:
        if snap.stat is None:
            try:
                os.link(tmp, target)  # never replaces a file that appeared meanwhile
            except FileExistsError:
                raise ConfigChanged(str(target))
        else:
            try:
                _exchange(tmp, target)
            except FileNotFoundError:
                raise ConfigChanged(str(target))  # removed meanwhile
            except OSError as exc:
                if exc.errno in _NO_EXCHANGE:
                    _fail(target, "its filesystem cannot swap files atomically (renameat2 RENAME_EXCHANGE)")
                raise
            # `tmp` now names whatever was live an instant ago.
            if not snap.unchanged(os.lstat(tmp)):
                # Saved by someone else after it was read: give their save back.
                if _holds(target, fd, data):
                    _exchange(tmp, target)
                else:
                    # A still newer save already replaced ours; keep the
                    # interrupted one too rather than discard it.
                    _keep_as_backup(tmp, target)
                _fsync_dir(target.parent)
                raise ConfigChanged(str(target))
            _keep_as_backup(tmp, target)  # the original inode, byte- and access-exact
        _fsync_dir(target.parent)
    finally:
        # Remove only our own staged file, and only while it is still ours.
        if _holds(tmp, fd, data):
            os.unlink(tmp)
        os.close(fd)


def check_config(path, transform):
    """Build and validate the change to `path`, and prove it can be published, without writing it."""
    target = _resolve(path)
    snap = _open_snapshot(target)
    try:
        raw = snap.text()
        new_text = transform(raw)
        if new_text is not None and new_text != raw:
            _probe(snap)
    finally:
        snap.close()


def update_config(path, transform, attempts=5):
    """Rebuild the change from the current file and publish it, retrying if it is saved meanwhile."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    for _ in range(attempts):
        snap = _open_snapshot(_resolve(path))
        try:
            raw = snap.text()
            new_text = transform(raw)
            if new_text is None or new_text == raw:
                return False
            _publish(snap, new_text.encode("utf-8"))
            return True
        except ConfigChanged:
            continue
        finally:
            snap.close()
    _fail(path, "kept changing while it was being updated")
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
    # Build and validate every replacement, and prove each can be published
    # safely, without writing anything.
    for path, transform in jobs:
        check_config(path, transform)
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
if command -v omarchy-shell >/dev/null 2>&1; then
  omarchy-shell shell reloadConfig >/dev/null 2>&1 || true
fi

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
