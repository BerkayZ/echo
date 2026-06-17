"""Pydantic v2 schemas for all JSON-RPC methods.

Covers methods Python exposes (Swift calls these) and typed representations
for methods Python calls into Swift.

Design notes:
- model_config = ConfigDict(extra="ignore") everywhere: forward-compatible with
  Swift adding optional fields later.
- Credential fields are never logged; callers must redact.
"""
from __future__ import annotations

from typing import Any, Literal, Optional

from typing import Annotated

from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator

_BASE = ConfigDict(extra="ignore")


# ---------------------------------------------------------------------------
# Wire-level primitives
# ---------------------------------------------------------------------------

class RPCError(BaseModel):
    """JSON-RPC error object, wire format."""
    model_config = _BASE
    code: int
    message: str
    data: Optional[Any] = None


class RPCCallError(Exception):
    """Raised by ``RPCServer.call()`` when the remote returns a JSON-RPC error.

    Carries the typed error code so callers can branch on Action Gate codes
    (-32000 blocked, -32001 cancelled, etc.) without string parsing.

    Attributes:
        code:    JSON-RPC error code (e.g. -32000).
        message: Human-readable error message from the remote.
        data:    Extra data from the remote error object (always a dict).
    """

    def __init__(self, code: int, message: str, data: Any = None) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        # Normalise to dict[str, Any] so callers don't receive raw Any.
        self.data: dict[str, Any] = dict(data) if isinstance(data, dict) else {}


class RPCRequest(BaseModel):
    """Incoming JSON-RPC request (has id)."""
    model_config = _BASE
    jsonrpc: Literal["2.0"] = "2.0"
    id: int | str
    method: str
    params: Optional[Any] = None


class RPCNotification(BaseModel):
    """Incoming JSON-RPC notification (no id)."""
    model_config = _BASE
    jsonrpc: Literal["2.0"] = "2.0"
    method: str
    params: Optional[Any] = None


class RPCResponse(BaseModel):
    """Outgoing JSON-RPC response."""
    model_config = _BASE
    jsonrpc: Literal["2.0"] = "2.0"
    id: int | str | None
    result: Optional[Any] = None
    error: Optional[RPCError] = None


# ---------------------------------------------------------------------------
# Methods Python exposes (Swift calls these)
# ---------------------------------------------------------------------------

class InitializeParams(BaseModel):
    model_config = _BASE
    workdir: str
    config: dict[str, Any] = {}
    capabilities: list[str] = []


class InitializeResult(BaseModel):
    model_config = _BASE
    version: str
    capabilities: list[str]
    soul_version: int


class ShutdownParams(BaseModel):
    model_config = _BASE
    reason: str = ""


class ShutdownResult(BaseModel):
    model_config = _BASE


class HandleUserMessageParams(BaseModel):
    model_config = _BASE
    text: str
    attachments: Optional[list[dict[str, Any]]] = None
    conversation_id: Optional[str] = None  # optional explicit conversation override


class HandleUserMessageResult(BaseModel):
    model_config = _BASE
    request_id: str


class InterruptParams(BaseModel):
    model_config = _BASE
    request_id: str


class InterruptResult(BaseModel):
    model_config = _BASE


class RunHeartbeatTickParams(BaseModel):
    model_config = _BASE
    timestamp: str  # ISO-8601


class RunHeartbeatTickResult(BaseModel):
    """Result of a full heartbeat tick (returned after the tick completes).

    tasks_run:        Number of task bullets executed this tick.
    notifications:    List of notification dicts that were posted (or attempted).
    would_have_count: Total number of background-blocked tool calls across all tasks.
    """

    model_config = _BASE
    tasks_run: int = 0
    notifications: list[Any] = Field(default_factory=list)
    would_have_count: int = 0


class ReloadHeartbeatParams(BaseModel):
    """Reload heartbeat.md from disk (Swift FSEvents or Settings change).

    Swift calls this when heartbeat.md is edited externally. Python re-parses,
    applies last-known-good fallback on failure, and returns the effective config
    so Swift can re-arm the timer.
    """

    model_config = _BASE


class ReloadHeartbeatResult(BaseModel):
    """Effective heartbeat config after reload.

    enabled:          Whether heartbeat is currently enabled.
    interval_minutes: Current interval (clamped [5,1440]).
    ok:               False if parse failed (kept last-known-good).
    """

    model_config = _BASE
    enabled: bool
    interval_minutes: int
    ok: bool


