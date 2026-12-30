"""Static syntax and command-verb validator for Tests/UI/*.hop scripts."""

from __future__ import annotations

from pathlib import Path
import re
import sys

DRIVER_PATH = Path("Sources/Hop/App/DebugDriver.swift")
UI_DIR = Path("Tests/UI")

FALLBACK_COMMANDS = {
    "wait", "activate", "key", "keydown", "keyup", "type", "typefast", "click",
    "drag", "dragonto", "dragby", "press", "moveto", "release", "swipe",
    "holdctrl", "releasekeys", "middleclick", "hold", "rightclick", "sidebutton", "menupick",
    "mainmenu", "popup", "row", "scrollend", "deselect", "move", "movefast", "call",
    "snapshot", "screenshot", "dump", "expect", "show", "waitfor", "clickjs", "clickpopover",
    "rightclickjs", "js", "expectjs", "expectjsin", "expectjsfront",
    "expect-has", "views", "zoomto", "magnify", "hover", "pdfbar", "pip",
    "raise", "expect-not", "menus", "labels", "log", "quit", "display",
    "movetodisplay", "fullscreen", "minimize", "restore", "hideapp", "unhideapp",
}


def extract_commands(driver_source: str) -> set[str]:
    """Extract every valid `.hop` command verb from DebugDriver.perform()."""
    start = driver_source.find("switch command {")
    end = driver_source.find('throw Failure("unknown command', start if start >= 0 else 0)
    if start < 0 or end < 0:
        return set(FALLBACK_COMMANDS)
    block = driver_source[start:end]
    commands: set[str] = set()
    for line in block.splitlines():
        stripped = line.strip()
        if not stripped.startswith("case "):
            continue
        # Only top-level switch cases (indented 8 spaces inside perform()).
        if not line.startswith("        case "):
            continue
        head = stripped.split(":", 1)[0]
        # Strip optional `where ...` guard clauses before extracting string literals.
        head = head.split(" where ", 1)[0]
        for verb in re.findall(r'"([^"]+)"', head):
            commands.add(verb)
    return commands or set(FALLBACK_COMMANDS)


def tokenize(line: str) -> tuple[list[str], bool]:
    """Mirror DebugDriver.tokenize(), also reporting whether quotes balanced."""
    words: list[str] = []
    current: list[str] = []
    quoted = False
    has_word = False
    for ch in line:
        if ch == '"':
            quoted = not quoted
            has_word = True
        elif ch == " " and not quoted:
            if has_word:
                words.append("".join(current))
            current = []
            has_word = False
        else:
            current.append(ch)
            has_word = True
    if has_word:
        words.append("".join(current))
    return words, not quoted


def check_script(path: Path, text: str, valid_commands: set[str]) -> list[str]:
    """Return a list of syntax errors found in a single `.hop` script."""
    errors: list[str] = []
    for lineno, raw in enumerate(text.splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        words, balanced = tokenize(line)
        if not balanced:
            errors.append(f"{path}:{lineno}: unclosed double quote")
            continue
        if not words:
            continue
        verb = words[0]
        if verb not in valid_commands:
            errors.append(f"{path}:{lineno}: unknown command {verb!r}")
    return errors


def main(argv: list[str]) -> int:
    driver_text = DRIVER_PATH.read_text(encoding="utf-8") if DRIVER_PATH.is_file() else ""
    valid_commands = extract_commands(driver_text)
    paths = [Path(p) for p in argv[1:]] if len(argv) > 1 else sorted(UI_DIR.glob("*.hop"))
    all_errors: list[str] = []
    for path in paths:
        all_errors.extend(check_script(path, path.read_text(encoding="utf-8"), valid_commands))
    if all_errors:
        for err in all_errors:
            print(err, file=sys.stderr)
        return 1
    print(f"Checked {len(paths)} .hop scripts against {len(valid_commands)} commands: OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
