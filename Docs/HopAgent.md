# Hop Agent

Hop includes a command called `hop` for scripts and coding agents. Homebrew installs it with the app. If you downloaded Hop, choose **Hop › Install Command Line Tool…**. Hop links the command into `/usr/local/bin` or, if that folder isn't writable, `~/.local/bin`.

Run `hop help` for the full command list.

## Try it on a separate page

```sh
hop open https://example.com
hop snapshot -i
hop text
hop close-session
```

The first command opens an offscreen WebKit session with its own temporary website data. It closes after 15 minutes of inactivity by default.

The snapshot lists interactive elements with references such as `@e1`. While the session is open, use the reference shown for a link with `hop click @e1`. Take another snapshot after the page changes. Use `hop screenshot` to save a PNG.

Put options such as `--session` before the command, as in `hop --session work reload`. For slow scripts, `hop --timeout 120 eval …` and `hop --timeout 120 call …` wait up to that many seconds (300 at most). `hop pdf` reads or saves the whole file when the page is a PDF. `hop cookies clear` clears the cookies of the site you're on and keeps the rest.

## Working in Hop windows

Live access is off by default. To allow it, turn on **Settings › Agents › Allow local AI agents to control Hop**. Run `hop connect` and review the request in Hop. Follow the command's instructions to use the approved session with `--live`.

By default, Hop offers a separate Agent space with its own profile. A request for `--scope current` or `--scope all` covers the current space or all regular spaces. You can restrict access to reading, and choose whether to allow JavaScript evaluation or console and network capture.

An agent's first `open` makes a new tab, and the next ones go on in the tab it opened and used last. It opens a page in another tab only if it names that tab with `--tab`. Other commands without `--tab`, such as `goto` and `close`, act on the tab it last used, or on one opened from there by a link since. If there's none, they act on the one in front.

In your spaces, a page that asks before it's left or closed, because something isn't saved, stays when an agent's command would take it away, and the command fails. If the page is about to be left in another way, after an agent's click say, Hop asks you. If it's out of sight, it stays.

Private windows, saved passwords and passkeys are always off limits. So are the domains in **Settings › Agents › Blocked Domains**: an agent can't open them or their subdomains, and a tab that's on one stays hidden from it. Enter a domain such as `bank.com` or `bücher.de`, or paste a whole address, which blocks its domain. The same goes for a file on your Mac open in a tab, unless you approved its folder. You can pause or stop a session in Hop and review sessions in **Settings › Agents**.

When an agent uses a tab, a banner over the page says so. **Pause for me** gives the tab back to you: every agent that used it waits, and no other agent can see it, put another tab in front of it, or use a tab beside it in Split View. That lasts until you press **Resume** or **Stop**, even if the agent leaves in the meantime. **Stop** ends the sessions the banner names.

A command still running when you pause gives nothing back, and console and network capture stops until you press **Resume**. Pausing can't call back a script an agent has already left in the page with `eval`: if you allowed that, reload the page before you type something private.

## MCP and agent skills

Set your MCP client's command to `hop` and its argument to `mcp`. The server uses standard input and output. By default it opens a separate session and closes it when the client exits. Use `hop mcp --live` to request access to Hop windows.

`hop skill` prints the instructions for coding agents. To install them, run `hop skill install` followed by `claude`, `codex` or `agy` for Claude Code, Codex or Antigravity. The **Agent Skills** row in **Settings › Agents** installs them for all three and shows whether an installed copy is out of date for this version of Hop.

## How it connects

```mermaid
flowchart LR
    CLI["hop or hop mcp"] -->|Local socket| H["Offscreen WebKit session"]
    CLI -->|Local socket, with approval| A["Hop.app"]
```

The command communicates over Unix sockets in private directories on your Mac. It opens no network port. Agent scripts run in their own WebKit content world, separate from the page's scripts and Hop's other scripts.

The [command](../Sources/HopCLI/) and the [app](../Sources/Hop/Agent/) share the [HopAgent library](../Sources/HopAgent/).
