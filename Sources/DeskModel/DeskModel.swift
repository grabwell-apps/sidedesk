import Foundation
import CoreGraphics
import Combine
import DeskCore
@_exported import ControlProtocol

/// Where agents work.
public enum DeskMode: String, Codable, Sendable, CaseIterable {
    /// A virtual screen next to the user's, apps driven in the background through Accessibility.
    case screen
    /// A hidden account of its own, reached through this Mac's Screen Sharing: its own pointer and keyboard.
    case account
}

/// Sidedesk settings (saved under "Sidedesk").
public struct DeskPrefs: Codable, Equatable, Sendable {
    public var enabled = false
    public var mode = DeskMode.account
    /// The agent's own account (account mode): the default one, used by requests that name no account.
    public var account = AgentAccount.defaultName
    /// More agent accounts kept connected beside `account`, so several agent sessions each get a desk of their own.
    public var accounts: [String] = []
    /// In points.
    public var width = 1440
    public var height = 900
    /// Sharper, but screenshots are still taken at one pixel per point.
    public var hiDPI = false
    /// Put the desk where it only touches your screens at a corner, so the pointer rarely strays onto it.
    public var cornerPlacement = true
    public init() {}
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        enabled = c(.enabled, enabled); width = c(.width, width); height = c(.height, height)
        hiDPI = c(.hiDPI, hiDPI); cornerPlacement = c(.cornerPlacement, cornerPlacement)
        mode = c(.mode, mode); account = c(.account, account); accounts = c(.accounts, accounts)
    }
    /// Every agent account in use, the default first.
    public var allAccounts: [String] { [account] + accounts.filter { $0 != account } }
}

/// An app the agent works in. Its windows are kept on the desk.
public struct DeskApp: Equatable, Sendable, Identifiable {
    public var pid: Int32
    public var name: String
    public var id: Int32 { pid }
}

/// Sidedesk: a place of its own for AI agents, with apps on it driven in the background so the user keeps
/// their pointer and keyboard. Agents may only touch apps that were put on the desk, at points on the desk.
@MainActor
public final class DeskModel: ObservableObject {
    public static let displayName = "Sidedesk"
    public static let sizes: [(Int, Int)] = [(1280, 800), (1440, 900), (1600, 1000), (1920, 1080), (1920, 1200)]
    public let system: DeskSystem
    /// One Screen Sharing connection per agent account (account mode).
    public private(set) var accountDesks: [String: AccountDeskSystem] = [:]
    /// Accounts whose connection has been started since the last rebuild.
    private var startedAccounts: Set<String> = []
    /// The connection given at init, used for the first account that needs one (the default, normally).
    private var spareDesk: AccountDeskSystem?
    private let makeAccountDesk: () -> AccountDeskSystem
    private let screens: VirtualScreens
    private let store: SettingsStore<DeskPrefs>
    @Published public var prefs: DeskPrefs {
        didSet {
            guard prefs != oldValue else { return }
            store.save(prefs)
            if prefs.enabled != oldValue.enabled || prefs.mode != oldValue.mode
                || (prefs.enabled && prefs.mode == .screen && (prefs.width, prefs.height, prefs.hiDPI) != (oldValue.width, oldValue.height, oldValue.hiDPI)) {
                rebuild()
            } else if prefs.allAccounts != oldValue.allAccounts {
                // Adding or removing an account leaves the other accounts' connections alone.
                syncAccounts()
            }
        }
    }
    @Published public private(set) var displayID: CGDirectDisplayID?
    @Published public private(set) var apps: [DeskApp] = []
    /// Where keystrokes go when no app is named: the app last opened or clicked.
    @Published public private(set) var current: Int32?
    @Published public internal(set) var lastShot: URL?
    /// Apps running in each agent account (account mode), refreshed every two seconds.
    @Published public internal(set) var accountAppsByAccount: [String: [AccountApp]] = [:]
    /// Each agent account's connection state (published so windows follow it).
    @Published public private(set) var accountStates: [String: AccountDeskState] = [:]
    /// Which session holds which agent account: the process id of its MCP server (or other client).
    @Published public internal(set) var holders: [String: Int32] = [:]
    /// When a request that named no account last acted on one (older clients, the command line): such an account
    /// isn't handed to a new session for `unclaimedHold`, so a session already working there isn't joined by another.
    var unclaimedUse: [String: Date] = [:]
    public var unclaimedHold: TimeInterval = 30 * 60
    /// Whether a holder's process still runs (claims end when it does).
    public var isAlive: (Int32) -> Bool = { pid in kill(pid, 0) == 0 || errno == EPERM }
    @Published public internal(set) var settingUp = false
    public let shotsDirectory: URL
    private var timer: Timer?
    private var placed = false
    /// When focus last moved into a field: keystrokes sent at once can lose the first character.
    private var focusedAt = Date.distantPast
    public var focusSettle: TimeInterval = 0.4
    /// How long `open` waits for a window.
    public var windowTimeout: TimeInterval = 15

