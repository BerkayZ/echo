"""LSP-style Content-Length framing for JSON-RPC 2.0.

Wire format (UTF-8 only, no charset header):
    Content-Length: <byte count>\r\n
    \r\n
    <JSON body>

This module owns the encoder and decoder halves. Each is self-contained so
that they can be tested independently.

Error handling:
- Bad header / negative length / oversized payload -> raises FramingError.
- Truncated body (short read) -> raises FramingError.
- Non-UTF-8 bytes -> raises FramingError.
- The caller (server) converts FramingError into a JSON-RPC parse-error
  response; it never crashes.

Oversized payload limit: 5 MB. Payloads larger than this are rejected to
prevent memory exhaustion.
"""
from __future__ import annotations

import asyncio
import json
from typing import Any

MAX_PAYLOAD_BYTES = 5 * 1024 * 1024  # 5 MB


class FramingError(Exception):
    """Raised when a frame cannot be decoded correctly."""
    def __init__(self, message: str, code: int = -32700) -> None:
        super().__init__(message)
        self.code = code  # default: parse error


# ---------------------------------------------------------------------------
# Encoder
# ---------------------------------------------------------------------------

def encode_message(obj: dict[str, Any]) -> bytes:
    """Serialize *obj* to a Content-Length-framed UTF-8 JSON-RPC frame.

    Raises:
        ValueError: if *obj* cannot be JSON-serialised.
    """
    body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
    return header + body


# ---------------------------------------------------------------------------
# Decoder  (async, reads from asyncio.StreamReader)
# ---------------------------------------------------------------------------

async def read_message(reader: asyncio.StreamReader) -> dict[str, Any]:
    """Read one Content-Length-framed message from *reader*.

    Returns the parsed JSON object.

    Raises:
        FramingError: on any wire-level or encoding error.
        asyncio.IncompleteReadError: propagated if the stream closes mid-frame
            (the server catches this as a disconnect, not a framing error).
    """
    # --- Read headers until \r\n\r\n ---
    content_length: int | None = None
    while True:
        try:
            raw_line = await reader.readuntil(b"\r\n")
        except asyncio.IncompleteReadError:
            raise  # stream closed - not a framing error; let server handle
        except asyncio.LimitOverrunError:
            raise FramingError("Header line too long")

        line = raw_line.rstrip(b"\r\n")

        if line == b"":
            # Blank line after CRLF → end of headers
            break

        if b":" not in line:
            raise FramingError(f"Malformed header line: {line!r}")

        name_b, _, value_b = line.partition(b":")
        name = name_b.strip().lower().decode("ascii", errors="replace")
        value = value_b.strip()

        if name == "content-length":
            try:
                content_length = int(value)
            except ValueError:
                raise FramingError(f"Non-integer Content-Length: {value!r}")
            if content_length < 0:
                raise FramingError(f"Negative Content-Length: {content_length}")
        # Other headers (e.g. Content-Type) are accepted but ignored, per LSP
        # convention.  We do NOT reject unknown headers for forward-compat.

    if content_length is None:
        raise FramingError("Missing Content-Length header")

    if content_length > MAX_PAYLOAD_BYTES:
        # Drain a safe amount then raise (avoid blocking the reader forever)
        to_drain = min(content_length, MAX_PAYLOAD_BYTES)
        try:
            await reader.readexactly(to_drain)
        except asyncio.IncompleteReadError:
            pass
        raise FramingError(
            f"Payload too large: {content_length} bytes (limit {MAX_PAYLOAD_BYTES})"
        )

    # --- Read body ---
    try:
        body = await reader.readexactly(content_length)
    except asyncio.IncompleteReadError as exc:
        raise FramingError(
            f"Truncated body: expected {content_length} bytes, "
            f"got {len(exc.partial)}"
        ) from exc

    # --- Decode UTF-8 ---
    try:
        text = body.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise FramingError(f"Non-UTF-8 body: {exc}") from exc

    # --- Parse JSON ---
    try:
        return json.loads(text)
    except json.JSONDecodeError as exc:
        raise FramingError(f"Invalid JSON: {exc}") from exc
