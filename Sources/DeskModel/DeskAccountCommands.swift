import Foundation
import CoreGraphics
import DeskCore

/// `sidedesk …` commands when Sidedesk is an account of its own. The agent sees its screen and uses a real pointer
/// and keyboard there, like a person would: screenshots, then clicks, typing and keys at coordinates.
extension DeskModel {
    func setUp(account name: String, done: @escaping (CommandResult) -> Void) {
        guard !settingUp else { return done(.fail(.unavailable, "Setup is already running.")) }
        settingUp = true
        accountSystem.setUp(account: name) { [weak self] err in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.settingUp = false
                if let err { return done(.fail(.unavailable, err.message)) }
                var p = self.prefs
                p.account = name; p.mode = .account; p.enabled = true
                self.prefs = p
                self.accountSystem.start(account: name)
                done(CommandResult(.ok, "The agent account “\(name)” is ready. Its session starts in the background (no user switch).",
                                   .object(["account": .string(name)])))
            }
        }
    }

    func handleAccount(_ cmd: String, _ rest: [String], app: String?, dry: Bool, done: @escaping (CommandResult) -> Void) {
        if cmd == "restart" {
            if dry { return done(plan("start the agent account's session afresh.", [:])) }
            accountSystem.restartSession { err in
                done(err.map { .fail(.unavailable, $0.message) } ?? CommandResult(.ok, "Restarting the agent's session; it's back in a few seconds.", .object([:])))
            }
            return
        }
        guard isReady else {
            let s = accountSystem.state
            return done(CommandResult(.unavailable, "The agent account isn't connected (\(s.summary)).\(s.advice.map { " " + $0 } ?? "")",
                                      .object(["state": .string(s.summary), "advice": s.advice.map(JSON.string) ?? .null])))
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
            done(accountAppsResult())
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
                            if self.accountSystem.state == .blackScreen { text += "\n" + (AccountDeskState.blackScreen.advice ?? "") }
                            done(CommandResult(.ok, text, .object(["path": .string(url.path), "width": .number(Double(shot.width)), "height": .number(Double(shot.height)),
                                                                   "black": .bool(self.accountSystem.state == .blackScreen)])))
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
            front { self.accountSystem.type(text, completion: finish("Typed \(text.count) characters", ["characters": .number(Double(text.count))])) }
        case "key", "keys":
            guard let k = rest.first, RFBKeys.parse(k) != nil else { return done(.fail(.invalidArguments, "sidedesk key <keys>, e.g. return, tab, escape, cmd+a, shift+tab, up")) }
            if dry { return done(plan("press \(k) in the agent account.", ["keys": .string(k)])) }
            front { _ = self.accountSystem.key(k, completion: finish("Pressed \(k)", ["keys": .string(k)])) }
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

    func accountAppsResult() -> CommandResult {
        let list = accountApps
        let text = list.isEmpty ? "No apps open in the agent account." : list.map { "\($0.name)\($0.active ? " (in front)" : "")" }.joined(separator: "\n")
        return CommandResult(.ok, text, .object(["apps": .array(list.map { .object(["app": .string($0.name), "pid": .number(Double($0.pid)), "active": .bool($0.active)]) })]))
    }

    func accountStatus() -> CommandResult {
        let s = accountSystem.state, size = accountSystem.screenSize
        var lines = ["Sidedesk: \(prefs.enabled ? "on" : "off"), in its own account “\(prefs.account)”: \(s.summary)"
                     + (isReady ? ", screen \(Int(size.width))×\(Int(size.height))" : "")]
        if let a = s.advice { lines.append(a) }
        if isReady { lines.append(accountApps.isEmpty ? "No apps open yet: `sidedesk open <app>`." : "Apps: " + accountApps.map { $0.name + ($0.active ? " (in front)" : "") }.joined(separator: ", ")) }
        return CommandResult(.ok, lines.joined(separator: "\n"), .object([
            "enabled": .bool(prefs.enabled), "mode": .string("account"), "account": .string(prefs.account),
            "ready": .bool(isReady), "state": .string(s.summary), "advice": s.advice.map(JSON.string) ?? .null,
            "width": .number(size.width), "height": .number(size.height),
            "apps": .array(accountApps.map { .object(["app": .string($0.name), "pid": .number(Double($0.pid)), "active": .bool($0.active)]) }),
        ]))
    }
}
