import XCTest
import CoreGraphics
@testable import DeskModel
@testable import DeskCore

/// Several agent accounts at once, one per agent session, against pretend accounts (nothing on the Mac).
@MainActor
final class MultiAccountTests: XCTestCase {
    var first: FakeAccountDesk!
    var made: [FakeAccountDesk] = []
    var known: Set<String> = [AgentAccount.defaultName]
    var alive: Set<Int32> = []
    var desk: DeskModel!
    var shots: URL!
    let main = AgentAccount.defaultName

    override func setUp() async throws {
        let defaults = UserDefaults(suiteName: "test-\(UUID())")!
        first = FakeAccountDesk()
        first.accounts = known
        made = []
        alive = [101, 202, 303, 404]
        shots = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID())")
        desk = DeskModel(system: FakeDeskSystem(), account: first, makeAccount: { [unowned self] in
            let f = FakeAccountDesk()
            f.accounts = self.known
            self.made.append(f)
            return f
        }, screens: FakeVirtualScreens(), defaults: defaults, shotsDirectory: shots)
        desk.isAlive = { [unowned self] in self.alive.contains($0) }
        XCTAssertEqual(run("mode", "account").code, .ok)
        XCTAssertEqual(run("on").code, .ok)
        XCTAssertTrue(desk.isReady)
    }

    override func tearDown() async throws { desk.shutdown(); try? FileManager.default.removeItem(at: shots) }

    func run(_ args: String..., account: String? = nil, holder: Int32? = nil, dry: Bool = false) -> CommandResult {
        var r: CommandResult?
        desk.handle(args, dry: dry, account: account, holder: holder) { r = $0 }
        return r ?? .fail(.unavailable, "no answer")
    }

    /// Sets up a second account; returns its connection.
    func addSecond(_ name: String = "second") -> FakeAccountDesk {
        let r = run("setup", name)
        XCTAssertEqual(r.code, .ok, r.text)
        XCTAssertEqual(r.json["extra"]?.bool, true)
        return made.last!
    }

    func testASecondAccountConnectsWithoutTouchingTheFirst() {
        let second = addSecond()
        XCTAssertEqual(desk.prefs.account, main, "the default account stays")
        XCTAssertEqual(desk.prefs.accounts, ["second"])
        XCTAssertEqual(first.log, ["start \(main)"], "the first account's connection is never stopped or restarted")
        XCTAssertEqual(second.log, ["setup second", "start second"])
        XCTAssertTrue(desk.isReady(account: "second"))
        XCTAssertEqual(run("accounts").json["accounts"]?.array?.count, 2)

        // Each account's commands go to its own connection.
        XCTAssertEqual(run("click", "10", "20", account: "second", holder: 101).code, .ok)
        XCTAssertEqual(run("click", "30", "40").code, .ok)
        XCTAssertEqual(second.log.last, "click 10,20 left")
        XCTAssertEqual(first.log.last, "click 30,40 left")
        XCTAssertEqual(run("status", account: "second").json["account"]?.string, "second")
        XCTAssertEqual(run("status").json["account"]?.string, main)
    }

    func testEachSessionIsGivenAnAccountOfItsOwn() {
        _ = addSecond()
        let a = run("claim", holder: 101)
        XCTAssertEqual(a.json["account"]?.string, "second", "extra accounts go first: requests naming no account use the default")
        let b = run("claim", holder: 202)
        XCTAssertEqual(b.json["account"]?.string, main)
        XCTAssertEqual(run("claim", holder: 101).json["account"]?.string, "second", "asking again keeps the same account")
        let c = run("claim", holder: 303)
        XCTAssertEqual(c.code, .unavailable)
        XCTAssertEqual(c.json["busy"]?.bool, true)
        XCTAssertTrue(c.text.contains("sidedesk setup"), c.text)

        // A session can't act in another one's account, but may look.
        XCTAssertEqual(run("click", "1", "1", account: "second", holder: 202).json["busy"]?.bool, true)
        XCTAssertEqual(run("type", "x", account: "second", holder: 202).code, .unavailable)
        XCTAssertEqual(run("screenshot", account: "second", holder: 202).code, .ok)
        XCTAssertEqual(run("click", "1", "1", account: "second", holder: 202, dry: true).code, .ok, "a dry run changes nothing")

        // A claim ends with its process.
        alive.remove(101)
        XCTAssertEqual(run("claim", holder: 303).json["account"]?.string, "second")
        XCTAssertEqual(run("release", holder: 303).json["released"]?.array, [.string("second")])
        XCTAssertNil(desk.holders["second"])
    }

    func testAnAccountInUseWithoutAClaimIsntHandedOut() {
        // An older client (no claims) works in the default account.
        XCTAssertEqual(run("click", "5", "5", holder: 909).code, .ok)
        let r = run("claim", holder: 101)
        XCTAssertEqual(r.json["busy"]?.bool, true, "the default account is in use by a session that doesn't hold it")
        desk.unclaimedHold = 0
        XCTAssertEqual(run("claim", holder: 101).json["account"]?.string, main)
        // Now held: requests naming no account are refused there too, so two agents never share a screen.
        XCTAssertEqual(run("click", "5", "5", holder: 909).json["busy"]?.bool, true)
        XCTAssertEqual(run("click", "5", "5", account: main, holder: 101).code, .ok)
    }

    func testNamingAnAccountHoldsItAfterTheAppRestarts() {
        _ = addSecond()
        // No claim (the app restarted), but the session's requests still name its account.
        XCTAssertEqual(run("key", "return", account: "second", holder: 101).code, .ok)
        XCTAssertEqual(desk.holders["second"], 101)
        XCTAssertEqual(run("claim", "second", holder: 202).json["busy"]?.bool, true)
        XCTAssertEqual(run("claim", "nobody", holder: 202).code, .notFound)
    }

    func testRemovingAnAccountStopsOnlyItsConnection() {
        let second = addSecond()
        XCTAssertEqual(run("claim", holder: 101).json["account"]?.string, "second")
        XCTAssertEqual(run("account", "remove", main).code, .invalidArguments, "the default account can't be removed")
        XCTAssertEqual(run("account", "remove", "second", dry: true).code, .ok)
        XCTAssertEqual(desk.prefs.accounts, ["second"])
        XCTAssertEqual(run("account", "remove", "second").code, .ok)
        XCTAssertEqual(second.log.last, "stop")
        XCTAssertEqual(first.log, ["start \(main)"])
        XCTAssertNil(desk.holders["second"])
        let gone = run("click", "1", "1", account: "second", holder: 101)
        XCTAssertEqual(gone.code, .notFound)
        XCTAssertEqual(gone.json["accountGone"]?.bool, true, "the MCP server then asks for another account")
    }

    func testMakingAnExtraAccountTheDefault() {
        let second = addSecond()
        XCTAssertEqual(run("account", "second").code, .ok)
        XCTAssertEqual(desk.prefs.account, "second")
        XCTAssertEqual(desk.prefs.accounts, [], "the old default isn't kept as an extra")
        XCTAssertEqual(first.log.last, "stop")
        XCTAssertEqual(second.log.filter { $0.hasPrefix("start") }.count, 1, "the new default keeps its connection")
        XCTAssertTrue(desk.isReady)
    }

    func testTurningOffAndOnStartsEveryAccount() {
        let second = addSecond()
        XCTAssertEqual(run("off").code, .ok)
        XCTAssertEqual(second.state, .off)
        XCTAssertEqual(first.state, .off)
        XCTAssertEqual(run("claim", holder: 101).code, .unavailable)
        XCTAssertEqual(run("on").code, .ok)
        XCTAssertTrue(desk.isReady(account: "second"))
        XCTAssertTrue(desk.isReady(account: main))
        desk.refreshAccountApps()
        XCTAssertEqual(second.log.last, "helper apps", "apps are listed for every account")
    }

    func testScreenModeHasNoAccountsToHold() {
        XCTAssertEqual(run("mode", "screen").code, .ok)
        let r = run("claim", holder: 101)
        XCTAssertEqual(r.code, .ok)
        XCTAssertNil(r.json["account"])
    }

    func testOldRequestsAndSettingsStillWork() throws {
        let req = try JSONDecoder().decode(CommandRequest.self, from: Data(#"{"args":["status"],"dryRun":false,"protocolVersion":1}"#.utf8))
        XCTAssertNil(req.account)
        let p = try JSONDecoder().decode(DeskPrefs.self, from: Data(#"{"enabled":true,"mode":"account","account":"agentdesk"}"#.utf8))
        XCTAssertEqual(p.accounts, [])
        XCTAssertEqual(p.allAccounts, ["agentdesk"])
    }
}
