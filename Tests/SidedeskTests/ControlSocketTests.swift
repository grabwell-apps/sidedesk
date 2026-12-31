import XCTest
import Darwin
@testable import DeskModel
@testable import DeskCore

/// The app's control socket: a second copy of the app must never cut the first one off, and the first one must
/// come back by itself if its socket file was taken away.
@MainActor
final class ControlSocketTests: XCTestCase {
    var path: String!
    var desk: DeskModel!

    override func setUp() async throws {
        // Socket paths are limited to about 100 bytes: keep it short.
        path = "/tmp/sdt-\(UUID().uuidString.prefix(8)).sock"
        desk = DeskModel(system: FakeDeskSystem(), screens: FakeVirtualScreens(), defaults: UserDefaults(suiteName: "test-\(UUID())")!)
    }

    override func tearDown() async throws { unlink(path); desk.shutdown() }

    /// Asks over the socket from another thread, while the main run loop serves it.
    func ask(_ args: [String]) -> CommandResult? {
        var result: CommandResult?
        let done = expectation(description: "answer")
        let p = path!
        DispatchQueue.global().async {
            result = try? LocalControlClient.request(CommandRequest(args), path: p)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return result
    }

    func testASecondServerNeverTakesALiveSocket() {
        let first = LocalControlServer(desk: desk, path: path)
        XCTAssertTrue(first.start())
        XCTAssertEqual(ask(["status"])?.code, .ok)
        let second = LocalControlServer(desk: desk, path: path)
        XCTAssertFalse(second.start(), "another live server answers there")
        XCTAssertEqual(ask(["status"])?.code, .ok, "the first server still answers")
        second.stop()
        XCTAssertEqual(ask(["status"])?.code, .ok, "stopping the second one doesn't remove the first one's socket")
        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testTheServerComesBackAfterItsSocketFileIsTaken() {
        let server = LocalControlServer(desk: desk, path: path)
        XCTAssertTrue(server.start())
        // What a second copy of the app left behind: its own socket file, then it ended (nobody listens).
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in let b = Array(path.utf8); raw.copyBytes(from: b); raw[b.count] = 0 }
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        close(fd)
        XCTAssertNil(ask(["status"]), "the stale file answers nobody")
        XCTAssertTrue(server.checkSocket(), "the check listens again on a new socket")
        XCTAssertEqual(ask(["status"])?.code, .ok)

        // A missing file is put back too.
        unlink(path)
        XCTAssertTrue(server.checkSocket())
        XCTAssertEqual(ask(["status"])?.code, .ok)
        server.stop()
    }
}
