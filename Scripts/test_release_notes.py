"""Run with python3 -B -m unittest discover -s Scripts."""

from pathlib import Path
import unittest

import release_notes

REPO = "AmrAbuElyazid/Hop-browser"
ROOT = Path(__file__).resolve().parent.parent


class ExtractTests(unittest.TestCase):
    def test_unwraps_bullets_rewrites_relative_links_and_appends_compare(self):
        changelog = """# Changelog

## [0.7.1] - 2026-12-16

### Added
- **Pinned tabs:** First line wrapped
  onto a second line.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#17](https://github.com/AmrAbuElyazid/Hop-browser/pull/17)
- **License:** Open source under the [MIT License](LICENSE) and [guide](./Docs/Guide.md).
  Keep `[inline](LICENSE)` untouched and [anchors](#top) untouched.

### Fixed
* Star bullet wrapped
  across lines.

```sh
echo "keep
  newlines"
```

    indented code
    stays separate

## [0.7.0] - 2026-12-16

### Added
- Older item.

[0.7.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.6.3...v0.7.0
"""
        extracted = release_notes.extract_section(changelog, "0.7.1", REPO)
        self.assertTrue(extracted.startswith("### Added\n"))
        self.assertIn(
            "- **Pinned tabs:** First line wrapped onto a second line. "
            "by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#17](https://github.com/AmrAbuElyazid/Hop-browser/pull/17)\n",
            extracted,
        )
        self.assertIn(
            "[MIT License](https://github.com/AmrAbuElyazid/Hop-browser/blob/v0.7.1/LICENSE)",
            extracted,
        )
        self.assertIn(
            "[guide](https://github.com/AmrAbuElyazid/Hop-browser/blob/v0.7.1/Docs/Guide.md)",
            extracted,
        )
        self.assertIn("`[inline](LICENSE)`", extracted)
        self.assertIn("[anchors](#top)", extracted)
        self.assertIn("* Star bullet wrapped across lines.\n", extracted)
        self.assertIn('```sh\necho "keep\n  newlines"\n```', extracted)
        self.assertIn("    indented code\n    stays separate", extracted)
        self.assertNotIn("Older item", extracted)
        self.assertTrue(
            extracted.endswith(
                "\n\n**Full Changelog**: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.0...v0.7.1\n"
            )
        )

    def test_extracts_every_tagged_version_in_real_changelog(self):
        changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
        versions = [
            m.group(1)
            for line in changelog.splitlines()
            if (m := release_notes.HEADING_RE.match(line))
        ]
        self.assertGreaterEqual(len(versions), 25)
        for ver in versions:
            with self.subTest(version=ver):
                notes = release_notes.extract_section(changelog, ver, REPO)
                self.assertTrue(notes.strip())
                self.assertFalse(notes.startswith("\n"))

        notes_071 = release_notes.extract_section(changelog, "0.7.1", REPO)
        self.assertIn(
            "https://github.com/AmrAbuElyazid/Hop-browser/blob/v0.7.1/LICENSE",
            notes_071,
        )
        self.assertNotIn("(LICENSE)", notes_071)
        self.assertIn("compare/v0.7.0...v0.7.1", notes_071)

        oldest = release_notes.extract_section(changelog, "0.2.0", REPO)
        self.assertIn("### Added", oldest)
        self.assertNotIn("The first version", oldest)
        self.assertIn("releases/tag/v0.2.0", oldest)

    def test_missing_or_empty_section_raises(self):
        with self.assertRaises(ValueError):
            release_notes.extract_section("# Changelog\n\n## [0.7.0] - 2026-12-16\n\n- Hi\n", "0.7.1", REPO)
        with self.assertRaises(ValueError):
            release_notes.extract_section("# Changelog\n\n## [0.7.1] - 2026-12-16\n\n## [0.7.0] - 2026-12-16\n", "0.7.1", REPO)


