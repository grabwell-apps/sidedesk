import Foundation
import ControlProtocol
import DeskCore
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

// sidedesk: the command line and MCP server for the Sidedesk app, and the helper inside the agent account.
// It talks to the running app over a socket only this user can open; nothing goes over the network.

let socketPath = LocalControlPath.socket()
/// The app's name as people see it: from the Info.plist of the app this tool lives in (Contents/Helpers/sidedesk,
/// also when reached through the ~/.local/bin link), which build-app.sh writes from APP_NAME in app.env.
let appName: String = {
    let me = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    let info = me.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
    let plist = (try? Data(contentsOf: info)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    return plist?["CFBundleDisplayName"] as? String ?? plist?["CFBundleName"] as? String ?? "the Sidedesk app"
}()
let executableName = "Sidedesk"
let version = "0.2.1"

func eprint(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
func out(_ s: String) { FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!) }

func encode(_ j: some Encodable, pretty: Bool = false) -> String {
    let e = JSONEncoder()
    e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
    return (try? e.encode(j)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
}

/// The path agents should use for this tool: the link in ~/.local/bin when it points here, else this binary.
let toolPath: String = {
    let link = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/sidedesk").path
    let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link), URL(fileURLWithPath: dest).resolvingSymlinksInPath().path == me { return link }
    return me
}()

func notConnected() -> CommandResult {
    .fail(.appNotRunning, "\(appName) isn't running. Open it (it lives in the menu bar), then try again.")
}

/// The agent account to work in, when it's pinned: `--account <name>` or SIDEDESK_ACCOUNT. Without it the command
/// line uses the default account, and the MCP server asks the app for an account of its own (see `sessionAccount`).
var pinnedAccount: String? = ProcessInfo.processInfo.environment["SIDEDESK_ACCOUNT"].flatMap { $0.isEmpty ? nil : $0 }

func call(_ req: CommandRequest) -> CommandResult {
    do { return try LocalControlClient.request(req, path: socketPath) }
    catch { return notConnected() }
}

let usage = "Usage: sidedesk <command> [--json] [--dry-run]\n\n" + deskUsage + "\n" + """
    mcp                                     run as an MCP server on stdin/stdout
    skill                                   print instructions for AI agents (a SKILL.md)
    connect [claude-code|claude-desktop|cursor|codex|skill]
                                            how to connect an agent app
    version                                 this tool's version

    --account <name>                        work in that agent account (or set SIDEDESK_ACCOUNT); without it,
                                            commands go to the default account and each MCP session is given
                                            an account of its own
    """

// MARK: Skill text

let skill = """
---
name: sidedesk
description: Work in Mac apps on Sidedesk - a separate account (own screen, pointer, keyboard and clipboard) or a separate screen on the user's Mac - without touching the user's screen, pointer or keyboard. Open apps, take screenshots, click, type, press keys, scroll, drag and use menus.
---

# Sidedesk

Sidedesk is a place on this Mac for you to work in apps while the user keeps working on their own screen. Use the
`sidedesk` MCP tools (server `sidedesk mcp`) or the `sidedesk` command. It needs the Sidedesk app running (menu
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
\(deskUsage)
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
"""

// MARK: MCP server

struct Tool { let name: String; let description: String; let schema: JSON; let args: ([String: JSON]) -> [String]? }

func str(_ a: [String: JSON], _ k: String) -> String? {
    if let s = a[k]?.string { return s }
    if let n = a[k]?.number { return n == n.rounded() ? String(Int(n)) : String(n) }
    if let b = a[k]?.bool { return b ? "on" : "off" }
    return nil
}
func number(_ a: [String: JSON], _ k: String) -> String? {
    if let n = a[k]?.number { return String(Int(n.rounded())) }
    return a[k]?.string
}
func element(_ a: [String: JSON]) -> String? {
    if let n = a["element"]?.number { return "e\(Int(n))" }
    return a["element"]?.string
}
func schema(_ props: [String: (String, String)], required: [String] = []) -> JSON {
    var p: [String: JSON] = [:]
    for (k, v) in props { p[k] = .object(["type": .string(v.0), "description": .string(v.1)]) }
    p["dry_run"] = .object(["type": .string("boolean"), "description": .string("Only report what would happen")])
    return .object(["type": .string("object"), "properties": .object(p), "required": .array(required.map(JSON.string))])
}

let tools: [Tool] = [
    Tool(name: "desk_status", description: "Whether Sidedesk is on and ready, its mode (account or screen), its size, and the apps on it. Call this first.",
         schema: schema([:])) { _ in ["status"] },
    Tool(name: "desk_open", description: "Opens an app on the desk without disturbing the user (it never comes to the front of their screen), optionally with a file or URL. Screen mode: apps the user already has open are refused unless take is true, which moves ALL of that app's windows to the desk: only do that when the user asked.",
         schema: schema(["app": ("string", "app name as in /Applications (e.g. Safari, TextEdit) or bundle id"), "document": ("string", "file path or URL to open (optional)"),
                         "take": ("boolean", "screen mode: move an app the user already has open (only when the user asked)")], required: ["app"])) { a in
        guard let app = str(a, "app") else { return nil }
        return ["open", app] + (str(a, "document").map { [$0] } ?? []) + (a["take"]?.bool == true ? ["--take"] : [])
    },
    Tool(name: "desk_close", description: "Quits an app on the desk.",
         schema: schema(["app": ("string", "app name (or pid, screen mode)")], required: ["app"])) { a in str(a, "app").map { ["close", $0] } },
    Tool(name: "desk_screenshot", description: "A picture of the whole desk. Its pixels are desk coordinates for the other tools.",
         schema: schema([:])) { _ in ["screenshot"] },
    Tool(name: "desk_click", description: "Clicks a point in desk coordinates (or, in screen mode, an element by id). Account mode: a real click with the agent's own pointer. Screen mode: the click becomes the Accessibility action under the point (pressing a button or link, putting the caret in a field, selecting a row); custom-drawn areas can't be clicked there.",
         schema: schema(["element": ("string", "screen mode: element id from desk_elements, e.g. e12"), "x": ("number", "desk x"), "y": ("number", "desk y"),
                         "button": ("string", "left (default), right (context menu) or double")])) { a in
        var args = ["click"]
        if let e = element(a) { args.append(e) }
        else if let x = number(a, "x"), let y = number(a, "y") { args += [x, y] }
        else { return nil }
        if let b = str(a, "button"), b != "left" { args.append(b) }
        return args
    },
    Tool(name: "desk_type", description: "Types text into the focused field (account mode: of the app in front, or the one named; screen mode: of the desk app last opened or clicked, or the one named). Newlines press Return, tabs press Tab.",
         schema: schema(["text": ("string", "text to type"), "app": ("string", "app to type into (optional)")], required: ["text"])) { a in
        guard let t = str(a, "text") else { return nil }
        return ["type", t] + (str(a, "app").map { ["--app", $0] } ?? [])
    },
    Tool(name: "desk_key", description: "Presses a key or shortcut: return, tab, escape, delete, up, down, left, right, pageup, pagedown, home, end, f1-f12, or combinations like cmd+a, cmd+s, shift+tab, cmd+shift+z.",
         schema: schema(["keys": ("string", "e.g. return or cmd+s"), "app": ("string", "app to send it to (optional)")], required: ["keys"])) { a in
        guard let k = str(a, "keys") else { return nil }
        return ["key", k] + (str(a, "app").map { ["--app", $0] } ?? [])
    },
    Tool(name: "desk_scroll", description: "Scrolls at a point in desk coordinates. Positive lines scroll down.",
         schema: schema(["x": ("number", "desk x"), "y": ("number", "desk y"), "lines": ("number", "lines, e.g. 10 or -10")], required: ["x", "y", "lines"])) { a in
        guard let x = number(a, "x"), let y = number(a, "y"), let l = number(a, "lines") else { return nil }
        return ["scroll", x, y, l]
    },
    Tool(name: "desk_move", description: "Account mode: moves the agent's pointer (for hover menus and tooltips).",
         schema: schema(["x": ("number", "desk x"), "y": ("number", "desk y")], required: ["x", "y"])) { a in
        guard let x = number(a, "x"), let y = number(a, "y") else { return nil }
        return ["move", x, y]
    },
    Tool(name: "desk_drag", description: "Account mode: drags with the agent's pointer from one point to another (sliders, selections, moving things).",
         schema: schema(["x1": ("number", "start x"), "y1": ("number", "start y"), "x2": ("number", "end x"), "y2": ("number", "end y")], required: ["x1", "y1", "x2", "y2"])) { a in
        guard let x1 = number(a, "x1"), let y1 = number(a, "y1"), let x2 = number(a, "x2"), let y2 = number(a, "y2") else { return nil }
        return ["drag", x1, y1, x2, y2]
    },
    Tool(name: "desk_clipboard", description: "Account mode: reads the agent account's clipboard, or sets it when text is given (then paste with desk_key cmd+v: faster than typing long text).",
         schema: schema(["text": ("string", "text to put on the clipboard (omit to read it)")])) { a in
        str(a, "text").map { ["clipboard", "set", $0] } ?? ["clipboard"]
    },
    Tool(name: "desk_apps", description: "Lists the apps open on the desk.", schema: schema([:])) { _ in ["apps"] },
    Tool(name: "desk_restart", description: "Account mode: starts the agent account's session afresh (when it shows a lock screen or stops answering). Apps open there are closed.",
         schema: schema([:])) { _ in ["restart"] },
    Tool(name: "desk_elements", description: "Screen mode: lists buttons, fields, links, checkboxes and text on the desk with ids (e12), roles, labels, values and centre coordinates. Prefer acting on ids there: more reliable than coordinates.",
         schema: schema(["app": ("string", "only this desk app (optional)")])) { a in ["elements"] + (str(a, "app").map { [$0] } ?? []) },
    Tool(name: "desk_press", description: "Screen mode: presses a button, link, checkbox or menu button by element id.",
         schema: schema(["element": ("string", "element id, e.g. e12")], required: ["element"])) { a in element(a).map { ["press", $0] } },
    Tool(name: "desk_focus", description: "Screen mode: puts keyboard focus in a field by element id, so desk_type goes there.",
         schema: schema(["element": ("string", "element id")], required: ["element"])) { a in element(a).map { ["focus", $0] } },
    Tool(name: "desk_set_value", description: "Screen mode: replaces a text field's contents (or a slider's value) by element id. Some web forms only notice typed text: then use desk_focus and desk_type.",
         schema: schema(["element": ("string", "element id"), "text": ("string", "new value")], required: ["element", "text"])) { a in
        guard let e = element(a), let t = str(a, "text") else { return nil }
        return ["set", e, t]
    },
    Tool(name: "desk_menu", description: "Screen mode: chooses a menu bar command in a desk app, e.g. \"File > Save\" or \"Format > Font > Bold\".",
         schema: schema(["path": ("string", "menu path separated by >"), "app": ("string", "desk app (optional)")], required: ["path"])) { a in
        guard let p = str(a, "path") else { return nil }
        return ["menu", p] + (str(a, "app").map { ["--app", $0] } ?? [])
    },
]

let instructions = """
    Sidedesk is a place on the user's Mac for you to work in apps, so the user keeps their own screen, pointer and \
    keyboard. Call desk_status first: it says the mode. Open apps with desk_open (never on the user's screen) and \
    check every step with desk_screenshot. Account mode (the default) is a separate account with its own pointer and \
    keyboard: use coordinates from screenshots with desk_click, desk_type, desk_key, desk_scroll, desk_drag and \
    desk_clipboard, like a person would. In screen mode, read controls with desk_elements and act with desk_click / \
    desk_press / desk_focus + desk_type / desk_key / desk_menu, preferring element ids. When the user has set up \
    several agent accounts, this session is given one of its own (desk_status names it), so other agent sessions \
    never share its screen.
    """

func mcpReply(_ id: JSON, result: JSON) { out(encode(JSON.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))) }
func mcpError(_ id: JSON, _ code: Int, _ message: String) {
    out(encode(JSON.object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(Double(code)), "message": .string(message)])])))
}

