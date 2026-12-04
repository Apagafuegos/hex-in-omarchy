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
#      are followed, and both the replacement and any backup are kept strictly
#      private (owner-only, no ACL).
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
#     link stays a link. Directory operations are pinned to the resolved parent
#     directory descriptor with O_NOFOLLOW.
#   * The live file is opened once and fingerprinted: inode, size, mtime, link
#     count, owner, group, mode, access ACL and exact bytes. The change is
#     built from those bytes.
#   * Staging stays strictly private inside a 0700 (no access/default ACL)
#     staging directory with an owner-only (<= 0600, no group/other/ACL) staged
#     file. Because a concurrent permission restriction cannot be distinguished
#     atomically across a separate post-swap ACL restoration, neither the
#     replacement nor any visible backup ever restores or retains broader
#     group/other/ACL access: both are kept owner-only private (<= 0600, no
#     ACL) before ever becoming visible in the target directory.
#   * Termination signals (SIGINT/SIGTERM/SIGHUP) are deferred across the
#     atomic exchange, verification, recovery and cleanup window. After a
#     pre-check, renameat2(RENAME_EXCHANGE) swaps the private staged file into
#     place and judges what came out. If verification fails, raises an error,
#     or sees a pending termination signal, the prior live revision is swapped
#     straight back into place (never demoted to a backup while leaving an
#     uncommitted revision live), and any still-newer save that landed
#     meanwhile stays live. A first-time creation is tracked as published as
#     soon as its link becomes live and is withdrawn if the parent-directory
#     sync or the pre-commit signal check fails.
#   * Nothing anyone else wrote is deleted or left under a temporary name: once
#     committed, regular-file bytes are copied into a fresh private backup inode
#     (<name>.bak.<timestamp>) without mutating the displaced inode or any other
#     hard links to it. A kernel write lease proves no other process has the
#     displaced inode open before it is unlinked; when a writer may still hold
#     it open, the inode itself is preserved untouched in a private
#     .<name>.recovery.<timestamp> directory, so saves that land later are not
#     lost. Displaced symlinks are never followed or linked as live symlinks
#     (their target text is recorded in a fresh private .symlink note), and other
#     non-regular file types are handled without following them.
import contextlib
import ctypes
import errno
import fcntl
import os
import secrets
import signal
import stat
import time
from pathlib import Path

ACL_XATTR = "system.posix_acl_access"
DEFAULT_ACL_XATTR = "system.posix_acl_default"
_STAGE_NAME = "staged"
_RENAME_EXCHANGE = 2
_MAX_SWAPS = 1000
_F_SETLEASE = getattr(fcntl, "F_SETLEASE", None)
_F_WRLCK = getattr(fcntl, "F_WRLCK", 1)
_F_UNLCK = getattr(fcntl, "F_UNLCK", 2)
_SIGIO = getattr(signal, "SIGIO", None)
_NO_ACL = {errno.ENODATA, errno.EOPNOTSUPP, errno.ENOTSUP}
_NO_EXCHANGE = {errno.EINVAL, errno.ENOSYS, errno.EOPNOTSUPP, errno.ENOTSUP}
_TERM_SIGNALS = {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}
_UNREADABLE = object()
_LIBC = ctypes.CDLL(None, use_errno=True)


class ConfigChanged(Exception):
    """The live file changed while an update was being prepared or published."""


class _Interrupted(Exception):
    """A termination signal arrived before the swap committed."""


def _fail(path, why):
    raise SystemExit(f"{path}: {why}. It was left untouched.")


def _resolve(path):
    """The file a write to `path` would really change, following any symlinks."""
    return Path(os.path.realpath(path))


@contextlib.contextmanager
def _defer_term_signals():
    old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, _TERM_SIGNALS)
    try:
        yield
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)


def _term_signal_pending():
    return bool(signal.sigpending() & _TERM_SIGNALS)


