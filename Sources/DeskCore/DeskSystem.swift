import Foundation
import CoreGraphics

// The Agent Desk: a screen of its own for AI agents. Apps on it are driven in the background through
// Accessibility (press, caret, values, menus) and keystrokes sent to one app, so the user's pointer and
// keyboard focus stay where they are. This file holds the types and the system interface; the real
// implementation is MacDeskSystem, the test one FakeDeskSystem.

/// A window of an app on the desk (or one that should be moved there).
public struct DeskWindow: Equatable, Sendable {
    public var pid: Int32
    public var title: String
    /// Global screen coordinates (top-left origin), as macOS reports them.
    public var frame: CGRect
    public init(pid: Int32, title: String, frame: CGRect) { self.pid = pid; self.title = title; self.frame = frame }
}

/// Something an agent can see or use: a button, a field, a link, a piece of text…
public struct DeskElement: Equatable, Sendable {
    /// Valid until the next listing.
    public var id: Int
    public var pid: Int32
    public var role: String      // short form: button, field, text, link, checkbox…
    public var label: String
    public var value: String?
    public var frame: CGRect     // global
    public var enabled: Bool
    public var actions: [String]
    public init(id: Int, pid: Int32, role: String, label: String, value: String? = nil, frame: CGRect, enabled: Bool = true, actions: [String] = []) {
        self.id = id; self.pid = pid; self.role = role; self.label = label; self.value = value; self.frame = frame; self.enabled = enabled; self.actions = actions
    }
}

public enum ClickKind: String, Sendable { case left, right, double }

/// What a click turned into.
public enum ClickOutcome: Equatable, Sendable {
    case pressed(String)       // a button, link, checkbox… (its description)
    case caret(String, Int)    // the caret was put in a text field at this position
    case selected(String)      // a row or cell was selected
    case menu(String)          // its context menu opened
    case raw(String)           // nothing usable through Accessibility; a plain click was sent (apps in the background usually ignore it)
}

public enum DeskError: Error, Equatable, Sendable {
    case accessibilityNeeded
    case screenRecordingNeeded
    case appNotFound(String)
    case noWindow(String)
    case failed(String)

    public var message: String {
        switch self {
        case .accessibilityNeeded: return "The app needs Accessibility permission (System Settings › Privacy & Security › Accessibility)."
        case .screenRecordingNeeded: return "Screenshots need Screen Recording permission for the app (Sidedesk Settings › Allow…)."
        case .appNotFound(let s): return "No app called “\(s)” was found. Use its name as in /Applications, or its bundle id."
        case .noWindow(let s): return "\(s) didn't show a window within 15 seconds."
        case .failed(let s): return s
        }
    }
}

/// A key and its modifiers, as `CGEventFlags` raw bits.
public struct DeskKey: Equatable, Sendable {
    public var keyCode: UInt16
    public var flags: UInt64
    public init(keyCode: UInt16, flags: UInt64 = 0) { self.keyCode = keyCode; self.flags = flags }

    public static let command: UInt64 = 0x100000, shift: UInt64 = 0x20000, option: UInt64 = 0x80000, control: UInt64 = 0x40000

    static let named: [String: UInt16] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    /// Parses "cmd+s", "shift+tab", "return", "ctrl+option+left".
    public init?(parsing s: String) {
        var flags: UInt64 = 0
        var key: UInt16?
        for raw in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch raw {
            case "cmd", "command", "⌘": flags |= Self.command
            case "shift", "⇧": flags |= Self.shift
            case "opt", "option", "alt", "⌥": flags |= Self.option
            case "ctrl", "control", "⌃": flags |= Self.control
            default:
                guard key == nil, let k = Self.named[raw] else { return nil }
                key = k
            }
        }
        guard let key else { return nil }
        self.init(keyCode: key, flags: flags)
    }
}

