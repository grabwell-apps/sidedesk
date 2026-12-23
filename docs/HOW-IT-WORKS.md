# How Sidedesk works

## Account mode

Sidedesk creates a hidden standard account (`sidedesk` by default) and keeps a Screen Sharing connection to it open
from its own built-in viewer, to this Mac's own server on 127.0.0.1:5900:

- **Sign-in:** RFB 3.889 with Apple's sign-in (security type 30: Diffie-Hellman with a 4096-bit prime; the
  credentials block is encrypted with AES-128 keyed by the MD5 of the shared secret). Not asking for a session
  switch (ClientInit 0x81) makes the server sign the account in to a virtual session of its own and hand the
  connection to that session's Screen Sharing agent. Your session and screen are untouched.
- **Pictures:** raw pixel updates, 32 bits little-endian; the screen is reported in points through Apple's
  pseudo-encoding 1105. Screenshots are scaled to points, so their pixels are the coordinates agents click.
- **Input:** pointer and key events, sent 1.5 s after connecting at the earliest (the server drops earlier ones).
  ⌘ is Super_L, ⌥ is Meta_L. Scrolling uses Apple's message 0x17 (standard wheel buttons are ignored).
- **Health:** a 1-pixel update is requested every 10 s; no answer means reconnect (the server can keep a dead
  connection after the session logs out).
- **Helper:** `sidedesk session-helper`, a LaunchAgent in the agent account, answers line-JSON requests on
  `/Users/Shared/Sidedesk/helper-<account>.sock`: open, activate, quit, apps, windows, clipboard, logout, prepare.
  "prepare" turns the account's screen saver and screen lock off (keys don't reach a lock screen) and copies your
  trackpad, mouse and keyboard settings into it.
- **First login:** macOS 27 shows Apple Account and Age Range screens that settings written ahead of time can't skip.
  While Setup Assistant runs in the agent account (and only then), Sidedesk reads the words on its screen with Vision
  and presses the known later/skip choice of each screen. It never signs in or accepts terms. English labels only.

Measured on macOS 27.2.1 while building it (first with a test account, then with fresh accounts set up by the app):

