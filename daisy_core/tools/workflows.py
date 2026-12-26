from __future__ import annotations

from datetime import datetime, timedelta
import json
from pathlib import Path
import subprocess
from typing import Any

from daisy_core.knowledge.indexer import app_support_dir
from daisy_core.memory.store import MemoryStore

DEFAULT_WORKFLOW_CONFIG: dict[str, Any] = {
    "study_duration_minutes": 45,
    "distraction_domains": [
        "youtube.com",
        "instagram.com",
        "facebook.com",
        "reddit.com",
        "x.com",
        "twitter.com",
        "netflix.com",
    ],
    "study_urls": [
        "https://music.amazon.in",
        "https://gemini.google.com",
    ],
    "study_apps": [],
    "research_apps": ["Google Chrome"],
    "dnd_on_shortcut": "Turn On Do Not Disturb",
    "dnd_off_shortcut": "Turn Off Do Not Disturb",
}


def workflow_config_path() -> Path:
    return app_support_dir() / "workflows_config.json"


def load_workflow_config() -> dict[str, Any]:
    p = workflow_config_path()
    if not p.exists():
        save_workflow_config(DEFAULT_WORKFLOW_CONFIG)
        return dict(DEFAULT_WORKFLOW_CONFIG)
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
        merged = dict(DEFAULT_WORKFLOW_CONFIG)
        merged.update(data)
        # Migrate legacy Preview/Notes study defaults to clean Chrome study tabs
        if merged.get("study_apps") == ["Preview", "Notes"]:
            merged["study_apps"] = []
        if not merged.get("study_urls"):
            merged["study_urls"] = list(DEFAULT_WORKFLOW_CONFIG["study_urls"])
        return merged
    except Exception:
        return dict(DEFAULT_WORKFLOW_CONFIG)


def save_workflow_config(cfg: dict[str, Any]) -> None:
    workflow_config_path().write_text(json.dumps(cfg, indent=2), encoding="utf-8")


def _close_distraction_tabs(domains: list[str]) -> list[str]:
    """Close distraction tabs in Safari & Google Chrome while preserving study tabs."""
    closed_summary: list[str] = []
    if not domains:
        return closed_summary

    cond_parts = [f'URL of t contains "{d}"' for d in domains]
    cond_expr = " or ".join(cond_parts)

    # Safari
    safari_script = f'''
    if application "Safari" is running then
        tell application "Safari"
            set closedCount to 0
            repeat with w in windows
                try
                    set badTabs to (every tab of w whose {cond_expr})
                    repeat with t in badTabs
                        close t
                        set closedCount to closedCount + 1
                    end repeat
                end try
            end repeat
            return closedCount as string
        end tell
    end if
    return "0"
    '''
    try:
        r = subprocess.run(["osascript", "-e", safari_script], capture_output=True, text=True, timeout=2)
        cnt = int((r.stdout or "0").strip() or "0")
        if cnt > 0:
            closed_summary.append(f"Safari: closed {cnt} distraction tab(s)")
    except Exception:
        pass

    # Google Chrome
    chrome_script = f'''
    if application "Google Chrome" is running then
        tell application "Google Chrome"
            set closedCount to 0
            repeat with w in windows
                try
                    set badTabs to (every tab of w whose {cond_expr})
                    repeat with t in badTabs
                        close t
                        set closedCount to closedCount + 1
                    end repeat
                end try
            end repeat
            return closedCount as string
        end tell
    end if
    return "0"
    '''
    try:
        r = subprocess.run(["osascript", "-e", chrome_script], capture_output=True, text=True, timeout=2)
        cnt = int((r.stdout or "0").strip() or "0")
        if cnt > 0:
            closed_summary.append(f"Chrome: closed {cnt} distraction tab(s)")
    except Exception:
        pass

    return closed_summary


def _run_focus_shortcut(name: str) -> str:
    if not name.strip():
        return "skipped"
    try:
        res = subprocess.run(["shortcuts", "run", name.strip()], capture_output=True, text=True, timeout=5)
        return "enabled" if res.returncode == 0 else f"shortcut '{name}' not configured"
    except Exception:
        return "unavailable"


