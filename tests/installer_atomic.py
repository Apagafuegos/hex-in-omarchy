#!/usr/bin/env python3
"""Regression tests for staged, validated, atomic config updates in installer scripts."""

from __future__ import annotations

import errno
import json
import os
import shutil
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
INSTALL_SH = ROOT / "scripts" / "install.sh"
UNINSTALL_SH = ROOT / "scripts" / "uninstall.sh"
ACTIVATE_BIN = ROOT / "bin" / "omarchy-install-dictation-hex"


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


def make_stub_bin(bin_dir: Path, name: str, body: str = "#!/usr/bin/env bash\nexit 0\n") -> None:
    target = bin_dir / name
    target.write_text(body, encoding="utf-8")
    target.chmod(target.stat().st_mode | stat.S_IEXEC)


HEX_STUB = """#!/usr/bin/env bash
# Records every call; keeps a fake Launch at Login state in $HEX_LOGIN_FILE.
printf '%s\\n' "$*" >> "$HEX_LOG"
if [[ $1 == dictation && ${2:-} == cancel ]]; then
  [[ -n ${HEX_ON_CANCEL:-} ]] && eval "$HEX_ON_CANCEL"
  exit "${HEX_CANCEL_EXIT:-0}"
fi
if [[ $1 == launch-at-login ]]; then
  if [[ ${2:-} == on || ${2:-} == off ]]; then
    [[ -n ${HEX_LOGIN_SET_EXIT:-} ]] && exit "$HEX_LOGIN_SET_EXIT"
    printf '%s\\n' "$2" > "$HEX_LOGIN_FILE"
  else
    state=$(cat "$HEX_LOGIN_FILE" 2>/dev/null || echo off)
    printf '{"version":4,"status":"done","message":"Launch at login is %s","changed":false}\\n' "$state"
  fi
fi
exit 0
"""


def hex_calls(env: dict[str, str]) -> list[str]:
    log = Path(env["HEX_LOG"])
    return log.read_text(encoding="utf-8").splitlines() if log.exists() else []


def seed_installed(env: dict[str, str], login_before: str = "off") -> Path:
    """Run the real installer (with activation) into an isolated home; return the config dir."""
    cfg = Path(env["XDG_CONFIG_HOME"])
    (cfg / "omarchy").mkdir(parents=True, exist_ok=True)
    (cfg / "omarchy" / "shell.json").write_text(
        json.dumps({"bar": {"layout": {"right": [{"id": "omarchy.tray"}, {"id": "omarchy.audio"}]}}}, indent=2) + "\n",
        encoding="utf-8",
    )
    Path(env["HEX_LOGIN_FILE"]).write_text(login_before + "\n", encoding="utf-8")
    proc = subprocess.run([str(INSTALL_SH)], env=env, capture_output=True, text=True, check=False)
    assert proc.returncode == 0, f"install.sh failed:\n{proc.stdout}\n{proc.stderr}"
    assert Path(env["HEX_LOGIN_FILE"]).read_text(encoding="utf-8").strip() == "on"
    Path(env["HEX_LOG"]).unlink(missing_ok=True)
    return cfg


def assert_still_installed(env: dict[str, str], cfg: Path, hex_untouched: bool = True) -> None:
    local_bin = Path(env["HOME"]) / ".local" / "bin"
    assert (local_bin / "omarchy-dictation-hex").is_file(), "adapter removed before validation succeeded"
    assert (local_bin / "omarchy-install-dictation-hex").is_file()
    assert (cfg / "omarchy" / "plugins" / "hex.panel").is_dir()
    assert (cfg / "omarchy" / "defaults" / "dictation").read_text(encoding="utf-8") == "hex\n"
    if hex_untouched:
        assert not any("launch-at-login" in c for c in hex_calls(env)), "Hex state changed before validation succeeded"


def isolated_env(tmp: Path) -> dict[str, str]:
    fake_bin = tmp / "fake-bin"
    fake_bin.mkdir(parents=True, exist_ok=True)
    make_stub_bin(fake_bin, "hex", HEX_STUB)
    make_stub_bin(fake_bin, "omarchy-shell")
    make_stub_bin(fake_bin, "omarchy-restart-hyprctl")
    make_stub_bin(fake_bin, "hyprctl")
    make_stub_bin(fake_bin, "omarchy-notification-send")
    make_stub_bin(fake_bin, "omarchy-plugin-validate")
    # Put fake_bin ahead of standard PATH (keep coreutils/python3/bash, omit real omarchy-* commands)
    clean_path = f"{fake_bin}:{tmp / 'home' / '.local' / 'bin'}:/usr/local/bin:/usr/bin:/bin"
    return {
        "HOME": str(tmp / "home"),
        "XDG_CONFIG_HOME": str(tmp / "config"),
        "XDG_STATE_HOME": str(tmp / "state"),
        "PATH": clean_path,
        "HEX_LOG": str(tmp / "hex.log"),
        "HEX_LOGIN_FILE": str(tmp / "hex-login"),
    }


def load_safe_publish() -> dict:
    """Load the shared safe-publish helper (as embedded in uninstall.sh) into a namespace."""
    src = UNINSTALL_SH.read_text(encoding="utf-8")
    start = src.index("# >>> safe-publish")
    block = src[start:src.index("# <<< safe-publish", start)]
    ns: dict = {"__name__": "safe_publish"}
    exec(compile(block, "safe-publish", "exec"), ns)
    return ns


def leftovers(directory: Path) -> list[Path]:
    return sorted(list(directory.glob(".*.tmp")) + list(directory.glob(".*.stage.*")))


def acl_text(p: Path) -> str:
    return subprocess.run(["getfacl", "-cp", str(p)], capture_output=True, text=True, check=True).stdout


def add_key(key: str):
    """A transform that adds `key` to a JSON object, like the installers' edits do."""
    def transform(raw):
        data = json.loads(raw)
        data[key] = True
        return json.dumps(data) + "\n"
    return transform


