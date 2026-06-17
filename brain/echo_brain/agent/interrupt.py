"""Interrupt registry for active agent turns.

The ``InterruptRegistry`` maps ``request_id -> asyncio.Event``.  The agent
loop registers an event at turn start; the ``interrupt`` RPC handler calls
``set_interrupt`` which sets the event; the loop checks ``is_set`` at
defined check-points (between stream chunks and after each tool call).

Stale entries are removed when the turn coroutine exits (via ``clear``).

All state is asyncio-safe (asyncio.Lock protects the registry dict).
"""
from __future__ import annotations

import asyncio
import logging

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# InterruptRegistry
# ---------------------------------------------------------------------------


class InterruptRegistry:
    """Process-global registry of per-turn interrupt events.

    Thread-safety: all operations are protected by an asyncio.Lock so they
    are safe to call from concurrent asyncio tasks.
    """

    def __init__(self) -> None:
        self._lock = asyncio.Lock()
        self._registry: dict[str, asyncio.Event] = {}

    async def register(self, request_id: str) -> asyncio.Event:
        """Create and register an interrupt event for *request_id*.

        If *request_id* is already registered (e.g. re-use due to a bug),
        the existing event is returned.

        Returns:
            A fresh ``asyncio.Event`` (not yet set).
        """
        async with self._lock:
            if request_id in self._registry:
                logger.warning(
                    "InterruptRegistry.register: %r already registered; "
                    "returning existing event.",
                    request_id,
                )
                return self._registry[request_id]
            event = asyncio.Event()
            self._registry[request_id] = event
            logger.debug("InterruptRegistry: registered %r", request_id)
            return event

    async def clear(self, request_id: str) -> None:
        """Remove *request_id* from the registry (idempotent).

        Called when the turn coroutine exits (in its ``finally`` block).
        """
        async with self._lock:
            removed = self._registry.pop(request_id, None)
            if removed is not None:
                logger.debug("InterruptRegistry: cleared %r", request_id)

    async def set_interrupt(self, request_id: str) -> None:
        """Set the interrupt event for *request_id*.

        If *request_id* is not in the registry (unknown or already finished),
        logs at INFO and returns without error (idempotent).
        """
        async with self._lock:
            event = self._registry.get(request_id)

        if event is None:
            logger.info(
                "InterruptRegistry.set_interrupt: %r not found (already done or unknown); "
                "ignoring (idempotent).",
                request_id,
            )
            return

        event.set()
        logger.info("InterruptRegistry: set interrupt for %r", request_id)

    async def is_set(self, request_id: str) -> bool:
        """Return True if the interrupt event for *request_id* is set.

        Returns False if *request_id* is not registered (safe: the turn may
        have already finished).
        """
        async with self._lock:
            event = self._registry.get(request_id)
        return event.is_set() if event is not None else False


# ---------------------------------------------------------------------------
# Module-level singleton
# ---------------------------------------------------------------------------

INTERRUPT_REGISTRY = InterruptRegistry()


# ---------------------------------------------------------------------------
# Convenience functions (used by rpc/server.py and agent/loop.py)
# ---------------------------------------------------------------------------


async def register_interrupt(request_id: str) -> asyncio.Event:
    """Register and return an interrupt event for *request_id*."""
    return await INTERRUPT_REGISTRY.register(request_id)


async def set_interrupt(request_id: str) -> None:
    """Set the interrupt for *request_id* (idempotent if unknown)."""
    await INTERRUPT_REGISTRY.set_interrupt(request_id)


async def clear_interrupt(request_id: str) -> None:
    """Remove *request_id* from the registry."""
    await INTERRUPT_REGISTRY.clear(request_id)


async def is_interrupt_set(request_id: str) -> bool:
    """Return True iff the interrupt event for *request_id* is set."""
    return await INTERRUPT_REGISTRY.is_set(request_id)
