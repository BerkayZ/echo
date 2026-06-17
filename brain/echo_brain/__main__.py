"""Entry point for the echo-brain process.

Responsibilities:
- Configure logging to stderr (stdout is reserved for the JSON-RPC frame
  channel; never write to stdout from this process).
- Open asyncio streams over stdin/stdout.
- Delegate to rpc.server.serve() for the JSON-RPC loop.
- Initialize Sentry crash reporting if ECHO_CRASH_REPORTING_PYTHON=1
  AND ECHO_SENTRY_DSN is set (both must be present as a belt-and-suspenders
  gate). The Swift UI sets the consent flag and propagates it via
  set_crash_reporting_consent RPC. The env var is an additional process-level
  gate.

Usage (Swift launches this):
    python3.12 -m echo_brain
"""
from __future__ import annotations

import asyncio
import logging
import os
import sys

from echo_brain.util.logging import configure_logging
from echo_brain.rpc.server import serve

logger = logging.getLogger(__name__)


def _maybe_init_sentry() -> None:
    """Initialize Sentry if both the consent env var and DSN are set.

    The set_crash_reporting_consent RPC is the primary gate (consent is
    user-controlled). This function handles the startup case where consent
    was granted in a previous session and is re-applied on process start via
    environment variables set by the Swift launcher.

    ECHO_CRASH_REPORTING_PYTHON=1  - set by Swift if the user consented.
    ECHO_SENTRY_DSN                - set by the build pipeline (never by user).
    Both must be present; absence of either is a no-op.
    """
    consent = os.environ.get("ECHO_CRASH_REPORTING_PYTHON", "").strip() == "1"
    if not consent:
        return
    from echo_brain.util.crash_reporting import get_dsn_from_env, init_sentry  # noqa: PLC0415
    dsn = get_dsn_from_env()
    if dsn:
        # Env var contract (Swift must set these when spawning echo-brain):
        #   ECHO_SENTRY_ENVIRONMENT - "production" | "beta" | "development"
        #                              (default: "production")
        #   ECHO_APP_VERSION - semantic version string, e.g. "1.2.3"
        #                              (default: "0.1.0")
        sentry_env = os.environ.get("ECHO_SENTRY_ENVIRONMENT", "production")
        app_version = os.environ.get("ECHO_APP_VERSION", "0.1.0")
        init_sentry(dsn=dsn, environment=sentry_env, version=app_version)


async def _run() -> None:
    """Wire stdin/stdout as asyncio streams and start the RPC server loop."""
    loop = asyncio.get_running_loop()

    # Open asyncio stream readers/writers over the raw stdin/stdout file
    # descriptors. stdout.buffer is the raw binary channel; stderr is for
    # logs only.
    reader = asyncio.StreamReader()
    read_protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: read_protocol, sys.stdin.buffer)

    # The write protocol MUST be FlowControlMixin (or a subclass) - using bare
    # ``asyncio.BaseProtocol`` produced
    #   AttributeError: 'BaseProtocol' object has no attribute '_drain_helper'
    # on every ``StreamWriter.drain()`` call, because ``drain()`` calls
    # ``self._protocol._drain_helper()``. The error was logged for every RPC
    # response but write() still pushed data into the pipe, masking the bug
    # for short messages and breaking longer streaming turns.
    #
    # ``FlowControlMixin`` is documented as internal but is what
    # ``StreamReaderProtocol`` (used for the reader side above) extends and is
    # the canonical fix in the cpython issue tracker:
    # https://github.com/python/cpython/issues/74910
    from asyncio.streams import FlowControlMixin  # noqa: PLC0415

    write_transport, write_protocol = await loop.connect_write_pipe(
        lambda: FlowControlMixin(loop=loop), sys.stdout.buffer
    )
    writer = asyncio.StreamWriter(write_transport, write_protocol, reader, loop)

    logger.info("echo-brain starting; RPC transport: stdin/stdout")
    try:
        await serve(reader, writer)
    except asyncio.CancelledError:
        logger.info("echo-brain RPC loop cancelled; shutting down")
    except Exception:  # broad catch at process boundary - log and exit cleanly
        logger.exception("Unhandled exception in RPC loop; exiting")
        raise
    finally:
        logger.info("echo-brain exiting")


def main() -> None:
    """Synchronous entry point (used by the `echo-brain` console script)."""
    configure_logging()
    _maybe_init_sentry()
    try:
        asyncio.run(_run())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