def _exchange(dir_fd_a, name_a, dir_fd_b, name_b):
    """Atomically swap two directory entries (Linux renameat2 RENAME_EXCHANGE)."""
    renameat2 = getattr(_LIBC, "renameat2", None)
    if renameat2 is None:
        raise OSError(errno.ENOSYS, "renameat2 is not available")
    if renameat2(dir_fd_a, os.fsencode(name_a), dir_fd_b, os.fsencode(name_b), _RENAME_EXCHANGE) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), str(name_b))


def _fsync_dir_fd(dir_fd):
    os.fsync(dir_fd)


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
    """Identity, revision, link count and access as stat reports them."""
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_uid, st.st_gid, st.st_mode, st.st_nlink)


def _read_acl(fd, label, strict=True):
    try:
        return os.getxattr(fd, ACL_XATTR)
    except OSError as exc:
        if exc.errno in _NO_ACL:
            return None
        if strict:
            _fail(label, f"its access ACL could not be read ({exc.strerror})")
        return _UNREADABLE


def _set_private_access(fd, owner_uid, private_mode, label):
    """Restrict `fd` to owner-only access (`private_mode <= 0o600`, no ACL) and verify."""
    private_mode &= 0o600
    try:
        os.fchown(fd, owner_uid, os.getegid())
        try:
            os.removexattr(fd, ACL_XATTR)
        except OSError as exc:
            if exc.errno not in _NO_ACL:
                raise
        os.fchmod(fd, private_mode)
    except OSError as exc:
        _fail(label, f"private owner-only access could not be set ({exc.strerror})")
    st = os.fstat(fd)
    if (
        st.st_uid != owner_uid
        or stat.S_IMODE(st.st_mode) != private_mode
        or (stat.S_IMODE(st.st_mode) & 0o077) != 0
        or _read_acl(fd, label) is not None
    ):
        _fail(label, "private owner-only access could not be verified")


class _Entry:
    """A file held open, fingerprinted when taken: identity, revision, link count,
    owner, group, mode, access ACL and exact bytes."""

    def __init__(self, fd, label, strict=True):
        self.fd, self.label = fd, label
        self.stat = os.fstat(fd)
        self.acl = _read_acl(fd, label, strict)
        self.data = _read_all(fd)

    @classmethod
    def take(cls, dir_fd, name, label, strict=True):
        """Open and fingerprint the regular file `name` in `dir_fd`; None if absent."""
        try:
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=dir_fd)
        except FileNotFoundError:
            return None
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise _NotRegular()
            entry = cls(fd, label, strict)
        except BaseException:
            os.close(fd)
            raise
        after = os.fstat(fd)
        after_acl = _read_acl(fd, label, strict)
        if (
            after.st_nlink == 0
            or _state(after) != _state(entry.stat)
            or after.st_ctime_ns != entry.stat.st_ctime_ns
            or after_acl is _UNREADABLE
            or after_acl != entry.acl
        ):
            entry.close()
            raise ConfigChanged(str(label))
        return entry

    @classmethod
    def taken_out(cls, dir_fd, name, label):
        """Fingerprint whatever a swap moved to `name` in `dir_fd`.

        A regular file is held open like the original. Anything else (or a
        file still being written) is fingerprinted by what lstat reports."""
        for _ in range(5):
            try:
                entry = cls.take(dir_fd, name, label, strict=False)
            except ConfigChanged:
                continue
            except (_NotRegular, OSError):
                break
            if entry is not None:
                return entry
            break
        try:
            st = os.lstat(name, dir_fd=dir_fd)
        except OSError:
            return None
        entry = cls.__new__(cls)
        entry.fd, entry.label, entry.acl, entry.data = None, label, _UNREADABLE, None
        entry.stat = st
        return entry

    def matches(self, st, strict=False):
        """True if `st` (an lstat) is this file and nothing about it changed since it was taken."""
        if self.fd is None:
            return _state(st) == _state(self.stat)
        if (st.st_dev, st.st_ino) != (self.stat.st_dev, self.stat.st_ino):
            return False
        if _state(os.fstat(self.fd)) != _state(self.stat):
            return False
        cur_acl = _read_acl(self.fd, self.label, strict=strict)
        if cur_acl is _UNREADABLE or self.acl is _UNREADABLE or cur_acl != self.acl:
            return False
        return _read_all(self.fd) == self.data

    def matches_published(self, st, strict=False):
        """Like `matches`, but tolerates the extra hard link that made this file live."""
        if self.fd is None:
            return False
        if (st.st_dev, st.st_ino) != (self.stat.st_dev, self.stat.st_ino):
            return False
        if _state(os.fstat(self.fd))[:-1] != _state(self.stat)[:-1]:
            return False
        cur_acl = _read_acl(self.fd, self.label, strict=strict)
        if cur_acl is _UNREADABLE or self.acl is _UNREADABLE or cur_acl != self.acl:
            return False
        return _read_all(self.fd) == self.data

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


