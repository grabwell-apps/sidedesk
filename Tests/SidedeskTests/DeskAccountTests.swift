import XCTest
import CoreGraphics
@testable import DeskModel
@testable import DeskCore

/// Sidedesk in an account of its own, against a pretend account (no Screen Sharing, nothing on the Mac).
@MainActor
final class DeskAccountTests: XCTestCase {
    var fake: FakeAccountDesk!
    var screen: FakeDeskSystem!
    var desk: DeskModel!
    var shots: URL!

    override func setUp() async throws {
        let defaults = UserDefaults(suiteName: "test-\(UUID())")!
        fake = FakeAccountDesk()
        screen = FakeDeskSystem()
        shots = FileManager.default.temporaryDirectory.appendingPathComponent("desk-\(UUID())")
        desk = DeskModel(system: screen, account: fake, screens: FakeVirtualScreens(), defaults: defaults, shotsDirectory: shots)
    }

    override func tearDown() async throws { desk.shutdown(); try? FileManager.default.removeItem(at: shots) }

    func run(_ args: String..., dry: Bool = false) -> CommandResult {
        var r: CommandResult?
        desk.handle(args, dry: dry) { r = $0 }
        return r ?? .fail(.unavailable, "no answer")
    }

    /// For commands that answer a moment later (bringing an app to the front first).
    func runWaiting(_ args: String...) -> CommandResult {
        var r: CommandResult?
        desk.handle(args, dry: false) { r = $0 }
        let end = Date().addingTimeInterval(2)
        while r == nil && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return r ?? .fail(.unavailable, "no answer")
    }

    func testAccountModeNeedsSetupThenConnectsWithoutAScreen() {
        XCTAssertEqual(run("mode", "account").code, .ok)
        XCTAssertEqual(run("on").code, .ok)
        XCTAssertNil(desk.displayID, "no virtual screen in account mode")
        XCTAssertEqual(fake.state, .notSetUp)
        let r = run("screenshot")
        XCTAssertEqual(r.code, .unavailable)
        XCTAssertTrue(r.text.contains("Set up"), r.text)

        XCTAssertEqual(run("setup", dry: true).code, .ok)
        XCTAssertFalse(fake.log.contains { $0.hasPrefix("setup") }, "a dry run creates nothing")
        XCTAssertEqual(run("setup").code, .ok)
        XCTAssertEqual(fake.state, .ready)
        XCTAssertTrue(desk.isReady)
        XCTAssertEqual(desk.bounds.size, CGSize(width: 1512, height: 982))
        let s = run("status")
        XCTAssertEqual(s.json["mode"]?.string, "account")
        XCTAssertEqual(s.json["account"]?.string, AgentAccount.defaultName)

        XCTAssertEqual(run("off").code, .ok)
        XCTAssertEqual(fake.state, .off)
    }

    func ready() {
        fake.accounts = [AgentAccount.defaultName]
        XCTAssertEqual(run("mode", "account").code, .ok)
        XCTAssertEqual(run("on").code, .ok)
        XCTAssertTrue(desk.isReady)
    }

    func testPointerKeyboardAndScrollGoToTheAgentsScreen() {
        ready()
        XCTAssertEqual(run("click", "100", "200").code, .ok)
        XCTAssertEqual(run("click", "100", "200", "double").code, .ok)
        XCTAssertEqual(run("click", "2000", "200").code, .invalidArguments, "outside the agent's screen")
        XCTAssertEqual(run("click", "e12").code, .invalidArguments, "no element ids in account mode")
        XCTAssertEqual(run("drag", "10", "10", "300", "40").code, .ok)
        XCTAssertEqual(run("move", "5", "6").code, .ok)
        XCTAssertEqual(run("type", "hello", "world").code, .ok)
        XCTAssertEqual(run("key", "cmd+s").code, .ok)
        XCTAssertEqual(run("key", "cmd+nonsense").code, .invalidArguments)
        XCTAssertEqual(run("scroll", "400", "300", "5").code, .ok)
        XCTAssertEqual(run("click", "1", "1", dry: true).code, .ok)
        XCTAssertEqual(fake.log.filter { !$0.hasPrefix("start") && $0 != "stop" }, [
            "click 100,200 left", "click 100,200 double", "drag 10,10 300,40", "move 5,6", "type hello world", "key cmd+s", "scroll 400,300 5",
        ])
        XCTAssertEqual(run("elements").code, .unavailable, "explains that account mode works from screenshots")
        XCTAssertEqual(run("menu", "File > Save").code, .unavailable)
    }

