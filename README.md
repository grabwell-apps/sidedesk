# Grabwell Sidedesk

A Mac desk of the agent's own. Sidedesk gives AI agents (Claude Code, Claude Desktop, Cursor, Codex, or anything that
speaks MCP or runs commands) a place on your Mac to open apps, take screenshots, click, type and scroll, **while you
keep using your own screen, pointer and keyboard**.

- **In an account of its own** (default): a hidden macOS account with its own session, screen, pointer, keyboard and
  clipboard, started in the background. No user switching, nothing appears on your screen. The agent works like a
  person: screenshot, then click and type at coordinates, in any app.
- **On a screen next to yours**: a virtual screen in your own session. Apps there are driven through Accessibility,
  so the agent reads buttons and fields by name.

Setup asks for your administrator password once, and that's it: the agent account's first-login screens are handled
automatically.

Free and open source (MIT). Part of Grabwell Utilities. Requires macOS 14.4 or later;
account mode was developed and tested on macOS 27.

## Install

1. Download the latest `Grabwell Sidedesk-<version>.dmg` from
   [Releases](https://github.com/grabwell-apps/sidedesk/releases) and drag the app to Applications.
2. The app is not signed with an Apple Developer ID, so macOS refuses it the first time. Open it once, then
   System Settings › Privacy & Security › **Open Anyway** (or run
   `xattr -dr com.apple.quarantine "/Applications/Grabwell Sidedesk.app"`).
3. Open it. It lives in the menu bar; its settings open on first launch.
4. In **Settings › Agent account**, click **Set Up…** and enter your administrator password.
5. In **Settings › General**, click **Install** to link the `sidedesk` command into `~/.local/bin`.
6. The first time only: System Settings › General › Sharing › switch **Screen Sharing** off and on once. (macOS only
   lets Screen Sharing see a session after it has been switched on there; setup can't do that click. Sidedesk tells
   you when it's needed.)

## Connect an agent

**Claude Code** (plugin: MCP server + skill):

```
/plugin marketplace add grabwell-apps/sidedesk
/plugin install sidedesk@grabwell
```

**Claude Code**, MCP server only: `claude mcp add sidedesk -- ~/.local/bin/sidedesk mcp`

**Claude Desktop, Cursor and other MCP apps**:

```json
{
  "mcpServers": {
    "sidedesk": { "command": "/Users/YOU/.local/bin/sidedesk", "args": ["mcp"] }
  }
}
```

**Codex** (`~/.codex/config.toml`):

```toml
[mcp_servers.sidedesk]
command = "/Users/YOU/.local/bin/sidedesk"
args = ["mcp"]
```

**Agents that run commands** (skill): `mkdir -p ~/.claude/skills/sidedesk && sidedesk skill > ~/.claude/skills/sidedesk/SKILL.md`

`sidedesk connect` prints all of these with your own paths, and Settings › Connect an agent copies them.

## Tools

| MCP tool | Command | What it does |
|---|---|---|
| `desk_status` | `sidedesk status` | Mode, readiness, screen size, open apps |
| `desk_open` | `sidedesk open Safari https://example.com` | Opens an app (optionally a file or URL) on the desk |
| `desk_screenshot` | `sidedesk screenshot` | A picture of the desk; its pixels are desk coordinates |
| `desk_click` | `sidedesk click 400 300 [right\|double]` | Clicks (screen mode also takes element ids) |
| `desk_type`, `desk_key` | `sidedesk type "hi"`, `sidedesk key cmd+s` | Types text, presses keys and shortcuts |
| `desk_scroll` | `sidedesk scroll 400 300 10` | Scrolls at a point |
| `desk_move`, `desk_drag` | `sidedesk drag 10 10 200 200` | Moves or drags the agent's own pointer (account mode) |
| `desk_clipboard` | `sidedesk clipboard set "text"` | The agent account's own clipboard (account mode) |
| `desk_apps`, `desk_close` | `sidedesk apps`, `sidedesk close Safari` | Lists and quits apps on the desk |
| `desk_restart` | `sidedesk restart` | Starts the agent's session afresh (account mode) |
| `desk_elements`, `desk_press`, `desk_focus`, `desk_set_value`, `desk_menu` | `sidedesk elements` … | Accessibility elements and menus (screen mode) |

`sidedesk help` lists every command. Add `--json` for JSON and `--dry-run` to see what would happen.

## How account mode works

Sidedesk creates a hidden standard account (`sidedesk`) and signs it in to this Mac's own Screen Sharing server from
its own built-in viewer, over the loopback address. Not asking for a session switch makes macOS start that account in
a virtual session of its own. Pictures, pointer, keys and scrolling go through Screen Sharing, so nothing needs a
permission inside that account. A small helper in the account (the same `sidedesk` tool, run by launchd) opens, lists
and quits apps and shares the clipboard over a socket in `/Users/Shared/Sidedesk`. More detail, with what was
measured: [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).

## Security and privacy

- **Local only.** The app listens on a Unix socket that only your own user can open. Any program you run can use it
  while Sidedesk is on, as with any local tool you install; turn Sidedesk off from its menu when you don't want that.
- **Screen Sharing is switched on.** It also accepts connections from your network, from accounts allowed to use it.
  The agent account has a random 28-character password kept in your login keychain, and is a standard (not
  administrator) account. You can limit Screen Sharing to specific users in System Settings › Sharing.
- **The agent account is separate.** Its files, clipboard and apps are its own; give it files through
  `/Users/Shared/Sidedesk/files`. It never signs in to an Apple Account, and the first-login helper only presses
  "later" and "skip" choices (never terms or sign-ins).
- **Your trackpad and keyboard settings.** A session signing in applies its own input settings to the one physical
  trackpad, so Sidedesk copies yours into the agent account and puts yours back after it connects.
- Nothing is sent anywhere. Screenshots stay in `~/Library/Caches/app.grabwell.sidedesk/Screenshots` (newest 20).

## Removing it

Quit the app and delete it. The agent account stays until you delete it. On macOS 27, deleting an account from a
script needs an administrator's name and password typed in Terminal:

```
sudo sysadminctl -deleteUser sidedesk -adminUser YOUR_ADMIN_NAME -adminPassword -
```

Then remove `/Users/Shared/Sidedesk` and the "Sidedesk account" item in Keychain Access.

## Building

```
./scripts/build-app.sh          # build/Grabwell Sidedesk.app (release; ./scripts/build-app.sh debug for a debug build)
swift test                      # tests use pretend systems: nothing on the Mac is touched
./scripts/make-release.sh       # build/release: dmg, INSTALL.txt, SHA256SUMS.txt
```

The plugin's skill file is generated from the tool: `build/Grabwell\ Sidedesk.app/Contents/Helpers/sidedesk skill > plugins/sidedesk/skills/sidedesk/SKILL.md`.

## Licence

MIT, see [LICENSE](LICENSE). Screen mode's virtual screen is adapted from Crisp (MIT): see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
