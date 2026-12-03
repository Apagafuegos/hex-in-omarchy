#!/usr/bin/env python3
"""Offscreen Quickshell logic tests for hex.panel (Panel.qml + Service.qml)."""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
SHELL = Path(os.environ.get("OMARCHY_SHELL", "/usr/share/omarchy/shell"))

if shutil.which("quickshell") is None:
    raise SystemExit("quickshell is not installed; cannot check QML logic")
if not SHELL.is_dir():
    raise SystemExit(f"Omarchy shell modules not found at {SHELL}; set OMARCHY_SHELL")

# Static UI safety check: every Text element in Panel.qml must explicitly set textFormat: Text.PlainText.
panel_src = (ROOT / "Panel.qml").read_text(encoding="utf-8")
text_blocks = re.findall(r"\bText\s*\{[^}]*\}", panel_src, re.DOTALL)
assert text_blocks, "expected Text elements in Panel.qml"
for idx, block in enumerate(text_blocks):
    assert "textFormat: Text.PlainText" in block, f"Text block #{idx + 1} missing textFormat: Text.PlainText:\n{block}"

# Static privacy check: dictation text must never be passed to wl-copy as a process
# argument (visible to other local users via /proc); copying goes through status.py stdin.
service_src = (ROOT / "Service.qml").read_text(encoding="utf-8")
assert '"wl-copy"' not in service_src, "Service.qml must not invoke wl-copy directly; use status.py --copy-last"

env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
env.pop("WAYLAND_DISPLAY", None)
env.pop("DISPLAY", None)
env.pop("QT_QPA_PLATFORMTHEME", None)

with tempfile.TemporaryDirectory(prefix="hex-qml-") as directory:
    harness = Path(directory)
    shutil.copy(ROOT / "tests/qml/shell.qml", harness / "shell.qml")
    for name in ("Service.qml", "HexGlyph.qml", "Model.js"):
        shutil.copy(ROOT / name, harness / name)
    shutil.copytree(ROOT / "i18n", harness / "i18n")
    shutil.copy(ROOT / "Panel.qml", harness / "BarPanel.qml")
    (harness / "Commons").symlink_to(SHELL / "Commons")
    shutil.copytree(SHELL / "Ui", harness / "Ui", symlinks=True)
    shutil.copy(ROOT / "tests/qml/KeyboardPanel.qml", harness / "Ui/KeyboardPanel.qml")

    runtime = harness / "runtime"
    runtime.mkdir(mode=0o700)
    env["XDG_RUNTIME_DIR"] = str(runtime)

    proc = subprocess.Popen(
        ["quickshell", "-p", str(harness)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        env=env,
    )
    timer = threading.Timer(30, proc.kill)
    timer.start()
    lines = []
    assert proc.stdout is not None
    for line in proc.stdout:
        lines.append(line)
        if re.search(r"qml:\s+(ALL OK|\d+ FAILED)", re.sub(r"\x1b\[[0-9;]*m", "", line)):
            break
    timer.cancel()
    proc.kill()
    proc.wait()
    output = "".join(lines)

plain = re.sub(r"\x1b\[[0-9;]*m", "", output)
checks = re.findall(r"qml:\s+(ok|FAIL)\s+(.*?)\s*$", plain, re.MULTILINE)
failed = [name for state, name in checks if state == "FAIL"]

assert checks, "the QML harness produced no checks:\n" + plain[-2000:]
assert not failed, "failed: " + "; ".join(failed)
assert "ALL OK" in plain, "harness did not finish:\n" + plain[-2000:]

print(f'{{"qml_logic_checks": {len(checks)}, "static_text_checks": {len(text_blocks)}, "failed": 0}}')
