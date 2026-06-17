"""Tests for IgnoreMatcher.

Covers:
  (a) Built-in defaults block secrets even with an empty .echoignore
  (b) .gitignore inheritance: patterns from .gitignore are respected
  (c) .echoignore !override works to force-include previously ignored paths
  (d) Path-traversal ``../etc/passwd`` is rejected (is_within_workdir -> False)
  (e) reload() picks up updated .echoignore without restart
  (f) ECHOIGNORE_DEFAULT_TEMPLATE is a non-empty string
"""
from __future__ import annotations

import pathlib

import pytest

from echo_brain.workdir.ignore import (
    IgnoreMatcher,
    ECHOIGNORE_DEFAULT_TEMPLATE,
    _BUILTIN_DEFAULTS,
)


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _matcher(workdir: pathlib.Path) -> IgnoreMatcher:
    """Return an IgnoreMatcher for *workdir* (must exist as a directory)."""
    return IgnoreMatcher(workdir=workdir)


def _make_file(workdir: pathlib.Path, rel: str, content: str = "") -> pathlib.Path:
    """Create a file at *workdir/rel* with *content*."""
    p = workdir / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(content, encoding="utf-8")
    return p


# ---------------------------------------------------------------------------
# (a) Built-in defaults block secrets
# ---------------------------------------------------------------------------


class TestBuiltinDefaults:
    """Built-in patterns block secrets/noise without any .gitignore/.echoignore."""

    def test_git_dir_ignored(self, tmp_path: pathlib.Path) -> None:
        """'.git/' is blocked by built-in defaults."""
        _make_file(tmp_path, ".git/config", "[core]")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / ".git" / "config"))

    def test_node_modules_ignored(self, tmp_path: pathlib.Path) -> None:
        """'node_modules/' is blocked by built-in defaults."""
        _make_file(tmp_path, "node_modules/react/index.js", "")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / "node_modules" / "react" / "index.js"))

    def test_env_file_ignored(self, tmp_path: pathlib.Path) -> None:
        """'*.env' pattern blocks .env files."""
        _make_file(tmp_path, ".env", "SECRET=abc")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / ".env"))

    def test_credentials_pattern_ignored(self, tmp_path: pathlib.Path) -> None:
        """'*credentials*' blocks files containing 'credentials' in the name."""
        _make_file(tmp_path, "aws_credentials.json", "{}")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / "aws_credentials.json"))

    def test_pem_key_ignored(self, tmp_path: pathlib.Path) -> None:
        """'*.pem' and '*.key' block private key files."""
        _make_file(tmp_path, "server.pem", "-----BEGIN CERT-----")
        _make_file(tmp_path, "id_rsa.key", "-----BEGIN RSA PRIVATE KEY-----")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / "server.pem"))
        assert matcher.matches(str(tmp_path / "id_rsa.key"))

    def test_pyc_ignored(self, tmp_path: pathlib.Path) -> None:
        """'*.pyc' is blocked."""
        _make_file(tmp_path, "module.pyc", "")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / "module.pyc"))

    def test_lock_file_ignored(self, tmp_path: pathlib.Path) -> None:
        """'*.lock' is blocked (e.g. package-lock.json)."""
        _make_file(tmp_path, "package-lock.json", "{}")
        # Note: *.lock would not match package-lock.json - it's *.json.
        # But Pipfile.lock / poetry.lock do match *.lock.
        _make_file(tmp_path, "Pipfile.lock", "")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / "Pipfile.lock"))

    def test_normal_python_file_not_ignored(self, tmp_path: pathlib.Path) -> None:
        """Normal .py files are NOT ignored by defaults."""
        _make_file(tmp_path, "main.py", "x = 1")
        matcher = _matcher(tmp_path)
        assert not matcher.matches(str(tmp_path / "main.py"))

    def test_markdown_file_not_ignored(self, tmp_path: pathlib.Path) -> None:
        """Normal .md files are NOT ignored by defaults."""
        _make_file(tmp_path, "README.md", "# Project")
        matcher = _matcher(tmp_path)
        assert not matcher.matches(str(tmp_path / "README.md"))

    def test_builtin_defaults_constant_non_empty(self) -> None:
        """_BUILTIN_DEFAULTS must be a non-empty list of strings."""
        assert len(_BUILTIN_DEFAULTS) > 0
        for pat in _BUILTIN_DEFAULTS:
            assert isinstance(pat, str)


# ---------------------------------------------------------------------------
# (b) .gitignore inheritance
# ---------------------------------------------------------------------------


