import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import os

/// The own-account desk on a real Mac: a Screen Sharing connection to the agent account's session, kept open
/// while the desk is on, plus the helper inside that session.
public final class MacAccountDesk: AccountDeskSystem {
    public private(set) var state: AccountDeskState = .off { didSet { if state != oldValue { onChange?() } } }
    public var onChange: (() -> Void)?
    public private(set) var screenSize: CGSize = .zero

    private let client = RFBClient()
    static let log = Logger(subsystem: "app.grabwell.sidedesk", category: "account")
    private let queue = DispatchQueue(label: "app.grabwell.sidedesk.account")
    private var account = AgentAccount.defaultName
    private var wanted = false
    private var retry: DispatchWorkItem?
    private var generation = 0
    private var health: Timer?
    /// Whether this connection's session has had "prepare" (its helper can start long after the session does,
    /// e.g. behind a first-login screen), and the password it needs.
    private var prepared = false
    private var preparing = false
    private var sessionPassword = ""
    /// Whether the first-login pilot is working through Setup Assistant in the agent's session.
    private var piloting = false
    /// Health checks in a row that found the pictures black, and reconnects made for that since the last good picture.
    private var blackChecks = 0
    private var blackReconnects = 0
    /// The app's copy of the command-line tool; the agent account runs a copy of it as its helper.
    private let helperSource: URL?

    public init(helperSource: URL? = nil) {
        self.helperSource = helperSource
        client.onClose = { [weak self] in
            DispatchQueue.main.async { self?.connectionClosed() }
        }
    }

    public func accountExists(_ name: String) -> Bool { getpwnam(name) != nil }

    // MARK: Connection

    public func start(account: String) {
        self.account = account
        wanted = true
        connect(after: 0)
    }

    public func stop() {
        wanted = false
        generation += 1
        retry?.cancel(); retry = nil
        health?.invalidate(); health = nil
        queue.async { [client] in client.close() }
        state = .off
        screenSize = .zero
    }

    private func connect(after delay: TimeInterval) {
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.connectNow() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func connectNow() {
        guard wanted else { return }
        let name = account
        guard accountExists(name), let password = Self.password(for: name) else { state = .notSetUp; return }
        if state != .ready && state != .blackScreen { state = .connecting }
        generation += 1
        let gen = generation
        // Connecting can sign the account in, and macOS then stops the user's VPNs: note them to put them back.
        VPNKeeper.shared.willSignIn()
        queue.async { [weak self, client] in
            var outcome: AccountDeskState
            do {
                try client.connect(user: name, password: password)
                // The first pictures of a session that's just starting are black: look a few times before deciding.
                var black = true
                for attempt in 0..<6 where black {
                    if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
                    black = Self.isBlack(try client.capture(timeout: 10).pixels)
                }
                outcome = black ? .blackScreen : .ready
            } catch let e as RFBError {
                client.close()
                switch e {
                case .cannotConnect: outcome = .screenSharingOff
                case .signInFailed: outcome = .failed(e.message)
                default: outcome = .failed(e.message)
                }
            } catch {
                client.close()
                outcome = .failed(error.localizedDescription)
            }
            let size = client.pointSize
            DispatchQueue.main.async {
                guard let self, gen == self.generation, self.wanted else { return }
                self.state = outcome
                self.screenSize = CGSize(width: size.width, height: size.height)
                switch outcome {
                case .ready, .blackScreen: self.prepareSession(password: password); self.watchHealth(); self.startPilot()
                case .failed: self.connect(after: 30)
                default: self.connect(after: 5)
                }
            }
        }
    }

    private func connectionClosed() {
        guard wanted else { return }
        reconnect(after: 2)
    }

    /// Drops the connection (if any) and connects again.
    private func reconnect(after delay: TimeInterval) {
        guard wanted else { return }
        health?.invalidate(); health = nil
        generation += 1
        state = .connecting
        queue.async { [client] in client.close() }
        connect(after: delay)
    }

    /// The server can keep a connection open after the agent's session has ended: check it answers every 10 s.
    private func watchHealth() {
        health?.invalidate()
        let gen = generation
        health = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self, gen == self.generation else { return }
            let lookAgain = self.state == .blackScreen
            self.queue.async { [client] in
                let alive = client.ping()
                // A session that's just signing in can stay black for longer than the first look: look again.
                let black = alive && lookAgain ? ((try? client.capture(timeout: 5)).map { Self.isBlack($0.pixels) } ?? true) : nil
                DispatchQueue.main.async {
                    guard gen == self.generation, self.wanted else { return }
                    if !alive { return self.reconnect(after: 1) }
                    if black == false, self.state == .blackScreen { self.state = .ready }
                    if self.reconnectIfStillBlack() { return }
                    if !self.prepared { self.sendPrepare(tries: 0) }
                    // Again every check: a pilot that ran out of steps, or missed a screen it couldn't read yet,
                    // picks up while Setup Assistant still runs (it stops at once when it doesn't).
                    self.startPilot()
                }
            }
        }
    }

