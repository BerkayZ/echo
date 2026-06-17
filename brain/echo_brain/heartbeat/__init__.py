"""echo_brain.heartbeat - scheduled background task subsystem.

Submodules:
- scheduler.py  - tick handler, receives run_heartbeat_tick RPC
- parser.py     - parse heartbeat.md
- executor.py   - run scheduled tasks as mini-agent-loops
"""
from __future__ import annotations