    func testAppsOpenAndQuitThroughTheHelper() {
        ready()
        XCTAssertEqual(run("open", "Safari", "https://example.com").code, .ok)
        XCTAssertTrue(fake.log.contains("helper open app=Safari document=https://example.com"))
        XCTAssertEqual(run("open", "Nonexistent").code, .notFound)
        XCTAssertEqual(runWaiting("type", "hi", "--app", "Safari").code, .ok)
        XCTAssertTrue(fake.log.contains("helper activate app=Safari"), "a named app is brought to the front before typing")
        desk.refreshAccountApps()
        XCTAssertEqual(desk.accountApps.map(\.name), ["Safari"])
        XCTAssertEqual(run("close", "Safari").code, .ok)
        XCTAssertEqual(run("close", "Safari").code, .notFound)
        XCTAssertEqual(run("clipboard", "set", "some", "text").code, .ok)
        XCTAssertEqual(run("clipboard").text, "some text")
    }

    func testScreenshotIsSavedInPoints() {
        ready()
        let r = run("screenshot")
        XCTAssertEqual(r.code, .ok, r.text)
        XCTAssertEqual(r.json["width"]?.number, 1512)
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.json["path"]?.string ?? ""))
    }

    func testOldSettingsStillLoad() throws {
        let old = #"{"enabled":true,"width":1440,"height":900,"hiDPI":false,"cornerPlacement":true}"#
        let p = try JSONDecoder().decode(DeskPrefs.self, from: Data(old.utf8))
        XCTAssertEqual(p.mode, .account, "a field missing from saved settings gets its default")
        XCTAssertEqual(p.account, AgentAccount.defaultName)
    }
}

/// The bytes sent to Apple's Screen Sharing server.
final class RFBMessageTests: XCTestCase {
    func testKeysFollowApplesMapping() {
        XCTAssertEqual(RFBKeys.parse("cmd+k")?.modifiers, [0xFFEB], "Super is ⌘ on Apple's server")
        XCTAssertEqual(RFBKeys.parse("option+left")?.modifiers, [0xFFE7], "Meta is ⌥")
        XCTAssertEqual(RFBKeys.parse("return")?.key, 0xFF0D)
        XCTAssertEqual(RFBKeys.parse("shift+a")?.key, UInt32(UInt8(ascii: "A")), "Shift comes from the keysym's case")
        XCTAssertEqual(RFBKeys.parse("cmd+shift+z")?.key, UInt32(UInt8(ascii: "Z")))
        XCTAssertNil(RFBKeys.parse("cmd+"))
        XCTAssertNil(RFBKeys.parse("cmd+nonsense"))
        XCTAssertEqual(RFBKeys.keysym(for: "é"), 0xE9)
        XCTAssertEqual(RFBKeys.keysym(for: "ب"), 0x0100_0628, "beyond Latin-1, Unicode keysyms")
        XCTAssertEqual(RFBKeys.keysym(for: "\n"), 0xFF0D)
    }