func runMCP() -> Never {
    while let line = Swift.readLine(strippingNewline: true) {
        guard !line.isEmpty, let data = line.data(using: .utf8), let msg = try? JSONDecoder().decode(JSON.self, from: data) else { continue }
        let method = msg["method"]?.string ?? ""
        guard let id = msg["id"] else { continue } // notifications need no answer
        let params = msg["params"]
        switch method {
        case "initialize":
            let asked = params?["protocolVersion"]?.string ?? "2025-06-18"
            mcpReply(id, result: .object([
                "protocolVersion": .string(asked),
                "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string("sidedesk"), "version": .string(version)]),
                "instructions": .string(instructions),
            ]))
        case "ping":
            mcpReply(id, result: .object([:]))
        case "tools/list":
            mcpReply(id, result: .object(["tools": .array(tools.map { .object(["name": .string($0.name), "description": .string($0.description), "inputSchema": $0.schema]) })]))
        case "tools/call":
            let name = params?["name"]?.string ?? ""
            var args: [String: JSON] = [:]
            if case .object(let o)? = params?["arguments"] { args = o }
            guard let tool = tools.first(where: { $0.name == name }) else { mcpError(id, -32602, "Unknown tool \(name)"); continue }
            guard let a = tool.args(args) else {
                mcpReply(id, result: .object(["isError": .bool(true), "content": .array([.object(["type": .string("text"), "text": .string("Missing or invalid arguments for \(name).")])])]))
                continue
            }
            let r = runInSessionAccount(a, dryRun: args["dry_run"]?.bool ?? false, isStatus: name == "desk_status")
            if name == "desk_screenshot", r.code == .ok, let path = r.json["path"]?.string, let jpeg = jpegData(path) {
                mcpReply(id, result: .object([
                    "content": .array([
                        .object(["type": .string("image"), "mimeType": .string("image/jpeg"), "data": .string(jpeg.base64EncodedString())]),
                        .object(["type": .string("text"), "text": .string("Desk screenshot \(Int(r.json["width"]?.number ?? 0))×\(Int(r.json["height"]?.number ?? 0)) (pixels = desk coordinates), saved at \(path)")]),
                    ]),
                ]))
                continue
            }
            mcpReply(id, result: .object([
                "isError": .bool(r.code != .ok),
                "content": .array([.object(["type": .string("text"), "text": .string(r.text + "\n\n" + encode(r.json))])]),
                "structuredContent": .object(["code": .number(Double(r.code.rawValue)), "result": r.json]),
            ]))
        case "resources/list":
            mcpReply(id, result: .object(["resources": .array([])]))
        default:
            mcpError(id, -32601, "Method not found: \(method)")
        }
    }
    exit(0)
}

