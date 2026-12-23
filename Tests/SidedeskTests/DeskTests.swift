import XCTest
import CoreGraphics
@testable import DeskModel
import DeskCore

@MainActor
final class DeskTests: XCTestCase {
    var fake: FakeDeskSystem!
    var desk: DeskModel!
    var shots: URL!
    let area = CGRect(x: 1512, y: 0, width: 1440, height: 900)

    override func setUp() async throws {
        let defaults = UserDefaults(suiteName: "test-\(UUID())")!
        fake = FakeDeskSystem()
        shots = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID())")
        desk = DeskModel(system: fake, screens: FakeVirtualScreens(), defaults: defaults, shotsDirectory: shots)
        desk.prefs.mode = .screen   // these tests are about screen mode (Sidedesk starts in account mode)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: shots) }

    func run(_ args: String..., dry: Bool = false) -> CommandResult {
        var r: CommandResult?
        desk.handle(args, dry: dry) { r = $0 }
        return r ?? .fail(.unavailable, "no answer")
    }

    func turnOn() {
        XCTAssertEqual(run("on").code, .ok)
        fake.displayBounds[desk.displayID!] = area
        desk.tick()
    }

    func testOffUntilTurnedOn() {
        XCTAssertEqual(run("open", "TextEdit").code, .unavailable)
        XCTAssertNil(desk.displayID)
        XCTAssertEqual(run("on", dry: true).code, .ok)
        XCTAssertFalse(desk.prefs.enabled, "a dry run changes nothing")
        turnOn()
        XCTAssertTrue(desk.isReady)
        XCTAssertTrue(fake.log.contains("corner \(desk.displayID!)"), "placed at a corner once it appears")
        XCTAssertEqual(run("off").code, .ok)
        XCTAssertNil(desk.displayID)
    }

    func testOpenMovesWindowsOntoTheDeskAndRefusesTheUsersApps() {
        turnOn()
        let r = run("open", "TextEdit", "/tmp/a.txt")
        XCTAssertEqual(r.code, .ok, r.text)
        XCTAssertEqual(desk.apps.map(\.name), ["TextEdit"])
        let pid = desk.apps[0].pid
        XCTAssertTrue(fake.windows(pid: pid).allSatisfy { area.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) })
        XCTAssertEqual(r.json["windows"]?.array?.first?["frame"]?["x"]?.number, 40, "frames are given in desk coordinates")
        XCTAssertEqual(run("open", "Nonexistent").code, .notFound)

        fake.apps[42] = "Chrome"
        fake.windowList[42] = [DeskWindow(pid: 42, title: "Mail", frame: CGRect(x: 0, y: 0, width: 800, height: 600))]
        XCTAssertEqual(run("open", "Chrome").code, .unavailable, "the user's own app isn't taken")
        XCTAssertEqual(fake.windowList[42]?.first?.frame.origin, .zero)
        XCTAssertEqual(run("open", "Chrome", "--take").code, .ok)
        XCTAssertTrue(desk.apps.contains { $0.pid == 42 })

        // Windows that wander off are brought back.
        fake.windowList[pid]![0].frame.origin = CGPoint(x: 10, y: 10)
        desk.tick()
        XCTAssertTrue(area.contains(fake.windowList[pid]![0].frame.origin))

