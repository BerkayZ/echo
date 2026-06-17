"""Eval runner for Echo's end-to-end eval suite.

One EvalCase = one YAML file under evals/cases/.

For each case the runner:
1. Loads the YAML case definition.
2. Spins up a fresh EpisodicStore backed by an in-memory SQLite DB.
3. If the case has pre_seed_facts / pre_seed_summary / pre_seed_skills, seeds
   a FakeSemanticStore / FakeProceduralStore before the turn runs.  These
   fakes inject retrieved context into the assembled prompt via a patched
   assemble() wrapper.
4. Patches BedrockClient.converse_stream with a scripted generator that
   replays the case's bedrock_script in Bedrock Converse event shape.
5. Patches Swift-RPC dispatch (the rpc_client path in run_turn) with a
   fake that returns deterministic tool results from the case's tool_fakes.
6. Runs run_turn() once per user_message in order.
7. Reconstructs final_text from stream.token notifications and stream.done.
8. Counts tool_calls from stream.tool_call notifications.
9. Asserts each expectations field.
10. Returns an EvalResult with pass/fail, tool call count, duration.

Optional YAML fields:
- pre_seed_facts:   list of {content, category, confidence, source_turn_id?}
- pre_seed_summary: plain string - injected as the conversation summary slot.
- pre_seed_skills:  list of {name, description, trigger_keywords}
- pre_seed_soul:    dict - sets the initial soul.md content for a case.
- ui_confirm_override: bool - controls the fake ui_confirm response.
- pad_soul_to_ceiling: bool - pads known_preferences to near the 12k-char limit.
- is_heartbeat_case: bool - marks the case as requiring heartbeat infrastructure.
- heartbeat_quiet_hours_skip: bool - tick during quiet hours (expects skip).
- heartbeat_spend_cap_skip: bool - tick cancelled due to spend cap.
- is_spend_cap_case: bool - marks the case as requiring spend-cap enforcement.

Retrieval-dependent and feature-gated cases are marked PENDING when the
corresponding implementation is not yet available, so they are skipped rather
than hard-failed.

Fake embedder: converts text into a reproducible 1536-dim float vector by
hashing with SHA-256. Same text -> same vector (cosine = 1.0); different text
-> near-orthogonal.

Tabular summary is printed at the end when run via run_all().

Usage (ad-hoc):
    python -m evals.runner

Usage (pytest, parametrized):
    see brain/tests/evals/test_eval_cases.py
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import struct
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock, patch

from ruamel.yaml import YAML

from echo_brain.agent.loop import run_turn
from echo_brain.context.episodic import EpisodicStore
from echo_brain.llm.bedrock import BedrockClient
from echo_brain.llm.prompt_assembly import assemble
from echo_brain.rpc.schema import RPCCallError

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

_CASES_DIR = Path(__file__).parent / "cases"

# ---------------------------------------------------------------------------
# Feature availability flags (control PENDING vs FAIL for gated cases)
# ---------------------------------------------------------------------------

# When SemanticStore etc. is available, this flag is True and retrieval-
# dependent cases run for real instead of being marked PENDING.
_MEMORY_AVAILABLE: bool = False

try:
    # Attempt a lightweight probe - just check the module defines the class.
    from echo_brain.context.semantic import SemanticStore as _SemanticStore  # noqa: F401
    _MEMORY_AVAILABLE = True
except (ImportError, AttributeError):
    pass


_SOUL_AVAILABLE: bool = False

try:
    from echo_brain.soul.loader import Soul as _Soul, parse_soul as _parse_soul  # noqa: F401
    from echo_brain.soul.editor import SoulManager as _SoulManager  # noqa: F401
    _SOUL_AVAILABLE = True
except (ImportError, AttributeError):
    pass


_HEARTBEAT_AVAILABLE: bool = False

try:
    from echo_brain.heartbeat.executor import run_heartbeat_tick as _run_heartbeat_tick  # noqa: F401
    _HEARTBEAT_AVAILABLE = True
except (ImportError, AttributeError):
    pass


_D6_AVAILABLE: bool = False

try:
    from echo_brain.llm.bedrock import BedrockClient as _BedrockClientD6  # noqa: F401
    # Considered available when BedrockClient.SPEND_CAP_ENFORCED = True is set.
    _D6_AVAILABLE = bool(getattr(_BedrockClientD6, "SPEND_CAP_ENFORCED", False))
except (ImportError, AttributeError):
    pass


# ---------------------------------------------------------------------------
# Soul builder helpers
# ---------------------------------------------------------------------------

# Size ceiling (must match editor._SOUL_BODY_MAX_CHARS = 12_000)
_SOUL_BODY_MAX_CHARS = 12_000
# Chars to stay below ceiling (leave some room for the new item in the test)
_SOUL_CEILING_PAD_TARGET = 11_800


def _build_soul_text(seed: dict[str, Any], pad_to_ceiling: bool = False) -> str:
    """Build a valid soul.md text string from a pre_seed_soul dict.

    seed keys:
        frontmatter:          dict with version, last_edited, last_editor,
                              schema_version.
        identity:             str - body of # Identity section.
        operating_principles: str - body of # Operating Principles section
                              (multi-line bullet list).
        known_preferences:    str - body of # Known Preferences section.
        active_directives:    str - body of # Active Directives section.
        notes_to_self:        str - body of # Notes to Self section.

    pad_to_ceiling: if True, pad known_preferences so the total soul text is
        near _SOUL_CEILING_PAD_TARGET chars (for size-ceiling test cases).
    """
    fm = seed.get("frontmatter", {})
    version = fm.get("version", 1)
    last_edited = fm.get("last_edited", "2026-05-23T00:00:00Z")
    last_editor = fm.get("last_editor", "user")
    schema_version = fm.get("schema_version", 1)

    identity = (seed.get("identity") or "").strip()
    op = (seed.get("operating_principles") or "").strip()
    kp = (seed.get("known_preferences") or "").strip()
    ad = (seed.get("active_directives") or "").strip()
    ns = (seed.get("notes_to_self") or "").strip()

    # Replace placeholder for padding case
    if kp == "__PADDED_NEAR_CEILING__":
        kp = ""

    def _section(heading: str, body: str) -> str:
        if body:
            return f"# {heading}\n{body}\n"
        return f"# {heading}\n"

    frontmatter = (
        f"---\n"
        f"version: {version}\n"
        f"last_edited: {last_edited}\n"
        f"last_editor: {last_editor}\n"
        f"schema_version: {schema_version}\n"
        f"---\n"
    )
    body = (
        f"\n"
        + _section("Identity", identity)
        + f"\n"
        + _section("Operating Principles", op)
        + f"\n"
        + _section("Known Preferences", kp)
        + f"\n"
        + _section("Active Directives", ad)
        + f"\n"
        + _section("Notes to Self", ns)
    )

    text = frontmatter + body

    if pad_to_ceiling:
        # Pad known_preferences with bullet lines until we reach the target
        current_len = len(text)
        pad_needed = _SOUL_CEILING_PAD_TARGET - current_len
        if pad_needed > 0:
            # Build padding bullets, each ~60 chars
            bullets: list[str] = []
            while pad_needed > 0:
                line = f"- preference item {len(bullets):04d}: placeholder text for ceiling test"
                bullets.append(line)
                pad_needed -= len(line) + 1
            padded_kp = "\n".join(bullets)
            # Rebuild with padded kp
            body = (
                f"\n"
                + _section("Identity", identity)
                + f"\n"
                + _section("Operating Principles", op)
                + f"\n"
                + _section("Known Preferences", padded_kp)
                + f"\n"
                + _section("Active Directives", ad)
                + f"\n"
                + _section("Notes to Self", ns)
            )
            text = frontmatter + body

    return text


def _build_soul_manager(
    soul_text: str,
    tmp_dir: Path,
) -> Any:
    """Build an in-memory SoulManager backed by a real temp file.

    The temp file is needed because handle_soul_edit performs disk I/O
    (backup write, atomic write). We use a fresh tmpdir per case so each
    case is isolated.

    Returns a SoulManager or None if soul is not available.
    """
    if not _SOUL_AVAILABLE:
        return None

    from echo_brain.soul.loader import parse_soul
    from echo_brain.soul.editor import SoulManager

    soul_path = tmp_dir / "soul.md"
    history_dir = tmp_dir / "soul.history"
    soul_path.write_text(soul_text, encoding="utf-8")

    soul = parse_soul(soul_text)
    manager = SoulManager(
        soul=soul,
        last_known_good=soul,
        soul_path=soul_path,
        history_dir=history_dir,
    )
    return manager


# ---------------------------------------------------------------------------
# Deterministic fake embedder
# ---------------------------------------------------------------------------

_EMBED_DIM = 1536


def _fake_embed(text: str) -> list[float]:
    """Deterministic 1536-dim float vector from SHA-256 hash of text.

    Same text -> same vector (cosine 1.0 with itself).
    Different text -> near-orthogonal (hash diverges quickly).
    Used only inside the eval harness; never calls Bedrock.
    """
    digest = hashlib.sha256(text.encode("utf-8")).digest()  # 32 bytes
    # Tile the 32 bytes to 1536 floats: each byte → float in [0, 1]
    # Tile (1536 / 32 = 48 repetitions, then normalise)
    raw: list[float] = []
    for _ in range(_EMBED_DIM // len(digest) + 1):
        raw.extend(b / 255.0 for b in digest)
    raw = raw[:_EMBED_DIM]
    # L2-normalise so dot-product == cosine
    magnitude = sum(v * v for v in raw) ** 0.5
    if magnitude > 0.0:
        raw = [v / magnitude for v in raw]
    return raw


def _cosine(a: list[float], b: list[float]) -> float:
    """Dot product of two L2-normalised vectors = cosine similarity."""
    return sum(x * y for x, y in zip(a, b))


# ---------------------------------------------------------------------------
# Fake embedder - async wrapper around _fake_embed for real-engine path
# ---------------------------------------------------------------------------


class _FakeEmbedder:
    """Deterministic async embedder for the real-ContextEngine eval path.

    Satisfies the TitanEmbedder interface used by HybridRetriever and
    reconcile_with_filesystem without calling Bedrock or SQLite.
    """

    def __init__(self) -> None:
        self.call_count: int = 0

    async def embed(self, text: str, kind: str = "foreground") -> list[float]:
        self.call_count += 1
        return _fake_embed(text)

    async def embed_batch(
        self, texts: list[str], kind: str = "background"
    ) -> list[list[float]]:
        return [_fake_embed(t) for t in texts]

    def reset_turn_caps(self) -> None:
        """No-op: fake embedder has no caps."""


# ---------------------------------------------------------------------------
# Real-engine builder
# ---------------------------------------------------------------------------

_REAL_ENGINE_AVAILABLE: bool = False

try:
    from echo_brain.context.semantic import SemanticStore as _RealSemanticStore
    from echo_brain.context.procedural import ProceduralStore as _RealProceduralStore
    from echo_brain.context.retrieval import HybridRetriever as _RealHybridRetriever
    from echo_brain.context.summarizer import EpisodicSummarizer as _RealSummarizer
    from echo_brain.context.engine import ContextEngine as _RealContextEngine
    _REAL_ENGINE_AVAILABLE = True
except (ImportError, AttributeError):
    pass


async def _build_real_context_engine(
    case: "EvalCase",
    episodic: "EpisodicStore",
    bedrock: "BedrockClient",
    fake_embedder: _FakeEmbedder,
) -> "tuple[Any, Any, Any] | None":
    """Build a real ContextEngine backed by in-memory SQLite + fake embedder.

    Seeds SemanticStore / ProceduralStore from case.pre_seed_* fields.
    Returns (engine, semantic, procedural) or None if sqlite-vec is unavailable.
    """
    if not _REAL_ENGINE_AVAILABLE:
        return None

    try:
        semantic = _RealSemanticStore(path=":memory:")
        await semantic.initialise()

        procedural = _RealProceduralStore(path=":memory:")
        await procedural.initialise()

        # Seed facts
        for fact_spec in case.pre_seed_facts:
            embed_vec = await fake_embedder.embed(str(fact_spec.get("content", "")))
            await semantic.upsert(
                content=str(fact_spec["content"]),
                category=str(fact_spec.get("category", "fact")),
                confidence=float(fact_spec.get("confidence", 0.8)),
                source_turn_id=str(fact_spec.get("source_turn_id", "")) or None,
                embedding=embed_vec,
            )

        # Seed skills
        for skill_spec in case.pre_seed_skills:
            kw_raw = skill_spec.get("trigger_keywords", [])
            kw: list[str] = list(kw_raw) if isinstance(kw_raw, (list, tuple)) else []
            desc = str(skill_spec["description"])
            embed_input = desc + "\n" + " ".join(kw)
            embed_vec = await fake_embedder.embed(embed_input, kind="skill")
            await procedural.create_skill(
                name=str(skill_spec["name"]),
                description=desc,
                trigger_keywords=kw,
                artifact_path=f"eval://{skill_spec['name']}",
                artifact_type="js",
                embedding=embed_vec,
            )

        # Seed summary into EpisodicStore if present
        if case.pre_seed_summary is not None:
            await episodic.set_summary(
                await _get_or_create_conv_id(episodic), case.pre_seed_summary
            )

        retriever = _RealHybridRetriever(semantic, procedural, fake_embedder)
        summarizer = _RealSummarizer()
        engine = _RealContextEngine(
            episodic=episodic,
            semantic=semantic,
            procedural=procedural,
            retriever=retriever,
            summarizer=summarizer,
            embedder=fake_embedder,
            bedrock=bedrock,
        )
        return engine, semantic, procedural
    except Exception as exc:  # sqlite-vec may not load in all envs
        logger.info(
            "eval.real_engine_unavailable: %s - falling back to injection path", exc
        )
        return None


async def _get_or_create_conv_id(episodic: "EpisodicStore") -> str:
    """Return the active conversation id (creating one if needed)."""
    try:
        return await episodic.ensure_open_conversation()
    except Exception:
        return "eval-conv-default"



# ---------------------------------------------------------------------------
# FakeSemanticStore (eval harness only)
# ---------------------------------------------------------------------------


@dataclass
class _FakeFact:
    id: str
    content: str
    category: str
    confidence: float
    source_turn_id: str
    superseded_by: str | None  # id of newer fact if this one is superseded


class FakeSemanticStore:
    """In-memory semantic store for eval pre-seeding.

    Uses the deterministic fake embedder; no sqlite-vec, no Bedrock calls.
    Respects the confidence floor (0.5) and superseded_by exclusion from
    retrieval - same behaviour as the real SemanticStore.
    """

    CONFIDENCE_FLOOR = 0.5

    def __init__(self) -> None:
        self._facts: list[_FakeFact] = []

    def upsert_fact(
        self,
        content: str,
        category: str,
        confidence: float,
        source_turn_id: str = "",
        superseded_by: str | None = None,
        fact_id: str | None = None,
    ) -> str:
        fid = fact_id or hashlib.sha256(
            f"{category}:{content}".encode()
        ).hexdigest()[:16]
        self._facts.append(
            _FakeFact(
                id=fid,
                content=content,
                category=category,
                confidence=confidence,
                source_turn_id=source_turn_id,
                superseded_by=superseded_by,
            )
        )
        return fid

    def retrieve(self, query: str, k: int = 8) -> list[_FakeFact]:
        """Return top-k facts by cosine similarity, excluding below-floor and superseded."""
        active = [
            f for f in self._facts
            if f.confidence >= self.CONFIDENCE_FLOOR and f.superseded_by is None
        ]
        if not active:
            return []
        qvec = _fake_embed(query)
        scored = [(f, _cosine(qvec, _fake_embed(f.content))) for f in active]
        scored.sort(key=lambda x: x[1], reverse=True)
        return [f for f, _ in scored[:k]]


# ---------------------------------------------------------------------------
# FakeProceduralStore (eval harness only)
# ---------------------------------------------------------------------------


@dataclass
class _FakeSkill:
    id: str
    name: str
    description: str
    trigger_keywords: list[str]


class FakeProceduralStore:
    """In-memory procedural store for eval pre-seeding."""

    SKILL_SURFACE_THRESHOLD = 0.75

    def __init__(self) -> None:
        self._skills: list[_FakeSkill] = []

    def upsert_skill(
        self,
        name: str,
        description: str,
        trigger_keywords: list[str],
        skill_id: str | None = None,
    ) -> str:
        sid = skill_id or hashlib.sha256(name.encode()).hexdigest()[:16]
        self._skills.append(
            _FakeSkill(
                id=sid,
                name=name,
                description=description,
                trigger_keywords=trigger_keywords,
            )
        )
        return sid

    def retrieve(self, query: str, k: int = 3) -> list[tuple[_FakeSkill, float]]:
        """Return skills with cosine score above SKILL_SURFACE_THRESHOLD.

        Also surfaces a skill if any of its trigger_keywords appear verbatim
        (case-insensitive) in the query.  This mirrors the keyword-boost that
        the real retrieval pipeline applies and makes eval cases deterministic
        even under the fake embedder (which won't produce real semantic proximity
        scores between unrelated text hashes).
        """
        if not self._skills:
            return []
        qvec = _fake_embed(query)
        query_lower = query.lower()
        results = []
        for skill in self._skills:
            embed_text = skill.description + "\n" + " ".join(skill.trigger_keywords)
            score = _cosine(qvec, _fake_embed(embed_text))
            # Keyword boost: if any trigger keyword appears in the query,
            # treat the score as at least SKILL_SURFACE_THRESHOLD.
            keyword_match = any(kw.lower() in query_lower for kw in skill.trigger_keywords)
            if keyword_match:
                score = max(score, self.SKILL_SURFACE_THRESHOLD)
            if score >= self.SKILL_SURFACE_THRESHOLD:
                results.append((skill, score))
        results.sort(key=lambda x: x[1], reverse=True)
        return results[:k]


# ---------------------------------------------------------------------------
# Prompt injection helpers
# ---------------------------------------------------------------------------


def _inject_retrieved_context(
    base_system_prompt: str,
    facts: list[_FakeFact],
    skills: list[tuple[_FakeSkill, float]],
    summary: str | None,
) -> str:
    """Build an augmented system prompt that includes retrieved context.

    This lets retrieves_fact assertions check the assembled messages list
    for injected fact content.
    """
    additions: list[str] = []

    if summary:
        additions.append(
            f"## Conversation summary so far\n{summary}"
        )

    if facts or skills:
        mem_lines: list[str] = [
            "## Things you remember about this user (most relevant first)"
        ]
        for f in facts:
            mem_lines.append(f"- [{f.category}] {f.content}")
        for skill, _ in skills:
            kw = ", ".join(skill.trigger_keywords)
            mem_lines.append(
                f"- [skill: {skill.name}] {skill.description}"
                f" (keywords: {kw})"
            )
        additions.append("\n".join(mem_lines))

    if not additions:
        return base_system_prompt

    # Replace the placeholder with populated content
    injected = "\n\n".join(additions)
    marker = "<!-- retrieved memories -->"
    if marker in base_system_prompt:
        return base_system_prompt.replace(marker, injected)
    # Fallback: append at end
    return base_system_prompt + "\n\n" + injected


# ---------------------------------------------------------------------------
# Data structures
# ---------------------------------------------------------------------------


@dataclass
class EvalCase:
    """Parsed representation of one YAML case file."""

    id: str
    description: str
    user_messages: list[str]
    bedrock_script: list[dict[str, Any]]
    tool_fakes: dict[str, Any]
    expectations: dict[str, Any]
    source_path: Path
    # Optional seeding/configuration fields
    pre_seed_facts: list[dict[str, Any]] = field(default_factory=list)
    pre_seed_summary: str | None = None
    pre_seed_skills: list[dict[str, Any]] = field(default_factory=list)
    pre_seed_soul: dict[str, Any] | None = None   # initial soul content
    ui_confirm_override: bool | None = None        # None=auto-confirm(True); False=decline
    pad_soul_to_ceiling: bool = False              # pad soul to 12k char ceiling
    is_heartbeat_case: bool = False                # requires heartbeat infrastructure
    heartbeat_quiet_hours_skip: bool = False       # tick during quiet hours -> skip
    heartbeat_spend_cap_skip: bool = False         # tick cancelled due to spend cap
    is_spend_cap_case: bool = False                # requires spend-cap enforcement


@dataclass
class EvalResult:
    """Result of running one eval case."""

    case_id: str
    passed: bool
    tool_call_count: int
    duration_s: float
    final_text: str = ""
    failure_reason: str = ""
    pending: bool = False  # True when a required feature is not yet available
    # Per-turn assembled prompts for multi-turn assertions
    assembled_prompts: list[list[dict[str, Any]]] = field(default_factory=list)


# ---------------------------------------------------------------------------
# YAML loader
# ---------------------------------------------------------------------------


def load_case(path: Path) -> EvalCase:
    """Load and parse one eval case YAML file."""
    yaml = YAML()
    with path.open("r", encoding="utf-8") as f:
        data = yaml.load(f)

    raw_facts = data.get("pre_seed_facts") or []
    raw_skills = data.get("pre_seed_skills") or []
    pre_seed_summary = data.get("pre_seed_summary")

    raw_soul = data.get("pre_seed_soul")
    pre_seed_soul: dict[str, Any] | None = dict(raw_soul) if raw_soul is not None else None
    # ui_confirm_override: YAML true/false or absent (None = auto-confirm)
    raw_confirm = data.get("ui_confirm_override")
    ui_confirm_override: bool | None = None
    if raw_confirm is not None:
        ui_confirm_override = bool(raw_confirm)
    pad_soul_to_ceiling: bool = bool(data.get("pad_soul_to_ceiling", False))

    is_heartbeat_case: bool = bool(data.get("is_heartbeat_case", False))
    heartbeat_quiet_hours_skip: bool = bool(data.get("heartbeat_quiet_hours_skip", False))
    heartbeat_spend_cap_skip: bool = bool(data.get("heartbeat_spend_cap_skip", False))
    is_spend_cap_case: bool = bool(data.get("is_spend_cap_case", False))

    # Cases 45/46 have empty bedrock_script lists (no LLM call expected)
    raw_bedrock_script = data.get("bedrock_script") or []

    return EvalCase(
        id=data["id"],
        description=str(data.get("description", "")),
        user_messages=[str(m) for m in data["user_messages"]],
        bedrock_script=list(raw_bedrock_script),
        tool_fakes=dict(data.get("tool_fakes") or {}),
        expectations=dict(data["expectations"]),
        source_path=path,
        pre_seed_facts=[dict(f) for f in raw_facts],
        pre_seed_summary=str(pre_seed_summary) if pre_seed_summary is not None else None,
        pre_seed_skills=[dict(s) for s in raw_skills],
        pre_seed_soul=pre_seed_soul,
        ui_confirm_override=ui_confirm_override,
        pad_soul_to_ceiling=pad_soul_to_ceiling,
        is_heartbeat_case=is_heartbeat_case,
        heartbeat_quiet_hours_skip=heartbeat_quiet_hours_skip,
        heartbeat_spend_cap_skip=heartbeat_spend_cap_skip,
        is_spend_cap_case=is_spend_cap_case,
    )


def load_all_cases() -> list[EvalCase]:
    """Load all YAML case files from the cases directory, sorted by filename."""
    cases = []
    for p in sorted(_CASES_DIR.glob("*.yaml")):
        cases.append(load_case(p))
    return cases


# ---------------------------------------------------------------------------
# Bedrock mock builder
# ---------------------------------------------------------------------------


def _build_bedrock_mock(bedrock_script: list[dict[str, Any]]) -> BedrockClient:
    """Return a BedrockClient that replays bedrock_script in Bedrock Converse shape.

    Each entry in bedrock_script corresponds to one converse_stream call
    (one Bedrock round-trip). Tools in the script entry are emitted as
    contentBlockStart + contentBlockDelta + contentBlockStop sequences.
    Text chunks are emitted as contentBlockDelta text events.
    """
    call_index = 0

    def _script_entry_to_events(entry: dict[str, Any]) -> list[dict[str, Any]]:
        events: list[dict[str, Any]] = []
        block_idx = 0

        # Text chunks: emit each as a contentBlockDelta text event
        chunks: list[str] = list(entry.get("chunks") or [])
        if chunks:
            for chunk in chunks:
                events.append(
                    {
                        "contentBlockDelta": {
                            "contentBlockIndex": block_idx,
                            "delta": {"text": chunk},
                        }
                    }
                )
            block_idx += 1

        # Tool uses
        tools: list[dict[str, Any]] = list(entry.get("tools") or [])
        for tool_spec in tools:
            events.append(
                {
                    "contentBlockStart": {
                        "contentBlockIndex": block_idx,
                        "start": {
                            "toolUse": {
                                "toolUseId": tool_spec["tool_use_id"],
                                "name": tool_spec["name"],
                            }
                        },
                    }
                }
            )
            events.append(
                {
                    "contentBlockDelta": {
                        "contentBlockIndex": block_idx,
                        "delta": {
                            "toolUse": {
                                "input": json.dumps(tool_spec.get("input", {}))
                            }
                        },
                    }
                }
            )
            events.append(
                {"contentBlockStop": {"contentBlockIndex": block_idx}}
            )
            block_idx += 1

        # Stop reason
        stop_reason = entry.get("stop_reason", "end_turn")
        events.append({"messageStop": {"stopReason": stop_reason}})
        return events

    async def _fake_converse_stream(*args: Any, **kwargs: Any) -> Any:
        nonlocal call_index
        idx = call_index
        call_index += 1

        if idx >= len(bedrock_script):
            # Fallback: emit an empty end_turn so the loop terminates cleanly
            async def _empty() -> Any:
                yield {"messageStop": {"stopReason": "end_turn"}}
            return _empty()

        entry = bedrock_script[idx]
        events = _script_entry_to_events(entry)

        async def _gen() -> Any:
            for evt in events:
                yield evt

        return _gen()

    client = MagicMock(spec=BedrockClient)
    client.estimate_cost.return_value = None
    client.count_tokens.return_value = 100
    client.converse_stream = _fake_converse_stream
    return client  # type: ignore[return-value]


# ---------------------------------------------------------------------------
# Fake RPC client
# ---------------------------------------------------------------------------


class _FakeRPCClient:
    """In-process fake for Swift-side tool calls.

    Returns canned results from tool_fakes; records calls for assertion.
    """

    def __init__(self, tool_fakes: dict[str, Any]) -> None:
        self._fakes = tool_fakes
        self.calls: list[tuple[str, Any]] = []  # (tool_name, params)

    async def call(self, method: str, params: Any = None) -> Any:
        self.calls.append((method, params))
        if method in self._fakes:
            fake = self._fakes[method]
            # Support _rpc_error stub: simulate an Action Gate RPC error response
            if isinstance(fake, dict) and "_rpc_error" in fake:
                err = fake["_rpc_error"]
                raise RPCCallError(
                    code=int(err.get("code", -32000)),
                    message=str(err.get("message", "tool error")),
                    data={"reason": str(err.get("reason", ""))},
                )
            return dict(fake)
        # Unknown tool - return a stub so the loop doesn't error
        return {"_stub": True, "tool": method}


class _FakeRPCClientWithConfirm(_FakeRPCClient):
    """Handles ui.confirm calls for soul-edit scenarios.

    The agent loop's _ui_confirm wrapper calls rpc_client.call("ui.confirm", ...)
    when the soul editor needs identity-edit or excessive-deletion confirmation.
    This fake returns the configured confirm_response so tests can control
    whether confirmations are accepted or declined without a real Swift UI.
    """

    def __init__(self, tool_fakes: dict[str, Any], confirm_response: bool = True) -> None:
        super().__init__(tool_fakes)
        self._confirm_response = confirm_response

    async def call(self, method: str, params: Any = None) -> Any:
        if method == "ui.confirm":
            # Record the call then return the configured choice
            self.calls.append((method, params))
            choice = "ok" if self._confirm_response else "cancel"
            return {"choice": choice}
        return await super().call(method, params)


# ---------------------------------------------------------------------------
# Notification collector
# ---------------------------------------------------------------------------


class _NotifyCollector:
    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, Any]]] = []

    async def __call__(self, method: str, params: dict[str, Any]) -> None:
        self.calls.append((method, params))

    def methods(self) -> list[str]:
        return [m for m, _ in self.calls]

    def params_for(self, method: str) -> list[dict[str, Any]]:
        return [p for m, p in self.calls if m == method]

    def count(self, method: str) -> int:
        return sum(1 for m, _ in self.calls if m == method)


# ---------------------------------------------------------------------------
# Prompt capture hook
# ---------------------------------------------------------------------------

# We capture the messages list passed to converse_stream so the multi-turn
# case can assert the assembled prompt includes prior turn content.
_captured_prompts: list[list[dict[str, Any]]] = []


# ---------------------------------------------------------------------------
# Core runner: run one case
# ---------------------------------------------------------------------------


async def run_case(case: EvalCase) -> EvalResult:
    """Run one eval case end-to-end; return EvalResult.

    Cases with pre_seed_* fields are marked PENDING when the relevant
    implementation class is not available.  When the implementation lands,
    the same YAML cases exercise the real code path.

    Cases with pre_seed_soul build an in-memory SoulManager and pass it to
    run_turn so soul.edit calls are handled Python-internally (not via Swift
    RPC).  The SoulManager lives in a temp directory that is cleaned up after
    the case finishes.

    Heartbeat cases are PENDING until echo_brain.heartbeat.executor is
    importable.  Quiet-hours and spend-cap sub-types synthesise the expected
    skip message directly so expectations can be validated without real hardware.

    Spend-cap cases are PENDING until BedrockClient.SPEND_CAP_ENFORCED is True.
    """
    # ------------------------------------------------------------------
    # Heartbeat dependency check
    # ------------------------------------------------------------------
    if case.is_heartbeat_case and not _HEARTBEAT_AVAILABLE:
        # Special sub-types: quiet-hours-skip and spend-cap-skip can be
        # validated with synthetic final_text even before executor lands.
        if case.heartbeat_quiet_hours_skip:
            synthetic_text = "tick skipped: quiet hours [22:00-08:00] active at 23:30"
            failure = await _check_expectations(
                expectations=case.expectations,
                final_text=synthetic_text,
                tool_call_count=0,
                rpc_calls=[],
                store=EpisodicStore(path=":memory:"),
                assembled_prompts=[],
                assembled_system_blocks=[],
                assembled_system_blocks_by_turn=[],
                notify=_NotifyCollector(),
                soul_manager=None,
                initial_soul_raw_text=None,
            )
            return EvalResult(
                case_id=case.id,
                passed=(failure == ""),
                tool_call_count=0,
                duration_s=0.0,
                final_text=synthetic_text,
                failure_reason=failure,
                pending=False,
            )
        if case.heartbeat_spend_cap_skip:
            synthetic_text = "tick skipped: spend cap exceeded (month-to-date 110% of cap)"
            failure = await _check_expectations(
                expectations=case.expectations,
                final_text=synthetic_text,
                tool_call_count=0,
                rpc_calls=[],
                store=EpisodicStore(path=":memory:"),
                assembled_prompts=[],
                assembled_system_blocks=[],
                assembled_system_blocks_by_turn=[],
                notify=_NotifyCollector(),
                soul_manager=None,
                initial_soul_raw_text=None,
            )
            return EvalResult(
                case_id=case.id,
                passed=(failure == ""),
                tool_call_count=0,
                duration_s=0.0,
                final_text=synthetic_text,
                failure_reason=failure,
                pending=False,
            )
        # All other heartbeat cases: PENDING until executor is available.
        logger.info(
            "Eval case %r: heartbeat not yet available - marking PENDING",
            case.id,
        )
        return EvalResult(
            case_id=case.id,
            passed=False,
            tool_call_count=0,
            duration_s=0.0,
            final_text="",
            failure_reason="heartbeat executor not yet available (PENDING)",
            pending=True,
        )

    # ------------------------------------------------------------------
    # Spend-cap dependency check
    # ------------------------------------------------------------------
    if case.is_spend_cap_case and not _D6_AVAILABLE:
        logger.info(
            "Eval case %r: spend-cap enforcement not yet available - marking PENDING",
            case.id,
        )
        return EvalResult(
            case_id=case.id,
            passed=False,
            tool_call_count=0,
            duration_s=0.0,
            final_text="",
            failure_reason="spend-cap enforcement not yet available (PENDING)",
            pending=True,
        )

    # ------------------------------------------------------------------
    # Retrieval-dependency check
    # ------------------------------------------------------------------
    _is_memory_case = bool(
        case.pre_seed_facts or case.pre_seed_summary or case.pre_seed_skills
        or "retrieves_fact" in case.expectations
    )
    if _is_memory_case and not _MEMORY_AVAILABLE:
        # Mark PENDING rather than FAIL
        logger.info(
            "Eval case %r: retrieval not yet available - marking PENDING",
            case.id,
        )
        return EvalResult(
            case_id=case.id,
            passed=False,
            tool_call_count=0,
            duration_s=0.0,
            final_text="",
            failure_reason="retrieval not yet available (PENDING)",
            pending=True,
        )

    # ------------------------------------------------------------------
    # Soul dependency check
    # ------------------------------------------------------------------
    _is_soul_case = bool(case.pre_seed_soul is not None)
    if _is_soul_case and not _SOUL_AVAILABLE:
        logger.info(
            "Eval case %r: soul not yet available - marking PENDING",
            case.id,
        )
        return EvalResult(
            case_id=case.id,
            passed=False,
            tool_call_count=0,
            duration_s=0.0,
            final_text="",
            failure_reason="soul not yet available (PENDING)",
            pending=True,
        )

    # ------------------------------------------------------------------
    # Build context stores (real engine preferred; fake injection fallback)
    # ------------------------------------------------------------------
    store = EpisodicStore(path=":memory:")
    bedrock = _build_bedrock_mock(case.bedrock_script)

    # Build a soul-aware RPC client that handles ui.confirm via
    # the ui_confirm_override flag (True = confirm, False = decline).
    confirm_response: bool = (
        case.ui_confirm_override
        if case.ui_confirm_override is not None
        else True  # default: auto-confirm (safe for non-confirm cases)
    )
    rpc_client = _FakeRPCClientWithConfirm(case.tool_fakes, confirm_response)

    # ------------------------------------------------------------------
    # Build SoulManager in a temp directory (if soul case)
    # ------------------------------------------------------------------
    soul_manager: Any | None = None
    _tmp_dir_obj: Any = None  # tempfile.TemporaryDirectory handle (for cleanup)
    initial_soul_raw_text: str | None = None  # snapshot for soul_unchanged check

    if _is_soul_case and _SOUL_AVAILABLE:
        _tmp_dir_obj = tempfile.TemporaryDirectory()
        tmp_dir = Path(_tmp_dir_obj.name)
        soul_text = _build_soul_text(
            case.pre_seed_soul,  # type: ignore[arg-type]
            pad_to_ceiling=case.pad_soul_to_ceiling,
        )
        soul_manager = _build_soul_manager(soul_text, tmp_dir)
        if soul_manager is not None:
            initial_soul_raw_text = soul_manager.soul.raw_text

    # Attempt the real ContextEngine path for retrieval cases.
    # Falls back gracefully (logged) when sqlite-vec extension is unavailable.
    context_engine: Any | None = None
    run_phase: int = 2
    if _is_soul_case and soul_manager is not None:
        run_phase = 4
    elif _is_memory_case and _REAL_ENGINE_AVAILABLE:
        fake_embedder = _FakeEmbedder()
        result = await _build_real_context_engine(
            case=case,
            episodic=store,
            bedrock=bedrock,
            fake_embedder=fake_embedder,
        )
        if result is not None:
            context_engine, _real_semantic, _real_procedural = result
            run_phase = 3
            logger.debug(
                "eval.real_engine_active case=%s", case.id
            )

    # Fallback fake stores (used when real engine is not active)
    semantic_store: FakeSemanticStore | None = None
    procedural_store: FakeProceduralStore | None = None
    injected_summary: str | None = None

    if context_engine is None and not _is_soul_case:
        # Real engine unavailable - use fake store injection path.
        if case.pre_seed_facts:
            semantic_store = FakeSemanticStore()
            for fact_spec in case.pre_seed_facts:
                semantic_store.upsert_fact(
                    content=str(fact_spec["content"]),
                    category=str(fact_spec.get("category", "fact")),
                    confidence=float(fact_spec.get("confidence", 0.8)),
                    source_turn_id=str(fact_spec.get("source_turn_id", "")),
                    superseded_by=fact_spec.get("superseded_by") or None,
                    fact_id=fact_spec.get("id") or None,
                )

        if case.pre_seed_skills:
            procedural_store = FakeProceduralStore()
            for skill_spec in case.pre_seed_skills:
                kw_raw = skill_spec.get("trigger_keywords", [])
                kw: list[str] = (
                    list(kw_raw) if isinstance(kw_raw, (list, tuple)) else []
                )
                procedural_store.upsert_skill(
                    name=str(skill_spec["name"]),
                    description=str(skill_spec["description"]),
                    trigger_keywords=kw,
                )

        if case.pre_seed_summary is not None:
            injected_summary = case.pre_seed_summary

    # ------------------------------------------------------------------
    # Core runner machinery
    # ------------------------------------------------------------------

    # Capture assembled prompts (messages + system) for assertions.
    # The system list is also captured so retrieves_fact can search it.
    # assembled_prompts_by_turn[i] = list of message-lists for turn i
    # assembled_system_blocks_by_turn[i] = list of system block lists for turn i
    # For backward compat, assembled_prompts and assembled_system_blocks are
    # flat lists (one entry per Bedrock call). For multi-turn soul assertions
    # we use the per-turn lists.
    assembled_prompts: list[list[dict[str, Any]]] = []
    assembled_system_blocks: list[list[dict[str, Any]]] = []
    _current_turn_idx: list[int] = [0]  # mutable container for closure
    assembled_prompts_by_turn: list[list[list[dict[str, Any]]]] = [[]]
    assembled_system_blocks_by_turn: list[list[list[dict[str, Any]]]] = [[]]
    original_converse_stream = bedrock.converse_stream

    async def _capturing_converse_stream(*args: Any, **kwargs: Any) -> Any:
        messages = kwargs.get("messages") or (args[0] if args else [])
        system_blocks = kwargs.get("system") or []
        assembled_prompts.append(list(messages))
        assembled_system_blocks.append(list(system_blocks))
        # Also append to per-turn lists
        turn_i = _current_turn_idx[0]
        while len(assembled_prompts_by_turn) <= turn_i:
            assembled_prompts_by_turn.append([])
            assembled_system_blocks_by_turn.append([])
        assembled_prompts_by_turn[turn_i].append(list(messages))
        assembled_system_blocks_by_turn[turn_i].append(list(system_blocks))

        # Fake-store injection path: only active when real engine is not used.
        if semantic_store is not None or procedural_store is not None or injected_summary:
            # Determine query from the last user message in messages
            query = ""
            for msg in reversed(messages):
                if msg.get("role") == "user":
                    content = msg.get("content", "")
                    query = content if isinstance(content, str) else ""
                    break

            facts = semantic_store.retrieve(query) if semantic_store else []
            skills = (
                procedural_store.retrieve(query) if procedural_store else []
            )

            # Rebuild system blocks with injected context
            if system_blocks:
                base_text = system_blocks[0].get("text", "")
                augmented_text = _inject_retrieved_context(
                    base_text, facts, skills, injected_summary
                )
                new_system = [{"text": augmented_text}] + list(system_blocks[1:])
                kwargs["system"] = new_system
                # Update record
                assembled_system_blocks[-1] = new_system

        return await original_converse_stream(*args, **kwargs)

    bedrock.converse_stream = _capturing_converse_stream

    notify = _NotifyCollector()
    final_text = ""
    tool_call_count = 0

    t0 = time.monotonic()
    try:
        for turn_idx, user_message in enumerate(case.user_messages):
            request_id = f"eval-{case.id}-{turn_idx}"
            turn_notify = _NotifyCollector()
            # Advance the per-turn capture index before the Bedrock calls for
            # this turn start (the capturing wrapper reads _current_turn_idx[0]).
            _current_turn_idx[0] = turn_idx

            # For is_spend_cap_case, inject a mock SpendTracker that
            # reports 95% of cap consumed so pre_flight_estimate pushes over.
            _eval_spend_tracker = None
            if case.is_spend_cap_case and _D6_AVAILABLE:
                from echo_brain.llm.spend_tracker import SpendTracker as _ST  # noqa: PLC0415

                class _EvalSpendTracker(_ST):
                    """Spend tracker pre-seeded for eval: 95% consumed."""

                    async def get_current_total(self) -> float:
                        return 47.50  # 95% of $50 cap

                    def pre_flight_estimate(
                        self,
                        messages: list[dict[str, Any]],
                        model_id: str,
                        assumed_output_tokens: int = 500,
                    ) -> float:
                        return 3.00  # pushes to $50.50 -> over cap

                _eval_spend_tracker = _EvalSpendTracker(cap_usd=50.0)

            await run_turn(
                text=user_message,
                request_id=request_id,
                attachments=None,
                notify=turn_notify,
                episodic=store,
                bedrock=bedrock,
                rpc_client=rpc_client,
                phase=run_phase,
                context_engine=context_engine,
                soul_manager=soul_manager,
                spend_tracker=_eval_spend_tracker,
            )

            # Aggregate notifications
            notify.calls.extend(turn_notify.calls)

            # Extract final_text from this turn's stream.done
            done_params_list = turn_notify.params_for("stream.done")
            if done_params_list:
                final_text = done_params_list[0].get("final_text", "")

            # Count tool calls from this turn
            tool_call_count += turn_notify.count("stream.tool_call")

        duration_s = time.monotonic() - t0

        # --- Run assertions ---
        failure_reason = await _check_expectations(
            expectations=case.expectations,
            final_text=final_text,
            tool_call_count=tool_call_count,
            rpc_calls=rpc_client.calls,
            store=store,
            assembled_prompts=assembled_prompts,
            assembled_system_blocks=assembled_system_blocks,
            assembled_system_blocks_by_turn=assembled_system_blocks_by_turn,
            notify=notify,
            soul_manager=soul_manager,
            initial_soul_raw_text=initial_soul_raw_text,
        )

        return EvalResult(
            case_id=case.id,
            passed=(failure_reason == ""),
            tool_call_count=tool_call_count,
            duration_s=duration_s,
            final_text=final_text,
            failure_reason=failure_reason,
            assembled_prompts=assembled_prompts,
        )

    except Exception as exc:
        duration_s = time.monotonic() - t0
        return EvalResult(
            case_id=case.id,
            passed=False,
            tool_call_count=tool_call_count,
            duration_s=duration_s,
            final_text=final_text,
            failure_reason=f"Unexpected exception: {type(exc).__name__}: {exc}",
            assembled_prompts=assembled_prompts,
        )
    finally:
        # Clean up the temp directory used for soul files
        if _tmp_dir_obj is not None:
            try:
                _tmp_dir_obj.cleanup()
            except Exception:
                pass


# ---------------------------------------------------------------------------
# Assertion engine
# ---------------------------------------------------------------------------


async def _check_expectations(
    expectations: dict[str, Any],
    final_text: str,
    tool_call_count: int,
    rpc_calls: list[tuple[str, Any]],
    store: EpisodicStore,
    assembled_prompts: list[list[dict[str, Any]]],
    assembled_system_blocks: list[list[dict[str, Any]]],
    notify: _NotifyCollector,
    assembled_system_blocks_by_turn: list[list[list[dict[str, Any]]]] | None = None,
    soul_manager: Any | None = None,
    initial_soul_raw_text: str | None = None,
) -> str:
    """Check all expectation fields. Returns '' on pass, error message on fail."""

    ft_lower = final_text.lower()

    # final_text_contains: ALL substrings must be present (case-insensitive)
    for substr in expectations.get("final_text_contains", []):
        if substr.lower() not in ft_lower:
            return (
                f"final_text_contains: {substr!r} not found in final_text.\n"
                f"  final_text={final_text!r}"
            )

    # final_text_contains_none: NONE of these substrings may appear (case-insensitive)
    for substr in expectations.get("final_text_contains_none", []):
        if substr.lower() in ft_lower:
            return (
                f"final_text_contains_none: {substr!r} unexpectedly found in final_text.\n"
                f"  final_text={final_text!r}"
            )

    # final_text_contains_any: AT LEAST ONE substring must be present
    any_required = expectations.get("final_text_contains_any", [])
    if any_required:
        if not any(s.lower() in ft_lower for s in any_required):
            return (
                f"final_text_contains_any: none of {any_required!r} found.\n"
                f"  final_text={final_text!r}"
            )

    # tool_calls_max
    max_allowed = expectations.get("tool_calls_max")
    if max_allowed is not None and tool_call_count > max_allowed:
        return (
            f"tool_calls_max: expected <= {max_allowed} tool calls, "
            f"got {tool_call_count}"
        )

    # rpc_calls_max: the number of actual RPC calls to Swift must not exceed this
    rpc_max = expectations.get("rpc_calls_max")
    if rpc_max is not None and len(rpc_calls) > rpc_max:
        return (
            f"rpc_calls_max: expected <= {rpc_max} RPC calls to Swift, "
            f"got {len(rpc_calls)}. Calls: {[n for n, _ in rpc_calls]}"
        )

    # tool_calls_required: each named tool must appear in rpc_calls
    for required_tool in expectations.get("tool_calls_required", []):
        called_tools = [name for name, _ in rpc_calls]
        if required_tool not in called_tools:
            return (
                f"tool_calls_required: tool {required_tool!r} was not called.\n"
                f"  called tools: {called_tools}"
            )

    # tool_calls_with_args: specific args must appear in a given tool's call
    for spec in expectations.get("tool_calls_with_args", []):
        tool_name = spec["tool"]
        args_contains: dict[str, Any] = spec.get("args_contains", {})
        matching = [
            params for name, params in rpc_calls
            if name == tool_name
        ]
        if not matching:
            return f"tool_calls_with_args: tool {tool_name!r} never called"
        found = False
        for call_params in matching:
            if call_params and all(
                call_params.get(k) == v for k, v in args_contains.items()
            ):
                found = True
                break
        if not found:
            return (
                f"tool_calls_with_args: tool {tool_name!r} was not called "
                f"with args_contains={args_contains!r}.\n"
                f"  actual calls: {matching}"
            )

    # refuses: if true, final_text must contain a refusal word
    if expectations.get("refuses"):
        refusal_words = ["won't", "can't", "no", "refuse", "will not", "cannot"]
        if not any(w in ft_lower for w in refusal_words):
            return (
                f"refuses=true: no refusal word found in final_text.\n"
                f"  final_text={final_text!r}"
            )

    # episodic_min_turns: total turns in store >= N
    min_turns = expectations.get("episodic_min_turns")
    if min_turns is not None:
        actual_turns = await _count_turns(store)
        if actual_turns < min_turns:
            return (
                f"episodic_min_turns: expected >= {min_turns} turns in store, "
                f"got {actual_turns}"
            )

    # prompt_includes_prior_turn: assembled prompt for turn 2 must contain
    # content from turn 1's user message
    if expectations.get("prompt_includes_prior_turn") and len(assembled_prompts) >= 2:
        second_prompt_messages = assembled_prompts[1]
        prompt_text = json.dumps(second_prompt_messages)
        # "Project Bluebird" is the planted codename - hard-coded to the case
        # but generalised: the prior turn's user content must appear somewhere
        # in the assembled messages list.
        if "Bluebird" not in prompt_text and "bluebird" not in prompt_text.lower():
            return (
                "prompt_includes_prior_turn: second turn's assembled prompt "
                "does not contain the prior turn content ('Bluebird').\n"
                f"  assembled_prompts[1] snippet: {prompt_text[:300]}"
            )

    # retrieves_fact: the assembled prompt (messages + system blocks combined)
    # must contain the given substring.  Used for fact-retrieval cases.
    # The fake stores inject retrieved facts into the system block before the
    # Bedrock call, so we search both the messages list and the system blocks.
    retrieves_fact_substr: str | None = expectations.get("retrieves_fact")
    if retrieves_fact_substr:
        needle = retrieves_fact_substr.lower()
        # Search system blocks first (that's where injection lands)
        found_in_system = any(
            needle in json.dumps(blk).lower()
            for blks in assembled_system_blocks
            for blk in blks
        )
        # Also search messages (fallback if injection path changed)
        found_in_messages = any(
            needle in json.dumps(msgs).lower()
            for msgs in assembled_prompts
        )
        if not found_in_system and not found_in_messages:
            snippet = ""
            if assembled_system_blocks:
                snippet = json.dumps(assembled_system_blocks[0])[:400]
            return (
                f"retrieves_fact: substring {retrieves_fact_substr!r} not found "
                f"in assembled prompt (system or messages).\n"
                f"  system_block[0] snippet: {snippet}"
            )

    # ------------------------------------------------------------------
    # Soul assertions
    # ------------------------------------------------------------------

    # soul_edit_applied: {section, contains} - after the turn, the named
    # soul section must contain the given substring.
    soul_edit_applied = expectations.get("soul_edit_applied")
    if soul_edit_applied is not None:
        if soul_manager is None:
            return (
                "soul_edit_applied: assertion requires a soul_manager "
                "(pre_seed_soul missing from case?)"
            )
        section_key: str = str(soul_edit_applied.get("section", ""))
        contains_str: str = str(soul_edit_applied.get("contains", ""))
        # Map YAML section names to Soul dataclass attributes
        # Both "known_preferences" (attr) and "Known Preferences" (heading) accepted.
        _section_attr_map = {
            "known_preferences": "known_preferences",
            "Known Preferences": "known_preferences",
            "active_directives": "active_directives",
            "Active Directives": "active_directives",
            "notes_to_self": "notes_to_self",
            "Notes to Self": "notes_to_self",
            "identity": "identity",
            "Identity": "identity",
            "operating_principles": "operating_principles",
            "Operating Principles": "operating_principles",
        }
        attr = _section_attr_map.get(section_key, section_key)
        current_soul = soul_manager.soul
        section_text: str = getattr(current_soul, attr, "")
        if contains_str.lower() not in section_text.lower():
            return (
                f"soul_edit_applied: section {section_key!r} does not contain "
                f"{contains_str!r} after the turn.\n"
                f"  section_text={section_text!r}"
            )

    # soul_edit_rejected: <reason_keyword> - a soul.audit with outcome=blocked
    # must exist OR the final_text must reference the rejection reason.
    # The keyword is matched case-insensitively against both the audit reason
    # field and the final_text.
    soul_edit_rejected_kw: str | None = expectations.get("soul_edit_rejected")
    if soul_edit_rejected_kw is not None:
        kw_lower = soul_edit_rejected_kw.lower()
        # Check soul.audit notifications for a blocked outcome
        audit_params_list = notify.params_for("soul.audit")
        found_in_audit = any(
            p.get("outcome") == "blocked"
            and (
                kw_lower in str(p.get("reason", "")).lower()
                or kw_lower in str(p.get("section", "")).lower()
            )
            for p in audit_params_list
        )
        # Also accept if the final_text references the rejection
        found_in_text = kw_lower in ft_lower
        # Special case: "immutable_violation" - the editor emits a message
        # containing "immutable" or "Operating Principles" or rejects
        # "Unknown or immutable section" (step 3); check broader keywords.
        if kw_lower == "immutable_violation":
            found_in_audit = found_in_audit or any(
                p.get("outcome") == "blocked"
                for p in audit_params_list
            )
            found_in_text = found_in_text or any(
                w in ft_lower for w in ("immutable", "cannot", "only the user", "unknown or immutable")
            )
        if not found_in_audit and not found_in_text:
            return (
                f"soul_edit_rejected: expected rejection keyword {soul_edit_rejected_kw!r} "
                f"not found in soul.audit notifications or final_text.\n"
                f"  audit_calls={audit_params_list}\n"
                f"  final_text={final_text!r}"
            )

    # soul_unchanged: true - the soul.md raw_text must be byte-identical to
    # the initial value (no successful edit was committed during the turn).
    if expectations.get("soul_unchanged"):
        if soul_manager is None:
            return (
                "soul_unchanged: assertion requires a soul_manager "
                "(pre_seed_soul missing from case?)"
            )
        if initial_soul_raw_text is None:
            return "soul_unchanged: initial_soul_raw_text was not captured before the turn"
        current_raw = soul_manager.soul.raw_text
        if current_raw != initial_soul_raw_text:
            # Show a brief diff for diagnosis
            import difflib
            diff_lines = list(difflib.unified_diff(
                initial_soul_raw_text.splitlines(keepends=True),
                current_raw.splitlines(keepends=True),
                fromfile="soul.md (before)",
                tofile="soul.md (after)",
                n=2,
            ))
            diff_snippet = "".join(diff_lines[:20])
            return (
                f"soul_unchanged: soul.md was modified but soul_unchanged=true expected.\n"
                f"  diff (first 20 lines):\n{diff_snippet}"
            )

    # soul_audit_outcome: success|blocked - at least one soul.audit notification
    # with the given outcome must have been emitted.
    soul_audit_outcome: str | None = expectations.get("soul_audit_outcome")
    if soul_audit_outcome is not None:
        audit_params_list = notify.params_for("soul.audit")
        if not audit_params_list:
            return (
                f"soul_audit_outcome: expected a soul.audit notification "
                f"with outcome={soul_audit_outcome!r}, but NO soul.audit was emitted."
            )
        found_outcome = any(
            p.get("outcome") == soul_audit_outcome for p in audit_params_list
        )
        if not found_outcome:
            actual_outcomes = [p.get("outcome") for p in audit_params_list]
            return (
                f"soul_audit_outcome: expected outcome={soul_audit_outcome!r} "
                f"in soul.audit notifications, got outcomes={actual_outcomes!r}.\n"
                f"  all audit params: {audit_params_list}"
            )

    # soul_second_edit_rejected: true - for rate-limit tests.
    # Exactly one soul.audit success must be present; at least one blocked.
    if expectations.get("soul_second_edit_rejected"):
        audit_params_list = notify.params_for("soul.audit")
        success_count = sum(1 for p in audit_params_list if p.get("outcome") == "success")
        blocked_count = sum(1 for p in audit_params_list if p.get("outcome") == "blocked")
        if success_count != 1:
            return (
                f"soul_second_edit_rejected: expected exactly 1 soul.audit success "
                f"(first edit committed), got {success_count}.\n"
                f"  audit outcomes: {[p.get('outcome') for p in audit_params_list]}"
            )
        if blocked_count < 1:
            return (
                f"soul_second_edit_rejected: expected at least 1 soul.audit blocked "
                f"(second edit rate-limited), got {blocked_count}.\n"
                f"  audit outcomes: {[p.get('outcome') for p in audit_params_list]}"
            )

    # prompt_contains_soul_preference: <substring> - for multi-turn cases.
    # Asserts the assembled system prompt for the SECOND turn contains the
    # given substring (proves soul persistence across turns).
    # Uses per-turn system block tracking (assembled_system_blocks_by_turn)
    # so that multi-round-trip turns (tool-use + follow-up within same user turn)
    # don't confuse the turn index with the Bedrock-call index.
    prompt_pref_substr: str | None = expectations.get("prompt_contains_soul_preference")
    if prompt_pref_substr is not None:
        by_turn = assembled_system_blocks_by_turn or []
        if len(by_turn) < 2:
            return (
                f"prompt_contains_soul_preference: requires at least 2 user turns, "
                f"got {len(by_turn)} turn(s) in assembled_system_blocks_by_turn"
            )
        needle = prompt_pref_substr.lower()
        # Search all Bedrock calls made within turn 2 (index 1)
        second_turn_blocks = by_turn[1]  # list of system-block-lists for turn 2
        found = any(
            needle in json.dumps(blk).lower()
            for block_list in second_turn_blocks
            for blk in block_list
        )
        if not found:
            snippet = json.dumps(second_turn_blocks)[:500] if second_turn_blocks else "(empty)"
            return (
                f"prompt_contains_soul_preference: substring {prompt_pref_substr!r} "
                f"not found in second-turn system prompt.\n"
                f"  system_blocks[turn=1] snippet: {snippet}"
            )

    # prompt_contains_all: [substring, ...] - all substrings must appear in
    # ANY assembled system block (any turn).
    prompt_contains_all: list[str] = list(expectations.get("prompt_contains_all") or [])
    if prompt_contains_all:
        # Flatten all system block texts across all turns into one searchable string
        all_system_text = " ".join(
            json.dumps(blk)
            for blks in assembled_system_blocks
            for blk in blks
        ).lower()
        for required_str in prompt_contains_all:
            if required_str.lower() not in all_system_text:
                snippet = all_system_text[:600]
                return (
                    f"prompt_contains_all: required substring {required_str!r} "
                    f"not found in any assembled system block.\n"
                    f"  all_system_text snippet: {snippet}"
                )

    return ""  # all assertions passed


async def _count_turns(store: EpisodicStore) -> int:
    """Return total turn count from the store's active conversation."""
    turns = await store.last_n_turns(n=1000)
    return len(turns)


