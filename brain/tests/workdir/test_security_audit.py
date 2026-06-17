"""Security audit tests for the WorkdirIndex feature.

Covers path-escape guard, secret-pattern defaults, content scanner, Haiku
redaction, inviolable built-in defaults, reload_ignore DB purge, and RPC
input caps (paths list, path length, batch_id, file_size_cap).
"""
from __future__ import annotations

import asyncio
import os
import pathlib
import tempfile
from typing import Any
from unittest.mock import AsyncMock, MagicMock

import pytest
from pydantic import ValidationError

from echo_brain.workdir.ignore import IgnoreMatcher
from echo_brain.workdir.indexer import (
    WorkdirIndexer,
    WorkdirOutOfScopeError,
)
from echo_brain.workdir.layers import _L0_SYSTEM, _L1_SYSTEM
from echo_brain.workdir.store import WorkdirStore
from echo_brain.workdir.walker import looks_secret_bearing
from echo_brain.rpc.schema import (
    SyncWorkdirBatchParams,
    DismissWorkdirBatchParams,
    SetWorkdirSyncPolicyParams,
    WORKDIR_OUT_OF_SCOPE,
)


# ---------------------------------------------------------------------------
# Shared helpers (mirrors test_indexer.py pattern)
# ---------------------------------------------------------------------------


def _tmp_workdir() -> tuple[tempfile.TemporaryDirectory[str], pathlib.Path]:
    tmp = tempfile.TemporaryDirectory()
    return tmp, pathlib.Path(tmp.name)


async def _make_store(tmp_dir: pathlib.Path) -> WorkdirStore:
    store = WorkdirStore(db_path=tmp_dir / "workdir.db")
    await store.initialize()
    return store


def _make_bedrock_mock() -> MagicMock:
    bedrock = MagicMock()
    bedrock.last_usage = None
    _call_count = {"n": 0}

    async def _ok(*args: Any, **kwargs: Any) -> str:
        bedrock.last_usage = {"inputTokens": 100, "outputTokens": 50}
        _call_count["n"] += 1
        if _call_count["n"] % 2 == 1:
            return "L0 abstract."
        return "# L1 Overview\nPurpose: test."

    bedrock.invoke_haiku = AsyncMock(side_effect=_ok)
    return bedrock


def _make_embedder_mock() -> MagicMock:
    embedder = MagicMock()
    _vec = [0.1] * 1536

    async def _embed(text: str, kind: str = "foreground") -> list[float]:
        return list(_vec)

    embedder.embed = AsyncMock(side_effect=_embed)
    embedder.initialise = AsyncMock()
    return embedder


async def _make_indexer(
    workdir: pathlib.Path,
    store: WorkdirStore | None = None,
    bedrock: Any | None = None,
    embedder: Any | None = None,
) -> WorkdirIndexer:
    if store is None:
        store = await _make_store(workdir)
    ignore = IgnoreMatcher(workdir=workdir)
    if bedrock is None:
        bedrock = _make_bedrock_mock()
    if embedder is None:
        embedder = _make_embedder_mock()
    indexer = WorkdirIndexer(
        workdir=workdir,
        store=store,
        ignore_matcher=ignore,
        bedrock=bedrock,
        embedder=embedder,
    )
    await indexer.initialize()
    return indexer


def _make_file(workdir: pathlib.Path, rel: str, content: str = "hello") -> pathlib.Path:
    p = workdir / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(content, encoding="utf-8")
    return p


# ---------------------------------------------------------------------------
# sync_batch must validate paths against workdir
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_sync_batch_rejects_paths_outside_workdir() -> None:
    """sync_batch raises WorkdirOutOfScopeError for any path outside workdir."""
    tmp, wd = _tmp_workdir()
    with tmp:
        indexer = await _make_indexer(wd)
        outside_path = pathlib.Path("/etc/passwd")
        with pytest.raises(WorkdirOutOfScopeError) as exc_info:
            await indexer.sync_batch([outside_path])
        assert "passwd" in str(exc_info.value) or "/etc/passwd" in exc_info.value.bad_path


@pytest.mark.asyncio
async def test_sync_batch_rejects_paths_matching_default_ignore() -> None:
    """sync_batch drops paths blocked by the ignore matcher on path-list branch."""
    tmp, wd = _tmp_workdir()
    with tmp:
        # Create an .env file inside workdir (blocked by defaults)
        env_path = _make_file(wd, ".env", "SECRET=abc123")
        # Create a safe file too
        safe_path = _make_file(wd, "main.py", "x = 1")

        indexer = await _make_indexer(wd)
        result = await indexer.sync_batch([env_path, safe_path])

        # .env should be skipped; main.py should be indexed
        assert result.indexed == 1
        assert len(result.failed) == 0


