"""Restore deterministic git-commit mtimes for unchanged files so SwiftPM
incremental `.build` caches skip recompiling untouched modules.

Files modified relative to the merge base (PR) or previous push (`BEFORE`) keep
their fresh checkout mtime (`now`) so they are ALWAYS strictly newer than any
cached build product and never suffer stale-object skips.
"""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys


def git_bytes(*args: str) -> bytes:
    return subprocess.check_output(["git", *args])


def changed_files(event: str, before: str | None) -> set[str] | None:
    """Return paths changed in this event (to keep at fresh mtime), or None if unknown."""
    try:
        if event == "pull_request":
            parents = git_bytes("show", "-s", "--format=%P", "HEAD").decode().split()
            if len(parents) != 2:
                return None
            base = parents[0]
        elif event == "push" and before and set(before) != {"0"}:
            base = before
        else:
            return None
        raw = git_bytes("diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--")
    except subprocess.CalledProcessError:
        return None
    return {os.fsdecode(p) for p in raw.split(b"\0") if p}


def last_commit_mtimes(paths: set[str]) -> dict[str, int]:
    """Map each tracked path in `paths` to the Unix timestamp of its last commit."""
    remaining = set(paths)
    mtimes: dict[str, int] = {}
    if not remaining:
        return mtimes

    # Walk history once; record the first (most recent) commit timestamp per file.
    try:
        raw = git_bytes("log", "--format=%x00%ct", "--name-only", "-z")
    except subprocess.CalledProcessError:
        return {}

    current_ts: int | None = None
    tokens = raw.split(b"\0")
    i = 0
    while i < len(tokens) and remaining:
        tok = tokens[i]
        if tok == b"":
            # Preceding `%x00` before a timestamp header: next token is `<ts>\n<first-file>` or `<ts>`.
            i += 1
            if i >= len(tokens):
                break
            header = tokens[i]
            nl = header.find(b"\n")
            if nl >= 0:
                ts_bytes = header[:nl].strip()
                first_path = header[nl + 1 :].lstrip(b"\n")
            else:
                ts_bytes = header.strip()
                first_path = b""
            if ts_bytes.isdigit():
                current_ts = int(ts_bytes)
            if first_path and current_ts is not None:
                p = os.fsdecode(first_path)
                if p in remaining:
                    mtimes[p] = current_ts
                    remaining.remove(p)
        elif current_ts is not None:
            p = os.fsdecode(tok.lstrip(b"\n"))
            if p in remaining:
                mtimes[p] = current_ts
                remaining.remove(p)
        i += 1

    return mtimes


def restore(event: str, before: str | None) -> tuple[int, int]:
    """Restore mtimes for unchanged tracked files. Returns (restored_count, kept_fresh_count)."""
    changed = changed_files(event, before)
    if changed is None:
        return 0, 0

    tracked_raw = git_bytes("ls-files", "-z")
    tracked = {os.fsdecode(p) for p in tracked_raw.split(b"\0") if p}
    unchanged = tracked - changed
    mtimes = last_commit_mtimes(unchanged)

    restored = 0
    for rel, ts in mtimes.items():
        path = Path(rel)
        if path.is_file() and not path.is_symlink():
            os.utime(path, (ts, ts))
            restored += 1
    return restored, len(changed & tracked)


def main() -> int:
    event = os.environ.get("GITHUB_EVENT_NAME", "")
    before = os.environ.get("BEFORE")
    restored, fresh = restore(event, before)
    print(f"Restored mtimes for {restored} unchanged files (kept {fresh} changed files fresh).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