class TestGitignoreInheritance:
    """Patterns from .gitignore are respected by the IgnoreMatcher."""

    def test_gitignore_pattern_respected(self, tmp_path: pathlib.Path) -> None:
        """A pattern in .gitignore is matched by IgnoreMatcher."""
        (tmp_path / ".gitignore").write_text("build/\n*.log\n", encoding="utf-8")
        _make_file(tmp_path, "build/output.o", "")
        _make_file(tmp_path, "debug.log", "")
        matcher = _matcher(tmp_path)

        assert matcher.matches(str(tmp_path / "build" / "output.o"))
        assert matcher.matches(str(tmp_path / "debug.log"))

    def test_gitignore_log_pattern(self, tmp_path: pathlib.Path) -> None:
        """*.log in .gitignore blocks log files."""
        (tmp_path / ".gitignore").write_text("*.log\n", encoding="utf-8")
        _make_file(tmp_path, "app.log", "INFO running")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / "app.log"))

    def test_gitignore_absent_no_crash(self, tmp_path: pathlib.Path) -> None:
        """If .gitignore does not exist, IgnoreMatcher still initialises fine."""
        assert not (tmp_path / ".gitignore").exists()
        matcher = _matcher(tmp_path)
        # Normal files not blocked
        _make_file(tmp_path, "code.py", "pass")
        assert not matcher.matches(str(tmp_path / "code.py"))

    def test_gitignore_comment_lines_ignored(self, tmp_path: pathlib.Path) -> None:
        """Comment lines in .gitignore do not cause crashes."""
        (tmp_path / ".gitignore").write_text(
            "# This is a comment\n*.tmp\n# Another comment\n",
            encoding="utf-8",
        )
        _make_file(tmp_path, "scratch.tmp", "")
        matcher = _matcher(tmp_path)
        assert matcher.matches(str(tmp_path / "scratch.tmp"))


# ---------------------------------------------------------------------------
# (c) .echoignore !override force-includes previously ignored paths
# ---------------------------------------------------------------------------


class TestEchoignoreOverride:
    """!negation in .echoignore force-includes files that defaults/gitignore would skip."""

    def test_echoignore_negation_overrides_gitignore(self, tmp_path: pathlib.Path) -> None:
        """!README.md in .echoignore re-includes README.md that .gitignore skipped."""
        (tmp_path / ".gitignore").write_text("*.md\n", encoding="utf-8")
        (tmp_path / ".echoignore").write_text("!README.md\n", encoding="utf-8")
        _make_file(tmp_path, "README.md", "# Docs")
        _make_file(tmp_path, "NOTES.md", "# Notes")
        matcher = _matcher(tmp_path)

        # README.md force-included by !README.md
        assert not matcher.matches(str(tmp_path / "README.md"))
        # NOTES.md still ignored by *.md
        assert matcher.matches(str(tmp_path / "NOTES.md"))

    def test_echoignore_adds_extra_ignore(self, tmp_path: pathlib.Path) -> None:
        """Patterns in .echoignore add new ignores on top of defaults."""
        (tmp_path / ".echoignore").write_text("*.secret\nkeys/\n", encoding="utf-8")
        _make_file(tmp_path, "api.secret", "token=abc123")
        _make_file(tmp_path, "keys/private.pem", "-----BEGIN")
        matcher = _matcher(tmp_path)

        assert matcher.matches(str(tmp_path / "api.secret"))
        assert matcher.matches(str(tmp_path / "keys" / "private.pem"))

    def test_echoignore_negation_cannot_override_builtin_default(self, tmp_path: pathlib.Path) -> None:
        """!*.pyc in .echoignore CANNOT re-include pyc files - built-in defaults are inviolable.

        User-layer negations have no effect on built-in defaults.
        """
        (tmp_path / ".echoignore").write_text("!*.pyc\n", encoding="utf-8")
        _make_file(tmp_path, "generated.pyc", "")
        matcher = _matcher(tmp_path)

        # pyc is still blocked - built-in defaults cannot be negated
        assert matcher.matches(str(tmp_path / "generated.pyc"))

    def test_echoignore_absent_no_crash(self, tmp_path: pathlib.Path) -> None:
        """IgnoreMatcher works fine if .echoignore does not exist."""
        assert not (tmp_path / ".echoignore").exists()
        _make_file(tmp_path, "src/main.py", "pass")
        matcher = _matcher(tmp_path)
        assert not matcher.matches(str(tmp_path / "src" / "main.py"))

    def test_md_then_not_readme_override(self, tmp_path: pathlib.Path) -> None:
        """Classic example from task spec: *.md in gitignore, !README.md in echoignore."""
        (tmp_path / ".gitignore").write_text("*.md\n", encoding="utf-8")
        (tmp_path / ".echoignore").write_text("!README.md\n", encoding="utf-8")
        _make_file(tmp_path, "README.md", "")
        _make_file(tmp_path, "CONTRIBUTING.md", "")
        _make_file(tmp_path, "main.py", "")

        matcher = _matcher(tmp_path)
        assert not matcher.matches(str(tmp_path / "README.md")), "README.md must be force-included"
        assert matcher.matches(str(tmp_path / "CONTRIBUTING.md")), "CONTRIBUTING.md still ignored"
        assert not matcher.matches(str(tmp_path / "main.py")), "main.py not ignored"


