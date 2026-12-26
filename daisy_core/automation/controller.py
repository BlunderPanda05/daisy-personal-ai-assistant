"""Automation coordinator bridging Python tools/fast-path with Swift AXUIElement & CGEvent executor."""

from __future__ import annotations

import asyncio
import json
import subprocess
import time
from typing import Any, Awaitable, Callable
import uuid

from .fast_path import APP_ALIASES, FastIntent, match_fast_command, resolve_app_match
from .safety_rules import KillSwitchState, assess_action_risk

EmitFn = Callable[[dict[str, Any]], Awaitable[None]]


class AutomationCoordinator:
    """Tracks live macOS running apps/frontmost window and executes AX/Drive/Background/Guide/Dry-Run actions."""

    def __init__(self) -> None:
        self.running_apps: list[dict[str, Any]] = []
        self.frontmost_app: str | None = None
        self.frontmost_window_title: str | None = None
        self.ax_trusted: bool = False
        self.kill_switch = KillSwitchState()
        self._pending: dict[str, asyncio.Future[dict[str, Any]]] = {}

    def update_live_apps(self, payload: dict[str, Any]) -> None:
        apps = payload.get("apps")
        if isinstance(apps, list):
            self.running_apps = [a for a in apps if isinstance(a, dict)]
        if "frontmost_app" in payload:
            self.frontmost_app = payload.get("frontmost_app") or None
        if "window_title" in payload:
            self.frontmost_window_title = payload.get("window_title") or None
        if "ax_trusted" in payload:
            self.ax_trusted = bool(payload.get("ax_trusted"))

    def resolve_ipc_result(self, request_id: str, payload: dict[str, Any]) -> None:
        fut = self._pending.pop(request_id, None)
        if fut and not fut.done():
            fut.set_result(payload)

    def abort_all(self, reason: str) -> None:
        self.kill_switch.trigger(reason)

    def live_context_summary(self) -> str:
        if not self.running_apps and not self.frontmost_app:
            return ""
        names = [str(a.get("name", "")) for a in self.running_apps if a.get("name")]
        unique_names = list(dict.fromkeys(names))[:30]
        parts = []
        if self.frontmost_app:
            win = f" (window: {self.frontmost_window_title})" if self.frontmost_window_title else ""
            parts.append(f"Frontmost app: {self.frontmost_app}{win}")
        if unique_names:
            parts.append("Currently open apps: " + ", ".join(unique_names))
        return "\n".join(parts)

    async def _call_swift(
        self,
        emit: EmitFn,
        cmd: str,
        payload: dict[str, Any],
        timeout: float = 4.0,
    ) -> dict[str, Any]:
        req_id = f"ax_{uuid.uuid4().hex[:10]}"
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[dict[str, Any]] = loop.create_future()
        self._pending[req_id] = fut
        await emit({"type": cmd, "request_id": req_id, **payload})
        try:
            return await asyncio.wait_for(fut, timeout=timeout)
        except asyncio.TimeoutError:
            self._pending.pop(req_id, None)
            return {"ok": False, "error": f"macOS helper timed out on {cmd}"}

    async def list_running_apps(self, emit: EmitFn | None = None) -> dict[str, Any]:
        if emit is not None:
            res = await self._call_swift(emit, "ax_list_apps", {}, timeout=2.5)
            if res.get("ok"):
                self.update_live_apps(res)
                return {
                    "ok": True,
                    "frontmost_app": self.frontmost_app,
                    "window_title": self.frontmost_window_title,
                    "ax_trusted": self.ax_trusted,
                    "running_apps": self.running_apps,
                }
        return {
            "ok": True,
            "frontmost_app": self.frontmost_app,
            "window_title": self.frontmost_window_title,
            "ax_trusted": self.ax_trusted,
            "running_apps": self.running_apps,
        }

    async def quit_app_smart(
        self,
        app_name: str,
        *,
        force: bool = False,
        emit: EmitFn | None = None,
        gate: Any = None,
    ) -> dict[str, Any]:
        """Resolve real NSWorkspace app first so 'Claude বন্ধ কর' / 'Close Claude' works cleanly."""
        if emit is not None and not self.running_apps:
            await self.list_running_apps(emit)

        matched = resolve_app_match(app_name, self.running_apps)
        target_name = str(matched["name"]) if matched else app_name.strip()
        bundle_id = str(matched.get("bundle_id", "")) if matched else ""
        pid = matched.get("pid") if matched else None

        risk = assess_action_risk(action="quit_app", target_label=target_name, force=force)
        if risk["verdict"] == "confirm" and gate is not None and emit is not None:
            approved = await gate.request_confirmation(
                emit=emit,
                title=f"Force Quit {target_name}?",
                summary=risk["reason"],
                targets=[target_name],
                risk_note="Unsaved changes in this app could be lost.",
            )
            if not approved:
                return {"ok": False, "cancelled": True, "message": f"Cancelled quitting {target_name}."}

        if emit is not None:
            res = await self._call_swift(
                emit,
                "ax_quit_app",
                {"app_name": target_name, "bundle_id": bundle_id, "pid": pid or 0, "force": force},
                timeout=3.5,
            )
            if res.get("ok"):
                return res

        # AppleScript / kill fallback if Swift helper unavailable (e.g., CLI unit test)
        safe = target_name.replace('"', '\\"')
        os_res = subprocess.run(
            ["osascript", "-e", f'tell application "{safe}" to quit'],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if os_res.returncode == 0:
            return {"ok": True, "quit": target_name}
        return {"ok": False, "error": os_res.stderr.strip() or f"{target_name} is not running."}

    async def open_app_smart(self, app_name: str, emit: EmitFn | None = None) -> dict[str, Any]:
        low = (app_name or "").strip().lower()
        candidates = [app_name.strip()] + [a for a in APP_ALIASES.get(low, []) if a.lower() != low]
        for cand in candidates:
            res = subprocess.run(["open", "-a", cand], capture_output=True, text=True, timeout=6)
            if res.returncode == 0:
                if emit is not None:
                    await self.list_running_apps(emit)
                return {"ok": True, "opened": cand}
        return {"ok": False, "error": f"Could not find or open app '{app_name}'."}

    async def adjust_volume_delta(self, delta: int | None = None, muted: bool | None = None) -> dict[str, Any]:
        if muted is not None:
            subprocess.run(["osascript", "-e", f"set volume output muted {'true' if muted else 'false'}"], capture_output=True, timeout=3)
            return {"ok": True, "muted": muted}
        if delta is not None:
            cur_res = subprocess.run(
                ["osascript", "-e", "output volume of (get volume settings)"],
                capture_output=True,
                text=True,
                timeout=3,
            )
            try:
                cur = int((cur_res.stdout or "50").strip())
            except ValueError:
                cur = 50
            new_vol = max(0, min(100, cur + delta))
            subprocess.run(["osascript", "-e", f"set volume output volume {new_vol}"], capture_output=True, timeout=3)
            return {"ok": True, "volume": new_vol}
        return {"ok": False, "error": "Provide delta or muted."}

    async def run_fast_intent(self, text: str, emit: EmitFn | None = None, gate: Any = None) -> dict[str, Any]:
        t0 = time.monotonic()
        intent: FastIntent | None = match_fast_command(text, frontmost_app=self.frontmost_app)
        if intent is None:
            return {"matched": False}

        if intent.action == "quit_app":
            out = await self.quit_app_smart(intent.target, emit=emit, gate=gate)
        elif intent.action == "open_app":
            out = await self.open_app_smart(intent.target, emit=emit)
        elif intent.action == "press":
            out = await self.perform_ax_action(
                emit=emit,
                gate=gate,
                action="press_keys",
                keys=list(intent.keys),
                mode="drive",
            )
        elif intent.action == "scroll":
            out = await self.perform_ax_action(
                emit=emit,
                gate=gate,
                action="scroll",
                dy=intent.dy,
                mode="drive",
            )
        elif intent.action == "set_volume":
            out = await self.adjust_volume_delta(delta=intent.volume_delta, muted=intent.muted)
        elif intent.action == "minimize":
            out = await self.perform_ax_action(
                emit=emit,
                gate=gate,
                action="minimize",
                target_app=self.frontmost_app or "",
                mode="background",
            )
        else:
            return {"matched": False}

        elapsed_ms = round((time.monotonic() - t0) * 1000.0, 1)
        out["matched"] = True
        out["elapsed_ms"] = elapsed_ms
        out["reply_hint"] = intent.reply_hint
        return out

    async def inspect_ui_elements(
        self,
        *,
        emit: EmitFn,
        app_name: str | None = None,
        max_elements: int = 80,
    ) -> dict[str, Any]:
        return await self._call_swift(
            emit,
            "ax_inspect",
            {"app_name": app_name or "", "max_elements": max_elements},
            timeout=4.5,
        )

    async def perform_ax_action(
        self,
        *,
        emit: EmitFn | None,
        gate: Any = None,
        action: str,
        mode: str = "background",
        target_app: str = "",
        element_id: int | None = None,
        target_label: str = "",
        x: float | None = None,
        y: float | None = None,
        end_x: float | None = None,
        end_y: float | None = None,
        text: str = "",
        keys: list[str] | None = None,
        dy: int = 0,
        dx: int = 0,
        guide_label: str = "",
    ) -> dict[str, Any]:
        if emit is None:
            return {"ok": False, "error": "No UI helper connected."}

        if self.kill_switch.is_aborted:
            return {"ok": False, "aborted": True, "error": f"Automation aborted: {self.kill_switch.reason}"}

        norm_mode = (mode or "background").strip().lower()
        if norm_mode not in ("drive", "background", "guide", "dry-run"):
            norm_mode = "background"

        # 1. Guide mode: highlight UI location gently on screen without clicking/typing
        if norm_mode == "guide":
            return await self._call_swift(
                emit,
                "ax_act",
                {
                    "action": "guide",
                    "mode": "guide",
                    "app_name": target_app,
                    "element_id": element_id,
                    "x": x,
                    "y": y,
                    "label": guide_label or target_label or "Here",
                },
                timeout=3.5,
            )

        # 2. Safety Gate check (hard deny + risky action confirmation)
        if norm_mode != "dry-run":
            risk = assess_action_risk(
                action=action,
                text=text,
                target_label=target_label,
                keys=keys,
            )
            if risk["verdict"] == "deny":
                return {"ok": False, "denied": True, "error": risk["reason"]}
            if risk["verdict"] == "confirm" and gate is not None:
                approved = await gate.request_confirmation(
                    emit=emit,
                    title=f"Confirm UI Action: {action}",
                    summary=risk["reason"],
                    targets=[target_label or text or "+".join(keys or []) or action],
                    risk_note="You can also press Esc twice anytime to abort automation.",
                )
                if not approved:
                    return {"ok": False, "cancelled": True, "message": "User declined risky UI action."}

        payload = {
            "action": action,
            "mode": norm_mode,
            "app_name": target_app,
            "element_id": element_id,
            "x": x,
            "y": y,
            "end_x": end_x,
            "end_y": end_y,
            "text": text,
            "keys": keys or [],
            "dx": dx,
            "dy": dy,
        }
        return await self._call_swift(emit, "ax_act", payload, timeout=6.0)