class DraftTests(unittest.TestCase):
    def test_parse_pr_release_note(self):
        self.assertEqual(
            release_notes.parse_pr_release_note(
                "## What\nStuff\n\n## Release note\n\n<!-- hint -->\n- Copy URLs faster.\n\n## Checklist\n"
            ),
            "Copy URLs faster.",
        )
        self.assertIsNone(release_notes.parse_pr_release_note("## Release note\n\nNone.\n"))
        self.assertIsNone(release_notes.parse_pr_release_note("## Release note\n\nNone. CI and contributor documentation only.\n"))
        self.assertIsNone(release_notes.parse_pr_release_note("## Release note\n\n<!-- comment -->\nN/A\n"))
        self.assertEqual(
            release_notes.parse_pr_release_note("## Release note\n\nNo longer crashes when closing a tab.\n"),
            "No longer crashes when closing a tab.",
        )
        self.assertEqual(release_notes.parse_pr_release_note("## What\nNo section\n"), "")

    def test_classify_pr_supports_conventional_commits_labels_and_legacy_titles(self):
        self.assertEqual(release_notes.classify_pr("feat(library): search Library with Cmd+F", "", []), "Added")
        self.assertEqual(release_notes.classify_pr("feat!: change default shortcut", "", []), "Added")
        self.assertEqual(release_notes.classify_pr("fix(find): refocus field when already open", "", []), "Fixed")
        self.assertEqual(release_notes.classify_pr("perf(sidebar): cache drop targets", "", []), "Changed")
        self.assertEqual(release_notes.classify_pr("build: remove unsigned app on signing failure", "", []), "Changed")
        self.assertEqual(release_notes.classify_pr("Find: fix focus when find bar is open", "", []), "Fixed")
        self.assertEqual(release_notes.classify_pr("Sidebar: add folder collapse button", "", []), "Added")
        self.assertEqual(
            release_notes.classify_pr("fix(agent): tighten socket permissions", "", ["security"]),
            "Security",
        )
        # Legacy non-conventional title falls back to release note lead verb.
        self.assertEqual(
            release_notes.classify_pr("Move updates", "Fixed Command-W in split view.", []),
            "Fixed",
        )

    def test_build_drafts_skips_none_and_release_prs_and_inserts_into_changelog(self):
        pulls = [
            {
                "number": 21,
                "title": "Skip macOS for docs",
                "body": "## Release note\n\nNone.\n",
                "author": {"login": "AmrAbuElyazid"},
                "labels": [],
                "url": f"https://github.com/{REPO}/pull/21",
            },
            {
                "number": 24,
                "title": "Add GitHub Releases updater",
                "body": "## Release note\n\nHop now checks GitHub Releases for updates.\n",
                "author": {"login": "AmrAbuElyazid"},
                "labels": [{"name": "enhancement"}],
                "url": f"https://github.com/{REPO}/pull/24",
            },
            {
                "number": 25,
                "title": "Fix tab close shortcut",
                "body": "## Release note\n\nFixed Command-W in split view.\n",
                "author": {"login": "ahmed-hassan19"},
                "labels": [{"name": "bug"}],
                "url": f"https://github.com/{REPO}/pull/25",
            },
            {
                "number": 26,
                "title": "Release Hop 0.7.2",
                "body": "## Release note\n\nSomething\n",
                "author": {"login": "AmrAbuElyazid"},
                "labels": [],
                "url": f"https://github.com/{REPO}/pull/26",
            },
            {
                "number": 27,
                "title": "release: 0.7.3",
                "body": "## Release note\n\nSomething else\n",
                "author": {"login": "AmrAbuElyazid"},
                "labels": [],
                "url": f"https://github.com/{REPO}/pull/27",
            },
            {
                "number": 35,
                "title": "release.sh: name GitHub releases after the tag alone",
                "body": "## Release note\n\nGitHub release titles now use the version tag.\n",
                "author": {"login": "AmrAbuElyazid"},
                "labels": [],
                "url": f"https://github.com/{REPO}/pull/35",
            },
        ]
        section, sparkle, ref = release_notes.build_drafts("0.7.2", REPO, "v0.7.1", pulls, "2026-12-17")
        self.assertIn("## [0.7.2] - 2026-12-17", section)
        self.assertIn("### Added\n- Hop now checks GitHub Releases for updates.", section)
        self.assertIn("### Changed\n- GitHub release titles now use the version tag.", section)
        self.assertIn("### Fixed\n- Fixed Command-W in split view.", section)
        self.assertIn("by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#25]", section)
        self.assertIn("in [#35]", section)
        self.assertNotIn("#21", section)
        self.assertNotIn("#26", section)
        self.assertNotIn("#27", section)
        self.assertEqual(
            sparkle,
            "- Hop now checks GitHub Releases for updates.\n"
            "- Fixed Command-W in split view.\n"
            "- GitHub release titles now use the version tag.\n",
        )
        self.assertEqual(ref, f"[0.7.2]: https://github.com/{REPO}/compare/v0.7.1...v0.7.2")

        existing = (
            "# Changelog\n\n"
            "## [0.7.1] - 2026-12-16\n\n### Added\n- Old\n\n"
            "[0.7.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.0...v0.7.1\n"
        )
        updated = release_notes.insert_into_changelog(existing, "0.7.2", section, ref)
        self.assertLess(updated.index("## [0.7.2]"), updated.index("## [0.7.1]"))
        self.assertLess(updated.index("[0.7.2]:"), updated.index("[0.7.1]:"))
        # Round-trip: extracted release notes from the freshly inserted changelog work cleanly.
        extracted = release_notes.extract_section(updated, "0.7.2", REPO)
        self.assertIn("Hop now checks GitHub Releases for updates.", extracted)
        self.assertIn("compare/v0.7.1...v0.7.2", extracted)


if __name__ == "__main__":
    unittest.main()
