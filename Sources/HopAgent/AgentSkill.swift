import Foundation

/// Built-in agent skill document (`hop skill`) usable by Claude Code, Codex, and Antigravity.
public nonisolated enum AgentSkill {
    public static let markdown = #"""
---
name: hop
description: Drive Hop's native macOS WebKit browser from the command line to open web pages, inspect compact accessibility snapshots with @e1 refs, interact with forms/buttons, read articles or PDFs, capture screenshots, and check console/network logs. Use when testing local dev servers, verifying Safari/WebKit rendering, or automating web tasks.
---

# Hop Browser CLI (`hop`)

`hop` controls a fast, isolated headless macOS WebKit (`WKWebView`) session by default — no Dock icon, no focus stealing, no access to the user's personal cookies or passwords.

## Core Workflow

1. **Open a URL** (auto-starts an ephemeral headless session):
   ```bash
   hop open http://localhost:3000
   ```
2. **Take a compact snapshot** to get deterministic element refs (`@e1`, `@e2`, …):
   ```bash
   hop snapshot -i          # interactive elements only (lowest token cost)
   hop snapshot             # full accessibility tree
   hop snapshot --selector main
   ```
3. **Act using refs** (always re-snapshot after navigation or major DOM changes):
   ```bash
   hop fill @e1 "user@example.com"
   hop click @e2
   hop press Enter
   hop wait --text "Dashboard"
   ```
4. **Inspect output / debug**:
   ```bash
   hop text --reader        # clean article text
   hop screenshot /tmp/page.png
   hop console --level error
   hop network --failed
   hop pdf text
   ```
5. **Clean up when done** (sessions also auto-exit after 15 min idle):
   ```bash
   hop close-session
   ```

## Parallel Sessions & Debugging

- Run isolated parallel browser sessions with `--session <name>`:
  ```bash
  hop --session api-test open http://localhost:3000
  hop --session api-test snapshot -i
  hop --session api-test close-session
  ```
- Pop a headless session into a visible window if something looks wrong:
  ```bash
  hop show
  ```
- Change viewport size for responsive checks:
  ```bash
  hop viewport 390x844
  hop screenshot /tmp/mobile.png
  ```

## Command Reference

| Command | Purpose |
| :--- | :--- |
| `hop open <url> [--new-tab] [--headed] [--viewport WxH]` | Open URL (starts headless daemon if needed) |
| `hop goto <url>` / `back` / `forward` / `reload` | Navigate current tab |
| `hop tabs` / `tab <id>` / `close [id]` | Manage tabs in the session |
| `hop snapshot [-i] [-c] [--selector css] [--depth N]` | ARIA tree with `@e1` refs |
| `hop text [--reader] [--selector css]` | Extract clean article or page text |
| `hop screenshot [path.png] [--full] [--element @e1]` | Capture PNG screenshot |
| `hop pdf [text\|outline\|fields\|save <path>]` | Read or export PDF content |
| `hop click <@ref\|css> [--double\|--right\|--trusted]` | Click an element |
| `hop hover <@ref\|css>` | Hover an element |
| `hop fill <@ref\|css> <value>` | Fill an input, textarea, or contenteditable editor (`execCommand('insertText')`) |
| `hop type <text>` / `press <Key> [--trusted]` | Type text or press keys (`Enter`, `Tab`, `Cmd+K`; `--trusted` dispatches native NSEvent) |
| `hop select <@ref\|css> <value>` / `check <@ref\|css> [--off]` | Select option or toggle checkbox |
| `hop scroll <up\|down\|left\|right\|top\|bottom\|to @ref> [px]` | Scroll page or element into view |
| `hop upload <@ref\|css> <file>` | Attach a local file to `<input type="file">` |
| `hop dialog [accept\|dismiss] [text]` | Arm next JS dialog response or list seen dialogs |
| `hop wait [--load\|--idle\|--selector css\|--text str\|--url glob\|--ms N]` | Wait for page state |
| `hop console [--level error\|warn\|all] [--clear]` | Read captured console output |
| `hop network [--failed] [--clear]` | Read captured fetch/XHR traffic |
| `hop eval <js>` | Evaluate JavaScript in page context |
| `hop tools` / `hop call <tool> [json]` | List or call experimental WebMCP (`navigator.modelContext` / `<form toolname>`) tools |
| `hop cookies [list\|clear]` | Inspect or clear session cookies |
| `hop mcp [--live \| --session <name>]` | Run stdio JSON-RPC 2.0 MCP server for Claude Desktop, Codex, Antigravity, Cursor |
| `hop status` / `sessions` / `show` / `close-session` | Manage session lifecycle |

Add `--json` to any command for structured JSON output, and `--tab <id>` to target a specific tab.

## Live Hop Attachment (`--live`)

When the user asks you to work inside their running Hop browser (signed-in tabs, Spaces, Split View):

1. Hop must have **Settings → Agents → Allow local AI agents to control Hop** enabled (off by default).
2. Request a scoped in-memory session token (Hop displays a consent prompt for the user to approve):
   ```bash
   eval "$(hop connect --live --export)"
   ```
   Optional flags: `--scope agent|current|all`, `--space <name>`, `--readonly`, `--allow-eval`, `--debug`.
3. Run normal commands with `--live` (reads `HOP_AGENT_TOKEN` automatically):
   ```bash
   hop --live tabs
   hop --live spaces
   hop --live open https://example.com --new-tab
   hop --live snapshot -i
   hop --live split <tab-id-or-url>
   ```
4. If the user clicks **Pause for me** (e.g. for 2FA or CAPTCHA), wait for them to resume. Disconnect when finished:
   ```bash
   hop disconnect --live
   ```
- Private windows, saved passwords, and passkeys are **never** accessible in `--live` mode.

## Guardrails

- `file://` URLs are blocked by default; pass `--allow-file <dir>` when starting a session if local HTML fixtures are needed.
- `--allow-domain` / `--deny-domain` restrict main-frame, iframe, and popup navigations (not passive subresources).
- `hop upload`, `hop screenshot <path.png>`, and `hop pdf save <path.pdf>` are restricted to the session's starting working directory (never `$HOME` or `/`), system temp directory, and `--allow-file` roots.
- Always re-run `hop snapshot` when a command reports `stale_ref`.
- Prefer `hop snapshot -i` over full DOM dumps or screenshots to conserve context.
- Pass global flags (`--session`, `--tab`, `--timeout`, `--json`) **before** the subcommand (`hop --session s fill @e1 "--text"`).
"""#
}
