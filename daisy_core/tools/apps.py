from __future__ import annotations

import subprocess
import urllib.parse
from typing import Any


def _run_osascript(script: str) -> str:
    res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=10)
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or "AppleScript error")
    return res.stdout.strip()


def open_app(app_name: str) -> dict[str, Any]:
    res = subprocess.run(["open", "-a", app_name], capture_output=True, text=True, timeout=8)
    if res.returncode != 0:
        return {"ok": False, "error": res.stderr.strip() or f"Could not open {app_name}"}
    return {"ok": True, "opened": app_name}


def quit_app(app_name: str) -> dict[str, Any]:
    safe_name = app_name.replace('"', '\\"')
    _run_osascript(f'tell application "{safe_name}" to quit')
    return {"ok": True, "quit": app_name}


def list_running_apps() -> dict[str, Any]:
    out = _run_osascript(
        'tell application "System Events" to get name of (processes where background only is false)'
    )
    apps = [a.strip() for a in out.split(",") if a.strip()]
    return {"running_apps": apps}


def create_reminder(title: str, notes: str = "") -> dict[str, Any]:
    t = title.replace('"', '\\"')
    n = notes.replace('"', '\\"')
    script = f'''
    tell application "Reminders"
        tell list "Reminders"
            make new reminder with properties {{name:"{t}", body:"{n}"}}
        end tell
    end tell
    '''
    try:
        _run_osascript(script)
        return {"ok": True, "title": title}
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def play_media(query_or_action: str) -> dict[str, Any]:
    q = query_or_action.strip().lower()
    if q in ("play", "pause", "toggle"):
        # Try Spotify then Music
        for app in ("Spotify", "Music"):
            try:
                _run_osascript(f'tell application "{app}" to playpause')
                return {"ok": True, "app": app, "action": "playpause"}
            except Exception:
                continue
        return {"ok": False, "error": "Neither Spotify nor Music responded."}
    elif q == "next":
        for app in ("Spotify", "Music"):
            try:
                _run_osascript(f'tell application "{app}" to next track')
                return {"ok": True, "app": app, "action": "next"}
            except Exception:
                continue
        return {"ok": False, "error": "Could not skip track."}
    elif q == "previous":
        for app in ("Spotify", "Music"):
            try:
                _run_osascript(f'tell application "{app}" to previous track')
                return {"ok": True, "app": app, "action": "previous"}
            except Exception:
                continue
        return {"ok": False, "error": "Could not go to previous track."}
    else:
        encoded = urllib.parse.quote_plus(query_or_action.strip())
        url = f"https://www.youtube.com/results?search_query={encoded}"
        subprocess.run(["open", url], capture_output=True, timeout=6)
        return {"ok": True, "opened_youtube_search": query_or_action}
