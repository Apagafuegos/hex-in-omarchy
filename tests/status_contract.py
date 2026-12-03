#!/usr/bin/env python3
"""Contract tests for status.py against a fake `hex` CLI fixture."""

from __future__ import annotations

import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
STATUS_PY = ROOT / "status.py"

FAKE_HEX_SCRIPT = r'''#!/usr/bin/env python3
import json, os, sys

mode = os.environ.get("FAKE_HEX_MODE", "idle")
args = sys.argv[1:]

if args[:2] == ["status", "--json"]:
    if mode == "stopped":
        sys.exit(3)
    if mode == "malformed":
        print("not valid json {{{")
        sys.exit(0)
    capture_state = "idle"
    pending_jobs = 0
    preparing = None
    if mode == "recording":
        capture_state = "recording"
    elif mode == "processing":
        capture_state = "transcribing"
        pending_jobs = 1
    elif mode == "warming":
        preparing = "cohere_transcribe"
    print(json.dumps({
        "version": 4,
        "status": "status",
        "app_version": "3.5.2",
        "capture": {
            "state": capture_state,
            "recording": "dictation" if capture_state == "recording" else None,
            "pending_jobs": pending_jobs,
        },
        "model": {
            "id": "cohere_transcribe",
            "name": "Cohere Transcribe",
            "language": "es",
            "installed": True,
            "preparing": preparing,
            "backend": {
                "kind": "vulkan",
                "device": "AMD Radeon RX 6600",
            },
        },
    }))
    sys.exit(0)

if args[:3] == ["model", "list", "--json"]:
    print(json.dumps({
        "version": 4,
        "status": "models",
        "models": [
            {
                "id": "parakeet_unified_en",
                "name": "Parakeet Unified English",
                "languages": ["en"],
                "size": "731 MB",
                "installed": True,
                "selected": False,
            },
            {
                "id": "cohere_transcribe",
                "name": "Cohere Transcribe",
                "languages": ["en", "es", "fr", "auto"],
                "size": "2.4 GB",
                "installed": True,
                "selected": True,
            },
            {
                "id": "whisper_large_v3_turbo",
                "name": "Whisper large-v3-turbo",
                "languages": ["en", "es"],
                "size": "886 MB",
                "installed": False,
                "selected": False,
            },
        ],
    }))
    sys.exit(0)

if args[:3] == ["settings", "list", "--json"]:
    style_on = mode == "style_on"
    print(json.dumps({
        "version": 4,
        "status": "settings",
        "settings": [
            {"key": "microphone", "value": None, "kind": "text", "choices": None},
            {"key": "recording_audio_behavior", "value": "duck", "kind": "choice",
             "choices": ["mute", "pause_media", "do_nothing", "duck"]},
            {"key": "shortcut_mode", "value": "toggle", "kind": "choice",
             "choices": ["hold", "toggle"]},
            {"key": "labs.dictation_style", "value": style_on, "kind": "bool", "choices": None},
            {"key": "labs.dictation_style_choice", "value": "casual", "kind": "choice",
             "choices": ["polished", "casual", "notes", "verbatim"]},
        ],
    }))
    sys.exit(0)

if args[:1] == ["history"]:
    if mode == "long_text":
        text = "word " * 700
        entries = [{
            "text": text.strip(),
            "created_at": "2026-12-01T17:50:00Z",
            "duration_ms": 4200,
        }]
    elif mode == "markup":
        entries = [{
            "final_text": '<img src="https://example.invalid/tracker"> hello <b>world</b>',
            "timestamp": 1796147000,
            "audio_seconds": 2.4,
            "words": 5,
        }]
    elif mode == "no_history":
        entries = []
    else:
        entries = [{
            "text": "Hola mundo desde Hex",
            "created_at": "2026-12-01T17:50:00Z",
            "audio_seconds": 3.5,
        }]
    print(json.dumps({"version": 1, "retention": "week", "entries": entries, "truncated": False}))
    sys.exit(0)

if args[:1] == ["devices"]:
    print("\n".join([
        "Default ALSA Output (currently PipeWire Media Server)",
        "Default Audio Device",
        "Discard all samples (playback) or generate zero samples (capture)",
        "G321 LIGHTSPEED, USB Audio",
        "HD-Audio Generic, ALC892 Analog",
        "PipeWire Sound Server",
    ]))
    sys.exit(0)

sys.exit(2)
'''

FAKE_WL_COPY = r'''#!/usr/bin/env python3
import os, sys
from pathlib import Path
Path(os.environ["FAKE_CLIPBOARD_FILE"]).write_text(sys.stdin.read(), encoding="utf-8")
'''