class IngestEventParams(BaseModel):
    model_config = _BASE
    type: str
    payload: dict[str, Any] = {}


class IngestEventResult(BaseModel):
    model_config = _BASE


class ReloadSoulParams(BaseModel):
    model_config = _BASE


class ReloadSoulResult(BaseModel):
    model_config = _BASE
    soul_version: int


class RollbackSoulParams(BaseModel):
    """Restore a historical soul version.

    Non-destructive: restoring v<N> creates a new version forward. Validates the
    target (historical) version, not the current one, so rollback works even when
    the live soul.md is corrupt. Immutability check is skipped (user-initiated;
    the user is the trust root and may change Operating Principles).
    """

    model_config = _BASE
    version: int  # the soul.history/v<version>.md to restore


class RollbackSoulResult(BaseModel):
    model_config = _BASE
    soul_version: int  # the NEW version number after the non-destructive restore
    ok: bool


class GetSoulVersionParams(BaseModel):
    """Fetch the raw text of a historical soul version for diff preview."""

    model_config = _BASE
    version: int  # the soul.history/v<version>.md to read


class GetSoulVersionResult(BaseModel):
    """Raw soul.md text for a historical version.

    content: Full raw text of soul.history/v<version>.md.
    version: The requested version number (echoed back for client correlation).
    """

    model_config = _BASE
    content: str
    version: int


class ListSoulVersionsParams(BaseModel):
    """List all available soul history versions (for the rollback UI)."""

    model_config = _BASE


class SoulVersionEntry(BaseModel):
    """One entry in the list_soul_versions result."""

    model_config = _BASE
    version: int
    timestamp: str          # ISO-8601 last_edited from frontmatter, or "" if unparseable
    last_editor: str        # "user" | "agent" | "" if unparseable
    summary: Optional[str] = None  # reserved for future use


class ListSoulVersionsResult(BaseModel):
    """Newest-first list of all soul.history/v*.md entries (for the rollback UI)."""

    model_config = _BASE
    versions: list[SoulVersionEntry]


class ClearSoulHistoryParams(BaseModel):
    """Delete all soul.history/v*.md files."""

    model_config = _BASE


class ClearSoulHistoryResult(BaseModel):
    model_config = _BASE
    deleted: int   # number of history files removed
    ok: bool


class GetStatusParams(BaseModel):
    model_config = _BASE


class GetStatusResult(BaseModel):
    model_config = _BASE
    state: str
    pending_tasks: int
    last_error: Optional[str] = None
    bedrock_configured: bool = False


class SetCredentialsParams(BaseModel):
    """NEVER log fields of this model.

    ``__repr__`` and ``__str__`` are overridden to prevent credential values
    from appearing in logs, tracebacks, or debugger output.  Pydantic's own
    repr is suppressed via ``repr=False`` on every field.
    """

    model_config = ConfigDict(extra="ignore")

    # repr=False prevents pydantic from including the value in model_repr()
    bedrock: dict[str, Any] = Field(default_factory=dict, repr=False)

    def __repr__(self) -> str:  # noqa: D105
        return "SetCredentialsParams(<redacted>)"

    def __str__(self) -> str:  # noqa: D105
        return "SetCredentialsParams(<redacted>)"


class SetCredentialsResult(BaseModel):
    model_config = _BASE
    ok: bool


class PingParams(BaseModel):
    """Trivial ping for connectivity tests."""
    model_config = _BASE


class PingResult(BaseModel):
    model_config = _BASE
    pong: bool = True


# ---------------------------------------------------------------------------
# Notification params Python sends to Swift
# ---------------------------------------------------------------------------

class StreamTokenParams(BaseModel):
    model_config = _BASE
    request_id: str
    delta: str


class StreamToolCallParams(BaseModel):
    model_config = _BASE
    request_id: str
    tool: str
    args: dict[str, Any]


class StreamToolResultParams(BaseModel):
    model_config = _BASE
    request_id: str
    tool: str
    result_summary: str


class StreamThinkingParams(BaseModel):
    model_config = _BASE
    request_id: str
    text: str


class StreamDoneParams(BaseModel):
    model_config = _BASE
    request_id: str
    final_text: str


class LogParams(BaseModel):
    model_config = _BASE
    level: str
    message: str
    context: dict[str, Any] = {}


class SoulChangedParams(BaseModel):
    model_config = _BASE
    version: int
    summary: str


