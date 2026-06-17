"""Pydantic v2 validation tests for StreamArtifactParams.

Tests:
  - Valid params accepted
  - Empty title rejected (min_length=1)
  - Title at max_length=512 accepted; title at 513 rejected
  - Missing required fields raise ValidationError
  - Default values for schema_version and mime
  - html field present and accepted
  - icon field optional (None accepted)
"""

import pytest
from pydantic import ValidationError

from echo_brain.rpc.schema import StreamArtifactParams, UIShowArtifactParams


# ---------------------------------------------------------------------------
# Valid params
# ---------------------------------------------------------------------------

VALID_UUID = "550e8400-e29b-41d4-a716-446655440000"


def test_valid_params_accepted():
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title="My Chart",
        html="<html><body>hello</body></html>",
    )
    assert params.request_id == "req-1"
    assert params.artifact_id == VALID_UUID
    assert params.schema_version == 1
    assert params.mime == "text/html"
    assert params.title == "My Chart"
    assert params.icon is None
    assert "<body>hello</body>" in params.html


def test_icon_optional_none():
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title="Test",
        html="<html></html>",
        icon=None,
    )
    assert params.icon is None


def test_icon_optional_provided():
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title="Test",
        html="<html></html>",
        icon="chart.bar.fill",
    )
    assert params.icon == "chart.bar.fill"


def test_default_schema_version_is_1():
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title="Test",
        html="<html></html>",
    )
    assert params.schema_version == 1


def test_default_mime_is_text_html():
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title="Test",
        html="<html></html>",
    )
    assert params.mime == "text/html"


# ---------------------------------------------------------------------------
# Title validation (min_length=1, max_length=512)
# ---------------------------------------------------------------------------

def test_empty_title_rejected():
    """Empty title must be rejected at the Pydantic layer."""
    with pytest.raises(ValidationError) as exc_info:
        StreamArtifactParams(
            request_id="req-1",
            artifact_id=VALID_UUID,
            title="",
            html="<html></html>",
        )
    errors = exc_info.value.errors()
    title_errors = [e for e in errors if "title" in str(e.get("loc", ""))]
    assert title_errors, f"Expected title validation error, got: {errors}"


def test_title_at_max_length_accepted():
    """Title at exactly max_length=512 must be accepted."""
    title = "A" * 512
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title=title,
        html="<html></html>",
    )
    assert len(params.title) == 512


def test_title_over_max_length_rejected():
    """Title exceeding max_length=512 must be rejected."""
    with pytest.raises(ValidationError) as exc_info:
        StreamArtifactParams(
            request_id="req-1",
            artifact_id=VALID_UUID,
            title="A" * 513,
            html="<html></html>",
        )
    errors = exc_info.value.errors()
    title_errors = [e for e in errors if "title" in str(e.get("loc", ""))]
    assert title_errors, f"Expected title length error, got: {errors}"


def test_whitespace_only_title_accepted_by_pydantic():
    """Pydantic min_length=1 accepts a single space.
    Swift is responsible for the additional whitespace-only rejection."""
    # Pydantic counts characters, not stripped characters.
    # A single space passes min_length=1.
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title=" ",
        html="<html></html>",
    )
    assert params.title == " "


# ---------------------------------------------------------------------------
# Missing required fields
# ---------------------------------------------------------------------------

def test_missing_request_id_raises():
    with pytest.raises(ValidationError):
        StreamArtifactParams(
            artifact_id=VALID_UUID,
            title="Test",
            html="<html></html>",
        )  # type: ignore[call-arg]


def test_missing_artifact_id_raises():
    with pytest.raises(ValidationError):
        StreamArtifactParams(
            request_id="req-1",
            title="Test",
            html="<html></html>",
        )  # type: ignore[call-arg]


def test_missing_title_raises():
    with pytest.raises(ValidationError):
        StreamArtifactParams(
            request_id="req-1",
            artifact_id=VALID_UUID,
            html="<html></html>",
        )  # type: ignore[call-arg]


def test_missing_html_raises():
    with pytest.raises(ValidationError):
        StreamArtifactParams(
            request_id="req-1",
            artifact_id=VALID_UUID,
            title="Test",
        )  # type: ignore[call-arg]


