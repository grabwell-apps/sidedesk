---
name: sidedesk
description: Work in Mac apps on Sidedesk - a separate account (own screen, pointer, keyboard and clipboard) or a separate screen on the user's Mac - without touching the user's screen, pointer or keyboard. Open apps, take screenshots, click, type, press keys, scroll, drag and use menus.
---

# Sidedesk

Sidedesk is a place on this Mac for you to work in apps while the user keeps working on their own screen. Use the
`sidedesk` MCP tools (server `sidedesk mcp`) or the `sidedesk` command. It needs Grabwell Sidedesk running (menu
bar) and turned on. Call `desk_status` / `sidedesk status` first: it says which mode the desk is in and whether it's
ready.

- **account mode** (the default): a separate hidden account with its own screen, pointer, keyboard and clipboard.
  Work like a person: take a screenshot, then click, type, press keys, scroll and drag at coordinates. Element ids
  and menus by name don't exist there: click menus, or use their shortcuts. Files you open must be readable by that
  account: put them in /Users/Shared/Sidedesk/files.
- **screen mode**: a separate screen in the user's own session. Apps there are driven through Accessibility, so
  prefer element ids from `desk_elements` / `sidedesk elements`.

    sidedesk status
    sidedesk open Safari https://example.com     # never brings anything to the user's screen
    sidedesk screenshot                          # prints the PNG's path; pixels = desk coordinates
    sidedesk click 400 300
    sidedesk type "hello" && sidedesk key return
    sidedesk elements                            # screen mode: ids like e12, with roles, labels and centres
    sidedesk menu "File > Save"                  # screen mode

All commands:

```
status                                  where the desk is, its state, apps, permissions
on|off                                  turn Sidedesk on or off
mode account|screen                     an account of its own (own pointer, keyboard and clipboard),
                                        or a screen next to yours
setup [account]                         create an agent account (asks for an admin password once); with
                                        one set up already, a new name adds a second desk
restart                                 start the agent account's session afresh
account <name>                          make another agent account the default (one set up already)
accounts                                every agent account, its state and which session holds it
account remove <name>                   stop using an extra agent account (the account stays on the Mac)
claim [account] | release               hold an agent account for this session (MCP does this itself)
size <WxH> [hidpi]                      change the desk screen's size (screen mode)
open <app> [file|url] [--take]          open an app on the desk
close <app>                             quit an app on the desk
apps                                    apps on the desk
screenshot [path]                       PNG of the desk (pixels = desk coordinates)
click <x> <y>|<id> [right|double]       click at desk coordinates (or an element, screen mode)
move <x> <y>                            move the agent's pointer (account mode)
drag <x1> <y1> <x2> <y2>                drag with the agent's pointer (account mode)
type <text> [--app <app>]               type into the focused field
key <keys> [--app <app>]                e.g. return, tab, cmd+a, shift+tab, escape
scroll <x> <y> <lines>                  scroll at a point (positive = down)
clipboard [set <text>]                  the agent account's clipboard (account mode)
elements [app]                          buttons, fields, links and text, with ids (screen mode)
press <id> | focus <id>                 press a button / put the caret in a field (screen mode)
set <id> <text>                         set a field's text or a slider's value (screen mode)
menu "<Menu > Item>" [--app <app>]      choose a menu command, e.g. "File > Save" (screen mode)
```

- Check the result with a screenshot after every step that changes something.
- Coordinates are points of the desk's screen, the same as the screenshot's pixels.
- In account mode, long text is faster through the clipboard: `desk_clipboard` with the text, then `desk_key cmd+v`.
- If the screen shows a lock screen or stops answering, `sidedesk restart` starts the agent's session afresh.
- With several agent accounts, each MCP session is given one of its own (desk_status names it), so two agents never
  share a screen. If every account is taken, the tools say so: ask the user to add one in Sidedesk's settings.
  From the command line, `--account <name>` (or SIDEDESK_ACCOUNT) picks the account; `sidedesk accounts` lists them.
- Screen mode: only apps on the desk can be touched. An app the user already has open is refused unless you pass
  --take (take: true), which moves all its windows to the desk: only when the user asked.
- Add `--json` for JSON (automatic when piped) and `--dry-run` to see what would happen. Exit codes: 0 ok,
  2 invalid arguments, 3 app not running, 6 version mismatch, 7 unavailable, 9 not found.