/// Everything the desk needs from macOS.
public protocol DeskSystem: AnyObject {
    var accessibilityGranted: Bool { get }
    var screenRecordingGranted: Bool { get }
    /// Shows the macOS prompt (or opens System Settings) for Screen Recording.
    func requestScreenRecording()

    /// Where a display is, in global coordinates (zero when it isn't online yet).
    func bounds(of display: CGDirectDisplayID) -> CGRect
    /// Moves a display so it only touches the others at one corner (the pointer rarely wanders onto it).
    func placeAtCorner(_ display: CGDirectDisplayID)

    /// The running app matching a name, bundle id or path, if any.
    func runningApp(_ name: String) -> (pid: Int32, name: String)?
    func appName(pid: Int32) -> String?
    func isRunning(pid: Int32) -> Bool
    /// Starts an app (or opens a document or link in it) without bringing it to the front.
    func open(_ app: String, document: String?, completion: @escaping (Result<Int32, DeskError>) -> Void)
    func quit(pid: Int32)

    /// The app's windows Accessibility can reach (current Space, plus its main and focused window wherever it is).
    func windows(pid: Int32) -> [DeskWindow]
    /// Moves (and, when it's too big, shrinks) every window of the app whose middle isn't inside `area`.
    /// Returns how many moved.
    func gather(pid: Int32, into area: CGRect) -> Int
    /// The topmost ordinary window at a point, and its app.
    func appAt(_ point: CGPoint) -> Int32?
    /// The frame of the app's focused window (where its keystrokes go).
    func focusedWindowFrame(pid: Int32) -> CGRect?

    func elements(pids: [Int32], inside area: CGRect, limit: Int) -> [DeskElement]
    func click(pid: Int32, at point: CGPoint, kind: ClickKind) -> ClickOutcome
    func press(element id: Int) -> Bool
    func setValue(element id: Int, _ text: String) -> Bool
    func focus(element id: Int) -> Bool
    func element(_ id: Int) -> DeskElement?
    /// Presses a menu item by path, e.g. ["File", "Save"].
    func menu(pid: Int32, path: [String]) -> Bool
    func scroll(pid: Int32, at point: CGPoint, lines: Int) -> Bool

    func type(pid: Int32, _ text: String)
    func key(pid: Int32, _ key: DeskKey)
    /// Selects all the text in the app's focused field (⌘A itself is ignored by apps in the background).
    func selectAll(pid: Int32) -> Bool

    /// A PNG of one display, one pixel per point (so pixels in the picture are desk coordinates).
    func screenshot(display: CGDirectDisplayID, completion: @escaping (Result<(png: Data, width: Int, height: Int), DeskError>) -> Void)
}

/// A desk with no real apps, for tests and snapshots. Records what it was asked to do.
public final class FakeDeskSystem: DeskSystem {
    public var accessibilityGranted = true
    public var screenRecordingGranted = true
    public var displayBounds: [CGDirectDisplayID: CGRect] = [:]
    public var apps: [Int32: String] = [:]
    public var installed: Set<String> = ["TextEdit", "Safari", "Calculator"]
    public var windowList: [Int32: [DeskWindow]] = [:]
    public var elementList: [DeskElement] = []
    public var log: [String] = []
    public var nextPID: Int32 = 500
    public var focused: [Int32: CGRect] = [:]
    public init() {}