class _NotRegular(Exception):
    pass


class _Snapshot:
    """The live file as the change is built from it (or its absence), pinned to its parent directory."""

    def __init__(self, target, attempts=5):
        self.target = target
        self.name = target.name
        self.dir_fd = None
        self.entry = None
        try:
            self.dir_fd = os.open(target.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        except FileNotFoundError:
            return
        try:
            for _ in range(attempts):
                try:
                    self.entry = _Entry.take(self.dir_fd, self.name, target)
                    return
                except _NotRegular:
                    _fail(target, "is not a regular file")
                except ConfigChanged:
                    continue
                except OSError as exc:
                    if exc.errno == errno.ELOOP:  # became a symlink after it was resolved
                        raise ConfigChanged(str(target))
                    raise
            _fail(target, "kept changing while it was being read")
        except BaseException:
            os.close(self.dir_fd)
            self.dir_fd = None
            raise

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
            self.entry = None
        if self.dir_fd is not None:
            os.close(self.dir_fd)
            self.dir_fd = None


def _open_private_stage_dir(target_dir_fd, target):
    """Create a private 0700 staging directory with no access or default ACL inside `target_dir_fd`."""
    name = target.name
    for _ in range(100):
        stage_name = f".{name}.stage.{secrets.token_hex(6)}"
        try:
            os.mkdir(stage_name, 0o700, dir_fd=target_dir_fd)
        except FileExistsError:
            continue
        stage_fd = None
        try:
            stage_fd = os.open(
                stage_name,
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                dir_fd=target_dir_fd,
            )
            for attr in (ACL_XATTR, DEFAULT_ACL_XATTR):
                try:
                    os.removexattr(stage_fd, attr)
                except OSError as exc:
                    if exc.errno not in _NO_ACL:
                        raise
            os.fchmod(stage_fd, 0o700)
            st = os.fstat(stage_fd)
            if (
                st.st_uid != os.geteuid()
                or stat.S_IMODE(st.st_mode) != 0o700
                or _read_acl(stage_fd, target) is not None
            ):
                _fail(target, "a private staging directory could not be created")
            return stage_fd, stage_name
        except BaseException:
            if stage_fd is not None:
                os.close(stage_fd)
            try:
                os.rmdir(stage_name, dir_fd=target_dir_fd)
            except OSError:
                pass
            raise
    raise FileExistsError(f"no free staging directory name for {target}")


def _stage(snap, data):
    """Write `data` into a strictly private owner-only file inside a 0700 staging directory.

    The staged file never carries group, other or ACL permissions during staging
    or after publish, so concurrent permission restrictions cannot be undone or
    bypassed.
    """
    stage_fd, stage_name = _open_private_stage_dir(snap.dir_fd, snap.target)
    fd = None
    created = False
    try:
        fd = os.open(
            _STAGE_NAME,
            os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
            0o600,
            dir_fd=stage_fd,
        )
        created = True
        _set_private_access(fd, os.geteuid(), 0o600, snap.target)
        _write_all(fd, data)
        os.fsync(fd)
        if snap.stat is not None:
            owner_uid = snap.stat.st_uid
            private_mode = stat.S_IMODE(snap.stat.st_mode) & 0o600
            if owner_uid != os.geteuid() or private_mode != 0o600:
                _set_private_access(fd, owner_uid, private_mode, snap.target)
        return stage_fd, stage_name, _Entry(fd, snap.target)
    except BaseException:
        if fd is not None:
            os.close(fd)
        if created:
            try:
                os.unlink(_STAGE_NAME, dir_fd=stage_fd)
            except OSError:
                pass
        os.close(stage_fd)
        try:
            os.rmdir(stage_name, dir_fd=snap.dir_fd)
        except OSError:
            pass
        raise


def _open_private_recovery_dir(target_dir_fd, target):
    """Create a private 0700 directory that can preserve a displaced inode."""
    stamp = int(time.time())
    for n in range(1000):
        recovery_name = f".{target.name}.recovery.{stamp}" + (f".{n}" if n else "")
        try:
            os.mkdir(recovery_name, 0o700, dir_fd=target_dir_fd)
        except FileExistsError:
            continue
        recovery_fd = None
        try:
            recovery_fd = os.open(
                recovery_name,
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC,
                dir_fd=target_dir_fd,
            )
            for attr in (ACL_XATTR, DEFAULT_ACL_XATTR):
                try:
                    os.removexattr(recovery_fd, attr)
                except OSError as exc:
                    if exc.errno not in _NO_ACL:
                        raise
            os.fchmod(recovery_fd, 0o700)
            st = os.fstat(recovery_fd)
            if (
                st.st_uid != os.geteuid()
                or stat.S_IMODE(st.st_mode) != 0o700
                or _read_acl(recovery_fd, target) is not None
            ):
                _fail(target, "a private recovery directory could not be created")
            return recovery_fd, recovery_name
        except BaseException:
            if recovery_fd is not None:
                os.close(recovery_fd)
            try:
                os.rmdir(recovery_name, dir_fd=target_dir_fd)
            except OSError:
                pass
            raise
    raise FileExistsError(f"no free recovery directory name for {target}")


def _preserve_displaced_inode(stage_fd, stage_entry, target_dir_fd, target):
    """Link a possibly still-open displaced inode into a private recovery directory.

    A writer that already had the old inode open keeps writing after the exchange.
    Linking that inode (instead of only copying bytes) is the only way to keep its
    later saves; the 0700 parent contains the inode's existing access bits rather
    than exposing them in the target directory.
    """
    recovery_fd, recovery_name = _open_private_recovery_dir(target_dir_fd, target)
    stamp = int(time.time())
    try:
        for n in range(1000):
            backup_name = f"{target.name}.bak.{stamp}" + (f".{n}" if n else "")
            try:
                os.link(
                    stage_entry,
                    backup_name,
                    src_dir_fd=stage_fd,
                    dst_dir_fd=recovery_fd,
                    follow_symlinks=False,
                )
            except FileExistsError:
                continue
            _fsync_dir_fd(recovery_fd)
            os.unlink(stage_entry, dir_fd=stage_fd)
            _fsync_dir_fd(target_dir_fd)
            return target.with_name(recovery_name) / backup_name
        raise FileExistsError(f"no free recovery name for {target}")
    finally:
        os.close(recovery_fd)


@contextlib.contextmanager
def _hold_write_lease(fd):
    """Hold a write lease when the kernel can prove no other process has `fd` open.

    F_SETLEASE fails while another process has the inode open, so a granted
    lease rules out an existing or future writer until it is released. Yield
    None when the kernel cannot provide that proof (another opener, an
    unsupported filesystem, or missing ownership); otherwise yield a callable
    that becomes False if another process tries to open the inode.
    """
    if _F_SETLEASE is None or _SIGIO is None:
        yield None
        return
    old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {_SIGIO})
    held = False
    try:
        try:
            fcntl.fcntl(fd, _F_SETLEASE, _F_WRLCK)
            held = True
        except OSError as exc:
            if exc.errno not in {
                errno.EAGAIN,
                errno.EACCES,
                errno.EPERM,
                errno.EINVAL,
                errno.ENOSYS,
                errno.EOPNOTSUPP,
                errno.ENOTSUP,
            }:
                raise
        yield (lambda: not (signal.sigpending() & {_SIGIO})) if held else None
    finally:
        if held:
            try:
                fcntl.fcntl(fd, _F_SETLEASE, _F_UNLCK)
            except OSError:
                pass
        while signal.sigpending() & {_SIGIO}:
            signal.sigwait({_SIGIO})
        signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)


