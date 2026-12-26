"""Instant local fast-path command router (English + Bengali + Banglish).

Adapted from Freefall (`src/freefall/instant.py`) so deterministic OS and browser
commands execute locally in milliseconds without waiting for cloud round-trips.
"""

from __future__ import annotations

from dataclasses import dataclass
import re
from typing import Any

# Common browser names to keep browser-only tab shortcuts safe
BROWSER_NAMES = frozenset({
    "safari",
    "google chrome",
    "chrome",
    "arc",
    "brave browser",
    "brave",
    "firefox",
    "microsoft edge",
    "edge",
    "orion",
    "vivaldi",
    "zen",
    "zen browser",
    "opera",
})

# Spoken/phonetic aliases -> canonical macOS app name matching hints
APP_ALIASES: dict[str, list[str]] = {
    "claude": ["Claude", "Claude Desktop"],
    "ক্লড": ["Claude", "Claude Desktop"],
    "chrome": ["Google Chrome", "Chrome"],
    "ক্রোম": ["Google Chrome", "Chrome"],
    "brave": ["Brave Browser", "Brave"],
    "ব্রেভ": ["Brave Browser", "Brave"],
    "safari": ["Safari"],
    "সাফারি": ["Safari"],
    "preview": ["Preview"],
    "প্রিভিউ": ["Preview"],
    "finder": ["Finder"],
    "ফাইন্ডার": ["Finder"],
    "terminal": ["Terminal"],
    "টার্মিনাল": ["Terminal"],
    "notes": ["Notes"],
    "নোটস": ["Notes"],
    "spotify": ["Spotify"],
    "স্পটিফাই": ["Spotify"],
    "music": ["Music", "Amazon Music"],
    "vs code": ["Visual Studio Code", "Code"],
    "vscode": ["Visual Studio Code", "Code"],
    "code": ["Visual Studio Code"],
    "antigravity": ["Antigravity"],
    "mail": ["Mail"],
    "messages": ["Messages"],
    "whatsapp": ["WhatsApp"],
    "হোয়াটসঅ্যাপ": ["WhatsApp"],
    "হোয়াটসঅ্যাপ": ["WhatsApp"],
    "slack": ["Slack"],
    "zoom": ["zoom.us", "Zoom"],
    "discord": ["Discord"],
}

_STRIP_FILLER_RE = re.compile(
    r"^(?:please\s+|hey\s+daisy[,\s]+|daisy[,\s]+|can\s+you\s+|could\s+you\s+|দয়া\s+করে\s+|প্লিজ\s+|ডেইজি[,\s]+)+",
    re.I,
)
_TRAILING_FILLER_RE = re.compile(r"(?:\s+(?:please|প্লিজ|এখন|now|to|একটু))?[.!?।]*$", re.I)

# Multi-clause requests should go to the full planner instead of fast-path
_MULTI_CLAUSE_RE = re.compile(r"\b(?:and\s+then|after\s+that|তারপর|এবং\s+(?:খোল|বন্ধ|কর))\b", re.I)


@dataclass(frozen=True)
class FastIntent:
    action: str  # quit_app | open_app | scroll | press | set_volume | minimize
    target: str = ""
    keys: tuple[str, ...] = ()
    dy: int = 0
    volume_delta: int | None = None
    muted: bool | None = None
    reply_hint: str = ""


def resolve_app_match(query: str, running_apps: list[dict[str, Any]]) -> dict[str, Any] | None:
    """Resolve a user-spoken app name against live running apps (fuzzy/alias-aware)."""
    raw = (query or "").strip()
    if not raw:
        return None
    low = raw.lower()
    candidates = [low] + [a.lower() for a in APP_ALIASES.get(low, [])]

    # 1. Exact localized name or bundle id match
    for app in running_apps:
        name = str(app.get("name", "")).strip()
        bid = str(app.get("bundle_id", "")).strip().lower()
        nlow = name.lower()
        if any(c == nlow or c == bid for c in candidates):
            return app

    # 2. Substring / word containment match
    for app in running_apps:
        name = str(app.get("name", "")).strip()
        bid = str(app.get("bundle_id", "")).strip().lower()
        nlow = name.lower()
        if any((c in nlow or nlow in c or c in bid) for c in candidates if len(c) >= 3):
            return app

    return None


