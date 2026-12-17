#!/usr/bin/env python3
"""Extract GitHub Release notes from CHANGELOG.md and draft new release entries from merged PRs."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import re
import subprocess
import sys
import textwrap

LINK_RE = re.compile(r"(`+[^`]*`+)|(!?\[[^\]]*\]\()([^)\s]+)(\))")
HEADING_RE = re.compile(r"^## \[([^\]]+)\](?:\s*-\s*.*)?$")
REF_LINK_RE = re.compile(r"^\[([^\]]+)\]:\s*(\S+)\s*$")
LIST_ITEM_RE = re.compile(r"^(\s*)(?:[-*+]|\d+\.)\s+")
FENCE_RE = re.compile(r"^(\s*)(`{3,}|~{3,})")
COMMENT_RE = re.compile(r"<!--.*?-->", re.S)
RELEASE_NOTE_HEADING_RE = re.compile(r"^#{1,6}\s+release\s+notes?\s*$", re.I)


def rewrite_relative_links(line: str, repo: str, tag: str) -> str:
    """Turn repo-relative Markdown links into GitHub blob URLs so they work on Release pages."""
    def replace(match: re.Match[str]) -> str:
        if match.group(1):
            return match.group(1)  # Inline code span.
        prefix, target, suffix = match.group(2), match.group(3), match.group(4)
        if target.startswith(("#", "/")) or re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", target):
            return match.group(0)
        cleaned = target[2:] if target.startswith("./") else target
        return f"{prefix}https://github.com/{repo}/blob/{tag}/{cleaned}{suffix}"

    return LINK_RE.sub(replace, line)


def unwrap_markdown(lines: list[str], repo: str, tag: str) -> str:
    """Join soft-wrapped prose lines (GitHub Releases turns single newlines into <br>)."""
    out: list[str] = []
    fence: str | None = None
    in_list_item = False
    list_text_col = 0
    in_paragraph = False

    for raw in lines:
        line = raw.rstrip()

        fence_match = FENCE_RE.match(line)
        if fence_match:
            marker = fence_match.group(2)[0]
            if fence is None:
                fence = marker
                in_list_item = False
                in_paragraph = False
            elif fence == marker:
                fence = None
            out.append(line)
            continue

        if fence is not None:
            out.append(line)
            continue

        if not line.strip():
            in_list_item = False
            in_paragraph = False
            out.append("")
            continue

        stripped = line.lstrip()
        indent = len(line) - len(stripped)

        # Indented code block outside a list item.
        if not in_list_item and indent >= 4:
            in_paragraph = False
            out.append(line)
            continue

        rewritten = rewrite_relative_links(line, repo, tag)

        # Headings, blockquotes, horizontal rules, tables never join onto a previous line.
        if stripped.startswith(("#", ">", "|")) or re.fullmatch(r"([-*_]\s*){3,}", stripped):
            in_list_item = False
            in_paragraph = False
            out.append(rewritten)
            continue

        item_match = LIST_ITEM_RE.match(rewritten)
        if item_match:
            in_list_item = True
            list_text_col = len(item_match.group(0))
            in_paragraph = False
            out.append(rewritten)
            continue

        # Continuation line of a wrapped list item (not indented into a code block).
        if in_list_item and indent >= 2 and indent < list_text_col + 4:
            out[-1] = f"{out[-1]} {rewritten.strip()}"
            continue

        # Continuation line of a wrapped paragraph.
        if in_paragraph and indent == 0:
            out[-1] = f"{out[-1]} {rewritten.strip()}"
            continue

        in_list_item = False
        in_paragraph = indent == 0
        out.append(rewritten)

    # Trim leading and trailing blank lines.
    while out and not out[0].strip():
        out.pop(0)
    while out and not out[-1].strip():
        out.pop()
    return "\n".join(out)


def extract_section(changelog_text: str, version: str, repo: str) -> str:
    """Extract a version's section from CHANGELOG.md, formatted for GitHub Releases."""
    lines = changelog_text.splitlines()
    refs: dict[str, str] = {}
    for line in lines:
        ref_match = REF_LINK_RE.match(line)
        if ref_match:
            refs[ref_match.group(1)] = ref_match.group(2)

    section: list[str] = []
    found = False
    for line in lines:
        if not found:
            m = HEADING_RE.match(line)
            if m and m.group(1) == version:
                found = True
            continue
        if line.startswith("## ") or REF_LINK_RE.match(line):
            break
        section.append(line)

    if not found:
        raise ValueError(f'CHANGELOG.md has no section for "## [{version}] - <date>"')

    tag = f"v{version}"
    body = unwrap_markdown(section, repo, tag)
    if not body.strip():
        raise ValueError(f'CHANGELOG.md section for "{version}" is empty')

    compare_url = refs.get(version)
    if compare_url:
        body = f"{body}\n\n**Full Changelog**: {compare_url}"
    return body + "\n"