    /// A connection whose pictures stay black while the session behind it runs (seen after the app restarts with
    /// several desks, or another desk signs in) shows the screen again once it connects afresh. Reconnecting never
    /// signs the account in again. After 30 s of black, then waiting twice as long each time, up to 5 minutes.
    private func reconnectIfStillBlack() -> Bool {
        guard state == .blackScreen else {
            blackChecks = 0
            if state == .ready { blackReconnects = 0 }
            return false
        }
        blackChecks += 1
        guard blackChecks >= min(3 << min(blackReconnects, 4), 30) else { return false }
        blackChecks = 0
        blackReconnects += 1
        Self.log.notice("pictures of \(self.account, privacy: .public) stay black: connecting again (\(self.blackReconnects))")
        reconnect(after: 1)
        return true
    }

    /// Once per connection: keep the helper current and make sure the session never locks itself.
    private func prepareSession(password: String) {
        refreshHelperBinary()
        // A session signing in applies its own trackpad, mouse and keyboard settings to the shared hardware.
        // Put the user's settings back right away, and give the agent account the same ones for next time.
        Self.reapplyUserInputSettings()
        prepared = false
        sessionPassword = password
        sendPrepare(tries: 40)
    }

    /// Sends "prepare" once the helper answers; the health check calls it again until it has gone through.
    private func sendPrepare(tries: Int) {
        guard !preparing else { return }
        preparing = true
        let gen = generation
        waitForHelper(tries: tries) { [weak self] up in
            guard let self else { return }
            guard up, gen == self.generation else { self.preparing = false; return }
            self.helper("prepare", ["password": self.sessionPassword, "inputPrefs": Self.userInputSettings()]) { r in
                self.preparing = false
                if case .success = r, gen == self.generation { self.prepared = true }
                Self.reapplyUserInputSettings()
            }
        }
    }

    /// Walks a new account's Setup Assistant screens (see FirstLoginPilot): one look-and-press every 2.5 s, for as long
    /// as Setup Assistant runs in that session, at most 60 steps.
    private func startPilot() {
        guard !piloting else { return }
        piloting = true
        pilotStep(gen: generation, left: 60, last: nil, repeats: 0)
    }

    /// `last`/`repeats`: the label pressed on the previous steps; after three presses in a row it's passed over, in case
    /// it's visible but not what the screen is waiting for.
    private func pilotStep(gen: Int, left: Int, last: String?, repeats: Int) {
        guard gen == generation, wanted, left > 0 else { piloting = false; return }
        let account = self.account
        queue.async { [weak self, client] in
            guard FirstLoginPilot.setupAssistantRunning(account: account) else {
                DispatchQueue.main.async { self?.piloting = false }
                return
            }
            var pressed: String?
            let avoid: Set<String> = repeats >= 3 && last != nil ? [last!] : []
            if let shot = try? client.capture(timeout: 10),
               let word = FirstLoginPilot.choice(FirstLoginPilot.words(bgrx: shot.pixels, width: shot.size.width, height: shot.size.height),
                                                 avoiding: avoid) {
                pressed = FirstLoginPilot.label(of: word)
                let x = Int(word.box.midX), y = Int(word.box.midY)
                try? client.pointer(x: x, y: y, buttons: 0)
                Thread.sleep(forTimeInterval: 0.05)
                try? client.pointer(x: x, y: y, buttons: 1)
                Thread.sleep(forTimeInterval: 0.05)
                try? client.pointer(x: x, y: y, buttons: 0)
                Self.log.notice("first-login screen in \(account, privacy: .public): pressed “\(word.text, privacy: .public)”")
            }
            let again = pressed != nil && pressed == last ? repeats + 1 : (pressed == nil ? repeats : 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                self?.pilotStep(gen: gen, left: left - 1, last: pressed ?? last, repeats: again)
            }
        }
    }

    /// Settings that act on the one physical trackpad, mouse and keyboard, whichever session applied them last.
    static let inputDomains = ["com.apple.AppleMultitouchTrackpad", "com.apple.driver.AppleBluetoothMultitouch.trackpad",
                               "com.apple.AppleMultitouchMouse", "com.apple.driver.AppleBluetoothMultitouch.mouse"]
    static let inputGlobals: [(key: String, currentHost: Bool)] = [
        ("com.apple.mouse.tapBehavior", true), ("com.apple.mouse.tapBehavior", false), ("com.apple.swipescrolldirection", false),
        ("com.apple.trackpad.scaling", false), ("com.apple.mouse.scaling", false), ("com.apple.trackpad.forceClick", false),
        ("com.apple.trackpad.enableSecondaryClick", true), ("AppleEnableSwipeNavigateWithScrolls", false),
        ("KeyRepeat", false), ("InitialKeyRepeat", false), ("com.apple.trackpad.scrolling", false),
    ]

