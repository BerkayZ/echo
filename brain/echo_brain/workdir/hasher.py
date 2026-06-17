"""SHA-256 normalized content hasher for workdir dedup.

Provides a single public function ``sha256_normalized`` that normalises text
content (NFC + strip) before hashing, so whitespace-only changes to a file do
not trigger unnecessary re-embedding.  Binary content is hashed as-is.
"""
from __future__ import annotations

import hashlib
import struct
import unicodedata


def sha256_normalized(content: str | bytes) -> str:
    """Return hex-digest SHA-256 of *content* with light normalisation.

    For ``str``: applies NFC normalisation + strip before encoding to UTF-8.
    For ``bytes``: hashes as-is (binary content is not normalised).

    Args:
        content: Raw file content (text or bytes).

    Returns:
        64-character lowercase hex digest.
    """
    if isinstance(content, str):
        normalised = unicodedata.normalize("NFC", content).strip()
        raw = normalised.encode("utf-8", errors="replace")
    else:
        raw = content
    return hashlib.sha256(raw).hexdigest()


# ---------------------------------------------------------------------------
# Embedding pack/unpack helpers
# These mirror context/embeddings.py _vec_to_blob / _blob_to_vec exactly.
# Copied here (not imported) so workdir/ has no circular dep on context/.
# Format: little-endian float32, packed contiguously.
# ---------------------------------------------------------------------------


def vec_to_blob(vec: list[float]) -> bytes:
    """Pack a float list into a little-endian float32 BLOB."""
    return struct.pack(f"<{len(vec)}f", *vec)


def blob_to_vec(blob: bytes) -> list[float]:
    """Unpack a little-endian float32 BLOB into a float list."""
    n = len(blob) // 4
    return list(struct.unpack(f"<{n}f", blob))
