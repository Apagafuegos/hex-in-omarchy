#!/usr/bin/env python3
"""Read a normalized status snapshot from the Hex CLI for the Omarchy panel.

Queries Hex's official versioned JSON CLI commands in parallel so the panel
stays completely decoupled from Hex's internal storage and socket details.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from typing import Any

MAX_PREVIEW_CHARS = 2000
MAX_MODELS = 64
MAX_LANGUAGES = 128
MAX_MICROPHONES = 64
CLI_TIMEOUT_SEC = 4.0

LANGUAGE_NAMES: dict[str, str] = {
    "auto": "Automatic",
    "af": "Afrikaans",
    "ar": "Arabic",
    "bg": "Bulgarian",
    "bn": "Bengali",
    "ca": "Catalan",
    "cs": "Czech",
    "cy": "Welsh",
    "da": "Danish",
    "de": "German",
    "el": "Greek",
    "en": "English",
    "es": "Spanish",
    "et": "Estonian",
    "eu": "Basque",
    "fa": "Persian",
    "fi": "Finnish",
    "fil": "Filipino",
    "fr": "French",
    "gl": "Galician",
    "he": "Hebrew",
    "hi": "Hindi",
    "hr": "Croatian",
    "hu": "Hungarian",
    "id": "Indonesian",
    "is": "Icelandic",
    "it": "Italian",
    "ja": "Japanese",
    "ko": "Korean",
    "lt": "Lithuanian",
    "lv": "Latvian",
    "ms": "Malay",
    "mt": "Maltese",
    "nb": "Norwegian Bokmål",
    "nl": "Dutch",
    "no": "Norwegian",
    "pl": "Polish",
    "pt": "Portuguese",
    "ro": "Romanian",
    "ru": "Russian",
    "sk": "Slovak",
    "sl": "Slovenian",
    "sr": "Serbian",
    "sv": "Swedish",
    "sw": "Swahili",
    "ta": "Tamil",
    "th": "Thai",
    "tr": "Turkish",
    "uk": "Ukrainian",
    "ur": "Urdu",
    "vi": "Vietnamese",
    "zh": "Chinese",
    "zh-hant": "Chinese (Traditional)",
}

BACKEND_LABELS: dict[str, str] = {
    "vulkan": "Vulkan",
    "cuda": "CUDA",
    "metal": "Metal",
    "cpu": "CPU",
    "rocm": "ROCm",
    "opencl": "OpenCL",
    "coreml": "CoreML",
}

AUDIO_BEHAVIOR_LABELS: dict[str, str] = {
    "do_nothing": "Do nothing",
    "duck": "Duck volume",
    "pause_media": "Pause media",
    "mute": "Mute",
}

STYLE_LABELS: dict[str, str] = {
    "polished": "Polished",
    "casual": "Casual",
    "notes": "Notes",
    "verbatim": "Verbatim",
}

SHORTCUT_MODE_LABELS: dict[str, str] = {
    "toggle": "Toggle",
    "hold": "Hold to talk",
}

IGNORED_DEVICE_PREFIXES = (
    "Discard all samples",
    "Default ALSA Output",
    "Default Audio Device",
    "PipeWire Sound Server",
)


def resolve_cli() -> str:
    override = os.environ.get("HEX_CLI", "").strip()
    if override:
        return override
    found = shutil.which("hex")
    if found:
        return found
    local_bin = Path.home() / ".local" / "bin" / "hex"
    return str(local_bin)


def resolve_service_unit() -> str:
    return os.environ.get("HEX_SERVICE_UNIT", "").strip() or "hex.service"


def run_cli(cli: str, args: list[str], timeout: float = CLI_TIMEOUT_SEC) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            [cli, *args],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except FileNotFoundError:
        return 127, "", f"hex binary not found: {cli}"
    except subprocess.TimeoutExpired:
        return 124, "", "hex command timed out"
    except OSError as exc:
        return 1, "", str(exc)


def parse_json(raw: str) -> dict[str, Any] | None:
    try:
        data = json.loads(raw)
        return data if isinstance(data, dict) else None
    except (ValueError, TypeError):
        return None


def language_label(code: str) -> str:
    clean = str(code or "").strip()
    if not clean:
        return ""
    lower = clean.lower()
    if lower in LANGUAGE_NAMES:
        return LANGUAGE_NAMES[lower]
    base = lower.split("-")[0]
    if base in LANGUAGE_NAMES:
        return f"{LANGUAGE_NAMES[base]} ({clean})"
    return clean.upper()


def derive_phase(status: dict[str, Any]) -> str:
    capture = status.get("capture") if isinstance(status.get("capture"), dict) else {}
    model = status.get("model") if isinstance(status.get("model"), dict) else {}

    capture_state = str(capture.get("state") or "").strip().lower()
    pending_jobs = int(capture.get("pending_jobs") or 0) if str(capture.get("pending_jobs") or "").isdigit() else 0

    if capture_state in ("recording", "listening"):
        return "recording"
    if capture_state in ("transcribing", "processing", "pasting") or pending_jobs > 0:
        return "processing"
    if model.get("preparing"):
        return "warming"
    return "idle"


def parse_timestamp(value: Any) -> float | None:
    if value is None:
        return None
    if isinstance(value, (int, float)):
        num = float(value)
        if num <= 0:
            return None
        # Heuristic: values over 1e11 are milliseconds.
        return num / 1000.0 if num > 1e11 else num
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return None
        try:
            num = float(text)
            return num / 1000.0 if num > 1e11 else num
        except ValueError:
            pass
        try:
            dt = datetime.fromisoformat(text.replace("Z", "+00:00"))
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt.timestamp()
        except ValueError:
            return None
    return None


def parse_last_entry(history_data: dict[str, Any] | None) -> tuple[dict[str, Any] | None, str]:
    """Return (preview_object, full_text) for the newest dictation entry."""
    if not isinstance(history_data, dict):
        return None, ""
    entries = history_data.get("entries")
    if not isinstance(entries, list) or not entries:
        return None, ""
    entry = entries[0]
    if not isinstance(entry, dict):
        return None, ""

    full_text = ""
    for key in ("text", "final_text", "transcript", "output", "raw_text"):
        val = entry.get(key)
        if isinstance(val, str) and val.strip():
            full_text = val.strip()
            break
    if not full_text:
        return None, ""

    truncated = len(full_text) > MAX_PREVIEW_CHARS
    preview = full_text[:MAX_PREVIEW_CHARS] if truncated else full_text

    words = entry.get("words")
    if not isinstance(words, int) or words <= 0:
        words = entry.get("word_count")
    if not isinstance(words, int) or words <= 0:
        words = len(full_text.split())

    audio_seconds = 0.0
    for key, divisor in (
        ("audio_seconds", 1.0),
        ("duration_seconds", 1.0),
        ("duration_secs", 1.0),
        ("duration_ms", 1000.0),
        ("audio_duration_ms", 1000.0),
        ("duration", 1.0),
    ):
        raw_dur = entry.get(key)
        if isinstance(raw_dur, (int, float)) and raw_dur > 0:
            audio_seconds = float(raw_dur) / divisor
            break

    created_at = None
    for key in ("created_at", "createdAt", "timestamp", "timestamp_ms", "recorded_at", "date"):
        created_at = parse_timestamp(entry.get(key))
        if created_at is not None:
            break

    return (
        {
            "text": preview,
            "truncated": truncated,
            "words": int(words),
            "audioSeconds": round(audio_seconds, 2) if audio_seconds > 0 else 0,
            "createdAt": int(created_at) if created_at is not None else 0,
            "app": str(entry.get("app") or entry.get("app_name") or entry.get("source_app") or "")[:80],
        },
        full_text,
    )


def build_models(
    models_data: dict[str, Any] | None,
    current_model_id: str,
    current_model_name: str,
) -> tuple[list[dict[str, str]], list[str]]:
    options: list[dict[str, str]] = []
    current_languages: list[str] = []
    seen: set[str] = set()

    raw_models = models_data.get("models") if isinstance(models_data, dict) else None
    if isinstance(raw_models, list):
        for item in raw_models[:MAX_MODELS]:
            if not isinstance(item, dict):
                continue
            mid = str(item.get("id") or "").strip()
            name = str(item.get("name") or mid).strip()
            installed = bool(item.get("installed"))
            selected = bool(item.get("selected")) or (mid == current_model_id)
            langs = [str(x).strip() for x in (item.get("languages") or []) if str(x).strip()]

            if selected and langs:
                current_languages = langs

            if not installed and not selected:
                continue
            if not mid or mid in seen:
                continue
            seen.add(mid)

            caption_parts: list[str] = []
            size = str(item.get("size") or "").strip()
            if size:
                caption_parts.append(size)
            if len(langs) == 1:
                caption_parts.append(language_label(langs[0]))
            elif len(langs) > 1:
                caption_parts.append(f"{len(langs)} languages")
            options.append(
                {
                    "value": mid,
                    "label": name[:80],
                    "caption": " · ".join(caption_parts)[:80],
                }
            )

    if current_model_id and current_model_id not in seen:
        options.insert(
            0,
            {
                "value": current_model_id,
                "label": (current_model_name or current_model_id)[:80],
                "caption": "",
            },
        )

    return options, current_languages


def build_languages(codes: list[str], current_language: str) -> list[dict[str, str]]:
    unique: list[str] = []
    seen: set[str] = set()
    for code in codes[:MAX_LANGUAGES]:
        c = str(code or "").strip()
        if c and c not in seen:
            seen.add(c)
            unique.append(c)

    if current_language and current_language not in seen:
        unique.append(current_language)

    options = [{"value": c, "label": language_label(c)} for c in unique]
    options.sort(key=lambda o: (0 if o["value"] == "auto" else 1, o["label"].lower()))
    return options


def build_microphones(devices_raw: str, current_mic: str) -> list[dict[str, str]]:
    options: list[dict[str, str]] = [{"value": "", "label": "System default"}]
    seen: set[str] = {""}

    for line in str(devices_raw or "").splitlines():
        name = line.strip()
        if not name or len(options) >= MAX_MICROPHONES:
            continue
        if any(name.startswith(prefix) for prefix in IGNORED_DEVICE_PREFIXES):
            continue
        if name in seen:
            continue
        seen.add(name)
        options.append({"value": name, "label": name[:80]})

    if current_mic and current_mic not in seen:
        options.append({"value": current_mic, "label": current_mic[:80]})

    return options


def build_choice_options(
    choices: list[Any] | None,
    labels: dict[str, str],
    fallback_order: list[str],
) -> list[dict[str, str]]:
    values = [str(c).strip() for c in (choices or []) if str(c).strip()] or fallback_order
    return [{"value": v, "label": labels.get(v, v.replace("_", " ").title())} for v in values]


def read_fast_snapshot(cli: str, service_unit: str) -> dict[str, Any]:
    rc, stdout, _ = run_cli(cli, ["status", "--json"])
    status = parse_json(stdout) if rc == 0 else None
    if not status:
        return {
            "ok": True,
            "fast": True,
            "running": False,
            "phase": "off",
            "cli": cli,
            "serviceUnit": service_unit,
        }

    model = status.get("model") if isinstance(status.get("model"), dict) else {}
    backend = model.get("backend") if isinstance(model.get("backend"), dict) else {}
    backend_kind_raw = str(backend.get("kind") or "").strip().lower()

    return {
        "ok": True,
        "fast": True,
        "running": True,
        "phase": derive_phase(status),
        "appVersion": str(status.get("app_version") or ""),
        "model": str(model.get("id") or ""),
        "modelName": str(model.get("name") or ""),
        "language": str(model.get("language") or ""),
        "languageLabel": language_label(str(model.get("language") or "")),
        "backendKind": BACKEND_LABELS.get(backend_kind_raw, backend_kind_raw.upper() if backend_kind_raw else ""),
        "backendDevice": str(backend.get("device") or "")[:80],
        "cli": cli,
        "serviceUnit": service_unit,
    }


def read_full_snapshot(cli: str, service_unit: str) -> dict[str, Any]:
    with ThreadPoolExecutor(max_workers=5) as pool:
        f_status = pool.submit(run_cli, cli, ["status", "--json"])
        f_models = pool.submit(run_cli, cli, ["model", "list", "--json"])
        f_settings = pool.submit(run_cli, cli, ["settings", "list", "--json"])
        f_history = pool.submit(run_cli, cli, ["history", "--limit", "1", "--json"])
        f_devices = pool.submit(run_cli, cli, ["devices"])

        rc_status, out_status, _ = f_status.result()
        rc_models, out_models, _ = f_models.result()
        rc_settings, out_settings, _ = f_settings.result()
        rc_history, out_history, _ = f_history.result()
        rc_devices, out_devices, _ = f_devices.result()

    history_data = parse_json(out_history) if rc_history == 0 else None
    last_entry, _ = parse_last_entry(history_data)

    status = parse_json(out_status) if rc_status == 0 else None
    if not status:
        return {
            "ok": True,
            "running": False,
            "phase": "off",
            "appVersion": "",
            "model": "",
            "modelName": "",
            "models": [],
            "language": "",
            "languageLabel": "",
            "languages": [],
            "microphone": "",
            "microphones": [],
            "audioBehavior": "do_nothing",
            "audioBehaviorOptions": [],
            "styleEnabled": False,
            "style": "polished",
            "styles": [],
            "shortcutMode": "toggle",
            "shortcutModes": [],
            "backendKind": "",
            "backendDevice": "",
            "last": last_entry,
            "cli": cli,
            "serviceUnit": service_unit,
        }

    models_data = parse_json(out_models) if rc_models == 0 else None
    settings_data = parse_json(out_settings) if rc_settings == 0 else None

    settings_map: dict[str, dict[str, Any]] = {}
    if isinstance(settings_data, dict) and isinstance(settings_data.get("settings"), list):
        for item in settings_data["settings"]:
            if isinstance(item, dict) and isinstance(item.get("key"), str):
                settings_map[item["key"]] = item

    def setting_val(key: str, default: Any = None) -> Any:
        entry = settings_map.get(key)
        if not entry or entry.get("value") is None:
            return default
        return entry.get("value")

    def setting_choices(key: str) -> list[Any] | None:
        entry = settings_map.get(key)
        if not entry:
            return None
        choices = entry.get("choices")
        return choices if isinstance(choices, list) else None

    model_info = status.get("model") if isinstance(status.get("model"), dict) else {}
    backend_info = model_info.get("backend") if isinstance(model_info.get("backend"), dict) else {}
    backend_kind_raw = str(backend_info.get("kind") or "").strip().lower()

    current_model_id = str(model_info.get("id") or setting_val("transcription.model", "") or "")
    current_model_name = str(model_info.get("name") or current_model_id)
    current_language = str(model_info.get("language") or setting_val("transcription.language", "") or "")

    models, model_languages = build_models(models_data, current_model_id, current_model_name)
    languages = build_languages(model_languages, current_language)

    raw_mic = setting_val("microphone", "")
    current_mic = "" if str(raw_mic or "").strip().lower() in ("", "none", "default", "system-default") else str(raw_mic).strip()
    microphones = build_microphones(out_devices if rc_devices == 0 else "", current_mic)

    audio_behavior = str(setting_val("recording_audio_behavior", "do_nothing") or "do_nothing")
    audio_options = build_choice_options(
        setting_choices("recording_audio_behavior"),
        AUDIO_BEHAVIOR_LABELS,
        ["do_nothing", "duck", "pause_media", "mute"],
    )

    style_enabled = bool(setting_val("labs.dictation_style", False))
    style_value = str(setting_val("labs.dictation_style_choice", "polished") or "polished")
    style_options = build_choice_options(
        setting_choices("labs.dictation_style_choice"),
        STYLE_LABELS,
        ["polished", "casual", "notes", "verbatim"],
    )

    shortcut_mode = str(setting_val("shortcut_mode", "toggle") or "toggle")
    shortcut_options = build_choice_options(
        setting_choices("shortcut_mode"),
        SHORTCUT_MODE_LABELS,
        ["toggle", "hold"],
    )

    return {
        "ok": True,
        "running": True,
        "phase": derive_phase(status),
        "appVersion": str(status.get("app_version") or ""),
        "model": current_model_id,
        "modelName": current_model_name,
        "models": models,
        "language": current_language,
        "languageLabel": language_label(current_language),
        "languages": languages,
        "microphone": current_mic,
        "microphones": microphones,
        "audioBehavior": audio_behavior,
        "audioBehaviorOptions": audio_options,
        "styleEnabled": style_enabled,
        "style": style_value,
        "styles": style_options,
        "shortcutMode": shortcut_mode,
        "shortcutModes": shortcut_options,
        "backendKind": BACKEND_LABELS.get(backend_kind_raw, backend_kind_raw.upper() if backend_kind_raw else ""),
        "backendDevice": str(backend_info.get("device") or "")[:80],
        "last": last_entry,
        "cli": cli,
        "serviceUnit": service_unit,
    }


def copy_last(cli: str) -> int:
    rc, stdout, _ = run_cli(cli, ["history", "--limit", "1", "--json"])
    if rc != 0:
        return 1
    _, full_text = parse_last_entry(parse_json(stdout))
    if not full_text:
        return 1
    wl_copy = shutil.which("wl-copy")
    if not wl_copy:
        return 1
    proc = subprocess.run([wl_copy], input=full_text, text=True, check=False)
    return 0 if proc.returncode == 0 else 1


def main() -> int:
    parser = argparse.ArgumentParser(description="Hex status helper for Omarchy")
    parser.add_argument("--fast", action="store_true", help="Only query hex status for live state polling")
    parser.add_argument("--copy-last", action="store_true", help="Copy the full last dictation via wl-copy")
    args = parser.parse_args()

    cli = resolve_cli()
    service_unit = resolve_service_unit()

    if args.copy_last:
        return copy_last(cli)

    payload = read_fast_snapshot(cli, service_unit) if args.fast else read_full_snapshot(cli, service_unit)
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
