"""Select Hop's CI checks from the checked-out tree. Runs on Linux before any Mac."""

import json
import os
from pathlib import Path
import re
import subprocess


def git(*args):
    # Decode without normalizing newlines in file names.
    return os.fsdecode(subprocess.check_output(["git", *args]))


def changes(event, head, before):
    if event == "pull_request":
        # GitHub can rebuild the merge ref on a newer base than the event's
        # base.sha. Only the actual merge parents are in a depth-two clone.
        parents = git("show", "-s", "--format=%P", "HEAD").split()
        if len(parents) != 2 or parents[1] != head:
            return None, []
        base = parents[0]
    elif event == "push" and before:
        base = before  # The push may contain several commits.
    else:
        return None, []

    # Count a move out of Sources as a deletion, even if it ends up in Docs.
    paths = git("diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--")
    return base, paths.split("\0")[:-1]


# Files the Mac job never runs: releasing, the UI driver and its snapshots,
# the update test, the JSON benchmark, and Linux-only CI helpers/workflows.
# Changing them needs no Mac. The Linux job checks that the shell scripts parse
# and pass shellcheck, validates `.hop` scripts and `Info.plist`, and runs all
# Python helper tests on every run. Only build.sh packages the app, so it and
# any script not named here get every check.
LINUX_ONLY_SCRIPTS = {
    "Scripts/release.sh", "Scripts/release_notes.py", "Scripts/test_release_notes.py",
    "Scripts/drive.sh", "Scripts/drive-vm.sh", "Scripts/snapshot.sh", "Scripts/test-update.sh",
    "Scripts/bench-json.sh", "Scripts/bench-json/main.swift",
    ".github/workflows/pr-title.yml",
    ".github/ci/check_pr_title.py", ".github/ci/test_check_pr_title.py",
    ".github/ci/check_hop_scripts.py", ".github/ci/test_check_hop_scripts.py",
}

TEST_TARGET_RE = re.compile(
    r'\.testTarget\(\s*name:\s*"([^"]+)"[^)]*?path:\s*"([^"]+)"',
    re.S,
)


def isolated_test_targets(manifest_path=Path("Package.swift")):
    """Discover non-HopTests `.testTarget` directories directly from Package.swift
    so we never filter `swift test` to a target that does not exist."""
    if not manifest_path.is_file():
        return ()
    text = manifest_path.read_text(encoding="utf-8")
    targets = []
    for name, rel_path in TEST_TARGET_RE.findall(text):
        if name == "HopTests":
            continue
        prefix = rel_path.rstrip("/") + "/"
        targets.append((prefix, name))
    return tuple(targets)


def scope(paths):
    result = "skip"
    for path in paths:
        if path in {"README.md", "CHANGELOG.md", "CONTRIBUTING.md", "PLAN.md", "SECURITY.md",
                    "AGENTS.md", ".github/pull_request_template.md", ".github/CODEOWNERS"}:
            continue
        if path in LINUX_ONLY_SCRIPTS:
            continue
        if path.startswith(("Docs/", ".github/assets/", ".github/ISSUE_TEMPLATE/")):
            continue
        if path.startswith("Tests/UI/") and path.endswith(".hop"):
            continue  # The UI driver needs a real screen; Linux validates syntax.
        if path == "VERSION" or (path.startswith("Releases/") and path.endswith(".md")):
            if result == "skip":
                result = "release"
        elif path.startswith("Tests/"):
            if result != "source":
                result = "tests"
        elif path.startswith("Sources/"):
            result = "source"
        else:
            return "full"  # Packaging, licences, CI and unknown inputs.
    return result


def test_filter_for(selected, paths, targets=None):
    """When only one isolated SwiftPM test target changed, filter `swift test` to it.
    Callers only invoke this on pull requests targeting `main` so coalesced `main`
    pushes always run the full suite."""
    if selected != "tests":
        return ""
    if targets is None:
        targets = isolated_test_targets()
    if not targets:
        return ""
    matched = set()
    for path in paths:
        if not path.startswith("Tests/") or (path.startswith("Tests/UI/") and path.endswith(".hop")):
            continue
        target = next((name for prefix, name in targets if path.startswith(prefix)), None)
        if target is None:
            return ""
        matched.add(target)
    return next(iter(matched)) if len(matched) == 1 else ""


def unit_test_step_name(tree, test_filter):
    return f"Unit tests ({tree}, {test_filter})" if test_filter else f"Unit tests ({tree})"


def version(value):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", value):
        raise ValueError("Use major.minor.patch for VERSION and release note filenames")
    return tuple(map(int, value.split(".")))


def check_release(base, paths):
    notes = {Path(p) for p in paths if p.startswith("Releases/") and p.endswith(".md")}
    if "VERSION" in paths:
        current = Path("VERSION").read_text().removesuffix("\n")
        if version(current) <= version(git("show", f"{base}:VERSION").strip()):
            raise ValueError("VERSION must increase")
        notes.add(Path(f"Releases/{current}.md"))
    for path in notes:
        version(path.stem)
        if not path.is_file() or not path.read_text().strip():
            raise ValueError(f"Missing or empty release notes in {path}")


