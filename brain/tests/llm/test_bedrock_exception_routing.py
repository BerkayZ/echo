"""Regression tests for Bedrock exception routing.

Bug: ValidationException from boto3 was lumped into BedrockUnavailableError,
which misled the UI into showing "Bedrock unreachable" for what is actually
a bug in our prompt assembly (malformed message structure).

Fix: ValidationException is now classified as BedrockInvalidRequestError so
the agent loop can display a distinct "this is a bug, not a network problem"
message.

Tests:
- ValidationException -> BedrockInvalidRequestError (not BedrockUnavailableError)
- ThrottlingException still retries and eventually raises BedrockUnavailableError
- ServiceUnavailableException still raises BedrockUnavailableError
- UnrecognizedClientException still raises BedrockUnavailableError (fast-fail)
"""
from __future__ import annotations

from typing import Any
from unittest.mock import MagicMock, patch

import pytest

import echo_brain.llm.bedrock as bedrock_module
from echo_brain.llm.bedrock import (
    BedrockClient,
    BedrockInvalidRequestError,
    BedrockUnavailableError,
    set_credentials,
)


# ---------------------------------------------------------------------------
# Fake exception factories (mirror pattern from test_bedrock.py)
# ---------------------------------------------------------------------------


class ValidationException(Exception):
    """Simulates boto3 ValidationException (malformed Converse request)."""

    def __init__(self, msg: str = "1 validation error detected: messages[1].content") -> None:
        super().__init__(msg)
        self.response = {"ResponseMetadata": {"HTTPStatusCode": 400}}


class ThrottlingException(Exception):
    def __init__(self, msg: str = "too many requests") -> None:
        super().__init__(msg)
        self.response = {"ResponseMetadata": {"HTTPStatusCode": 429}}


class ServiceUnavailableException(Exception):
    def __init__(self, msg: str = "service unavailable") -> None:
        super().__init__(msg)
        self.response = {"ResponseMetadata": {"HTTPStatusCode": 503}}


class UnrecognizedClientException(Exception):
    def __init__(self, msg: str = "bad credentials") -> None:
        super().__init__(msg)
        self.response = {"ResponseMetadata": {"HTTPStatusCode": 403}}


# ---------------------------------------------------------------------------
# Autouse fixture: reset credential state
# ---------------------------------------------------------------------------


@pytest.fixture(autouse=True)
def reset_credentials() -> Any:
    bedrock_module._creds = None
    bedrock_module._creds_lock = None
    yield
    bedrock_module._creds = None
    bedrock_module._creds_lock = None


# ---------------------------------------------------------------------------
# ValidationException -> BedrockInvalidRequestError
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_validation_exception_raises_bedrock_invalid_request_error() -> None:
    """The primary regression: ValidationException must surface as
    BedrockInvalidRequestError, NOT BedrockUnavailableError."""
    await set_credentials("K", "S", "us-east-1")

    def _fail(*args: Any, **kwargs: Any) -> Any:
        raise ValidationException(
            "1 validation error: Value at 'messages.1.content' failed to satisfy constraint"
        )

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with pytest.raises(BedrockInvalidRequestError) as exc_info:
            async for _ in await client.converse_stream(
                messages=[{"role": "user", "content": [{"text": "hi"}]}],
            ):
                pass

    # Must be the specific type, not the parent
    assert type(exc_info.value) is BedrockInvalidRequestError


@pytest.mark.asyncio
async def test_validation_exception_is_not_bedrock_unavailable_error() -> None:
    """ValidationException must NOT raise BedrockUnavailableError."""
    await set_credentials("K", "S", "us-east-1")

    def _fail(*args: Any, **kwargs: Any) -> Any:
        raise ValidationException("toolResult has no matching toolUse")

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        try:
            async for _ in await client.converse_stream(
                messages=[{"role": "user", "content": [{"text": "hi"}]}],
            ):
                pass
        except BedrockUnavailableError:
            pytest.fail(
                "ValidationException was misclassified as BedrockUnavailableError; "
                "expected BedrockInvalidRequestError"
            )
        except BedrockInvalidRequestError:
            pass  # correct


@pytest.mark.asyncio
async def test_validation_exception_message_preserved() -> None:
    """The ValidationException message is preserved in BedrockInvalidRequestError."""
    await set_credentials("K", "S", "us-east-1")

    sentinel_msg = "toolResult blocks without matching toolUse in assistant turn"

    def _fail(*args: Any, **kwargs: Any) -> Any:
        raise ValidationException(sentinel_msg)

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with pytest.raises(BedrockInvalidRequestError) as exc_info:
            async for _ in await client.converse_stream(
                messages=[{"role": "user", "content": [{"text": "hi"}]}],
            ):
                pass

    assert sentinel_msg in str(exc_info.value)


