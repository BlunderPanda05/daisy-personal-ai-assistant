from __future__ import annotations

from abc import ABC, abstractmethod
from typing import Awaitable, Callable, Any

EventCallback = Callable[[dict[str, Any]], Awaitable[None]]


class BrainProvider(ABC):
    """Modular voice/LLM provider interface."""

    @abstractmethod
    async def start_session(
        self,
        *,
        api_key: str,
        model: str,
        voice_name: str,
        memory_context: str,
    ) -> None:
        ...

    @abstractmethod
    async def stop_session(self) -> None:
        ...

    @abstractmethod
    async def send_audio(self, pcm_bytes: bytes) -> None:
        ...

    @abstractmethod
    async def send_text(self, text: str) -> None:
        ...

    @abstractmethod
    async def preview_voice(
        self,
        *,
        api_key: str,
        model: str,
        voice_name: str,
    ) -> None:
        ...