# ---------------------------------------------------------------------------
# (d) Path-traversal guard
# ---------------------------------------------------------------------------


class TestPathTraversalGuard:
    """is_within_workdir rejects paths outside the workdir root."""

    def test_traversal_etc_passwd_rejected(self, tmp_path: pathlib.Path) -> None:
        """../etc/passwd style traversal is rejected by is_within_workdir."""
        matcher = _matcher(tmp_path)
        traversal = str(tmp_path / ".." / "etc" / "passwd")
        assert not matcher.is_within_workdir(traversal)

    def test_absolute_path_outside_workdir_rejected(self, tmp_path: pathlib.Path) -> None:
        """An absolute path completely outside workdir is rejected."""
        matcher = _matcher(tmp_path)
        assert not matcher.is_within_workdir("/etc/shadow")
        assert not matcher.is_within_workdir("/tmp/outsider.txt")

    def test_path_inside_workdir_accepted(self, tmp_path: pathlib.Path) -> None:
        """A valid path inside the workdir is accepted."""
        _make_file(tmp_path, "safe/file.py", "pass")
        matcher = _matcher(tmp_path)
        assert matcher.is_within_workdir(str(tmp_path / "safe" / "file.py"))

    def test_workdir_root_itself_accepted(self, tmp_path: pathlib.Path) -> None:
        """The workdir root itself is accepted."""
        matcher = _matcher(tmp_path)
        assert matcher.is_within_workdir(str(tmp_path))

    def test_matches_treats_outside_paths_as_ignored(self, tmp_path: pathlib.Path) -> None:
        """matches() returns True (ignored) for any path outside workdir."""
        matcher = _matcher(tmp_path)
        assert matcher.matches("/etc/passwd")
        assert matcher.matches(str(tmp_path / ".." / "sibling" / "file.txt"))


# ---------------------------------------------------------------------------
# (e) reload() picks up new rules
# ---------------------------------------------------------------------------


class TestReload:
    """reload() recompiles specs from disk; changes take effect on next matches() call."""

    def test_reload_picks_up_echoignore_change(self, tmp_path: pathlib.Path) -> None:
        """After writing .echoignore and calling reload(), new patterns are active."""
        _make_file(tmp_path, "design.md", "")
        matcher = _matcher(tmp_path)

        # Initially not ignored
        assert not matcher.matches(str(tmp_path / "design.md"))

        # Add .echoignore rule
        (tmp_path / ".echoignore").write_text("design.md\n", encoding="utf-8")
        matcher.reload()

        # Now it should be ignored
        assert matcher.matches(str(tmp_path / "design.md"))

    def test_reload_picks_up_negation_change(self, tmp_path: pathlib.Path) -> None:
        """Adding a !negation to .echoignore and reloading force-includes the file."""
        (tmp_path / ".gitignore").write_text("*.txt\n", encoding="utf-8")
        _make_file(tmp_path, "notes.txt", "")
        matcher = _matcher(tmp_path)

        # Initially ignored by .gitignore
        assert matcher.matches(str(tmp_path / "notes.txt"))

        # Add negation in .echoignore
        (tmp_path / ".echoignore").write_text("!notes.txt\n", encoding="utf-8")
        matcher.reload()

        # Now force-included
        assert not matcher.matches(str(tmp_path / "notes.txt"))

    def test_reload_idempotent(self, tmp_path: pathlib.Path) -> None:
        """Calling reload() twice does not raise."""
        matcher = _matcher(tmp_path)
        matcher.reload()
        matcher.reload()


# ---------------------------------------------------------------------------
# (f) ECHOIGNORE_DEFAULT_TEMPLATE
# ---------------------------------------------------------------------------


def test_echoignore_default_template_is_string() -> None:
    """ECHOIGNORE_DEFAULT_TEMPLATE is a non-empty string."""
    assert isinstance(ECHOIGNORE_DEFAULT_TEMPLATE, str)
    assert len(ECHOIGNORE_DEFAULT_TEMPLATE) > 0


def test_echoignore_default_template_has_comment() -> None:
    """ECHOIGNORE_DEFAULT_TEMPLATE contains at least one comment line."""
    lines = ECHOIGNORE_DEFAULT_TEMPLATE.splitlines()
    comment_lines = [l for l in lines if l.startswith("#")]
    assert len(comment_lines) >= 1


def test_echoignore_default_template_mentions_echoignore() -> None:
    """Template references .echoignore in its content."""
    assert ".echoignore" in ECHOIGNORE_DEFAULT_TEMPLATE


# ---------------------------------------------------------------------------
# workdir property
# ---------------------------------------------------------------------------


def test_workdir_property_returns_resolved_path(tmp_path: pathlib.Path) -> None:
    """IgnoreMatcher.workdir returns the resolved absolute path."""
    matcher = _matcher(tmp_path)
    assert matcher.workdir == tmp_path.resolve()
    assert matcher.workdir.is_absolute()
