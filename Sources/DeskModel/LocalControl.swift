import Foundation
import Darwin

/// Serves `CommandRequest`s, one JSON line each, to this user's own processes. Runs while Sidedesk is on.
@MainActor
public final class LocalControlServer {
    public let path: String
    private let desk: DeskModel
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    /// The socket file this server made (its inode), and the check that it's still there.
    private var boundInode: ino_t = 0
    private var watchdog: Timer?
    /// How often the socket file is checked.
    public var watchInterval: TimeInterval = 5

    final class Client {
        let fd: Int32
        /// The process on the other end (an MCP server holds its agent account for as long as it runs).
        let pid: Int32?
        var source: DispatchSourceRead?
        var buffer = Data()
        init(fd: Int32, pid: Int32?) { self.fd = fd; self.pid = pid }
    }

    public init(desk: DeskModel, path: String = LocalControlPath.socket()) {
        self.desk = desk
        self.path = path
    }

    public var isRunning: Bool { listenFD >= 0 }
    public var clientCount: Int { clients.count }

    @discardableResult public func start() -> Bool {
        guard listenFD < 0 else { return true }
        defer { startWatchdog() }
        return makeSocket()
    }

    /// Makes the socket. A socket another live process answers on is never taken over (that would cut off every
    /// client of the other process); a stale file left by a process that ended is replaced.
    private func makeSocket() -> Bool {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if LocalControlServerProbe.answers(path) { return false }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let old = umask(0o077)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard ok == 0, listen(fd, 8) == 0 else { close(fd); return false }
        chmod(path, 0o600)
        var st = stat()
        boundInode = stat(path, &st) == 0 ? st.st_ino : 0
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptClient() } }
        src.resume()
        acceptSource = src
        return true
    }

    /// Stops listening and ends every session.
    public func stop() {
        watchdog?.invalidate(); watchdog = nil
        stopListening()
        for c in clients.values { drop(c) }
        clients = [:]
        // Only our own file: never remove a socket another process made since.
        var st = stat()
        if stat(path, &st) == 0, st.st_ino == boundInode { unlink(path) }
    }

    private func stopListening() {
        acceptSource?.cancel(); acceptSource = nil
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
    }

    /// Every few seconds: if our socket file was removed or replaced (another copy of the app started, took it and
    /// ended), listen again on a new one, so clients reach this app again without restarting it.
    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: watchInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSocket() }
        }
    }

    /// Whether the socket file is the one this server listens on. Re-binds when it isn't and nobody else answers.
    @discardableResult public func checkSocket() -> Bool {
        var st = stat()
        if listenFD >= 0, stat(path, &st) == 0, st.st_ino == boundInode { return true }
        if LocalControlServerProbe.answers(path) { return false }   // another live server owns it now
        stopListening()
        return makeSocket()
    }

    private func acceptClient() {
        let fd = accept(listenFD, nil, nil)
        guard fd >= 0 else { return }
        // Only this user's own processes may talk to the app.
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        let c = Client(fd: fd, pid: getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0 && pid > 0 ? pid : nil)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self, weak c] in
            guard let c else { return }
            MainActor.assumeIsolated { self?.read(c) }
        }
        src.resume()
        c.source = src
        clients[fd] = c
    }

    private func read(_ c: Client) {
        var buf = [UInt8](repeating: 0, count: 16384)
        let n = Darwin.read(c.fd, &buf, buf.count)
        if n <= 0 {
            if n == 0 || (errno != EAGAIN && errno != EINTR) { drop(c); clients[c.fd] = nil }
            return
        }
        c.buffer.append(contentsOf: buf[0..<n])
        if c.buffer.count > 1_000_000 { drop(c); clients[c.fd] = nil; return }
        while let nl = c.buffer.firstIndex(of: 0x0A) {
            let line = c.buffer[c.buffer.startIndex..<nl]
            c.buffer.removeSubrange(c.buffer.startIndex...nl)
            handle(Data(line), c)
        }
    }

    private func handle(_ line: Data, _ c: Client) {
        guard let req = try? JSONDecoder().decode(CommandRequest.self, from: line) else {
            send(CommandResult.fail(.invalidArguments, "The request wasn't understood."), to: c)
            return
        }
        guard req.protocolVersion == controlProtocolVersion else {
            send(.fail(.protocolMismatch, "The command line and the app are different versions: update both (protocol \(req.protocolVersion) vs \(controlProtocolVersion))."), to: c)
            return
        }
        desk.handle(req.args, dry: req.dryRun, account: req.account, holder: c.pid) { [weak self, weak c] result in
            guard let self, let c, self.clients[c.fd] === c else { return }
            self.send(result, to: c)
        }
    }

    private func send(_ r: CommandResult, to c: Client) {
        guard let d = try? JSONEncoder().encode(r) else { return }
        write(d, to: c)
    }

    private func write(_ d: Data, to c: Client) {
        var out = d; out.append(0x0A)
        let ok = out.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(c.fd, raw.baseAddress! + off, raw.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && (errno == EAGAIN || errno == EINTR) { usleep(1000); continue }
                return false
            }
            return true
        }
        if !ok { drop(c); clients[c.fd] = nil }
    }

    private func drop(_ c: Client) {
        c.source?.cancel(); c.source = nil
        close(c.fd)
    }
}