def parse_pr_release_note(body: str | None) -> str | None:
    """Extract the `## Release note` text from a PR description, or None if explicitly omitted."""
    if not body:
        return ""
    lines = body.splitlines()
    in_section = False
    collected: list[str] = []
    for line in lines:
        if not in_section:
            if RELEASE_NOTE_HEADING_RE.match(line.strip()):
                in_section = True
            continue
        if re.match(r"^#{1,6}\s+", line):
            break
        collected.append(line)

    if not in_section:
        return ""

    text = COMMENT_RE.sub("", "\n".join(collected)).strip()
    if not text:
        return ""
    if re.fullmatch(r"(?:none|n/?a|no(?:\s+release\s+notes?)?)\.?", text, re.I) or re.match(
        r"^(?:none|n/a|no\s+release\s+notes?)\s*[.,:;(\-—]", text, re.I
    ):
        return None
    # Strip a single leading bullet if the author wrote "- Something".
    cleaned_lines = [re.sub(r"^\s*[-*]\s+", "", ln).strip() for ln in text.splitlines() if ln.strip()]
    return " ".join(cleaned_lines)


CONVENTIONAL_TITLE_RE = re.compile(
    r"^(?P<type>[a-z]+)(?:\([^)]+\))?(?P<bang>!)?:\s*(?P<summary>.+)$",
    re.I,
)


def classify_pr(title: str, note: str, labels: list[str]) -> str:
    """Place a PR into Keep a Changelog's Added / Changed / Fixed / Security sections."""
    lower_labels = {label.lower() for label in labels}
    if lower_labels & {"security"}:
        return "Security"
    if lower_labels & {"bug", "fix", "bugfix"}:
        return "Fixed"
    if lower_labels & {"enhancement", "feature"}:
        return "Added"

    conv = CONVENTIONAL_TITLE_RE.match(title.strip())
    if conv:
        kind = conv.group("type").lower()
        if kind == "security":
            return "Security"
        if kind == "fix":
            return "Fixed"
        if kind == "feat":
            return "Added"
        if kind in {"perf", "refactor", "revert", "docs", "test", "ci", "build", "chore", "style"}:
            return "Changed"

    # Legacy / plain titles (including "Area: summary") and release note fallback.
    summary = title.split(":", 1)[1].strip() if ":" in title else title
    for candidate in (title, summary, note):
        lead = candidate.strip().lower()
        if re.match(r"^(fix|fixes|fixed|restore|prevent|resolve|avoid|repair)\b", lead):
            return "Fixed"
        if re.match(r"^(add|adds|added|support|introduce|allow|new)\b", lead):
            return "Added"
    return "Changed"


def wrap_changelog_bullet(text: str, credit: str, width: int = 98) -> str:
    """Wrap a changelog entry to Hop's CHANGELOG.md style with attribution on the next line."""
    wrapped = textwrap.fill(
        text,
        width=width,
        initial_indent="- ",
        subsequent_indent="  ",
        break_long_words=False,
        break_on_hyphens=False,
    )
    return f"{wrapped}\n  {credit}"


