import Foundation
import CryptoKit
import CommonCrypto
import CoreGraphics

// A small Screen Sharing (RFB) viewer for the Agent Desk's own-account mode. It signs in to this Mac's own Screen
// Sharing server as the agent account, which starts that account's session in the background (no user switch,
// nothing on the user's screen), then sends it pointer, key and scroll events and fetches pictures on demand.
// Protocol facts come from RFC 6143 and public notes on Apple's RFB 003.889 dialect.

// MARK: Big integers for the Diffie-Hellman sign-in

/// Unsigned big integer, little-endian 32-bit limbs. Only what the key exchange needs.
struct BigUInt: Equatable {
    var limbs: [UInt32]
    init(_ limbs: [UInt32]) { self.limbs = limbs; trim() }
    init(bytes: [UInt8]) {   // big-endian
        var l = [UInt32](repeating: 0, count: max(1, (bytes.count + 3) / 4))
        for (i, b) in bytes.reversed().enumerated() { l[i / 4] |= UInt32(b) << (8 * UInt32(i % 4)) }
        self.init(l)
    }
    mutating func trim() { while limbs.count > 1 && limbs.last == 0 { limbs.removeLast() }; if limbs.isEmpty { limbs = [0] } }
    /// Big-endian, left-padded to `n` bytes.
    func bytes(_ n: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: n)
        for i in 0..<n { let w = i / 4; if w < limbs.count { out[n - 1 - i] = UInt8((limbs[w] >> (8 * UInt32(i % 4))) & 0xFF) } }
        return out
    }
    var bitCount: Int { var b = (limbs.count - 1) * 32; var top = limbs.last!; while top > 0 { b += 1; top >>= 1 }; return b }
    func bit(_ i: Int) -> Bool { let w = i / 32; return w < limbs.count && (limbs[w] >> UInt32(i % 32)) & 1 == 1 }

    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        for i in stride(from: max(a.count, b.count) - 1, through: 0, by: -1) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }
    static func multiply(_ a: BigUInt, _ b: BigUInt) -> [UInt32] {
        var r = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count + 1)
        for i in 0..<a.limbs.count where a.limbs[i] != 0 {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let t = ai * UInt64(b.limbs[j]) + UInt64(r[i + j]) + carry
                r[i + j] = UInt32(truncatingIfNeeded: t); carry = t >> 32
            }
            var k = i + b.limbs.count
            while carry > 0 { let t = UInt64(r[k]) + carry; r[k] = UInt32(truncatingIfNeeded: t); carry = t >> 32; k += 1 }
        }
        return r
    }
    /// x mod m, by shift and subtract.
    static func remainder(_ x: [UInt32], _ m: BigUInt) -> BigUInt {
        let mb = m.limbs
        var r = [UInt32](repeating: 0, count: mb.count + 1)
        for i in stride(from: x.count * 32 - 1, through: 0, by: -1) {
            var carry: UInt32 = (x[i / 32] >> UInt32(i % 32)) & 1
            for k in 0..<r.count { let next = r[k] >> 31; r[k] = (r[k] << 1) | carry; carry = next }
            if compare(r, mb) >= 0 {
                var borrow: Int64 = 0
                for k in 0..<r.count {
                    var t = Int64(r[k]) - Int64(k < mb.count ? mb[k] : 0) - borrow
                    if t < 0 { t += 1 << 32; borrow = 1 } else { borrow = 0 }
                    r[k] = UInt32(t)
                }
            }
        }
        return BigUInt(r)
    }
    static func power(_ base: BigUInt, _ exponent: BigUInt, modulus m: BigUInt) -> BigUInt {
        var result = BigUInt([1])
        let b = remainder(base.limbs, m)
        for i in stride(from: exponent.bitCount - 1, through: 0, by: -1) {
            result = remainder(multiply(result, result), m)
            if exponent.bit(i) { result = remainder(multiply(result, b), m) }
        }
        return result
    }
}