    public func requestScreenRecording() { log.append("request screen recording") }
    public func bounds(of display: CGDirectDisplayID) -> CGRect { displayBounds[display] ?? .zero }
    public func placeAtCorner(_ display: CGDirectDisplayID) { log.append("corner \(display)") }
    public func runningApp(_ name: String) -> (pid: Int32, name: String)? {
        apps.first { $0.value.caseInsensitiveCompare(name) == .orderedSame }.map { ($0.key, $0.value) }
    }
    public func appName(pid: Int32) -> String? { apps[pid] }
    public func isRunning(pid: Int32) -> Bool { apps[pid] != nil }
    public func open(_ app: String, document: String?, completion: @escaping (Result<Int32, DeskError>) -> Void) {
        log.append("open \(app)\(document.map { " " + $0 } ?? "")")
        if let r = runningApp(app) { completion(.success(r.pid)); return }
        guard let name = installed.first(where: { $0.caseInsensitiveCompare(app) == .orderedSame }) else { completion(.failure(.appNotFound(app))); return }
        nextPID += 1
        apps[nextPID] = name
        windowList[nextPID] = [DeskWindow(pid: nextPID, title: name, frame: CGRect(x: 100, y: 100, width: 600, height: 400))]
        focused[nextPID] = CGRect(x: 100, y: 100, width: 600, height: 400)
        completion(.success(nextPID))
    }
    public func quit(pid: Int32) { log.append("quit \(pid)"); apps[pid] = nil; windowList[pid] = nil }
    public func windows(pid: Int32) -> [DeskWindow] { windowList[pid] ?? [] }
    public func gather(pid: Int32, into area: CGRect) -> Int {
        var moved = 0
        windowList[pid] = (windowList[pid] ?? []).map { w in
            guard !area.contains(CGPoint(x: w.frame.midX, y: w.frame.midY)) else { return w }
            moved += 1
            var w = w
            w.frame.origin = CGPoint(x: area.minX + 40, y: area.minY + 40)
            return w
        }
        if moved > 0, let f = windowList[pid]?.first?.frame { focused[pid] = f }
        return moved
    }
    public func appAt(_ point: CGPoint) -> Int32? {
        windowList.values.flatMap { $0 }.first { $0.frame.contains(point) }?.pid
    }
    public func focusedWindowFrame(pid: Int32) -> CGRect? { focused[pid] }
    public func elements(pids: [Int32], inside area: CGRect, limit: Int) -> [DeskElement] {
        Array(elementList.filter { pids.contains($0.pid) && area.intersects($0.frame) }.prefix(limit))
    }
    public func click(pid: Int32, at point: CGPoint, kind: ClickKind) -> ClickOutcome {
        log.append("click \(pid) \(Int(point.x)),\(Int(point.y)) \(kind.rawValue)")
        if let e = elementList.first(where: { $0.pid == pid && $0.frame.contains(point) }) {
            return e.role == "field" ? .caret(e.label, 0) : .pressed("\(e.role) “\(e.label)”")
        }
        return .raw("nothing there")
    }
    public func press(element id: Int) -> Bool { log.append("press \(id)"); return elementList.contains { $0.id == id } }
    public func setValue(element id: Int, _ text: String) -> Bool {
        guard let i = elementList.firstIndex(where: { $0.id == id }) else { return false }
        elementList[i].value = text; log.append("set \(id) \(text)"); return true
    }
    public func focus(element id: Int) -> Bool { log.append("focus \(id)"); return elementList.contains { $0.id == id } }
    public func element(_ id: Int) -> DeskElement? { elementList.first { $0.id == id } }
    public func menu(pid: Int32, path: [String]) -> Bool { log.append("menu \(pid) \(path.joined(separator: " > "))"); return path.count >= 2 }
    public func scroll(pid: Int32, at point: CGPoint, lines: Int) -> Bool { log.append("scroll \(pid) \(lines)"); return true }
    public func type(pid: Int32, _ text: String) { log.append("type \(pid) \(text)") }
    public func key(pid: Int32, _ key: DeskKey) { log.append("key \(pid) \(key.keyCode) \(key.flags)") }
    public func selectAll(pid: Int32) -> Bool { log.append("select all \(pid)"); return true }
    public func screenshot(display: CGDirectDisplayID, completion: @escaping (Result<(png: Data, width: Int, height: Int), DeskError>) -> Void) {
        guard screenRecordingGranted else { completion(.failure(.screenRecordingNeeded)); return }
        let b = bounds(of: display)
        completion(.success((Data([0x89, 0x50, 0x4E, 0x47]), Int(b.width), Int(b.height))))
    }
}