def _write_private_backup(stage_fd, target_dir_fd, target, data, owner_uid, private_mode, suffix=""):
    """Write `data` into a fresh, strictly private backup inode inside the 0700
    staging directory, fsync it, and link it into `target_dir_fd`."""
    backup_tmp = f"backup.{secrets.token_hex(4)}"
    dst_fd = None
    created = False
    try:
        dst_fd = os.open(
            backup_tmp,
            os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
            0o600,
            dir_fd=stage_fd,
        )
        created = True
        _set_private_access(dst_fd, os.geteuid(), 0o600, target)
        _write_all(dst_fd, data)
        os.fsync(dst_fd)
        final_mode = private_mode & 0o600
        if owner_uid != os.geteuid() or final_mode != 0o600:
            _set_private_access(dst_fd, owner_uid, final_mode, target)
        os.close(dst_fd)
        dst_fd = None
        stamp = int(time.time())
        for n in range(1000):
            backup_name = f"{target.name}.bak.{stamp}" + (f".{n}" if n else "") + suffix
            try:
                os.link(
                    backup_tmp,
                    backup_name,
                    src_dir_fd=stage_fd,
                    dst_dir_fd=target_dir_fd,
                    follow_symlinks=False,
                )
            except FileExistsError:
                continue
            os.unlink(backup_tmp, dir_fd=stage_fd)
            created = False
            return target.with_name(backup_name)
        raise FileExistsError(f"no free backup name for {target}")
    except BaseException:
        if dst_fd is not None:
            os.close(dst_fd)
        if created:
            try:
                os.unlink(backup_tmp, dir_fd=stage_fd)
            except OSError:
                pass
        raise