def _clean_utterance(text: str) -> str:
    s = (text or "").strip().replace("’", "'")
    s = _STRIP_FILLER_RE.sub("", s).strip()
    s = _TRAILING_FILLER_RE.sub("", s).strip()
    return s


def match_fast_command(
    text: str,
    *,
    frontmost_app: str | None = None,
) -> FastIntent | None:
    """Match deterministic EN/Bengali/Banglish OS commands in <1ms, else None."""
    s = _clean_utterance(text)
    if not s or len(s) > 100 or _MULTI_CLAUSE_RE.search(s):
        return None
    low = s.lower()

    # 1. Close / Quit app (EN + Bengali + Banglish)
    m_quit = (
        re.fullmatch(r"(?:close|quit|exit|stop|kill)\s+(.+?)(?:\s+app)?", low)
        or re.fullmatch(r"(.+?)\s+(?:বন্ধ\s+কর(?:ো|ুন)?|বন্ধ\s+করে\s+দাও|কেটে\s+দাও|bandh\s+kor(?:o)?|bondho\s+kor(?:o)?|off\s+kor(?:o)?|quit\s+kor(?:o)?)", s, re.I)
        or re.fullmatch(r"(?:বন্ধ\s+কর(?:ো|ুন)?|bandh\s+kor(?:o)?|bondho\s+kor(?:o)?)\s+(.+)", s, re.I)
    )
    if m_quit:
        app_q = m_quit.group(1).strip(" \"'.,")
        if app_q and app_q not in ("tab", "this tab", "window", "it", "daisy", "ডেইজি"):
            return FastIntent(
                action="quit_app",
                target=app_q,
                reply_hint=f"{app_q} বন্ধ করেছি।",
            )

    # 2. Open / Launch app (EN + Bengali + Banglish)
    m_open = (
        re.fullmatch(r"(?:open|launch|start|switch\s+to)\s+(.+?)(?:\s+app)?", low)
        or re.fullmatch(r"(.+?)\s+(?:খোল(?:ো|ুন)?|খুলো|খুলে\s+দাও|চালু\s+কর(?:ো|ুন)?|khol(?:o)?|khulo|chalu\s+kor(?:o)?|open\s+kor(?:o|e\s+dao)?)", s, re.I)
        or re.fullmatch(r"(?:খোল(?:ো|ুন)?|খুলো|khol(?:o)?|chalu\s+kor(?:o)?)\s+(.+)", s, re.I)
    )
    if m_open:
        target = m_open.group(1).strip(" \"'.,")
        if target and target not in ("tab", "new tab", "find", "settings", "browser") and " " not in target or target.lower() in APP_ALIASES:
            return FastIntent(
                action="open_app",
                target=target,
                reply_hint=f"{target} খুলেছি।",
            )

    # 3. Tabs (next / previous / new / close tab)
    if re.fullmatch(r"(?:(?:go|switch)\s+to\s+)?(?:the\s+)?next\s+tab|পরের\s+ট্যাব(?:ে\s+যাও)?|porer\s+tab", low):
        return FastIntent(action="press", keys=("control", "tab"), reply_hint="Next tab.")
    if re.fullmatch(r"(?:(?:go|switch)\s+to\s+)?(?:the\s+)?(?:previous|prev)\s+tab|আগের\s+ট্যাব(?:ে\s+যাও)?|ager\s+tab", low):
        return FastIntent(action="press", keys=("control", "shift", "tab"), reply_hint="Previous tab.")
    if re.fullmatch(r"(?:open\s+)?(?:a\s+)?new\s+tab|নতুন\s+ট্যাব|notun\s+tab", low):
        return FastIntent(action="press", keys=("cmd", "t"), reply_hint="New tab.")
    if re.fullmatch(r"close\s+(?:this\s+)?tab|ট্যাব\s+বন্ধ\s+কর(?:ো)?|tab\s+bondho\s+kor(?:o)?", low):
        return FastIntent(action="press", keys=("cmd", "w"), reply_hint="Closed tab.")

    # 4. Scroll (EN + Bengali + Banglish)
    if m_sc := re.fullmatch(r"scroll\s+(up|down)(?:\s+(\d{1,2}))?", low):
        direction = m_sc.group(1)
        steps = int(m_sc.group(2) or 5)
        dy = steps * 2 if direction == "up" else -(steps * 2)
        return FastIntent(action="scroll", dy=dy, reply_hint=f"Scrolled {direction}.")
    if re.fullmatch(r"(?:page\s+down|scroll\s+down\s+a\s+page|নিচে\s+(?:স্ক্রল\s+কর(?:ো|ুন)?|নামাও|নামো|যাও)|স্ক্রল\s+ডাউন|niche\s+(?:scroll\s+kor(?:o)?|namao|jao)|একটু\s+নিচে\s+(?:যাও|নামাও))", low):
        return FastIntent(action="scroll", dy=-14, reply_hint="Scrolled down.")
    if re.fullmatch(r"(?:page\s+up|scroll\s+up\s+a\s+page|উপরে\s+(?:স্ক্রল\s+কর(?:ো|ুন)?|ওঠো|উঠো|তোলো|যাও)|স্ক্রল\s+আপ|upore\s+(?:scroll\s+kor(?:o)?|otho|utho|jao)|একটু\s+উপরে\s+(?:যাও|ওঠো))", low):
        return FastIntent(action="scroll", dy=14, reply_hint="Scrolled up.")

    # 5. Browser navigation / zoom
    if re.fullmatch(r"zoom\s+in|জুম\s+ইন", low):
        return FastIntent(action="press", keys=("cmd", "="), reply_hint="Zoomed in.")
    if re.fullmatch(r"zoom\s+out|জুম\s+আউট", low):
        return FastIntent(action="press", keys=("cmd", "-"), reply_hint="Zoomed out.")
    if frontmost_app and frontmost_app.lower() in BROWSER_NAMES:
        if re.fullmatch(r"(?:reload|refresh)(?:\s+(?:the|this)\s+page)?", low):
            return FastIntent(action="press", keys=("cmd", "r"), reply_hint="Reloaded.")
        if re.fullmatch(r"(?:go\s+)?back", low):
            return FastIntent(action="press", keys=("cmd", "["), reply_hint="Back.")
        if re.fullmatch(r"(?:go\s+)?forward", low):
            return FastIntent(action="press", keys=("cmd", "]"), reply_hint="Forward.")

    # 6. Volume / Mute (EN + Bengali + Banglish)
    if re.fullmatch(r"(?:mute|mute\s+(?:the\s+)?(?:sound|audio|volume)|মিউট\s+কর(?:ো)?|সাউন্ড\s+বন্ধ\s+কর(?:ো)?|sound\s+off\s+kor(?:o)?)", low):
        return FastIntent(action="set_volume", muted=True, reply_hint="Muted.")
    if re.fullmatch(r"(?:unmute|unmute\s+(?:the\s+)?(?:sound|audio|volume)|আনমিউট\s+কর(?:ো)?|সাউন্ড\s+অন\s+কর(?:ো)?)", low):
        return FastIntent(action="set_volume", muted=False, reply_hint="Unmuted.")
    if re.fullmatch(r"(?:volume\s+up|increase\s+volume|louder|ভলিউম\s+বাড়াও|আওয়াজ\s+বাড়াও|volume\s+barhao|volume\s+bara(?:o)?)", low):
        return FastIntent(action="set_volume", volume_delta=15, reply_hint="Volume up.")
    if re.fullmatch(r"(?:volume\s+down|decrease\s+volume|quieter|ভলিউম\s+কমাও|আওয়াজ\s+কমাও|volume\s+komao|volume\s+koma(?:o)?)", low):
        return FastIntent(action="set_volume", volume_delta=-15, reply_hint="Volume down.")

    # 7. Minimize window
    if re.fullmatch(r"minimi[sz]e(?:\s+(?:this|the)?\s*window)?|মিনিমাইজ\s+কর(?:ো)?|minimize\s+kor(?:o)?", low):
        return FastIntent(action="minimize", reply_hint="Minimized.")

    return None