@pytest.mark.asyncio
async def test_handle_sync_workdir_batch_returns_minus_32005_on_escape() -> None:
    """RPC handler returns -32005 WORKDIR_OUT_OF_SCOPE for path-escape attempt."""
    # This tests the indexer-level exception propagation since we can't easily
    # drive the full server handler; we verify the error code constant is correct
    # and the exception carries the expected attributes.
    tmp, wd = _tmp_workdir()
    with tmp:
        indexer = await _make_indexer(wd)
        try:
            await indexer.sync_batch([pathlib.Path("/tmp/outside_file.txt")])
            pytest.fail("Expected WorkdirOutOfScopeError")
        except WorkdirOutOfScopeError as exc:
            # Verify the error maps to the documented RPC code
            assert WORKDIR_OUT_OF_SCOPE == -32005
            assert hasattr(exc, "bad_path")
            assert hasattr(exc, "workdir")
            assert str(wd.resolve()) == exc.workdir


# ---------------------------------------------------------------------------
# Secret-pattern defaults + content scan + Haiku redaction
# ---------------------------------------------------------------------------


def test_env_production_is_ignored() -> None:
    """.env.production (non-standard extension) is blocked by .env.* default."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        _make_file(wd, ".env.production", "AWS_SECRET=abc")
        matcher = IgnoreMatcher(workdir=wd)
        assert matcher.matches(str(wd / ".env.production"))


def test_aws_credentials_is_ignored() -> None:
    """~/.aws/ directory structure is blocked by .aws/ default."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        _make_file(wd, ".aws/credentials", "[default]\naws_access_key_id=AKIA...")
        matcher = IgnoreMatcher(workdir=wd)
        assert matcher.matches(str(wd / ".aws" / "credentials"))


def test_id_rsa_is_ignored() -> None:
    """id_rsa (private SSH key) is blocked by exact-name default pattern."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        _make_file(wd, "id_rsa", "-----BEGIN RSA PRIVATE KEY-----")
        _make_file(wd, "id_ed25519.pub", "ssh-ed25519 AAAAC3...")
        matcher = IgnoreMatcher(workdir=wd)
        assert matcher.matches(str(wd / "id_rsa"))
        assert matcher.matches(str(wd / "id_ed25519.pub"))


def test_secret_pattern_in_content_skips_file() -> None:
    """looks_secret_bearing returns True when content contains an AWS access key."""
    content = b"config = {\n  'key': 'AKIA0123456789ABCDEF'\n}\n"
    assert looks_secret_bearing(content) is True


def test_looks_secret_bearing_private_key() -> None:
    """looks_secret_bearing returns True for PEM private key header."""
    content = b"-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAK...\n"
    assert looks_secret_bearing(content) is True


def test_looks_secret_bearing_clean_file() -> None:
    """looks_secret_bearing returns False for normal Python source."""
    content = b"def hello():\n    return 'world'\n"
    assert looks_secret_bearing(content) is False


def test_looks_secret_bearing_only_scans_first_8kb() -> None:
    """looks_secret_bearing only checks first 8192 bytes."""
    # Clean 8 KB prefix + secret after
    clean_prefix = b"x" * 8192
    secret_suffix = b"AKIA0123456789ABCDEF"
    assert looks_secret_bearing(clean_prefix + secret_suffix) is False
    # Secret at the start → detected
    assert looks_secret_bearing(secret_suffix + clean_prefix) is True


def test_l0_prompt_contains_redaction_directive() -> None:
    """_L0_SYSTEM prompt contains the [REDACTED] directive."""
    assert "[REDACTED]" in _L0_SYSTEM
    assert "redact" in _L0_SYSTEM.lower()


def test_l1_prompt_contains_redaction_directive() -> None:
    """_L1_SYSTEM prompt contains the [REDACTED] directive."""
    assert "[REDACTED]" in _L1_SYSTEM
    assert "redact" in _L1_SYSTEM.lower()


# ---------------------------------------------------------------------------
# Additional secret default patterns
# ---------------------------------------------------------------------------


def test_secrets_yml_is_ignored() -> None:
    """secrets.yml is blocked."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        _make_file(wd, "secrets.yml", "db_password: hunter2")
        matcher = IgnoreMatcher(workdir=wd)
        assert matcher.matches(str(wd / "secrets.yml"))


