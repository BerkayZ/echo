"""echo_brain: Python-side agent process for Echo.

Communicates with the Swift host over stdin/stdout using JSON-RPC 2.0
framed with Content-Length headers (LSP-style). All log output goes to
stderr; stdout is exclusively for the RPC frame channel.
"""
from __future__ import annotations

__version__ = "0.1.0"
