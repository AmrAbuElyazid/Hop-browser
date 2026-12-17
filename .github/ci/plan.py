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


# Scripts the Mac job never runs: releasing, the UI driver and its snapshots,
# the update test and the JSON benchmark. Changing them needs no Mac. The
# Linux job checks that the shell scripts parse and tests the release helpers
# on every run; nothing in CI builds the benchmark's Swift. Only build.sh
# packages the app, so it and any script not named here get every check.
LINUX_ONLY_SCRIPTS = {
    "Scripts/release.sh", "Scripts/release_notes.py", "Scripts/test_release_notes.py",
    "Scripts/drive.sh", "Scripts/snapshot.sh", "Scripts/test-update.sh",
    "Scripts/bench-json.sh", "Scripts/bench-json/main.swift",
}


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
            continue  # The UI driver needs a real screen.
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


def tested_on_pr(commit, tree, full):
    # A squash, rebase or merge can change the commit ID. Require the actual
    # tree recorded by a passing unit test step, never just a green workflow.
    try:
        pulls = api(f"commits/{commit}/pulls")
        heads = [p["head"]["sha"] for p in pulls if p["merged_at"] and p["base"]["ref"] == "main"]
        if len(heads) != 1:
            return False
        head = heads[0]
        runs = api(f"actions/workflows/ci.yml/runs?event=pull_request&head_sha={head}&per_page=1")
        run = runs["workflow_runs"][0]
        if run["head_sha"] != head or run["event"] != "pull_request" or run["conclusion"] != "success":
            return False
        jobs = api(f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs")
        for job in jobs["jobs"]:
            if job["name"] == "Test and build" and job["conclusion"] == "success":
                passed = {s["name"] for s in job["steps"] if s["conclusion"] == "success"}
                return f"Unit tests ({tree})" in passed and (not full or "Package debug app" in passed)
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, IndexError, TypeError):
        return False  # No evidence, including API or permission failures.
    return False


def plan(event, head, before):
    tree = git("rev-parse", "HEAD^{tree}").strip()
    try:
        base, paths = changes(event, head, before)
    except subprocess.CalledProcessError:
        base, paths = None, []
    selected = scope(paths) if base else "full"
    if base:
        check_release(base, paths)

    test = selected in ("tests", "source", "full")
    optimize = event == "push" and selected in ("source", "full")
    if event == "push" and base and test:
        commit = git("rev-parse", "HEAD").strip()
        test = not tested_on_pr(commit, tree, selected == "full")
    return dict(scope=selected, tree=tree, test=test, optimize=optimize)


if __name__ == "__main__":
    try:
        result = plan(os.environ["GITHUB_EVENT_NAME"], os.getenv("PR_HEAD"), os.getenv("BEFORE"))
    except (OSError, ValueError) as error:
        raise SystemExit(str(error)) from error
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for key, value in result.items():
            print(f"{key}={str(value).lower()}", file=output)
    print(f"Check scope: {result['scope']}")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"### Check scope · {result['scope']}", file=summary)
        if result["scope"] == "release":
            print("Release metadata passed validation on Linux.", file=summary)
        elif result["scope"] == "skip":
            print("No changes requiring a Mac.", file=summary)
        elif result["test"]:
            print("Running unit tests on macOS.", file=summary)
        else:
            print(f"Reusing passing PR checks for tree `{result['tree']}`.", file=summary)
        if result["optimize"]:
            print("Optimized build requested for main.", file=summary)
        elif result["scope"] == "full":
            print("Packaging debug and optimized apps.", file=summary)
