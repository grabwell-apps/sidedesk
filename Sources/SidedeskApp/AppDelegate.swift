import AppKit
import SwiftUI
import Combine
import DeskModel
import DeskCore

enum Brand {
    /// The app's name as people see it, from Info.plist (build-app.sh writes APP_NAME from app.env there).
    static var name: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ProcessInfo.processInfo.processName
    }
    static let commandName = "sidedesk"
    static let repository = URL(string: "https://github.com/grabwell-apps/sidedesk")!
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private(set) var desk: DeskModel!
    private var server: LocalControlServer!
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var bag: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(Brand.commandName)")
        desk = DeskModel(system: MacDeskSystem(), account: MacAccountDesk(helperSource: helper),
                         makeAccount: { MacAccountDesk(helperSource: helper) }, screens: MacVirtualScreens())
        // Agents reach the desk through this socket; only this user's own processes may connect.
        server = LocalControlServer(desk: desk)
        server.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        desk.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.updateIcon() } }.store(in: &bag)

        // First launch: show the settings, where setup starts.
        if !UserDefaults.standard.bool(forKey: "LaunchedBefore") {
            UserDefaults.standard.set(true, forKey: "LaunchedBefore")
            openSettings()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        server.stop()
        desk.shutdown()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let symbol = desk.prefs.enabled ? (desk.isReady ? "rectangle.split.2x1.fill" : "rectangle.split.2x1") : "rectangle.split.2x1"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: Brand.name)
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = !desk.prefs.enabled
        button.toolTip = "\(Brand.name): \(statusLine)"
    }

    private var statusLine: String {
        guard desk.prefs.enabled else { return "off" }
        if desk.prefs.mode == .account {
            let names = desk.prefs.allAccounts
            if names.count == 1 { return "account “\(desk.prefs.account)”, \(desk.accountState.summary)" }
            return "\(names.count) agent accounts: " + names.map { "\($0) \((desk.accountStates[$0] ?? .off).summary)" }.joined(separator: ", ")
        }
        return desk.isReady ? "screen \(Int(desk.bounds.width))×\(Int(desk.bounds.height))" : "starting"
    }

    // The menu is rebuilt each time it opens, so it always shows the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let title = NSMenuItem(title: "\(Brand.name): \(statusLine)", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        let apps = desk.prefs.mode == .account ? desk.accountApps.map(\.name) : desk.apps.map(\.name)
        if desk.isReady {
            let line = NSMenuItem(title: apps.isEmpty ? "No apps open on the desk" : "Apps: " + apps.joined(separator: ", "), action: nil, keyEquivalent: "")
            line.isEnabled = false
            menu.addItem(line)
        }
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: desk.prefs.enabled ? "Turn Off" : "Turn On", action: #selector(toggleDesk), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        if desk.prefs.mode == .account && desk.prefs.enabled {
            let restart = NSMenuItem(title: "Restart the Agent's Session", action: #selector(restartSession), keyEquivalent: "")
            restart.target = self
            menu.addItem(restart)
        }
        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let quit = NSMenuItem(title: "Quit \(Brand.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func toggleDesk() { desk.prefs.enabled.toggle() }
    @objc private func restartSession() { desk.handle(["restart"], dry: false) { _ in } }

    @objc func openSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView(desk: desk))
            let w = NSWindow(contentViewController: host)
            w.title = "\(Brand.name) Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 620, height: 720))
            w.contentMinSize = NSSize(width: 520, height: 360)
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

/// A message the user has to see (setup errors).
@MainActor
func alertUser(_ text: String) {
    let a = NSAlert()
    a.messageText = Brand.name
    a.informativeText = text
    a.runModal()
}
