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
| `hop screenshot [path.png] [--full] [--element @e1] [--retina]` | Capture 1× PNG screenshot (`--retina` for 2×) |
| `hop pdf [text\|outline\|fields\|save <path>]` | Read or export PDF content |
| `hop click <@ref\|css> [--double\|--right\|--trusted]` | Click an element |
| `hop hover <@ref\|css>` | Hover an element |
| `hop fill <@ref\|css> <value>` | Fill an input, textarea, or contenteditable editor (`execCommand('insertText')`) |
| `hop type <text>` / `press <Key> [--trusted]` | Type text or press keys (`Enter`, `Tab`, `Cmd+K`; `--trusted` dispatches native NSEvent) |
| `hop select <@ref\|css> <value>` / `check <@ref\|css> [--off]` | Select option or toggle checkbox |
| `hop scroll <up\|down\|left\|right\|top\|bottom\|to @ref> [px]` | Scroll page or element into view |
| `hop upload <@ref\|css> <file>` | Attach a local file to `<input type="file">` |
| `hop dialog [accept\|dismiss [text] \| --clear]` | Arm next JS dialog response, list history, or clear history |
| `hop wait [--load\|--idle\|--selector css\|--text str\|--url glob\|--ms N]` | Wait for page state (`--url` waits until committed & parsed) |
| `hop console [--level error\|warn\|all] [--clear]` | Read captured console output |
| `hop network [--failed] [--clear]` | Read captured fetch/XHR traffic |
| `hop eval <js>` | Evaluate JavaScript in page context |
| `hop tools` / `hop call <tool> [json]` | List or call experimental WebMCP (`navigator.modelContext` / `<form toolname>`) tools |
| `hop cookies [list\|clear]` | Inspect or clear session cookies |
| `hop mcp [--live \| --session <name>]` | Run stdio JSON-RPC 2.0 MCP server (ephemeral headless session auto-closes on exit; named `--session` stays alive) |
| `hop status` / `sessions` / `show` / `close-session` | Manage session lifecycle (`show` opens headless window or reveals tab in `--live` mode) |

Add `--json` to any command for structured JSON output, and `--tab <id>` to target a specific tab.

## Live Hop Attachment (`--live`)

When the user asks you to work inside their running Hop browser (signed-in tabs, Spaces, Split View):

1. Hop must have **Settings → Agents → Allow local AI agents to control Hop** enabled (off by default).
2. **Preferred (Claude Code, Codex, Antigravity, Cursor):** configure the MCP server with `hop mcp --live` so one in-memory session stays alive for the whole conversation and disconnects automatically on exit.
3. **CLI workflow:** request a scoped in-memory session token (Hop displays a consent prompt for the user to approve). Note that coding agents that run each shell command in a fresh subshell do **not** persist `eval` exports across separate tool calls — either chain commands in one shell or pass `HOP_AGENT_TOKEN` on each command:
   ```bash
   # Single shell session:
   eval "$(hop connect --live --export)"
   hop --live tabs
   hop --live snapshot -i
   hop disconnect --live

   # Separate shell invocations (pass the minted token per command; never use --token in argv):
   HOP_AGENT_TOKEN="<token>" hop --live tabs
   HOP_AGENT_TOKEN="<token>" hop --live open https://example.com --new-tab
   HOP_AGENT_TOKEN="<token>" hop --live snapshot -i
   HOP_AGENT_TOKEN="<token>" hop --live split <tab-id-or-url>
   HOP_AGENT_TOKEN="<token>" hop disconnect --live
   ```
   Optional `connect` flags: `--scope agent|current|all` (default: `agent`, an isolated Agent Space), `--space <name>`, `--readonly`, `--allow-eval`, `--allow-file <dir>`, `--debug` (required to enable console/network capture or `hop debug on`). Use `--timeout <sec>` (5–180s, default 60s) to control how long Hop waits for consent approval.
4. If the user clicks **Pause for me** (e.g. for 2FA or CAPTCHA), wait for them to resume. Idle live sessions expire automatically after 30 minutes, and `hop disconnect --live` revokes the token immediately.
- Private windows, saved passwords, and passkeys are **never** accessible in `--live` mode.

## Guardrails

- `file://` URLs are blocked by default; pass `--allow-file <dir>` when starting a session if local HTML fixtures are needed.
- `--allow-domain` / `--deny-domain` restrict main-frame, iframe, and popup navigations (not passive subresources).
- `hop upload`, `hop screenshot <path.png>`, and `hop pdf save <path.pdf>` are restricted to the system temp directory, approved `--allow-file` roots, and (in headless mode) the session's starting working directory (never `$HOME` or `/`).
- Always re-run `hop snapshot` when a command reports `stale_ref`.
- Prefer `hop snapshot -i` over full DOM dumps or screenshots to conserve context.
- Pass global flags (`--session`, `--tab`, `--timeout`, `--json`) **before** the subcommand (`hop --session s fill @e1 "--text"`).
"""#
}