class SoulAuditParams(BaseModel):
    """Payload for the ``soul.audit`` notification sent to Swift on every soul
    mutation attempt.

    Swift writes the actual events.db row on receiving this notification.
    Section + reason only: never the full content.

    Fields:
        tool:           "soul.edit" or "soul.rollback".
        section:        Which soul section was targeted (may be empty for rollback).
        operation:      The edit operation (append_item / replace_section / etc.).
        outcome:        "success" or "blocked".
        reason:         Short rationale or block reason (no full content).
        old_version:    soul.md version before the operation.
        new_version:    soul.md version after the operation (same as old on blocked).
        user_confirmed: True if a ui.confirm dialog was shown and accepted.
        turn_id:        Request/turn id for correlating events.db rows to turns.
                        Empty string when not inside a turn (e.g. rollback from
                        the Settings UI).
    """

    model_config = _BASE
    tool: Literal["soul.edit", "soul.rollback"]
    section: str = ""
    operation: str = ""
    outcome: Literal["success", "blocked"]
    reason: str = ""
    old_version: int
    new_version: int
    user_confirmed: bool = False
    turn_id: str = ""  # correlates events.db rows to turns


class UIShowArtifactParams(BaseModel):
    """Parameters for the ``ui.show_artifact`` tool.

    The model calls this tool to render an interactive HTML/CSS/JS artifact
    in the chat. The brain's tool dispatcher (agent/loop.py) validates these
    params, generates a UUIDv4 ``artifact_id``, emits a ``stream.artifact``
    notification, and returns ``{ok: true, artifact_id: "<uuid>"}`` to the
    model as the tool result.

    Notes:
        - No ``request_id`` / ``mime`` / ``schema_version`` field: these are
          set by the brain at notification time, not by the model.
        - ``html`` size cap is 262144 bytes UTF-8 (256 KB); enforced here so
          oversize payloads never reach Swift over the wire.
        - ``icon`` is optional; defaults to ``"doc.richtext"`` when absent.

    Fields:
        title: Human-readable title; 1..80 characters (header label).
        html:  Full HTML document or fragment; 262144 raw UTF-8 bytes max.
        icon:  Optional SF Symbol name (e.g. "chart.bar", "cloud.sun").
    """

    model_config = _BASE

    title: str = Field(..., min_length=1, max_length=80)
    html: str = Field(..., min_length=1)
    icon: Optional[str] = Field(default=None, max_length=80)

    @model_validator(mode="after")
    def _validate_html_byte_size(self) -> "UIShowArtifactParams":
        encoded = self.html.encode("utf-8")
        if len(encoded) > 262_144:
            raise ValueError(
                f"html must be ≤ 262144 UTF-8 bytes; got {len(encoded)}"
            )
        return self


class StreamArtifactParams(BaseModel):
    """Payload for the ``stream.artifact`` notification.

    Emitted by the Python brain when the agent generates a renderable artifact.
    Swift renders the HTML payload in a sandboxed WKWebView.

    Fields:
        request_id:     Correlates to the active handle_user_message request_id.
                        An artifact with an unknown request_id is logged and dropped.
        artifact_id:    Server-generated UUIDv4 string. Future revisions of the
                        same logical artifact re-send with the same artifact_id;
                        Swift replaces the prior render in place.
        schema_version: Wire schema version. This spec defines version 1.
                        Swift must reject any other value with a system row.
        mime:           MIME type of the payload. Must be "text/html" in v1.
                        Any other value is rejected with a system row.
        title:          Human-readable title for the artifact card header.
                        Must be non-empty. Swift trims to 80 display characters.
        icon:           Optional SF Symbol name for the card header icon.
                        If None, Swift defaults to "doc.richtext".
        html:           Full HTML document. Hard limit: 262144 raw UTF-8 bytes.
                        Swift injects the CSP <meta> tag; the brain must not
                        include one.

    v1 scope: no inputs/outputs fields; interactivity is local to the WebView DOM.
    """

    model_config = _BASE
    request_id: str
    artifact_id: str                                    # UUIDv4; validated by Swift
    schema_version: int = 1
    mime: str = "text/html"
    # Non-empty title enforced at schema level on both sides.
    title: str = Field(min_length=1, max_length=512)
    icon: Optional[str] = None
    html: str


# ---------------------------------------------------------------------------
# Spend cap RPC schemas
# ---------------------------------------------------------------------------


class GetSpendStatusParams(BaseModel):
    """No parameters needed; returns current month status."""
    model_config = _BASE