// MARK: The session's own agent account

/// The account this MCP session holds, once the app has given it one.
var claimedAccount: String?

/// The account this session works in: the pinned one, the one it holds, or one the app hands it now. A failure
/// comes back only when every account is taken (older apps have no claims: their one account is used).
func sessionAccount() -> (account: String?, failure: CommandResult?) {
    if let a = claimedAccount { return (a, nil) }
    let r = call(CommandRequest(["claim"] + (pinnedAccount.map { [$0] } ?? [])))
    if r.code == .ok {
        claimedAccount = r.json["account"]?.string   // none in screen mode
        return (claimedAccount ?? pinnedAccount, nil)
    }
    if r.json["busy"]?.bool == true { return (nil, r) }
    return (pinnedAccount, nil)   // an older app, Sidedesk off or not running: the command itself says what's wrong
}

/// Runs a tool's command in the session's account. If that account was taken away (removed in settings, or held
/// by another session after the app restarted), it asks for another one and tries once more.
func runInSessionAccount(_ args: [String], dryRun: Bool, isStatus: Bool) -> CommandResult {
    for attempt in 0..<2 {
        let (account, failure) = sessionAccount()
        if let failure {
            guard isStatus else { return failure }
            var r = run(CommandRequest(args, dryRun: dryRun))
            r.text += "\n\n" + failure.text
            return r
        }
        let r = run(CommandRequest(args, dryRun: dryRun, account: account))
        let lost = r.json["accountGone"]?.bool == true || r.json["busy"]?.bool == true
        if lost, attempt == 0, pinnedAccount == nil, claimedAccount != nil { claimedAccount = nil; continue }
        return r
    }
    return notConnected()
}