    /// `account` is the connection for the first agent account; `makeAccount` makes one for each further account.
    public init(system: DeskSystem, account: AccountDeskSystem = FakeAccountDesk(), makeAccount: (() -> AccountDeskSystem)? = nil,
                screens: VirtualScreens, defaults: UserDefaults = .standard, shotsDirectory: URL? = nil) {
        self.system = system
        spareDesk = account
        makeAccountDesk = makeAccount ?? { FakeAccountDesk() }
        self.screens = screens
        store = SettingsStore(defaults: defaults, key: "Sidedesk")
        prefs = store.load(DeskPrefs())
        self.shotsDirectory = shotsDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app.grabwell.sidedesk/Screenshots", isDirectory: true)
        if prefs.enabled { rebuild() }
    }

    // MARK: Agent accounts

    /// The default account's connection.
    public var accountSystem: AccountDeskSystem { accountDesk(prefs.account) }
    public var accountState: AccountDeskState { accountDesks[prefs.account]?.state ?? .off }
    public var accountApps: [AccountApp] { accountAppsByAccount[prefs.account] ?? [] }

    /// The connection for an account, made (not started) when first asked for.
    public func accountDesk(_ name: String) -> AccountDeskSystem {
        if let d = accountDesks[name] { return d }
        let d = spareDesk ?? makeAccountDesk()
        spareDesk = nil
        d.onChange = { [weak self, weak d] in
            MainActor.assumeIsolated {
                guard let self, let d, self.accountDesks[name] === d else { return }
                self.accountStates[name] = d.state
            }
        }
        accountDesks[name] = d
        return d
    }

    public func isReady(account name: String) -> Bool {
        guard prefs.enabled, prefs.mode == .account, let d = accountDesks[name] else { return false }
        return d.state == .ready || d.state == .blackScreen
    }

    /// Starts a connection for every listed account that has none yet, and ends those of accounts no longer listed.
    func syncAccounts() {
        let listed = prefs.allAccounts
        for name in Array(accountDesks.keys) where !listed.contains(name) {
            accountDesks[name]?.stop()
            accountDesks[name] = nil
            startedAccounts.remove(name)
            accountStates[name] = nil; accountAppsByAccount[name] = nil; holders[name] = nil; unclaimedUse[name] = nil
        }
        guard prefs.enabled, prefs.mode == .account else { return }
        for name in listed where !startedAccounts.contains(name) {
            startedAccounts.insert(name)
            accountDesk(name).start(account: name)
        }
    }

    /// Global screen rectangle of the desk (zero until it's online).
    public var bounds: CGRect {
        if prefs.mode == .account { return CGRect(origin: .zero, size: accountSystem.screenSize) }
        return displayID.map { system.bounds(of: $0) } ?? .zero
    }
    public var isReady: Bool {
        guard prefs.enabled else { return false }
        if prefs.mode == .account { return isReady(account: prefs.account) }
        return bounds.width > 0
    }

    public func shutdown() {
        timer?.invalidate(); timer = nil
        for d in accountDesks.values { d.stop() }
        startedAccounts = []
        if let id = displayID { screens.destroy(id) }
        displayID = nil
    }

