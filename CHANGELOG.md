# Changes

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
