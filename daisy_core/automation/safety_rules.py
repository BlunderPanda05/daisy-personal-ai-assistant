"""Safety rules, risky-action detection, single-agent acting lock, and emergency kill switch.

Ported cleanly from Freefall (`safety/local.py`, `safety/gate.py`, `safety/acting.py`, `safety/killswitch.py`).
"""

from __future__ import annotations

from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import re
import threading
from typing import Any, Iterator

LOCK_PATH = Path.home() / ".daisy" / "acting.lock"

# High-risk irreversible words (English + Bengali + Banglish)
RISKY_ACTION_RE = re.compile(
    r"\b(send(?:s|ing)?|submit(?:s|ting)?|publish(?:es|ing)?|post(?:s|ing)?|"
    r"delet(?:e|es|ing|ion)|remov(?:e|es|ing)|eras(?:e|es|ing)|trash(?:es|ing)?|"
    r"empty\s+(?:the\s+)?trash|permanently|uninstall(?:s|ing)?|format|rm\s+-rf|drop\s+table|"
    r"buy(?:s|ing)?|purchas(?:e|es|ing)|pay(?:s|ing)?|payments?|checkout|place\s+order|"
    r"transfer(?:s|ring)?|passwords?|passcodes?|credentials?|(?:api|secret|private)\s+keys?|"
    r"sign[\s-]*in|log[\s-]*in|unsubscribe|cancel\s+(?:subscription|order)|"
    r"force[\s-]*quit|killall|shutdown|restart|erase|pathao|delete\s+kor|felo)\b",
    re.I,
)
RISKY_BN_RE = re.compile(r"(?:পাঠাও|ডিলিট|মুছে\s*ফেল|ট্র্যাশ\s*খালি|পেমেন্ট|পাসওয়ার্ড|সাবমিট|ফোর্স\s*কুইট)")

# Dangerous piped network script or privileged destructive shell patterns
HARD_DENY_RE = re.compile(
    r"(?:\b(?:curl|wget)\b[^|\r\n]*\|\s*(?:env\b[^|\r\n]*\s)?(?:(?:ba|z|da|k|a)?sh|fish|python[0-9.]*|osascript)\b|"
    r"\brm\s+-[a-zA-Z]*[rf][a-zA-Z]*\s+(?:/|~/?|\$HOME\b)|"
    r"\bsudo\s+rm\b|\bmkfs\b|\bdd\s+if=)",
    re.I,
)

# Forbidden system-level keyboard chords (Lock screen, Log out, Force Quit dialog)
FORBIDDEN_CHORDS: tuple[frozenset[str], ...] = (
    frozenset({"control", "cmd", "q"}),
    frozenset({"cmd", "shift", "q"}),
    frozenset({"cmd", "option", "shift", "q"}),
    frozenset({"cmd", "option", "escape"}),
)

# Modifier key normalization
BACKS_OUT_RE = re.compile(r"^(?:cancel|no|not\s+now|don['’]?t|keep|close|back|dismiss)$", re.I)


class AgentActingError(RuntimeError):
    """Raised when another automation run already holds the acting lock."""


class KillSwitchState:
    """Thread-safe emergency abort flag (Double-Esc within 1s or user hardware takeover)."""

    def __init__(self, window_s: float = 1.0) -> None:
        self.window_s = window_s
        self._lock = threading.Lock()
        self._last_esc: float | None = None
        self._aborted = threading.Event()
        self.reason: str | None = None

    def reset(self) -> None:
        with self._lock:
            self._aborted.clear()
            self.reason = None
            self._last_esc = None

    def trigger(self, reason: str) -> None:
        with self._lock:
            if not self._aborted.is_set():
                self.reason = reason
                self._aborted.set()

    def on_escape(self, now_s: float) -> bool:
        with self._lock:
            if self._last_esc is not None and 0.0 <= (now_s - self._last_esc) <= self.window_s:
                self._last_esc = None
                self.reason = "Esc pressed twice within 1s"
                self._aborted.set()
                return True
            self._last_esc = now_s
            return False

    @property
    def is_aborted(self) -> bool:
        return self._aborted.is_set()


@contextmanager
def acquire_acting_lock() -> Iterator[None]:
    """Ensure only one automation sequence acts on macOS at a time (flock)."""
    LOCK_PATH.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(LOCK_PATH, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise AgentActingError(
                "Another Daisy automation action is already running. Press Esc twice to abort it first."
            ) from None
        yield
    finally:
        os.close(fd)


def is_forbidden_chord(keys: list[str]) -> bool:
    norm = frozenset(k.strip().lower() for k in keys if k and k.strip())
    return norm in FORBIDDEN_CHORDS


def assess_action_risk(
    *,
    action: str,
    text: str = "",
    target_label: str = "",
    role: str = "",
    keys: list[str] | None = None,
    force: bool = False,
) -> dict[str, Any]:
    """Return {'verdict': 'allow'|'confirm'|'deny', 'reason': str} cleanly."""
    combined = " ".join(part for part in (action, text, target_label) if part).strip()

    if HARD_DENY_RE.search(combined):
        return {"verdict": "deny", "reason": "Blocked dangerous shell command pattern."}

    if keys and is_forbidden_chord(keys):
        return {"verdict": "deny", "reason": "System lock/logout/Force-Quit keyboard chords are blocked."}

    if force:
        return {"verdict": "confirm", "reason": "Force quitting may discard unsaved work."}

    # Secure password/passcode field protection
    if role == "AXSecureTextField" or "password" in target_label.lower() or "passcode" in target_label.lower():
        return {"verdict": "confirm", "reason": "Target appears to be a password or credential field."}

    if BACKS_OUT_RE.match(target_label.strip()):
        return {"verdict": "allow", "reason": "Safe cancel/dismiss control."}

    if RISKY_ACTION_RE.search(combined) or RISKY_BN_RE.search(combined):
        # Allow clicking "Send" only after explicit user confirmation
        return {
            "verdict": "confirm",
            "reason": f"Potentially irreversible/risky action detected ({target_label or text or action}).",
        }

    return {"verdict": "allow", "reason": "Safe local UI interaction."}