    func testPointerKeyAndWheelMessages() {
        XCTAssertEqual(RFBMessage.pointer(x: 600, y: 400, buttons: 1), [5, 1, 0x02, 0x58, 0x01, 0x90])
        XCTAssertEqual(RFBMessage.key(0xFF0D, down: true), [4, 1, 0, 0, 0, 0, 0xFF, 0x0D])
        let w = RFBMessage.wheel(x: 600, y: 500, points: -30)
        XCTAssertEqual(w.count, 58)
        XCTAssertEqual(Array(w[0..<8]), [0x17, 0, 0, 54, 0, 1, 0, 11])
        XCTAssertEqual(Array(w[10..<12]), [0xFF, 0xFD], "-3 lines, vertical")
        XCTAssertEqual(Array(w[30..<34]), [0xFF, 0xFF, 0xFF, 0xE2], "-30 points, vertical")
        XCTAssertEqual(Array(w[50..<54]), [0, 0, 0, 2], "continuous")
        XCTAssertEqual(Array(w[54..<58]), [0x02, 0x58, 0x01, 0xF4])
        XCTAssertEqual(RFBMessage.setPixelFormat.count, 20)
        XCTAssertEqual(RFBMessage.setEncodings(), [2, 0, 0, 3, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x21, 0, 0, 0x04, 0x51])
    }

    func testBigIntegerPowers() {
        // 4^13 mod 497 = 445 (a textbook example), and a value wider than one limb.
        XCTAssertEqual(BigUInt.power(BigUInt([4]), BigUInt([13]), modulus: BigUInt([497])), BigUInt([445]))
        let m = BigUInt(bytes: [0x01, 0x00, 0x00, 0x00, 0x0F])   // 2^32 + 15
        XCTAssertEqual(BigUInt.power(BigUInt([2]), BigUInt([40]), modulus: m).bytes(5), [0x00, 0xFF, 0xFF, 0xF1, 0x0F], "2^40 = 256·(m − 15), so the remainder is m − 3840")
    }

    func testSignInBlockDecryptsToTheCredentials() {
        // Both sides of the exchange with a small prime: the server's secret decrypts what the client sent.
        let prime: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFB]   // 4294967291, prime
        let serverPriv = BigUInt([123_457])
        let serverPub = BigUInt.power(BigUInt([5]), serverPriv, modulus: BigUInt(bytes: prime)).bytes(4)
        let reply = appleSignInReply(generator: 5, prime: prime, serverKey: serverPub, user: "agentdesk", password: "pw-123",
                                     random: { [UInt8](repeating: 0x41, count: $0) })
        XCTAssertEqual(reply.count, 128 + 4)
        let clientPub = BigUInt(bytes: Array(reply[128...]))
        let secret = BigUInt.power(clientPub, serverPriv, modulus: BigUInt(bytes: prime)).bytes(4)
        let plain = aesDecrypt(Array(reply[0..<128]), key: md5(secret))
        XCTAssertEqual(String(bytes: plain[0..<9], encoding: .utf8), "agentdesk")
        XCTAssertEqual(plain[9], 0)
        XCTAssertEqual(String(bytes: plain[64..<70], encoding: .utf8), "pw-123")
        XCTAssertEqual(plain[70], 0)
    }

    func testBlackScreenDetection() {
        XCTAssertTrue(MacAccountDesk.isBlack([UInt8](repeating: 0, count: 4 * 100_000)))
        var lit = [UInt8](repeating: 0, count: 4 * 100_000)
        for i in stride(from: 0, to: lit.count, by: 4) { lit[i] = 200 }
        XCTAssertFalse(MacAccountDesk.isBlack(lit))
    }
}

import CryptoKit
import CommonCrypto
private func md5(_ b: [UInt8]) -> [UInt8] { Array(Insecure.MD5.hash(data: Data(b))) }
private func aesDecrypt(_ c: [UInt8], key: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: c.count)
    var moved = 0
    _ = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, 16, nil, c, c.count, &out, out.count, &moved)
    return out
}

import AppKit