        // Quit apps are forgotten.
        fake.apps[pid] = nil
        desk.tick()
        XCTAssertFalse(desk.apps.contains { $0.pid == pid })
    }

    func testElementsAndClicksOnlyOnTheDesk() {
        turnOn()
        XCTAssertEqual(run("open", "Safari").code, .ok)
        let pid = desk.apps[0].pid
        fake.apps[77] = "Notes"
        fake.windowList[77] = [DeskWindow(pid: 77, title: "Private", frame: CGRect(x: 1600, y: 500, width: 300, height: 200))]
        fake.elementList = [
            DeskElement(id: 1, pid: pid, role: "button", label: "Say hello", frame: CGRect(x: 1600, y: 100, width: 80, height: 24)),
            DeskElement(id: 2, pid: pid, role: "field", label: "Name", frame: CGRect(x: 1700, y: 100, width: 120, height: 24)),
            DeskElement(id: 3, pid: 77, role: "text", label: "secret", frame: CGRect(x: 1600, y: 520, width: 80, height: 20)),
            DeskElement(id: 4, pid: pid, role: "button", label: "Off desk", frame: CGRect(x: 100, y: 100, width: 80, height: 24)),
        ]
        let list = run("elements")
        XCTAssertEqual(list.json["count"]?.number, 2, list.text)
        XCTAssertFalse(list.text.contains("secret"))
        XCTAssertEqual(list.json["elements"]?.array?.first?["x"]?.number, 128, "centre in desk coordinates")

        let c = run("click", "128", "112")
        XCTAssertEqual(c.code, .ok, c.text)
        XCTAssertEqual(c.json["result"]?.string, "pressed")
        XCTAssertEqual(run("click", "e2").json["result"]?.string, "caret")
        XCTAssertEqual(run("click", "5000", "10").code, .invalidArguments, "outside the desk")
        XCTAssertEqual(run("click", "200", "600").code, .unavailable, "a window of an app that isn't on the desk")
        XCTAssertEqual(run("press", "e3").code, .notFound, "elements of other apps can't be pressed")
        XCTAssertEqual(run("press", "e4").code, .notFound, "nor elements off the desk")
        XCTAssertEqual(run("press", "e1").code, .ok)
        XCTAssertEqual(run("set", "e2", "Agent", "Smith").code, .ok)
        XCTAssertEqual(fake.elementList[1].value, "Agent Smith")
        let before = fake.log.count
        XCTAssertEqual(run("click", "128", "112", dry: true).code, .ok)
        XCTAssertEqual(fake.log.count, before, "a dry run clicks nothing")
    }

    func testKeysOnlyWhenTheFocusedWindowIsOnTheDesk() {
        turnOn()
        XCTAssertEqual(run("type", "hi").code, .unavailable, "no app yet")
        XCTAssertEqual(run("open", "TextEdit").code, .ok)
        let pid = desk.apps[0].pid
        XCTAssertEqual(run("type", "hello\nworld").code, .ok)
        XCTAssertTrue(fake.log.contains("type \(pid) hello\nworld"))
        XCTAssertEqual(run("key", "cmd+s").code, .ok)
        XCTAssertTrue(fake.log.contains("key \(pid) 1 \(DeskKey.command)"))
        XCTAssertEqual(run("key", "hyper+q").code, .invalidArguments)
        fake.focused[pid] = CGRect(x: 0, y: 0, width: 500, height: 400)
        XCTAssertEqual(run("type", "x").code, .unavailable, "its active window is on the user's screen")
        fake.focused[pid] = CGRect(x: 1600, y: 50, width: 500, height: 400)
        XCTAssertEqual(run("menu", "File > Save").code, .ok)
        XCTAssertEqual(run("menu", "File").code, .invalidArguments)
        XCTAssertEqual(run("close", "TextEdit").code, .ok)
        XCTAssertTrue(desk.apps.isEmpty)
    }

    func testScreenshotsAreSavedAndPruned() throws {
        turnOn()
        let r = run("screenshot")
        XCTAssertEqual(r.code, .ok, r.text)
        let path = try XCTUnwrap(r.json["path"]?.string)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(r.json["width"]?.number, 1440)
        for _ in 0..<25 { _ = run("screenshot") }
        let kept = try FileManager.default.contentsOfDirectory(atPath: shots.path).filter { $0.hasPrefix("desk-") }
        XCTAssertLessThanOrEqual(kept.count, 21)
        fake.screenRecordingGranted = false
        let denied = run("screenshot")
        XCTAssertEqual(denied.code, .unavailable)
        XCTAssertEqual(denied.json["needs"]?.string, "screenRecording", "the command line can then capture with its own permission")
        XCTAssertEqual(denied.json["display"]?.number, Double(desk.displayID!))
    }

    func testKeyParsing() {
        XCTAssertEqual(DeskKey(parsing: "return"), DeskKey(keyCode: 36))
        XCTAssertEqual(DeskKey(parsing: "Cmd+Shift+Z"), DeskKey(keyCode: 6, flags: DeskKey.command | DeskKey.shift))
        XCTAssertEqual(DeskKey(parsing: "ctrl+option+left"), DeskKey(keyCode: 123, flags: DeskKey.control | DeskKey.option))
        XCTAssertNil(DeskKey(parsing: "cmd"))
        XCTAssertNil(DeskKey(parsing: "a+b"))
    }
}