def _keep_as_backup(stage_fd, stage_entry, target_dir_fd, target, verified_entry=None):
    """Preserve a displaced entry without mutating its inode or following non-regular types.

    * Regular file: copy bytes read under a kernel write lease into a fresh private
      (<= 0600, no ACL) backup inode, leaving any other hard links to the
      displaced inode completely untouched. If another process may still write
      to the displaced inode (the lease cannot be granted), the inode itself is
      linked, untouched, into a private .<name>.recovery.<timestamp> directory
      before the staging entry is removed.
    * Symlink: read its raw target with O_NOFOLLOW/readlink and record it in a
      fresh private regular file (<name>.bak.<ts>.symlink); never link a live
      symlink into the target directory.
    * Directory: leave untouched inside the private 0700 staging directory.
    * Other special files (FIFO, socket, device): unlink without opening/following.
    """
    st = os.lstat(stage_entry, dir_fd=stage_fd)
    if stat.S_ISREG(st.st_mode):
        close_src = False
        if (
            verified_entry is not None
            and verified_entry.fd is not None
            and (st.st_dev, st.st_ino) == (verified_entry.stat.st_dev, verified_entry.stat.st_ino)
        ):
            src_fd = verified_entry.fd
        else:
            src_fd = os.open(
                stage_entry,
                os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                dir_fd=stage_fd,
            )
            close_src = True
        try:
            src_st = os.fstat(src_fd)
            if not stat.S_ISREG(src_st.st_mode):
                return None
            backup = None
            with _hold_write_lease(src_fd) as lease:
                src_st = os.fstat(src_fd)
                data = _read_all(src_fd)
                owner_uid = src_st.st_uid if os.geteuid() == 0 else os.geteuid()
                private_mode = stat.S_IMODE(src_st.st_mode) & 0o600
                if lease is not None and lease():
                    backup = _write_private_backup(
                        stage_fd, target_dir_fd, target, data, owner_uid, private_mode
                    )
                    if lease():
                        os.unlink(stage_entry, dir_fd=stage_fd)
                        return backup
            recovery = _preserve_displaced_inode(stage_fd, stage_entry, target_dir_fd, target)
            if backup is None:
                _write_private_backup(stage_fd, target_dir_fd, target, data, owner_uid, private_mode)
            return recovery
        finally:
            if close_src:
                os.close(src_fd)
    if stat.S_ISLNK(st.st_mode):
        link_target = os.readlink(stage_entry, dir_fd=stage_fd)
        note = b"symlink -> " + os.fsencode(link_target) + b"\n"
        backup = _write_private_backup(stage_fd, target_dir_fd, target, note, os.geteuid(), 0o600, suffix=".symlink")
        os.unlink(stage_entry, dir_fd=stage_fd)
        return backup
    if stat.S_ISDIR(st.st_mode):
        return None
    os.unlink(stage_entry, dir_fd=stage_fd)
    return None