/// The screenshot as JPEG for agents: a fifth of the PNG's size, same pixels-per-point.
func jpegData(_ path: String) -> Data? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? data as Data : nil
}

/// Screen mode: captures the desk with this process's own Screen Recording permission (the terminal's or the agent's)
/// when the app may not.
func localShot(display: UInt32, width: Int, height: Int, path: String?) -> CommandResult {
    guard CGPreflightScreenCaptureAccess() else { return .fail(.unavailable, "Neither the app nor this terminal may record the screen. Allow Screen Recording for Sidedesk in its settings.") }
    var result = CommandResult.fail(.unavailable, "Screenshot failed.")
    let sem = DispatchSemaphore(value: 0)
    Task {
        defer { sem.signal() }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let d = content.displays.first(where: { $0.displayID == display }) else { return }
            let cfg = SCStreamConfiguration(); cfg.width = width; cfg.height = height; cfg.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg)
            let url: URL
            if let path { url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
            else {
                let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("\(LocalControlPath.bundleID)/Screenshots")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss-SSS"
                url = dir.appendingPathComponent("desk-\(f.string(from: Date())).png")
            }
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            guard CGImageDestinationFinalize(dest) else { return }
            result = CommandResult(.ok, url.path, .object(["path": .string(url.path), "width": .number(Double(img.width)), "height": .number(Double(img.height)), "capturedBy": .string("command line")]))
        } catch {
            result = .fail(.unavailable, "Screenshot failed: \(error.localizedDescription)")
        }
    }
    sem.wait()
    return result
}