/// Apple's sign-in (security type 30): Diffie-Hellman, then the user name and password encrypted with a key made
/// from the shared secret. Returns the bytes to send: the 128-byte credentials block, then our public key.
func appleSignInReply(generator: Int, prime: [UInt8], serverKey: [UInt8], user: String, password: String,
                      random: (Int) -> [UInt8] = secureRandom) -> [UInt8] {
    let n = prime.count
    let p = BigUInt(bytes: prime)
    let priv = BigUInt(bytes: random(32))
    let ours = BigUInt.power(BigUInt([UInt32(generator)]), priv, modulus: p)
    let secret = BigUInt.power(BigUInt(bytes: serverKey), priv, modulus: p)
    let key = Array(Insecure.MD5.hash(data: Data(secret.bytes(n))))
    var creds = random(128)
    let u = Array(user.utf8.prefix(63)), pw = Array(password.utf8.prefix(63))
    creds.replaceSubrange(0..<u.count, with: u); creds[u.count] = 0
    creds.replaceSubrange(64..<64 + pw.count, with: pw); creds[64 + pw.count] = 0
    var cipher = [UInt8](repeating: 0, count: 128)
    var moved = 0
    _ = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, 16, nil, creds, 128, &cipher, 128, &moved)
    return cipher + ours.bytes(n)
}

func secureRandom(_ n: Int) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: n)
    _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
    return b
}

// MARK: Messages we send (pure functions, so tests can check the bytes)

enum RFBMessage {
    static func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    static func be32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

    /// SetPixelFormat: 32 bits per pixel, little-endian, true colour with red at bit 16 (memory reads B, G, R, x).
    static let setPixelFormat: [UInt8] = [0, 0, 0, 0, 32, 24, 0, 1] + be16(255) + be16(255) + be16(255) + [16, 8, 0, 0, 0, 0]
    /// Raw pixels, desktop size changes, and Apple's display layout report.
    static let encodings: [Int] = [0, -223, 1105]
    static func setEncodings(_ list: [Int] = encodings) -> [UInt8] { [2, 0] + be16(list.count) + list.flatMap { be32($0) } }
    static func updateRequest(incremental: Bool, x: Int = 0, y: Int = 0, width: Int, height: Int) -> [UInt8] {
        [3, incremental ? 1 : 0] + be16(x) + be16(y) + be16(width) + be16(height)
    }
    /// Apple's SetMode: 1 = control.
    static let controlMode: [UInt8] = [0x0A, 0, 0, 1]
    static func key(_ keysym: UInt32, down: Bool) -> [UInt8] { [4, down ? 1 : 0, 0, 0] + be32(Int(keysym)) }
    /// Buttons on Apple's server: 1 = left, 2 = right, 4 = middle.
    static func pointer(x: Int, y: Int, buttons: UInt8) -> [UInt8] { [5, buttons] + be16(x) + be16(y) }
    /// Apple's scroll-wheel event (0x17, kind 11). `points` > 0 scrolls up (content moves down).
    static func wheel(x: Int, y: Int, points: Int) -> [UInt8] {
        let lines = points / 10
        var m: [UInt8] = [0x17, 0] + be16(54) + be16(1) + be16(11)
        m += be16(0) + be16(lines & 0xFFFF) + be16(0)                       // line deltas (horizontal, vertical, other)
        m += be32(0) + be32((lines << 16) & 0xFFFF_FFFF) + be32(0)           // the same in 16.16 fixed point
        m += be32(0) + be32(points & 0xFFFF_FFFF) + be32(0)                  // point deltas
        m += be32(0) + be32(0) + be32(0) + be32(2)                           // phase, momentum, count, continuous
        m += be16(x) + be16(y)
        return m
    }
}

// MARK: Keys

