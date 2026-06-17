"""Framing round-trip tests.

Tests:
- encode → decode symmetry
- sequential multi-frame buffer
- oversized payload rejection
- truncated body
- non-UTF-8 body
- negative Content-Length
- missing Content-Length
- valid JSON with extra headers (should be tolerated)
- fuzz: 1000 iterations of malformed frames (no crash)
"""
from __future__ import annotations

import asyncio
import io
import json
import struct
import random

import pytest

from echo_brain.rpc.framing import (
    FramingError,
    MAX_PAYLOAD_BYTES,
    encode_message,
    read_message,
)


# ---------------------------------------------------------------------------
# Helper: create an asyncio.StreamReader from bytes
# ---------------------------------------------------------------------------

def _reader(data: bytes) -> asyncio.StreamReader:
    r = asyncio.StreamReader()
    r.feed_data(data)
    r.feed_eof()
    return r


# ---------------------------------------------------------------------------
# Encoder tests
# ---------------------------------------------------------------------------

def test_encode_produces_content_length_header():
    data = encode_message({"jsonrpc": "2.0", "method": "ping"})
    header, _, body = data.partition(b"\r\n\r\n")
    assert b"Content-Length:" in header
    cl = int(header.split(b"Content-Length:")[-1].strip())
    assert cl == len(body)


def test_encode_utf8():
    msg = {"text": "日本語テスト\U0001F600"}
    data = encode_message(msg)
    body = data.split(b"\r\n\r\n", 1)[1]
    assert json.loads(body.decode("utf-8"))["text"] == msg["text"]


def test_encode_null_value():
    data = encode_message({"id": None, "result": None})
    assert b"null" in data


# ---------------------------------------------------------------------------
# Decoder tests
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_decode_round_trip_request():
    orig = {"jsonrpc": "2.0", "id": 1, "method": "ping", "params": {}}
    frame = encode_message(orig)
    r = _reader(frame)
    msg = await read_message(r)
    assert msg == orig


@pytest.mark.asyncio
async def test_decode_round_trip_response():
    orig = {"jsonrpc": "2.0", "id": "abc", "result": {"pong": True}}
    frame = encode_message(orig)
    r = _reader(frame)
    msg = await read_message(r)
    assert msg["result"]["pong"] is True
    assert msg["id"] == "abc"


@pytest.mark.asyncio
async def test_decode_round_trip_notification():
    orig = {"jsonrpc": "2.0", "method": "stream.token", "params": {"delta": "hi"}}
    frame = encode_message(orig)
    r = _reader(frame)
    msg = await read_message(r)
    assert msg["method"] == "stream.token"
    assert "id" not in msg


@pytest.mark.asyncio
async def test_decode_multiple_frames_sequential():
    """Feed three frames one after another; each must decode correctly."""
    msgs = [{"jsonrpc": "2.0", "id": i, "method": f"m{i}"} for i in range(3)]
    combined = b"".join(encode_message(m) for m in msgs)
    r = asyncio.StreamReader()
    r.feed_data(combined)
    r.feed_eof()
    for expected in msgs:
        received = await read_message(r)
        assert received["id"] == expected["id"]


@pytest.mark.asyncio
async def test_decode_extra_header_tolerated():
    """Content-Type header should be silently ignored (LSP convention)."""
    body = b'{"jsonrpc":"2.0","id":1,"method":"ping"}'
    frame = (
        f"Content-Length: {len(body)}\r\n"
        f"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n"
        f"\r\n"
    ).encode("ascii") + body
    r = _reader(frame)
    msg = await read_message(r)
    assert msg["id"] == 1


# ---------------------------------------------------------------------------
# Error handling tests
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_missing_content_length_raises():
    frame = b"X-Custom: value\r\n\r\n{}"
    r = _reader(frame)
    with pytest.raises(FramingError, match="Missing Content-Length"):
        await read_message(r)


@pytest.mark.asyncio
async def test_negative_content_length_raises():
    frame = b"Content-Length: -1\r\n\r\n{}"
    r = _reader(frame)
    with pytest.raises(FramingError, match="Negative Content-Length"):
        await read_message(r)


@pytest.mark.asyncio
async def test_non_integer_content_length_raises():
    frame = b"Content-Length: notanumber\r\n\r\n{}"
    r = _reader(frame)
    with pytest.raises(FramingError, match="Non-integer"):
        await read_message(r)


