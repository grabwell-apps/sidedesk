# Changes

## 0.2.1 (31 December 2026)

- **Fixed:** starting the app a second time (for example by running its program file from Terminal, whose name
  differs from the `sidedesk` command only in case) no longer cuts every agent off from the desk. The app now runs
  only once, points to the `sidedesk` command when started with arguments, and repairs its connection point by
  itself if it goes missing.
- **Fixed:** signing an agent desk in (a new desk, a desk restart, or the Mac starting up) no longer leaves your VPN
  off. macOS stops app VPNs such as WireGuard when another account signs in; Sidedesk now notices and connects the
  VPN that was on again within a few seconds. It never starts a VPN that was off, and leaves things alone if you
  switch to another VPN yourself. To turn this off: `defaults write app.grabwell.sidedesk keepVPNConnected -bool NO`.
- **Fixed:** a desk whose screen stayed black ("screen not visible") after Sidedesk restarted or another desk was
  added now connects again by itself after 30 seconds and shows its screen; the agent's apps keep running.
- The disk image is now named without spaces (`GrabwellSidedesk-0.2.1.dmg`), so it matches SHA256SUMS.txt.

## 0.2.0 (28 December 2026)

- **Several agents at once:** add more desks in Settings › Agent account › Add Desk… (or `sidedesk setup <name>`).
  Each is another hidden account with its own screen, pointer, keyboard and clipboard, kept connected beside the
  first. Each agent session is given a desk of its own automatically, so two agents never share a screen; when every
  desk is taken, the tools say so. Adding or removing a desk leaves the others' sessions alone.
- `sidedesk accounts`, `sidedesk account remove <name>`, and `--account <name>` / SIDEDESK_ACCOUNT to pick a desk
  from the command line.
- **Smoother setup:** if the first-login screens of a new desk stop partway, Sidedesk picks up again by itself.

## 0.1.0 (20 December 2026)

The first release of Grabwell Sidedesk, a Mac desk of the agent's own (macOS 14.4 or later).

- **Account mode** (default): a hidden macOS account signed in in the background through the Mac's own Screen
  Sharing, with its own screen, pointer, keyboard and clipboard. Setup asks for the administrator password once; the
  account's first-login screens are handled automatically.
- **Screen mode:** a virtual screen in your own session, driven through Accessibility.
- **For agents:** an MCP server with 18 tools (`sidedesk mcp`), a skill (`sidedesk skill`), the `sidedesk` command,
  and a Claude Code plugin with its marketplace in this repository.
- Plugin 0.1.1: the MCP launcher also finds the app wherever it is installed.
