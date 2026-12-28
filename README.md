# Grabwell Sidedesk

**Give your AI agent a Mac desk of its own, and keep yours.**

Agents that use apps normally take over your screen: the pointer jumps, windows open on top of your work, and every
keystroke you type can land in the wrong place. Grabwell Sidedesk gives agents such as Claude Code, Claude Desktop,
Cursor, Codex and any MCP app a separate place on your Mac. There they open apps, look at the screen, click, type and
scroll, while you keep working on your own screen with your own pointer and keyboard.

Free and open source. Part of Grabwell Utilities.

## Features

- **A desk in its own account.** By default Sidedesk runs a hidden macOS account in the background, with its own
  screen, pointer, keyboard and clipboard. Nothing appears on your screen and you never switch users. The agent
  works the way a person would: it takes a screenshot, then clicks and types at what it sees, in any app.
- **A desk for each agent.** Run several agents at once: add more desks in Settings, each another hidden account
  with its own screen, pointer, keyboard and clipboard. Every agent session is given a desk of its own
  automatically, so two agents never click on the same screen. Add a desk when you need one and remove it when you
  don't; the others keep working.
- **Or a screen next to yours.** Screen mode adds a virtual screen to your own session instead. Apps there are driven
  through Accessibility, so the agent can read buttons, fields and menus by name.
- **Your clipboard stays yours.** In account mode the agent copies and pastes with its own clipboard. Your trackpad
  and keyboard settings stay as you set them.
- **One password, then hands-off.** Setup asks for your administrator password once. The agent account's
  first-login screens are handled automatically.
- **Works with the agents you use.** An MCP server with 18 tools, a Claude Code plugin, a skill for agents that run
  commands, and a `sidedesk` command for scripts.
- **Watch along.** The live preview in Settings shows what the agent is doing on its desk.
- **Local only.** Nothing is uploaded. Screenshots stay on your Mac.

## Get started

1. **Install.** Download the latest dmg from [Releases](https://github.com/grabwell-apps/sidedesk/releases) and drag
   Grabwell Sidedesk to Applications. It isn't signed with an Apple Developer ID, so the first time macOS refuses to
   open it. Open it once, then go to System Settings › Privacy & Security and click **Open Anyway**. Or run
   `xattr -dr com.apple.quarantine "/Applications/Grabwell Sidedesk.app"` in Terminal.
2. **Set up the agent account.** Open the app from the menu bar. Settings opens on first launch. Under
   **Agent account**, click **Set Up…** and enter your administrator password.
3. **Switch on Screen Sharing, once.** Go to System Settings › General › Sharing and switch **Screen Sharing** off
   and on. macOS only lets Screen Sharing see the agent's session after it has been switched on there. Sidedesk
   tells you when this is needed.
4. **Install the command.** In **Settings › General**, click **Install**. This links `sidedesk` into `~/.local/bin`.
5. **Connect your agent** (see below), then ask it to do something on Sidedesk.
6. **More agents at once?** Under **Agent account**, type a short name (for example `sidedesk2`) and click
   **Add Desk…**. Each desk is a whole macOS session, so it uses about 1 GB of memory while it runs.

### Connect an agent

**Claude Code**: install the plugin, which brings the MCP server and the skill:

```
/plugin marketplace add grabwell-apps/sidedesk
/plugin install sidedesk@grabwell
```

**Claude Desktop, Cursor and other MCP apps**: add a server that runs `sidedesk mcp`:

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

**Agents that run commands**: `mkdir -p ~/.claude/skills/sidedesk && sidedesk skill > ~/.claude/skills/sidedesk/SKILL.md`

`sidedesk connect` prints all of these with your own paths, and **Settings › Connect an agent** copies them for you.

### What to ask

- "On Sidedesk, open TextEdit, write a short note about today's meeting and save it to the Shared folder."
- "Use Sidedesk to go through my app's first-run screens in Safari and tell me where a new user would get stuck."
- "Open the settings of this app on Sidedesk and take a screenshot of every page."

The agent checks each step with a screenshot. You can keep typing in your own apps the whole time.

## What an agent can do

| MCP tool | Command | What it does |
|---|---|---|
| `desk_status` | `sidedesk status` | Mode, readiness, screen size, open apps |
| `desk_open` | `sidedesk open Safari https://example.com` | Opens an app (optionally with a file or link) on the desk |
| `desk_screenshot` | `sidedesk screenshot` | A picture of the desk; its pixels are the coordinates to click |
| `desk_click` | `sidedesk click 400 300 [right\|double]` | Clicks |
| `desk_type`, `desk_key` | `sidedesk type "hi"`, `sidedesk key cmd+s` | Types text, presses keys and shortcuts |
| `desk_scroll` | `sidedesk scroll 400 300 10` | Scrolls at a point |
| `desk_move`, `desk_drag` | `sidedesk drag 10 10 200 200` | Moves or drags the agent's own pointer |
| `desk_clipboard` | `sidedesk clipboard set "text"` | The agent's own clipboard |
| `desk_apps`, `desk_close` | `sidedesk apps`, `sidedesk close Safari` | Lists and quits apps on the desk |
| `desk_restart` | `sidedesk restart` | Starts the agent's session afresh |
| `desk_elements`, `desk_press`, `desk_focus`, `desk_set_value`, `desk_menu` | `sidedesk elements` … | Buttons, fields and menus by name (screen mode) |

`sidedesk help` lists every command. Add `--json` for JSON, or `--dry-run` to see what would happen.

## Security and privacy

- **Local only.** The app listens on a socket that only your own user can open. Any program you run can use it
  while Sidedesk is on, as with any local tool you install. Turn Sidedesk off from its menu when you don't want that.
- **Screen Sharing is switched on.** Screen Sharing also accepts connections from your network, from the accounts
  allowed to use it. The agent account is a standard account, not an administrator, and has a random 28-character
  password kept in your login keychain. You can limit Screen Sharing to specific users in System Settings › Sharing.
- **The agent account is separate.** It has its own files, clipboard and apps. To give it files, put them in
  `/Users/Shared/Sidedesk/files`. It never signs in to an Apple Account. On first login, the helper only presses
  "later" and "skip" choices, never terms or sign-ins.
- **Screen mode permissions.** Accessibility lets Sidedesk press buttons and type in apps on its screen. Screen
  Recording lets it take screenshots of that screen only. Your own screens are never captured.
- **Nothing is sent anywhere.** Screenshots stay in `~/Library/Caches/app.grabwell.sidedesk/Screenshots`, and only
  the newest 20 are kept.

How it works inside, and what was measured on macOS along the way: [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md).

## Requirements

A Mac with Apple silicon and macOS 14.4 or later. Account mode was developed and tested on macOS 27.

## Removing it

Quit the app and delete it. The agent account stays until you delete it. On macOS 27, deleting an account from
Terminal needs an administrator's name and password:

```
sudo sysadminctl -deleteUser sidedesk -adminUser YOUR_ADMIN_NAME -adminPassword -
```

Then remove `/Users/Shared/Sidedesk` and the "Sidedesk account" item in Keychain Access.

## Build from source

```
./scripts/build-app.sh          # build/Grabwell Sidedesk.app
swift test                      # the tests use pretend systems: nothing on your Mac is touched
```

## Licence

MIT: see [LICENSE](LICENSE). Screen mode's virtual screen is adapted from Crisp (MIT): see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). Changes are listed in [CHANGELOG.md](CHANGELOG.md).