/// X11 keysyms as Apple's server maps them (Super = ⌘, Meta = ⌥).
public enum RFBKeys {
    public static let command: UInt32 = 0xFFEB, option: UInt32 = 0xFFE7, control: UInt32 = 0xFFE3, shift: UInt32 = 0xFFE1
    public static let returnKey: UInt32 = 0xFF0D, tab: UInt32 = 0xFF09
    static let named: [String: UInt32] = [
        "return": 0xFF0D, "enter": 0xFF0D, "tab": 0xFF09, "space": 0x20, "delete": 0xFF08, "backspace": 0xFF08,
        "escape": 0xFF1B, "esc": 0xFF1B, "forwarddelete": 0xFFFF, "home": 0xFF50, "end": 0xFF57,
        "pageup": 0xFF55, "pagedown": 0xFF56, "left": 0xFF51, "up": 0xFF52, "right": 0xFF53, "down": 0xFF54,
        "f1": 0xFFBE, "f2": 0xFFBF, "f3": 0xFFC0, "f4": 0xFFC1, "f5": 0xFFC2, "f6": 0xFFC3, "f7": 0xFFC4, "f8": 0xFFC5,
        "f9": 0xFFC6, "f10": 0xFFC7, "f11": 0xFFC8, "f12": 0xFFC9,
    ]
    /// The keysym that types this character.
    public static func keysym(for c: Unicode.Scalar) -> UInt32 {
        switch c {
        case "\n", "\r": return returnKey
        case "\t": return tab
        default: return c.value < 0x100 ? c.value : 0x0100_0000 | c.value
        }
    }
    /// Parses "cmd+shift+z", "return", "ctrl+left" into modifiers to hold and the key to press.
    public static func parse(_ s: String) -> (modifiers: [UInt32], key: UInt32)? {
        var mods: [UInt32] = []
        var key: String?
        for part in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command", "⌘": mods.append(command)
            case "shift", "⇧": mods.append(shift)
            case "opt", "option", "alt", "⌥": mods.append(option)
            case "ctrl", "control", "⌃": mods.append(control)
            default: guard key == nil, !part.isEmpty else { return nil }; key = part
            }
        }
        guard let key else { return nil }
        if let k = named[key] { return (mods, k) }
        guard key.unicodeScalars.count == 1, var c = key.unicodeScalars.first else { return nil }
        // Apple's server takes Shift from the keysym's case: shift+a must be sent as "A".
        if mods.contains(shift), c.properties.isLowercase, let up = String(c).uppercased().unicodeScalars.first { c = up }
        return (mods, keysym(for: c))
    }
}

// MARK: The viewer

public enum RFBError: Error, Equatable {
    case cannotConnect          // Screen Sharing is off
    case notAppleServer
    case signInFailed
    case closed
    case protocolError(String)

    public var message: String {
        switch self {
        case .cannotConnect: return "Screen Sharing isn't on (System Settings › General › Sharing › Screen Sharing)."
        case .notAppleServer: return "This Mac's Screen Sharing server didn't offer Apple sign-in."
        case .signInFailed: return "The agent account's password was refused, or it isn't allowed to use Screen Sharing."
        case .closed: return "The Screen Sharing connection closed."
        case .protocolError(let s): return "Unexpected reply from Screen Sharing: \(s)"
        }
    }
}

/// One connection to this Mac's Screen Sharing server as a given user. Blocking calls; use it off the main thread.
public final class RFBClient: @unchecked Sendable {
    public struct Size: Equatable, Sendable { public var width: Int; public var height: Int }

    private var fd: Int32 = -1
    private let writeLock = NSLock()
    private let state = NSCondition()
    private var framebuffer: [UInt8] = []
    private var pixels = Size(width: 0, height: 0)
    private var points = Size(width: 0, height: 0)
    private var updates = 0
    private var closed = false
    private var reader: Thread?
    /// Keys sent in the first moments after connecting are dropped by the server.
    private var inputReadyAt = Date.distantFuture
    public var onClose: (() -> Void)?

    public init() {}

    public var isOpen: Bool { state.lock(); defer { state.unlock() }; return fd >= 0 && !closed }
    /// Framebuffer size in pixels, and the session's screen in points.
    public var pixelSize: Size { state.lock(); defer { state.unlock() }; return pixels }
    public var pointSize: Size {
        state.lock(); defer { state.unlock() }
        if points.width > 0 { return points }
        return pixels.width > 2000 ? Size(width: pixels.width / 2, height: pixels.height / 2) : pixels
    }

