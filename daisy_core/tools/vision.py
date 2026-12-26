from __future__ import annotations

import asyncio
import base64
import sys
import uuid
from typing import Any, Awaitable, Callable

from google import genai
from google.genai import types

EmitFn = Callable[[dict[str, Any]], Awaitable[None]]

VISION_PROMPT = """You are a strict, pinpoint-accurate screen reader & visual analyst.
Answer the user's question using ONLY what is visibly present in the high-res screenshot and the verbatim Apple Neural Engine OCR text below.

STRICT ANTI-HALLUCINATION RULES:
1. NEVER guess, approximate, round, or invent numbers, decimals (e.g. read 8.93 verbatim, never alter digits), names, item counts, or code.
2. Count items carefully one by one from the image before stating any count.
3. Do NOT claim there is code, functions, or variables unless code syntax is genuinely visible in the screenshot.
4. Trust the verbatim OCR text for exact spellings and numbers, cross-checked against the visual layout in the screenshot.
5. If something asked about is NOT visibly present or unreadable, explicitly state: "আমি স্ক্রিনে ওটা দেখতে পাচ্ছি না" (or state clearly that it is not visible on screen).

User's Question: {question}

Verbatim Apple Neural Engine OCR Text (top-to-bottom):
---
{ocr_text}
---
Provide a concise, strictly factual answer."""


class VisionCoordinator:
    """On-demand high-res ScreenCaptureKit + Apple OCR + dedicated Gemini Vision analyzer."""

    def __init__(self) -> None:
        self._pending: dict[str, asyncio.Future[tuple[bytes, str]]] = {}

    def resolve_capture(
        self,
        request_id: str,
        image_b64: str | None,
        error: str | None = None,
        ocr_text: str = "",
    ) -> None:
        fut = self._pending.get(request_id)
        if not fut or fut.done():
            return
        if error:
            fut.set_exception(RuntimeError(error))
        elif image_b64:
            fut.set_result((base64.b64decode(image_b64), ocr_text or ""))
        else:
            fut.set_exception(RuntimeError("Empty screenshot returned."))

    async def capture_and_analyze(
        self,
        *,
        emit: EmitFn,
        session: Any,
        question: str,
        api_key: str,
    ) -> dict[str, Any]:
        req_id = str(uuid.uuid4())
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[tuple[bytes, str]] = loop.create_future()
        self._pending[req_id] = fut

        print(f"[daisy_core] Vision capture requested ({req_id}): {question}", file=sys.stderr, flush=True)
        await emit({"type": "capture_screen", "request_id": req_id})

        img_bytes: bytes = b""
        ocr_text: str = ""
        try:
            img_bytes, ocr_text = await asyncio.wait_for(fut, timeout=10.0)
            print(
                f"[daisy_core] Vision payload received (jpeg={len(img_bytes)} bytes, ocr={len(ocr_text)} chars)",
                file=sys.stderr,
                flush=True,
            )

            prompt = VISION_PROMPT.format(
                question=question,
                ocr_text=ocr_text.strip() or "(No text detected by OCR)",
            )

            client = genai.Client(api_key=api_key)
            candidate_models = ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-3.1-flash-lite"]
            last_exc: Exception | None = None

            for model_id in candidate_models:
                try:
                    resp = await asyncio.wait_for(
                        asyncio.to_thread(
                            self._run_vision_generate,
                            client,
                            model_id,
                            img_bytes,
                            prompt,
                        ),
                        timeout=16.0,
                    )
                    analysis = (resp.text or "").strip()
                    if analysis:
                        print(f"[daisy_core] Dedicated Vision ({model_id}) OK ({len(analysis)} chars)", file=sys.stderr, flush=True)
                        return {
                            "ok": True,
                            "model_used": model_id,
                            "analysis": analysis,
                            "verbatim_ocr_excerpt": ocr_text[:3000],
                        }
                except Exception as exc:
                    last_exc = exc
                    print(f"[daisy_core] Vision model {model_id} failed: {exc}", file=sys.stderr, flush=True)
                    continue

            # Fallback if all dedicated REST vision models hit 404/429:
            # stream image to Live session + return verbatim Apple OCR ground truth
            await session.send_realtime_input(
                media=types.Blob(data=img_bytes, mime_type="image/jpeg")
            )
            return {
                "ok": True,
                "fallback": "live_plus_ocr",
                "verbatim_ocr_text": ocr_text[:6000] or "(No OCR text detected)",
                "instruction": (
                    "Read ONLY exact text/numbers from verbatim_ocr_text and the visual stream. "
                    "Never guess or invent anything. If not visible, say 'আমি স্ক্রিনে ওটা দেখতে পাচ্ছি না'."
                ),
                "rest_error": str(last_exc) if last_exc else None,
            }
        except asyncio.TimeoutError:
            msg = (
                "Screen capture timed out after 10 seconds. Please ask the user to enable Screen Recording "
                "permission for Daisy in System Settings -> Privacy & Security -> Screen Recording."
            )
            print(f"[daisy_core] Vision timeout: {msg}", file=sys.stderr, flush=True)
            return {"ok": False, "error": msg}
        except Exception as exc:
            print(f"[daisy_core] Vision error: {exc}", file=sys.stderr, flush=True)
            return {"ok": False, "error": str(exc)}
        finally:
            self._pending.pop(req_id, None)
            del img_bytes

    @staticmethod
    def _run_vision_generate(client: genai.Client, model_id: str, img_bytes: bytes, prompt: str) -> Any:
        try:
            cfg = types.GenerateContentConfig(
                temperature=0.0,
                media_resolution=types.MediaResolution.MEDIA_RESOLUTION_HIGH,
            )
            return client.models.generate_content(
                model=model_id,
                contents=[
                    types.Part.from_bytes(data=img_bytes, mime_type="image/jpeg"),
                    types.Part.from_text(text=prompt),
                ],
                config=cfg,
            )
        except Exception:
            # Retry without media_resolution enum if specific model rejects it
            return client.models.generate_content(
                model=model_id,
                contents=[
                    types.Part.from_bytes(data=img_bytes, mime_type="image/jpeg"),
                    types.Part.from_text(text=prompt),
                ],
                config=types.GenerateContentConfig(temperature=0.0),
            )
