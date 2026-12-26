from __future__ import annotations

from pathlib import Path
import numpy as np

from pyopen_wakeword import Model, OpenWakeWord, OpenWakeWordFeatures


class WakeWordDetector:
    """100% local/offline wake-word detector ('Hey Daisy' custom model or built-in fallback)."""

    def __init__(self, threshold: float = 0.55) -> None:
        self.threshold = threshold
        self._features: OpenWakeWordFeatures | None = None
        self._engine: OpenWakeWord | None = None
        self._enabled = False
        self._cooldown_frames = 0

    @property
    def is_enabled(self) -> bool:
        return self._enabled

    def start(self) -> str:
        if self._features is None:
            self._features = OpenWakeWordFeatures.from_builtin()
        if self._engine is None:
            custom_model = Path.home() / "Library" / "Application Support" / "Daisy" / "models" / "hey_daisy.tflite"
            if custom_model.exists():
                self._engine = OpenWakeWord.from_model(str(custom_model))
                label = "custom hey_daisy.tflite"
            else:
                self._engine = OpenWakeWord.from_builtin(Model.HEY_JARVIS)
                label = "builtin HEY_JARVIS fallback"
        else:
            label = "active"
        self._enabled = True
        self._cooldown_frames = 0
        self._features.reset()
        self._engine.reset()
        return label

    def stop(self) -> None:
        self._enabled = False
        if self._features is not None:
            self._features.reset()
        if self._engine is not None:
            self._engine.reset()

    def process_pcm(self, pcm_bytes: bytes) -> bool:
        """Process 16kHz 16-bit mono PCM bytes; returns True when wake word triggers."""
        if not self._enabled or self._features is None or self._engine is None or not pcm_bytes:
            return False

        if self._cooldown_frames > 0:
            self._cooldown_frames -= 1
            return False

        # OpenWakeWordFeatures.process_streaming & OpenWakeWord.process_streaming both return generators
        for emb in self._features.process_streaming(pcm_bytes):
            for prob in self._engine.process_streaming(emb):
                score = float(prob)
                if score >= self.threshold:
                    self._cooldown_frames = 25
                    self._features.reset()
                    self._engine.reset()
                    return True
        return False
