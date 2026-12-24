"""Run with python3 -B -m unittest discover -s .github/ci."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import plan


class Selection(unittest.TestCase):
    def test_paths(self):
        cases = {
            "skip": ["README.md", "CHANGELOG.md", "CONTRIBUTING.md", "AGENTS.md", "Docs/Releasing.md",
                     ".github/pull_request_template.md", ".github/assets/a.png", "Tests/UI/zoom.hop",
                     "Scripts/release.sh", "Scripts/release_notes.py", "Scripts/test_release_notes.py",
                     "Scripts/drive.sh", "Scripts/drive-vm.sh", "Scripts/snapshot.sh",
                     "Scripts/test-update.sh",
                     "Scripts/bench-json.sh", "Scripts/bench-json/main.swift",
                     ".github/workflows/pr-title.yml",
                     ".github/ci/check_pr_title.py", ".github/ci/test_check_pr_title.py",
                     ".github/ci/check_hop_scripts.py", ".github/ci/test_check_hop_scripts.py"],
            "release": ["VERSION", "Releases/0.8.0.md"],
            "tests": ["Tests/Fixtures/a.pdf", "Tests/HopTests/Unit.swift",
                      "Tests/HopJSONTests/JSONViewerTests.swift", "Tests/HopCLITests/HopCLITests.swift"],
            "source": ["Sources/Hop/main.swift", "Sources/HopCLI/with spaces\nline2.swift"],
            "full": ["Package.resolved", "Package.swift", "LICENSE", "THIRD_PARTY_NOTICES.md",
                     "Resources/Info.plist", "Scripts/build.sh", "Scripts/new-helper.sh",
                     ".github/workflows/ci.yml", ".github/ci/restore_mtimes.py", "unrecognized"],
        }
        paths = []
        for expected, files in cases.items():
            for path in files:
                self.assertEqual(plan.scope([path]), expected, path)
            paths.extend(files)
            self.assertEqual(plan.scope(paths), expected)
            self.assertEqual(plan.scope(reversed(paths)), expected)

    def test_isolated_test_target_filter_only_uses_declared_targets(self):
        declared = (
            ("Tests/HopJSONTests/", "HopJSONTests"),
            ("Tests/HopAgentTests/", "HopAgentTests"),
            ("Tests/HopCLITests/", "HopCLITests"),
        )
        self.assertEqual(
            plan.test_filter_for("tests", ["Tests/HopJSONTests/JSONViewerTests.swift", "README.md"], declared),
            "HopJSONTests",
        )
        self.assertEqual(
            plan.test_filter_for("tests", ["Tests/HopAgentTests/AgentSocketTests.swift", "Tests/UI/foo.hop"], declared),
            "HopAgentTests",
        )
        self.assertEqual(
            plan.test_filter_for("tests", ["Tests/HopCLITests/HopCLITests.swift"], declared),
            "HopCLITests",
        )
        # Undeclared target directory must fall back to unfiltered.
        self.assertEqual(
            plan.test_filter_for("tests", ["Tests/HopJSONTests/a.swift"], (("Tests/HopAgentTests/", "HopAgentTests"),)),
            "",
        )
        # Mixed targets, HopTests, fixtures, or source changes run the full suite.
        self.assertEqual(
            plan.test_filter_for("tests", ["Tests/HopJSONTests/a.swift", "Tests/HopAgentTests/b.swift"], declared),
            "",
        )
        self.assertEqual(plan.test_filter_for("tests", ["Tests/HopTests/ModelTests.swift"], declared), "")
        self.assertEqual(plan.test_filter_for("tests", ["Tests/Fixtures/a.pdf"], declared), "")
        self.assertEqual(plan.test_filter_for("source", ["Tests/HopJSONTests/a.swift", "Sources/HopJSON/x.swift"], declared), "")

    def test_package_swift_discovery_excludes_hop_tests(self):
        if not Path("Package.swift").is_file():
            self.skipTest("Package.swift not present in cwd")
        targets = plan.isolated_test_targets()
        names = [name for _, name in targets]
        self.assertIn("HopAgentTests", names)
        self.assertNotIn("HopTests", names)

    def test_main_push_and_non_main_pr_never_emit_test_filter(self):
        with patch("plan.changes", return_value=("base", ["Tests/HopAgentTests/AgentSocketTests.swift"])), \
             patch("plan.isolated_test_targets", return_value=(("Tests/HopAgentTests/", "HopAgentTests"),)), \
             patch("plan.reusable_pr_checks", return_value=(False, False)):
            pr_main = plan.plan("pull_request", "head", None, base_ref="main")
            self.assertEqual(pr_main["test_filter"], "HopAgentTests")

            pr_stacked = plan.plan("pull_request", "head", None, base_ref="feat/base")
            self.assertEqual(pr_stacked["test_filter"], "")

            push_main = plan.plan("push", None, "base")
            self.assertEqual(push_main["test_filter"], "")

    def test_manual_and_unknown_comparisons_get_all_checks(self):
        for event in ("workflow_dispatch", "push", "pull_request"):
            with self.subTest(event=event):
                checks = plan.plan(event, None, None)
                self.assertEqual(checks["scope"], "full")
                self.assertTrue(checks["test"])
                self.assertEqual(checks["optimize"], event == "push")
                self.assertEqual(checks["test_filter"], "")

    @patch("plan.changes", side_effect=subprocess.CalledProcessError(128, "git diff"))
    @patch("plan.reusable_pr_checks")
    def test_failed_diff_is_never_reused(self, reused, changes):
        checks = plan.plan("push", None, "missing")
        self.assertEqual(checks["scope"], "full")
        self.assertTrue(checks["test"] and checks["optimize"])
        reused.assert_not_called()

    @patch("plan.reusable_pr_checks")
    @patch("plan.changes")
    def test_main_reuses_tests_and_optimized_builds_when_verified(self, changes, reused):
        for path, base_optimize in [("README.md", False), ("Tests/a", False), ("Sources/a", True), ("LICENSE", True)]:
            changes.return_value = ("base", [path])
            for reuse_test, reuse_opt in [(False, False), (True, False), (True, True)]:
                reused.return_value = (reuse_test, reuse_opt)
                checks = plan.plan("push", None, "base")
                self.assertEqual(checks["test"], path != "README.md" and not reuse_test)
                self.assertEqual(checks["optimize"], base_optimize and not reuse_opt)


class Checkout(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(temp.name)
        plan.git("init", "-q", "-b", "main", "origin")
        os.chdir("origin")
        plan.git("config", "user.name", "Test")
        plan.git("config", "user.email", "ci@example.invalid")
        plan.git("config", "commit.gpgsign", "false")
        self.base = self.commit("VERSION", "0.9.0\n")

    def commit(self, path, data):
        Path(path).parent.mkdir(parents=True, exist_ok=True)
        Path(path).write_text(data)
        plan.git("add", "-A")
        plan.git("commit", "-qm", "change")
        return plan.git("rev-parse", "HEAD").strip()

    def test_docs_pr_with_outdated_event_base_in_shallow_checkout(self):
        # PR #20 branched before #21 changed the workflow. GitHub merged
        # against the newer main, leaving the event's base out of the clone.
        plan.git("checkout", "-qb", "changelog")
        head = self.commit("CHANGELOG.md", "notes")
        plan.git("checkout", "-q", "main")
        self.commit(".github/workflows/ci.yml", "new workflow")
        plan.git("merge", "--no-ff", "-qm", "merge", "changelog")
        plan.git("clone", "-q", "--depth=2", Path.cwd().as_uri(), "../shallow")
        os.chdir("../shallow")
        self.assertNotIn(self.base, plan.git("rev-list", "HEAD").split())
        checks = plan.plan("pull_request", head, self.base, base_ref="main")
        self.assertEqual(checks["scope"], "skip")
        self.assertFalse(checks["test"] or checks["optimize"])
        self.assertEqual(plan.plan("pull_request", "wrong-head", self.base, base_ref="main")["scope"], "full")

    def test_later_doc_commit_does_not_hide_earlier_source_change(self):
        plan.git("checkout", "-qb", "feature")
        self.commit("Sources/App.swift", "code")
        head = self.commit("Docs/Guide.md", "guide")
        plan.git("checkout", "-q", "main")
        plan.git("merge", "--no-ff", "-qm", "merge", "feature")
        checks = plan.plan("pull_request", head, None, base_ref="main")
        self.assertEqual(checks["scope"], "source")
        self.assertTrue(checks["test"])
        self.assertFalse(checks["optimize"])

    def test_push_includes_earlier_commits_and_both_sides_of_rename(self):
        first = self.commit("Sources/Old.swift", "code")
        self.commit("Docs/More.md", "text")
        self.assertEqual(plan.scope(plan.changes("push", None, self.base)[1]), "source")
        Path("Sources/Old.swift").rename("Docs/Old.md")
        self.commit("README.md", "text")
        self.assertEqual(plan.scope(plan.changes("push", None, first)[1]), "source")

    def test_release_metadata(self):
        notes = "Releases/0.10.0.md"
        self.commit(notes, "Notes")
        self.commit("VERSION", "0.10.0\n")
        checks = plan.plan("push", None, self.base)
        self.assertEqual(checks["scope"], "release")
        self.assertFalse(checks["test"] or checks["optimize"])
        for value in ("0.10", "v0.10.0", "0.10.0\n0.11.0", "0.9.0", "0.8.1"):
            Path("VERSION").write_text(value)
            with self.assertRaises(ValueError):
                plan.check_release(self.base, ["VERSION"])
        Path("VERSION").write_text("0.10.0")
        Path(notes).write_text("   \n")
        with self.assertRaises(ValueError):
            plan.check_release(self.base, [notes])
        Path(notes).unlink()
        with self.assertRaisesRegex(ValueError, "Missing or empty"):
            plan.check_release(self.base, ["VERSION", "Sources/Code.swift"])


class Reuse(unittest.TestCase):
    def test_only_passing_checks_on_the_merged_tree_count(self):
        pr = {"base": {"ref": "main"}, "head": {"sha": "tip"}, "merged_at": "today"}
        run = {"id": 8, "run_attempt": 2, "head_sha": "tip", "event": "pull_request", "conclusion": "success"}
        step = {"name": "Unit tests (tree)", "conclusion": "success"}
        job = {"name": "Test and build", "conclusion": "success", "steps": [step]}

        def verified(tree="tree", full=False, test_filter=""):
            responses = [[pr], {"workflow_runs": [run]}, {"jobs": [job]}]
            with patch("plan.api", side_effect=responses) as api:
                result = plan.reusable_pr_checks("merged", tree, full, test_filter)
                if any(result):
                    api.assert_called_with("actions/runs/8/attempts/2/jobs")
                return result

        self.assertEqual(verified(), (True, False))
        self.assertEqual(verified("different-tree"), (False, False))
        self.assertEqual(verified(full=True), (False, False))
        job["steps"].append({"name": "Package debug app", "conclusion": "success"})
        self.assertEqual(verified(full=True), (True, False))
        job["steps"].append({"name": "Check optimized build (tree)", "conclusion": "success"})
        self.assertEqual(verified(full=True), (True, True))

        # Filtered test run can satisfy the same filter, never an unfiltered request.
        filtered_step = {"name": "Unit tests (tree, HopAgentTests)", "conclusion": "success"}
        with patch.dict(job, {"steps": [filtered_step]}):
            self.assertEqual(verified(test_filter="HopAgentTests"), (True, False))
            self.assertEqual(verified(test_filter=""), (False, False))

        for item, key, value in [(pr, "merged_at", None), (pr["base"], "ref", "other"),
                                 (run, "head_sha", "other"), (run, "event", "push"),
                                 (run, "conclusion", "failure"), (job, "conclusion", "skipped"),
                                 (step, "conclusion", "skipped"), (step, "name", "Unit tests")]:
            with patch.dict(item, {key: value}):
                self.assertEqual(verified(), (False, False))

    def test_missing_evidence_runs_checks(self):
        for response in ([], {}, None, subprocess.TimeoutExpired("gh", 8), OSError()):
            with patch("plan.api", side_effect=[response]):
                self.assertEqual(plan.reusable_pr_checks("merged", "tree", False), (False, False))
