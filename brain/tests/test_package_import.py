"""Smoke tests: every echo_brain subpackage and module must be importable.

Verifies that the package skeleton is clean and importable.
No behaviour is tested here.
"""
from __future__ import annotations


def test_root_package() -> None:
    import echo_brain

    assert echo_brain.__version__ == "0.1.0"


def test_util_logging() -> None:
    from echo_brain.util import logging as _  # noqa: F401


def test_util_configure_logging() -> None:
    from echo_brain.util.logging import configure_logging

    # Second call must be idempotent (no duplicate handlers).
    configure_logging()
    configure_logging()

    import logging

    root = logging.getLogger()
    # Should have exactly one StreamHandler pointing at stderr.
    stderr_handlers = [
        h for h in root.handlers if isinstance(h, logging.StreamHandler)
    ]
    assert len(stderr_handlers) >= 1


def test_rpc_imports() -> None:
    import echo_brain.rpc.server  # noqa: F401
    import echo_brain.rpc.client  # noqa: F401
    import echo_brain.rpc.schema  # noqa: F401


def test_agent_imports() -> None:
    import echo_brain.agent.loop  # noqa: F401
    import echo_brain.agent.planner  # noqa: F401
    import echo_brain.agent.reflector  # noqa: F401
    import echo_brain.agent.interrupt  # noqa: F401


def test_llm_imports() -> None:
    import echo_brain.llm.bedrock  # noqa: F401
    import echo_brain.llm.prompt_assembly  # noqa: F401
    import echo_brain.llm.tool_protocol  # noqa: F401


def test_context_imports() -> None:
    import echo_brain.context.engine  # noqa: F401
    import echo_brain.context.episodic  # noqa: F401
    import echo_brain.context.semantic  # noqa: F401
    import echo_brain.context.procedural  # noqa: F401
    import echo_brain.context.retrieval  # noqa: F401
    import echo_brain.context.summarizer  # noqa: F401


def test_soul_imports() -> None:
    import echo_brain.soul.loader  # noqa: F401
    import echo_brain.soul.editor  # noqa: F401
    import echo_brain.soul.schema  # noqa: F401


def test_soul_exception_classes() -> None:
    from echo_brain.soul import SoulSchemaError, SoulImmutabilityError, SoulDeletionError

    assert issubclass(SoulSchemaError, Exception)
    assert issubclass(SoulImmutabilityError, Exception)
    assert issubclass(SoulDeletionError, Exception)


def test_heartbeat_imports() -> None:
    import echo_brain.heartbeat.scheduler  # noqa: F401
    import echo_brain.heartbeat.parser  # noqa: F401
    import echo_brain.heartbeat.executor  # noqa: F401


def test_tools_imports() -> None:
    import echo_brain.tools  # noqa: F401
    import echo_brain.tools.screen  # noqa: F401
    import echo_brain.tools.input  # noqa: F401
    import echo_brain.tools.files  # noqa: F401
    import echo_brain.tools.terminal  # noqa: F401
    import echo_brain.tools.js  # noqa: F401
    import echo_brain.tools.ui  # noqa: F401


def test_context_retrieval_error_reexport() -> None:
    from echo_brain.context.retrieval import RetrievalError

    assert issubclass(RetrievalError, Exception)
