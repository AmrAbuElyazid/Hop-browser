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

    def test_identical_content_gets_identical_mtime_and_changes_get_different_mtime(self):
        self.commit("Sources/A.swift", "let a = 1\n", 1_700_000_100)
        self.commit("Sources/B.swift", "let b = 1\n", 1_700_000_200)

        now = int(time.time())
        os.utime("Sources/A.swift", (now, now))
        os.utime("Sources/B.swift", (now, now))
        self.assertEqual(restore_mtimes.restore(), 2)
        mtime_a1 = int(Path("Sources/A.swift").stat().st_mtime)
        mtime_b1 = int(Path("Sources/B.swift").stat().st_mtime)
        self.assertLess(mtime_a1, now)
        self.assertLess(mtime_b1, now)

        # Modify B (keeping identical byte size); A stays unchanged.
        self.commit("Sources/B.swift", "let b = 2\n", 1_700_000_300)
        os.utime("Sources/A.swift", (now, now))
        os.utime("Sources/B.swift", (now, now))
        self.assertEqual(restore_mtimes.restore(), 2)
        self.assertEqual(int(Path("Sources/A.swift").stat().st_mtime), mtime_a1)
        self.assertNotEqual(int(Path("Sources/B.swift").stat().st_mtime), mtime_b1)

    def test_merge_conflict_resolution_never_collides_with_parent_mtime(self):
        # Regression test: F=v0 -> branch F=v2 (t=1500), main F=v1 (t=2000),
        # merge resolves F=v3 (t=3000), followed by unrelated commit G (t=4000).
        # Content-hashed mtime of v3 MUST differ from v1 even though git log
        # order has main's commit as the latest non-merge commit touching F.
        self.commit("Sources/F.swift", "v0\n", 1_700_001_000)
        subprocess.check_call(["git", "checkout", "-qb", "branch"])
        self.commit("Sources/F.swift", "v2\n", 1_700_001_500)
        subprocess.check_call(["git", "checkout", "-q", "main"])
        self.commit("Sources/F.swift", "v1\n", 1_700_002_000)

        restore_mtimes.restore()
        mtime_v1 = int(Path("Sources/F.swift").stat().st_mtime)

        res = subprocess.run(["git", "merge", "--no-commit", "--no-ff", "branch"], capture_output=True)
        self.assertNotEqual(res.returncode, 0)
        Path("Sources/F.swift").write_text("v3\n", encoding="utf-8")
        subprocess.check_call(["git", "add", "Sources/F.swift"])
        env = dict(os.environ, GIT_AUTHOR_DATE="1700003000 +0000", GIT_COMMITTER_DATE="1700003000 +0000")
        subprocess.check_call(["git", "commit", "-qm", "merge branch"], env=env)
        self.commit("Sources/G.swift", "g\n", 1_700_004_000)

        restore_mtimes.restore()
        mtime_v3 = int(Path("Sources/F.swift").stat().st_mtime)
        self.assertNotEqual(mtime_v3, mtime_v1)

    def test_works_on_shallow_depth_one_clone(self):
        self.commit("Sources/One.swift", "one\n", 1_700_000_100)
        self.commit("Sources/Two.swift", "two\n", 1_700_000_200)
        restore_mtimes.restore()
        expected = int(Path("Sources/One.swift").stat().st_mtime)

        shallow = Path(self.tmp.name) / "shallow"
        subprocess.check_call(["git", "clone", "-q", "--depth=1", Path.cwd().as_uri(), str(shallow)])
        os.chdir(shallow)
        self.assertEqual(restore_mtimes.restore(), 2)
        self.assertEqual(int(Path("Sources/One.swift").stat().st_mtime), expected)


if __name__ == "__main__":
    unittest.main()