# ---------------------------------------------------------------------------
# extra="ignore" (forward-compat from _BASE config)
# ---------------------------------------------------------------------------

def test_extra_fields_are_ignored():
    """_BASE config has extra='ignore': unknown fields must be silently dropped."""
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title="Test",
        html="<html></html>",
        unknown_future_field="some_value",  # type: ignore[call-arg]
    )
    assert not hasattr(params, "unknown_future_field")


# ---------------------------------------------------------------------------
# Large html string (size cap is enforced by Swift, not Pydantic)
# ---------------------------------------------------------------------------

def test_large_html_accepted_by_pydantic():
    """Pydantic does not enforce the 256 KB cap; that is Swift's responsibility.
    This test confirms Pydantic passes through large html without error."""
    large_html = "<html><body>" + "X" * 300_000 + "</body></html>"
    params = StreamArtifactParams(
        request_id="req-1",
        artifact_id=VALID_UUID,
        title="Large Artifact",
        html=large_html,
    )
    assert len(params.html) > 262_144  # > 256 KB


# ---------------------------------------------------------------------------
# UIShowArtifactParams: model-emitted tool params
# ---------------------------------------------------------------------------


def test_ui_show_artifact_minimal_valid():
    params = UIShowArtifactParams(
        title="KPI Dashboard",
        html="<!doctype html><html><body><h1>Hi</h1></body></html>",
    )
    assert params.title == "KPI Dashboard"
    assert params.icon is None
    assert "<h1>Hi</h1>" in params.html


def test_ui_show_artifact_with_icon():
    params = UIShowArtifactParams(
        title="Weather",
        html="<html></html>",
        icon="cloud.sun",
    )
    assert params.icon == "cloud.sun"


def test_ui_show_artifact_empty_title_rejected():
    with pytest.raises(ValidationError):
        UIShowArtifactParams(title="", html="<html></html>")


def test_ui_show_artifact_title_at_max_length_accepted():
    params = UIShowArtifactParams(title="A" * 80, html="<html></html>")
    assert len(params.title) == 80


def test_ui_show_artifact_title_over_max_length_rejected():
    with pytest.raises(ValidationError):
        UIShowArtifactParams(title="A" * 81, html="<html></html>")


def test_ui_show_artifact_html_at_exact_byte_cap_accepted():
    # 262144 bytes of ASCII == 262144 UTF-8 bytes
    html = "<html>" + "A" * (262_144 - len("<html></html>")) + "</html>"
    assert len(html.encode("utf-8")) == 262_144
    params = UIShowArtifactParams(title="Big", html=html)
    assert len(params.html.encode("utf-8")) == 262_144


def test_ui_show_artifact_html_over_byte_cap_rejected():
    html = "<html>" + "A" * 262_200 + "</html>"
    with pytest.raises(ValidationError) as exc_info:
        UIShowArtifactParams(title="Too big", html=html)
    assert "262144" in str(exc_info.value) or "bytes" in str(exc_info.value).lower()


def test_ui_show_artifact_html_multibyte_utf8_counted_in_bytes_not_chars():
    """A 4-byte emoji counts as 4 bytes against the 262144 cap, not 1 char."""
    # Each emoji is 4 UTF-8 bytes.  ~70_000 emojis = ~280_000 bytes > cap.
    html = "\U0001F600" * 70_000  # well under 262_144 chars, but over byte cap
    with pytest.raises(ValidationError):
        UIShowArtifactParams(title="emoji", html=html)


def test_ui_show_artifact_missing_required_html():
    with pytest.raises(ValidationError):
        UIShowArtifactParams(title="No HTML")  # type: ignore[call-arg]


def test_ui_show_artifact_missing_required_title():
    with pytest.raises(ValidationError):
        UIShowArtifactParams(html="<html></html>")  # type: ignore[call-arg]


def test_ui_show_artifact_extra_fields_ignored():
    """_BASE config has extra='ignore'; unknown fields silently dropped."""
    params = UIShowArtifactParams(
        title="t",
        html="<html></html>",
        unknown_field="ignored",  # type: ignore[call-arg]
    )
    assert not hasattr(params, "unknown_field")
