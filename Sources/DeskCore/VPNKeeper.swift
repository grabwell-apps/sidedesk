import Foundation
import SystemConfiguration
import os

/// Signing an agent account's session in makes macOS treat that account as the console user, and Network
/// Extension then stops the VPNs that belong to the user (WireGuard and other app VPNs log "last stop reason
/// Console user changed"). The keeper notes which VPNs are connected just before a sign-in and, when the console
/// user changes and one of them drops within the next two minutes, connects it again.
///
/// It only ever restarts a VPN that was connected before the sign-in, only when the console user really changed,
/// and never while another VPN is up (the user may have switched tunnels on purpose).
public final class VPNKeeper {
    public static let shared = VPNKeeper()

    /// Turned off with `defaults write app.grabwell.sidedesk keepVPNConnected -bool NO`.
    static var enabled: Bool { UserDefaults.standard.object(forKey: "keepVPNConnected") as? Bool ?? true }

    enum Status: Equatable { case connected, disconnected, busy }

    /// Service id → status, for every VPN service.
    var vpnStates: () -> [String: Status]
    var consoleUID: () -> uid_t?
    var startService: (String) -> Void
    var now: () -> Date

    static let window: TimeInterval = 120
    static let retryAfter: TimeInterval = 15
    static let maxTries = 2

    private(set) var watched: Set<String> = []
    private var baselineUID: uid_t?
    private var until = Date.distantPast
    private var tries: [String: (count: Int, last: Date)] = [:]
    private let queue = DispatchQueue(label: "app.grabwell.sidedesk.vpn")
    private var timer: DispatchSourceTimer?
    static let log = Logger(subsystem: "app.grabwell.sidedesk", category: "vpn")

    init(vpnStates: @escaping () -> [String: Status] = VPNKeeper.scutilStates,
         consoleUID: @escaping () -> uid_t? = VPNKeeper.currentConsoleUID,
         startService: @escaping (String) -> Void = VPNKeeper.scutilStart,
         now: @escaping () -> Date = Date.init) {
        self.vpnStates = vpnStates
        self.consoleUID = consoleUID
        self.startService = startService
        self.now = now
    }

    /// Call just before an agent account signs in (or may sign in): starts a two-minute watch.
    public func willSignIn() {
        guard Self.enabled else { return }
        queue.async { [self] in
            noteSignIn()
            guard timer == nil, !watched.isEmpty else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 3, repeating: 3)
            t.setEventHandler { [weak self] in
                guard let self else { return }
                if !self.check() { self.timer?.cancel(); self.timer = nil }
            }
            timer = t
            t.resume()
        }
    }

    /// Records the VPNs connected now. A watch already running keeps its services and its first console user.
    func noteSignIn() {
        let up = vpnStates().filter { $0.value == .connected }.map(\.key)
        if now() > until {
            watched = []
            tries = [:]
            baselineUID = consoleUID()
        }
        watched.formUnion(up)
        until = now().addingTimeInterval(Self.window)
    }

    /// One look. Returns whether the watch goes on.
    @discardableResult
    func check() -> Bool {
        guard now() <= until, !watched.isEmpty else { watched = []; return false }
        guard let base = baselineUID, let uid = consoleUID(), uid != base else { return true }
        let states = vpnStates()
        // Another VPN is up or on its way: the user (or on-demand) chose it, so leave everything alone.
        if states.contains(where: { !watched.contains($0.key) && $0.value != .disconnected }) { return true }
        for id in watched.sorted() {
            switch states[id] {
            case .connected?:
                if tries[id] != nil { Self.log.notice("VPN \(id, privacy: .public) is connected again") }
                watched.remove(id)
            case .disconnected?:
                let t = tries[id] ?? (0, .distantPast)
                guard t.count < Self.maxTries, now().timeIntervalSince(t.last) >= Self.retryAfter else { continue }
                Self.log.notice("VPN \(id, privacy: .public) stopped when an agent account signed in: connecting it again")
                tries[id] = (t.count + 1, now())
                startService(id)
            case .busy?:
                continue
            case nil:
                watched.remove(id)   // the service is gone
            }
        }
        return !watched.isEmpty
    }

    // MARK: The real Mac

    /// Parses `scutil --nc list`: `* (Connected)   <id> VPN (com.wireguard.macos) "Name"   [VPN:…]`.
    static func parse(_ list: String) -> [String: Status] {
        var out: [String: Status] = [:]
        for line in list.split(separator: "\n") where line.contains("[VPN") || line.contains(" VPN (") {
            guard let open = line.firstIndex(of: "("), let close = line[open...].firstIndex(of: ")") else { continue }
            let word = line[line.index(after: open)..<close]
            let rest = line[line.index(after: close)...].split(separator: " ", omittingEmptySubsequences: true)
            guard let id = rest.first, UUID(uuidString: String(id)) != nil else { continue }
            out[String(id)] = word == "Connected" ? .connected : word == "Disconnected" ? .disconnected : .busy
        }
        return out
    }

    static func scutilStates() -> [String: Status] {
        let r = MacAccountDesk.run("/usr/sbin/scutil", ["--nc", "list"])
        return r.status == 0 ? parse(r.output) : [:]
    }

    static func scutilStart(_ id: String) {
        MacAccountDesk.run("/usr/sbin/scutil", ["--nc", "start", id])
    }

    static func currentConsoleUID() -> uid_t? {
        var uid: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, nil) != nil else { return nil }
        return uid
    }
}