def _check_publishable(snap):
    if snap.stat is not None:
        if snap.stat.st_nlink == 0:
            raise ConfigChanged(str(snap.target))
        if snap.stat.st_nlink > 1:
            _fail(snap.target, f"has {snap.stat.st_nlink} hard links, which replacing it would break")


def _probe(snap):
    """Prove, without changing the target, that it can be replaced as _publish would."""
    _check_publishable(snap)
    if snap.stat is None:
        return
    stage_fd, stage_name = _open_private_stage_dir(snap.dir_fd, snap.target)
    fd_a = fd_b = None
    created = []
    try:
        fd_a = os.open("a", os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=stage_fd)
        created.append("a")
        _set_private_access(fd_a, snap.stat.st_uid, stat.S_IMODE(snap.stat.st_mode) & 0o600, snap.target)
        fd_b = os.open("b", os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600, dir_fd=stage_fd)
        created.append("b")
        _exchange(stage_fd, "a", stage_fd, "b")
    except OSError as exc:
        if exc.errno in _NO_EXCHANGE:
            _fail(snap.target, "its filesystem cannot swap files atomically (renameat2 RENAME_EXCHANGE)")
        raise
    finally:
        for fd in (fd_a, fd_b):
            if fd is not None:
                os.close(fd)
        for name in created:
            try:
                os.unlink(name, dir_fd=stage_fd)
            except OSError:
                pass
        os.close(stage_fd)
        try:
            os.rmdir(stage_name, dir_fd=snap.dir_fd)
        except OSError:
            pass


def _recover_live(stage_fd, target_dir_fd, target_name, staged):
    """Restore the displaced prior live revision (at `stage_fd/_STAGE_NAME`) back
    to `target_name`, without ever overwriting a still-newer concurrent save.

    After the first swap, `target_name` holds a user revision rather than our
    uncommitted `staged` file. If a still-newer save landed before the recovery
    swap, it comes out to `_STAGE_NAME` and is swapped straight back in,
    repeating until the newest save is live.
    """
    held = []
    try:
        put = _Entry.taken_out(stage_fd, _STAGE_NAME, label=str(target_name))
        if put is not None:
            held.append(put)
        expected = staged
        for _ in range(_MAX_SWAPS):
            try:
                _exchange(stage_fd, _STAGE_NAME, target_dir_fd, target_name)
            except FileNotFoundError:
                return
            try:
                out_st = os.lstat(_STAGE_NAME, dir_fd=stage_fd)
            except FileNotFoundError:
                return
            try:
                matched = expected is not None and expected.matches(out_st, strict=False)
            except OSError:
                if expected is staged and (out_st.st_dev, out_st.st_ino) == (staged.stat.st_dev, staged.stat.st_ino):
                    return
                matched = False
            if matched:
                return
            newer = _Entry.taken_out(stage_fd, _STAGE_NAME, label=str(target_name))
            if newer is not None:
                held.append(newer)
            put, expected = newer, put
    finally:
        try:
            _fsync_dir_fd(target_dir_fd)
        except OSError:
            pass
        for entry in held:
            entry.close()


