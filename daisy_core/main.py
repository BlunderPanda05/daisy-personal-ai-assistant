from __future__ import annotations

import asyncio
import base64
import json
import os
from pathlib import Path
import sys
from typing import Any

from daisy_core.automation.controller import AutomationCoordinator
from daisy_core.config import DEFAULT_MODEL
from daisy_core.knowledge.indexer import (
    SecondBrainIndex,
    load_configured_folders,
    save_configured_folders,
)
from daisy_core.memory.store import MemoryStore
from daisy_core.providers.gemini_live import GeminiLiveProvider
from daisy_core.tools.safety import ConfirmationGate
from daisy_core.tools.vision import VisionCoordinator
from daisy_core.tools.workflows import (
    WorkflowManager,
    load_workflow_config,
    save_workflow_config,
)
from daisy_core.wakeword.detector import WakeWordDetector


class DaisyCoreDaemon:
    """Async NDJSON daemon bridging Swift HUD/Audio/Vision with Gemini Live, Tools, Second Brain & Workflows."""

    def __init__(self) -> None:
        self.memory = MemoryStore()
        self.second_brain = SecondBrainIndex()
        self.workflows = WorkflowManager(self.memory)
        self.gate = ConfirmationGate()
        self.vision = VisionCoordinator()
        self.automation = AutomationCoordinator()
        self.provider = GeminiLiveProvider(
            emit=self.emit,
            memory_store=self.memory,
            confirmation_gate=self.gate,
            vision=self.vision,
            second_brain=self.second_brain,
            workflows=self.workflows,
            automation=self.automation,
        )
        self.wakeword = WakeWordDetector()
        self._write_lock = asyncio.Lock()
        self._session_active = False
        self._api_key = os.environ.get("GEMINI_API_KEY", "").strip()
        # start/stop run on their own worker so a slow WebSocket close can never freeze the stdin reader
        self._lifecycle: asyncio.Queue[tuple[str, dict[str, Any]]] = asyncio.Queue()
        self._lifecycle_task: asyncio.Task[None] | None = None

    async def _lifecycle_worker(self) -> None:
        while True:
            action, params = await self._lifecycle.get()
            # Coalesce: only the newest lifecycle request matters (stop,start -> start ; start,stop -> stop)
            while not self._lifecycle.empty():
                action, params = self._lifecycle.get_nowait()
            try:
                if action == "start":
                    await self.provider.start_session(**params)
                else:
                    await self.provider.stop_session()
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                await self.emit({"type": "error", "message": f"session {action} failed: {exc}"})

    async def emit(self, payload: dict[str, Any]) -> None:
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        async with self._write_lock:
            sys.stdout.write(line)
            sys.stdout.flush()

    async def handle_command(self, msg: dict[str, Any]) -> None:
        cmd = msg.get("cmd", "")

        if cmd == "ping":
            await self.emit({
                "type": "pong",
                "memories": self.memory.list_memories(),
                "second_brain": self.second_brain.stats(),
                "workflow_config": load_workflow_config(),
                "workflow_status": self.workflows.status(),
            })

        elif cmd == "start_session":
            api_key = (msg.get("api_key") or self._api_key).strip()
            if not api_key:
                await self.emit({"type": "error", "message": "Missing Gemini API key."})
                return
            self._api_key = api_key
            self._session_active = True
            snap = msg.get("running_apps_snapshot")
            if isinstance(snap, dict):
                self.automation.update_live_apps(snap)
            live_apps_ctx = self.automation.live_context_summary()
            mem_ctx = self.memory.get_context_block()
            combined_ctx = (mem_ctx + "\n\n" + live_apps_ctx).strip() if live_apps_ctx else mem_ctx
            # Synchronous half: old session stops receiving audio NOW, new speech is buffered for the new session
            self.provider.request_start()
            self._lifecycle.put_nowait((
                "start",
                {
                    "sid": int(msg.get("sid", 0) or 0),
                    "api_key": api_key,
                    "model": msg.get("model") or DEFAULT_MODEL,
                    "voice_name": msg.get("voice", "Leda"),
                    "memory_context": combined_ctx,
                },
            ))

        elif cmd == "stop_session":
            self._session_active = False
            self.provider.request_stop()
            self._lifecycle.put_nowait(("stop", {}))

        elif cmd == "audio_in":
            raw_b64 = msg.get("data", "")
            if not raw_b64:
                return
            pcm = base64.b64decode(raw_b64)
            if self._session_active:
                await self.provider.send_audio(pcm)
            elif self.wakeword.is_enabled:
                if self.wakeword.process_pcm(pcm):
                    await self.emit({"type": "wake_triggered"})

        elif cmd == "end_turn":
            if self._session_active:
                await self.provider.end_user_turn()

        elif cmd == "interrupt":
            if self._session_active:
                await self.provider.interrupt_speaking()

        elif cmd == "text_in":
            await self.provider.send_text(msg.get("text", ""))

        elif cmd == "confirm_response":
            req_id = msg.get("request_id", "")
            approved = bool(msg.get("approved", False))
            self.gate.resolve(req_id, approved)

        elif cmd == "screen_captured":
            self.vision.resolve_capture(
                msg.get("request_id", ""),
                msg.get("image_b64"),
                msg.get("error"),
                msg.get("ocr_text", ""),
            )

        elif cmd == "running_apps_update":
            snap = msg.get("snapshot")
            if isinstance(snap, dict):
                self.automation.update_live_apps(snap)

        elif cmd == "ax_result":
            req_id = str(msg.get("request_id", ""))
            res = msg.get("result")
            if req_id and isinstance(res, dict):
                self.automation.resolve_ipc_result(req_id, res)

        elif cmd == "automation_aborted":
            reason = str(msg.get("reason", "User aborted"))
            self.automation.abort_all(reason)

        elif cmd == "local_fast_command":
            text = str(msg.get("text", ""))
            res = await self.automation.run_fast_intent(text, emit=self.emit, gate=self.gate)
            await self.emit({"type": "fast_path_done", **res})

        elif cmd == "preview_voice":
            api_key = (msg.get("api_key") or self._api_key).strip()
            if not api_key:
                await self.emit({
                    "type": "preview_done",
                    "voice": msg.get("voice", "Leda"),
                    "ok": False,
                    "error": "Missing Gemini API key.",
                })
                return
            asyncio.create_task(
                self.provider.preview_voice(
                    api_key=api_key,
                    model=msg.get("model") or DEFAULT_MODEL,
                    voice_name=msg.get("voice", "Leda"),
                )
            )

        elif cmd == "memory_list":
            await self.emit({"type": "memories", "items": self.memory.list_memories()})

        elif cmd == "memory_add":
            self.memory.add_memory(msg.get("category", "PREFERENCE"), msg.get("content", ""))
            await self.emit({"type": "memories", "items": self.memory.list_memories()})

        elif cmd == "memory_delete":
            mem_id = int(msg.get("id", 0))
            self.memory.delete_memory(mem_id)
            await self.emit({"type": "memories", "items": self.memory.list_memories()})

        # Second Brain IPC
        elif cmd == "second_brain_status":
            await self.emit({
                "type": "second_brain_stats",
                "stats": self.second_brain.stats(),
                "documents": self.second_brain.list_documents()[:60],
            })

        elif cmd == "second_brain_set_folders":
            folders = [str(f) for f in msg.get("folders", [])]
            save_configured_folders(folders)
            await self.emit({
                "type": "second_brain_stats",
                "stats": self.second_brain.stats(),
                "documents": self.second_brain.list_documents()[:60],
            })

        elif cmd == "second_brain_sync":
            api_key = (msg.get("api_key") or self._api_key).strip()
            result = await asyncio.to_thread(self.second_brain.sync_folders, None, api_key)
            await self.emit({
                "type": "second_brain_stats",
                "stats": result,
                "documents": self.second_brain.list_documents()[:60],
                "sync_result": result,
            })

        # Workflow IPC
        elif cmd == "workflow_get_config":
            await self.emit({
                "type": "workflow_config",
                "config": load_workflow_config(),
                "status": self.workflows.status(),
            })

        elif cmd == "workflow_save_config":
            cfg = dict(msg.get("config", {}))
            save_workflow_config(cfg)
            await self.emit({
                "type": "workflow_config",
                "config": load_workflow_config(),
                "status": self.workflows.status(),
            })

        elif cmd == "workflow_activate":
            res = await asyncio.to_thread(
                self.workflows.activate,
                msg.get("mode", "study"),
                msg.get("duration_minutes"),
            )
            await self.emit({"type": "workflow_update", **self.workflows.status(), "result": res})

        elif cmd == "workflow_set_duration":
            mins = int(msg.get("duration_minutes", 25))
            st = await asyncio.to_thread(self.workflows.set_duration, mins)
            await self.emit({"type": "workflow_update", **st})

        elif cmd == "workflow_toggle_pause":
            st = await asyncio.to_thread(self.workflows.toggle_pause)
            await self.emit({"type": "workflow_update", **st})

        elif cmd == "workflow_end":
            res = await asyncio.to_thread(self.workflows.end, msg.get("notes", ""))
            await self.emit({"type": "workflow_update", **self.workflows.status(), "result": res})
            await self.emit({"type": "memories", "items": self.memory.list_memories()})

    async def run(self) -> None:
        await self.emit({
            "type": "ready",
            "memories": self.memory.list_memories(),
            "second_brain": self.second_brain.stats(),
            "workflow_config": load_workflow_config(),
            "workflow_status": self.workflows.status(),
        })
        self._lifecycle_task = asyncio.create_task(self._lifecycle_worker())
        loop = asyncio.get_running_loop()
        reader = asyncio.StreamReader(limit=16 * 1024 * 1024)
        protocol = asyncio.StreamReaderProtocol(reader)
        await loop.connect_read_pipe(lambda: protocol, sys.stdin)

        while True:
            raw = await reader.readline()
            if not raw:
                break
            line = raw.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
                await self.handle_command(msg)
            except Exception as exc:
                await self.emit({"type": "error", "message": str(exc)})

        if self._lifecycle_task is not None:
            self._lifecycle_task.cancel()
        await self.provider.stop_session()


def main() -> None:
    log_dir = Path.home() / "Library" / "Logs" / "Daisy"
    log_dir.mkdir(parents=True, exist_ok=True)
    try:
        asyncio.run(DaisyCoreDaemon().run())
    except KeyboardInterrupt:
        pass
    except BaseException:
        import traceback
        (log_dir / "core_crash.log").write_text(traceback.format_exc(), encoding="utf-8")
        raise


if __name__ == "__main__":
    main()