def api(path):
    endpoint = f"repos/{os.environ['GITHUB_REPOSITORY']}/{path}"
    return json.loads(subprocess.check_output(["gh", "api", endpoint], timeout=8))


def reusable_pr_checks(commit, tree, full, test_filter=""):
    """Return `(reuse_test, reuse_optimize)` when a single merged PR's passing run
    verified the exact same Git tree (and step scope) on `Test and build`.

    Note: on `push` to `main`, reusing a filtered PR run is only safe because
    `push_filter` must equal the PR's exact single-target filter on the exact
    merged tree, and skipped jobs never enter `ci-main-test` (so a reused
    filtered merge can never displace an earlier pending full test run)."""
    # A squash, rebase or merge can change the commit ID. Require the actual
    # tree recorded by a passing unit test step, never just a green workflow.
    try:
        pulls = api(f"commits/{commit}/pulls")
        heads = [p["head"]["sha"] for p in pulls if p["merged_at"] and p["base"]["ref"] == "main"]
        if len(heads) != 1:
            return False, False
        head = heads[0]
        runs = api(f"actions/workflows/ci.yml/runs?event=pull_request&head_sha={head}&per_page=1")
        run = runs["workflow_runs"][0]
        if run["head_sha"] != head or run["event"] != "pull_request" or run["conclusion"] != "success":
            return False, False
        jobs = api(f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs")
        expected_test = unit_test_step_name(tree, test_filter)
        unfiltered_test = unit_test_step_name(tree, "")
        for job in jobs["jobs"]:
            if job["name"] == "Test and build" and job["conclusion"] == "success":
                passed = {s["name"] for s in job["steps"] if s["conclusion"] == "success"}
                # An unfiltered passing run also satisfies a filtered request on the same tree.
                tests_ok = expected_test in passed or unfiltered_test in passed
                reuse_test = tests_ok and (not full or "Package debug app" in passed)
                # Accepting the legacy untreed "Check optimized build" name is sound
                # because `unfiltered_test in passed` already proves this job ran on `tree`.
                reuse_optimize = (
                    unfiltered_test in passed
                    and (f"Check optimized build ({tree})" in passed or "Check optimized build" in passed)
                )
                return reuse_test, reuse_optimize
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, IndexError, TypeError):
        return False, False  # No evidence, including API or permission failures.
    return False, False


def plan(event, head, before, base_ref=None):
    tree = git("rev-parse", "HEAD^{tree}").strip()
    try:
        base, paths = changes(event, head, before)
    except subprocess.CalledProcessError:
        base, paths = None, []
    selected = scope(paths) if base else "full"
    if base:
        check_release(base, paths)

    # Filter only on PRs targeting main so coalesced main pushes always run all tests.
    allow_filter = bool(base) and event == "pull_request" and base_ref == "main"
    test_filter = test_filter_for(selected, paths) if allow_filter else ""
    test = selected in ("tests", "source", "full")
    optimize = event == "push" and selected in ("source", "full")
    if event == "push" and base and (test or optimize):
        commit = git("rev-parse", "HEAD").strip()
        # A merged single-target test PR may have run with a target filter on its PR;
        # allow reusing that exact filter only when this push changed that same target alone.
        push_filter = test_filter_for(selected, paths)
        reuse_test, reuse_optimize = reusable_pr_checks(commit, tree, selected == "full", push_filter)
        if test:
            test = not reuse_test
        if optimize:
            optimize = not reuse_optimize
    test_step = unit_test_step_name(tree, test_filter)
    return dict(
        scope=selected,
        tree=tree,
        test=test,
        optimize=optimize,
        test_filter=test_filter,
        test_step=test_step,
    )


if __name__ == "__main__":
    try:
        result = plan(
            os.environ["GITHUB_EVENT_NAME"],
            os.getenv("PR_HEAD"),
            os.getenv("BEFORE"),
            os.getenv("PR_BASE_REF"),
        )
    except (OSError, ValueError) as error:
        raise SystemExit(str(error)) from error
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for key, value in result.items():
            formatted = str(value).lower() if isinstance(value, bool) else str(value)
            print(f"{key}={formatted}", file=output)
    print(f"Check scope: {result['scope']}")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"### Check scope · {result['scope']}", file=summary)
        if result["scope"] == "release":
            print("Release metadata passed validation on Linux.", file=summary)
        elif result["scope"] == "skip":
            print("No changes requiring a Mac.", file=summary)
        elif result["test"]:
            if result["test_filter"]:
                print(f"Running filtered unit tests (`{result['test_filter']}`) on macOS.", file=summary)
            else:
                print("Running unit tests on macOS.", file=summary)
        else:
            print(f"Reusing passing PR checks for tree `{result['tree']}`.", file=summary)
        if result["optimize"]:
            print("Optimized build requested for main.", file=summary)
        elif result["scope"] == "full" and os.environ["GITHUB_EVENT_NAME"] == "push":
            print(f"Reusing passing PR optimized build for tree `{result['tree']}`.", file=summary)
        elif result["scope"] == "full":
            print("Packaging debug and optimized apps.", file=summary)