def build_drafts(
    version: str,
    repo: str,
    since_tag: str | None,
    pulls: list[dict],
    today: str,
) -> tuple[str, str, str | None]:
    """Build (changelog_section, sparkle_notes, compare_ref_line) from merged PR dicts."""
    buckets: dict[str, list[tuple[str, str]]] = {
        "Added": [],
        "Changed": [],
        "Fixed": [],
        "Security": [],
    }
    sparkle_bullets: list[str] = []

    for pr in pulls:
        title = (pr.get("title") or "").strip()
        if re.match(r"^release(?:\([^)]*\))?!?:\s*v?\d|^release\s+(?:hop\s+)?v?\d", title, re.I):
            continue
        note = parse_pr_release_note(pr.get("body"))
        if note is None:
            continue  # Author explicitly wrote "None".
        number = pr["number"]
        author = (pr.get("author") or {}).get("login") or "contributor"
        url = pr.get("url") or f"https://github.com/{repo}/pull/{number}"
        labels = [lbl.get("name", "") for lbl in (pr.get("labels") or [])]

        entry_text = note if note else f"{title} <!-- TODO: write user-facing note -->"
        credit = f"by [@{author}](https://github.com/{author}) in [#{number}]({url})"
        category = classify_pr(title, note, labels)
        buckets[category].append((entry_text, credit))
        sparkle_bullets.append(entry_text)

    changelog_parts = [f"## [{version}] - {today}"]
    has_entries = False
    for category in ("Added", "Changed", "Fixed", "Security"):
        items = buckets[category]
        if not items:
            continue
        has_entries = True
        changelog_parts.append("")
        changelog_parts.append(f"### {category}")
        for entry_text, credit in items:
            changelog_parts.append(wrap_changelog_bullet(entry_text, credit))

    if not has_entries:
        changelog_parts.extend(["", "### Changed", "- <!-- TODO: summarize changes in this release -->"])
        sparkle_bullets.append("<!-- TODO: summarize changes in this release -->")

    changelog_section = "\n".join(changelog_parts) + "\n"
    sparkle_notes = "\n".join(f"- {bullet}" for bullet in sparkle_bullets) + "\n"

    compare_ref = None
    if since_tag:
        compare_ref = f"[{version}]: https://github.com/{repo}/compare/{since_tag}...v{version}"
    return changelog_section, sparkle_notes, compare_ref


def insert_into_changelog(changelog_text: str, version: str, section: str, compare_ref: str | None) -> str:
    """Insert a new version section and compare link into CHANGELOG.md."""
    if re.search(rf"^## \[{re.escape(version)}\]", changelog_text, re.M):
        raise ValueError(f"CHANGELOG.md already has an entry for {version}")

    lines = changelog_text.splitlines(keepends=True)
    insert_at = next((i for i, ln in enumerate(lines) if ln.startswith("## ")), len(lines))
    new_lines = lines[:insert_at] + [section + "\n"] + lines[insert_at:]

    if compare_ref:
        ref_at = next((i for i, ln in enumerate(new_lines) if REF_LINK_RE.match(ln)), len(new_lines))
        if ref_at == len(new_lines) and new_lines and not new_lines[-1].endswith("\n"):
            new_lines[-1] += "\n"
        new_lines.insert(ref_at, compare_ref + "\n")

    return "".join(new_lines)


def git_output(*args: str) -> str:
    return subprocess.check_output(["git", *args], text=True).strip()


def latest_version_tag() -> str | None:
    tags = [t for t in git_output("tag", "--list", "v*").splitlines() if re.fullmatch(r"v\d+\.\d+\.\d+", t)]
    if not tags:
        return None
    tags.sort(key=lambda t: tuple(int(p) for p in t[1:].split(".")))
    return tags[-1]