/// Sends a request; a screen-mode screenshot the app may not take is taken here instead.
func run(_ req: CommandRequest) -> CommandResult {
    let r = call(req)
    if r.code == .unavailable, r.json["needs"]?.string == "screenRecording", let d = r.json["display"]?.number {
        let a = req.args
        let path = a.count > 1 && (a[0] == "screenshot" || a[0] == "shot") ? a[1] : nil
        return localShot(display: UInt32(d), width: Int(r.json["width"]?.number ?? 0), height: Int(r.json["height"]?.number ?? 0), path: path)
    }
    return r
}

// MARK: Connecting agent apps

func connectText(_ client: String?) -> String? {
    let claudeCode = "claude mcp add sidedesk -- \(toolPath) mcp"
    let json = """
        {
          "mcpServers": {
            "sidedesk": { "command": "\(toolPath)", "args": ["mcp"] }
          }
        }
        """
    let codex = """
        [mcp_servers.sidedesk]
        command = "\(toolPath)"
        args = ["mcp"]
        """
    let skillCmd = "mkdir -p ~/.claude/skills/sidedesk && \(toolPath) skill > ~/.claude/skills/sidedesk/SKILL.md"
    switch client?.lowercased() {
    case nil:
        return """
            Connect an agent app to Sidedesk (the app must be running):

            Claude Code (plugin with the MCP server and the skill):
                /plugin marketplace add grabwell-apps/sidedesk
                /plugin install sidedesk@grabwell
              or just the MCP server:
                \(claudeCode)

            Claude Desktop, Cursor and other MCP apps: add this to their MCP settings
            (Claude Desktop: Settings › Developer › Edit Config; Cursor: ~/.cursor/mcp.json)
            \(json)

            Codex (~/.codex/config.toml):
            \(codex)

            The skill on its own (instructions for agents that run commands):
                \(skillCmd)
            """
    case "claude-code", "claude", "claudecode": return claudeCode
    case "claude-desktop", "desktop", "cursor", "json", "mcp": return json
    case "codex": return codex
    case "skill": return skillCmd
    default: return nil
    }
}

// MARK: Main

var argv = Array(CommandLine.arguments.dropFirst())
var forceJSON = false, dryRun = false
if let i = argv.firstIndex(of: "--account") {
    guard i + 1 < argv.count else { eprint("--account needs an agent account's name"); exit(2) }
    pinnedAccount = argv[i + 1]
    argv.removeSubrange(i...(i + 1))
}
argv.removeAll { a in
    switch a {
    case "--json": forceJSON = true; return true
    case "--dry-run": dryRun = true; return true
    default: return false
    }
}
if argv.first == "desk" { argv.removeFirst() }   // `sidedesk desk open …` reads naturally too
let json = forceJSON || isatty(STDOUT_FILENO) == 0

switch argv.first {
case nil, "help", "--help", "-h":
    out(usage)
    exit(argv.isEmpty ? 2 : 0)
case "version", "--version":
    out(version)
    exit(0)
case "skill":
    out(skill)
    exit(0)
case "connect":
    guard let text = connectText(argv.dropFirst().first) else {
        eprint("sidedesk connect [claude-code|claude-desktop|cursor|codex|skill]")
        exit(2)
    }
    out(text)
    exit(0)
case "session-helper":
    // Runs inside the agent account (started there by launchd), not for people to call.
    AgentHelperServer.run()
case "mcp":
    runMCP()
default:
    let r = run(CommandRequest(argv, dryRun: dryRun, account: pinnedAccount))
    if json { out(encode(r.json, pretty: isatty(STDOUT_FILENO) != 0)) }
    else if r.code == .ok { out(r.text) }
    if r.code != .ok { eprint(r.text) }
    exit(r.code.rawValue)
}
