"""Layered ignore-rule matcher for the workdir semantic index.

Resolution order:
  1. Built-in _BUILTIN_DEFAULTS (INVIOLABLE - cannot be negated by user rules)
  2. <workdir>/.gitignore  (if present - Echo respects what git ignores)
  3. <workdir>/.echoignore (Echo-specific overrides; supports ``!path`` negation
                            within the user layer only)

Syntax: gitwildmatch (identical to .gitignore).  Parsed by ``pathspec``
(added to brain/pyproject.toml dependencies).

Defaults and user patterns are compiled into SEPARATE pathspecs.
The defaults spec is checked FIRST and any match is final - .echoignore ``!rule``
negations cannot re-expose built-in blocked files (defense in depth).

Safety:
  - ``is_within_workdir`` rejects paths outside the workdir root (path traversal
    guard).  Any path with ``..`` components or outside the resolved workdir
    root is rejected.
  - Symlinks are resolved before comparison (``Path.resolve()``).

``reload()`` is idempotent: re-reads .gitignore and .echoignore from disk and
recompiles the pathspec.  Suitable for use on .echoignore change notification.
"""
from __future__ import annotations

import logging
from pathlib import Path

import pathspec  # type: ignore[import-untyped]

logger = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Built-in default ignore patterns (layer 1 - INVIOLABLE, cannot be negated)
# ---------------------------------------------------------------------------

_BUILTIN_DEFAULTS: list[str] = [
    ".git/",
    "node_modules/",
    ".venv/",
    ".build/",
    "dist/",
    "target/",
    "Pods/",
    ".DS_Store",
    "*.lock",
    "*.pyc",
    "__pycache__/",
    ".pytest_cache/",
    ".mypy_cache/",
    ".ruff_cache/",

    # Comprehensive secret-pattern defaults - DO NOT REMOVE
    # Environment / config secrets
    ".env",
    ".env.*",
    "*.env",
    "*.env.*",
    "*credentials*",
    "credentials.json",
    "credentials.yml",
    "credentials.yaml",
    "secrets.yml",
    "secrets.yaml",
    "secrets.json",
    "*.secret",
    # AWS / cloud
    ".aws/",
    "aws-credentials*",
    # SSH / keys
    ".ssh/",
    "id_rsa",
    "id_rsa.*",
    "id_dsa",
    "id_dsa.*",
    "id_ecdsa",
    "id_ecdsa.*",
    "id_ed25519",
    "id_ed25519.*",
    "*_rsa",
    "*_dsa",
    "*_ecdsa",
    "*_ed25519",
    "known_hosts",
    "authorized_keys",
    # PKI / certificates / private keys
    "*.pem",
    "*.key",
    "*.p12",
    "*.pfx",
    "*.cer",
    "*.crt",
    # GPG / encrypted blobs
    ".gnupg/",
    "*.gpg",
    "*.pgp",
    "*.asc",
    # Password managers / wallets
    "*.kdbx",
    "wallet.dat",
    # Package manager auth files
    ".npmrc",
    ".pypirc",
    ".netrc",
    # Terraform state / vars
    "*.tfvars",
    "*.tfvars.json",
    "terraform.tfstate",
    "terraform.tfstate.*",
    # History files that may contain commands with credentials
    ".bash_history",
    ".zsh_history",
    ".history/",
]

# ---------------------------------------------------------------------------
# Default .echoignore template (written on first launch if none exists)
# ---------------------------------------------------------------------------

ECHOIGNORE_DEFAULT_TEMPLATE = """# .echoignore - Echo-specific ignore rules
# Syntax: identical to .gitignore (pathspec gitwildmatch)
# Combined with built-in defaults and .gitignore (if present)
# Use leading ! to force-include files that defaults/gitignore would skip
#
# Examples:
# *.secret
# keys/
# !design-notes.md   # force-include even if .gitignore excludes it
"""

# ---------------------------------------------------------------------------
# Domain errors
# ---------------------------------------------------------------------------


class IgnoreMatcherError(Exception):
    """Raised when the IgnoreMatcher cannot load or compile rules."""


# ---------------------------------------------------------------------------
# IgnoreMatcher
# ---------------------------------------------------------------------------


