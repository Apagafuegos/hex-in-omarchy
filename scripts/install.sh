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

# Add the Setup > Defaults > Dictation > Hex entry to the menu extension.
#   menu_tool check  build and validate the change, prove it can be published; write nothing
#   menu_tool apply  rebuild it from the current file and publish it
menu_tool() {
  python3 - "$1" "$MENU_EXT" <<'PY'
import json
import os
import stat
import sys
import time
from pathlib import Path

mode, path = sys.argv[1], Path(sys.argv[2])

# >>> safe-publish (keep identical in scripts/install.sh, scripts/uninstall.sh, bin/omarchy-install-dictation-hex)
#
# How a config file is replaced:
#   * Symlinks are resolved first, so the real file is updated and the user's
#     link stays a link.
#   * The live file is opened once and fingerprinted: inode, size, mtime,
#     owner, group, mode, access ACL and exact bytes. The change is built from
#     those bytes.
#   * The replacement is staged in the same directory and given the
#     fingerprinted owner, group, ACL and mode while it is still empty, so its
#     contents are never readable by anyone who cannot read the live file. If
#     any of that cannot be read or reproduced exactly, nothing is changed.
#   * Every move of the live path is one renameat2(RENAME_EXCHANGE), and what it
#     swapped out is judged afterwards, never beforehand. If the file that came
#     out is not exactly the fingerprinted one (contents or access changed, or
#     it was replaced), it is a newer save: it is swapped straight back in, and
#     whatever that second swap brings out is judged the same way, until the
#     newest save is live again. Then the change is rebuilt from it.
#   * Nothing anyone else wrote is deleted or left under a temporary name: the
#     swapped-out original and any superseded save are kept as
#     <name>.bak.<timestamp>, untouched.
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
_MAX_SWAPS = 1000
_NO_ACL = {errno.ENODATA, errno.EOPNOTSUPP, errno.ENOTSUP}
_NO_EXCHANGE = {errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP, errno.ENOTSUP}
_UNREADABLE = object()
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


def _state(st):
    """Identity, revision and access as stat reports them."""
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_uid, st.st_gid, st.st_mode)


def _read_acl(fd, label, strict=True):
    try:
        return os.getxattr(fd, ACL_XATTR)
    except OSError as exc:
        if exc.errno in _NO_ACL:
            return None
        if strict:
            _fail(label, f"its access ACL could not be read ({exc.strerror})")
        return _UNREADABLE


class _Entry:
    """A file held open, fingerprinted when taken: identity, revision, owner,
    group, mode, access ACL and exact bytes."""

    def __init__(self, fd, label, strict=True):
        self.fd, self.label = fd, label
        self.stat = os.fstat(fd)
        self.acl = _read_acl(fd, label, strict)
        self.data = _read_all(fd)

    @classmethod
    def take(cls, path, strict=True):
        """Open and fingerprint the regular file at `path`; None if there is none."""
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
        except FileNotFoundError:
            return None
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise _NotRegular()
            entry = cls(fd, path, strict)
        except BaseException:
            os.close(fd)
            raise
        if _state(os.fstat(fd)) != _state(entry.stat):  # written to while being read
            entry.close()
            raise ConfigChanged(str(path))
        return entry

    @classmethod
    def taken_out(cls, path):
        """Fingerprint whatever a swap just moved to `path`.

        A regular file is held open like the original. Anything else (or a
        file still being written) is fingerprinted by what lstat reports."""
        for _ in range(5):
            try:
                entry = cls.take(path, strict=False)
            except ConfigChanged:
                continue
            except (_NotRegular, OSError):
                break
            if entry is not None:
                return entry
            break
        entry = cls.__new__(cls)
        entry.fd, entry.label, entry.acl, entry.data = None, path, None, None
        entry.stat = os.lstat(path)
        return entry

    def matches(self, st):
        """True if `st` (an lstat) is this file and nothing about it changed since it was taken."""
        if self.fd is None:
            return _state(st) == _state(self.stat)
        if (st.st_dev, st.st_ino) != (self.stat.st_dev, self.stat.st_ino):
            return False
        return (
            _state(os.fstat(self.fd)) == _state(self.stat)
            and _read_acl(self.fd, self.label, strict=False) == self.acl
            and _read_all(self.fd) == self.data
        )

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


class _NotRegular(Exception):
    pass


class _Snapshot:
    """The live file as the change is built from it (or its absence)."""

    def __init__(self, target, attempts=5):
        self.target = target
        for _ in range(attempts):
            try:
                self.entry = _Entry.take(target)
                return
            except _NotRegular:
                _fail(target, "is not a regular file")
            except ConfigChanged:
                continue
            except OSError as exc:
                if exc.errno != errno.ELOOP:  # ELOOP: became a symlink after it was resolved
                    raise
        _fail(target, "kept changing while it was being read")

    @property
    def stat(self):
        return self.entry.stat if self.entry else None

    def text(self):
        if self.entry is None:
            return None
        try:
            return self.entry.data.decode("utf-8")
        except UnicodeDecodeError:
            _fail(self.target, "is not valid UTF-8")

    def close(self):
        if self.entry:
            self.entry.close()