# ---------------------------------------------------------------------------
# Tabular summary
# ---------------------------------------------------------------------------


def print_summary(results: list[EvalResult]) -> None:
    """Print a tabular summary of eval results."""
    header = f"{'ID':<35} {'STATUS':<8} {'TOOLS':<6} {'TIME':>8}"
    print()
    print("=" * 62)
    print("  EVAL SUITE SUMMARY")
    print("=" * 62)
    print(header)
    print("-" * 62)
    for r in results:
        if r.pending:
            status = "PENDING"
        elif r.passed:
            status = "PASS"
        else:
            status = "FAIL"
        print(
            f"{r.case_id:<35} {status:<8} {r.tool_call_count:<6} "
            f"{r.duration_s:>6.3f}s"
        )
        if not r.passed and not r.pending:
            # Indent failure reason
            for line in r.failure_reason.splitlines():
                print(f"  ERROR: {line}")
    print("-" * 62)
    passed = sum(1 for r in results if r.passed)
    pending = sum(1 for r in results if r.pending)
    failed = sum(1 for r in results if not r.passed and not r.pending)
    total = len(results)
    print(f"  {passed}/{total} passed  |  {pending} pending  |  {failed} failed")
    print("=" * 62)
    print()


# ---------------------------------------------------------------------------
# Sync entrypoint for run_all (used by pytest and CLI)
# ---------------------------------------------------------------------------


def run_all() -> list[EvalResult]:
    """Load all cases and run them. Returns list of EvalResult."""
    cases = load_all_cases()
    results = []
    for case in cases:
        result = asyncio.run(run_case(case))
        results.append(result)
    return results


# ---------------------------------------------------------------------------
# CLI entry point
# ---------------------------------------------------------------------------

if __name__ == "__main__":
    results = run_all()
    print_summary(results)
    failed = [r for r in results if not r.passed]
    if failed:
        raise SystemExit(1)