class GetSpendStatusResult(BaseModel):
    """Month-to-date Bedrock spend status (read by the Swift UI).

    Fields:
        month_to_date_usd: Month-to-date spend in USD.
        monthly_cap_usd:   Configured monthly cap in USD.
        percent_used:      Percentage of cap consumed (0 to 110+).
        hard_stop_active:  True when month_to_date_usd >= 110% of monthly_cap_usd.
        cycle_start:       ISO date of first day of current month (YYYY-MM-01).
        month_yyyymm:      Current month in YYYYMM format (debug/future use).
        request_count:     Number of Bedrock requests this month (debug/future use).
    """
    model_config = _BASE
    month_to_date_usd: float
    monthly_cap_usd: float
    percent_used: float
    hard_stop_active: bool
    cycle_start: str          # ISO date: YYYY-MM-01
    # Swift Codable ignores unknown keys (extra="ignore"); these are for Python debugging.
    month_yyyymm: str
    request_count: int


class SetSpendCapParams(BaseModel):
    """Update the monthly spend cap (from the Settings UI)."""
    model_config = _BASE
    monthly_cap_usd: float = Field(ge=0.0)


class SetSpendCapResult(BaseModel):
    model_config = _BASE
    ok: bool
    cap_usd: float


class ResetSpendCounterParams(BaseModel):
    """Delete current month's spend row (admin/test reset)."""
    model_config = _BASE


class ResetSpendCounterResult(BaseModel):
    model_config = _BASE
    ok: bool
    month_to_date_usd: float = 0.0


# ---------------------------------------------------------------------------
# Crash reporting consent RPC schemas
# ---------------------------------------------------------------------------


class SetCrashReportingConsentParams(BaseModel):
    """Set crash-reporting opt-in flags.

    Fields:
        swift_enabled:  Swift-side Sentry consent (handled by Swift).
        python_enabled: Python-side Sentry consent (handled here).

    Both flags default to False (opt-out by default).
    """
    model_config = _BASE
    swift_enabled: bool = False
    python_enabled: bool = False


# ---------------------------------------------------------------------------
# Runtime settings RPC schemas
# ---------------------------------------------------------------------------


class SetLogLevelParams(BaseModel):
    """Set the Python root logger level at runtime."""
    model_config = _BASE
    level: Literal["debug", "info", "warning", "error"]


class SetLogLevelResult(BaseModel):
    model_config = _BASE
    ok: bool


class SetModelConfigParams(BaseModel):
    """Override BedrockClient model IDs at runtime (Settings > Models pane)."""
    model_config = _BASE
    main_model_id: Optional[str] = None
    reflection_model_id: Optional[str] = None
    embedding_model_id: Optional[str] = None
    region: Optional[str] = None


class SetModelConfigResult(BaseModel):
    model_config = _BASE
    ok: bool
    applied: list[str]   # field names that were actually changed


class VerifyModelAvailabilityParams(BaseModel):
    """Check whether a Bedrock model ID is accessible in the current region."""
    model_config = _BASE
    model_id: str


class VerifyModelAvailabilityResult(BaseModel):
    model_config = _BASE
    available: bool
    error: Optional[str] = None


class SetCrashReportingConsentResult(BaseModel):
    model_config = _BASE
    ok: bool


# ---------------------------------------------------------------------------
# ui.ask_user RPC schemas
# ---------------------------------------------------------------------------


