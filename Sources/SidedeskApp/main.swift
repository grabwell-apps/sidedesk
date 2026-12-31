import AppKit
import ControlProtocol

// The app's own file (Contents/MacOS/Sidedesk) differs from the command-line tool (Contents/Helpers/sidedesk) only in
// case, and Mac disks ignore case: `…/MacOS/sidedesk --help` starts this app. Never start a second desk that way.
let appArgs = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
let tool = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sidedesk").path
if let first = appArgs.first, !first.hasPrefix("-") || ["--help", "-h", "--version", "-v"].contains(first) {
    FileHandle.standardError.write(Data("This is the Grabwell Sidedesk app, not its command-line tool. For commands and help use:\n  \"\(tool)\" help\n".utf8))
    exit(2)
}
// One app at a time: a second one would take the first one's control socket and connect to every desk again.
let bundleID = Bundle.main.bundleIdentifier ?? LocalControlPath.bundleID
let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { $0.processIdentifier != getpid() }
if !others.isEmpty || LocalControlServerProbe.answers(LocalControlPath.socket()) {
    FileHandle.standardError.write(Data("Grabwell Sidedesk is already running\(others.first.map { " (pid \($0.processIdentifier))" } ?? ""). For commands use:\n  \"\(tool)\" help\n".utf8))
    others.first?.activate()
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
