"""Run with python3 -B -m unittest discover -s .github/ci."""

import unittest

import check_pr_title


class PRTitleValidation(unittest.TestCase):
    def test_valid_titles(self):
        valid = [
            "feat(library): search Library with Cmd+F",
            "fix(find): refocus find field when already open",
            "perf(sidebar): cache drag drop targets",
            "refactor(browser): split tab wake helpers",
            "docs: add commit, PR, and agent guidelines",
            "test(agent): verify socket start race on real threads",
            "ci: optimize pipeline caching, reuse, and Linux checks",
            "build: remove unsigned app bundle when signing fails",
            "chore: update issue templates",
            "revert(find): restore previous focus timing",
            'Revert "feat(library): search Library with Cmd+F"',
            "feat!: drop legacy session format",
            "feat(cli)!: rename flag to --allow-file",
            "release: 0.7.4",
            "fix: handle 404 responses cleanly",
        ]
        for title in valid:
            with self.subTest(title=title):
                self.assertIsNone(check_pr_title.validate(title))

    def test_invalid_titles(self):
        invalid = [
            "",
            "   ",
            "Add new feature",
            "CI: check scripts on Linux only",
            "feat: Uppercase summary",
            "fix(Sidebar): uppercase scope",
            "fix(bad_scope): underscore in scope",
            "fix: trailing period.",
            "unknown: unrecognized type",
            "feat:no space after colon",
            " feat: leading space",
            "feat: trailing space ",
            'Revert ""',
            'Revert "' + "a" * 85 + '"',
            "release: v0.7.4",
            "release(app): 0.7.4",
            "release!: 0.7.4",
            "release: 0.7",
            "feat: " + "a" * 70,
        ]
        for title in invalid:
            with self.subTest(title=title):
                self.assertIsNotNone(check_pr_title.validate(title))


if __name__ == "__main__":
    unittest.main()