@pytest.mark.asyncio
async def test_oversized_payload_raises():
    # Claim a 6 MB body
    frame = f"Content-Length: {MAX_PAYLOAD_BYTES + 1}\r\n\r\n".encode("ascii")
    r = asyncio.StreamReader()
    r.feed_data(frame)
    r.feed_eof()
    with pytest.raises(FramingError, match="Payload too large"):
        await read_message(r)


@pytest.mark.asyncio
async def test_truncated_body_raises():
    body = b'{"jsonrpc":"2.0"}'
    # Claim 100 bytes but only provide len(body)
    frame = f"Content-Length: 100\r\n\r\n".encode("ascii") + body
    r = asyncio.StreamReader()
    r.feed_data(frame)
    r.feed_eof()
    with pytest.raises((FramingError, asyncio.IncompleteReadError)):
        await read_message(r)


@pytest.mark.asyncio
async def test_invalid_json_raises():
    body = b"not-json-at-all"
    frame = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body
    r = _reader(frame)
    with pytest.raises(FramingError, match="Invalid JSON"):
        await read_message(r)


@pytest.mark.asyncio
async def test_non_utf8_body_raises():
    body = bytes([0xFF, 0xFE, 0xFD])
    frame = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body
    r = _reader(frame)
    with pytest.raises(FramingError, match="Non-UTF-8"):
        await read_message(r)


# ---------------------------------------------------------------------------
# Fuzz: 1000 iterations, no crash
# ---------------------------------------------------------------------------

@pytest.mark.asyncio
async def test_fuzz_1000_iterations():
    """1000 iterations of malformed / edge-case frames.
    No unhandled exception must escape; only FramingError or
    asyncio.IncompleteReadError are expected.
    """
    rng = random.Random(0xDEADBEEFCAFEBABE)
    passed = 0

    for i in range(1000):
        frame = _make_fuzz_frame(rng, i)
        r = asyncio.StreamReader()
        r.feed_data(frame)
        r.feed_eof()

        try:
            await read_message(r)
            # A valid frame - fine
        except FramingError:
            pass  # expected
        except asyncio.IncompleteReadError:
            pass  # expected (stream closed mid-read)
        except Exception as exc:
            raise AssertionError(
                f"Unexpected exception on iteration {i}: {type(exc).__name__}: {exc}"
            ) from exc
        passed += 1

    assert passed == 1000, f"Only {passed}/1000 iterations completed"


def _make_fuzz_frame(rng: random.Random, iteration: int) -> bytes:
    variant = iteration % 14
    if variant == 0:
        return bytes(rng.randint(0, 255) for _ in range(rng.randint(0, 256)))
    elif variant == 1:
        return b"Content-Length: 100\r\n\r\nshort"
    elif variant == 2:
        return b"Content-Length: notanumber\r\n\r\n{}"
    elif variant == 3:
        return b"X-Header: value\r\n\r\n{}"
    elif variant == 4:
        return b"Content-Length: -99\r\n\r\n{}"
    elif variant == 5:
        return b"Content-Length: 999999999\r\n\r\n{}"
    elif variant == 6:
        body = b"not-json!"
        return f"Content-Length: {len(body)}\r\n\r\n".encode() + body
    elif variant == 7:
        body = bytes([0xFF, 0xFE, 0xFD])
        return f"Content-Length: {len(body)}\r\n\r\n".encode() + body
    elif variant == 8:
        return b""
    elif variant == 9:
        # Unicode stress
        body = '{"method":"ping","params":{"text":"日本語\U0001F600"}}'.encode("utf-8")
        return f"Content-Length: {len(body)}\r\n\r\n".encode() + body
    elif variant == 10:
        return b"Content-Length: 2\r\n\r\nContent-Length: 3\r\n\r\n{}\r"
    elif variant == 11:
        return b"Content-Length: 0\r\n\r\n"
    elif variant == 12:
        # Correct frame but very large unicode body
        body = ("x" * rng.randint(1, 50000)).encode("utf-8")
        return f"Content-Length: {len(body)}\r\n\r\n".encode() + body
    else:
        # Zero-length JSON object
        body = b"{}"
        return f"Content-Length: {len(body)}\r\n\r\n".encode() + body
