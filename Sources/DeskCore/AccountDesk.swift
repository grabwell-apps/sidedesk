import Foundation
import CoreGraphics

// The Agent Desk in an account of its own. A hidden standard account ("agentdesk") gets its own session, started in
// the background by signing in to this Mac's Screen Sharing server: it has its own screen, pointer, keyboard focus
// and clipboard, so agents can click and type like a person while the user keeps working. Nothing of ours needs a
// permission inside that account: pictures and input go through Apple's Screen Sharing, and a small helper started
// there (gsd session-helper) only opens, lists and quits apps and reads or sets the clipboard.

public enum AccountDeskState: Equatable, Sendable {
    case off
    /// No agent account yet (or no password for it in the keychain): run setup.
    case notSetUp
    case connecting
    case ready
    /// This Mac's Screen Sharing isn't on.
    case screenSharingOff
    /// Connected, but the pictures are black: Screen Sharing was turned on without System Settings, so macOS
    /// doesn't let it see the agent's screen. Turning it off and on once in System Settings fixes it.
    case blackScreen
    case failed(String)

    public var summary: String {
        switch self {
        case .off: return "off"
        case .notSetUp: return "not set up"
        case .connecting: return "connecting"
        case .ready: return "ready"
        case .screenSharingOff: return "Screen Sharing is off"
        case .blackScreen: return "screen not visible"
        case .failed(let s): return s
        }
    }
    public var advice: String? {
        switch self {
        case .notSetUp: return "Set up the agent account in Sidedesk’s settings (asks for your administrator password once)."
        case .screenSharingOff: return "Turn on Screen Sharing in System Settings › General › Sharing."
        case .blackScreen: return "In System Settings › General › Sharing, turn Screen Sharing off and on again once, so macOS lets it see the agent's screen."
        default: return nil
        }
    }
}

/// An app running in the agent account.
public struct AccountApp: Equatable, Sendable {
    public var name: String
    public var pid: Int32
    public var bundleID: String
    public var active: Bool
    public init(name: String, pid: Int32, bundleID: String = "", active: Bool = false) {
        self.name = name; self.pid = pid; self.bundleID = bundleID; self.active = active
    }
}

public enum AgentAccount {
    public static let defaultName = "sidedesk"
    public static let fullName = "Sidedesk"
    /// The agent account's password lives in the user's login keychain under this service.
    public static let keychainService = "app.grabwell.sidedesk"
    /// Where earlier builds (the Agent Desk in Grabwell Sound & Display) kept it: adopted by setup.
    public static let legacyKeychainService = "app.grabwell.agent-desk"
    /// Shared between the user and the agent account (group staff): the helper's socket, its copy of the
    /// command-line tool, and files handed to the agent.
    public static let sharedFolder = "/Users/Shared/Sidedesk"
    /// One helper socket per account, so accounts never take each other's.
    public static func socketPath(for account: String) -> String { sharedFolder + "/helper-\(account).sock" }
    public static var filesFolder: String { sharedFolder + "/files" }
    public static var helperBinary: String { sharedFolder + "/bin/sidedesk" }
    public static let helperLabel = "app.grabwell.sidedesk.helper"
    public static let legacyHelperLabel = "app.grabwell.agent-desk.helper"
}

/// Everything the own-account desk needs. Input is in points of the agent's screen (top-left origin).
public protocol AccountDeskSystem: AnyObject {
    var state: AccountDeskState { get }
    var onChange: (() -> Void)? { get set }
    /// The agent's screen in points (zero until connected).
    var screenSize: CGSize { get }
    func accountExists(_ name: String) -> Bool
    func start(account: String)
    func stop()
    /// Ends the agent's session and starts a fresh one (clears a locked or stuck screen).
    func restartSession(completion: @escaping (DeskError?) -> Void)

    func screenshot(completion: @escaping (Result<(png: Data, width: Int, height: Int), DeskError>) -> Void)
    func click(_ p: CGPoint, kind: ClickKind, completion: @escaping (DeskError?) -> Void)
    func move(_ p: CGPoint, completion: @escaping (DeskError?) -> Void)
    func drag(from: CGPoint, to: CGPoint, completion: @escaping (DeskError?) -> Void)
    func type(_ text: String, completion: @escaping (DeskError?) -> Void)
    /// "return", "cmd+s"… Returns false if it can't be parsed.
    func key(_ keys: String, completion: @escaping (DeskError?) -> Void) -> Bool
    /// Positive lines scroll down.
    func scroll(_ p: CGPoint, lines: Int, completion: @escaping (DeskError?) -> Void)

