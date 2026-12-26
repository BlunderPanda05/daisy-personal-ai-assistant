from __future__ import annotations

import asyncio
import uuid
from pathlib import Path
from typing import Any, Awaitable, Callable

EmitFn = Callable[[dict[str, Any]], Awaitable[None]]

PROTECTED_ROOTS = (
    Path("/System"),
    Path("/Library"),
    Path("/usr"),
    Path("/bin"),
    Path("/sbin"),
    Path("/private/etc"),
    Path("/private/var/db"),
    Path("/private/var/root"),
    Path("/Applications"),
)


def resolve_safe_user_path(raw_path: str) -> Path:
    """Resolve user path safely while preventing access to core macOS system directories."""
    p = Path(raw_path).expanduser().resolve()
    for root in PROTECTED_ROOTS:
        if p == root or root in p.parents:
            raise PermissionError(f"Access to protected macOS system path '{p}' is blocked.")
    return p


class ConfirmationGate:
    """Coordinates interactive destructive-action confirmation between Python tools and Swift HUD."""

    def __init__(self) -> None:
        self._pending: dict[str, asyncio.Future[bool]] = {}

    async def request(
        self,
        emit: EmitFn,
        *,
        title: str,
        summary: str,
        targets: list[str],
        risk_note: str,
        timeout_sec: float = 60.0,
    ) -> bool:
        req_id = str(uuid.uuid4())
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[bool] = loop.create_future()
        self._pending[req_id] = fut

        await emit({
            "type": "confirm_request",
            "request_id": req_id,
            "title": title,
            "summary": summary,
            "targets": targets[:12],
            "risk_note": risk_note,
        })

        try:
            return await asyncio.wait_for(fut, timeout=timeout_sec)
        except asyncio.TimeoutError:
            return False
        finally:
            self._pending.pop(req_id, None)

    def resolve(self, request_id: str, approved: bool) -> None:
        fut = self._pending.get(request_id)
        if fut and not fut.done():
            fut.set_result(approved)

    def resolve_latest(self, approved: bool) -> bool:
        """Allow voice confirmation ('Confirm' / 'Cancel') to resolve the latest pending gate."""
        if not self._pending:
            return False
        latest_id = list(self._pending.keys())[-1]
        self.resolve(latest_id, approved)
        return True