final class FirstLoginPilotTests: XCTestCase {
    private func w(_ t: String, _ y: Double = 0) -> FirstLoginPilot.Word { .init(t, CGRect(x: 10, y: y, width: 100, height: 20)) }

    func testChoicesOnTheScreensSeen() {
        // Apple Account pane: the disabled Continue loses to the sign-in options.
        let signIn = [w("Sign In to Your Apple Account"), w("Email or Phone Number"), w("Other Sign-In Options ⌄", 1), w("Continue", 2)]
        XCTAssertEqual(FirstLoginPilot.choice(signIn)?.text, "Other Sign-In Options ⌄")
        XCTAssertEqual(FirstLoginPilot.choice([w("Create Apple Account"), w("Sign in Later in Settings", 1)])?.text, "Sign in Later in Settings")
        // The confirmation: "Skip", never "Don't Skip".
        XCTAssertEqual(FirstLoginPilot.choice([w("Don't Skip"), w("Skip", 1)])?.box.minY, 1)
        XCTAssertNil(FirstLoginPilot.choice([w("Don’t Skip")]))
        XCTAssertEqual(FirstLoginPilot.choice([w("Child"), w("Teen"), w("Adult", 2), w("18 or older")])?.text, "Adult")
        XCTAssertEqual(FirstLoginPilot.choice([w("welcome"), w("Get Started", 1)])?.text, "Get Started")
        // Nothing it must not press: terms and sign-ins.
        XCTAssertNil(FirstLoginPilot.choice([w("Terms and Conditions"), w("Agree"), w("Disagree")]))
        XCTAssertNil(FirstLoginPilot.choice([w("Skipping ahead is not allowed")]))
        // A confirmation over the sign-in pane: the dimmed pane behind it is still readable.
        let confirm = [w("Other Sign-In Options ⌄"), w("Are you sure you want to skip"), w("Don't Skip", 1), w("Skip", 2)]
        XCTAssertEqual(FirstLoginPilot.choice(confirm)?.box.minY, 2)
        // A choice that didn't work is passed over.
        let pane = [w("Other Sign-In Options ⌄"), w("Continue", 3)]
        XCTAssertEqual(FirstLoginPilot.label(of: FirstLoginPilot.choice(pane)!), "other sign-in options")
        XCTAssertEqual(FirstLoginPilot.choice(pane, avoiding: ["other sign-in options"])?.text, "Continue")
    }

    func testReadsAButtonLabelFromAPicture() throws {
        let width = 600, height = 200
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(.white)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("Get Started" as NSString).draw(at: NSPoint(x: 300, y: 40), withAttributes: [.font: NSFont.systemFont(ofSize: 36)])
        NSGraphicsContext.restoreGraphicsState()
        let image = try XCTUnwrap(ctx.makeImage())
        let found = try XCTUnwrap(FirstLoginPilot.choice(FirstLoginPilot.words(in: image)))
        XCTAssertEqual(found.text, "Get Started")
        // Drawn 40 pt above the bottom: in top-left pixels that's the lower part of the picture, right half.
        XCTAssertGreaterThan(found.box.midY, 100)
        XCTAssertGreaterThan(found.box.midX, 300)
    }
}

final class SetupScriptTests: XCTestCase {
    func testSetupScriptUsesSidedeskNames() {
        let s = MacAccountDesk.setupScript
        XCTAssertTrue(s.contains(AgentAccount.sharedFolder))
        XCTAssertTrue(s.contains(AgentAccount.helperLabel))
        XCTAssertTrue(s.contains("$SHARED/bin/sidedesk"))
        XCTAssertFalse(s.contains("/bin/gsd"))
        XCTAssertFalse(s.contains("GrabwellAgentDesk"))
        // Repairing an account must not take the shared folder from another one.
        XCTAssertTrue(s.contains("chown root:staff \"$SHARED\""))
        // The helper from earlier builds is removed.
        XCTAssertTrue(s.contains("$OLDLABEL.plist"))
    }
}
