"""echo_brain.soul - soul.md parser, editor, and schema validator.

Submodules:
- loader.py  - parse and reload soul.md
- editor.py  - safe self-edit with versioning and immutability enforcement
- schema.py  - YAML frontmatter schema validation
"""
from __future__ import annotations


class SoulSchemaError(Exception):
    """Raised when soul.md fails schema validation."""


class SoulImmutabilityError(Exception):
    """Raised when an edit would touch the immutable Operating Principles section."""


class SoulDeletionError(Exception):
    """Raised when >50% deletion is attempted without the confirmation flag."""
