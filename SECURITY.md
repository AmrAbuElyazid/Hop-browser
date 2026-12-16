# Security

Hop holds people's sign-ins, saved passwords and browsing, and Hop Agent can
drive its pages. A hole in any of that matters more than an ordinary bug, so
please report it privately.

## Reporting a problem

Use **Report a vulnerability** on the
[Security tab](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/new).
Only the maintainer sees the report. Please don't open an issue, a pull
request or a discussion about it.

Say what goes wrong and how to make it happen, with Hop's version (Hop ›
About Hop) and the macOS version. A test page or a short script helps most.

The fix ships as an update, and copies of Hop that update themselves get it
within the hour. The advisory is published then, crediting you unless you'd
rather not be named.

## Versions

Only the latest release gets fixes. Hop updates itself (**Settings ›
General**), so test against that.

## What counts

For example:

- A page reaching Hop's own scripts or messages, which run in an isolated
  content world
- A page, another app or another user on the Mac getting saved passwords,
  passkeys, cookies or imported data
- Using Hop Agent without an approved session, or getting past its limits:
  the approved scope, private windows, passwords, passkeys
- A private window leaving something behind on disk
- Tampering with updates
- Making Hop fetch something natively that the page itself couldn't

Not security problems: a site that misbehaves, or an ad the blocker misses.
Open an issue for those. Bugs in WebKit itself go to
[WebKit](https://webkit.org/security-policy/).
