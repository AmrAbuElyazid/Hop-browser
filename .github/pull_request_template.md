<!--
Thanks! For anything bigger than a bug fix, link the issue or discussion where
the approach was agreed. See CONTRIBUTING.md.

PR title format (squash-merged onto main):
  <type>(<optional scope>): <imperative summary>
Examples:
  feat(library): search Library with Cmd+F
  fix(find): refocus find field when already open
  test(agent): verify socket startup race
  ci: skip optimized rebuild when PR already verified the tree
  release: 0.7.4
Types: feat, fix, perf, refactor, docs, test, ci, build, chore, revert, release
-->

## What and why

<!-- What this changes, and the problem it solves. "Fixes #123" closes the issue on merge. -->

## How it was tested

- [ ] `swift test` passes for Swift or fixture changes
- [ ] UI scripts: <!-- which ones, e.g. `Scripts/drive.sh Tests/UI/folders.hop`; or "not needed" and why -->
- [ ] Tried by hand in a debug build: <!-- what you did -->

## Screenshots or recording

<!-- For interface changes (`Scripts/snapshot.sh /tmp/shot.png` saves the window). Delete this section otherwise. -->

## Release note

<!--
One plain sentence for Releases/<version>.md and CHANGELOG.md in words someone using Hop would understand.
Write `None` for internal, CI, test, refactor, or docs-only changes.
-->

## Checklist

- [ ] PR title follows `<type>(<scope>): <imperative summary>` (see `CONTRIBUTING.md`)
- [ ] Updated the relevant guide in `Docs/` and listed any new network destinations in `README.md`
- [ ] Holds to [PLAN.md's ground rules](https://github.com/AmrAbuElyazid/Hop-browser/blob/main/PLAN.md#ground-rules): isolated content world, size-capped fetches, every new network destination listed, no telemetry
- [ ] No new dependencies, or agreed in an issue first
- [ ] `VERSION`, `Releases/` and `CHANGELOG.md` untouched (unless this is a `release:` PR)
- [ ] I wrote this or have the right to share it, under Hop's [MIT License](https://github.com/AmrAbuElyazid/Hop-browser/blob/main/LICENSE)
