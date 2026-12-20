import Foundation

/// Built-in agent skill document (`hop skill`) usable by Claude Code, Codex, and Antigravity.
public nonisolated enum AgentSkill {
    /// An agent that `hop skill install` and Settings › Agents install the skill for.
    public nonisolated struct Target: Sendable {
        /// The name `hop skill install` takes.
        public let id: String
        public let name: String
        let path: String

        public func url(home: URL) -> URL { home.appendingPathComponent(path) }
    }

    public static let targets = [
        Target(id: "claude", name: "Claude Code", path: ".claude/skills/hop/SKILL.md"),
        Target(id: "codex", name: "Codex", path: ".codex/skills/hop/SKILL.md"),
        Target(id: "agy", name: "Antigravity", path: ".gemini/antigravity/skills/hop/SKILL.md"),
    ]

    /// Writes the skill for `target` under `home` and returns where it went.
    @discardableResult
    public static func install(for target: Target, home: URL) throws -> URL {
        let url = target.url(home: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try markdown.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Keep this to the workflow and the rules. Commands and flags change; `hop help` lists them.
    public static let markdown = #"""
---
name: hop
description: Drive Hop's native macOS WebKit browser from the command line to open web pages, inspect compact accessibility snapshots with @e1 refs, interact with forms/buttons, read articles or PDFs, capture screenshots, and check console/network logs. Use when testing local dev servers, verifying Safari/WebKit rendering, or automating web tasks.
---

# Hop Browser CLI (`hop`)

`hop` drives an isolated, headless macOS WebKit (`WKWebView`) session by default: no Dock icon, no focus stealing, and no access to the user's own cookies or passwords.

Run `hop help` for every command and flag. It always matches the installed Hop, so check it before you use a command or flag that isn't shown here.

## Core Workflow

1. **Open a URL.** The first command starts a headless session:
   ```bash
   hop open http://localhost:3000
   ```
2. **Take a snapshot** to get element refs (`@e1`, `@e2`, …):
   ```bash
   hop snapshot -i          # interactive elements only (smallest output)
   hop snapshot             # full accessibility tree
   ```
3. **Act on refs**, then wait for the result:
   ```bash
   hop fill @e1 "user@example.com"
   hop click @e2
   hop press Enter
   hop wait --text "Dashboard"
   ```
   Take a new snapshot after a navigation or a big page change, and whenever a command reports `stale_ref`.
4. **Read or debug the page:**
   ```bash
   hop text --reader        # article text
   hop pdf text             # text of an open PDF
   hop screenshot /tmp/page.png
   hop console --level error
   hop network --failed
   ```
5. **Close the session** when you're done (idle sessions also close on their own):
   ```bash
   hop close-session
   ```

Put global flags such as `--session`, `--tab`, `--timeout`, and `--json` before the command, as in `hop --json snapshot -i`. `--json` gives structured output.

## Sessions

- `hop --session <name> …` uses a separate, isolated session, so several can run in parallel.
- `hop show` opens a headless session in a visible window when something looks wrong.

## Working in the User's Hop Windows (`--live`)

Only when the user asks you to work in their running Hop (signed-in tabs, Spaces, Split View):

1. The user must turn on **Settings → Agents → Allow local AI agents to control Hop** (off by default).
2. If your client supports MCP, prefer the MCP server `hop mcp --live`: one session lasts the whole conversation and ends when the client exits.
3. Otherwise, request a session token. Hop asks the user to approve it:
   ```bash
   eval "$(hop connect --live --export)"
   hop --live tabs
   hop --live snapshot -i
   hop disconnect --live
   ```
   If each of your shell commands runs in a new shell, the export doesn't carry over. Run the commands in one shell, or put `HOP_AGENT_TOKEN="<token>"` (the token `connect` printed) before each `hop` command. Never pass the token as a command-line argument.

   `hop help` lists the options for `connect`, such as the scope, read-only access, JavaScript evaluation, and console or network capture.
4. If the user chooses **Pause for me** (for example for a two-factor code or a CAPTCHA), wait for them to resume. `hop disconnect --live` ends access at once.

Private windows, saved passwords, and passkeys are never available to agents.

## Guardrails

- `file://` URLs are blocked unless the session started with `--allow-file <dir>`.
- Uploads, screenshots, and saved PDFs must be in the system temp folder, a folder allowed with `--allow-file`, or (for a headless session) the folder the session started in.
- Prefer `hop snapshot -i` over full snapshots or screenshots to save context.
"""#
}