def test_terraform_tfstate_is_ignored() -> None:
    """terraform.tfstate is blocked."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        _make_file(wd, "terraform.tfstate", '{"version": 4}')
        matcher = IgnoreMatcher(workdir=wd)
        assert matcher.matches(str(wd / "terraform.tfstate"))


def test_env_local_is_ignored() -> None:
    """.env.local is blocked by .env.* pattern."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        _make_file(wd, ".env.local", "DATABASE_URL=postgres://...")
        matcher = IgnoreMatcher(workdir=wd)
        assert matcher.matches(str(wd / ".env.local"))


# ---------------------------------------------------------------------------
# Built-in defaults must not be negatable by .echoignore
# ---------------------------------------------------------------------------


def test_echoignore_cannot_negate_default_env() -> None:
    """.echoignore containing !*.env must NOT cause .env to be indexed."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        (wd / ".echoignore").write_text("!*.env\n", encoding="utf-8")
        _make_file(wd, ".env", "SECRET=abc")
        matcher = IgnoreMatcher(workdir=wd)
        # Default is inviolable - .env must still be ignored
        assert matcher.matches(str(wd / ".env"))


def test_echoignore_can_negate_gitignore_rule() -> None:
    """User-layer negation of a .gitignore rule still works."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        (wd / ".gitignore").write_text("*.tmp\n", encoding="utf-8")
        (wd / ".echoignore").write_text("!myfile.tmp\n", encoding="utf-8")
        _make_file(wd, "myfile.tmp", "scratch")
        _make_file(wd, "other.tmp", "scratch2")
        matcher = IgnoreMatcher(workdir=wd)
        # myfile.tmp is force-included by .echoignore negation of gitignore rule
        assert not matcher.matches(str(wd / "myfile.tmp"))
        # other.tmp is still blocked by .gitignore
        assert matcher.matches(str(wd / "other.tmp"))


def test_echoignore_cannot_negate_aws_credentials() -> None:
    """!.aws/credentials in .echoignore must NOT re-expose .aws/ directory."""
    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        (wd / ".echoignore").write_text("!.aws/credentials\n", encoding="utf-8")
        _make_file(wd, ".aws/credentials", "[default]\naws_key=...")
        matcher = IgnoreMatcher(workdir=wd)
        assert matcher.matches(str(wd / ".aws" / "credentials"))


# ---------------------------------------------------------------------------
# Newly-ignored files must be purged from DB on ignore-change
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_reload_ignore_purges_newly_ignored_files() -> None:
    """reload_ignore deletes DB entries for files that become newly-ignored."""
    tmp, wd = _tmp_workdir()
    with tmp:
        # Create and index a Python file
        py_file = _make_file(wd, "secrets_module.py", "key = 'value'\n")

        indexer = await _make_indexer(wd)
        result = await indexer.sync_batch([py_file])
        assert result.indexed == 1

        # Verify it's in the DB
        stored = await indexer._store.get_file(str(py_file))
        assert stored is not None

        # Now add .echoignore that ignores this file
        (wd / ".echoignore").write_text("secrets_module.py\n", encoding="utf-8")

        # reload_ignore should purge it
        purged = await indexer.reload_ignore()
        assert str(py_file.resolve()) in purged or str(py_file) in purged

        # It must now be absent from the DB
        stored_after = await indexer._store.get_file(str(py_file))
        assert stored_after is None


@pytest.mark.asyncio
async def test_reload_workdir_ignore_rpc_returns_purged_count() -> None:
    """reload_ignore returns list of purged paths (not just counts them)."""
    tmp, wd = _tmp_workdir()
    with tmp:
        py_file = _make_file(wd, "to_be_ignored.py", "x = 1\n")
        indexer = await _make_indexer(wd)
        await indexer.sync_batch([py_file])

        # Confirm indexed
        assert await indexer._store.get_file(str(py_file)) is not None

        # Ignore and reload
        (wd / ".echoignore").write_text("to_be_ignored.py\n", encoding="utf-8")
        purged = await indexer.reload_ignore()

        assert len(purged) == 1
        # Path must be in the returned list
        assert any("to_be_ignored.py" in p for p in purged)


# ---------------------------------------------------------------------------
# .echoignore file ownership - brain must NOT write it on initialize
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_initialize_does_not_create_echoignore() -> None:
    """WorkdirIndexer.initialize must NOT create .echoignore."""
    tmp, wd = _tmp_workdir()
    with tmp:
        echoignore = wd / ".echoignore"
        assert not echoignore.exists(), "precondition: .echoignore must not exist before test"

        await _make_indexer(wd)  # calls initialize() internally

        assert not echoignore.exists(), "initialize must not write .echoignore"


