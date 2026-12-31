import Foundation
import Darwin

/// Bumped when requests or answers change shape; both sides must match (exit code 6 otherwise).
public let controlProtocolVersion = 1

/// Exit codes shared by the command line and MCP.
public enum CommandCode: Int32, Codable, Sendable {
    case ok = 0
    case invalidArguments = 2
    case appNotRunning = 3
    case localControlDisabled = 4
    case unauthorized = 5
    case protocolMismatch = 6
    case unavailable = 7
    case notFound = 9
    case ambiguousTarget = 10
}

/// A small JSON value, so results can be built without Codable boilerplate and sent over the socket.
public indirect enum JSON: Codable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSON]), object([String: JSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSON].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): if n == n.rounded(), abs(n) < 1e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
    public subscript(key: String) -> JSON? { if case .object(let o) = self { return o[key] }; return nil }
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var number: Double? { if case .number(let n) = self { return n }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [JSON]? { if case .array(let a) = self { return a }; return nil }
}

public struct CommandResult: Codable, Equatable, Sendable {
    public var code: CommandCode
    /// Readable text for a terminal (or the error and its recovery hint).
    public var text: String
    public var json: JSON
    public init(_ code: CommandCode = .ok, _ text: String, _ json: JSON = .null) { self.code = code; self.text = text; self.json = json }
    public static func fail(_ code: CommandCode, _ text: String, candidates: [String] = []) -> CommandResult {
        var o: [String: JSON] = ["error": .string(text), "code": .number(Double(code.rawValue))]
        if !candidates.isEmpty { o["candidates"] = .array(candidates.map(JSON.string)) }
        return CommandResult(code, text, .object(o))
    }
}

/// One request, from the command line or MCP.
public struct CommandRequest: Codable, Equatable, Sendable {
    public var args: [String]
    public var dryRun = false
    public var protocolVersion = controlProtocolVersion
    /// Which agent account the command is for (account mode with several accounts). nil: the default account.
    /// Optional and new in 0.2, so older apps simply ignore it and older clients never send it.
    public var account: String?
    public init(_ args: [String], dryRun: Bool = false, account: String? = nil) { self.args = args; self.dryRun = dryRun; self.account = account }
}

/// Where the app listens for its command line: a socket only this user can open. Never on the network.
public enum LocalControlPath {
    public static let bundleID = "app.grabwell.sidedesk"
    public static func directory(bundleID: String = LocalControlPath.bundleID) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/\(bundleID)")
    }
    public static func socket(bundleID: String = LocalControlPath.bundleID) -> String {
        directory(bundleID: bundleID).appendingPathComponent("control.sock").path
    }
}

/// Whether a live server answers on a socket path (a stale socket file left by a process that ended doesn't).
public enum LocalControlServerProbe {
    public static func answers(_ path: String) -> Bool {
        guard let fd = try? LocalControlClient.connect(path) else { return false }
        close(fd)
        return true
    }
}

/// The client side, used by `sidedesk` (and tests): one request, one answer.
public enum LocalControlClient {
    public enum Failure: Error { case noSocket, refused }

    public static func connect(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.refused }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw Failure.noSocket }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { let e = errno; close(fd); throw e == ENOENT ? Failure.noSocket : Failure.refused }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    public static func send(_ req: CommandRequest, fd: Int32) -> Bool {
        guard var d = try? JSONEncoder().encode(req) else { return false }
        d.append(0x0A)
        return d.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    /// Reads one line (blocking), nil at end of stream.
    public static func readLine(fd: Int32, buffer: inout Data) -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            var buf = [UInt8](repeating: 0, count: 16384)
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { return nil }
            buffer.append(contentsOf: buf[0..<n])
        }
    }

    public static func request(_ req: CommandRequest, path: String) throws -> CommandResult {
        let fd = try connect(path)
        defer { close(fd) }
        guard send(req, fd: fd) else { throw Failure.refused }
        var buffer = Data()
        guard let line = readLine(fd: fd, buffer: &buffer), let r = try? JSONDecoder().decode(CommandResult.self, from: line) else { throw Failure.refused }
        return r
    }
}

/// Sidedesk's commands, shared by the app and the command line.
public let deskUsage = """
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
    """
