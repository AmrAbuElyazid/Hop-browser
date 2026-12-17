"""Validate that a PR title follows Hop's Conventional Commits guidelines."""

from __future__ import annotations

import os
import re
import sys

ALLOWED_TYPES = (
    "feat",
    "fix",
    "perf",
    "refactor",
    "docs",
    "test",
    "ci",
    "build",
    "chore",
    "revert",
    "release",
)

MAX_LENGTH = 72
MAX_REVERT_LENGTH = 90

CONVENTIONAL_RE = re.compile(
    r"^(?P<type>" + "|".join(ALLOWED_TYPES) + r")"
    r"(?:\((?P<scope>[a-z0-9][a-z0-9-]*)\))?"
    r"(?P<breaking>!)?: "
    r"(?P<summary>.+)$"
)
GITHUB_REVERT_RE = re.compile(r'^Revert ".+"$')
SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")


def validate(title: str) -> str | None:
    """Return an error message if `title` is invalid, or None if valid."""
    if not title or title != title.strip():
        return "PR title must not be empty or have leading/trailing whitespace."
    if "\n" in title or "\r" in title:
        return "PR title must be a single line."

    if GITHUB_REVERT_RE.fullmatch(title):
        if len(title) > MAX_REVERT_LENGTH:
            return f"Revert PR title is {len(title)} characters; keep it to {MAX_REVERT_LENGTH} or fewer."
        return None

    if len(title) > MAX_LENGTH:
        return f"PR title is {len(title)} characters; keep it to {MAX_LENGTH} or fewer."

    match = CONVENTIONAL_RE.match(title)
    if not match:
        types = ", ".join(ALLOWED_TYPES)
        return (
            f"PR title {title!r} must use Conventional Commits: "
            f"<type>(<optional-scope>): <imperative summary>. Allowed types: {types}."
        )

    kind = match.group("type")
    scope = match.group("scope")
    breaking = match.group("breaking")
    summary = match.group("summary")

    if summary.endswith("."):
        return "PR title summary must not end with a trailing period."

    if kind == "release":
        if scope or breaking or not SEMVER_RE.fullmatch(summary):
            return "Release PR titles must use exact format 'release: X.Y.Z' (e.g. 'release: 0.7.4')."
        return None

    if not re.match(r"^[a-z0-9]", summary):
        return (
            "PR title summary must start with a lowercase letter or digit "
            "(imperative mood, e.g. 'fix(find): refocus find field when already open')."
        )

    return None


def main(argv: list[str]) -> int:
    title = argv[1] if len(argv) > 1 else os.environ.get("PR_TITLE", "")
    error = validate(title)
    if error:
        print(f"::error::{error}", file=sys.stderr)
        print("See CONTRIBUTING.md#commits-and-pull-requests for examples.", file=sys.stderr)
        return 1
    print(f"PR title OK: {title}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