    /// The user's input settings as JSON: {"domains": {domain: plist XML}, "globals": [{key, currentHost, type, value}]}.
    static func userInputSettings() -> String {
        var domains: [String: String] = [:]
        for d in inputDomains {
            let r = run("/usr/bin/defaults", ["export", d, "-"])
            if r.status == 0, r.output.contains("<plist") { domains[d] = r.output }
        }
        var globals: [[String: Any]] = []
        for g in inputGlobals {
            let host = g.currentHost ? ["-currentHost"] : []
            let v = run("/usr/bin/defaults", host + ["read", "NSGlobalDomain", g.key])
            guard v.status == 0 else { continue }
            let t = run("/usr/bin/defaults", host + ["read-type", "NSGlobalDomain", g.key]).output.split(separator: " ").last.map(String.init) ?? "string"
            globals.append(["key": g.key, "currentHost": g.currentHost, "type": t.trimmingCharacters(in: .whitespacesAndNewlines),
                            "value": v.output.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["domains": domains, "globals": globals])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Applies the user's saved trackpad, mouse and keyboard settings to the hardware again (what signing in does).
    static func reapplyUserInputSettings() {
        DispatchQueue.global(qos: .utility).async {
            _ = run("/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings", ["-u"])
        }
    }

    private func waitForHelper(tries: Int, done: @escaping (Bool) -> Void) {
        helper("ping", [:]) { [weak self] r in
            if case .success = r { return done(true) }
            guard tries > 0, self?.wanted == true else { return done(false) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.waitForHelper(tries: tries - 1, done: done) }
        }
    }

    /// Puts the app's current tool where the agent account's helper runs it, and asks the old helper to restart.
    private func refreshHelperBinary() {
        guard let src = helperSource else { return }
        let fm = FileManager.default
        let dst = URL(fileURLWithPath: AgentAccount.helperBinary)
        guard fm.fileExists(atPath: src.path), fm.isWritableFile(atPath: dst.deletingLastPathComponent().path) else { return }
        // Same bytes and it starts: nothing to do. A copy that macOS kills at launch (a signed file rewritten in
        // place keeps its old signature in the kernel's eyes) is replaced even when its bytes match.
        if let a = try? Data(contentsOf: src), let b = try? Data(contentsOf: dst), a == b, Self.runs(dst.path) { return }
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".sidedesk-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: src, to: tmp)
            try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: tmp.path)
            // rename(2), never FileManager.replaceItemAt: that can keep the old file and swap its contents.
            guard rename(tmp.path, dst.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            helper("exit", [:]) { _ in }   // launchd starts the new one
        } catch {
            try? fm.removeItem(at: tmp)
        }
    }

    /// Whether the binary at `path` starts at all (`sidedesk help` prints usage and exits; it never contacts the app).
    static func runs(_ path: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["help"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationReason == .exit
    }

    public func restartSession(completion: @escaping (DeskError?) -> Void) {
        helper("logout", [:]) { [weak self] r in
            if case .failure(let e) = r { return completion(e) }
            // Give the old session a moment to end; the next sign-in starts a fresh one.
            self?.reconnect(after: 4)
            completion(nil)
        }
    }

    static func isBlack(_ bgrx: [UInt8]) -> Bool {
        var lit = 0, n = 0
        var i = 0
        while i + 2 < bgrx.count {
            n += 1
            if bgrx[i] > 8 || bgrx[i + 1] > 8 || bgrx[i + 2] > 8 { lit += 1 }
            i += 4 * 997
        }
        return n > 0 && lit * 100 < n
    }

    // MARK: Pictures

    public func screenshot(completion: @escaping (Result<(png: Data, width: Int, height: Int), DeskError>) -> Void) {
        guard state == .ready || state == .blackScreen else { return completion(.failure(.failed(notReady))) }
        queue.async { [weak self, client] in
            let result: Result<(png: Data, width: Int, height: Int), DeskError>
            var black = false
            do {
                let shot = try client.capture()
                black = Self.isBlack(shot.pixels)
                let pts = client.pointSize
                if let png = Self.png(bgrx: shot.pixels, width: shot.size.width, height: shot.size.height, scaledTo: pts.width, pts.height) {
                    result = .success((png, pts.width, pts.height))
                } else {
                    result = .failure(.failed("Couldn't make a picture of the agent's screen."))
                }
            } catch let e as RFBError {
                result = .failure(.failed(e.message + " Reconnecting; try again in a few seconds."))
            } catch {
                result = .failure(.failed(error.localizedDescription))
            }
            DispatchQueue.main.async {
                guard let self else { return completion(result) }
                if case .failure = result { self.reconnect(after: 1) }
                else if self.state == .ready || self.state == .blackScreen { self.state = black ? .blackScreen : .ready }
                completion(result)
            }
        }
    }

    static func png(bgrx: [UInt8], width: Int, height: Int, scaledTo w: Int, _ h: Int) -> Data? {
        guard width > 0, height > 0, bgrx.count >= width * height * 4 else { return nil }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        guard let provider = CGDataProvider(data: Data(bgrx) as CFData),
              let full = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                                 bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        var image = full
        if w > 0, h > 0, (w, h) != (width, height),
           let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            ctx.interpolationQuality = .high
            ctx.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
            if let scaled = ctx.makeImage() { image = scaled }
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    // MARK: Input

    private var notReady: String { state.advice ?? "The agent's screen isn't connected (\(state.summary))." }

    /// Points to framebuffer pixels.
    private func pixel(_ p: CGPoint) -> (Int, Int) {
        let px = client.pixelSize, pt = client.pointSize
        let sx = pt.width > 0 ? Double(px.width) / Double(pt.width) : 1, sy = pt.height > 0 ? Double(px.height) / Double(pt.height) : 1
        return (max(0, min(px.width - 1, Int((p.x * sx).rounded()))), max(0, min(px.height - 1, Int((p.y * sy).rounded()))))
    }

    private func send(_ completion: @escaping (DeskError?) -> Void, _ body: @escaping () throws -> Void) {
        guard state == .ready || state == .blackScreen else { return completion(.failed(notReady)) }
        queue.async {
            var err: DeskError?
            do { try body() } catch let e as RFBError { err = .failed(e.message) } catch { err = .failed(error.localizedDescription) }
            DispatchQueue.main.async { completion(err) }
        }
    }

    public func click(_ p: CGPoint, kind: ClickKind, completion: @escaping (DeskError?) -> Void) {
        let (x, y) = pixel(p)
        send(completion) { [client] in
            let button: UInt8 = kind == .right ? 2 : 1
            try client.pointer(x: x, y: y, buttons: 0)
            for i in 0..<(kind == .double ? 2 : 1) {
                if i > 0 { Thread.sleep(forTimeInterval: 0.06) }
                try client.pointer(x: x, y: y, buttons: button)
                Thread.sleep(forTimeInterval: 0.03)
                try client.pointer(x: x, y: y, buttons: 0)
            }
        }
    }

    public func move(_ p: CGPoint, completion: @escaping (DeskError?) -> Void) {
        let (x, y) = pixel(p)
        send(completion) { [client] in try client.pointer(x: x, y: y, buttons: 0) }
    }

    public func drag(from: CGPoint, to: CGPoint, completion: @escaping (DeskError?) -> Void) {
        let (x0, y0) = pixel(from), (x1, y1) = pixel(to)
        send(completion) { [client] in
            try client.pointer(x: x0, y: y0, buttons: 0)
            try client.pointer(x: x0, y: y0, buttons: 1)
            Thread.sleep(forTimeInterval: 0.05)
            let steps = 12
            for i in 1...steps {
                try client.pointer(x: x0 + (x1 - x0) * i / steps, y: y0 + (y1 - y0) * i / steps, buttons: 1)
                Thread.sleep(forTimeInterval: 0.015)
            }
            Thread.sleep(forTimeInterval: 0.05)
            try client.pointer(x: x1, y: y1, buttons: 0)
        }
    }

    public func type(_ text: String, completion: @escaping (DeskError?) -> Void) {
        send(completion) { [client] in
            for c in text.unicodeScalars {
                let k = RFBKeys.keysym(for: c)
                try client.key(k, down: true)
                try client.key(k, down: false)
                Thread.sleep(forTimeInterval: 0.012)
            }
        }
    }

    public func key(_ keys: String, completion: @escaping (DeskError?) -> Void) -> Bool {
        guard let parsed = RFBKeys.parse(keys) else { return false }
        send(completion) { [client] in
            for m in parsed.modifiers { try client.key(m, down: true) }
            try client.key(parsed.key, down: true)
            try client.key(parsed.key, down: false)
            for m in parsed.modifiers.reversed() { try client.key(m, down: false) }
        }
        return true
    }

    public func scroll(_ p: CGPoint, lines: Int, completion: @escaping (DeskError?) -> Void) {
        let (x, y) = pixel(p)
        send(completion) { [client] in
            try client.pointer(x: x, y: y, buttons: 0)
            try client.wheel(x: x, y: y, points: -lines * 10)
        }
    }

    // MARK: Helper

    public func helper(_ command: String, _ args: [String: String], completion: @escaping (Result<[String: Any], DeskError>) -> Void) {
        let path = AgentAccount.socketPath(for: account)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = AgentHelperClient.request(command, args, timeout: command == "open" ? 30 : 8, path: path)
            DispatchQueue.main.async { completion(r) }
        }
    }

    // MARK: Keychain

    static func password(for account: String, service: String = AgentAccount.keychainService) -> String? {
        let out = run("/usr/bin/security", ["find-generic-password", "-a", account, "-s", service, "-w"])
        guard out.status == 0 else { return nil }
        let pw = out.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return pw.isEmpty ? nil : pw
    }

    @discardableResult
    static func run(_ tool: String, _ args: [String], input: Data? = nil) -> (status: Int32, output: String, error: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        let inPipe = input.map { _ in Pipe() }
        if let inPipe { p.standardInput = inPipe }
        guard (try? p.run()) != nil else { return (-1, "", "can't run \(tool)") }
        if let inPipe, let input { inPipe.fileHandleForWriting.write(input); try? inPipe.fileHandleForWriting.close() }
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    // MARK: Setup

    public func setUp(account: String, completion: @escaping (DeskError?) -> Void) {
        let source = helperSource
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let err = Self.runSetup(account: account, helperSource: source)
            DispatchQueue.main.async {
                if err == nil, let self, self.wanted { self.start(account: account) }
                completion(err)
            }
        }
    }

    static func runSetup(account: String, helperSource: URL?) -> DeskError? {
        guard account.range(of: "^[a-z_][a-z0-9_-]{1,30}$", options: .regularExpression) != nil else {
            return .failed("The account name may only use lowercase letters, digits, - and _.")
        }
        guard let helper = helperSource, FileManager.default.fileExists(atPath: helper.path) else {
            return .failed("The app's command-line tool is missing, so the agent account's helper can't be installed.")
        }
        // A random password, kept in the user's login keychain (the agent account never needs a person to sign in).
        // An account that exists already keeps the one we stored for it (also from earlier builds), so repairing it
        // doesn't have to change its password.
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let known = getpwnam(account) != nil ? (Self.password(for: account) ?? Self.password(for: account, service: AgentAccount.legacyKeychainService)) : nil
        let password = known ?? String(secureRandom(28).map { alphabet[Int($0) % alphabet.count] })
        let stored = run("/usr/bin/security", ["add-generic-password", "-U", "-a", account, "-s", AgentAccount.keychainService,
                                               "-l", "Sidedesk account (\(account))", "-w", password])
        guard stored.status == 0 else { return .failed("Couldn't save the agent account's password in your keychain: \(stored.error)") }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sidedesk-setup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let script = dir.appendingPathComponent("setup.sh"), secret = dir.appendingPathComponent("secret")
            try setupScript.write(to: script, atomically: true, encoding: .utf8)
            FileManager.default.createFile(atPath: secret.path, contents: Data(password.utf8), attributes: [.posixPermissions: 0o600])
            let osa = [
                "on run argv",
                "do shell script \"/bin/sh \" & quoted form of item 1 of argv & \" \" & quoted form of item 2 of argv & \" \" & quoted form of item 3 of argv & \" \" & quoted form of item 4 of argv & \" \" & quoted form of item 5 of argv with prompt \"Sidedesk wants to set up a separate account, so AI agents get their own screen, pointer and keyboard.\" with administrator privileges",
                "end run",
            ]
            let r = run("/usr/bin/osascript", osa.flatMap { ["-e", $0] } + [script.path, account, secret.path, helper.path, NSUserName()])
            if r.status != 0 {
                if r.error.contains("-128") { return .failed("Setup was cancelled.") }
                return .failed("Setup didn't finish: \(r.error.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            return nil
        } catch {
            return .failed("Couldn't prepare the setup: \(error.localizedDescription)")
        }
    }

    /// Runs as root, once. Arguments: account, password file, helper tool, the user who ran setup.
    static let setupScript = #"""
    #!/bin/sh
    # Sidedesk: sets up the agents' own account. Safe to run again (it repairs).
    A="$1"; SECRET="$2"; HELPER="$3"; OWNER="$4"
    SHARED="\#(AgentAccount.sharedFolder)"; LABEL="\#(AgentAccount.helperLabel)"; OLDLABEL="\#(AgentAccount.legacyHelperLabel)"
    PW="$(cat "$SECRET")"; rm -f "$SECRET"
    [ -n "$PW" ] || { echo "no password given" >&2; exit 2; }

    # A hidden standard account (not an administrator), with the new password.
    if id "$A" >/dev/null 2>&1; then
      dscl . -authonly "$A" "$PW" >/dev/null 2>&1 || dscl . -passwd "/Users/$A" "$PW" || { echo "couldn't set the account's password" >&2; exit 3; }
    else
      # Full names must be unique on a Mac: a second desk account gets its short name added.
      FULL="\#(AgentAccount.fullName)"; [ "$A" = "\#(AgentAccount.defaultName)" ] || FULL="\#(AgentAccount.fullName) ($A)"
      OUT="$(sysadminctl -addUser "$A" -fullName "$FULL" -password "$PW" -home "/Users/$A" 2>&1)"
      id "$A" >/dev/null 2>&1 || { echo "couldn't create the account: $(echo "$OUT" | grep -v '^$' | tail -2 | sed 's/^[0-9: .-]*sysadminctl\[[0-9:]*\] //')" >&2; exit 3; }
    fi
    dscl . -create "/Users/$A" IsHidden 1
    createhomedir -c -u "$A" >/dev/null 2>&1
    H="/Users/$A"
    mkdir -p "$H/Library/Preferences" "$H/Library/LaunchAgents"

    # Skip Setup Assistant: nobody will ever sign in to this account in person.
    P="$H/Library/Preferences/com.apple.SetupAssistant.plist"
    V="$(sw_vers -productVersion)"; B="$(sw_vers -buildVersion)"
    for k in DidSeeAccessibility DidSeeActivationLock DidSeeAppStore DidSeeAppearanceSetup DidSeeApplePaySetup \
             DidSeeCloudSetup DidSeeIntelligence DidSeeLockdownMode DidSeePrivacy DidSeeScreenTime DidSeeSiriSetup \
             DidSeeSyncSetup DidSeeSyncSetup2 DidSeeTermsOfAddress DidSeeTouchIDSetup DidSeeiCloudLoginForStorageServices \
             GPOnboardingHasShown SkipFirstLoginOptimization; do
      defaults write "$P" "$k" -bool true
    done
    for k in LastSeenBuddyBuildVersion LastPreLoginTasksPerformedBuild InitialSetupBuildVersion; do defaults write "$P" "$k" "$B"; done
    for k in LastSeenCloudProductVersion LastSeenSiriProductVersion LastSeenGlassTintUpsellProductVersion \
             LastSeenDiagnosticsProductVersion LastPreLoginTasksPerformedVersion InitialSetupProductVersion; do
      defaults write "$P" "$k" "$V"
    done
    defaults write "$P" LastSeenAgeRangeSelectionProductVersion "$V"   # the Age Range pane (macOS 27)
    defaults write "$P" MiniBuddyShouldLaunchToResumeSetup -bool false
    defaults write "$P" InitialAccountOnMac -bool false
    PP="$H/Library/Preferences/com.apple.setupassistant.privacypane.plist"
    defaults write "$PP" HasSeenPrivacy -bool true; defaults write "$PP" LastSeenPrivacyVersion -int 2
    defaults write "$PP" MigrationVersion -int 1
    defaults write "$P" selectedFDEEscrowType DeclinedFDE

    # The user's trackpad, mouse and keyboard settings: a session signing in applies its own to the shared hardware.
    for d in com.apple.AppleMultitouchTrackpad com.apple.driver.AppleBluetoothMultitouch.trackpad \
             com.apple.AppleMultitouchMouse com.apple.driver.AppleBluetoothMultitouch.mouse; do
      [ -f "/Users/$OWNER/Library/Preferences/$d.plist" ] && cp -f "/Users/$OWNER/Library/Preferences/$d.plist" "$H/Library/Preferences/"
    done
    UUID="$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/{print $4}')"
    mkdir -p "$H/Library/Preferences/ByHost"
    for f in "/Users/$OWNER/Library/Preferences/.GlobalPreferences.plist" "/Users/$OWNER/Library/Preferences/ByHost/.GlobalPreferences.$UUID.plist"; do
      [ -f "$f" ] || continue
      case "$f" in *ByHost*) T="$H/Library/Preferences/ByHost/.GlobalPreferences.$UUID";; *) T="$H/Library/Preferences/.GlobalPreferences";; esac
      for k in com.apple.mouse.tapBehavior com.apple.swipescrolldirection com.apple.trackpad.scaling com.apple.mouse.scaling \
               com.apple.trackpad.forceClick com.apple.trackpad.enableSecondaryClick AppleEnableSwipeNavigateWithScrolls \
               KeyRepeat InitialKeyRepeat com.apple.trackpad.scrolling; do
        v="$(defaults read "${f%.plist}" "$k" 2>/dev/null)" || continue
        case "$(defaults read-type "${f%.plist}" "$k" 2>/dev/null)" in
          *boolean) defaults write "$T" "$k" -bool "$v";; *integer) defaults write "$T" "$k" -int "$v";;
          *float) defaults write "$T" "$k" -float "$v";; *) defaults write "$T" "$k" -string "$v";;
        esac
      done
    done

    # Allowed to use Screen Sharing (only matters when access is limited to some users).
    if dscl . -read /Groups/com.apple.access_screensharing >/dev/null 2>&1; then
      dseditgroup -o edit -a "$A" -t user com.apple.access_screensharing
    fi

    # The shared folder: the helper's socket, its copy of the tool, files for the agent.
    mkdir -p "$SHARED/bin" "$SHARED/files"
    # Owned by root, writable by group staff (the user and every agent account), so no one account takes it over.
    chown root:staff "$SHARED" "$SHARED/files"; chown "$OWNER":staff "$SHARED/bin"
    chmod 775 "$SHARED" "$SHARED/bin" "$SHARED/files"
    # Always a new file renamed into place: rewriting a signed binary in place gets it killed at launch
    # (macOS keeps the old signature for that file), and launchd then gives up on the helper.
    N="$SHARED/bin/.sidedesk.new.$$"
    cp "$HELPER" "$N" && chown "$OWNER":staff "$N" && chmod 775 "$N" && mv -f "$N" "$SHARED/bin/sidedesk"

    # The helper starts with the agent's session.
    PL="$H/Library/LaunchAgents/$LABEL.plist"
    rm -f "$H/Library/LaunchAgents/$OLDLABEL.plist"
    cat > "$PL" <<PLIST
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>Label</key><string>$LABEL</string>
      <key>ProgramArguments</key><array><string>$SHARED/bin/sidedesk</string><string>session-helper</string></array>
      <key>RunAtLoad</key><true/>
      <key>KeepAlive</key><true/>
      <key>LimitLoadToSessionType</key><string>Aqua</string>
      <key>ProcessType</key><string>Interactive</string>
    </dict></plist>
    PLIST
    chown -R "$A":staff "$H/Library"
    # A session that's running already gets the helper now (and loses the one from earlier builds).
    U="$(id -u "$A")"
    if launchctl print "gui/$U" >/dev/null 2>&1; then
      launchctl bootout "gui/$U/$OLDLABEL" >/dev/null 2>&1
      launchctl bootout "gui/$U/$LABEL" >/dev/null 2>&1
      launchctl bootstrap "gui/$U" "$PL" >/dev/null 2>&1
    fi

    # Screen Sharing on (its picture also needs it switched on once in System Settings; the app checks).
    launchctl enable system/com.apple.screensharing
    launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist >/dev/null 2>&1
    exit 0
    """#
}

// MARK: - The helper inside the agent's session

/// Line-based JSON over the shared folder's socket: {"cmd": "...", "args": {...}} → {"ok": true, ...}.
public enum AgentHelperClient {
    public static func request(_ command: String, _ args: [String: String], timeout: TimeInterval = 8,
                               path: String) -> Result<[String: Any], DeskError> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.failed("no socket")) }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return .failure(.failed("socket path too long")) }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in for (i, b) in bytes.enumerated() { p[i] = b }; p[bytes.count] = 0 }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
        guard ok else { return .failure(.failed("The helper in the agent account isn't running yet (its session may still be starting).")) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        guard var line = try? JSONSerialization.data(withJSONObject: ["cmd": command, "args": args]) else { return .failure(.failed("bad request")) }
        line.append(0x0A)
        let sent = line.withUnsafeBytes { write(fd, $0.baseAddress!, line.count) }
        guard sent == line.count else { return .failure(.failed("The helper closed the connection.")) }
        var reply = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while !reply.contains(0x0A) {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            reply.append(contentsOf: buf[0..<n])
        }
        guard let end = reply.firstIndex(of: 0x0A),
              let obj = try? JSONSerialization.jsonObject(with: reply[..<end]) as? [String: Any] else {
            return command == "exit" || command == "logout" ? .success([:]) : .failure(.failed("The helper didn't answer."))
        }
        if obj["ok"] as? Bool == true { return .success(obj) }
        let message = obj["error"] as? String ?? "The helper couldn't do that."
        if obj["notFound"] as? Bool == true { return .failure(.appNotFound(args["app"] ?? "")) }
        return .failure(.failed(message))
    }
}

/// `gsd session-helper`: runs inside the agent account's session (started by launchd at sign-in). Needs no
/// permissions: it opens, lists and quits apps and reads or sets the clipboard there.
public enum AgentHelperServer {
    public static func run(path: String = AgentAccount.socketPath(for: NSUserName())) -> Never {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        unlink(path)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in for (i, b) in bytes.enumerated() { p[i] = b }; p[bytes.count] = 0 }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
        guard bound, listen(fd, 8) == 0 else {
            FileHandle.standardError.write("session-helper: can't listen on \(path)\n".data(using: .utf8)!)
            exit(1)
        }
        chmod(path, 0o660)   // the user and this account share group staff
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                Thread.detachNewThread { serve(c) }
            }
        }
        RunLoop.main.run()
        exit(0)
    }

    private static func serve(_ c: Int32) {
        defer { close(c) }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while !data.contains(0x0A) {
            let n = read(c, &buf, buf.count)
            if n <= 0 { return }
            data.append(contentsOf: buf[0..<n])
            if data.count > 4 << 20 { return }
        }
        let end = data.firstIndex(of: 0x0A)!
        let req = (try? JSONSerialization.jsonObject(with: data[..<end])) as? [String: Any] ?? [:]
        let cmd = req["cmd"] as? String ?? ""
        let args = req["args"] as? [String: String] ?? [:]
        let sem = DispatchSemaphore(value: 0)
        var reply: [String: Any] = [:]
        DispatchQueue.main.async {
            handle(cmd, args) { r in reply = r; sem.signal() }
        }
        _ = sem.wait(timeout: .now() + 40)
        var out = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{\"ok\":false}".utf8)
        out.append(0x0A)
        _ = out.withUnsafeBytes { write(c, $0.baseAddress!, out.count) }
        if cmd == "exit" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) } }
        if cmd == "logout" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                _ = MacAccountDesk.run("/bin/launchctl", ["bootout", "gui/\(getuid())"])
            }
        }
    }

    private static func fail(_ s: String, notFound: Bool = false) -> [String: Any] { ["ok": false, "error": s, "notFound": notFound] }

    static func findApp(_ name: String) -> URL? {
        if name.hasPrefix("/") { return FileManager.default.fileExists(atPath: name) ? URL(fileURLWithPath: name) : nil }
        if name.contains("."), !name.contains(" "), !name.lowercased().hasSuffix(".app"),
           let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return u }
        let want = (name.lowercased().hasSuffix(".app") ? String(name.dropLast(4)) : name).lowercased()
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                    NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        for d in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: d) else { continue }
            if let hit = items.first(where: { $0.lowercased() == want + ".app" }) { return URL(fileURLWithPath: d).appendingPathComponent(hit) }
        }
        for d in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: d) else { continue }
            if let hit = items.first(where: { $0.lowercased().hasSuffix(".app") && $0.lowercased().contains(want) }) { return URL(fileURLWithPath: d).appendingPathComponent(hit) }
        }
        return nil
    }

    static func running(_ key: String) -> [NSRunningApplication] {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let pid = Int32(key) { return apps.filter { $0.processIdentifier == pid } }
        let exact = apps.filter { ($0.localizedName ?? "").caseInsensitiveCompare(key) == .orderedSame || $0.bundleIdentifier == key }
        return exact.isEmpty ? apps.filter { ($0.localizedName ?? "").localizedCaseInsensitiveContains(key) } : exact
    }

    private static func handle(_ cmd: String, _ args: [String: String], reply: @escaping ([String: Any]) -> Void) {
        switch cmd {
        case "ping", "exit", "logout":
            reply(["ok": true, "user": NSUserName(), "version": 1])
        case "prepare":
            // The session must never lock itself: nobody could type the password there.
            if let pw = args["password"], !pw.isEmpty {
                _ = MacAccountDesk.run("/usr/sbin/sysadminctl", ["-screenLock", "off", "-password", pw])
            }
            _ = MacAccountDesk.run("/usr/bin/defaults", ["-currentHost", "write", "com.apple.screensaver", "idleTime", "-int", "0"])
            // The same trackpad, mouse and keyboard settings as the user, so this session never changes how theirs behave.
            if let json = args["inputPrefs"]?.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                for (domain, xml) in (o["domains"] as? [String: String]) ?? [:] where MacAccountDesk.inputDomains.contains(domain) {
                    MacAccountDesk.run("/usr/bin/defaults", ["import", domain, "-"], input: Data(xml.utf8))
                }
                for g in (o["globals"] as? [[String: Any]]) ?? [] {
                    guard let key = g["key"] as? String, MacAccountDesk.inputGlobals.contains(where: { $0.key == key }), let value = g["value"] as? String else { continue }
                    let flag: String
                    switch g["type"] as? String {
                    case "boolean": flag = "-bool"
                    case "integer": flag = "-int"
                    case "float": flag = "-float"
                    default: flag = "-string"
                    }
                    MacAccountDesk.run("/usr/bin/defaults", ((g["currentHost"] as? Bool) == true ? ["-currentHost"] : []) + ["write", "NSGlobalDomain", key, flag, value])
                }
            }
            reply(["ok": true])
        case "open":
            let doc = args["document"].flatMap { $0.isEmpty ? nil : $0 }
            var docURL: URL?
            if let doc {
                if let u = URL(string: doc), let s = u.scheme, s.count > 1 { docURL = u }
                else {
                    let path = (doc as NSString).expandingTildeInPath
                    guard FileManager.default.isReadableFile(atPath: path) else {
                        return reply(fail("The agent account can't read \(doc). Put files for the agent in \(AgentAccount.filesFolder)."))
                    }
                    docURL = URL(fileURLWithPath: path)
                }
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            let finish: (NSRunningApplication?, Error?) -> Void = { app, err in
                DispatchQueue.main.async {
                    if let app { reply(["ok": true, "name": app.localizedName ?? args["app"] ?? "", "pid": Int(app.processIdentifier), "bundleID": app.bundleIdentifier ?? ""]) }
                    else { reply(fail(err?.localizedDescription ?? "It didn't open.")) }
                }
            }
            let name = args["app"] ?? ""
            if name.isEmpty || name == "-" {
                guard let docURL else { return reply(fail("Say which app or link to open.")) }
                NSWorkspace.shared.open([docURL], withApplicationAt: NSWorkspace.shared.urlForApplication(toOpen: docURL) ?? URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: config, completionHandler: finish)
                return
            }
            guard let appURL = findApp(name) else { return reply(fail("No app called “\(name)” in the agent account.", notFound: true)) }
            if let docURL { NSWorkspace.shared.open([docURL], withApplicationAt: appURL, configuration: config, completionHandler: finish) }
            else { NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: finish) }
        case "activate":
            guard let app = running(args["app"] ?? "").first else { return reply(fail("“\(args["app"] ?? "")” isn't running in the agent account.", notFound: true)) }
            app.activate()
            reply(["ok": true, "name": app.localizedName ?? ""])
        case "quit":
            let apps = running(args["app"] ?? "")
            guard !apps.isEmpty else { return reply(fail("“\(args["app"] ?? "")” isn't running in the agent account.", notFound: true)) }
            for a in apps { if args["force"] == "1" { a.forceTerminate() } else { a.terminate() } }
            reply(["ok": true, "quit": apps.map { $0.localizedName ?? "" }])
        case "apps":
            let list = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map { a -> [String: Any] in
                ["name": a.localizedName ?? "", "pid": Int(a.processIdentifier), "bundleID": a.bundleIdentifier ?? "", "active": a.isActive]
            }
            reply(["ok": true, "apps": list])
        case "windows":
            let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
            let list = info.compactMap { w -> [String: Any]? in
                guard (w[kCGWindowLayer as String] as? Int) == 0, let b = w[kCGWindowBounds as String] as? [String: Double] else { return nil }
                return ["app": w[kCGWindowOwnerName as String] as? String ?? "", "pid": w[kCGWindowOwnerPID as String] as? Int ?? 0,
                        "x": b["X"] ?? 0, "y": b["Y"] ?? 0, "width": b["Width"] ?? 0, "height": b["Height"] ?? 0]
            }
            reply(["ok": true, "windows": list])
        case "clipboard-get":
            reply(["ok": true, "text": NSPasteboard.general.string(forType: .string) ?? ""])
        case "clipboard-set":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(args["text"] ?? "", forType: .string)
            reply(["ok": true])
        default:
            reply(fail("unknown command \(cmd)"))
        }
    }
}
