#!/usr/bin/env python3
"""Regression tests for staged, validated, atomic config updates in installer scripts."""

from __future__ import annotations

import json
import os
import shutil
from pathlib import Path
import stat
import subprocess
import tempfile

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


def main() -> int:
    checks = 0

    # 1. Static check: no script truncates live config files directly with .write_text or > "$MENU_EXT".
    for script in (INSTALL_SH, UNINSTALL_SH, ACTIVATE_BIN):
        src = script.read_text(encoding="utf-8")
        assert ".write_text(" not in src, f"{script.name} must not call .write_text() directly on live configs"
        assert '> "$MENU_EXT"' not in src, f"{script.name} must not truncate live $MENU_EXT via shell redirection"
        assert '> "$SHELL_JSON"' not in src, f"{script.name} must not truncate live $SHELL_JSON via shell redirection"
        assert "os.replace(" in src, f"{script.name} must publish staged replacements atomically with os.replace()"
        assert "os.fsync(" in src, f"{script.name} must fsync staged replacements before os.replace()"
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

    # 13. Replacements and backups keep the live file's group, mode and access ACL.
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

            def access(p: Path) -> tuple[int, int, str]:
                acl = subprocess.run(["getfacl", "-cp", str(p)], capture_output=True, text=True, check=True).stdout
                return p.stat().st_gid, stat.S_IMODE(p.stat().st_mode), acl

            before = access(shell_json)
            proc = subprocess.run([str(UNINSTALL_SH)], env=env, capture_output=True, text=True, check=False)
            assert proc.returncode == 0, f"uninstall.sh failed:\n{proc.stdout}\n{proc.stderr}"
            assert "hex.panel" not in shell_json.read_text(encoding="utf-8")
            assert access(shell_json) == before, f"access changed: {before} -> {access(shell_json)}"
            backups = list(shell_json.parent.glob("shell.json.bak.*"))
            assert backups and all(access(b) == before for b in backups), "backup widened access"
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