class IgnoreMatcher:
    """Layered gitignore-style matcher for workdir paths.

    Built-in defaults and user patterns are stored in SEPARATE compiled pathspecs.
    The defaults spec is checked first and any match is final - .echoignore
    ``!`` negations cannot re-expose built-in blocked files (inviolable defaults).

    Thread-safe for reads after construction; ``reload()`` should be called from
    a single async context (e.g., on .echoignore change notification).

    Usage::

        matcher = IgnoreMatcher(workdir=Path("/Users/alice/my-project"))
        if matcher.matches("/Users/alice/my-project/node_modules/react/index.js"):
            # skip this file
            ...
    """

    def __init__(self, workdir: Path) -> None:
        """Initialise and compile the combined pathspec.

        Args:
            workdir: Absolute path to the workdir root.  Must be an existing
                     directory (or at least resolvable).
        """
        self._workdir = workdir.resolve()
        # Two separate specs - defaults are inviolable
        self._defaults_spec: pathspec.PathSpec = pathspec.PathSpec.from_lines("gitignore", [])
        self._user_spec: pathspec.PathSpec = pathspec.PathSpec.from_lines("gitignore", [])
        self.reload()

    # ------------------------------------------------------------------
    # Public API
    # ------------------------------------------------------------------

    def reload(self) -> None:
        """Reload .gitignore and .echoignore from disk, recompile specs.

        Defaults are compiled into a SEPARATE pathspec so that user
        ``!`` negations in .echoignore cannot re-expose built-in blocked paths.
        Any !-rule in .echoignore that targets a built-in pattern is logged at
        WARNING level.

        Idempotent.  Safe to call on .echoignore change events.
        Any file-read error is logged and the old spec is preserved for that
        layer (built-in defaults always apply).
        """
        # Layer 1: built-in defaults - always compiled fresh, never overridable
        self._defaults_spec = pathspec.PathSpec.from_lines("gitignore", _BUILTIN_DEFAULTS)

        user_lines: list[str] = []

        # Layer 2: .gitignore
        gitignore_path = self._workdir / ".gitignore"
        if gitignore_path.is_file():
            try:
                lines = gitignore_path.read_text(encoding="utf-8", errors="replace").splitlines()
                user_lines.extend(lines)
                logger.debug("ignore_matcher.loaded_gitignore lines=%d", len(lines))
            except OSError as exc:
                logger.warning(
                    "ignore_matcher.gitignore_read_failed path=%s error=%s (skipping)",
                    gitignore_path, exc,
                )

        # Layer 3: .echoignore
        echoignore_path = self._workdir / ".echoignore"
        if echoignore_path.is_file():
            try:
                lines = echoignore_path.read_text(encoding="utf-8", errors="replace").splitlines()
                # F3: warn if any !-negation targets a built-in default pattern
                for line in lines:
                    stripped = line.strip()
                    if stripped.startswith("!"):
                        # Warn on any negation in .echoignore as a security signal.
                        # The negation cannot affect built-in defaults (checked first in
                        # a separate pathspec), but the user may not realise this.
                        logger.warning(
                            "ignore_matcher.echoignore_negation_rule rule=%r - "
                            "note: built-in security defaults cannot be negated; "
                            "this negation only affects user-layer (.gitignore) rules",
                            stripped,
                        )
                user_lines.extend(lines)
                logger.debug("ignore_matcher.loaded_echoignore lines=%d", len(lines))
            except OSError as exc:
                logger.warning(
                    "ignore_matcher.echoignore_read_failed path=%s error=%s (skipping)",
                    echoignore_path, exc,
                )

        self._user_spec = pathspec.PathSpec.from_lines("gitignore", user_lines)
        logger.info(
            "ignore_matcher.reloaded workdir=%s default_patterns=%d user_patterns=%d",
            self._workdir, len(_BUILTIN_DEFAULTS), len(user_lines),
        )

    def matches(self, abspath: str | Path) -> bool:
        """Return True if *abspath* should be IGNORED (skipped from indexing).

        Defaults are checked FIRST and are inviolable - any default match
        is final regardless of .echoignore negations.

        Args:
            abspath: Absolute path to test (may be inside or outside workdir).

        Returns:
            True if the path should be skipped; False if it should be indexed.
        """
        resolved = Path(abspath).resolve()

        # Safety: only match paths within workdir
        if not self.is_within_workdir(resolved):
            logger.debug(
                "ignore_matcher.outside_workdir path=%s workdir=%s - ignoring",
                resolved, self._workdir,
            )
            return True  # treat out-of-workdir paths as ignored

        # Compute relative path for gitignore-style matching
        try:
            rel = resolved.relative_to(self._workdir)
        except ValueError:
            # Should not happen after is_within_workdir check, but be safe
            return True

        rel_str = str(rel)

        # Defaults are inviolable - checked first, no exceptions
        if self._defaults_spec.match_file(rel_str):
            logger.debug(
                "ignore_matcher.default_blocked path=%s rel=%s", resolved, rel_str
            )
            return True

        # User layer: .gitignore and .echoignore (negations only apply here)
        matched = self._user_spec.match_file(rel_str)
        logger.debug("ignore_matcher.match path=%s rel=%s result=%s", resolved, rel_str, matched)
        return matched

    def is_within_workdir(self, abspath: str | Path) -> bool:
        """Safety check - True if *abspath* is within the workdir root.

        Rejects path-traversal attempts (``..`` components, symlinks escaping
        the workdir root).

        Args:
            abspath: Absolute path to check (resolved symlinks).

        Returns:
            True if the path is inside (or equal to) the workdir root.
        """
        try:
            resolved = Path(abspath).resolve()
            # relative_to raises ValueError if resolved is not under _workdir
            resolved.relative_to(self._workdir)
            return True
        except (ValueError, OSError):
            return False

    @property
    def workdir(self) -> Path:
        """The resolved workdir root path."""
        return self._workdir
