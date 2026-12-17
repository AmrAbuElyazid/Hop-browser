"""Run with python3 -B -m unittest discover -s .github/ci."""

import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

import restore_mtimes


class RestoreMtimesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.tmp.name)
        subprocess.check_call(["git", "init", "-q", "-b", "main"])
        subprocess.check_call(["git", "config", "user.name", "Test"])
        subprocess.check_call(["git", "config", "user.email", "ci@example.invalid"])
        subprocess.check_call(["git", "config", "commit.gpgsign", "false"])

    def commit(self, path: str, content: str, timestamp: int) -> str:
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_text(content, encoding="utf-8")
        subprocess.check_call(["git", "add", path])
        env = dict(os.environ, GIT_AUTHOR_DATE=f"{timestamp} +0000", GIT_COMMITTER_DATE=f"{timestamp} +0000")
        subprocess.check_call(["git", "commit", "-qm", f"update {path}"], env=env)
        return subprocess.check_output(["git", "rev-parse", "HEAD"]).decode().strip()

    def test_push_restores_unchanged_and_keeps_changed_fresh(self):
        base = self.commit("Sources/Unchanged.swift", "let a = 1\n", 1_700_000_100)
        self.commit("Sources/Changed.swift", "let b = 2\n", 1_700_000_200)

        now = int(time.time())
        os.utime("Sources/Unchanged.swift", (now, now))
        os.utime("Sources/Changed.swift", (now, now))

        restored, fresh = restore_mtimes.restore("push", base)
        self.assertEqual(restored, 1)
        self.assertEqual(fresh, 1)
        self.assertEqual(int(Path("Sources/Unchanged.swift").stat().st_mtime), 1_700_000_100)
        self.assertEqual(int(Path("Sources/Changed.swift").stat().st_mtime), now)

    def test_pull_request_keeps_pr_modified_files_fresh_even_if_commit_is_older(self):
        self.commit("Sources/Base.swift", "let base = 1\n", 1_700_000_100)
        subprocess.check_call(["git", "checkout", "-qb", "feature"])
        # Branch commit dated BEFORE main's next commit.
        self.commit("Sources/Feature.swift", "let f = 1\n", 1_700_000_200)
        subprocess.check_call(["git", "checkout", "-q", "main"])
        self.commit("Sources/MainOnly.swift", "let m = 1\n", 1_700_000_500)
        env = dict(os.environ, GIT_AUTHOR_DATE="1700000600 +0000", GIT_COMMITTER_DATE="1700000600 +0000")
        subprocess.check_call(["git", "merge", "--no-ff", "-qm", "merge feature", "feature"], env=env)

        now = int(time.time())
        for rel in ("Sources/Base.swift", "Sources/MainOnly.swift", "Sources/Feature.swift"):
            os.utime(rel, (now, now))

        restored, fresh = restore_mtimes.restore("pull_request", None)
        self.assertEqual(restored, 2)
        self.assertEqual(fresh, 1)
        self.assertEqual(int(Path("Sources/Base.swift").stat().st_mtime), 1_700_000_100)
        self.assertEqual(int(Path("Sources/MainOnly.swift").stat().st_mtime), 1_700_000_500)
        # Critical soundness guarantee: PR-changed file stays at `now`, never rolled back!
        self.assertEqual(int(Path("Sources/Feature.swift").stat().st_mtime), now)

    def test_unknown_event_is_safe_noop(self):
        self.commit("Sources/A.swift", "let a = 1\n", 1_700_000_100)
        now = int(time.time())
        os.utime("Sources/A.swift", (now, now))
        restored, fresh = restore_mtimes.restore("workflow_dispatch", None)
        self.assertEqual((restored, fresh), (0, 0))
        self.assertEqual(int(Path("Sources/A.swift").stat().st_mtime), now)


if __name__ == "__main__":
    unittest.main()