class UIAskUserParams(BaseModel):
    """Parameters for the ``ui.ask_user`` RPC.

    Called by the Python brain to display a user-input panel in the Swift UI.
    The brain's agent loop suspends with the turn-budget clock paused until the
    user responds.

    Fields:
        prompt:      The question to display to the user; plain text; max 2000 chars.
        kind:        Input modality:
                       "text"       - single-line free-text field.
                       "multiline"  - multi-line text area.
                       "choice"     - mutually exclusive radio/button group.
        choices:     Required when kind == "choice"; 2..6 entries, each <= 120
                     characters, no duplicates. Must be None for other kinds.
        placeholder: Optional hint text for text/multiline kinds; <= 120 characters.
                     Must be None for choice kind.
        default:     Optional pre-filled value.
                       text / multiline: any string <= 2000 chars.
                       choice: must be one of the entries in ``choices``.
                     Omit for no pre-fill.

    Validation (model_validator):
        - kind == "choice": choices is non-None, 2..6 items, no duplicates.
        - kind != "choice": choices MUST be None.
        - default for choice kind MUST appear in choices.
    """

    model_config = _BASE

    prompt: str = Field(..., max_length=2000)
    kind: Literal["text", "multiline", "choice"]
    choices: Optional[list[str]] = None
    placeholder: Optional[str] = Field(default=None, max_length=120)
    default: Optional[str] = None

    @model_validator(mode="after")
    def _validate_kind_choices_coupling(self) -> "UIAskUserParams":
        """Enforce kind/choices coupling rules."""
        if self.kind == "choice":
            if self.choices is None:
                raise ValueError(
                    "choices is required when kind == 'choice'"
                )
            if len(self.choices) < 2 or len(self.choices) > 6:
                raise ValueError(
                    f"choices must have 2..6 entries; got {len(self.choices)}"
                )
            for entry in self.choices:
                if len(entry) > 120:
                    raise ValueError(
                        f"each choice must be ≤ 120 chars; "
                        f"entry {entry!r} has {len(entry)}"
                    )
            if len(self.choices) != len(set(self.choices)):
                raise ValueError("choices must not contain duplicates")
            if self.default is not None and self.default not in self.choices:
                raise ValueError(
                    f"default {self.default!r} must be one of the choices"
                )
        else:
            # kind in ("text", "multiline")
            if self.choices is not None:
                raise ValueError(
                    f"choices must be None when kind == {self.kind!r}"
                )
            if self.default is not None and len(self.default) > 2000:
                raise ValueError(
                    f"default must be ≤ 2000 chars; got {len(self.default)}"
                )
        return self


class UIAskUserResult(BaseModel):
    """Result returned from the ``ui.ask_user`` RPC.

    Fields:
        value:     The user's answer.
                     "choice" kind: the chosen string from ``choices``.
                     "text" / "multiline" kind: the typed string.
        cancelled: Reserved for future revisions; always False in v1.
                   Cancel/timeout is not supported in v1.
    """

    model_config = _BASE

    value: str
    cancelled: bool = False


# ---------------------------------------------------------------------------
# Conversation persistence RPCs
# ---------------------------------------------------------------------------


class NewConversationParams(BaseModel):
    """Create a new conversation (hard reset, equivalent to /new command)."""
    model_config = _BASE


class NewConversationResult(BaseModel):
    model_config = _BASE
    conversation_id: str


class ListConversationsParams(BaseModel):
    """Paginated list of conversations ordered by last_active_at DESC."""
    model_config = _BASE
    limit: int = Field(default=20, ge=1, le=200)
    offset: int = Field(default=0, ge=0)


class ConversationSummary(BaseModel):
    """One row in list_conversations result.

    title is derived as follows:
    - summary (non-null, non-empty): first 60 chars.
    - else first user-message truncated to 60 chars.
    - else "New conversation".
    """
    model_config = _BASE
    id: str
    started_at: str       # ISO-8601 UTC
    last_active_at: str   # ISO-8601 UTC
    title: str


class ListConversationsResult(BaseModel):
    model_config = _BASE
    conversations: list[ConversationSummary]


class LoadConversationParams(BaseModel):
    """Load all turns for a specific conversation.

    Side effect: sets the active conversation to conversation_id so subsequent
    handle_user_message calls continue in this thread.
    """
    model_config = _BASE
    conversation_id: str


class TurnSummary(BaseModel):
    """One turn row returned by load_conversation."""
    model_config = _BASE
    id: str
    role: str            # "user" | "assistant" | "tool"
    content: str
    ts: str              # ISO-8601 UTC
    metadata: Optional[dict[str, Any]] = None


class LoadConversationResult(BaseModel):
    """All turns for a conversation (capped at 500 most-recent).

    truncated: True when the conversation has more than 500 turns and only the
    most-recent 500 are returned.
    """
    model_config = _BASE
    turns: list[TurnSummary]
    truncated: bool = False


# ---------------------------------------------------------------------------
# Workdir semantic index RPC schemas
# ---------------------------------------------------------------------------

# RPC input caps: defend against OOM and path-escape attacks.
# 50k paths max (a large reindex but not OOM-inducing)
_MAX_PATHS_PER_BATCH: int = 50_000
# 4096-char path (POSIX PATH_MAX is 4096 on most systems)
_MAX_PATH_LENGTH: int = 4096
# 128-char batch_id (UUID4 is 36 chars; leave generous headroom)
_MAX_BATCH_ID_LENGTH: int = 128


