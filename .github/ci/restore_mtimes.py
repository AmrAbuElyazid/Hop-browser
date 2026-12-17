"""Restore deterministic content-hashed mtimes for tracked files so SwiftPM
incremental `.build` caches skip recompiling unchanged modules across runners.

Each tracked file's mtime is derived purely from its Git blob SHA (via
`git ls-files -s -z`) mapped into a fixed past window (2000-01-01 .. ~2022-03).
Because SwiftPM (`llbuild` / `swift-driver`) recompiles whenever a file's
mtime differs from the recorded build database value, identical blob content
always hits the cache while any changed content gets a different mtime—even
across merge commits, rebases, force-pushes, or stale caches—with no git
history walk and no full clone required.
"""

from __future__ import annotations

import os
from pathlib import Path
import subprocess

BASE_EPOCH = 946_684_800  # 2000-01-01T00:00:00Z
EPOCH_SPAN = 700_000_000  # ~22.2 years (stays strictly in the past)


def mtime_for_blob(blob_sha: str) -> int:
    """Deterministically map a Git blob SHA hex string to a past Unix timestamp."""
    return BASE_EPOCH + (int(blob_sha[:12], 16) % EPOCH_SPAN)


def tracked_blobs() -> list[tuple[str, str]]:
    """Return `(relative_path, blob_sha)` pairs from the Git index."""
    raw = subprocess.check_output(["git", "ls-files", "-s", "-z"])
    entries: list[tuple[str, str]] = []
    for item in raw.split(b"\0"):
        if not item:
            continue
        meta, path_bytes = item.split(b"\t", 1)
        parts = meta.decode("ascii").split()
        if len(parts) >= 2:
            entries.append((os.fsdecode(path_bytes), parts[1]))
    return entries


def restore() -> int:
    """Set deterministic content-based mtimes on all tracked regular files."""
    restored = 0
    for rel, blob_sha in tracked_blobs():
        path = Path(rel)
        if path.is_file() and not path.is_symlink():
            ts = mtime_for_blob(blob_sha)
            os.utime(path, (ts, ts))
            restored += 1
    return restored


def main() -> int:
    count = restore()
    print(f"Restored content-hashed mtimes for {count} tracked files.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