class WorkflowManager:
    """Manages one-command Study, Research, and Break workflow modes + floating timer tracking."""

    def __init__(self, memory: MemoryStore) -> None:
        self._memory = memory
        self.active_mode: str | None = None
        self.started_at: datetime | None = None
        self.ends_at: datetime | None = None
        self.duration_minutes: int = 0
        self.needs_duration_picker: bool = False
        self.paused: bool = False
        self.paused_remaining_seconds: int = 0

    def activate(self, mode: str, duration_minutes: int | None = None) -> dict[str, Any]:
        norm = (mode or "study").strip().lower()
        if norm in ("break", "rest", "stop", "off"):
            return self.end(notes="Switched to Break Mode")

        cfg = load_workflow_config()
        if norm not in ("study", "research"):
            norm = "study"

        now = datetime.now()
        self.active_mode = norm
        self.started_at = now
        self.paused = False
        self.paused_remaining_seconds = 0

        if duration_minutes is not None and int(duration_minutes) > 0:
            mins = int(duration_minutes)
            self.duration_minutes = mins
            self.ends_at = now + timedelta(minutes=mins)
            self.needs_duration_picker = False
        elif norm == "study":
            # No duration spoken -> open Quick Duration Picker on the floating widget
            mins = 0
            self.duration_minutes = 0
            self.ends_at = None
            self.needs_duration_picker = True
        else:
            mins = int(cfg.get("study_duration_minutes", 45))
            self.duration_minutes = mins
            self.ends_at = now + timedelta(minutes=mins)
            self.needs_duration_picker = False

        actions_taken: list[str] = []

        if norm == "study":
            closed = _close_distraction_tabs(list(cfg.get("distraction_domains", [])))
            actions_taken.extend(closed)
            dnd = _run_focus_shortcut(str(cfg.get("dnd_on_shortcut", "")))
            actions_taken.append(f"Focus/DND: {dnd}")

            study_urls = list(cfg.get("study_urls", DEFAULT_WORKFLOW_CONFIG["study_urls"]))
            for url in study_urls:
                try:
                    res = subprocess.run(["open", "-a", "Google Chrome", str(url)], capture_output=True, text=True, timeout=5)
                    if res.returncode == 0:
                        actions_taken.append(f"Opened Chrome: {url}")
                except Exception:
                    pass

            for app in cfg.get("study_apps", []):
                if str(app) in ("Preview", "Notes"):
                    continue
                res = subprocess.run(["open", "-a", str(app)], capture_output=True, text=True, timeout=5)
                if res.returncode == 0:
                    actions_taken.append(f"Launched {app}")
        elif norm == "research":
            for app in cfg.get("research_apps", []):
                res = subprocess.run(["open", "-a", str(app)], capture_output=True, text=True, timeout=5)
                if res.returncode == 0:
                    actions_taken.append(f"Launched {app}")

        return {
            "ok": True,
            "mode": norm,
            "duration_minutes": mins,
            "needs_duration_picker": self.needs_duration_picker,
            "ends_at_iso": self.ends_at.isoformat() if self.ends_at else None,
            "actions_taken": actions_taken,
        }

    def set_duration(self, duration_minutes: int) -> dict[str, Any]:
        mins = max(1, int(duration_minutes))
        now = datetime.now()
        if not self.active_mode:
            self.active_mode = "study"
            self.started_at = now
        self.duration_minutes = mins
        self.ends_at = now + timedelta(minutes=mins)
        self.needs_duration_picker = False
        self.paused = False
        self.paused_remaining_seconds = 0
        return self.status()

    def toggle_pause(self) -> dict[str, Any]:
        if not self.active_mode or self.needs_duration_picker or not self.ends_at:
            return self.status()
        now = datetime.now()
        if not self.paused:
            self.paused_remaining_seconds = max(0, int((self.ends_at - now).total_seconds()))
            self.paused = True
        else:
            self.ends_at = now + timedelta(seconds=max(1, self.paused_remaining_seconds))
            self.paused = False
        return self.status()

    def status(self) -> dict[str, Any]:
        if not self.active_mode:
            return {
                "active": False,
                "mode": None,
                "remaining_seconds": 0,
                "total_seconds": 0,
                "needs_duration_picker": False,
                "paused": False,
            }
        if self.needs_duration_picker:
            return {
                "active": True,
                "mode": self.active_mode,
                "remaining_seconds": 0,
                "total_seconds": 0,
                "needs_duration_picker": True,
                "paused": False,
            }
        if not self.ends_at:
            return {
                "active": False,
                "mode": None,
                "remaining_seconds": 0,
                "total_seconds": 0,
                "needs_duration_picker": False,
                "paused": False,
            }
        rem = (
            self.paused_remaining_seconds
            if self.paused
            else max(0, int((self.ends_at - datetime.now()).total_seconds()))
        )
        return {
            "active": rem > 0,
            "mode": self.active_mode,
            "remaining_seconds": rem,
            "total_seconds": max(1, self.duration_minutes * 60),
            "remaining_minutes": round(rem / 60.0, 1),
            "needs_duration_picker": False,
            "paused": self.paused,
        }

    def end(self, notes: str = "") -> dict[str, Any]:
        prev_mode = self.active_mode
        elapsed_min = 0
        if self.started_at:
            elapsed_min = max(1, int((datetime.now() - self.started_at).total_seconds() // 60))

        self.active_mode = None
        self.started_at = None
        self.ends_at = None
        self.duration_minutes = 0
        self.needs_duration_picker = False
        self.paused = False
        self.paused_remaining_seconds = 0

        cfg = load_workflow_config()
        dnd = _run_focus_shortcut(str(cfg.get("dnd_off_shortcut", "")))

        if prev_mode:
            summary = f"Completed {prev_mode.title()} session ({elapsed_min} min)" + (f": {notes}" if notes else "")
            self._memory.add_memory("STUDY", summary)

        return {
            "ok": True,
            "ended_mode": prev_mode or "none",
            "elapsed_minutes": elapsed_min,
            "dnd": dnd,
        }