| Tried | Result |
|---|---|
| Sign in as the other account, no session select | ✅ server logs it in (virtual display 1512×982 pt, 3024×1964 px) and hands the connection to that session's agent |
| Pictures, Screen Sharing started with `launchctl` | ❌ all black: macOS refuses the helper screen capture there ("TCC Disallow") and never asks for Apple's own helpers; input is then ignored too |
| Pictures after Screen Sharing was switched off and on once in System Settings | ✅ (System Settings grants it; `launchctl`/kickstart can't) |
| Click, typing, ⌘ shortcuts (⌘ = Super, ⌥ = Meta), Apple's scroll message 0x17 | ✅ in Terminal and Safari. Standard RFB wheel buttons are ignored |
| Keys in the first ~1 s after signing in | ❌ dropped by the server; the viewer now waits 1.5 s |
| You's pointer | ✅ never moved (checked before/after every run) |
| The agent's clipboard | ✅ separate from your |
| Session after disconnect / restart | ✅ stays signed in; a logged-out session is signed in again on the next connection (fresh session ready in ~10 s, helper ~28 s) |
| Idle 20 min | ❌ the agent's screen saver started and locked its screen; keys don't reach that lock screen. Fixed by turning the screen saver and screen lock off in that account (helper `prepare`, every connection); a locked session is recovered with `sidedesk restart` (log out + sign in) |
| You's trackpad after the agent's session signed in | ❌ found in use: tap-to-click, three-finger drag and gestures fell back to macOS defaults, because a session signing in applies its own trackpad/mouse/keyboard settings to the one physical device. Fixed: setup copies your input settings into the agent account, every connection syncs them through the helper, and the app re-applies your own settings (`activateSettings -u`) after connecting |
| Server kept a dead connection after the session logged out | fixed: a 1-pixel picture is asked for every 10 s, and the viewer reconnects when it doesn't come |
| Setup of a fresh account (the first agent account), with the administrator password | ✅ account, shared folder, keychain item, Screen Sharing access: 8.6 s including the password prompt. The session started in the background; your pointer and trackpad unchanged |
| Setup Assistant in the fresh account | ❌ still showed: Apple Account sign-in ("Other Sign-In Options" → "Sign in Later in Settings" → Skip), the new **Age Range** pane (Adult), then a "welcome" screen (Get Started). Clicked through with its own click command, about 1 min. Its record afterwards had one key we hadn't seeded (`LastSeenAgeRangeSelectionProductVersion`) plus a separate privacy-pane record; setup now writes both |
| Second fresh account (a throwaway one) with those keys | ❌ the Apple Account pane still showed: it can't be skipped by settings written ahead of time. A second account also failed to be created at first: full names must be unique (the first account's full name was taken); setup now names others "Sidedesk (name)" and reports macOS's own error |
| Deleting an agent account (macOS 27) | ❌ as root, `sysadminctl -deleteUser` and `dscl . -delete` both fail with -14120 (permission), even from a system launchd job: macOS wants an administrator's name and password given to it directly (`sysadminctl -deleteUser NAME -adminUser ADMIN -adminPassword -`, typed in Terminal). Home folders can be removed as root. A future "Remove agent account" button would need to ask for those itself. The shared folder is now owned by root and writable by group staff, so a second account doesn't take it over |
| First-login pilot (new) | ✅ while Setup Assistant runs in the agent's session (checked by its process), the app reads the words on the agent's screen (Vision text recognition) and presses the known later/skip choice: Skip, Don't Use, Sign in Later in Settings, Set Up Later, Other Sign-In Options, Adult, Get Started, Not Now, Later, Continue. Never signs in or agrees to terms. Confirmation buttons rank first (the dimmed pane behind stays readable; the first version kept pressing it); a choice pressed 3 times without effect is passed over. On the throwaway account it went from the Apple Account pane to the desktop with no one touching it, and the helper started. English labels only: a Mac in another language would need them translated |
| Helper in the fresh account | ❌ never started: launchd's exit reason was "code signing". The setup script had `cp`'d the tool over an existing copy, and macOS kills a signed binary that was rewritten in place (it remembers the old signature for that file). Fixed: setup and the app always copy to a new file and rename it into place (`FileManager.replaceItemAt` can also keep the old file, so it's no longer used), and the app replaces a copy that won't start even when its bytes match. launchd retried on its own within 5 s. Updating the tool later works too (new binary, helper restarted in seconds; macOS doesn't tie the background item to the old binary) |
| Helper starting long after the session (behind first-login screens) | fixed: "prepare" was only tried for ~20 s after connecting; the 10 s connection check now retries it until it goes through. Checked: screen lock off, idle time 0, your trackpad settings in the agent account |

## Screen mode

A virtual display made with CoreGraphics' `CGVirtualDisplay` (adapted from Crisp, MIT), placed where it only touches
your screens at a corner. Apps opened there are driven in the background through Accessibility: clicks become
button presses, focus changes or selections, and keys go only to the desk app, so your pointer and keyboard focus
stay where they are. It needs Accessibility, and Screen Recording for screenshots (of the desk only).

## Timers

- Account mode: apps in the agent account listed every 2 s while on; the connection checked every 10 s (reconnect
  after 1–2 s if it doesn't answer; failed sign-ins retried after 5 s, refused ones after 30 s); a black picture
  looked at again at every check; "prepare" retried at every check until it goes through; the first-login helper
  looks and presses every 2.5 s while Setup Assistant runs (at most 60 steps).
- Screen mode: once a second, windows of desk apps that strayed off the desk are moved back and quit apps forgotten;
  `open` waits up to 15 s for a window.
- Settings window: the preview refreshes every 1 s (screen mode) or 2 s (account mode) while it's open.