def _withdraw_created_link(target_dir_fd, target_name, staged):
    """Remove a first-time published link if it is still our unchanged staged file."""
    try:
        st = os.lstat(target_name, dir_fd=target_dir_fd)
    except FileNotFoundError:
        return False
    try:
        ours = staged.matches_published(st, strict=False)
    except OSError:
        ours = False
    if not ours:
        return False
    os.unlink(target_name, dir_fd=target_dir_fd)
    _fsync_dir_fd(target_dir_fd)
    return True


def _publish(snap, data):
    _check_publishable(snap)
    target, target_dir_fd, target_name = snap.target, snap.dir_fd, snap.name
    stage_fd, stage_name, staged = _stage(snap, data)
    committed = False
    published = False
    swapped = False
    recovered = False
    cleaned = False

    def _cleanup_stage():
        nonlocal cleaned
        if cleaned:
            return
        cleaned = True
        try:
            try:
                st = os.lstat(_STAGE_NAME, dir_fd=stage_fd)
            except FileNotFoundError:
                st = None
            if st is not None:
                if committed:
                    if snap.stat is None:
                        os.unlink(_STAGE_NAME, dir_fd=stage_fd)
                    else:
                        _keep_as_backup(stage_fd, _STAGE_NAME, target_dir_fd, target, verified_entry=snap.entry)
                        _fsync_dir_fd(target_dir_fd)
                else:
                    is_ours = False
                    try:
                        is_ours = staged.matches(st, strict=False)
                    except OSError:
                        is_ours = False
                    if is_ours:
                        os.unlink(_STAGE_NAME, dir_fd=stage_fd)
                    else:
                        _keep_as_backup(stage_fd, _STAGE_NAME, target_dir_fd, target)
                        _fsync_dir_fd(target_dir_fd)
        finally:
            staged.close()
            os.close(stage_fd)
            try:
                os.rmdir(stage_name, dir_fd=target_dir_fd)
                _fsync_dir_fd(target_dir_fd)
            except OSError:
                pass

    try:
        with _defer_term_signals():
            try:
                if _term_signal_pending():
                    raise _Interrupted()
                if snap.stat is None:
                    try:
                        os.link(
                            _STAGE_NAME,
                            target_name,
                            src_dir_fd=stage_fd,
                            dst_dir_fd=target_dir_fd,
                            follow_symlinks=False,
                        )
                    except FileExistsError:
                        raise ConfigChanged(str(target))
                    published = True
                    if _term_signal_pending():
                        raise _Interrupted()
                    _fsync_dir_fd(target_dir_fd)
                    if _term_signal_pending():
                        raise _Interrupted()
                    committed = True
                else:
                    try:
                        pre_st = os.lstat(target_name, dir_fd=target_dir_fd)
                    except FileNotFoundError:
                        raise ConfigChanged(str(target))
                    if not snap.entry.matches(pre_st, strict=True):
                        raise ConfigChanged(str(target))
                    if _term_signal_pending():
                        raise _Interrupted()

                    try:
                        _exchange(stage_fd, _STAGE_NAME, target_dir_fd, target_name)
                    except FileNotFoundError:
                        raise ConfigChanged(str(target))
                    except OSError as exc:
                        if exc.errno in _NO_EXCHANGE:
                            _fail(target, "its filesystem cannot swap files atomically (renameat2 RENAME_EXCHANGE)")
                        raise
                    swapped = True

                    displaced_st = os.lstat(_STAGE_NAME, dir_fd=stage_fd)
                    if not snap.entry.matches(displaced_st, strict=True):
                        _recover_live(stage_fd, target_dir_fd, target_name, staged)
                        recovered = True
                        raise ConfigChanged(str(target))

                    if _term_signal_pending():
                        _recover_live(stage_fd, target_dir_fd, target_name, staged)
                        recovered = True
                        raise _Interrupted()

                    _fsync_dir_fd(target_dir_fd)
                    committed = True
            except BaseException:
                if published and not committed:
                    try:
                        _withdraw_created_link(target_dir_fd, target_name, staged)
                    except BaseException:
                        pass
                if swapped and not committed and not recovered:
                    try:
                        _recover_live(stage_fd, target_dir_fd, target_name, staged)
                    except BaseException:
                        pass
                raise
            finally:
                _cleanup_stage()
    finally:
        _cleanup_stage()