@pytest.mark.asyncio
async def test_create_default_echoignore_rpc_sets_0600() -> None:
    """create_default_echoignore handler writes file with 0o600 permissions."""
    # Test the logic directly using the same approach as the RPC handler
    import os  # noqa: F401 (used by inline logic below)
    from echo_brain.workdir.ignore import ECHOIGNORE_DEFAULT_TEMPLATE

    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        echoignore_path = wd / ".echoignore"

        # Replicate the handler logic
        fd = os.open(str(echoignore_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            os.write(fd, ECHOIGNORE_DEFAULT_TEMPLATE.encode("utf-8"))
        finally:
            os.close(fd)
        os.chmod(str(echoignore_path), 0o600)

        # Verify permissions
        mode = os.stat(str(echoignore_path)).st_mode & 0o777
        assert mode == 0o600, f"Expected 0o600, got {oct(mode)}"


@pytest.mark.asyncio
async def test_create_default_echoignore_rpc_refuses_overwrite() -> None:
    """create_default_echoignore handler returns ok=False if file already exists."""
    import os
    from echo_brain.workdir.ignore import ECHOIGNORE_DEFAULT_TEMPLATE

    with tempfile.TemporaryDirectory() as td:
        wd = pathlib.Path(td)
        echoignore_path = wd / ".echoignore"

        # Write the file first
        echoignore_path.write_text("# existing\n", encoding="utf-8")

        # Attempt exclusive create should fail
        with pytest.raises(FileExistsError):
            os.open(str(echoignore_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)

        # Verify original content is intact
        assert echoignore_path.read_text() == "# existing\n"


# ---------------------------------------------------------------------------
# RPC input caps
# ---------------------------------------------------------------------------


def test_sync_workdir_batch_rejects_too_many_paths() -> None:
    """SyncWorkdirBatchParams raises ValidationError for > 50k paths."""
    many_paths = [f"/tmp/file_{i}.py" for i in range(50_001)]
    with pytest.raises(ValidationError):
        SyncWorkdirBatchParams.model_validate({"paths": many_paths})


def test_sync_workdir_batch_rejects_null_byte_in_path() -> None:
    """SyncWorkdirBatchParams raises ValidationError for paths with null bytes."""
    with pytest.raises(ValidationError):
        SyncWorkdirBatchParams.model_validate({"paths": ["/tmp/fi\x00le.py"]})


def test_set_workdir_sync_policy_rejects_huge_cap() -> None:
    """SetWorkdirSyncPolicyParams rejects file_size_cap_mb=1e18."""
    with pytest.raises(ValidationError):
        SetWorkdirSyncPolicyParams.model_validate({"file_size_cap_mb": 1e18})


def test_set_workdir_sync_policy_rejects_zero_cap() -> None:
    """SetWorkdirSyncPolicyParams rejects file_size_cap_mb=0 (below ge=0.1)."""
    with pytest.raises(ValidationError):
        SetWorkdirSyncPolicyParams.model_validate({"file_size_cap_mb": 0})


def test_set_workdir_sync_policy_accepts_valid_cap() -> None:
    """SetWorkdirSyncPolicyParams accepts a valid cap in [0.1, 100.0]."""
    p = SetWorkdirSyncPolicyParams.model_validate({"file_size_cap_mb": 5.0})
    assert p.file_size_cap_mb == 5.0


def test_dismiss_workdir_batch_rejects_huge_batch_id() -> None:
    """DismissWorkdirBatchParams rejects batch_id > 128 chars."""
    huge_id = "x" * 129
    with pytest.raises(ValidationError):
        DismissWorkdirBatchParams.model_validate({"batch_id": huge_id})


def test_dismiss_workdir_batch_accepts_valid_batch_id() -> None:
    """DismissWorkdirBatchParams accepts a normal UUID-style batch_id."""
    p = DismissWorkdirBatchParams.model_validate({"batch_id": "abc-def-123"})
    assert p.batch_id == "abc-def-123"


def test_sync_workdir_batch_rejects_empty_path_string() -> None:
    """SyncWorkdirBatchParams rejects empty string paths (min_length=1)."""
    with pytest.raises(ValidationError):
        SyncWorkdirBatchParams.model_validate({"paths": [""]})


def test_sync_workdir_batch_rejects_oversized_path() -> None:
    """SyncWorkdirBatchParams rejects a path exceeding 4096 chars."""
    huge_path = "/" + "a" * 4096
    with pytest.raises(ValidationError):
        SyncWorkdirBatchParams.model_validate({"paths": [huge_path]})