def main() -> int:
    checks = 0

    # 1. Static check: no script truncates live config files directly with .write_text or > "$MENU_EXT".
    for script in (INSTALL_SH, UNINSTALL_SH, ACTIVATE_BIN):
        src = script.read_text(encoding="utf-8")
        assert ".write_text(" not in src, f"{script.name} must not call .write_text() directly on live configs"
        assert '> "$MENU_EXT"' not in src, f"{script.name} must not truncate live $MENU_EXT via shell redirection"
        assert '> "$SHELL_JSON"' not in src, f"{script.name} must not truncate live $SHELL_JSON via shell redirection"
        assert "_RENAME_EXCHANGE" in src, f"{script.name} must publish staged replacements with an atomic exchange"
        assert "os.fsync(" in src, f"{script.name} must fsync staged replacements before publishing them"
    checks += 1

    # 2. Fresh install (missing menu extension) creates valid JSONC, updates shell.json, sets dictation default atomically.
    with tempfile.TemporaryDirectory(prefix="hex-installer-test-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = Path(env["XDG_CONFIG_HOME"])
        (cfg / "omarchy").mkdir(parents=True, exist_ok=True)
        shell_json = cfg / "omarchy" / "shell.json"
        shell_json.write_text(
            json.dumps(
                {
                    "version": 1,
                    "bar": {
                        "layout": {
                            "right": [
                                {"id": "omarchy.tray"},
                                {"id": "superwhisper.panel"},
                                {"id": "omarchy.audio"},
                            ]
                        }
                    },
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        shell_json.chmod(0o600)

        proc = subprocess.run([str(INSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"install.sh failed:\n{proc.stdout}\n{proc.stderr}"

        menu_ext = cfg / "omarchy" / "extensions" / "omarchy-menu.jsonc"
        assert menu_ext.is_file()
        menu_parsed = json.loads(strip_jsonc(menu_ext.read_text(encoding="utf-8")))
        assert "setup.default.dictation.hex" in menu_parsed

        shell_parsed = json.loads(shell_json.read_text(encoding="utf-8"))
        right = shell_parsed["bar"]["layout"]["right"]
        assert [x["id"] for x in right] == ["omarchy.tray", "hex.panel", "omarchy.audio"]
        assert "hex" in right[0]["hidden"]
        assert stat.S_IMODE(shell_json.stat().st_mode) == 0o600

        defaults_file = cfg / "omarchy" / "defaults" / "dictation"
        assert defaults_file.read_text(encoding="utf-8") == "hex\n"

        # No leftover temp files
        assert not list(shell_json.parent.glob("*.tmp"))
        assert not list(menu_ext.parent.glob("*.tmp"))
        checks += 1

        # 3. Uninstall removes hex.panel, tray hidden entry, and menu entry cleanly, leaving valid JSON/JSONC.
        proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"

        shell_after = json.loads(shell_json.read_text(encoding="utf-8"))
        right_after = shell_after["bar"]["layout"]["right"]
        assert [x["id"] for x in right_after] == ["omarchy.tray", "omarchy.audio"]
        assert "hex" not in right_after[0]["hidden"]

        menu_after = json.loads(strip_jsonc(menu_ext.read_text(encoding="utf-8")))
        assert "setup.default.dictation.hex" not in menu_after
        assert not list(shell_json.parent.glob("*.tmp"))
        assert not list(menu_ext.parent.glob("*.tmp"))
        checks += 1

    # 4. Existing JSONC with existing entries + trailing comments inserts cleanly with a comma in the right spot.
    with tempfile.TemporaryDirectory(prefix="hex-installer-jsonc-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = Path(env["XDG_CONFIG_HOME"])
        menu_ext = cfg / "omarchy" / "extensions" / "omarchy-menu.jsonc"
        menu_ext.parent.mkdir(parents=True, exist_ok=True)
        menu_ext.write_text(
            '{\n'
            '  // User entry with URL inside string\n'
            '  "personal.docs": {"label": "Docs", "action": "xdg-open https://example.com"}\n'
            '  // Trailing comment before closing brace\n'
            '}\n',
            encoding="utf-8",
        )

        proc = subprocess.run([str(INSTALL_SH), "--no-activate"], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"install.sh --no-activate failed:\n{proc.stdout}\n{proc.stderr}"
        parsed = json.loads(strip_jsonc(menu_ext.read_text(encoding="utf-8")))
        assert "personal.docs" in parsed
        assert "setup.default.dictation.hex" in parsed
        checks += 1

    # 5. Corrupted menu extension fails cleanly WITHOUT truncating or modifying the live file.
    with tempfile.TemporaryDirectory(prefix="hex-installer-bad-menu-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = Path(env["XDG_CONFIG_HOME"])
        menu_ext = cfg / "omarchy" / "extensions" / "omarchy-menu.jsonc"
        menu_ext.parent.mkdir(parents=True, exist_ok=True)
        bad_content = '{\n  "broken": [1, 2,\n'
        menu_ext.write_text(bad_content, encoding="utf-8")

        proc = subprocess.run([str(INSTALL_SH), "--no-activate"], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode != 0, "install.sh should fail on invalid menu JSONC"
        assert menu_ext.read_text(encoding="utf-8") == bad_content
        assert not list(menu_ext.parent.glob("*.tmp"))
        assert not list(menu_ext.parent.glob("*.bak.*"))
        checks += 1

    # 6. Corrupted shell.json fails cleanly WITHOUT truncating or modifying the live file.
    with tempfile.TemporaryDirectory(prefix="hex-installer-bad-shell-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = Path(env["XDG_CONFIG_HOME"])
        shell_json = cfg / "omarchy" / "shell.json"
        shell_json.parent.mkdir(parents=True, exist_ok=True)
        bad_shell = '{"bar": {broken'
        shell_json.write_text(bad_shell, encoding="utf-8")

        proc = subprocess.run([str(ACTIVATE_BIN), "--background"], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode != 0, "omarchy-install-dictation-hex should fail on invalid shell.json"
        assert shell_json.read_text(encoding="utf-8") == bad_shell
        assert not list(shell_json.parent.glob("*.tmp"))
        assert not list(shell_json.parent.glob("*.bak.*"))
        checks += 1

    # 7. Uninstall with an invalid shell.json or menu extension changes NOTHING:
    #    adapters, plugin, default backend and Hex settings all stay in place.
    for broken in ("shell", "menu"):
        with tempfile.TemporaryDirectory(prefix=f"hex-uninstall-bad-{broken}-") as raw_tmp:
            tmp = Path(raw_tmp)
            env = isolated_env(tmp)
            cfg = seed_installed(env)
            if broken == "shell":
                target = cfg / "omarchy" / "shell.json"
                bad = '{"bar": {broken'
            else:
                target = cfg / "omarchy" / "extensions" / "omarchy-menu.jsonc"
                bad = '{\n  "setup.default.dictation.hex": {"label": "Hex"},\n  "broken": [1,\n'
            target.write_text(bad, encoding="utf-8")
            proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
            assert proc.returncode != 0, f"uninstall.sh should refuse invalid {broken} config"
            assert target.read_text(encoding="utf-8") == bad
            assert_still_installed(env, cfg)
            assert not list(target.parent.glob("*.tmp")), "staged temp files must be cleaned up"
    checks += 1

    # 8. Uninstall hands dictation off from Hex before removing the adapters:
    #    active capture discarded, default cleared, Launch at Login restored.
    for login_before in ("off", "on"):
        with tempfile.TemporaryDirectory(prefix=f"hex-uninstall-handoff-{login_before}-") as raw_tmp:
            tmp = Path(raw_tmp)
            env = isolated_env(tmp)
            cfg = seed_installed(env, login_before)
            proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
            assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
            calls = hex_calls(env)
            assert "dictation cancel" in calls, calls
            assert f"launch-at-login {login_before}" in calls, calls
            assert Path(env["HEX_LOGIN_FILE"]).read_text(encoding="utf-8").strip() == login_before
            assert not (cfg / "omarchy" / "defaults" / "dictation").exists(), "default backend still points at Hex"
            assert not (Path(env["XDG_STATE_HOME"]) / "hex-omarchy").exists()
            local_bin = Path(env["HOME"]) / ".local" / "bin"
            assert not (local_bin / "omarchy-dictation-hex").exists()
            assert not (cfg / "omarchy" / "plugins" / "hex.panel").exists()
    checks += 1

    # 9. --restore-superwhisper switches the backend while the Hex adapter still exists,
    #    and a failed switch leaves the Hex integration fully installed.
    for outcome in ("ok", "fail"):
        with tempfile.TemporaryDirectory(prefix=f"hex-uninstall-restore-{outcome}-") as raw_tmp:
            tmp = Path(raw_tmp)
            env = isolated_env(tmp)
            cfg = seed_installed(env)
            probe = tmp / "adapter-present-during-switch"
            make_stub_bin(
                tmp / "fake-bin",
                "omarchy-install-dictation-superwhisper",
                "#!/usr/bin/env bash\n"
                f'[[ -x "$HOME/.local/bin/omarchy-dictation-hex" ]] && touch "{probe}"\n'
                + ('printf "superwhisper\\n" > "$XDG_CONFIG_HOME/omarchy/defaults/dictation"\nexit 0\n'
                   if outcome == "ok" else "exit 1\n"),
            )
            proc = subprocess.run(
                [str(UNINSTALL_SH), "--restore-superwhisper"], env=env, capture_output=True, text=True, check=False
            )
            assert probe.exists(), "Superwhisper switch must run before the Hex adapter is removed"
            if outcome == "ok":
                assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
                default = (cfg / "omarchy" / "defaults" / "dictation").read_text(encoding="utf-8")
                assert default == "superwhisper\n"
                shell_after = json.loads((cfg / "omarchy" / "shell.json").read_text(encoding="utf-8"))
                assert {"id": "superwhisper.panel"} in shell_after["bar"]["layout"]["right"]
                assert not (Path(env["HOME"]) / ".local" / "bin" / "omarchy-dictation-hex").exists()
            else:
                assert proc.returncode != 0
                assert_still_installed(env, cfg, hex_untouched=False)
                shell_after = json.loads((cfg / "omarchy" / "shell.json").read_text(encoding="utf-8"))
                assert {"id": "hex.panel"} in shell_after["bar"]["layout"]["right"]
                assert not list((cfg / "omarchy").glob("*.tmp"))
    checks += 1

    # 10. A failed capture cancellation stops the uninstall before any change;
    #     exit 3 (Hex not running) is treated as "nothing to cancel".
    for cancel_exit, should_pass in ((1, False), (3, True)):
        with tempfile.TemporaryDirectory(prefix=f"hex-uninstall-cancel-{cancel_exit}-") as raw_tmp:
            tmp = Path(raw_tmp)
            env = isolated_env(tmp)
            cfg = seed_installed(env)
            env["HEX_CANCEL_EXIT"] = str(cancel_exit)
            proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
            if should_pass:
                assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
                assert not (Path(env["HOME"]) / ".local" / "bin" / "omarchy-dictation-hex").exists()
            else:
                assert proc.returncode != 0, "uninstall.sh must stop when the active capture cannot be cancelled"
                assert_still_installed(env, cfg)
                assert (Path(env["XDG_STATE_HOME"]) / "hex-omarchy" / "launch-at-login.before").is_file()
    checks += 1

    # 11. A failed Launch at Login restore stops the uninstall and KEEPS the saved
    #     state, so re-running restores the right value.
    with tempfile.TemporaryDirectory(prefix="hex-uninstall-login-fail-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = seed_installed(env, "on")
        state = Path(env["XDG_STATE_HOME"]) / "hex-omarchy" / "launch-at-login.before"
        env["HEX_LOGIN_SET_EXIT"] = "1"
        proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode != 0, "uninstall.sh must stop when Launch at Login cannot be restored"
        assert state.read_text(encoding="utf-8") == "on\n", "saved Launch at Login state was discarded"
        local_bin = Path(env["HOME"]) / ".local" / "bin"
        assert (local_bin / "omarchy-dictation-hex").is_file()
        assert (cfg / "omarchy" / "defaults" / "dictation").read_text(encoding="utf-8") == "hex\n"
        shell_now = json.loads((cfg / "omarchy" / "shell.json").read_text(encoding="utf-8"))
        assert {"id": "hex.panel"} in shell_now["bar"]["layout"]["right"]

        del env["HEX_LOGIN_SET_EXIT"]
        proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"re-run failed:\n{proc.stdout}\n{proc.stderr}"
        assert Path(env["HEX_LOGIN_FILE"]).read_text(encoding="utf-8").strip() == "on"
        assert not state.exists()
    checks += 1

    # 12. Edits made to shared configs after validation are preserved, not
    #     overwritten by an earlier snapshot.
    with tempfile.TemporaryDirectory(prefix="hex-uninstall-concurrent-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = seed_installed(env)
        shell_json = cfg / "omarchy" / "shell.json"
        menu_ext = cfg / "omarchy" / "extensions" / "omarchy-menu.jsonc"
        # Simulate another tool editing both files while dictation is handed off.
        env["HEX_ON_CANCEL"] = (
            f"python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d[\"userEdit\"]=1; "
            f"open(p,\"w\").write(json.dumps(d))' {shell_json}; "
            f"sed -i 's|^{{|{{\\n  \"user.added\": {{\"label\": \"Mine\"}},|' {menu_ext}"
        )
        proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
        shell_after = json.loads(shell_json.read_text(encoding="utf-8"))
        assert shell_after.get("userEdit") == 1, "concurrent shell.json edit was overwritten"
        assert "hex.panel" not in json.dumps(shell_after)
        menu_after = json.loads(strip_jsonc(menu_ext.read_text(encoding="utf-8")))
        assert "user.added" in menu_after, "concurrent menu edit was overwritten"
        assert "setup.default.dictation.hex" not in menu_after
    checks += 1

    # 13. Replacements and backups stay strictly private (owner-only, no
    #     group/other bits, no access ACL), never widening or retaining earlier
    #     group/ACL permissions.
    if shutil.which("setfacl") and shutil.which("getfacl"):
        groups = [g for g in os.getgroups() if g != os.getgid()]
        with tempfile.TemporaryDirectory(prefix="hex-uninstall-acl-") as raw_tmp:
            tmp = Path(raw_tmp)
            env = isolated_env(tmp)
            cfg = seed_installed(env)
            shell_json = cfg / "omarchy" / "shell.json"
            if groups:
                os.chown(shell_json, -1, groups[0])
            shell_json.chmod(0o640)
            subprocess.run(["setfacl", "-m", "u:root:r", str(shell_json)], check=True)

            def assert_strictly_private(p: Path) -> None:
                st = p.stat()
                assert (stat.S_IMODE(st.st_mode) & 0o077) == 0, f"{p} has group/other bits: {oct(stat.S_IMODE(st.st_mode))}"
                assert st.st_gid == os.getegid(), f"{p} retained non-primary gid {st.st_gid}"
                try:
                    os.getxattr(p, "system.posix_acl_access")
                    raise AssertionError(f"{p} retained an access ACL: {acl_text(p)}")
                except OSError as exc:
                    assert exc.errno in (errno.ENODATA, errno.ENOTSUP, errno.EOPNOTSUPP), exc

            old_backups = set(shell_json.parent.glob("shell.json.bak.*"))
            proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
            assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
            assert "hex.panel" not in shell_json.read_text(encoding="utf-8")
            assert_strictly_private(shell_json)
            backups = set(shell_json.parent.glob("shell.json.bak.*")) - old_backups
            assert len(backups) == 1, backups
            for b in backups:
                assert_strictly_private(b)
            assert old_backups <= set(shell_json.parent.glob("shell.json.bak.*")), "earlier backup overwritten"
        checks += 1


    sp = load_safe_publish()
    has_acl_tools = bool(shutil.which("setfacl") and shutil.which("getfacl"))

    # 15. Staging, the published replacement, and the visible backup ALL stay
    #     strictly private (owner-only <= 0600, no ACL, staged inside a 0700
    #     dir with no ACL) — even under a widening directory default ACL, and
    #     owner read-only (0400) is never widened to 0600.
    if has_acl_tools:
        groups = [g for g in os.getgroups() if g != os.getgid()]
        for live_mode, live_acl in ((0o640, True), (0o640, False), (0o440, True)):
            with tempfile.TemporaryDirectory(prefix="hex-safe-publish-private-") as raw_tmp:
                tmp = Path(raw_tmp)
                live = tmp / "shell.json"
                live.write_text('{"a": 1}\n', encoding="utf-8")
                if groups:
                    os.chown(live, -1, groups[0])
                live.chmod(live_mode)
                if live_acl:
                    subprocess.run(["setfacl", "-m", "u:root:r,g::-", str(live)], check=True)
                # A default ACL that a careless stage would inherit and widen.
                subprocess.run(["setfacl", "-d", "-m", "u:root:rwx,g::rwx,o::rwx", str(tmp)], check=True)
                orig_ino = live.stat().st_ino
                want_mode = live_mode & 0o600

                write_states = []
                exchange_states = []
                real_write_all = sp["_write_all"]
                real_exchange = sp["_exchange"]

                def _has_acl(fd_or_path) -> bool:
                    try:
                        os.getxattr(fd_or_path, "system.posix_acl_access")
                        return True
                    except OSError as exc:
                        if exc.errno in (errno.ENODATA, errno.ENOTSUP, errno.EOPNOTSUPP):
                            return False
                        raise

                def checked_write_all(fd, data, _real=real_write_all, _seen=write_states, _tmp=tmp):
                    st = os.fstat(fd)
                    stage_dirs = list(_tmp.glob(".shell.json.stage.*"))
                    assert len(stage_dirs) == 1, f"expected private staging dir: {stage_dirs}"
                    dst = stage_dirs[0].stat()
                    _seen.append((stat.S_IMODE(st.st_mode), _has_acl(fd), stat.S_IMODE(dst.st_mode), _has_acl(stage_dirs[0])))
                    _real(fd, data)

                def checked_exchange(dir_fd_a, name_a, dir_fd_b, name_b, _real=real_exchange, _seen=exchange_states):
                    st_a = os.lstat(name_a, dir_fd=dir_fd_a)
                    st_dir = os.fstat(dir_fd_a)
                    fd_check = os.open(name_a, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd_a)
                    try:
                        has_file_acl = _has_acl(fd_check)
                    finally:
                        os.close(fd_check)
                    _seen.append((stat.S_IMODE(st_a.st_mode), has_file_acl, stat.S_IMODE(st_dir.st_mode), _has_acl(dir_fd_a)))
                    _real(dir_fd_a, name_a, dir_fd_b, name_b)

                sp["_write_all"] = checked_write_all
                sp["_exchange"] = checked_exchange
                try:
                    assert sp["update_config"](live, add_key("b")) is True
                finally:
                    sp["_write_all"] = real_write_all
                    sp["_exchange"] = real_exchange
                assert write_states and all(s == (0o600, False, 0o700, False) for s in write_states), write_states
                assert exchange_states and all(s == (want_mode, False, 0o700, False) for s in exchange_states), exchange_states
                assert json.loads(live.read_text(encoding="utf-8")) == {"a": 1, "b": True}
                assert stat.S_IMODE(live.stat().st_mode) == want_mode, oct(live.stat().st_mode)
                assert not _has_acl(live), acl_text(live)
                backups = list(tmp.glob("shell.json.bak.*"))
                assert len(backups) == 1
                assert backups[0].stat().st_ino != orig_ino, "backup must be copied into a fresh private inode"
                assert stat.S_IMODE(backups[0].stat().st_mode) == want_mode, oct(backups[0].stat().st_mode)
                assert not _has_acl(backups[0]), acl_text(backups[0])
                assert not leftovers(tmp)
        checks += 1

    # 16. An ACL that cannot be read (or reproduced) fails closed: nothing changes.
    with tempfile.TemporaryDirectory(prefix="hex-safe-publish-acl-error-") as raw_tmp:
        tmp = Path(raw_tmp)
        live = tmp / "shell.json"
        live.write_text('{"a": 1}\n', encoding="utf-8")
        live.chmod(0o640)
        before_stat = live.stat()
        real_getxattr = os.getxattr
        real_fchown = os.fchown

        def failing_getxattr(*args, **kwargs):
            raise OSError(errno.EIO, os.strerror(errno.EIO))

        for broken in ("read", "set"):
            if broken == "read":
                os.getxattr = failing_getxattr
            else:
                def failing_fchown(*args, **kwargs):
                    raise OSError(errno.EPERM, os.strerror(errno.EPERM))
                os.fchown = failing_fchown
            try:
                for fn in ("check_config", "update_config"):
                    try:
                        sp[fn](live, add_key("b"))
                    except SystemExit as exc:
                        assert "left untouched" in str(exc), exc
                    else:
                        raise AssertionError(f"{fn} must refuse when access cannot be {broken}")
            finally:
                os.getxattr = real_getxattr
                os.fchown = real_fchown
            assert live.read_text(encoding="utf-8") == '{"a": 1}\n'
            assert live.stat().st_ino == before_stat.st_ino
            assert not leftovers(tmp) and not list(tmp.glob("*.bak.*"))
    checks += 1

    # 17. A save that lands between reading the file and swapping it in is never
    #     lost: whether it replaces the file (editors, the Omarchy shell) or
    #     rewrites it in place, the swap is undone and the change is rebuilt
    #     from that save. If a still newer save also lands, both are kept.
    for style in ("rename", "in-place", "double"):
        with tempfile.TemporaryDirectory(prefix=f"hex-safe-publish-race-{style}-") as raw_tmp:
            tmp = Path(raw_tmp)
            live = tmp / "shell.json"
            live.write_text('{"a": 1}\n', encoding="utf-8")
            real_exchange = sp["_exchange"]
            calls = []

            def save(text, how):
                if how == "rename":
                    side = tmp / "editor-save"
                    side.write_text(text, encoding="utf-8")
                    os.replace(side, live)
                else:
                    with open(live, "r+", encoding="utf-8") as fh:
                        fh.write(text)
                        fh.truncate()

            def racing_exchange(da, na, db, nb, _real=real_exchange, _calls=calls, _style=style):
                _calls.append((da, na, db, nb))
                if len(_calls) == 1:
                    save('{"a": 1, "user": 1}\n', "in-place" if _style == "in-place" else "rename")
                _real(da, na, db, nb)
                if len(_calls) == 1 and _style == "double":
                    save('{"a": 1, "user": 2}\n', "rename")

            sp["_exchange"] = racing_exchange
            try:
                assert sp["update_config"](live, add_key("hex")) is True
            finally:
                sp["_exchange"] = real_exchange
            final = json.loads(live.read_text(encoding="utf-8"))
            expected_user = 2 if style == "double" else 1
            assert final == {"a": 1, "user": expected_user, "hex": True}, (style, final)
            kept = [json.loads(b.read_text(encoding="utf-8")) for b in tmp.glob("shell.json.bak.*")]
            if style == "double":
                assert {"a": 1, "user": 1} in kept, f"interrupted save discarded: {kept}"
            assert not leftovers(tmp), leftovers(tmp)
    checks += 1

    # 18. A symlinked config (dotfiles) stays a symlink; its target is updated
    #     and keeps its access, end to end through install and uninstall.
    with tempfile.TemporaryDirectory(prefix="hex-installer-symlink-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = Path(env["XDG_CONFIG_HOME"])
        dotfiles = tmp / "dotfiles"
        dotfiles.mkdir()
        real_shell = dotfiles / "shell.json"
        real_shell.write_text(json.dumps({"version": 1, "bar": {"layout": {"right": [{"id": "omarchy.tray"}]}}}) + "\n")
        real_shell.chmod(0o600)
        real_menu = dotfiles / "omarchy-menu.jsonc"
        real_menu.write_text('{\n  // mine\n}\n', encoding="utf-8")
        (cfg / "omarchy" / "extensions").mkdir(parents=True)
        shell_link = cfg / "omarchy" / "shell.json"
        menu_link = cfg / "omarchy" / "extensions" / "omarchy-menu.jsonc"
        shell_link.symlink_to(real_shell)
        menu_link.symlink_to(real_menu)

        proc = subprocess.run([str(INSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"install.sh failed:\n{proc.stdout}\n{proc.stderr}"
        assert shell_link.is_symlink() and menu_link.is_symlink(), "install replaced a symlink"
        assert "hex.panel" in real_shell.read_text(encoding="utf-8")
        assert "setup.default.dictation.hex" in real_menu.read_text(encoding="utf-8")
        assert stat.S_IMODE(real_shell.stat().st_mode) == 0o600

        proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
        assert shell_link.is_symlink() and menu_link.is_symlink(), "uninstall replaced a symlink"
        assert shell_link.resolve() == real_shell.resolve() and menu_link.resolve() == real_menu.resolve()
        assert "hex.panel" not in real_shell.read_text(encoding="utf-8")
        assert "setup.default.dictation.hex" not in real_menu.read_text(encoding="utf-8")
        assert "// mine" in real_menu.read_text(encoding="utf-8")
        assert not leftovers(dotfiles) and not leftovers(cfg / "omarchy")
        assert not list((cfg / "omarchy").glob("*.bak.*")), "backups belong next to the real file"
    checks += 1

    # 19. A config that cannot be replaced without breaking something (a hard
    #     link, or a filesystem without atomic exchange) stops the uninstall
    #     before anything changes.
    for problem in ("hardlink", "no-exchange"):
        with tempfile.TemporaryDirectory(prefix=f"hex-uninstall-{problem}-") as raw_tmp:
            tmp = Path(raw_tmp)
            env = isolated_env(tmp)
            cfg = seed_installed(env)
            shell_json = cfg / "omarchy" / "shell.json"
            before = shell_json.read_text(encoding="utf-8")
            if problem == "hardlink":
                os.link(shell_json, tmp / "dotfiles-copy.json")
            else:
                # Make every renameat2 exchange fail as on a filesystem without support.
                shim = tmp / "no_exchange"
                shim.mkdir()
                (shim / "sitecustomize.py").write_text(
                    "import ctypes\n"
                    "class _Libc:\n"
                    "    def __init__(self, *a, **k): pass\n"
                    "    renameat2 = None\n"
                    "ctypes.CDLL = _Libc\n",
                    encoding="utf-8",
                )
                env["PYTHONPATH"] = str(shim)
            proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
            assert proc.returncode != 0, f"uninstall.sh must refuse ({problem})"
            assert "left untouched" in proc.stderr, proc.stderr
            assert shell_json.read_text(encoding="utf-8") == before
            assert_still_installed(env, cfg)
            assert not leftovers(cfg / "omarchy")
    checks += 1

    # 20. Access tightened on the live file — during staging, right before the
    #     atomic exchange, OR right after the atomic exchange — is never undone,
    #     staged bytes are never readable under the earlier broader mode or ACL,
    #     and the visible backup never retains the withdrawn access.
    restrictions = ["mode"] + (["acl"] if has_acl_tools else [])
    for timing in ("staging", "pre-exchange", "post-exchange"):
        for restriction in restrictions:
            with tempfile.TemporaryDirectory(prefix=f"hex-safe-publish-restrict-{timing}-{restriction}-") as raw_tmp:
                tmp = Path(raw_tmp)
                live = tmp / "shell.json"
                live.write_text('{"a": 1}\n', encoding="utf-8")
                live.chmod(0o644)
                if restriction == "acl":
                    subprocess.run(["setfacl", "-m", "u:root:r", str(live)], check=True)
                real_write_all = sp["_write_all"]
                real_exchange = sp["_exchange"]
                fired = []
                exposed = []

                def tighten(_r=restriction, _live=live):
                    if _r == "mode":
                        _live.chmod(0o400)
                    else:
                        subprocess.run(["setfacl", "-x", "u:root", str(_live)], check=True)

                def check_not_exposed(fd_check, _exposed=exposed):
                    st = os.fstat(fd_check)
                    if stat.S_IMODE(st.st_mode) & 0o077:
                        _exposed.append(f"mode={oct(stat.S_IMODE(st.st_mode))}")
                    try:
                        os.getxattr(fd_check, "system.posix_acl_access")
                        _exposed.append("has_acl")
                    except OSError as exc:
                        if exc.errno not in (errno.ENODATA, errno.ENOTSUP, errno.EOPNOTSUPP):
                            raise

                def restricting_write_all(fd, data, _real=real_write_all, _fired=fired, _timing=timing):
                    if _timing == "staging" and not _fired:
                        _fired.append(True)
                        tighten()
                    check_not_exposed(fd)
                    _real(fd, data)

                def restricting_exchange(da, na, db, nb, _real=real_exchange, _fired=fired, _timing=timing):
                    if _timing == "pre-exchange" and not _fired:
                        _fired.append(True)
                        tighten()
                        fd_check = os.open(na, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=da)
                        try:
                            check_not_exposed(fd_check)
                        finally:
                            os.close(fd_check)
                    _real(da, na, db, nb)
                    if _timing == "post-exchange" and not _fired:
                        _fired.append(True)
                        tighten()

                sp["_write_all"] = restricting_write_all
                sp["_exchange"] = restricting_exchange
                try:
                    assert sp["update_config"](live, add_key("b")) is True
                finally:
                    sp["_write_all"] = real_write_all
                    sp["_exchange"] = real_exchange
                assert fired
                assert not exposed, f"staged bytes exposed under old access ({timing}/{restriction}): {exposed}"
                assert json.loads(live.read_text(encoding="utf-8")) == {"a": 1, "b": True}
                if restriction == "mode":
                    assert stat.S_IMODE(live.stat().st_mode) == 0o400, oct(live.stat().st_mode)
                else:
                    assert "user:root" not in acl_text(live), acl_text(live)
                    assert stat.S_IMODE(live.stat().st_mode) == 0o600, oct(live.stat().st_mode)
                backups = list(tmp.glob("shell.json.bak.*"))
                assert len(backups) == 1
                assert (stat.S_IMODE(backups[0].stat().st_mode) & 0o077) == 0, oct(backups[0].stat().st_mode)
                if has_acl_tools:
                    assert "user:root" not in acl_text(backups[0]), acl_text(backups[0])
                assert not leftovers(tmp), leftovers(tmp)
    checks += 1

    # 21. A save that lands while an interrupted publish is being rolled back is
    #     not moved away or hidden: the newest save ends up live (with the change
    #     rebuilt on top), the superseded one is kept as a backup, and no file is
    #     left under a temporary name.
    with tempfile.TemporaryDirectory(prefix="hex-safe-publish-rollback-race-") as raw_tmp:
        tmp = Path(raw_tmp)
        live = tmp / "shell.json"
        live.write_text('{"a": 1}\n', encoding="utf-8")
        real_exchange = sp["_exchange"]
        calls = []

        def rollback_racing_exchange(da, na, db, nb, _real=real_exchange, _calls=calls, _tmp=tmp, _live=live):
            _calls.append((da, na, db, nb))
            if len(_calls) in (1, 2):
                side = _tmp / "editor-save"
                side.write_text(json.dumps({"a": 1, "user": len(_calls)}) + "\n", encoding="utf-8")
                os.replace(side, _live)  # save 1 before the publish swap, save 2 before the rollback swap
            _real(da, na, db, nb)

        sp["_exchange"] = rollback_racing_exchange
        try:
            assert sp["update_config"](live, add_key("hex")) is True
        finally:
            sp["_exchange"] = real_exchange
        final = json.loads(live.read_text(encoding="utf-8"))
        assert final == {"a": 1, "user": 2, "hex": True}, final
        kept = [json.loads(b.read_text(encoding="utf-8")) for b in tmp.glob("shell.json.bak.*")]
        assert {"a": 1, "user": 1} in kept, kept
        assert not leftovers(tmp), leftovers(tmp)
    checks += 1

    # 22. If post-swap verification raises an error (e.g. EIO reading displaced
    #     file or ACL), the prior live revision is recovered back to the live
    #     path (NOT demoted to a backup while leaving the uncommitted revision live).
    for fail_kind in ("read_all", "read_acl"):
        with tempfile.TemporaryDirectory(prefix=f"hex-safe-publish-verify-err-{fail_kind}-") as raw_tmp:
            tmp = Path(raw_tmp)
            live = tmp / "shell.json"
            live.write_text('{"a": 1}\n', encoding="utf-8")
            live.chmod(0o640)
            orig_ino = live.stat().st_ino
            real_exchange = sp["_exchange"]
            real_read_all = sp["_read_all"]
            real_read_acl = sp["_read_acl"]
            exchanged = []
            tripped = []

            def tracking_exchange(da, na, db, nb, _real=real_exchange, _ex=exchanged):
                _ex.append(True)
                _real(da, na, db, nb)

            def failing_read_all(fd, _real=real_read_all, _ex=exchanged, _tr=tripped):
                if len(_ex) == 1 and not _tr:
                    _tr.append(True)
                    raise OSError(errno.EIO, os.strerror(errno.EIO))
                return _real(fd)

            def failing_read_acl(fd, label, strict=True, _real=real_read_acl, _ex=exchanged, _tr=tripped):
                if len(_ex) == 1 and strict and not _tr:
                    _tr.append(True)
                    raise OSError(errno.EIO, os.strerror(errno.EIO))
                return _real(fd, label, strict)

            sp["_exchange"] = tracking_exchange
            if fail_kind == "read_all":
                sp["_read_all"] = failing_read_all
            else:
                sp["_read_acl"] = failing_read_acl
            try:
                try:
                    sp["update_config"](live, add_key("b"))
                except (OSError, SystemExit):
                    pass
                else:
                    raise AssertionError(f"update_config must fail when post-swap {fail_kind} raises")
            finally:
                sp["_exchange"] = real_exchange
                sp["_read_all"] = real_read_all
                sp["_read_acl"] = real_read_acl
            assert tripped
            assert live.read_text(encoding="utf-8") == '{"a": 1}\n', "uncommitted revision left live after verify error"
            assert live.stat().st_ino == orig_ino, "prior live revision inode was not recovered"
            assert stat.S_IMODE(live.stat().st_mode) == 0o640
            assert not list(tmp.glob("*.bak.*")), "prior live revision was demoted to backup instead of recovered"
            assert not leftovers(tmp), leftovers(tmp)
    checks += 1

    # 23. If a termination signal (SIGINT or SIGTERM) arrives right after the
    #     exchange before verification completes, the signal is deferred until
    #     the prior live revision is swapped back into place and staging is cleaned up.
    with tempfile.TemporaryDirectory(prefix="hex-safe-publish-signal-") as raw_tmp:
        tmp = Path(raw_tmp)
        live = tmp / "shell.json"
        live.write_text('{"a": 1}\n', encoding="utf-8")
        live.chmod(0o640)
        orig_ino = live.stat().st_ino
        real_exchange = sp["_exchange"]
        signaled = []

        def interrupting_exchange(da, na, db, nb, _real=real_exchange, _sig=signaled):
            _real(da, na, db, nb)
            if not _sig:
                _sig.append(True)
                os.kill(os.getpid(), __import__("signal").SIGINT)

        sp["_exchange"] = interrupting_exchange
        try:
            try:
                sp["update_config"](live, add_key("b"))
            except KeyboardInterrupt:
                pass
            else:
                raise AssertionError("SIGINT during swap must interrupt update_config")
        finally:
            sp["_exchange"] = real_exchange
        assert signaled
        assert live.read_text(encoding="utf-8") == '{"a": 1}\n', "uncommitted revision left live after SIGINT"
        assert live.stat().st_ino == orig_ino, "prior live revision not recovered after SIGINT"
        assert not list(tmp.glob("*.bak.*")), "prior live revision demoted to backup after SIGINT"
        assert not leftovers(tmp), leftovers(tmp)

        # Also verify SIGTERM in a real subprocess.
        driver = tmp / "sigterm_driver.py"
        driver.write_text(
            "import json, os, signal, sys\n"
            "from pathlib import Path\n"
            f"src = Path({str(UNINSTALL_SH)!r}).read_text(encoding='utf-8')\n"
            "s = src.index('# >>> safe-publish')\n"
            "ns = {}\n"
            "exec(compile(src[s:src.index('# <<< safe-publish', s)], 'sp', 'exec'), ns)\n"
            "real_ex = ns['_exchange']\n"
            "fired = []\n"
            "def hook(da, na, db, nb):\n"
            "    real_ex(da, na, db, nb)\n"
            "    if not fired:\n"
            "        fired.append(True)\n"
            "        os.kill(os.getpid(), signal.SIGTERM)\n"
            "ns['_exchange'] = hook\n"
            "def tf(raw):\n"
            "    d = json.loads(raw); d['b'] = True; return json.dumps(d) + '\\n'\n"
            f"ns['update_config'](Path({str(live)!r}), tf)\n",
            encoding="utf-8",
        )
        proc = subprocess.run(["python3", str(driver)], capture_output=True, text=True, check=False)
        assert proc.returncode == -15, f"expected SIGTERM (-15), got {proc.returncode}: {proc.stderr}"
        assert live.read_text(encoding="utf-8") == '{"a": 1}\n', "uncommitted revision left live after SIGTERM"
        assert live.stat().st_ino == orig_ino, "prior live revision not recovered after SIGTERM"
        assert not list(tmp.glob("*.bak.*")), "prior live revision demoted to backup after SIGTERM"
        assert not leftovers(tmp), leftovers(tmp)
    checks += 1

    # 24. A superseded concurrent save kept as a backup during rollback is ALSO
    #     privatized before becoming visible in the target directory, and if
    #     privatizing a backup fails, no un-privatized .bak file is exposed.
    if has_acl_tools:
        with tempfile.TemporaryDirectory(prefix="hex-safe-publish-backup-private-") as raw_tmp:
            tmp = Path(raw_tmp)
            live = tmp / "shell.json"
            live.write_text('{"a": 1}\n', encoding="utf-8")
            real_exchange = sp["_exchange"]
            calls = []

            def acl_rollback_race(da, na, db, nb, _real=real_exchange, _calls=calls, _tmp=tmp, _live=live):
                _calls.append((da, na, db, nb))
                if len(_calls) in (1, 2):
                    side = _tmp / "editor-save"
                    side.write_text(json.dumps({"a": 1, "user": len(_calls)}) + "\n", encoding="utf-8")
                    side.chmod(0o644)
                    subprocess.run(["setfacl", "-m", "u:root:r", str(side)], check=True)
                    os.replace(side, _live)
                _real(da, na, db, nb)

            sp["_exchange"] = acl_rollback_race
            try:
                assert sp["update_config"](live, add_key("hex")) is True
            finally:
                sp["_exchange"] = real_exchange
            assert json.loads(live.read_text(encoding="utf-8")) == {"a": 1, "user": 2, "hex": True}
            assert (stat.S_IMODE(live.stat().st_mode) & 0o077) == 0
            assert "user:root" not in acl_text(live)
            backups = list(tmp.glob("shell.json.bak.*"))
            assert backups
            for b in backups:
                assert (stat.S_IMODE(b.stat().st_mode) & 0o077) == 0, oct(b.stat().st_mode)
                assert "user:root" not in acl_text(b), acl_text(b)
            assert not leftovers(tmp)
    checks += 1

    # 26. Copying a displaced regular file into a fresh private backup inode
    #     never mutates the displaced inode or any other hard links to it.
    if has_acl_tools:
        groups = [g for g in os.getgroups() if g != os.getgid()]
        with tempfile.TemporaryDirectory(prefix="hex-safe-publish-hardlink-backup-") as raw_tmp:
            tmp = Path(raw_tmp)
            live = tmp / "shell.json"
            live.write_text('{"a": 1}\n', encoding="utf-8")
            peer = tmp / "peer-hardlink.json"
            real_exchange = sp["_exchange"]
            calls = []
            peer_before = []

            def hardlink_race(da, na, db, nb, _real=real_exchange, _calls=calls, _tmp=tmp, _live=live, _peer=peer, _pb=peer_before):
                _calls.append((da, na, db, nb))
                if len(_calls) == 1:
                    side = _tmp / "hardlinked-save"
                    side.write_text('{"a": 1, "user": 1}\n', encoding="utf-8")
                    if groups:
                        os.chown(side, -1, groups[0])
                    side.chmod(0o644)
                    subprocess.run(["setfacl", "-m", "u:root:r", str(side)], check=True)
                    os.link(side, _peer)
                    _pb.append((_peer.stat().st_ino, _peer.stat().st_gid, stat.S_IMODE(_peer.stat().st_mode), acl_text(_peer)))
                    os.replace(side, _live)
                elif len(_calls) == 2:
                    side2 = _tmp / "newer-save"
                    side2.write_text('{"a": 1, "user": 2}\n', encoding="utf-8")
                    os.replace(side2, _live)
                _real(da, na, db, nb)

            sp["_exchange"] = hardlink_race
            try:
                assert sp["update_config"](live, add_key("hex")) is True
            finally:
                sp["_exchange"] = real_exchange
            assert peer_before
            peer_after = (peer.stat().st_ino, peer.stat().st_gid, stat.S_IMODE(peer.stat().st_mode), acl_text(peer))
            assert peer_after == peer_before[0], f"hard link peer was mutated: {peer_before[0]} -> {peer_after}"
            baks = [b for b in tmp.glob("shell.json.bak.*") if b.is_file() and not b.is_symlink()]
            assert len(baks) >= 1
            user1_baks = [b for b in baks if json.loads(b.read_text(encoding="utf-8")) == {"a": 1, "user": 1}]
            assert len(user1_baks) == 1, baks
            assert user1_baks[0].stat().st_ino != peer.stat().st_ino, "backup reused displaced hard-linked inode"
            assert (stat.S_IMODE(user1_baks[0].stat().st_mode) & 0o077) == 0
            assert "user:root" not in acl_text(user1_baks[0])
            assert not leftovers(tmp)
    checks += 1

    # 27. Non-regular displaced entries (symlinks, FIFOs) are never followed or
    #     linked into the target directory as live symlinks or special files.
    for nonreg_kind in ("symlink", "fifo"):
        with tempfile.TemporaryDirectory(prefix=f"hex-safe-publish-nonreg-{nonreg_kind}-") as raw_tmp:
            tmp = Path(raw_tmp)
            live = tmp / "shell.json"
            live.write_text('{"a": 1}\n', encoding="utf-8")
            secret = tmp / "external-target.txt"
            secret.write_text("do-not-touch\n", encoding="utf-8")
            secret.chmod(0o644)
            if has_acl_tools:
                subprocess.run(["setfacl", "-m", "u:root:r", str(secret)], check=True)
            secret_before = (stat.S_IMODE(secret.stat().st_mode), acl_text(secret) if has_acl_tools else "")

            real_exchange = sp["_exchange"]
            calls = []

            def nonreg_race(da, na, db, nb, _real=real_exchange, _calls=calls, _tmp=tmp, _live=live, _kind=nonreg_kind, _secret=secret):
                _calls.append((da, na, db, nb))
                if len(_calls) == 1:
                    side = _tmp / "nonreg-entry"
                    if _kind == "symlink":
                        side.symlink_to(_secret)
                    else:
                        os.mkfifo(side, 0o644)
                    os.replace(side, _live)
                elif len(_calls) == 2:
                    side2 = _tmp / "newer-save"
                    side2.write_text('{"a": 1, "user": 2}\n', encoding="utf-8")
                    os.replace(side2, _live)
                _real(da, na, db, nb)

            sp["_exchange"] = nonreg_race
            try:
                assert sp["update_config"](live, add_key("hex")) is True
            finally:
                sp["_exchange"] = real_exchange
            assert json.loads(live.read_text(encoding="utf-8")) == {"a": 1, "user": 2, "hex": True}
            for b in tmp.glob("shell.json.bak.*"):
                bst = os.lstat(b)
                assert stat.S_ISREG(bst.st_mode), f"backup is not a regular file: {b} ({oct(bst.st_mode)})"
                assert (stat.S_IMODE(bst.st_mode) & 0o077) == 0, oct(bst.st_mode)
                if has_acl_tools:
                    assert "user:root" not in acl_text(b), acl_text(b)
            if nonreg_kind == "symlink":
                sym_notes = list(tmp.glob("shell.json.bak.*.symlink"))
                assert len(sym_notes) == 1
                assert str(secret) in sym_notes[0].read_text(encoding="utf-8")
                assert (stat.S_IMODE(secret.stat().st_mode), acl_text(secret) if has_acl_tools else "") == secret_before
            assert not leftovers(tmp)
    checks += 1

    # 28. A writer that already has the original file open keeps writing after
    #     the exchange. The displaced inode is preserved untouched in a private
    #     recovery directory, so its later save is never lost, while the visible
    #     backup stays a fresh private inode.
    with tempfile.TemporaryDirectory(prefix="hex-safe-publish-open-writer-") as raw_tmp:
        tmp = Path(raw_tmp)
        live = tmp / "shell.json"
        live.write_text('{"a": 1}\n', encoding="utf-8")
        live.chmod(0o640)
        if has_acl_tools:
            subprocess.run(["setfacl", "-m", "u:root:r", str(live)], check=True)
        orig_ino = live.stat().st_ino
        orig_meta = (stat.S_IMODE(live.stat().st_mode), acl_text(live) if has_acl_tools else "")
        ready = tmp / "writer-ready"
        go = tmp / "writer-go"
        payload = '{"a": 1, "user": "late"}\n'
        writer = tmp / "writer.py"
        writer.write_text(
            "import os, time\n"
            f"fd = os.open({str(live)!r}, os.O_RDWR)\n"
            f"open({str(ready)!r}, 'w').close()\n"
            f"while not os.path.exists({str(go)!r}): time.sleep(0.01)\n"
            "os.ftruncate(fd, 0)\n"
            f"os.write(fd, {payload!r}.encode())\n"
            "os.fsync(fd)\n"
            "os.close(fd)\n",
            encoding="utf-8",
        )
        child = subprocess.Popen([sys.executable, str(writer)])
        real_write_private = sp["_write_private_backup"]
        triggered = []

        def release_writer(*args, **kwargs):
            if not triggered:
                triggered.append(True)
                go.write_text("go", encoding="utf-8")
                child.wait(timeout=10)
            return real_write_private(*args, **kwargs)

        try:
            for _ in range(500):
                if ready.exists():
                    break
                time.sleep(0.01)
            assert ready.exists(), "writer never opened the live file"
            sp["_write_private_backup"] = release_writer
            assert sp["update_config"](live, add_key("hex")) is True
        finally:
            sp["_write_private_backup"] = real_write_private
            go.write_text("go", encoding="utf-8")
            try:
                child.wait(timeout=10)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait(timeout=10)
        assert triggered
        assert json.loads(live.read_text(encoding="utf-8")) == {"a": 1, "hex": True}
        recoveries = list(tmp.glob(".shell.json.recovery.*"))
        assert len(recoveries) == 1, recoveries
        recovery_dir = recoveries[0]
        assert stat.S_IMODE(recovery_dir.stat().st_mode) == 0o700, oct(recovery_dir.stat().st_mode)
        if has_acl_tools:
            assert "user:root" not in acl_text(recovery_dir), acl_text(recovery_dir)
        recovered = list(recovery_dir.iterdir())
        assert len(recovered) == 1, recovered
        assert json.loads(recovered[0].read_text(encoding="utf-8")) == json.loads(payload)
        assert recovered[0].stat().st_ino == orig_ino, "recovery must preserve the displaced inode"
        recovered_meta = (
            stat.S_IMODE(recovered[0].stat().st_mode),
            acl_text(recovered[0]) if has_acl_tools else "",
        )
        assert recovered_meta == orig_meta, "recovery mutated the displaced inode"
        backups = list(tmp.glob("shell.json.bak.*"))
        assert len(backups) == 1, backups
        assert backups[0].stat().st_ino != orig_ino, "visible backup must be a fresh private inode"
        assert (stat.S_IMODE(backups[0].stat().st_mode) & 0o077) == 0, oct(backups[0].stat().st_mode)
        if has_acl_tools:
            assert "user:root" not in acl_text(backups[0]), acl_text(backups[0])
        assert not leftovers(tmp)
    checks += 1

    # 29. A first-time creation links the new config live before syncing the
    #     parent directory. If that sync fails, the link is withdrawn again and
    #     the failure is reported without leaving the new configuration active.
    with tempfile.TemporaryDirectory(prefix="hex-safe-publish-create-sync-fail-") as raw_tmp:
        tmp = Path(raw_tmp)
        live = tmp / "shell.json"
        real_fsync = sp["_fsync_dir_fd"]
        calls = []

        def failing_fsync(fd, _real=real_fsync, _calls=calls):
            _calls.append(fd)
            if len(_calls) == 1:
                raise OSError(errno.EIO, os.strerror(errno.EIO))
            return _real(fd)

        sp["_fsync_dir_fd"] = failing_fsync
        try:
            try:
                sp["update_config"](live, lambda raw: '{"a": 1}\n')
            except OSError as exc:
                assert exc.errno == errno.EIO, exc
            else:
                raise AssertionError("update_config must fail when the creation sync fails")
        finally:
            sp["_fsync_dir_fd"] = real_fsync
        assert calls
        assert not live.exists(), "failed first-time creation left the new config live"
        assert not list(tmp.glob("shell.json.bak.*"))
        assert not leftovers(tmp)
    checks += 1

    # 25. Uninstall does not rewrite an already-clean shell.json and refuses non-object 'bar'.
    with tempfile.TemporaryDirectory(prefix="hex-uninstall-clean-shell-") as raw_tmp:
        tmp = Path(raw_tmp)
        env = isolated_env(tmp)
        cfg = Path(env["XDG_CONFIG_HOME"])
        (cfg / "omarchy").mkdir(parents=True, exist_ok=True)
        shell_json = cfg / "omarchy" / "shell.json"
        custom_raw = '{\n    "version": 1,\n    "bar": {\n        "layout": {\n            "right": [{"id": "omarchy.audio"}]\n        }\n    }\n}\n'
        shell_json.write_text(custom_raw, encoding="utf-8")
        orig_ino = shell_json.stat().st_ino
        proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
        assert shell_json.read_text(encoding="utf-8") == custom_raw
        assert shell_json.stat().st_ino == orig_ino
        assert not list(shell_json.parent.glob("*.bak.*"))

        shell_json.write_text('{"bar": "not-an-object"}\n', encoding="utf-8")
        proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
        assert proc.returncode != 0, "uninstall.sh must refuse non-object bar in shell.json"
    checks += 1

    # 14. The safe-publish helper is identical in every script that writes configs.
    blocks = []
    for script in (INSTALL_SH, UNINSTALL_SH, ACTIVATE_BIN):
        src = script.read_text(encoding="utf-8")
        start = src.index("# >>> safe-publish")
        blocks.append(src[start:src.index("# <<< safe-publish", start)])
    assert all(b == blocks[0] for b in blocks), "safe-publish helper copies have drifted"
    checks += 1

    print(json.dumps({"installer_atomic_checks": checks, "failed": 0}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