def check_config(path, transform, attempts=5):
    """Build and validate the change to `path`, and prove it can be published, without writing it."""
    path = Path(path)
    for _ in range(attempts):
        snap = _Snapshot(_resolve(path))
        try:
            raw = snap.text()
            new_text = transform(raw)
            if new_text is not None and new_text != raw:
                _probe(snap)
            return
        except ConfigChanged:
            continue
        finally:
            snap.close()
    _fail(path, "kept changing while it was being checked")


def update_config(path, transform, attempts=5):
    """Rebuild the change from the current file and publish it, retrying if it is saved meanwhile."""
    path = Path(path)
    for _ in range(attempts):
        resolved = _resolve(path)
        snap = _Snapshot(resolved)
        try:
            raw = snap.text()
            new_text = transform(raw)
            if new_text is None or new_text == raw:
                return False
            if snap.dir_fd is None:
                resolved.parent.mkdir(parents=True, exist_ok=True)
                raise ConfigChanged(str(resolved))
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

    bar = data.get("bar")
    if bar is not None and not isinstance(bar, dict):
        raise SystemExit(f"Refusing to modify {shell_path}: 'bar' must be a JSON object")
    layout = bar.get("layout", {}) if isinstance(bar, dict) else {}
    if not isinstance(layout, dict):
        raise SystemExit(f"Refusing to modify {shell_path}: 'bar.layout' must be a JSON object")

    changed = False
    for sec in ("left", "centerBegin", "center", "centerEnd", "right", "tray"):
        entries = layout.get(sec)
        if not isinstance(entries, list):
            continue
        new_entries = []
        for item in entries:
            if entry_id(item) == "hex.panel":
                changed = True
                if restore:
                    new_entries.append({"id": "superwhisper.panel"})
                continue
            if entry_id(item) == "omarchy.tray" and isinstance(item, dict) and isinstance(item.get("hidden"), list):
                if "hex" in item["hidden"]:
                    changed = True
                    item["hidden"] = [x for x in item["hidden"] if x != "hex"]
            new_entries.append(item)
        layout[sec] = new_entries

    if not changed:
        return None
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

if (( RESTORE_SUPERWHISPER )); then
  echo "==> Switching Omarchy's dictation backend to Superwhisper"
  if ! omarchy-install-dictation-superwhisper --background; then
    echo "Could not switch dictation to Superwhisper; Hex integration left installed." >&2
    exit 1
  fi
elif [[ -e $DICTATION_DEFAULT ]]; then
  mkdir -p "${DICTATION_DEFAULT%/*}"
  exec 9> "$DICTATION_DEFAULT.lock"
  if ! flock -w 5 9; then
    echo "Dictation is busy; try again." >&2
    exit 1
  fi
  locked_backend=""
  if [[ -s $DICTATION_DEFAULT ]]; then
    read -r locked_backend < "$DICTATION_DEFAULT" || true
  fi
  if [[ $locked_backend == "hex" ]]; then
    echo "==> Clearing Hex as Omarchy's default dictation backend"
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