    /// Asks the helper inside the agent's session ("open", "quit", "apps", "clipboard-get", "clipboard-set"…).
    func helper(_ command: String, _ args: [String: String], completion: @escaping (Result<[String: Any], DeskError>) -> Void)

    /// Creates (or repairs) the agent account. macOS asks for an administrator password once.
    func setUp(account: String, completion: @escaping (DeskError?) -> Void)
}

/// A pretend agent account for tests and snapshots. Records what it was asked to do.
public final class FakeAccountDesk: AccountDeskSystem {
    public var state: AccountDeskState = .off { didSet { onChange?() } }
    public var onChange: (() -> Void)?
    public var screenSize = CGSize(width: 1512, height: 982)
    public var accounts: Set<String> = []
    public var apps: [AccountApp] = []
    public var clipboard = ""
    public var log: [String] = []
    public init() {}

    public func accountExists(_ name: String) -> Bool { accounts.contains(name) }
    public func start(account: String) { log.append("start \(account)"); state = accounts.contains(account) ? .ready : .notSetUp }
    public func stop() { log.append("stop"); state = .off }
    public func restartSession(completion: @escaping (DeskError?) -> Void) { log.append("restart"); apps = []; completion(nil) }
    public func screenshot(completion: @escaping (Result<(png: Data, width: Int, height: Int), DeskError>) -> Void) {
        guard state == .ready else { return completion(.failure(.failed(state.advice ?? "not ready"))) }
        completion(.success((Data([0x89, 0x50, 0x4E, 0x47]), Int(screenSize.width), Int(screenSize.height))))
    }
    public func click(_ p: CGPoint, kind: ClickKind, completion: @escaping (DeskError?) -> Void) { log.append("click \(Int(p.x)),\(Int(p.y)) \(kind.rawValue)"); completion(nil) }
    public func move(_ p: CGPoint, completion: @escaping (DeskError?) -> Void) { log.append("move \(Int(p.x)),\(Int(p.y))"); completion(nil) }
    public func drag(from: CGPoint, to: CGPoint, completion: @escaping (DeskError?) -> Void) {
        log.append("drag \(Int(from.x)),\(Int(from.y)) \(Int(to.x)),\(Int(to.y))"); completion(nil)
    }
    public func type(_ text: String, completion: @escaping (DeskError?) -> Void) { log.append("type \(text)"); completion(nil) }
    public func key(_ keys: String, completion: @escaping (DeskError?) -> Void) -> Bool {
        guard RFBKeys.parse(keys) != nil else { return false }
        log.append("key \(keys)"); completion(nil); return true
    }
    public func scroll(_ p: CGPoint, lines: Int, completion: @escaping (DeskError?) -> Void) { log.append("scroll \(Int(p.x)),\(Int(p.y)) \(lines)"); completion(nil) }
    public func helper(_ command: String, _ args: [String: String], completion: @escaping (Result<[String: Any], DeskError>) -> Void) {
        log.append("helper \(command)" + args.sorted { $0.key < $1.key }.map { " \($0.key)=\($0.value)" }.joined())
        switch command {
        case "open":
            let name = args["app"] ?? "?"
            guard ["Safari", "TextEdit", "Calculator", "Terminal"].contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                return completion(.failure(.appNotFound(name)))
            }
            let pid = Int32(700 + apps.count)
            if !apps.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { apps.append(AccountApp(name: name, pid: pid, active: true)) }
            completion(.success(["name": name, "pid": Int(pid)]))
        case "quit":
            let before = apps.count
            apps.removeAll { $0.name.caseInsensitiveCompare(args["app"] ?? "") == .orderedSame }
            completion(apps.count < before ? .success(["quit": 1]) : .failure(.appNotFound(args["app"] ?? "")))
        case "activate":
            guard let i = apps.firstIndex(where: { $0.name.caseInsensitiveCompare(args["app"] ?? "") == .orderedSame }) else { return completion(.failure(.appNotFound(args["app"] ?? ""))) }
            for j in apps.indices { apps[j].active = j == i }
            completion(.success(["name": apps[i].name]))
        case "apps": completion(.success(["apps": apps.map { ["name": $0.name, "pid": Int($0.pid), "bundleID": $0.bundleID, "active": $0.active] as [String: Any] }]))
        case "clipboard-get": completion(.success(["text": clipboard]))
        case "clipboard-set": clipboard = args["text"] ?? ""; completion(.success([:]))
        default: completion(.failure(.failed("unknown helper command \(command)")))
        }
    }
    public func setUp(account: String, completion: @escaping (DeskError?) -> Void) { log.append("setup \(account)"); accounts.insert(account); completion(nil) }
}