def fetch_merged_prs_since(repo: str, since_tag: str | None) -> list[dict]:
    """Return PRs merged into HEAD since since_tag, in chronological merge order."""
    rev_range = f"{since_tag}..HEAD" if since_tag else "HEAD"
    commits = git_output("rev-list", "--reverse", rev_range).splitlines()
    commit_order = {sha: idx for idx, sha in enumerate(commits)}
    if not commit_order:
        return []

    raw = subprocess.check_output(
        [
            "gh", "pr", "list",
            "--repo", repo,
            "--state", "merged",
            "--base", "main",
            "--limit", "200",
            "--json", "number,title,body,author,mergeCommit,labels,url",
        ],
        text=True,
    )
    pulls = json.loads(raw)
    matched: list[tuple[int, dict]] = []
    for pr in pulls:
        merge_oid = (pr.get("mergeCommit") or {}).get("oid")
        if merge_oid in commit_order:
            matched.append((commit_order[merge_oid], pr))
    matched.sort(key=lambda pair: pair[0])
    return [pr for _, pr in matched]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Extract or draft Hop release notes.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_extract = sub.add_parser("extract", help="Extract GitHub Release notes from CHANGELOG.md")
    p_extract.add_argument("version", help="Semver version, e.g. 0.7.2")
    p_extract.add_argument("repo", help="GitHub repo, e.g. AmrAbuElyazid/Hop-browser")
    p_extract.add_argument("--changelog", default="CHANGELOG.md")
    p_extract.add_argument("--output", help="Write output to a file instead of stdout")

    p_draft = sub.add_parser("draft", help="Draft CHANGELOG.md and Releases/<version>.md from merged PRs")
    p_draft.add_argument("version", help="Semver version, e.g. 0.7.2")
    p_draft.add_argument("repo", help="GitHub repo, e.g. AmrAbuElyazid/Hop-browser")
    p_draft.add_argument("--since", help="Base git tag (default: newest v* tag)")
    p_draft.add_argument("--changelog", default="CHANGELOG.md")
    p_draft.add_argument("--write", action="store_true", help="Write CHANGELOG.md, Releases/<version>.md, and VERSION")

    args = parser.parse_args(argv)
    if not re.fullmatch(r"\d+\.\d+\.\d+", args.version):
        parser.error("version must be major.minor.patch")

    try:
        if args.cmd == "extract":
            text = Path(args.changelog).read_text(encoding="utf-8")
            notes = extract_section(text, args.version, args.repo)
            if args.output:
                Path(args.output).write_text(notes, encoding="utf-8")
            else:
                sys.stdout.write(notes)
            return 0

        since_tag = args.since or latest_version_tag()
        pulls = fetch_merged_prs_since(args.repo, since_tag)
        today = datetime.now(timezone.utc).strftime("%Y-%m-%d")
        section, sparkle_notes, compare_ref = build_drafts(args.version, args.repo, since_tag, pulls, today)

        if not args.write:
            sys.stdout.write(section)
            if compare_ref:
                sys.stdout.write(f"\n{compare_ref}\n")
            return 0

        changelog_path = Path(args.changelog)
        updated = insert_into_changelog(changelog_path.read_text(encoding="utf-8"), args.version, section, compare_ref)
        changelog_path.write_text(updated, encoding="utf-8")

        notes_path = Path("Releases") / f"{args.version}.md"
        if not notes_path.exists():
            notes_path.parent.mkdir(parents=True, exist_ok=True)
            notes_path.write_text(sparkle_notes, encoding="utf-8")

        Path("VERSION").write_text(f"{args.version}\n", encoding="utf-8")
        print(f"Drafted {changelog_path}, {notes_path}, and VERSION for {args.version} (since {since_tag or 'start'}).")
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as err:
        print(f"release_notes: {err}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
