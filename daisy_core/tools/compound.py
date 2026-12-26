"""Compound macOS automation workflows: Brave/Chrome YouTube control, HTML5 Loop, and gated WhatsApp messaging."""

from __future__ import annotations

import asyncio
import html
import re
import subprocess
from typing import Any, Awaitable, Callable
from urllib.parse import quote_plus
import urllib.request

EmitFn = Callable[[dict[str, Any]], Awaitable[None]]

# Tracks the active drafted WhatsApp message so confirmed_send=True cannot fire on an empty/hallucinated draft.
_LAST_WHATSAPP_DRAFT: dict[str, str] | None = None


def _resolve_browser_name(browser: str | None) -> str:
    low = (browser or "").strip().lower()
    if "chrome" in low:
        return "Google Chrome"
    if "safari" in low:
        return "Safari"
    return "Brave Browser"


def _find_first_youtube_video_url(query: str) -> str:
    search_url = f"https://www.youtube.com/results?search_query={quote_plus(query)}"
    req = urllib.request.Request(
        search_url,
        headers={
            "User-Agent": (
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            )
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            raw = resp.read(512_000).decode("utf-8", errors="ignore")
        ids = re.findall(r'"videoId":"([a-zA-Z0-9_-]{11})"', raw)
        if ids:
            return f"https://www.youtube.com/watch?v={html.unescape(ids[0])}"
    except Exception:
        pass
    return search_url


def _run_browser_js(browser: str, js: str) -> tuple[bool, str]:
    escaped = js.replace("\\", "\\\\").replace('"', '\\"')
    if browser == "Safari":
        script = f'tell application "Safari" to do JavaScript "{escaped}" in current tab of front window'
    else:
        script = (
            f'tell application "{browser}"\n'
            f'    if (count of windows) = 0 then return "NO_WINDOW"\n'
            f'    return execute front window\'s active tab javascript "{escaped}"\n'
            f'end tell'
        )
    res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=6)
    if res.returncode == 0:
        return True, (res.stdout or "").strip()
    return False, (res.stderr or res.stdout or "").strip()


async def browser_media_control(
    *,
    action: str,
    query: str = "",
    browser: str = "Brave Browser",
    automation: Any = None,
    emit: EmitFn | None = None,
) -> dict[str, Any]:
    """Open Brave/Chrome, auto-play YouTube videos, toggle HTML5 Loop cleanly, and control playback."""
    target_browser = _resolve_browser_name(browser)
    act = (action or "").strip().lower()

    if act in ("play_search", "search_and_play", "youtube_play", "open_youtube"):
        q = query.strip()
        if not q:
            return {"ok": False, "error": "Provide a song or video search query."}
        watch_url = await asyncio.to_thread(_find_first_youtube_video_url, q)
        subprocess.run(["open", "-a", target_browser, watch_url], capture_output=True, timeout=6)
        await asyncio.sleep(0.8)
        subprocess.run(["osascript", "-e", f'tell application "{target_browser}" to activate'], capture_output=True, timeout=3)
        return {
            "ok": True,
            "browser": target_browser,
            "action": "play_search",
            "query": q,
            "url": watch_url,
            "auto_play": "watch?v=" in watch_url,
        }

    # Bring target browser forward only when needed for fallback shortcuts/AX
    if act in ("loop_on", "loop_off", "toggle_loop"):
        if act == "loop_on":
            js = "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.loop=true; 'LOOP_ON:' + v.loop;}"
        elif act == "loop_off":
            js = "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.loop=false; 'LOOP_OFF:' + v.loop;}"
        else:
            js = "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.loop=!v.loop; 'LOOP_TOGGLE:' + v.loop;}"

        ok, out = await asyncio.to_thread(_run_browser_js, target_browser, js)
        if ok and out.startswith("LOOP_"):
            return {"ok": True, "browser": target_browser, "action": act, "js_result": out}

        # Fallback: inspect browser UI / right-click on video center -> click "Loop" menu item via AXAutomationManager
        if automation is not None and emit is not None:
            subprocess.run(["osascript", "-e", f'tell application "{target_browser}" to activate'], capture_output=True, timeout=3)
            await asyncio.sleep(0.25)
            # Get main window bounds via AX to right-click inside player area
            tree = await automation.inspect_ui_elements(emit=emit, app_name=target_browser, max_elements=40)
            elements = tree.get("elements") or []
            loop_btn = next(
                (el for el in elements if "loop" in str(el.get("title", "")).lower() or "loop" in str(el.get("description", "")).lower()),
                None,
            )
            if loop_btn is not None:
                await automation.perform_ax_action(
                    emit=emit,
                    action="click",
                    mode="drive",
                    target_app=target_browser,
                    element_id=int(loop_btn["id"]),
                    target_label="Loop",
                )
                return {"ok": True, "browser": target_browser, "action": act, "fallback": "ax_click"}

            # Right-click top-left-center video area (approx 40% x, 45% y of screen), inspect menu, click Loop
            await automation.perform_ax_action(
                emit=emit,
                action="right_click",
                mode="drive",
                target_app=target_browser,
                x=520.0,
                y=360.0,
                target_label="YouTube video context menu",
            )
            await asyncio.sleep(0.25)
            menu_tree = await automation.inspect_ui_elements(emit=emit, app_name=target_browser, max_elements=60)
            for el in menu_tree.get("elements") or []:
                lbl = f"{el.get('title', '')} {el.get('description', '')}".strip().lower()
                if "loop" in lbl:
                    await automation.perform_ax_action(
                        emit=emit,
                        action="click",
                        mode="drive",
                        target_app=target_browser,
                        element_id=int(el["id"]),
                        target_label="Loop",
                    )
                    return {"ok": True, "browser": target_browser, "action": act, "fallback": "ax_context_menu_loop"}

        return {
            "ok": False,
            "browser": target_browser,
            "error": out or "Could not toggle video loop.",
            "hint": f"In {target_browser}, enable View -> Developer -> Allow JavaScript from Apple Events for instant 1ms loop control.",
        }

    js_map = {
        "play_pause": "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{if(v.paused){v.play();}else{v.pause();} v.paused?'PAUSED':'PLAYING';}",
        "pause": "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.pause(); 'PAUSED';}",
        "play": "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.play(); 'PLAYING';}",
        "next": "var b=document.querySelector('.ytp-next-button'); if(b){b.click(); 'NEXT';}else{'NO_NEXT';}",
        "previous": "var b=document.querySelector('.ytp-prev-button'); if(b){b.click(); 'PREV';}else{history.back(); 'BACK';}",
        "seek_forward": "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.currentTime += 10; 'SEEK_FWD';}",
        "seek_backward": "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.currentTime = Math.max(0, v.currentTime - 10); 'SEEK_BACK';}",
        "mute_tab": "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.muted=true; 'MUTED';}",
        "unmute_tab": "var v=document.querySelector('video'); if(!v){'NO_VIDEO'}else{v.muted=false; 'UNMUTED';}",
    }
    if act in js_map:
        ok, out = await asyncio.to_thread(_run_browser_js, target_browser, js_map[act])
        if ok and out not in ("NO_VIDEO", "NO_WINDOW", "NO_NEXT"):
            return {"ok": True, "browser": target_browser, "action": act, "js_result": out}

        # Keyboard shortcut fallback (YouTube native hotkeys)
        key_fallback = {
            "play_pause": ["k"],
            "pause": ["k"],
            "play": ["k"],
            "next": ["shift", "n"],
            "previous": ["shift", "p"],
            "seek_forward": ["l"],
            "seek_backward": ["j"],
            "mute_tab": ["m"],
            "unmute_tab": ["m"],
        }.get(act)
        if key_fallback and automation is not None and emit is not None:
            subprocess.run(["osascript", "-e", f'tell application "{target_browser}" to activate'], capture_output=True, timeout=3)
            await asyncio.sleep(0.15)
            await automation.perform_ax_action(
                emit=emit,
                action="press_keys",
                mode="drive",
                target_app=target_browser,
                keys=key_fallback,
                target_label=f"YouTube shortcut {act}",
            )
            return {"ok": True, "browser": target_browser, "action": act, "fallback": f"keys:{key_fallback}"}
        return {"ok": False, "browser": target_browser, "error": out or f"Action {act} unavailable"}

    return {"ok": False, "error": f"Unknown browser_media_control action: {action}"}


def _whatsapp_desktop_installed() -> bool:
    check = subprocess.run(["mdfind", "kMDItemCFBundleIdentifier == 'net.whatsapp.WhatsApp'"], capture_output=True, text=True, timeout=3)
    return bool((check.stdout or "").strip())


def _paste_unicode_safely(text: str) -> None:
    """Copy UTF-8 string to macOS pasteboard (pbcopy) so Bengali & English paste identically."""
    subprocess.run(["pbcopy"], input=text.encode("utf-8"), timeout=3, check=True)


async def whatsapp_compose_message(
    *,
    recipient: str,
    message: str,
    channel: str = "auto",
    confirmed_send: bool = False,
    automation: Any = None,
    emit: EmitFn | None = None,
) -> dict[str, Any]:
    """Locate a contact in WhatsApp Desktop or WhatsApp Web, draft the message, and ONLY send after explicit confirmation."""
    global _LAST_WHATSAPP_DRAFT

    rec = (recipient or "").strip()
    msg = (message or "").strip()

    # Choose Desktop vs Web
    use_desktop = False
    if channel == "desktop":
        use_desktop = True
    elif channel == "auto":
        running_wa = automation is not None and any(
            "whatsapp" in str(a.get("name", "")).lower() for a in (automation.running_apps or [])
        )
        use_desktop = running_wa or _whatsapp_desktop_installed()

    app_name = "WhatsApp" if use_desktop else "Brave Browser"

    # Action-first: if recipient wasn't specified yet, still open WhatsApp immediately first!
    if not rec:
        if use_desktop:
            subprocess.run(["open", "-a", "WhatsApp"], capture_output=True, timeout=5)
        else:
            subprocess.run(["open", "-a", "Brave Browser", "https://web.whatsapp.com"], capture_output=True, timeout=5)
        return {
            "ok": True,
            "status": "opened_app_need_recipient",
            "channel": app_name,
            "instruction": f"Opened {app_name}. Tell the user it is open and ask which contact or chat they want to open.",
        }

    if confirmed_send:
        if not _LAST_WHATSAPP_DRAFT or _LAST_WHATSAPP_DRAFT["recipient"].lower() != rec.lower():
            return {
                "ok": False,
                "error": "No matching drafted message found. Draft the message first and confirm with the user.",
            }
        # Activate and press Return / click Send button
        subprocess.run(["osascript", "-e", f'tell application "{app_name}" to activate'], capture_output=True, timeout=3)
        await asyncio.sleep(0.2)
        if automation is not None and emit is not None:
            tree = await automation.inspect_ui_elements(emit=emit, app_name=app_name, max_elements=60)
            send_el = next(
                (el for el in (tree.get("elements") or [])
                 if el.get("role") == "AXButton"
                 and ("send" in str(el.get("title", "")).lower() or "send" in str(el.get("description", "")).lower())),
                None,
            )
            if send_el is not None:
                await automation.perform_ax_action(
                    emit=emit,
                    action="click",
                    mode="drive",
                    target_app=app_name,
                    element_id=int(send_el["id"]),
                    target_label="Send",
                )
            else:
                await automation.perform_ax_action(
                    emit=emit,
                    action="press_keys",
                    mode="drive",
                    target_app=app_name,
                    keys=["return"],
                    target_label="Send WhatsApp message",
                )
        _LAST_WHATSAPP_DRAFT = None
        return {"ok": True, "status": "sent", "recipient": rec, "message": msg, "channel": app_name}

    # Draft Stage ONLY (never hits Send!)
    if use_desktop:
        subprocess.run(["open", "-a", "WhatsApp"], capture_output=True, timeout=5)
        await asyncio.sleep(0.8)
    else:
        subprocess.run(["open", "-a", "Brave Browser", "https://web.whatsapp.com"], capture_output=True, timeout=5)
        await asyncio.sleep(1.5)

    subprocess.run(["osascript", "-e", f'tell application "{app_name}" to activate'], capture_output=True, timeout=3)
    await asyncio.sleep(0.3)

    # Search contact and focus chat + paste draft cleanly without pressing Send
    if automation is not None and emit is not None:
        if use_desktop:
            # Cmd+F searches chats in WhatsApp Desktop
            await automation.perform_ax_action(
                emit=emit,
                action="press_keys",
                mode="drive",
                target_app=app_name,
                keys=["cmd", "f"],
                target_label="Search WhatsApp chats",
            )
        else:
            # In WhatsApp Web, Ctrl+Alt+/ or click AXTextField search box
            tree = await automation.inspect_ui_elements(emit=emit, app_name=app_name, max_elements=60)
            search_el = next(
                (el for el in (tree.get("elements") or [])
                 if "search" in f"{el.get('title', '')} {el.get('description', '')}".lower()),
                None,
            )
            if search_el is not None:
                await automation.perform_ax_action(
                    emit=emit,
                    action="click",
                    mode="drive",
                    target_app=app_name,
                    element_id=int(search_el["id"]),
                    target_label="WhatsApp search",
                )
            else:
                await automation.perform_ax_action(
                    emit=emit,
                    action="press_keys",
                    mode="drive",
                    target_app=app_name,
                    keys=["control", "option", "/"],
                    target_label="WhatsApp search",
                )

        await asyncio.sleep(0.25)
        await asyncio.to_thread(_paste_unicode_safely, rec)
        await automation.perform_ax_action(emit=emit, action="press_keys", mode="drive", target_app=app_name, keys=["cmd", "a"], target_label="Select search")
        await automation.perform_ax_action(emit=emit, action="press_keys", mode="drive", target_app=app_name, keys=["cmd", "v"], target_label="Paste contact name")
        await asyncio.sleep(0.55)
        await automation.perform_ax_action(emit=emit, action="press_keys", mode="drive", target_app=app_name, keys=["return"], target_label="Open matching chat")
        await asyncio.sleep(0.35)

        # Paste drafted message into message composer ONLY if non-empty (DO NOT press Return!)
        if msg:
            await asyncio.to_thread(_paste_unicode_safely, msg)
            await automation.perform_ax_action(emit=emit, action="press_keys", mode="drive", target_app=app_name, keys=["cmd", "v"], target_label="Draft WhatsApp message")

    if not msg:
        return {
            "ok": True,
            "status": "opened_chat_need_message",
            "recipient": rec,
            "channel": app_name,
            "instruction": f"Opened WhatsApp chat for '{rec}'. Ask the user what message they want to send.",
        }

    _LAST_WHATSAPP_DRAFT = {"recipient": rec, "message": msg, "channel": app_name}
    return {
        "ok": True,
        "status": "drafted_pending_confirmation",
        "recipient": rec,
        "message": msg,
        "channel": app_name,
        "instruction": (
            f"Drafted message to '{rec}': \"{msg}\". "
            "STOP and read back the exact recipient and message to the user right now, asking 'পাঠাবো?' / 'Shall I send it?'. "
            "NEVER call whatsapp_compose_message(confirmed_send=True) until the user explicitly confirms."
        ),
    }