@pytest.mark.asyncio
async def test_validation_exception_does_not_retry() -> None:
    """ValidationException must NOT trigger retries - it is a fast-fail error
    (retrying the same invalid request would always fail)."""
    await set_credentials("K", "S", "us-east-1")

    call_count = 0

    def _fail(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1
        raise ValidationException("bad messages structure")

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with pytest.raises(BedrockInvalidRequestError):
            async for _ in await client.converse_stream(
                messages=[{"role": "user", "content": [{"text": "hi"}]}],
            ):
                pass

    # Exactly 1 attempt - no retries
    assert call_count == 1, (
        f"ValidationException triggered {call_count} attempts; expected 1 (no retries)"
    )


# ---------------------------------------------------------------------------
# ThrottlingException still retries + raises BedrockUnavailableError
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_throttling_exception_retries_and_raises_unavailable() -> None:
    """ThrottlingException triggers up to 3 retries then BedrockUnavailableError
    (regression: must NOT become BedrockInvalidRequestError)."""
    await set_credentials("K", "S", "us-east-1")

    call_count = 0

    def _fail(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1
        raise ThrottlingException()

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with patch("time.sleep"):  # skip backoff sleep in tests
            with pytest.raises(BedrockUnavailableError):
                async for _ in await client.converse_stream(
                    messages=[{"role": "user", "content": [{"text": "hi"}]}],
                ):
                    pass

    # 1 initial + 3 retries = 4 total attempts
    assert call_count == 4, (
        f"ThrottlingException: expected 4 attempts (1+3 retries), got {call_count}"
    )


@pytest.mark.asyncio
async def test_throttling_exception_is_not_invalid_request_error() -> None:
    """ThrottlingException must raise BedrockUnavailableError, not BedrockInvalidRequestError."""
    await set_credentials("K", "S", "us-east-1")

    def _fail(*args: Any, **kwargs: Any) -> Any:
        raise ThrottlingException()

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with patch("time.sleep"):
            try:
                async for _ in await client.converse_stream(
                    messages=[{"role": "user", "content": [{"text": "hi"}]}],
                ):
                    pass
            except BedrockInvalidRequestError:
                pytest.fail(
                    "ThrottlingException was misclassified as BedrockInvalidRequestError"
                )
            except BedrockUnavailableError:
                pass  # correct


# ---------------------------------------------------------------------------
# ServiceUnavailableException -> BedrockUnavailableError (retries)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_service_unavailable_raises_bedrock_unavailable_error() -> None:
    """ServiceUnavailableException must eventually raise BedrockUnavailableError."""
    await set_credentials("K", "S", "us-east-1")

    call_count = 0

    def _fail(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1
        raise ServiceUnavailableException()

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with patch("time.sleep"):
            with pytest.raises(BedrockUnavailableError):
                async for _ in await client.converse_stream(
                    messages=[{"role": "user", "content": [{"text": "hi"}]}],
                ):
                    pass

    # ServiceUnavailableException is retryable: 1 + 3 = 4 attempts
    assert call_count == 4


@pytest.mark.asyncio
async def test_service_unavailable_is_not_invalid_request_error() -> None:
    """ServiceUnavailableException must NOT raise BedrockInvalidRequestError."""
    await set_credentials("K", "S", "us-east-1")

    def _fail(*args: Any, **kwargs: Any) -> Any:
        raise ServiceUnavailableException()

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with patch("time.sleep"):
            try:
                async for _ in await client.converse_stream(
                    messages=[{"role": "user", "content": [{"text": "hi"}]}],
                ):
                    pass
            except BedrockInvalidRequestError:
                pytest.fail(
                    "ServiceUnavailableException was misclassified as BedrockInvalidRequestError"
                )
            except BedrockUnavailableError:
                pass  # correct


# ---------------------------------------------------------------------------
# UnrecognizedClientException -> BedrockUnavailableError (fast-fail, no retry)
# ---------------------------------------------------------------------------


@pytest.mark.asyncio
async def test_unrecognized_client_exception_fails_fast() -> None:
    """UnrecognizedClientException (auth error) fails fast with BedrockUnavailableError,
    not BedrockInvalidRequestError, and does not retry."""
    await set_credentials("K", "S", "us-east-1")

    call_count = 0

    def _fail(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_count
        call_count += 1
        raise UnrecognizedClientException()

    client = BedrockClient(model_id="test-model")

    def fake_boto3(*args: Any, **kwargs: Any) -> MagicMock:
        mock = MagicMock()
        mock.converse_stream.side_effect = _fail
        return mock

    with patch("boto3.client", side_effect=fake_boto3):
        with pytest.raises(BedrockUnavailableError):
            async for _ in await client.converse_stream(
                messages=[{"role": "user", "content": [{"text": "hi"}]}],
            ):
                pass

    assert call_count == 1, (
        f"Auth error triggered {call_count} attempts; expected exactly 1 (fast-fail)"
    )


# ---------------------------------------------------------------------------
# BedrockInvalidRequestError is a distinct class hierarchy
# ---------------------------------------------------------------------------


def test_bedrock_invalid_request_error_is_not_subclass_of_unavailable() -> None:
    """BedrockInvalidRequestError must NOT be a subclass of BedrockUnavailableError
    so callers can catch them independently."""
    assert not issubclass(BedrockInvalidRequestError, BedrockUnavailableError), (
        "BedrockInvalidRequestError must be a separate exception class "
        "so the agent loop can handle it distinctly"
    )


def test_bedrock_invalid_request_error_is_exception() -> None:
    err = BedrockInvalidRequestError("test message")
    assert isinstance(err, Exception)
    assert str(err) == "test message"