def _create_temp(directory, name, mode):
    for _ in range(100):
        tmp = directory / f".{name}.{secrets.token_hex(6)}.tmp"
        try:
            return os.open(tmp, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, mode), tmp
        except FileExistsError:
            continue
    raise FileExistsError(f"no free temporary name in {directory}")


def _copy_access(fd, snap):
    """Give the still-empty staged file exactly the fingerprinted owner, group, ACL and mode.

    The staged file starts 0600, so every step only moves it towards the live
    file's access, never past it. Anything that cannot be reproduced exactly
    aborts the update instead of leaving different access behind.
    """
    src, acl = snap.entry.stat, snap.entry.acl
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
    """Write `data` to a new file beside the target, with the target's access set first.

    Returns the staged file's path and its fingerprint."""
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
        return tmp, _Entry(fd, tmp)
    except BaseException:
        os.close(fd)
        os.unlink(tmp)
        raise


def _keep_as_backup(path, target):
    stamp = int(time.time())
    for n in range(1000):
        backup = target.with_name(f"{target.name}.bak.{stamp}" + (f".{n}" if n else ""))
        try:
            os.link(path, backup)
        except FileExistsError:
            continue
        os.unlink(path)
        return backup
    raise FileExistsError(f"no free backup name for {target}")


def _check_publishable(snap):
    if snap.stat is not None and snap.stat.st_nlink != 1:
        _fail(snap.target, f"has {snap.stat.st_nlink} hard links, which replacing it would break")


def _probe(snap):
    """Prove, without changing the target, that it can be replaced as _publish would."""
    _check_publishable(snap)
    if snap.stat is None:
        return
    staged, entry = _stage(snap, b"")
    entry.close()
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


def _swap_into_place(tmp, target, put, expected):
    """Make the newest version live, starting by swapping `put` (at `tmp`) into `target`.

    `expected` is what should come out. After each swap the entry now at `tmp`
    is judged: if it is `expected`, unchanged, the swap stands. If not, it was
    saved after `expected` was taken, so it is the newest: it is swapped back in
    and the entry that had just gone live becomes the one expected out.
    Returns True if `put` itself stayed live; False if a newer save did. Either
    way, `tmp` is left holding exactly the last `expected`.
    """
    first = put
    held = []  # entries this function fingerprinted (and so holds open)
    try:
        for _ in range(_MAX_SWAPS):
            try:
                _exchange(tmp, target)
            except FileNotFoundError:
                # Nothing at the target any more, so nothing moved.
                raise ConfigChanged(str(target))
            except OSError as exc:
                if exc.errno in _NO_EXCHANGE and put is first:
                    _fail(target, "its filesystem cannot swap files atomically (renameat2 RENAME_EXCHANGE)")
                raise
            if expected.matches(os.lstat(tmp)):
                return put is first
            newer = _Entry.taken_out(tmp)
            held.append(newer)
            put, expected = newer, put
        # Saves kept landing faster than they could be put back. The newest one
        # seen is live; the caller keeps what is at `tmp` as a backup.
        return False
    finally:
        for entry in held:
            entry.close()


def _publish(snap, data):
    _check_publishable(snap)
    target = snap.target
    tmp, staged = _stage(snap, data)
    try:
        if snap.stat is None:
            try:
                os.link(tmp, target)  # never replaces a file that appeared meanwhile
            except FileExistsError:
                raise ConfigChanged(str(target))
        elif not _swap_into_place(tmp, target, staged, snap.entry):
            raise ConfigChanged(str(target))
        _fsync_dir(target.parent)
    finally:
        # Whatever ended up at `tmp`: our own staged file is removed; anything
        # else (the original, or a superseded save) is kept as a backup.
        try:
            st = os.lstat(tmp)
        except FileNotFoundError:
            st = None
        if st is not None:
            if staged.matches(st):
                os.unlink(tmp)
            else:
                _keep_as_backup(tmp, target)
            _fsync_dir(target.parent)
        staged.close()


def check_config(path, transform):
    """Build and validate the change to `path`, and prove it can be published, without writing it."""
    snap = _Snapshot(_resolve(path))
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
        snap = _Snapshot(_resolve(path))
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


if mode == "check":
    check_config(path, add_hex_entry)
elif mode == "apply":
    update_config(path, add_hex_entry)
else:
    raise SystemExit(f"unknown mode {mode}")
PY
}

if (( ! PLUGIN_ONLY )); then
  # Fail before installing anything if the menu extension cannot be updated safely.
  menu_tool check
fi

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
menu_tool apply

if (( ! SKIP_ACTIVATE )); then
  echo "==> Activating Hex as the default Omarchy dictation backend"
  "$LOCAL_BIN/omarchy-install-dictation-hex"
fi

echo "Done! Hex is now integrated into Omarchy."
echo "  - Panel: click the Hex icon in the bar (or run 'omarchy-shell hex toggle')"
echo "  - Dictate: Alt + Space (toggle) or hold Right Alt (push-to-talk)"
echo "  - Switch anytime: Omarchy Menu > Setup > Defaults > Dictation > Hex"