    public func connect(user: String, password: String, port: UInt16 = 5900) throws {
        close()
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { throw RFBError.cannotConnect }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian; addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
        guard ok else { Darwin.close(s); throw RFBError.cannotConnect }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 20, tv_usec: 0)   // sign-in can wait for the session to start
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        state.lock(); fd = s; closed = false; updates = 0; points = Size(width: 0, height: 0); state.unlock()
        do { try handshake(s, user: user, password: password) } catch {
            state.lock(); fd = -1; closed = true; state.unlock()
            Darwin.close(s)
            throw error
        }
        var forever = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &forever, socklen_t(MemoryLayout<timeval>.size))
        inputReadyAt = Date().addingTimeInterval(1.5)
        let t = Thread { [weak self] in self?.readLoop(s) }
        t.name = "Sidedesk screen sharing"
        reader = t
        t.start()
        try send(RFBMessage.updateRequest(incremental: false, width: pixels.width, height: pixels.height))
    }

    /// Ends the connection (the reader thread closes the socket).
    public func close() {
        state.lock()
        let s = fd
        closed = true; fd = -1
        state.broadcast()
        state.unlock()
        if s >= 0 { shutdown(s, SHUT_RDWR) }
    }

    private func handshake(_ s: Int32, user: String, password: String) throws {
        let read = { (n: Int) throws -> [UInt8] in try self.read(s, n) }
        let banner = try read(12)
        guard String(bytes: banner, encoding: .ascii)?.hasPrefix("RFB 003.") == true else { throw RFBError.protocolError("banner") }
        try send(Array("RFB 003.889\n".utf8))
        let count = Int(try read(1)[0])
        guard count > 0 else { throw RFBError.notAppleServer }
        guard try read(count).contains(30) else { throw RFBError.notAppleServer }
        try send([30])
        let h = try read(4)
        let generator = Int(h[0]) << 8 | Int(h[1]), keyLength = Int(h[2]) << 8 | Int(h[3])
        guard (64...1024).contains(keyLength) else { throw RFBError.protocolError("key length \(keyLength)") }
        let prime = try read(keyLength), serverKey = try read(keyLength)
        try send(appleSignInReply(generator: generator, prime: prime, serverKey: serverKey, user: user, password: password))
        guard try u32(read(4), 0) == 0 else { throw RFBError.signInFailed }
        // Shared, and ask for Apple's longer ServerInit. Not asking for session selection makes the server
        // sign the user in to a session of their own (a virtual one when someone else is on the screen).
        try send([0x81])
        let si = try read(24)
        let w = Int(si[0]) << 8 | Int(si[1]), hgt = Int(si[2]) << 8 | Int(si[3])
        let nameLength = u32(si, 20)
        guard nameLength < 65536 else { throw RFBError.protocolError("name length") }
        _ = try read(nameLength)
        state.lock(); pixels = Size(width: w, height: hgt); framebuffer = [UInt8](repeating: 0, count: w * hgt * 4); state.unlock()
        try send(RFBMessage.setPixelFormat)
        try send(RFBMessage.setEncodings())
        try send(RFBMessage.controlMode)
    }

    // MARK: Input

    private func waitUntilInputReady() {
        let wait = inputReadyAt.timeIntervalSinceNow
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
    public func pointer(x: Int, y: Int, buttons: UInt8) throws {
        waitUntilInputReady()
        try send(RFBMessage.pointer(x: x, y: y, buttons: buttons))
    }
    public func key(_ keysym: UInt32, down: Bool) throws {
        waitUntilInputReady()
        try send(RFBMessage.key(keysym, down: down))
    }
    public func wheel(x: Int, y: Int, points: Int) throws {
        waitUntilInputReady()
        try send(RFBMessage.wheel(x: x, y: y, points: points))
    }

    // MARK: Pictures

    /// Asks for the whole screen and waits for it. Returns a copy of the pixels (B, G, R, x per pixel).
    public func capture(timeout: TimeInterval = 5) throws -> (pixels: [UInt8], size: Size) {
        state.lock()
        let before = updates, size = pixels
        state.unlock()
        try send(RFBMessage.updateRequest(incremental: false, width: size.width, height: size.height))
        let deadline = Date().addingTimeInterval(timeout)
        state.lock(); defer { state.unlock() }
        while updates == before && !closed {
            if !state.wait(until: deadline) { throw RFBError.protocolError("no picture within \(Int(timeout)) s") }
        }
        if closed { throw RFBError.closed }
        return (framebuffer, pixels)
    }

    /// Whether the server still answers: asks for one pixel and waits for it.
    public func ping(timeout: TimeInterval = 5) -> Bool {
        state.lock(); let before = updates; state.unlock()
        do { try send(RFBMessage.updateRequest(incremental: false, width: 1, height: 1)) } catch { return false }
        let deadline = Date().addingTimeInterval(timeout)
        state.lock(); defer { state.unlock() }
        while updates == before && !closed {
            if !state.wait(until: deadline) { return false }
        }
        return !closed
    }

    // MARK: Reading

    private func readLoop(_ s: Int32) {
        do {
            while true { try readMessage(s) }
        } catch {
            state.lock()
            let current = fd == s
            if current { closed = true; fd = -1 }
            state.broadcast()
            state.unlock()
            Darwin.close(s)
            if current { onClose?() }
        }
    }

    private func readMessage(_ s: Int32) throws {
        let read = { (n: Int) throws -> [UInt8] in try self.read(s, n) }
        let type = try read(1)[0]
        switch type {
        case 0:
            let h = try read(3)
            let rects = Int(h[1]) << 8 | Int(h[2])
            for _ in 0..<rects { try readRect(s) }
            state.lock(); updates += 1; state.broadcast(); state.unlock()
        case 1:   // colour map (unused with true colour)
            let h = try read(5); _ = try read((Int(h[3]) << 8 | Int(h[4])) * 6)
        case 2:   // bell
            break
        case 3:   // clipboard text
            let h = try read(7); _ = try read(u32(h, 3))
        default:
            throw RFBError.protocolError("server message \(type)")
        }
    }

    private func readRect(_ s: Int32) throws {
        let read = { (n: Int) throws -> [UInt8] in try self.read(s, n) }
        let r = try read(12)
        let x = Int(r[0]) << 8 | Int(r[1]), y = Int(r[2]) << 8 | Int(r[3])
        let w = Int(r[4]) << 8 | Int(r[5]), h = Int(r[6]) << 8 | Int(r[7])
        let encoding = Int32(bitPattern: UInt32(u32(r, 8)))
        switch encoding {
        case 0:
            let data = try read(w * h * 4)
            state.lock()
            let W = pixels.width, H = pixels.height
            if x < W {
                let len = min(w, W - x) * 4
                for row in 0..<h where y + row < H {
                    let dst = ((y + row) * W + x) * 4, src = row * w * 4
                    framebuffer.replaceSubrange(dst..<dst + len, with: data[src..<src + len])
                }
            }
            state.unlock()
        case -223:
            state.lock(); pixels = Size(width: w, height: h); framebuffer = [UInt8](repeating: 0, count: w * h * 4); state.unlock()
        case 1105:
            let lb = try read(2)
            let length = Int(lb[0]) << 8 | Int(lb[1])
            let body = try read(length)
            if body.count >= 10 {
                let pw = Int(body[2]) << 8 | Int(body[3]), ph = Int(body[4]) << 8 | Int(body[5])
                if pw > 0 && ph > 0 { state.lock(); points = Size(width: pw, height: ph); state.unlock() }
            }
        default:
            throw RFBError.protocolError("encoding \(encoding)")
        }
    }

    // MARK: Socket

    private func send(_ bytes: [UInt8]) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        state.lock(); let s = fd, isClosed = closed; state.unlock()
        guard s >= 0, !isClosed else { throw RFBError.closed }
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { write(s, $0.baseAddress! + off, bytes.count - off) }
            if n <= 0 { throw RFBError.closed }
            off += n
        }
    }

    private func read(_ s: Int32, _ n: Int) throws -> [UInt8] {
        guard n > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBytes { Darwin.read(s, $0.baseAddress! + got, n - got) }
            if r < 0 && errno == EINTR { continue }
            if r <= 0 { throw RFBError.closed }
            got += r
        }
        return buf
    }

    private func u32(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }
}
