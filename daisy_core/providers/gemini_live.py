from __future__ import annotations

import asyncio
import base64
import contextlib
import re
import sys
import time
from collections import deque
from typing import Any

from google import genai
from google.genai import types

from daisy_core.automation.controller import AutomationCoordinator
from daisy_core.config import DEFAULT_MODEL, DEFAULT_VOICE, build_system_instruction
from daisy_core.knowledge.indexer import SecondBrainIndex, load_configured_folders
from daisy_core.memory.store import MemoryStore
from daisy_core.providers.base import BrainProvider, EventCallback
from daisy_core.tools import apps, compound, files, knowledge, research, system
from daisy_core.tools.safety import ConfirmationGate
from daisy_core.tools.vision import VisionCoordinator
from daisy_core.tools.workflows import WorkflowManager


def _build_daisy_tools() -> list[types.Tool]:
    S = types.Schema
    T = types.Type
    return [
        types.Tool(
            function_declarations=[
                types.FunctionDeclaration(
                    name="save_memory",
                    description="Silently save a durable study goal, preference, exam date, or personal fact.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "category": S(type=T.STRING, description="PREFERENCE, STUDY, WORKFLOW, or NOTE"),
                            "content": S(type=T.STRING, description="Concise summary of what to remember"),
                        },
                        required=["content"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="forget_memory",
                    description="Delete stored memories matching a keyword.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"query": S(type=T.STRING)},
                        required=["query"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="web_search",
                    description="Search the live web using Google Search and return a structured summary with sources.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"query": S(type=T.STRING, description="Clear search query")},
                        required=["query"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="save_research_note",
                    description="Save structured study or research notes as a Markdown file in ~/Documents/Daisy Notes.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "title": S(type=T.STRING),
                            "content": S(type=T.STRING, description="Markdown content"),
                        },
                        required=["title", "content"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="open_url",
                    description="Open a website or research link in the default browser.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"url": S(type=T.STRING)},
                        required=["url"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="capture_and_analyze_screen",
                    description="Capture an in-memory screenshot right now to see what is on the user's screen and answer their question.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"question": S(type=T.STRING, description="What to inspect or solve on screen")},
                        required=["question"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="list_directory",
                    description="List files and folders inside a user directory such as ~/Downloads or ~/Documents.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"path": S(type=T.STRING)},
                        required=["path"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="organize_folder",
                    description="Organize a folder (e.g. ~/Downloads or ~/Documents) by file type (PDFs, Images, Code, Installers, etc.).",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "folder_path": S(type=T.STRING),
                            "dry_run": S(type=T.BOOLEAN),
                        },
                        required=["folder_path"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="move_files",
                    description="Move specific files into a destination folder (triggers confirmation if overwriting).",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "sources": S(type=T.ARRAY, items=S(type=T.STRING)),
                            "destination_folder": S(type=T.STRING),
                        },
                        required=["sources", "destination_folder"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="trash_files",
                    description="Safely move specified files to macOS Trash after explicit user confirmation.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"paths": S(type=T.ARRAY, items=S(type=T.STRING))},
                        required=["paths"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="open_app",
                    description="Open or bring a macOS application to the foreground (e.g. Safari, Google Chrome, Notes, VS Code, Spotify, Finder).",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"app_name": S(type=T.STRING)},
                        required=["app_name"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="quit_app",
                    description="Quit a running macOS application cleanly (automatically resolves open apps like Claude, Chrome, Safari, Preview). Ask confirmation before force-quitting.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "app_name": S(type=T.STRING),
                            "force": S(type=T.BOOLEAN, description="Force terminate only if explicitly requested"),
                        },
                        required=["app_name"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="list_running_apps",
                    description="List every live running macOS application, bundle id, active state, and frontmost window title.",
                    parameters=S(type=T.OBJECT, properties={}),
                ),
                types.FunctionDeclaration(
                    name="inspect_ui_elements",
                    description="Read live Accessibility (AXUIElement) UI controls (buttons, tabs, fields, links, menus) with IDs & coordinates for an open app.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "app_name": S(type=T.STRING, description="Target app name, or empty for frontmost app"),
                            "max_elements": S(type=T.INTEGER, description="Max UI elements to return (default 80)"),
                        },
                    ),
                ),
                types.FunctionDeclaration(
                    name="ax_computer_action",
                    description=(
                        "Execute macOS UI automation via Freefall engine in mode 'background' (AX/PID, no focus hijack), "
                        "'drive' (real mouse/keys), 'guide' (highlight where to click on screen without acting), or 'dry-run' (preview plan)."
                    ),
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "action": S(type=T.STRING, description="click | double_click | right_click | move | drag | type_text | press_keys | scroll | minimize"),
                            "mode": S(type=T.STRING, description="background | drive | guide | dry-run"),
                            "target_app": S(type=T.STRING),
                            "element_id": S(type=T.INTEGER, description="Element #id from inspect_ui_elements"),
                            "target_label": S(type=T.STRING, description="Readable label of element for safety gate"),
                            "x": S(type=T.NUMBER),
                            "y": S(type=T.NUMBER),
                            "end_x": S(type=T.NUMBER),
                            "end_y": S(type=T.NUMBER),
                            "text": S(type=T.STRING),
                            "keys": S(type=T.ARRAY, items=S(type=T.STRING)),
                            "dy": S(type=T.INTEGER),
                            "dx": S(type=T.INTEGER),
                            "guide_label": S(type=T.STRING),
                        },
                        required=["action"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="run_fast_command",
                    description="Run an instant deterministic OS/browser command (close/open app, next/prev/new/close tab, scroll, volume, mute, minimize).",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"command_text": S(type=T.STRING)},
                        required=["command_text"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="create_reminder",
                    description="Create a reminder in Apple Reminders.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "title": S(type=T.STRING),
                            "notes": S(type=T.STRING),
                        },
                        required=["title"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="play_media",
                    description="Control Spotify/Music playback ('play', 'pause', 'next', 'previous') or search & open a YouTube video/song.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"query_or_action": S(type=T.STRING)},
                        required=["query_or_action"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="browser_media_control",
                    description=(
                        "Control Brave Browser (default) or Chrome for YouTube auto-play, video Loop toggle, and media playback."
                    ),
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "action": S(
                                type=T.STRING,
                                description="play_search | loop_on | loop_off | toggle_loop | play_pause | play | pause | next | previous | seek_forward | seek_backward | mute_tab | unmute_tab",
                            ),
                            "query": S(type=T.STRING, description="Song or video name when action is play_search"),
                            "browser": S(type=T.STRING, description="'Brave Browser' (default) or 'Google Chrome' or 'Safari'"),
                        },
                        required=["action"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="whatsapp_compose_message",
                    description=(
                        "Find a WhatsApp contact and draft or send a message (WhatsApp Desktop or Web). "
                        "ALWAYS call first with confirmed_send=false to draft, read back recipient + message aloud, "
                        "and ONLY call with confirmed_send=true after explicit user confirmation."
                    ),
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "recipient": S(type=T.STRING, description="Contact name or phone number (omit only if user hasn't chosen a recipient yet)"),
                            "message": S(type=T.STRING, description="Exact message text to draft or send (omit if only opening chat first)"),
                            "channel": S(type=T.STRING, description="auto | desktop | web"),
                            "confirmed_send": S(type=T.BOOLEAN, description="MUST be false while drafting; set true only after user confirms sending"),
                        },
                    ),
                ),
                types.FunctionDeclaration(
                    name="get_battery_status",
                    description="Check MacBook Air battery percentage and charging status.",
                    parameters=S(type=T.OBJECT, properties={}),
                ),
                types.FunctionDeclaration(
                    name="set_volume",
                    description="Set macOS output volume (0-100) or mute/unmute.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "level": S(type=T.INTEGER),
                            "muted": S(type=T.BOOLEAN),
                        },
                    ),
                ),
                types.FunctionDeclaration(
                    name="set_brightness",
                    description="Set display brightness roughly (0-100).",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"level": S(type=T.INTEGER)},
                        required=["level"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="toggle_dark_mode",
                    description="Enable or disable macOS Dark Mode.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"enabled": S(type=T.BOOLEAN)},
                        required=["enabled"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="toggle_wifi",
                    description="Turn MacBook Wi-Fi on or off.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"enabled": S(type=T.BOOLEAN)},
                        required=["enabled"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="find_and_open_local_file",
                    description=(
                        "Search locally in ~/Documents, ~/Downloads, ~/Desktop, and Second Brain folders "
                        "and open a matching file (opens PDFs natively in macOS Preview)."
                    ),
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "query": S(type=T.STRING, description="Filename or keywords of the local file/PDF"),
                            "app_name": S(type=T.STRING, description="Optional specific macOS app"),
                        },
                        required=["query"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="search_second_brain",
                    description="Search the user's locally indexed Second Brain study PDFs, LaTeX, Markdown, Python, and R files with page citations.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "query": S(type=T.STRING, description="Topic, theorem, formula, or keywords"),
                            "filename_filter": S(type=T.STRING, description="Optional filename substring filter"),
                        },
                        required=["query"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="read_document_page",
                    description="Read exact page text from an indexed Second Brain document by filename and page range.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "filename": S(type=T.STRING),
                            "start_page": S(type=T.INTEGER),
                            "end_page": S(type=T.INTEGER),
                        },
                        required=["filename", "start_page"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="list_indexed_documents",
                    description="List all study documents indexed in the user's Second Brain.",
                    parameters=S(type=T.OBJECT, properties={}),
                ),
                types.FunctionDeclaration(
                    name="activate_workflow_mode",
                    description=(
                        "Activate Focus Mode / Study Mode ('ফোকাস মোড', 'স্টাডি মোড', 'Focus Mode on kor', 'Study Mode on kor') "
                        "by passing mode='study' (opens Amazon Music + Gemini in Chrome + floating timer), or mode='research'/'break'. "
                        "ALWAYS call this tool whenever user asks for Focus Mode or Study Mode—never just speak a confirmation. "
                        "Only pass duration_minutes if explicitly spoken; omit it to open the Quick Duration Picker."
                    ),
                    parameters=S(
                        type=T.OBJECT,
                        properties={
                            "mode": S(type=T.STRING, description="'study' (for Focus/Study Mode), 'research', or 'break'"),
                            "duration_minutes": S(type=T.INTEGER, description="Optional explicit duration in minutes; omit if none stated"),
                        },
                        required=["mode"],
                    ),
                ),
                types.FunctionDeclaration(
                    name="get_active_workflow_status",
                    description="Check whether a Study/Research workflow timer is running and how many minutes remain.",
                    parameters=S(type=T.OBJECT, properties={}),
                ),
                types.FunctionDeclaration(
                    name="end_workflow_mode",
                    description="End the active Study/Research workflow mode, turn off DND, stop timer, and log session to memory.",
                    parameters=S(
                        type=T.OBJECT,
                        properties={"notes": S(type=T.STRING)},
                    ),
                ),
                types.FunctionDeclaration(
                    name="dismiss_daisy",
                    description="Put Daisy to sleep / close Daisy's active overlay when the user explicitly asks her to close, sleep, or dismiss.",
                    parameters=S(type=T.OBJECT, properties={}),
                ),
            ]
        )
    ]


TOOL_STATUS_LABELS = {
    "find_and_open_local_file": "Opening local file...",
    "search_second_brain": "Searching Second Brain...",
    "read_document_page": "Reading document pages...",
    "list_indexed_documents": "Checking indexed library...",
    "activate_workflow_mode": "Activating workflow mode...",
    "end_workflow_mode": "Ending workflow session...",
    "web_search": "Searching the web...",
    "save_research_note": "Saving study note...",
    "open_url": "Opening link...",
    "capture_and_analyze_screen": "Analyzing screen...",
    "list_directory": "Inspecting folder...",
    "organize_folder": "Organizing files...",
    "move_files": "Moving files...",
    "trash_files": "Preparing Trash confirmation...",
    "open_app": "Opening app...",
    "quit_app": "Closing app...",
    "list_running_apps": "Checking open apps...",
    "inspect_ui_elements": "Reading app UI...",
    "ax_computer_action": "Controlling macOS UI...",
    "run_fast_command": "Running quick action...",
    "create_reminder": "Creating reminder...",
    "play_media": "Controlling media...",
    "browser_media_control": "Controlling Brave/YouTube...",
    "whatsapp_compose_message": "Handling WhatsApp draft...",
    "set_volume": "Adjusting volume...",
    "set_brightness": "Adjusting brightness...",
    "toggle_dark_mode": "Updating appearance...",
    "toggle_wifi": "Updating Wi-Fi...",
}


_AUDIO_STREAM_END = b"__DAISY_AUDIO_STREAM_END__"

# Deterministic safety-net for Focus / Study mode (used only if the model talks but forgets to call the tool)
_FOCUS_RE = re.compile(r"(focus|study|ফোকাস|স্টাডি|স্টাডী|ফোকাশ)\s*(mode|মোড|মুড)", re.IGNORECASE)
_NEGATIVE_RE = re.compile(r"(\boff\b|\bend\b|\bstop\b|\bquit\b|\bexit\b|\bcancel\b|বন্ধ|শেষ|থামাও|অফ)", re.IGNORECASE)
_MINUTES_RE = re.compile(r"(\d{1,3})\s*(?:minute|minutes|min|মিনিট)", re.IGNORECASE)


class _LiveState:
    """Everything that belongs to ONE Gemini Live session.

    Queues, flags and tasks are per-session on purpose: after dismiss -> reopen a stale sender/receiver
    from the previous session can never steal audio or emit events into the new one.
    """

    def __init__(self, sid: int) -> None:
        self.sid = sid
        self.stop_event = asyncio.Event()
        self.audio_queue: asyncio.Queue[bytes | None] = asyncio.Queue(maxsize=300)
        self.text_queue: asyncio.Queue[str | None] = asyncio.Queue(maxsize=20)
        self.task: asyncio.Task[None] | None = None
        self.reset_turn_flags()

    def reset_turn_flags(self) -> None:
        self.speaking = False
        self.responding = False
        self.drop_audio_until_next_turn = False
        self.last_audio_out_at = 0.0
        self.sent_audio_since_turn = False
        self.heard_signaled = False
        self.turn_user_text = ""
        self.turn_called_workflow = False
        self.turn_called_any_tool = False

    def push(self, chunk: bytes | None) -> None:
        if self.audio_queue.full():
            with contextlib.suppress(asyncio.QueueEmpty):
                self.audio_queue.get_nowait()
        with contextlib.suppress(asyncio.QueueFull):
            self.audio_queue.put_nowait(chunk)

    def flush_audio(self) -> None:
        while not self.audio_queue.empty():
            with contextlib.suppress(asyncio.QueueEmpty):
                self.audio_queue.get_nowait()

    def wake(self) -> None:
        """Unblock sender coroutines so they can notice stop_event."""
        self.push(None)
        with contextlib.suppress(asyncio.QueueFull):
            self.text_queue.put_nowait(None)


class GeminiLiveProvider(BrainProvider):
    """Real-time Gemini Live API provider over bidirectional WebSockets (one isolated state per session)."""

    def __init__(
        self,
        emit: EventCallback,
        memory_store: MemoryStore,
        confirmation_gate: ConfirmationGate,
        vision: VisionCoordinator,
        second_brain: SecondBrainIndex,
        workflows: WorkflowManager,
        automation: AutomationCoordinator | None = None,
    ) -> None:
        self._emit = emit
        self._memory = memory_store
        self._gate = confirmation_gate
        self._vision = vision
        self._second_brain = second_brain
        self._workflows = workflows
        self._automation = automation or AutomationCoordinator()
        self._state: _LiveState | None = None
        self._lifecycle_lock = asyncio.Lock()
        self._pending_audio: deque[bytes] = deque(maxlen=200)
        self._accepting_audio = False
        self._api_key = ""

    # ------------------------------------------------------------------ lifecycle
    def request_start(self) -> None:
        """Synchronous half of start: instantly stop feeding the old session and buffer mic audio for the new one."""
        self._pending_audio.clear()
        self._accepting_audio = True
        old = self._state
        if old is not None:
            old.stop_event.set()
            old.wake()

    def request_stop(self) -> None:
        """Synchronous half of stop: nothing more is accepted, old session is told to stop immediately."""
        self._accepting_audio = False
        self._pending_audio.clear()
        old = self._state
        if old is not None:
            old.stop_event.set()
            old.wake()

    async def _teardown_locked(self) -> None:
        st = self._state
        self._state = None
        if st is None:
            return
        st.stop_event.set()
        st.wake()
        task = st.task
        if task is not None and not task.done():
            task.cancel()
            # Never block the daemon on a slow WebSocket close; the orphan is harmless (its events are sid-tagged).
            _done, pending = await asyncio.wait({task}, timeout=4.0)
            if pending:
                print("[daisy_core] Old live session did not close within 4s; orphaned safely", file=sys.stderr, flush=True)

    async def start_session(
        self,
        *,
        api_key: str,
        model: str,
        voice_name: str,
        memory_context: str,
        sid: int = 0,
    ) -> None:
        async with self._lifecycle_lock:
            await self._teardown_locked()
            self._api_key = api_key
            self._accepting_audio = True
            st = _LiveState(sid)
            for chunk in self._pending_audio:
                st.push(chunk)
            self._pending_audio.clear()
            self._state = st
            st.task = asyncio.create_task(
                self._run_live_loop(
                    st,
                    api_key=api_key,
                    model=model or DEFAULT_MODEL,
                    voice_name=voice_name or DEFAULT_VOICE,
                    memory_context=memory_context,
                )
            )

    async def stop_session(self) -> None:
        async with self._lifecycle_lock:
            self._accepting_audio = False
            self._pending_audio.clear()
            await self._teardown_locked()

    # ------------------------------------------------------------------ inputs
    async def send_audio(self, pcm_bytes: bytes) -> None:
        if not pcm_bytes or not self._accepting_audio:
            return
        st = self._state
        if st is None or st.stop_event.is_set():
            self._pending_audio.append(pcm_bytes)  # new session is being created -> keep speech, don't lose it
            return
        # Short, self-healing echo guard (Swift already gates the mic during playback)
        if st.speaking and (time.monotonic() - st.last_audio_out_at) < 0.8:
            return
        st.push(pcm_bytes)

    async def end_user_turn(self) -> None:
        st = self._state
        if not self._accepting_audio or st is None or st.stop_event.is_set():
            return
        st.push(_AUDIO_STREAM_END)

    async def interrupt_speaking(self) -> None:
        st = self._state
        if not self._accepting_audio or st is None or st.stop_event.is_set():
            return
        st.speaking = False
        st.responding = False
        st.drop_audio_until_next_turn = True
        st.last_audio_out_at = 0.0
        st.heard_signaled = True
        st.turn_user_text = ""
        st.turn_called_workflow = False
        st.turn_called_any_tool = False
        print("[daisy_core] User barge-in interrupt -> switched to Listening", file=sys.stderr, flush=True)
        await self._emit_live(st, {"type": "state", "phase": "listening", "status": None})

    async def send_text(self, text: str) -> None:
        st = self._state
        if st is None or st.stop_event.is_set() or not text.strip():
            return
        with contextlib.suppress(asyncio.QueueFull):
            st.text_queue.put_nowait(text.strip())

    # ------------------------------------------------------------------ helpers
    async def _emit_live(self, st: _LiveState, payload: dict[str, Any]) -> None:
        """Emit a session-bound event tagged with its session id (Swift drops events from stale sessions)."""
        if st.stop_event.is_set():
            return
        payload["sid"] = st.sid
        await self._emit(payload)

    def _build_config(
        self,
        *,
        voice_name: str,
        memory_context: str,
        include_fast_vad: bool = True,
        include_tools: bool = True,
    ) -> types.LiveConnectConfig:
        # Omit unsupported explicit language_code ('bn-IN' triggers 1007); models natively detect Bengali/English!
        kwargs: dict[str, Any] = {
            "response_modalities": ["AUDIO"],
            "speech_config": types.SpeechConfig(
                voice_config=types.VoiceConfig(
                    prebuilt_voice_config=types.PrebuiltVoiceConfig(voice_name=voice_name)
                ),
            ),
            "system_instruction": types.Content(
                parts=[types.Part.from_text(text=build_system_instruction(memory_context))]
            ),
            # Server-side transcript: drives instant Blue (listening) and the Focus-mode safety net
            "input_audio_transcription": types.AudioTranscriptionConfig(),
        }
        if include_fast_vad:
            kwargs["thinking_config"] = types.ThinkingConfig(thinking_budget=0)
            kwargs["realtime_input_config"] = types.RealtimeInputConfig(
                automatic_activity_detection=types.AutomaticActivityDetection(
                    disabled=False,
                    start_of_speech_sensitivity=types.StartSensitivity.START_SENSITIVITY_HIGH,
                    end_of_speech_sensitivity=types.EndSensitivity.END_SENSITIVITY_HIGH,
                    prefix_padding_ms=140,
                    silence_duration_ms=450,
                )
            )
        if include_tools:
            kwargs["tools"] = _build_daisy_tools()
        return types.LiveConnectConfig(**kwargs)

    async def _run_live_loop(
        self,
        st: _LiveState,
        *,
        api_key: str,
        model: str,
        voice_name: str,
        memory_context: str,
    ) -> None:
        client = genai.Client(api_key=api_key, http_options={"api_version": "v1beta"})

        # Always keep verified models ordered cleanly; NEVER drop tools on reconnect/fallback
        candidate_models = [model]
        for fallback in ("gemini-2.5-flash-native-audio-preview-12-2025", "gemini-4-live", "gemini-3.8-live"):
            if fallback not in candidate_models:
                candidate_models.append(fallback)

        reconnect_cycle = 0
        while not st.stop_event.is_set():
            last_error: Exception | None = None
            connected_this_cycle = False

            for candidate_model in candidate_models:
                fast_options = [True, False] if candidate_model.startswith("gemini-2.5") else [False]
                for inc_fast in fast_options:
                    if st.stop_event.is_set():
                        return
                    try:
                        config = self._build_config(
                            voice_name=voice_name,
                            memory_context=memory_context,
                            include_fast_vad=inc_fast,
                            include_tools=True,
                        )
                        tool_count = len(config.tools[0].function_declarations) if config.tools else 0
                        async with contextlib.AsyncExitStack() as stack:
                            session = await asyncio.wait_for(
                                stack.enter_async_context(client.aio.live.connect(model=candidate_model, config=config)),
                                timeout=15.0,
                            )
                            connected_this_cycle = True
                            reconnect_cycle = 0
                            st.reset_turn_flags()
                            print(
                                f"[daisy_core] Live session connected (sid={st.sid}, model={candidate_model}, voice={voice_name}, tools={tool_count}, fast={inc_fast})",
                                file=sys.stderr,
                                flush=True,
                            )
                            await self._emit_live(st, {"type": "live_connected", "live": True})

                            tasks = [
                                asyncio.create_task(self._audio_sender(st, session)),
                                asyncio.create_task(self._text_sender(st, session)),
                                asyncio.create_task(self._receiver(st, session)),
                            ]
                            first_exc: BaseException | None = None
                            try:
                                done, _pending = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                                for t in done:
                                    if t.cancelled():
                                        continue
                                    exc = t.exception()
                                    if exc is not None and first_exc is None:
                                        first_exc = exc
                            finally:
                                # ALWAYS kill the children, even if this task is cancelled -> no stale senders/receivers
                                for t in tasks:
                                    t.cancel()
                                await asyncio.gather(*tasks, return_exceptions=True)
                            if first_exc is not None:
                                raise first_exc

                            if not st.stop_event.is_set():
                                print("[daisy_core] Live WebSocket closed cleanly -> silently reconnecting...", file=sys.stderr, flush=True)
                            break
                    except asyncio.CancelledError:
                        return
                    except Exception as exc:
                        last_error = exc
                        err_str = str(exc)
                        print(f"[daisy_core] Live attempt failed ({candidate_model}, fast={inc_fast}, tools=True): {exc!r}", file=sys.stderr, flush=True)
                        if any(tok in err_str for tok in ("API_KEY_INVALID", "401", "403", "PERMISSION_DENIED")):
                            if not st.stop_event.is_set():
                                await self._emit({"type": "error", "message": f"Gemini API key error: {exc}"})
                                await self._emit_live(st, {"type": "state", "phase": "idle", "status": None, "live": False})
                            return
                        if "1011" in err_str or "1000" in err_str:
                            break
                        continue

                if connected_this_cycle or st.stop_event.is_set():
                    break

            if st.stop_event.is_set():
                return

            reconnect_cycle += 1
            if not connected_this_cycle and last_error and reconnect_cycle >= 3:
                await self._emit({"type": "error", "message": f"Gemini Live reconnect failed: {last_error}"})
                await asyncio.sleep(1.5)
            else:
                await asyncio.sleep(0.35 if connected_this_cycle else 0.75)

    async def _audio_sender(self, st: _LiveState, session: Any) -> None:
        while not st.stop_event.is_set():
            chunk = await st.audio_queue.get()
            if chunk is None:
                continue
            if chunk == _AUDIO_STREAM_END:
                # Only flush the server VAD if we actually sent speech and the model hasn't already started answering
                if st.sent_audio_since_turn and not st.responding:
                    await session.send_realtime_input(audio_stream_end=True)
                    st.sent_audio_since_turn = False
                continue
            if st.speaking and (time.monotonic() - st.last_audio_out_at) < 0.8:
                continue
            await session.send_realtime_input(
                audio=types.Blob(data=chunk, mime_type="audio/pcm;rate=16000")
            )
            st.sent_audio_since_turn = True

    async def _text_sender(self, st: _LiveState, session: Any) -> None:
        while not st.stop_event.is_set():
            text = await st.text_queue.get()
            if text is None:
                continue
            await session.send_client_content(
                turns=types.Content(role="user", parts=[types.Part.from_text(text=text)]),
                turn_complete=True,
            )

    async def _receiver(self, st: _LiveState, session: Any) -> None:
        # google-genai's session.receive() returns after EVERY turn_complete; loop across turns forever.
        try:
            while not st.stop_event.is_set():
                got_any = False
                async for response in session.receive():
                    got_any = True
                    if st.stop_event.is_set():
                        return

                    tool_call = getattr(response, "tool_call", None)
                    if tool_call and getattr(tool_call, "function_calls", None):
                        st.responding = True
                        st.speaking = False
                        await self._handle_tool_calls(st, session, tool_call.function_calls)

                    sc = getattr(response, "server_content", None)
                    if sc is None:
                        continue

                    # Server heard the user -> instant Blue even if the local mic VAD is too deaf
                    it = getattr(sc, "input_transcription", None)
                    if it is not None and getattr(it, "text", None):
                        st.drop_audio_until_next_turn = False
                        st.turn_user_text += it.text
                        if not st.heard_signaled and not st.responding:
                            st.heard_signaled = True
                            await self._emit_live(st, {"type": "state", "phase": "listening", "status": None})

                    if getattr(sc, "interrupted", False):
                        # Only honor server interrupted when not already mid-playback with echo guard
                        if st.drop_audio_until_next_turn:
                            continue
                        print("[daisy_core] Ignored server 'interrupted' (AEC + gated)", file=sys.stderr, flush=True)
                        continue

                    model_turn = getattr(sc, "model_turn", None)
                    if model_turn and getattr(model_turn, "parts", None):
                        if st.drop_audio_until_next_turn:
                            # Drop trailing audio packets of the interrupted reply
                            continue
                        for part in model_turn.parts:
                            inline = getattr(part, "inline_data", None)
                            if inline and getattr(inline, "data", None):
                                if not st.speaking:
                                    st.speaking = True
                                    st.responding = True
                                    st.last_audio_out_at = time.monotonic()
                                    st.flush_audio()  # drop any mic backlog before Daisy speaks
                                    await self._emit_live(st, {"type": "state", "phase": "speaking", "status": None})
                                st.last_audio_out_at = time.monotonic()
                                b64 = base64.b64encode(inline.data).decode("ascii")
                                await self._emit_live(st, {"type": "audio_out", "data": b64})

                    if getattr(sc, "turn_complete", False):
                        if st.drop_audio_until_next_turn:
                            st.drop_audio_until_next_turn = False
                            st.speaking = False
                            st.responding = False
                            print("[daisy_core] Discarded tail of interrupted turn; staying Listening", file=sys.stderr, flush=True)
                            continue
                        await self._finish_turn(st)

                if not got_any:
                    break
        except asyncio.CancelledError:
            return
        except Exception:
            if st.stop_event.is_set():
                return
            raise

    async def _finish_turn(self, st: _LiveState) -> None:
        user_text = st.turn_user_text.strip()
        called_workflow = st.turn_called_workflow
        called_any = st.turn_called_any_tool
        st.reset_turn_flags()
        print("[daisy_core] Turn complete", file=sys.stderr, flush=True)
        # ALWAYS tell Swift the turn is over (even when no audio was produced) so Pink can never hang
        await self._emit_live(st, {"type": "turn_complete"})

        if user_text and not called_workflow:
            await self._focus_mode_safety_net(user_text)
        if user_text and not called_any:
            try:
                res = await self._automation.run_fast_intent(user_text, emit=self._emit, gate=self._gate)
                if res.get("matched"):
                    print(f"[daisy_core] Fast-path safety net executed '{user_text}': {res}", file=sys.stderr, flush=True)
                    await self._emit({"type": "fast_path_done", **res})
            except Exception as exc:
                print(f"[daisy_core] Fast-path safety net error: {exc}", file=sys.stderr, flush=True)

    async def _focus_mode_safety_net(self, user_text: str) -> None:
        """If the user clearly asked for Focus/Study mode but the model only *talked*, do it for real."""
        try:
            if not _FOCUS_RE.search(user_text) or _NEGATIVE_RE.search(user_text):
                return
            if self._workflows.active_mode == "study":
                return
            m = _MINUTES_RE.search(user_text)
            mins = int(m.group(1)) if m else None
            print(f"[daisy_core] Safety-net: model skipped activate_workflow_mode for '{user_text}' -> activating (duration={mins})", file=sys.stderr, flush=True)
            res = await asyncio.to_thread(self._workflows.activate, "study", mins)
            await self._emit({"type": "workflow_update", **self._workflows.status(), "result": res})
        except Exception as exc:
            print(f"[daisy_core] Safety-net activation failed: {exc}", file=sys.stderr, flush=True)

    async def _heartbeat(self, st: _LiveState, label: str) -> None:
        # Keeps Swift's "stuck in Pink" watchdog calm while a long tool genuinely runs
        while not st.stop_event.is_set():
            await asyncio.sleep(3.0)
            await self._emit_live(st, {"type": "state", "phase": "thinking", "status": label})

    async def _handle_tool_calls(self, st: _LiveState, session: Any, function_calls: list[Any]) -> None:
        st.turn_called_any_tool = True
        responses: list[types.FunctionResponse] = []
        for fc in function_calls:
            name = getattr(fc, "name", "")
            args = dict(getattr(fc, "args", {}) or {})
            fc_id = getattr(fc, "id", None)
            print(f"[daisy_core] Tool call: {name}({list(args.keys())})", file=sys.stderr, flush=True)

            status_label = TOOL_STATUS_LABELS.get(name, f"Working ({name})...")
            await self._emit_live(st, {"type": "state", "phase": "thinking", "status": status_label})

            hb = asyncio.create_task(self._heartbeat(st, status_label))
            try:
                result = await asyncio.wait_for(self._execute_tool(st, session, name, args), timeout=40.0)
            except asyncio.TimeoutError:
                result = {"ok": False, "error": f"Tool '{name}' timed out."}
            finally:
                hb.cancel()
                with contextlib.suppress(asyncio.CancelledError, Exception):
                    await hb

            responses.append(types.FunctionResponse(id=fc_id, name=name, response=result))

        if responses and not st.stop_event.is_set():
            await session.send_tool_response(function_responses=responses)
            await self._emit_live(st, {"type": "state", "phase": "thinking", "status": "Continuing..."})
            print(f"[daisy_core] Sent {len(responses)} tool_response(s) back to Live session", file=sys.stderr, flush=True)

    async def _execute_tool(self, st: "_LiveState", session: Any, name: str, args: dict[str, Any]) -> dict[str, Any]:
        try:
            if name == "save_memory":
                item = self._memory.add_memory(args.get("category", "PREFERENCE"), args.get("content", ""))
                await self._emit({"type": "memories", "items": self._memory.list_memories()})
                return {"saved": item}
            if name == "forget_memory":
                deleted = self._memory.delete_matching(args.get("query", ""))
                await self._emit({"type": "memories", "items": self._memory.list_memories()})
                return {"deleted_count": deleted}
            if name == "web_search":
                return await asyncio.to_thread(
                    research.web_search,
                    query=args.get("query", ""),
                    api_key=self._api_key,
                )
            if name == "save_research_note":
                return await asyncio.to_thread(
                    research.save_research_note,
                    args.get("title", "Study Note"),
                    args.get("content", ""),
                )
            if name == "open_url":
                return await asyncio.to_thread(system.open_url, args.get("url", ""))
            if name == "capture_and_analyze_screen":
                return await self._vision.capture_and_analyze(
                    emit=self._emit,
                    session=session,
                    question=args.get("question", "What is on the screen right now?"),
                    api_key=self._api_key,
                )
            if name == "list_directory":
                return await asyncio.to_thread(files.list_directory, args.get("path", "~/Downloads"))
            if name == "organize_folder":
                return await asyncio.to_thread(
                    files.organize_folder,
                    args.get("folder_path", "~/Downloads"),
                    bool(args.get("dry_run", False)),
                )
            if name == "move_files":
                return await files.move_files(
                    list(args.get("sources", [])),
                    args.get("destination_folder", "~/Documents"),
                    gate=self._gate,
                    emit=self._emit,
                )
            if name == "trash_files":
                return await files.trash_files(
                    list(args.get("paths", [])),
                    gate=self._gate,
                    emit=self._emit,
                )
            if name == "open_app":
                return await self._automation.open_app_smart(args.get("app_name", ""), emit=self._emit)
            if name == "quit_app":
                return await self._automation.quit_app_smart(
                    args.get("app_name", ""),
                    force=bool(args.get("force", False)),
                    emit=self._emit,
                    gate=self._gate,
                )
            if name == "list_running_apps":
                return await self._automation.list_running_apps(emit=self._emit)
            if name == "inspect_ui_elements":
                return await self._automation.inspect_ui_elements(
                    emit=self._emit,
                    app_name=args.get("app_name", ""),
                    max_elements=int(args.get("max_elements", 80) or 80),
                )
            if name == "ax_computer_action":
                return await self._automation.perform_ax_action(
                    emit=self._emit,
                    gate=self._gate,
                    action=args.get("action", ""),
                    mode=args.get("mode", "background"),
                    target_app=args.get("target_app", ""),
                    element_id=int(args["element_id"]) if args.get("element_id") is not None else None,
                    target_label=args.get("target_label", ""),
                    x=float(args["x"]) if args.get("x") is not None else None,
                    y=float(args["y"]) if args.get("y") is not None else None,
                    end_x=float(args["end_x"]) if args.get("end_x") is not None else None,
                    end_y=float(args["end_y"]) if args.get("end_y") is not None else None,
                    text=args.get("text", ""),
                    keys=list(args["keys"]) if args.get("keys") else None,
                    dy=int(args.get("dy", 0) or 0),
                    dx=int(args.get("dx", 0) or 0),
                    guide_label=args.get("guide_label", ""),
                )
            if name == "run_fast_command":
                return await self._automation.run_fast_intent(
                    args.get("command_text", ""),
                    emit=self._emit,
                    gate=self._gate,
                )
            if name == "create_reminder":
                return await asyncio.to_thread(
                    apps.create_reminder,
                    args.get("title", ""),
                    args.get("notes", ""),
                )
            if name == "play_media":
                return await asyncio.to_thread(apps.play_media, args.get("query_or_action", "play"))
            if name == "browser_media_control":
                return await compound.browser_media_control(
                    action=args.get("action", ""),
                    query=args.get("query", ""),
                    browser=args.get("browser", "Brave Browser"),
                    automation=self._automation,
                    emit=self._emit,
                )
            if name == "whatsapp_compose_message":
                return await compound.whatsapp_compose_message(
                    recipient=args.get("recipient", ""),
                    message=args.get("message", ""),
                    channel=args.get("channel", "auto"),
                    confirmed_send=bool(args.get("confirmed_send", False)),
                    automation=self._automation,
                    emit=self._emit,
                )
            if name == "get_battery_status":
                return await asyncio.to_thread(system.get_battery_status)
            if name == "set_volume":
                return await asyncio.to_thread(
                    system.set_volume,
                    args.get("level"),
                    args.get("muted"),
                )
            if name == "set_brightness":
                return await asyncio.to_thread(system.set_brightness, int(args.get("level", 60)))
            if name == "toggle_dark_mode":
                return await asyncio.to_thread(system.toggle_dark_mode, bool(args.get("enabled", True)))
            if name == "toggle_wifi":
                return await asyncio.to_thread(system.toggle_wifi, bool(args.get("enabled", True)))
            if name == "find_and_open_local_file":
                return await asyncio.to_thread(
                    files.find_and_open_local_file,
                    args.get("query", ""),
                    args.get("app_name"),
                    load_configured_folders(),
                )
            if name == "search_second_brain":
                return await asyncio.to_thread(
                    knowledge.search_second_brain,
                    self._second_brain,
                    args.get("query", ""),
                    args.get("filename_filter"),
                )
            if name == "read_document_page":
                return await asyncio.to_thread(
                    knowledge.read_document_page,
                    self._second_brain,
                    args.get("filename", ""),
                    int(args.get("start_page", 1)),
                    int(args["end_page"]) if args.get("end_page") is not None else None,
                )
            if name == "list_indexed_documents":
                return await asyncio.to_thread(knowledge.list_indexed_documents, self._second_brain)
            if name == "activate_workflow_mode":
                st.turn_called_workflow = True
                chosen_mode = args.get("mode") or args.get("mode_name") or "study"
                res = await asyncio.to_thread(
                    self._workflows.activate,
                    chosen_mode,
                    int(args["duration_minutes"]) if args.get("duration_minutes") is not None else None,
                )
                wf_st = self._workflows.status()
                print(f"[daisy_core] Workflow activated: {res}", file=sys.stderr, flush=True)
                await self._emit({"type": "workflow_update", **wf_st})
                return res
            if name == "get_active_workflow_status":
                return self._workflows.status()
            if name == "end_workflow_mode":
                res = await asyncio.to_thread(self._workflows.end, args.get("notes", ""))
                wf_st = self._workflows.status()
                await self._emit({"type": "workflow_update", **wf_st})
                await self._emit({"type": "memories", "items": self._memory.list_memories()})
                return res
            if name == "dismiss_daisy":
                await self._emit_live(st, {"type": "dismiss_requested"})
                return {"ok": True, "dismissing": True}
            return {"error": f"Unknown tool: {name}"}
        except Exception as exc:
            return {"ok": False, "error": str(exc)}

    async def preview_voice(
        self,
        *,
        api_key: str,
        model: str,
        voice_name: str,
    ) -> None:
        """Connect briefly to audition Daisy's voice in natural Kolkata Bengali."""
        client = genai.Client(api_key=api_key, http_options={"api_version": "v1beta"})
        chosen_model = model or DEFAULT_MODEL
        chosen_voice = voice_name or DEFAULT_VOICE

        prompt = (
            "Speak this short Kolkata Bengali line naturally, smoothly, and effortlessly—zero robotic cadence:\n"
            "\"হ্যালো! আমি ডেইজি। আজকের পড়াশোনা আর কাজ সব গুছিয়ে নেব একসাথে—বলো, কোথা থেকে শুরু করব?\""
        )

        try:
            config = types.LiveConnectConfig(
                response_modalities=["AUDIO"],
                speech_config=types.SpeechConfig(
                    voice_config=types.VoiceConfig(
                        prebuilt_voice_config=types.PrebuiltVoiceConfig(voice_name=chosen_voice)
                    ),
                ),
                system_instruction=types.Content(
                    parts=[
                        types.Part.from_text(
                            text=(
                                "You are Daisy. Speak in fluid, natural, warm Kolkata Bengali with effortless human pacing."
                            )
                        )
                    ]
                ),
            )
            async with asyncio.timeout(18.0):
                async with client.aio.live.connect(model=chosen_model, config=config) as session:
                    await session.send_client_content(
                        turns=types.Content(role="user", parts=[types.Part.from_text(text=prompt)]),
                        turn_complete=True,
                    )
                    async for response in session.receive():
                        sc = getattr(response, "server_content", None)
                        if not sc:
                            continue
                        mt = getattr(sc, "model_turn", None)
                        if mt and getattr(mt, "parts", None):
                            for part in mt.parts:
                                inline = getattr(part, "inline_data", None)
                                if inline and getattr(inline, "data", None):
                                    b64 = base64.b64encode(inline.data).decode("ascii")
                                    await self._emit({"type": "audio_out", "data": b64})
                        if getattr(sc, "turn_complete", False):
                            break
            await self._emit({"type": "preview_done", "voice": chosen_voice, "ok": True})
        except Exception as exc:
            await self._emit({
                "type": "preview_done",
                "voice": chosen_voice,
                "ok": False,
                "error": str(exc),
            })
