import XCTest
@testable import DeskCore

/// The VPN keeper against pretend VPNs and a pretend console user (it never runs scutil here).
final class VPNKeeperTests: XCTestCase {
    var states: [String: VPNKeeper.Status] = [:]
    var console: uid_t = 501
    var started: [String] = []
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var keeper: VPNKeeper!
    let oh = "721C4041-F927-41C9-B3C1-5D4407DA6D8E", va = "C70C0E5D-2F4B-4E57-96BE-45BD628497BA"

    override func setUp() {
        states = [oh: .connected, va: .disconnected]
        keeper = VPNKeeper(vpnStates: { self.states }, consoleUID: { self.console },
                           startService: { self.started.append($0) }, now: { self.clock })
    }

    func tick(_ s: TimeInterval = 3) { clock.addTimeInterval(s); keeper.check() }

    func testPutsBackATunnelStoppedByAConsoleUserChange() {
        keeper.noteSignIn()
        tick()
        XCTAssertEqual(started, [], "nothing changed yet")
        console = 506; states[oh] = .disconnected
        tick()
        XCTAssertEqual(started, [oh])
        states[oh] = .connected
        XCTAssertFalse(keeper.check(), "the watch ends once it's back")
    }

    func testLeavesAloneADropWithoutAConsoleUserChange() {
        keeper.noteSignIn()
        states[oh] = .disconnected
        for _ in 0..<10 { tick() }
        XCTAssertEqual(started, [])
    }

    func testNeverStartsATunnelThatWasOffBeforeTheSignIn() {
        states[oh] = .disconnected
        keeper.noteSignIn()
        console = 506
        tick()
        XCTAssertEqual(started, [])
        XCTAssertFalse(keeper.check())
    }

    func testLeavesEverythingAloneWhenTheUserSwitchedTunnels() {
        keeper.noteSignIn()
        console = 506; states[oh] = .disconnected; states[va] = .connected
        for _ in 0..<5 { tick() }
        XCTAssertEqual(started, [])
    }

    func testTriesTwiceThenGivesUp() {
        keeper.noteSignIn()
        console = 506; states[oh] = .disconnected
        for _ in 0..<30 { tick() }
        XCTAssertEqual(started, [oh, oh])
    }

    func testWaitsWhileATunnelIsStillStopping() {
        keeper.noteSignIn()
        console = 506; states[oh] = .busy
        tick()
        XCTAssertEqual(started, [])
        states[oh] = .disconnected
        tick()
        XCTAssertEqual(started, [oh])
    }

    func testTheWatchEndsAfterTwoMinutes() {
        keeper.noteSignIn()
        clock.addTimeInterval(VPNKeeper.window + 1)
        console = 506; states[oh] = .disconnected
        XCTAssertFalse(keeper.check())
        XCTAssertEqual(started, [])
    }

    func testASecondSignInDuringAWatchKeepsTheFirstConsoleUser() {
        keeper.noteSignIn()
        console = 505; states[oh] = .disconnected
        keeper.noteSignIn()          // another desk signs in while the first one's flip already stopped the tunnel
        tick()
        XCTAssertEqual(started, [oh])
    }

    func testParsesScutilList() {
        let list = """
        Available network connection services in the current set (*=enabled):
        * (Connected)      721C4041-F927-41C9-B3C1-5D4407DA6D8E VPN (com.wireguard.macos) "OH-3245"   [VPN:com.wireguard.macos]
        * (Disconnected)   C70C0E5D-2F4B-4E57-96BE-45BD628497BA VPN (com.wireguard.macos) "VA (home)" [VPN:com.wireguard.macos]
        * (Connecting)     84C455B1-6EB2-4644-8BE2-1DE30C542617 VPN (com.wireguard.macos) "NY-3245"   [VPN:com.wireguard.macos]
        """
        XCTAssertEqual(VPNKeeper.parse(list), [oh: .connected, va: .disconnected,
                                               "84C455B1-6EB2-4644-8BE2-1DE30C542617": .busy])
    }
}