    private func rebuild() {
        timer?.invalidate(); timer = nil
        if let id = displayID { screens.destroy(id); displayID = nil }
        apps = []; current = nil; placed = false; accountAppsByAccount = [:]
        for d in accountDesks.values { d.stop() }
        startedAccounts = []
        guard prefs.enabled else { return }
        if prefs.mode == .account {
            syncAccounts()
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshAccountApps() }
            }
            return
        }
        let scale = prefs.hiDPI ? 2 : 1
        displayID = screens.create(name: Self.displayName, width: prefs.width * scale, height: prefs.height * scale, hiDPI: prefs.hiDPI)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Once a second: put the desk at a corner when it first appears, forget apps that quit, and bring back any
    /// window of a desk app that isn't on the desk (new windows, or ones the app moved).
    /// Account mode, every two seconds: which apps run in each agent account.
    public func refreshAccountApps() {
        guard prefs.enabled, prefs.mode == .account else { if !accountAppsByAccount.isEmpty { accountAppsByAccount = [:] }; return }
        for name in prefs.allAccounts {
            guard isReady(account: name), let d = accountDesks[name] else {
                if accountAppsByAccount[name] != nil { accountAppsByAccount[name] = nil }
                continue
            }
            d.helper("apps", [:]) { [weak self] r in
                MainActor.assumeIsolated {
                    guard let self, case .success(let o) = r else { return }
                    let list = Self.apps(from: o)
                    if list != self.accountAppsByAccount[name] { self.accountAppsByAccount[name] = list }
                }
            }
        }
    }

    static func apps(from o: [String: Any]) -> [AccountApp] {
        ((o["apps"] as? [[String: Any]]) ?? []).map {
            AccountApp(name: $0["name"] as? String ?? "", pid: Int32($0["pid"] as? Int ?? 0), bundleID: $0["bundleID"] as? String ?? "", active: $0["active"] as? Bool ?? false)
        }
    }

    public func tick() {
        guard let id = displayID, bounds.width > 0 else { return }
        if !placed {
            placed = true
            if prefs.cornerPlacement { system.placeAtCorner(id) }
        }
        let alive = apps.filter { system.isRunning(pid: $0.pid) }
        if alive != apps { apps = alive }
        if let c = current, !apps.contains(where: { $0.pid == c }) { current = apps.last?.pid }
        let area = bounds
        for a in apps { _ = system.gather(pid: a.pid, into: area) }
    }

    // MARK: Coordinates

    public func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -bounds.minX, dy: -bounds.minY) }
    public func global(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x + bounds.minX, y: p.y + bounds.minY) }
    private func rectJSON(_ r: CGRect) -> JSON {
        let l = local(r)
        return .object(["x": .number(l.minX.rounded()), "y": .number(l.minY.rounded()), "width": .number(l.width.rounded()), "height": .number(l.height.rounded())])
    }
    private func rectText(_ r: CGRect) -> String {
        let l = local(r)
        return "at \(Int(l.midX)),\(Int(l.midY)) (\(Int(l.width))×\(Int(l.height)))"
    }

    // MARK: Commands

    public static let usage = deskUsage

    /// Runs a command. Slow ones (open, screenshot) answer later. A leading "desk" (older clients) is ignored.
    /// `account` names the agent account (nil: the default one); `holder` is the asking process (claims).
    public func handle(_ a: [String], dry: Bool, account: String? = nil, holder: Int32? = nil, done: @escaping (CommandResult) -> Void) {
        var args = a
        if args.first?.lowercased() == "desk" { args.removeFirst() }
        let take = args.contains("--take")
        args.removeAll { $0 == "--take" }
        var appArg: String?
        if let i = args.firstIndex(of: "--app"), i + 1 < args.count { appArg = args[i + 1]; args.removeSubrange(i...(i + 1)) }
        let cmd = args.first?.lowercased() ?? "status"
        let rest = Array(args.dropFirst())

        switch cmd {
        case "status", "list": return done(prefs.mode == .account ? accountStatus(account ?? prefs.account, holder: holder) : status())
        case "accounts": return done(accountsResult(holder: holder))
        case "claim": return done(claim(rest.first, holder: holder, dry: dry))
        case "release": return done(release(holder: holder, dry: dry))
        case "on", "off":
            let on = cmd == "on"
            if dry { return done(plan("turn Sidedesk \(cmd).", ["enabled": .bool(on)])) }
            prefs.enabled = on
            let onText = prefs.mode == .account ? "Sidedesk on, in its own account “\(prefs.account)”. Its session starts in the background within a few seconds."
                                                : "Sidedesk on (\(prefs.width)×\(prefs.height)). The screen appears within a second or two."
            return done(CommandResult(.ok, on ? onText : "Sidedesk off.",
                                      .object(["enabled": .bool(on)])))
        case "mode":
            guard let m = rest.first.flatMap({ DeskMode(rawValue: $0.lowercased()) }) else { return done(.fail(.invalidArguments, "sidedesk mode screen|account")) }
            if dry { return done(plan("put Sidedesk in \(m.rawValue) mode.", ["mode": .string(m.rawValue)])) }
            prefs.mode = m
            return done(CommandResult(.ok, m == .screen ? "Sidedesk: a screen next to yours." : "Sidedesk: an account of its own (\(prefs.account)).", .object(["mode": .string(m.rawValue)])))
        case "account":
            if rest.first?.lowercased() == "remove" { return done(removeAccount(rest.dropFirst().first, dry: dry)) }
            guard let name = rest.first, name.range(of: "^[a-z_][a-z0-9_-]{1,30}$", options: .regularExpression) != nil else {
                return done(.fail(.invalidArguments, "sidedesk account <name> (an account set up with `sidedesk setup`)"))
            }
            if dry { return done(plan("make “\(name)” the default agent account.", ["account": .string(name)])) }
            var p = prefs
            p.account = name
            p.accounts.removeAll { $0 == name }
            prefs = p
            return done(CommandResult(.ok, "Default agent account: \(name)", .object(["account": .string(name)])))
        case "setup":
            let name = rest.first ?? prefs.account
            if dry { return done(plan("set up the agent account “\(name)” (macOS asks for an administrator password).", ["account": .string(name)])) }
            return setUp(account: name, done: done)
        case "size":
            let p = rest.first?.lowercased().split(separator: "x").compactMap { Int($0) } ?? []
            guard p.count == 2, (640...3840).contains(p[0]), (480...2400).contains(p[1]) else { return done(.fail(.invalidArguments, "Give a size like 1440x900 (640x480 to 3840x2400).")) }
            if dry { return done(plan("make the desk \(p[0])×\(p[1]).", ["width": .number(Double(p[0])), "height": .number(Double(p[1]))])) }
            prefs.width = p[0]; prefs.height = p[1]; prefs.hiDPI = rest.contains { $0.lowercased() == "hidpi" }
            return done(CommandResult(.ok, "Desk size \(p[0])×\(p[1])\(prefs.hiDPI ? " HiDPI" : "")", .object(["width": .number(Double(p[0])), "height": .number(Double(p[1]))])))
        default: break
        }

        guard prefs.enabled else { return done(.fail(.unavailable, "Sidedesk is off. Turn it on in Sidedesk’s settings, or run `sidedesk on`.")) }
        if prefs.mode == .account { return handleAccount(cmd, rest, app: appArg, dry: dry, account: account, holder: holder, done: done) }
        guard isReady else { return done(.fail(.unavailable, "The desk screen is still starting. Try again in a second.")) }
        guard system.accessibilityGranted else { return done(.fail(.unavailable, DeskError.accessibilityNeeded.message)) }

        switch cmd {
        case "open": open(rest, take: take, dry: dry, done: done)
        case "close", "quit":
            guard let app = rest.first else { return done(.fail(.invalidArguments, "sidedesk close <app>")) }
            guard let d = deskApp(app) else { return done(notOnDesk(app)) }
            if dry { return done(plan("quit \(d.name).", ["app": .string(d.name)])) }
            system.quit(pid: d.pid)
            apps.removeAll { $0.pid == d.pid }
            if current == d.pid { current = apps.last?.pid }
            done(CommandResult(.ok, "Quit \(d.name)", .object(["app": .string(d.name)])))
        case "screenshot", "shot": screenshot(rest.first, done: done)
        case "elements", "ui":
            var pids = apps.map(\.pid)
            if let name = rest.first ?? appArg {
                guard let d = deskApp(name) else { return done(notOnDesk(name)) }
                pids = [d.pid]
            }
            done(elements(pids))
        case "click": done(click(rest, dry: dry))
        case "press", "focus":
            guard let id = elementID(rest.first) else { return done(.fail(.invalidArguments, "sidedesk \(cmd) <element id from `sidedesk elements`>")) }
            guard let e = checkedElement(id) else { return done(staleElement(id)) }
            if dry { return done(plan("\(cmd) \(e.role) “\(e.label)”.", ["element": .number(Double(id))])) }
            let ok = cmd == "press" ? system.press(element: id) : system.focus(element: id)
            if ok { current = e.pid; if cmd == "focus" || ["field", "textarea", "combobox"].contains(e.role) { focusedAt = Date() } }
            done(ok ? CommandResult(.ok, "\(cmd == "press" ? "Pressed" : "Focused") \(e.role) “\(e.label)”", .object(["element": .number(Double(id))]))
                    : .fail(.unavailable, "\(e.role) “\(e.label)” can't be \(cmd == "press" ? "pressed" : "focused") through Accessibility. Try `sidedesk click` on it, or a key."))
        case "set":
            guard let id = elementID(rest.first), rest.count >= 2 else { return done(.fail(.invalidArguments, "sidedesk set <element id> <text>")) }
            let text = rest.dropFirst().joined(separator: " ")
            guard let e = checkedElement(id) else { return done(staleElement(id)) }
            if dry { return done(plan("set \(e.role) “\(e.label)” to “\(text)”.", ["element": .number(Double(id))])) }
            done(system.setValue(element: id, text) ? CommandResult(.ok, "Set \(e.role) “\(e.label)”", .object(["element": .number(Double(id))]))
                                                    : .fail(.unavailable, "That element's value can't be set. Focus it (`sidedesk focus`) and use `sidedesk type`."))
        case "type":
            let text = rest.joined(separator: " ")
            guard !text.isEmpty else { return done(.fail(.invalidArguments, "sidedesk type <text>")) }
            switch keyTarget(appArg) {
            case .failure(let r): done(r)
            case .success(let d):
                if dry { return done(plan("type \(text.count) characters into \(d.name).", ["app": .string(d.name)])) }
                let send = { [weak self] in
                    self?.system.type(pid: d.pid, text)
                    done(CommandResult(.ok, "Typed \(text.count) characters into \(d.name)", .object(["app": .string(d.name), "characters": .number(Double(text.count))])))
                }
                let wait = focusSettle - Date().timeIntervalSince(focusedAt)
                if wait > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + wait) { send() } } else { send() }
            }
        case "key", "keys":
            guard let s = rest.first, let k = DeskKey(parsing: s) else { return done(.fail(.invalidArguments, "sidedesk key <keys>, e.g. return, tab, escape, cmd+a, shift+tab, up")) }
            switch keyTarget(appArg) {
            case .failure(let r): done(r)
            case .success(let d):
                if dry { return done(plan("press \(s) in \(d.name).", ["app": .string(d.name)])) }
                if k == DeskKey(keyCode: 0, flags: DeskKey.command), system.selectAll(pid: d.pid) {
                    return done(CommandResult(.ok, "Selected all the text in \(d.name)'s focused field", .object(["app": .string(d.name), "keys": .string(s), "accessibility": .bool(true)])))
                }
                system.key(pid: d.pid, k)
                let shortcut = k.flags & (DeskKey.command | DeskKey.control) != 0
                done(CommandResult(.ok, "Pressed \(s) in \(d.name)" + (shortcut ? ". Apps in the background usually ignore ⌘/⌃ shortcuts: check the result, and prefer desk_menu for app commands or element actions." : ""),
                                   .object(["app": .string(d.name), "keys": .string(s), "shortcut": .bool(shortcut)])))
            }
        case "menu":
            let path = rest.joined(separator: " ").split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard path.count >= 2 else { return done(.fail(.invalidArguments, "sidedesk menu \"File > Save\"")) }
            guard let d = appArg.flatMap(deskApp) ?? current.flatMap({ c in apps.first { $0.pid == c } }) ?? apps.last else { return done(.fail(.unavailable, "No app is on the desk. Use `sidedesk open` first.")) }
            if dry { return done(plan("choose \(path.joined(separator: " › ")) in \(d.name).", ["app": .string(d.name)])) }
            done(system.menu(pid: d.pid, path: path) ? CommandResult(.ok, "Chose \(path.joined(separator: " › ")) in \(d.name). Commands for the whole app (New, Open, Close) work in the background; ones for the selected text (Select All, Copy, Bold) usually don't, so check the result.", .object(["app": .string(d.name)]))
                                                     : .fail(.notFound, "\(d.name) has no menu item \(path.joined(separator: " › ")) (or it's disabled)."))
        case "scroll":
            guard rest.count >= 3, let x = Double(rest[0]), let y = Double(rest[1]), let n = Int(rest[2]) else { return done(.fail(.invalidArguments, "sidedesk scroll <x> <y> <lines>")) }
            let p = global(CGPoint(x: x, y: y))
            guard bounds.contains(p), let pid = system.appAt(p), let d = apps.first(where: { $0.pid == pid }) else { return done(.fail(.notFound, "No desk app's window is at \(Int(x)),\(Int(y)).")) }
            if dry { return done(plan("scroll \(n) lines in \(d.name).", ["app": .string(d.name)])) }
            let ok = system.scroll(pid: pid, at: p, lines: n)
            done(CommandResult(.ok, ok ? "Scrolled \(d.name)" : "Sent a scroll to \(d.name); it has no scroll area Accessibility can move here, so it may be ignored",
                               .object(["app": .string(d.name), "accessibility": .bool(ok)])))
        default:
            done(.fail(.invalidArguments, "Unknown command “\(cmd)”.\n" + Self.usage))
        }
    }

    func plan(_ text: String, _ o: [String: JSON]) -> CommandResult {
        var o = o; o["dryRun"] = .bool(true)
        return CommandResult(.ok, "Would " + text, .object(o))
    }

    private func deskApp(_ key: String) -> DeskApp? {
        if let pid = Int32(key) { return apps.first { $0.pid == pid } }
        return apps.first { $0.name.caseInsensitiveCompare(key) == .orderedSame } ?? apps.first { $0.name.localizedCaseInsensitiveContains(key) }
    }
    private func notOnDesk(_ app: String) -> CommandResult {
        .fail(.notFound, "“\(app)” isn't on the desk. Apps on the desk: \(apps.isEmpty ? "none" : apps.map(\.name).joined(separator: ", ")).")
    }
    private func elementID(_ s: String?) -> Int? {
        guard var s else { return nil }
        if s.lowercased().hasPrefix("e") { s.removeFirst() }
        return Int(s)
    }
    /// The element, if it still exists, belongs to a desk app and sits on the desk.
    private func checkedElement(_ id: Int) -> DeskElement? {
        guard let e = system.element(id), apps.contains(where: { $0.pid == e.pid }), bounds.contains(CGPoint(x: e.frame.midX, y: e.frame.midY)) else { return nil }
        return e
    }
    private func staleElement(_ id: Int) -> CommandResult {
        .fail(.notFound, "Element e\(id) isn't on the desk any more. Run `sidedesk elements` again.")
    }

    /// Keystrokes go to an app's focused window; only allowed when that window is on the desk.
    private enum KeyTarget { case success(DeskApp), failure(CommandResult) }
    private func keyTarget(_ name: String?) -> KeyTarget {
        let d: DeskApp?
        if let name { d = deskApp(name) } else { d = current.flatMap { c in apps.first { $0.pid == c } } ?? (apps.count == 1 ? apps[0] : nil) }
        guard let d else {
            return .failure(apps.isEmpty ? .fail(.unavailable, "No app is on the desk. Use `sidedesk open` first.")
                                         : .fail(.invalidArguments, "Say which app with --app (on the desk: \(apps.map(\.name).joined(separator: ", "))), or click in one first."))
        }
        guard let f = system.focusedWindowFrame(pid: d.pid), bounds.contains(CGPoint(x: f.midX, y: f.midY)) else {
            return .failure(.fail(.unavailable, "\(d.name)'s active window isn't on the desk, so keystrokes could land somewhere else. Wait a second (it's being moved) and try again."))
        }
        return .success(d)
    }

    // MARK: Status

    func windowsJSON(_ pid: Int32) -> [JSON] {
        system.windows(pid: pid).map { w in .object(["title": .string(w.title), "frame": rectJSON(w.frame), "onDesk": .bool(bounds.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)))]) }
    }

    public func status() -> CommandResult {
        if prefs.mode == .account { return accountStatus(prefs.account) }
        let b = bounds
        var lines = ["Sidedesk: \(prefs.enabled ? (isReady ? "on, \(Int(b.width))×\(Int(b.height))" : "starting") : "off")"]
        lines.append("Accessibility: \(system.accessibilityGranted ? "allowed" : "not allowed")  Screen Recording: \(system.screenRecordingGranted ? "allowed" : "not allowed (screenshots)")")
        var appsJSON: [JSON] = []
        for a in apps {
            let ws = system.windows(pid: a.pid)
            lines.append("\(a.name)\(a.pid == current ? " (keys go here)" : ""): " + (ws.isEmpty ? "no windows" : ws.map { "“\($0.title)” \(rectText($0.frame))" }.joined(separator: "; ")))
            appsJSON.append(.object(["app": .string(a.name), "pid": .number(Double(a.pid)), "current": .bool(a.pid == current), "windows": .array(windowsJSON(a.pid))]))
        }
        if prefs.enabled && apps.isEmpty { lines.append("No apps yet: `sidedesk open <app>`.") }
        return CommandResult(.ok, lines.joined(separator: "\n"), .object([
            "enabled": .bool(prefs.enabled), "ready": .bool(isReady),
            "width": .number(b.width.rounded()), "height": .number(b.height.rounded()),
            "display": displayID.map { .number(Double($0)) } ?? .null,
            "accessibility": .bool(system.accessibilityGranted), "screenRecording": .bool(system.screenRecordingGranted),
            "apps": .array(appsJSON),
        ]))
    }

    // MARK: Open

    private func open(_ rest: [String], take: Bool, dry: Bool, done: @escaping (CommandResult) -> Void) {
        guard let name = rest.first else { return done(.fail(.invalidArguments, "sidedesk open <app> [file|url] [--take]")) }
        let doc = rest.count > 1 ? rest.dropFirst().joined(separator: " ") : nil
        if let r = system.runningApp(name), !apps.contains(where: { $0.pid == r.pid }) {
            guard take else {
                return done(.fail(.unavailable, "\(r.name) is already open on your screens. The desk only takes apps you aren't using: quit it first, or add --take to move all of its windows to the desk."))
            }
            if dry { return done(plan("move \(r.name)'s windows to the desk.", ["app": .string(r.name)])) }
            apps.append(DeskApp(pid: r.pid, name: r.name))
        }
        if dry { return done(plan("open \(name)\(doc.map { " with \($0)" } ?? "") on the desk.", ["app": .string(name)])) }
        system.open(name, document: doc) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e): done(.fail(e == .appNotFound(name) ? .notFound : .unavailable, e.message))
            case .success(let pid):
                let appName = self.system.appName(pid: pid) ?? name
                if !self.apps.contains(where: { $0.pid == pid }) { self.apps.append(DeskApp(pid: pid, name: appName)) }
                self.current = pid
                self.waitForWindow(pid: pid, name: appName, deadline: Date().addingTimeInterval(self.windowTimeout), done: done)
            }
        }
    }

    private func waitForWindow(pid: Int32, name: String, deadline: Date, done: @escaping (CommandResult) -> Void) {
        let area = bounds
        _ = system.gather(pid: pid, into: area)
        let ws = system.windows(pid: pid)
        let onDesk = ws.filter { area.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        if !onDesk.isEmpty && onDesk.count == ws.count {
            let text = "Opened \(name) on the desk (pages and documents may still be loading): " + onDesk.map { "“\($0.title)” \(rectText($0.frame))" }.joined(separator: "; ")
            return done(CommandResult(.ok, text, .object(["app": .string(name), "pid": .number(Double(pid)), "windows": .array(windowsJSON(pid))])))
        }
        guard Date() < deadline else {
            return done(.fail(.unavailable, ws.isEmpty ? DeskError.noWindow(name).message
                              : "\(name) opened, but \(ws.count - onDesk.count) of its windows couldn't be moved to the desk (it may be on a hidden Space). They'll be moved when they come to the front."))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated { self?.waitForWindow(pid: pid, name: name, deadline: deadline, done: done) }
        }
    }

    // MARK: Screenshot

    private func screenshot(_ path: String?, done: @escaping (CommandResult) -> Void) {
        guard let id = displayID else { return done(.fail(.unavailable, "The desk screen isn't on.")) }
        let b = bounds
        system.screenshot(display: id) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(.screenRecordingNeeded):
                // The command line can still capture with its own caller's permission.
                done(CommandResult(.unavailable, DeskError.screenRecordingNeeded.message, .object([
                    "needs": .string("screenRecording"), "display": .number(Double(id)),
                    "width": .number(b.width.rounded()), "height": .number(b.height.rounded()),
                ])))
            case .failure(let e): done(.fail(.unavailable, e.message))
            case .success(let shot):
                do {
                    let url = try self.save(shot.png, to: path)
                    self.lastShot = url
                    done(CommandResult(.ok, url.path, .object(["path": .string(url.path), "width": .number(Double(shot.width)), "height": .number(Double(shot.height))])))
                } catch {
                    done(.fail(.unavailable, "Couldn't save the screenshot: \(error.localizedDescription)"))
                }
            }
        }
    }

    /// Writes a screenshot; in the default folder only the newest 20 are kept.
    func save(_ png: Data, to path: String?) throws -> URL {
        if let path, !path.isEmpty {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            try png.write(to: url)
            return url
        }
        let fm = FileManager.default
        try fm.createDirectory(at: shotsDirectory, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let url = shotsDirectory.appendingPathComponent("desk-\(f.string(from: Date())).png")
        try png.write(to: url)
        let old = ((try? fm.contentsOfDirectory(atPath: shotsDirectory.path)) ?? []).filter { $0.hasPrefix("desk-") }.sorted().dropLast(20)
        for o in old { try? fm.removeItem(at: shotsDirectory.appendingPathComponent(o)) }
        return url
    }

    // MARK: Elements and clicks

    private func elements(_ pids: [Int32]) -> CommandResult {
        let list = system.elements(pids: pids, inside: bounds, limit: 400)
        let names = Dictionary(uniqueKeysWithValues: apps.map { ($0.pid, $0.name) })
        var lines: [String] = []
        var lastPID: Int32?
        for e in list {
            if e.pid != lastPID { lines.append("\(names[e.pid] ?? "?"):"); lastPID = e.pid }
            var l = "  e\(e.id) \(e.role)"
            if !e.label.isEmpty { l += " “\(e.label.count > 80 ? String(e.label.prefix(80)) + "…" : e.label)”" }
            if let v = e.value, !v.isEmpty, v != e.label { l += " = “\(v.count > 60 ? String(v.prefix(60)) + "…" : v)”" }
            l += " " + rectText(e.frame)
            if !e.enabled { l += " [disabled]" }
            lines.append(l)
        }
        if list.isEmpty { lines.append(apps.isEmpty ? "No apps on the desk." : "Nothing Accessibility can see on the desk (the app may draw its own controls; use a screenshot and keys).") }
        let json = list.map { e -> JSON in
            let l = local(e.frame)
            return .object(["id": .string("e\(e.id)"), "app": .string(names[e.pid] ?? ""), "role": .string(e.role), "label": .string(e.label),
                            "value": e.value.map(JSON.string) ?? .null, "enabled": .bool(e.enabled),
                            "x": .number(l.midX.rounded()), "y": .number(l.midY.rounded()), "frame": rectJSON(e.frame)])
        }
        return CommandResult(.ok, lines.joined(separator: "\n"), .object(["elements": .array(json), "count": .number(Double(list.count))]))
    }

    private func click(_ rest: [String], dry: Bool) -> CommandResult {
        var args = rest
        var kind = ClickKind.left
        if let last = args.last?.lowercased(), let k = ClickKind(rawValue: last) { kind = k; args.removeLast() }
        let point: CGPoint
        if args.count == 1, let id = elementID(args[0]) {
            // An element is acted on directly, even when another window covers it.
            guard let e = checkedElement(id) else { return staleElement(id) }
            guard let d = apps.first(where: { $0.pid == e.pid }) else { return staleElement(id) }
            if dry { return plan("click \(e.role) “\(e.label)” in \(d.name).", ["app": .string(d.name), "element": .number(Double(id))]) }
            current = e.pid
            let c = CGPoint(x: e.frame.midX - bounds.minX, y: e.frame.midY - bounds.minY)
            let json: (String) -> JSON = { .object(["app": .string(d.name), "result": .string($0), "x": .number(c.x.rounded()), "y": .number(c.y.rounded())]) }
            if kind == .left, ["field", "textarea", "combobox"].contains(e.role), system.focus(element: id) {
                focusedAt = Date()
                return CommandResult(.ok, "Focused \(e.role) “\(e.label)” (keystrokes go there)", json("caret"))
            }
            if kind == .left, system.press(element: id) { return CommandResult(.ok, "Pressed \(e.role) “\(e.label)”", json("pressed")) }
            point = CGPoint(x: e.frame.midX, y: e.frame.midY)
            return describe(system.click(pid: e.pid, at: point, kind: kind), app: d, at: c)
        } else if args.count == 2, let x = Double(args[0]), let y = Double(args[1]) {
            point = global(CGPoint(x: x, y: y))
            guard bounds.contains(point) else { return .fail(.invalidArguments, "\(Int(x)),\(Int(y)) is outside the desk (\(Int(bounds.width))×\(Int(bounds.height))).") }
        } else {
            return .fail(.invalidArguments, "sidedesk click <x> <y> [right|double], or desk click <element id>")
        }
        guard let pid = system.appAt(point) else { return .fail(.notFound, "Nothing but the empty desk is there.") }
        guard let d = apps.first(where: { $0.pid == pid }) else {
            return .fail(.unavailable, "That point is on a window of an app that isn't on the desk (\(system.appName(pid: pid) ?? "another app")); it wasn't clicked.")
        }
        let lp = CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
        if dry { return plan("\(kind == .left ? "" : kind.rawValue + "-")click \(d.name) at \(Int(lp.x)),\(Int(lp.y)).", ["app": .string(d.name)]) }
        current = pid
        return describe(system.click(pid: pid, at: point, kind: kind), app: d, at: lp)
    }

    private func describe(_ outcome: ClickOutcome, app d: DeskApp, at lp: CGPoint) -> CommandResult {
        let text: String, how: String
        switch outcome {
        case .pressed(let s): text = "Pressed \(s)"; how = "pressed"
        case .caret(let s, let at): text = at >= 0 ? "Put the caret in \(s) at character \(at)" : "Focused \(s)"; how = "caret"; focusedAt = Date()
        case .selected(let s): text = "Selected \(s)"; how = "selected"
        case .menu(let s): text = "Opened the menu of \(s)"; how = "menu"
        case .raw(let s): text = "Sent a plain click: \(s). Check with a screenshot."; how = "raw"
        }
        return CommandResult(.ok, text, .object(["app": .string(d.name), "result": .string(how), "x": .number(lp.x.rounded()), "y": .number(lp.y.rounded())]))
    }
}