class SyncWorkdirBatchParams(BaseModel):
    """Params for sync_workdir_batch RPC.

    paths: List of absolute path strings to sync, or null/absent for a full
           reindex of the entire workdir.
    force: If true, bypass the spend-cap pre-flight check (caller has user
           confirmation).  Default false.

    paths list capped at 50k entries; each path capped at 4096 chars.
    Null bytes in paths are rejected (defence against C-string injection).
    """
    model_config = _BASE
    paths: Optional[
        list[Annotated[str, Field(min_length=1, max_length=_MAX_PATH_LENGTH)]]
    ] = Field(default=None, max_length=_MAX_PATHS_PER_BATCH)
    force: bool = False

    @field_validator("paths")
    @classmethod
    def reject_null_bytes(cls, v: Optional[list[str]]) -> Optional[list[str]]:
        """Reject any path containing a null byte."""
        if v is None:
            return v
        for p in v:
            if "\x00" in p:
                raise ValueError(f"path contains null byte: {p!r}")
        return v


class SyncWorkdirBatchResult(BaseModel):
    """Result of sync_workdir_batch.

    indexed:          Number of files successfully indexed.
    skipped:          Number of files skipped (content sha256 unchanged).
    failed:           Absolute paths that failed during indexing.
    embed_calls_used: Number of Titan embed API calls consumed by this batch.
    """
    model_config = _BASE
    indexed: int
    skipped: int
    failed: list[str]
    embed_calls_used: int


class DismissWorkdirBatchParams(BaseModel):
    """Params for dismiss_workdir_batch - Swift acknowledges a dropped batch.

    batch_id capped at 128 chars (UUID4 is 36; leave headroom).
    """
    model_config = _BASE
    batch_id: Annotated[str, Field(max_length=_MAX_BATCH_ID_LENGTH)]


class DismissWorkdirBatchResult(BaseModel):
    model_config = _BASE
    ok: bool = True


class GetWorkdirStatusParams(BaseModel):
    """No params needed - returns current workdir index status."""
    model_config = _BASE


class GetWorkdirStatusResult(BaseModel):
    """Current workdir index statistics.

    indexed_files:           Total number of indexed file records.
    total_size_mb:           Sum of indexed file sizes in megabytes.
    last_sync_at:            ISO-8601 timestamp of the most recent sync, or empty.
    workdir_index_available: True when WorkdirIndexer is fully initialised.
    """
    model_config = _BASE
    indexed_files: int
    total_size_mb: float
    last_sync_at: str
    workdir_index_available: bool


class SetWorkdirSyncPolicyParams(BaseModel):
    """Params for set_workdir_sync_policy - update per-file size cap.

    file_size_cap_mb must be between 0.1 MB and 100 MB.
    """
    model_config = _BASE
    file_size_cap_mb: float = Field(ge=0.1, le=100.0)


class SetWorkdirSyncPolicyResult(BaseModel):
    model_config = _BASE
    ok: bool = True


# ---------------------------------------------------------------------------
# reload_workdir_ignore RPC schemas
# ---------------------------------------------------------------------------


class ReloadWorkdirIgnoreParams(BaseModel):
    """No params - reloads from disk using the workdir already known to indexer."""
    model_config = _BASE


class ReloadWorkdirIgnoreResult(BaseModel):
    """Result of reload_workdir_ignore.

    purged_count: Number of indexed files that are now ignored and were deleted.
    purged_paths: Absolute paths of the purged files.
    """
    model_config = _BASE
    purged_count: int
    purged_paths: list[str]


# ---------------------------------------------------------------------------
# create_default_echoignore RPC schemas
# ---------------------------------------------------------------------------


class CreateDefaultEchoignoreParams(BaseModel):
    """No params - uses workdir already known to indexer."""
    model_config = _BASE


class CreateDefaultEchoignoreResult(BaseModel):
    """Result of create_default_echoignore.

    ok:     True if the file was written, False if it already existed.
    reason: Human-readable explanation when ok=False.
    """
    model_config = _BASE
    ok: bool
    reason: str = ""


# ---------------------------------------------------------------------------
# Error code constants
# ---------------------------------------------------------------------------

WORKDIR_OVER_CAP = -32004       # sync batch exceeded spend cap
WORKDIR_OUT_OF_SCOPE = -32005   # path outside workdir root; defense-in-depth

PARSE_ERROR = -32700
INVALID_REQUEST = -32600
METHOD_NOT_FOUND = -32601
INVALID_PARAMS = -32602
INTERNAL_ERROR = -32603
TOOL_PERMISSION_DENIED = -32000
USER_CANCELLED = -32001
TIMEOUT = -32002
BRAIN_UNHEALTHY = -32003
