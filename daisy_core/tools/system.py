from __future__ import annotations

import subprocess
from typing import Any


def _run_osascript(script: str) -> str:
    res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=8)
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or "AppleScript error")
    return res.stdout.strip()


def get_battery_status() -> dict[str, Any]:
    res = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True, timeout=5)
    return {"raw": res.stdout.strip()}


def set_volume(level: int | None = None, muted: bool | None = None) -> dict[str, Any]:
    parts = []
    if level is not None:
        clamped = max(0, min(100, int(level)))
        parts.append(f"output volume {clamped}")
    if muted is not None:
        parts.append(f"output muted {'true' if muted else 'false'}")
    if not parts:
        return {"error": "Provide level (0-100) or muted boolean."}
    _run_osascript("set volume " + " ".join(parts))
    return {"ok": True, "volume": level, "muted": muted}


def toggle_dark_mode(enabled: bool) -> dict[str, Any]:
    val = "true" if enabled else "false"
    _run_osascript(f'tell application "System Events" to tell appearance preferences to set dark mode to {val}')
    return {"ok": True, "dark_mode": enabled}


def toggle_wifi(enabled: bool) -> dict[str, Any]:
    state = "on" if enabled else "off"
    # Detect Wi-Fi hardware device (usually en0 on MacBook Air M2)
    ports = subprocess.run(["networksetup", "-listallhardwareports"], capture_output=True, text=True, timeout=5).stdout
    dev = "en0"
    lines = ports.splitlines()
    for i, line in enumerate(lines):
        if "Wi-Fi" in line and i + 1 < len(lines) and "Device:" in lines[i + 1]:
            dev = lines[i + 1].split("Device:")[-1].strip()
            break
    res = subprocess.run(["networksetup", "-setairportpower", dev, state], capture_output=True, text=True, timeout=8)
    if res.returncode != 0:
        return {"ok": False, "error": res.stderr.strip()}
    return {"ok": True, "device": dev, "wifi": state}


def set_brightness(level: int) -> dict[str, Any]:
    """Adjust built-in display brightness roughly via AppleScript System Events / key codes if needed."""
    clamped = max(0, min(100, int(level)))
    # Step-based macOS brightness key fallback (16 steps) works reliably without private APIs
    steps = round(clamped / 100.0 * 16)
    try:
        # Reset down 16 then step up desired amount
        script = (
            'tell application "System Events"\n'
            'repeat 16 times\nkey code 145\nend repeat\n'
            f'repeat {steps} times\nkey code 144\nend repeat\n'
            'end tell'
        )
        _run_osascript(script)
        return {"ok": True, "brightness_approx_percent": clamped}
    except Exception as exc:
        return {"ok": False, "error": f"Requires Accessibility permission for brightness keys: {exc}"}


def open_url(url: str) -> dict[str, Any]:
    clean = url.strip()
    if not clean.startswith(("http://", "https://")):
        clean = "https://" + clean
    subprocess.run(["open", clean], capture_output=True, timeout=6)
    return {"ok": True, "opened_url": clean}
