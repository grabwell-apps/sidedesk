import Foundation
import CoreGraphics
import DeskCore

/// `sidedesk …` commands when Sidedesk is an account of its own. The agent sees its screen and uses a real pointer
/// and keyboard there, like a person would: screenshots, then clicks, typing and keys at coordinates.
extension DeskModel {
    /// Sets up (or repairs) an agent account. A new name next to a default account that exists already becomes a
    /// second desk, and the default account's connection is left alone; otherwise it becomes the default.
    func setUp(account name: String, done: @escaping (CommandResult) -> Void) {
        guard !settingUp else { return done(.fail(.unavailable, "Setup is already running.")) }
        let extra = name != prefs.account && (prefs.accounts.contains(name) || accountSystem.accountExists(prefs.account))
        settingUp = true
        let sys = accountDesk(name)
        sys.setUp(account: name) { [weak self] err in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settingUp = false
                if let err { return done(.fail(.unavailable, err.message)) }
                let wasStarted = self.isListed(name) && self.prefs.enabled && self.prefs.mode == .account
                var p = self.prefs
                if extra { if !p.accounts.contains(name) { p.accounts.append(name) } }
                else { p.account = name; p.accounts.removeAll { $0 == name } }
                p.mode = .account; p.enabled = true
                self.prefs = p
                // A repaired account that was connected already connects again; a new one was started by the change.
                if wasStarted { sys.start(account: name) } else { self.syncAccounts() }
                done(CommandResult(.ok, extra
                    ? "The agent account “\(name)” is ready as a second desk, next to “\(self.prefs.account)”. Its session starts in the background (no user switch). Sessions that ask for a desk now get one of their own."
                    : "The agent account “\(name)” is ready. Its session starts in the background (no user switch).",
                    .object(["account": .string(name), "extra": .bool(extra)])))
            }
        }
    }

    func isListed(_ name: String) -> Bool { prefs.allAccounts.contains(name) }

    // MARK: Several accounts: who works where

    /// Forgets holders whose process has ended.
    func pruneHolders() {
        for (name, pid) in holders where !isAlive(pid) { holders[name] = nil }
    }

    private func recentlyUsedWithoutClaim(_ name: String) -> Bool {
        unclaimedUse[name].map { Date().timeIntervalSince($0) < unclaimedHold } ?? false
    }

    /// A refusal because the account is taken (marked, so the MCP server can ask for another one).
    private func busy(_ text: String) -> CommandResult {
        var r = CommandResult.fail(.unavailable, text)
        if case .object(var o) = r.json { o["busy"] = .bool(true); r.json = .object(o) }
        return r
    }

    private func inUse(_ name: String) -> CommandResult {
        busy("The agent account “\(name)” is in use by another session. Each session gets a desk of its own: restart this session's Sidedesk tools to be given a free one, or add an account (`sidedesk setup <new name>`, or Sidedesk › Settings › Agent accounts).")
    }

    private func notListed(_ name: String) -> CommandResult {
        .fail(.notFound, "“\(name)” isn't one of Sidedesk's agent accounts (\(prefs.allAccounts.joined(separator: ", "))).", candidates: prefs.allAccounts)
    }

    /// Gives the asking session an agent account of its own: the one it holds already, the one it names, or a
    /// free one. Extra accounts are handed out first, because requests that name no account (older clients, the
    /// command line) go to the default one.
    func claim(_ wanted: String?, holder: Int32?, dry: Bool) -> CommandResult {
        guard prefs.mode == .account else {
            return CommandResult(.ok, "Sidedesk is in screen mode: one screen, shared; there's no account to hold.", .object(["mode": .string("screen")]))
        }
        guard prefs.enabled else { return .fail(.unavailable, "Sidedesk is off. Turn it on in Sidedesk’s settings, or run `sidedesk on`.") }
        guard let holder else { return .fail(.invalidArguments, "Only a running client can hold an account.") }
        pruneHolders()
        let mine = holders.first { $0.value == holder }?.key
        let pick: String
        if let wanted {
            guard isListed(wanted) else { return notListed(wanted) }
            if let h = holders[wanted], h != holder { return inUse(wanted) }
            pick = wanted
        } else if let mine {
            pick = mine
        } else {
            let order = prefs.accounts.filter { $0 != prefs.account } + [prefs.account]
            let free = order.filter { holders[$0] == nil && !recentlyUsedWithoutClaim($0) }
            guard let first = free.first(where: { isReady(account: $0) }) ?? free.first else {
                let taken = order.map { holders[$0] != nil ? "“\($0)” held by another session" : "“\($0)” in use by a session that doesn't hold it" }
                return busy("Every agent account is in use (\(taken.joined(separator: "; "))). Add one with `sidedesk setup <new name>` (or Sidedesk › Settings › Agent accounts), or wait for a session to end.")
            }
            pick = first
        }
        if dry { return plan("hold the agent account “\(pick)” for this session.", ["account": .string(pick)]) }
        if let mine, mine != pick { holders[mine] = nil }
        holders[pick] = holder
        let state = accountDesks[pick]?.state ?? .off
        return CommandResult(.ok, "This session works in the agent account “\(pick)” (\(state.summary)).",
                             .object(["account": .string(pick), "state": .string(state.summary), "ready": .bool(isReady(account: pick))]))
    }

    func release(holder: Int32?, dry: Bool) -> CommandResult {
        let held = holders.filter { $0.value == holder }.map(\.key).sorted()
        if dry { return plan("let go of \(held.isEmpty ? "nothing" : held.joined(separator: ", ")).", ["accounts": .array(held.map(JSON.string))]) }
        for name in held { holders[name] = nil }
        return CommandResult(.ok, held.isEmpty ? "This session held no agent account." : "Let go of \(held.joined(separator: ", ")).",
                             .object(["released": .array(held.map(JSON.string))]))
    }

    func removeAccount(_ name: String?, dry: Bool) -> CommandResult {
        guard let name else { return .fail(.invalidArguments, "sidedesk account remove <name>") }
        if name == prefs.account { return .fail(.invalidArguments, "“\(name)” is the default agent account. Make another one the default first (`sidedesk account <name>`).") }
        guard prefs.accounts.contains(name) else { return notListed(name) }
        if dry { return plan("stop using the agent account “\(name)” (the account stays on this Mac).", ["account": .string(name)]) }
        prefs.accounts.removeAll { $0 == name }
        return CommandResult(.ok, "Sidedesk no longer uses “\(name)”. The account stays on this Mac (remove it in System Settings › Users & Groups if you like); `sidedesk setup \(name)` brings it back.",
                             .object(["account": .string(name)]))
    }

    func accountsResult(holder: Int32?) -> CommandResult {
        pruneHolders()
        var lines: [String] = [], list: [JSON] = []
        for name in prefs.allAccounts {
            let state = accountDesks[name]?.state ?? .off
            let h = holders[name]
            let who = h == nil ? (recentlyUsedWithoutClaim(name) ? "in use by a session that doesn't hold it" : "free")
                               : (h == holder ? "yours" : "held by another session")
            lines.append("\(name)\(name == prefs.account ? " (default)" : ""): \(prefs.enabled ? state.summary : "off"), \(who)")
            list.append(.object(["account": .string(name), "default": .bool(name == prefs.account), "state": .string(state.summary),
                                 "ready": .bool(isReady(account: name)), "held": .bool(h != nil), "yours": .bool(h != nil && h == holder)]))
        }
        return CommandResult(.ok, lines.joined(separator: "\n"), .object(["accounts": .array(list)]))
    }

    func handleAccount(_ cmd: String, _ rest: [String], app: String?, dry: Bool, account: String? = nil, holder: Int32? = nil,
                       done: @escaping (CommandResult) -> Void) {
        let name = account ?? prefs.account
        guard isListed(name) else {
            var r = notListed(name)
            if case .object(var o) = r.json { o["accountGone"] = .bool(true); r.json = .object(o) }
            return done(r)
        }
        // Looking (screenshots, the app list, reading the clipboard) is open to anyone; acting needs the account to
        // be free or this session's own.
        let looks = ["apps", "screenshot", "shot"].contains(cmd) || (cmd == "clipboard" && rest.first?.lowercased() != "set")
        if !looks && !dry {
            pruneHolders()
            if let h = holders[name], h != holder { return done(inUse(name)) }
            if account != nil, let holder { holders[name] = holder }   // naming an account holds it (claims end when the app quits)
            else { unclaimedUse[name] = Date() }
        }
        let accountSystem = accountDesk(name)
        if cmd == "restart" {
            if dry { return done(plan("start the agent account's session afresh.", ["account": .string(name)])) }
            accountSystem.restartSession { err in
                done(err.map { .fail(.unavailable, $0.message) } ?? CommandResult(.ok, "Restarting the agent's session; it's back in a few seconds.", .object(["account": .string(name)])))
            }
            return
        }
        guard isReady(account: name) else {
            let s = accountSystem.state
            return done(CommandResult(.unavailable, "The agent account “\(name)” isn't connected (\(s.summary)).\(s.advice.map { " " + $0 } ?? "")",
                                      .object(["account": .string(name), "state": .string(s.summary), "advice": s.advice.map(JSON.string) ?? .null])))
        }
        let size = accountSystem.screenSize
        func point(_ a: [String], _ i: Int) -> CGPoint? {
            guard a.count > i + 1, let x = Double(a[i]), let y = Double(a[i + 1]) else { return nil }
            return CGPoint(x: x, y: y)
        }
        func inside(_ p: CGPoint) -> Bool { p.x >= 0 && p.y >= 0 && p.x < size.width && p.y < size.height }
        let outside = { (p: CGPoint) in CommandResult.fail(.invalidArguments, "\(Int(p.x)),\(Int(p.y)) is outside the agent's screen (\(Int(size.width))×\(Int(size.height))).") }
        let finish = { (text: String, json: [String: JSON]) in
            { (err: DeskError?) in done(err.map { .fail(.unavailable, $0.message) } ?? CommandResult(.ok, text, .object(json))) }
        }
        /// Brings a named app to the front first, so keys go there.
        func front(_ then: @escaping () -> Void) {
            guard let app else { return then() }
            accountSystem.helper("activate", ["app": app]) { r in
                if case .failure(let e) = r { return done(.fail(.notFound, e.message)) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { then() }
            }
        }

        switch cmd {
        case "apps":
            done(accountAppsResult(name))
        case "open":
            guard let name = rest.first else { return done(.fail(.invalidArguments, "sidedesk open <app> [file|url]")) }
            let doc = rest.count > 1 ? rest.dropFirst().joined(separator: " ") : nil
            if dry { return done(plan("open \(name)\(doc.map { " with \($0)" } ?? "") in the agent account.", ["app": .string(name)])) }
            accountSystem.helper("open", ["app": name, "document": doc ?? ""]) { [weak self] r in
                MainActor.assumeIsolated {
                    switch r {
                    case .failure(let e): done(.fail(e == .appNotFound(name) ? .notFound : .unavailable, e == .appNotFound(name) ? "No app called “\(name)” in the agent account." : e.message))
                    case .success(let o):
                        let n = o["name"] as? String ?? name
                        self?.refreshAccountApps()
                        done(CommandResult(.ok, "Opened \(n) in the agent account; it's in front there (pages and documents may still be loading). Take a screenshot to see it.",
                                           .object(["app": .string(n), "pid": .number(Double(o["pid"] as? Int ?? 0))])))
                    }
                }
            }
        case "close", "quit":
            guard let name = rest.first else { return done(.fail(.invalidArguments, "sidedesk close <app>")) }
            if dry { return done(plan("quit \(name) in the agent account.", ["app": .string(name)])) }
            accountSystem.helper("quit", ["app": name, "force": rest.contains("--force") ? "1" : "0"]) { [weak self] r in
                MainActor.assumeIsolated {
                    switch r {
                    case .failure(let e): done(.fail(.notFound, e.message))
                    case .success: self?.refreshAccountApps(); done(CommandResult(.ok, "Quit \(name)", .object(["app": .string(name)])))
                    }
                }
            }
        case "screenshot", "shot":
            accountSystem.screenshot { [weak self] r in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch r {
                    case .failure(let e): done(.fail(.unavailable, e.message))
                    case .success(let shot):
                        do {
                            let url = try self.save(shot.png, to: rest.first)
                            self.lastShot = url
                            var text = url.path
                            if accountSystem.state == .blackScreen { text += "\n" + (AccountDeskState.blackScreen.advice ?? "") }
                            done(CommandResult(.ok, text, .object(["path": .string(url.path), "width": .number(Double(shot.width)), "height": .number(Double(shot.height)),
                                                                   "black": .bool(accountSystem.state == .blackScreen)])))
                        } catch {
                            done(.fail(.unavailable, "Couldn't save the screenshot: \(error.localizedDescription)"))
                        }
                    }
                }
            }
        case "click":
            var args = rest
            var kind = ClickKind.left
            if let last = args.last?.lowercased(), let k = ClickKind(rawValue: last) { kind = k; args.removeLast() }
            guard args.count == 2, let p = point(args, 0) else {
                return done(.fail(.invalidArguments, "sidedesk click <x> <y> [right|double]. In its own account the desk has no element ids: take a screenshot and click at coordinates."))
            }
            guard inside(p) else { return done(outside(p)) }
            if dry { return done(plan("\(kind == .left ? "" : kind.rawValue + "-")click at \(Int(p.x)),\(Int(p.y)) in the agent account.", [:])) }
            accountSystem.click(p, kind: kind, completion: finish("\(kind == .left ? "Clicked" : kind == .right ? "Right-clicked" : "Double-clicked") at \(Int(p.x)),\(Int(p.y))",
                                                                  ["x": .number(p.x), "y": .number(p.y), "kind": .string(kind.rawValue)]))
        case "move":
            guard let p = point(rest, 0) else { return done(.fail(.invalidArguments, "sidedesk move <x> <y>")) }
            guard inside(p) else { return done(outside(p)) }
            if dry { return done(plan("move the agent's pointer to \(Int(p.x)),\(Int(p.y)).", [:])) }
            accountSystem.move(p, completion: finish("Moved the pointer to \(Int(p.x)),\(Int(p.y))", ["x": .number(p.x), "y": .number(p.y)]))
        case "drag":
            guard let a = point(rest, 0), let b = point(rest, 2) else { return done(.fail(.invalidArguments, "sidedesk drag <x1> <y1> <x2> <y2>")) }
            guard inside(a) else { return done(outside(a)) }
            guard inside(b) else { return done(outside(b)) }
            if dry { return done(plan("drag from \(Int(a.x)),\(Int(a.y)) to \(Int(b.x)),\(Int(b.y)).", [:])) }
            accountSystem.drag(from: a, to: b, completion: finish("Dragged from \(Int(a.x)),\(Int(a.y)) to \(Int(b.x)),\(Int(b.y))", [:]))
        case "type":
            let text = rest.joined(separator: " ")
            guard !text.isEmpty else { return done(.fail(.invalidArguments, "sidedesk type <text>")) }
            if dry { return done(plan("type \(text.count) characters in the agent account.", ["characters": .number(Double(text.count))])) }
            front { accountSystem.type(text, completion: finish("Typed \(text.count) characters", ["characters": .number(Double(text.count))])) }
        case "key", "keys":
            guard let k = rest.first, RFBKeys.parse(k) != nil else { return done(.fail(.invalidArguments, "sidedesk key <keys>, e.g. return, tab, escape, cmd+a, shift+tab, up")) }
            if dry { return done(plan("press \(k) in the agent account.", ["keys": .string(k)])) }
            front { _ = accountSystem.key(k, completion: finish("Pressed \(k)", ["keys": .string(k)])) }
        case "scroll":
            guard let p = point(rest, 0), rest.count >= 3, let n = Int(rest[2]) else { return done(.fail(.invalidArguments, "sidedesk scroll <x> <y> <lines>")) }
            guard inside(p) else { return done(outside(p)) }
            if dry { return done(plan("scroll \(n) lines at \(Int(p.x)),\(Int(p.y)).", [:])) }
            accountSystem.scroll(p, lines: n, completion: finish("Scrolled \(n) lines at \(Int(p.x)),\(Int(p.y))", ["lines": .number(Double(n))]))
        case "clipboard":
            if rest.first?.lowercased() == "set" {
                let text = rest.dropFirst().joined(separator: " ")
                if dry { return done(plan("put \(text.count) characters on the agent's clipboard.", [:])) }
                accountSystem.helper("clipboard-set", ["text": text]) { r in
                    if case .failure(let e) = r { return done(.fail(.unavailable, e.message)) }
                    done(CommandResult(.ok, "Put \(text.count) characters on the agent's clipboard (paste with cmd+v)", .object(["characters": .number(Double(text.count))])))
                }
            } else {
                accountSystem.helper("clipboard-get", [:]) { r in
                    switch r {
                    case .failure(let e): done(.fail(.unavailable, e.message))
                    case .success(let o): let t = o["text"] as? String ?? ""; done(CommandResult(.ok, t, .object(["text": .string(t)])))
                    }
                }
            }
        case "elements", "ui", "press", "focus", "set", "menu":
            done(.fail(.unavailable, "In its own account the desk is used like a person would: take a screenshot, then click, type and press keys at coordinates (menus: click them, or use their shortcuts). `sidedesk \(cmd)` needs the screen mode."))
        case "size":
            done(.fail(.unavailable, "The agent account's screen size is set by macOS (\(Int(size.width))×\(Int(size.height)))."))
        default:
            done(.fail(.invalidArguments, "Unknown command “\(cmd)”.\n" + Self.usage))
        }
    }

    func accountAppsResult(_ name: String) -> CommandResult {
        let list = accountAppsByAccount[name] ?? []
        let text = list.isEmpty ? "No apps open in the agent account." : list.map { "\($0.name)\($0.active ? " (in front)" : "")" }.joined(separator: "\n")
        return CommandResult(.ok, text, .object(["apps": .array(list.map { .object(["app": .string($0.name), "pid": .number(Double($0.pid)), "active": .bool($0.active)]) })]))
    }

    /// Status of one agent account (the one this session works in), with the others listed when there are several.
    func accountStatus(_ requested: String, holder: Int32? = nil) -> CommandResult {
        let name = isListed(requested) ? requested : prefs.account
        let d = accountDesks[name]
        let s = prefs.enabled ? (d?.state ?? .off) : .off, size = d?.screenSize ?? .zero
        let ready = isReady(account: name)
        let apps = accountAppsByAccount[name] ?? []
        var lines = ["Sidedesk: \(prefs.enabled ? "on" : "off"), in its own account “\(name)”: \(s.summary)"
                     + (ready ? ", screen \(Int(size.width))×\(Int(size.height))" : "")]
        if let a = s.advice { lines.append(a) }
        if ready { lines.append(apps.isEmpty ? "No apps open yet: `sidedesk open <app>`." : "Apps: " + apps.map { $0.name + ($0.active ? " (in front)" : "") }.joined(separator: ", ")) }
        let others = prefs.allAccounts.filter { $0 != name }
        if !others.isEmpty { lines.append("Other agent accounts: " + others.joined(separator: ", ") + " (`sidedesk accounts`).") }
        return CommandResult(.ok, lines.joined(separator: "\n"), .object([
            "enabled": .bool(prefs.enabled), "mode": .string("account"), "account": .string(name),
            "default": .bool(name == prefs.account), "accounts": .array(prefs.allAccounts.map(JSON.string)),
            "ready": .bool(ready), "state": .string(s.summary), "advice": s.advice.map(JSON.string) ?? .null,
            "width": .number(size.width), "height": .number(size.height),
            "apps": .array(apps.map { .object(["app": .string($0.name), "pid": .number(Double($0.pid)), "active": .bool($0.active)]) }),
        ]))
    }
}
