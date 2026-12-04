#!/usr/bin/env python3
"""Regression tests for staged, validated, atomic config updates in installer scripts."""

from __future__ import annotations

import json
import os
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


def isolated_env(tmp: Path) -> dict[str, str]:
    fake_bin = tmp / "fake-bin"
    fake_bin.mkdir(parents=True, exist_ok=True)
    make_stub_bin(fake_bin, "hex")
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
        "PATH": clean_path,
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

    print(json.dumps({"installer_atomic_checks": checks, "failed": 0}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
