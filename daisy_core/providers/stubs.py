"""Modular adapter stubs for swapping in OpenAI Realtime or Anthropic Claude later."""
from __future__ import annotations

from daisy_core.providers.base import BrainProvider


class OpenAIRealtimeProvider(BrainProvider):
    """Drop-in stub for OpenAI Realtime API (wss://api.openai.com/v1/realtime)."""

    async def start_session(self, *, api_key: str, model: str, voice_name: str, mode: str, memory_context: str) -> None:
        raise NotImplementedError("OpenAI Realtime adapter stub — configure OPENAI_API_KEY and wire WebSocket here.")

    async def stop_session(self) -> None:
        pass

    async def send_audio(self, pcm_bytes: bytes) -> None:
        pass

    async def send_text(self, text: str) -> None:
        pass

    async def preview_voice(self, *, api_key: str, model: str, voice_name: str) -> None:
        raise NotImplementedError("OpenAI Realtime preview not enabled.")


class AnthropicClaudeProvider(BrainProvider):
    """Drop-in stub for Anthropic Claude (Messages API + external STT/TTS pipeline)."""

    async def start_session(self, *, api_key: str, model: str, voice_name: str, mode: str, memory_context: str) -> None:
        raise NotImplementedError("Anthropic Claude adapter stub — pair with local STT/TTS or streaming adapter.")

    async def stop_session(self) -> None:
        pass

    async def send_audio(self, pcm_bytes: bytes) -> None:
        pass

    async def send_text(self, text: str) -> None:
        pass

    async def preview_voice(self, *, api_key: str, model: str, voice_name: str) -> None:
        raise NotImplementedError("Anthropic preview not enabled.")