def run_status(fake_hex: Path, mode: str, extra_args: list[str] | None = None, extra_env: dict[str, str] | None = None):
    env = dict(os.environ)
    env["HEX_CLI"] = str(fake_hex)
    env["FAKE_HEX_MODE"] = mode
    if extra_env:
        env.update(extra_env)
    proc = subprocess.run(
        [sys.executable, str(STATUS_PY), *(extra_args or [])],
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )
    return proc


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="hex-status-test-") as tmp:
        tmp_path = Path(tmp)
        fake_hex = tmp_path / "hex"
        fake_hex.write_text(FAKE_HEX_SCRIPT, encoding="utf-8")
        fake_hex.chmod(fake_hex.stat().st_mode | stat.S_IEXEC)

        fake_wl_copy = tmp_path / "wl-copy"
        fake_wl_copy.write_text(FAKE_WL_COPY, encoding="utf-8")
        fake_wl_copy.chmod(fake_wl_copy.stat().st_mode | stat.S_IEXEC)
        clip_file = tmp_path / "clipboard.txt"

        checks = 0

        # 1. Idle full snapshot
        p = run_status(fake_hex, "idle")
        assert p.returncode == 0, p.stderr
        data = json.loads(p.stdout)
        assert data["ok"] is True
        assert data["running"] is True
        assert data["phase"] == "idle"
        assert data["model"] == "cohere_transcribe"
        assert data["modelName"] == "Cohere Transcribe"
        assert data["language"] == "es"
        assert data["languageLabel"] == "Spanish"
        assert data["backendKind"] == "Vulkan"
        # Only installed models appear (not whisper_large_v3_turbo)
        model_ids = [m["value"] for m in data["models"]]
        assert model_ids == ["parakeet_unified_en", "cohere_transcribe"], model_ids
        # Automatic sorted first
        lang_ids = [l["value"] for l in data["languages"]]
        assert lang_ids[0] == "auto", lang_ids
        assert set(lang_ids) == {"auto", "en", "es", "fr"}
        # Ignored ALSA virtual devices filtered out
        mic_vals = [m["value"] for m in data["microphones"]]
        assert mic_vals == ["", "G321 LIGHTSPEED, USB Audio", "HD-Audio Generic, ALC892 Analog"], mic_vals
        assert data["audioBehavior"] == "duck"
        assert data["styleEnabled"] is False
        assert data["last"]["text"] == "Hola mundo desde Hex"
        assert data["last"]["words"] == 4
        assert data["last"]["audioSeconds"] == 3.5
        checks += 1

        # 2. Recording phase
        p = run_status(fake_hex, "recording")
        assert p.returncode == 0
        assert json.loads(p.stdout)["phase"] == "recording"
        checks += 1

        # 3. Processing / transcribing phase
        p = run_status(fake_hex, "processing")
        assert p.returncode == 0
        assert json.loads(p.stdout)["phase"] == "processing"
        checks += 1

        # 4. Warming / preparing phase
        p = run_status(fake_hex, "warming")
        assert p.returncode == 0
        assert json.loads(p.stdout)["phase"] == "warming"
        checks += 1

        # 5. Dictation style enabled
        p = run_status(fake_hex, "style_on")
        assert p.returncode == 0
        data = json.loads(p.stdout)
        assert data["styleEnabled"] is True
        assert data["style"] == "casual"
        assert [s["value"] for s in data["styles"]] == ["polished", "casual", "notes", "verbatim"]
        checks += 1

        # 6. Stopped daemon still returns ok:true, running:false, and retains history
        p = run_status(fake_hex, "stopped")
        assert p.returncode == 0
        data = json.loads(p.stdout)
        assert data["ok"] is True
        assert data["running"] is False
        assert data["phase"] == "off"
        assert data["last"]["text"] == "Hola mundo desde Hex"
        checks += 1

        # 7. Fast mode
        p = run_status(fake_hex, "recording", ["--fast"])
        assert p.returncode == 0
        data = json.loads(p.stdout)
        assert data["fast"] is True
        assert data["running"] is True
        assert data["phase"] == "recording"
        checks += 1

        # 8. Truncated preview + --copy-last copies full text
        p = run_status(fake_hex, "long_text")
        assert p.returncode == 0
        data = json.loads(p.stdout)
        assert data["last"]["truncated"] is True
        assert len(data["last"]["text"]) == 2000

        p_copy = run_status(
            fake_hex,
            "long_text",
            ["--copy-last"],
            extra_env={
                "PATH": f"{tmp_path}:{os.environ.get('PATH', '')}",
                "FAKE_CLIPBOARD_FILE": str(clip_file),
            },
        )
        assert p_copy.returncode == 0
        copied = clip_file.read_text(encoding="utf-8")
        assert len(copied) > 2000 and copied.startswith("word ")
        checks += 1

        # 8b. Short (non-truncated) dictation is also copied via stdin helper
        p_copy = run_status(
            fake_hex,
            "idle",
            ["--copy-last"],
            extra_env={
                "PATH": f"{tmp_path}:{os.environ.get('PATH', '')}",
                "FAKE_CLIPBOARD_FILE": str(clip_file),
            },
        )
        assert p_copy.returncode == 0
        assert clip_file.read_text(encoding="utf-8") == "Hola mundo desde Hex"
        checks += 1

        # 9. Markup-shaped input preserved safely as plain string
        p = run_status(fake_hex, "markup")
        assert p.returncode == 0
        data = json.loads(p.stdout)
        assert "<img src=" in data["last"]["text"]
        assert data["last"]["words"] == 5
        checks += 1

        # 10. Malformed status JSON fails closed to running:false
        p = run_status(fake_hex, "malformed")
        assert p.returncode == 0
        data = json.loads(p.stdout)
        assert data["ok"] is True
        assert data["running"] is False
        checks += 1

        # 11. Empty history -> last is null
        p = run_status(fake_hex, "no_history")
        assert p.returncode == 0
        assert json.loads(p.stdout)["last"] is None
        checks += 1

        print(json.dumps({"status_contract_checks": checks, "failed": 0}))
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
