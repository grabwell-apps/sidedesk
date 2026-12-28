import AppKit
import SwiftUI
import ServiceManagement
import DeskModel
import DeskCore

/// The settings window: where agents work, the agent account, what the agent sees, connecting agents, and about.
/// Everything scrolls, so nothing is out of reach on a small screen.
struct SettingsView: View {
    @ObservedObject var desk: DeskModel
    @State private var screenRecording = CGPreflightScreenCaptureAccess()
    @State private var accessibility = AXIsProcessTrusted()
    @State private var preview: NSImage?
    @State private var copied: String?
    @State private var installed = CommandLineTool.installed
    @State private var loginItem = SMAppService.mainApp.status == .enabled
    @State private var previewTicks = 0
    @State private var newAccount = ""
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                deskGroup
                if desk.prefs.mode == .account { accountGroup } else { permissionsGroup }
                if desk.prefs.enabled { previewGroup }
                connectGroup
                generalGroup
                aboutGroup
            }
            .padding(20)
        }
        .frame(minWidth: 520, minHeight: 360)
        .onReceive(tick) { _ in refresh() }
        .onAppear { refresh() }
    }

    // MARK: Groups

    private var deskGroup: some View {
        SettingsGroup(title: "Sidedesk", footer: "A place for AI agents to work in Mac apps while you keep your own screen, pointer and keyboard. Agents reach it through the `sidedesk` command or its MCP server, on this Mac only.") {
            Toggle("Turn on Sidedesk", isOn: $desk.prefs.enabled)
            Picker("Where agents work", selection: $desk.prefs.mode) {
                Text("In an account of its own").tag(DeskMode.account)
                Text("On a screen next to yours").tag(DeskMode.screen)
            }.pickerStyle(.radioGroup)
            Text(desk.prefs.mode == .account
                 ? "A hidden account with its own session, screen, pointer, keyboard and clipboard, started in the background through this Mac's Screen Sharing: no user switching. Agents see it in screenshots and click and type like a person, in any app, including ones you're using yourself."
                 : "A virtual screen in your session. Apps there are driven through Accessibility (clicks become button presses, keys go only to the desk app), so agents read buttons and fields by name. Apps you have open can't also be on the desk.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if desk.prefs.enabled && desk.prefs.mode == .screen {
                Picker("Size", selection: Binding(get: { "\(desk.prefs.width)x\(desk.prefs.height)" }, set: { v in
                    let p = v.split(separator: "x").compactMap { Int($0) }
                    if p.count == 2 { desk.prefs.width = p[0]; desk.prefs.height = p[1] }
                })) {
                    ForEach(DeskModel.sizes, id: \.0) { s in Text(verbatim: "\(s.0) × \(s.1)").tag("\(s.0)x\(s.1)") }
                    if !DeskModel.sizes.contains(where: { $0 == (desk.prefs.width, desk.prefs.height) }) {
                        Text(verbatim: "\(desk.prefs.width) × \(desk.prefs.height)").tag("\(desk.prefs.width)x\(desk.prefs.height)")
                    }
                }.fixedSize()
                Toggle("HiDPI (sharper; screenshots stay one pixel per point)", isOn: $desk.prefs.hiDPI)
                Toggle("Keep it at a corner of your screens, so the pointer rarely strays onto it", isOn: $desk.prefs.cornerPlacement)
            }
        }
    }

    /// Account mode: the agent account, its state, and the one-time setup.
    private var accountGroup: some View {
        let s = desk.accountState
        let exists = desk.accountSystem.accountExists(desk.prefs.account)
        return SettingsGroup(title: "Agent account", footer: "Setup creates a hidden standard account “\(desk.prefs.account)” with a random password kept in your keychain, turns on Screen Sharing, and installs a small helper there that opens apps and shares the clipboard. macOS asks for your administrator password once. Its first-login screens are passed automatically (it never signs in to anything or accepts terms). Files for the agent go in \(AgentAccount.filesFolder).") {
            HStack {
                Label(exists ? "“\(desk.prefs.account)”: \(desk.prefs.enabled ? s.summary : "set up")" : "Not set up yet",
                      systemImage: s == .ready ? "checkmark.circle.fill" : exists ? "circle.dashed" : "exclamationmark.circle")
                    .foregroundStyle(s == .ready ? .green : exists ? .secondary : .orange)
                Spacer()
                if desk.settingUp { ProgressView().controlSize(.small) }
                Button(exists ? "Repair…" : "Set Up…") {
                    desk.handle(["setup", desk.prefs.account], dry: false) { r in
                        if r.code != .ok && !r.text.contains("cancelled") { alertUser(r.text) }
                    }
                }.disabled(desk.settingUp)
                if exists && desk.prefs.enabled {
                    Button("Restart Session") { desk.handle(["restart"], dry: false) { _ in } }
                }
            }
            if desk.prefs.enabled, let advice = s.advice {
                HStack {
                    Text(advice).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    if s == .blackScreen || s == .screenSharingOff {
                        Button("Open Sharing Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")!)
                        }
                    }
                }
            }
            if exists { moreAccounts }
        }
    }

    /// Further agent accounts: one desk per agent session, so several agents work at once without sharing a screen.
    @ViewBuilder private var moreAccounts: some View {
        ForEach(desk.prefs.accounts.filter { $0 != desk.prefs.account }, id: \.self) { name in
            let st = desk.prefs.enabled ? (desk.accountStates[name] ?? .off) : .off
            HStack {
                Label("“\(name)”: \(desk.prefs.enabled ? st.summary : "set up")\(desk.holders[name] != nil ? ", in use by a session" : "")",
                      systemImage: st == .ready ? "checkmark.circle.fill" : "circle.dashed")
                    .foregroundStyle(st == .ready ? .green : .secondary)
                Spacer()
                Button("Repair…") {
                    desk.handle(["setup", name], dry: false) { r in if r.code != .ok && !r.text.contains("cancelled") { alertUser(r.text) } }
                }.disabled(desk.settingUp)
                Button("Remove") { desk.handle(["account", "remove", name], dry: false) { _ in } }
            }
        }
        HStack {
            TextField("Another desk: a short name, e.g. sidedesk2", text: $newAccount)
                .textFieldStyle(.roundedBorder).frame(maxWidth: 280)
            Button("Add Desk…") {
                desk.handle(["setup", newAccount], dry: false) { r in
                    if r.code == .ok { newAccount = "" } else if !r.text.contains("cancelled") { alertUser(r.text) }
                }
            }.disabled(desk.settingUp || newAccount.range(of: "^[a-z_][a-z0-9_-]{1,30}$", options: .regularExpression) == nil
                       || desk.prefs.allAccounts.contains(newAccount))
        }
        Text("Each agent session is given a desk of its own, so two agents never share a screen. Every desk is another hidden account with its own session, which uses about 0.5–1.5 GB of memory while it runs.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var permissionsGroup: some View {
        SettingsGroup(title: "Permissions", footer: "Accessibility lets Sidedesk press buttons and type in desk apps. Screen Recording lets it take screenshots of the desk only; your own screens are never captured.") {
            permissionRow("Accessibility", granted: accessibility) {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            permissionRow("Screen Recording", granted: screenRecording) {
                desk.system.requestScreenRecording()
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
        }
    }

    private var previewGroup: some View {
        SettingsGroup(title: "What the agent sees", footer: desk.isReady ? "\(Int(desk.bounds.width)) × \(Int(desk.bounds.height)) points. Updated while this window is open." : "The desk isn't ready yet.") {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.85))
                if let preview {
                    Image(nsImage: preview).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Text(desk.prefs.mode == .screen && !screenRecording ? "Allow Screen Recording to see a preview." : "…").foregroundStyle(.white.opacity(0.7)).font(.caption)
                }
            }
            .aspectRatio(previewAspect, contentMode: .fit)
            .frame(maxWidth: 460)
            let names: [(key: String, name: String, current: Bool)] = desk.prefs.mode == .account
                ? desk.accountApps.map { (key: $0.name, name: $0.name, current: $0.active) }
                : desk.apps.map { (key: String($0.pid), name: $0.name, current: $0.pid == desk.current) }
            if names.isEmpty {
                Text("No apps open on the desk.").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(names, id: \.key) { app in
                    HStack {
                        Label(app.name, systemImage: app.current ? "keyboard" : "macwindow")
                        Spacer()
                        if app.name != "Finder" { Button("Quit") { desk.handle(["close", app.key], dry: false) { _ in } } }
                    }
                }
            }
        }
    }

    private var connectGroup: some View {
        SettingsGroup(title: "Connect an agent", footer: "Sidedesk works with any agent that speaks MCP (Claude Code, Claude Desktop, Cursor, Codex, …) or can run commands. The prompt asks an assistant to set itself up and check the desk without changing anything.") {
            HStack {
                Button("Copy Setup Prompt") { copy(setupPrompt, "prompt") }
                Menu("Copy Setup For…") {
                    Button("Claude Code plugin (MCP server + skill)") { copy("/plugin marketplace add grabwell-apps/sidedesk\n/plugin install sidedesk@grabwell", "Claude Code plugin commands") }
                    Button("Claude Code, MCP server only") { copy("claude mcp add sidedesk -- \(CommandLineTool.link.path) mcp", "Claude Code command") }
                    Button("MCP JSON (Claude Desktop, Cursor, …)") { copy(mcpJSON, "MCP JSON") }
                    Button("Codex TOML") { copy("[mcp_servers.sidedesk]\ncommand = \"\(CommandLineTool.link.path)\"\nargs = [\"mcp\"]", "Codex TOML") }
                    Button("Agent skill install command") { copy("mkdir -p ~/.claude/skills/sidedesk && \(CommandLineTool.link.path) skill > ~/.claude/skills/sidedesk/SKILL.md", "skill command") }
                }.fixedSize()
                if let copied { Text("Copied \(copied)").font(.caption).foregroundStyle(.secondary) }
            }
            .disabled(!installed)
            if !installed { Text("Install the command line first (General, below).").font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var generalGroup: some View {
        SettingsGroup(title: "General", footer: "The command line is linked into ~/.local/bin (no administrator password). Agents' MCP settings point at it, so it keeps working when the app is updated.") {
            Toggle("Launch at login", isOn: Binding(get: { loginItem }, set: { on in
                do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {}
                loginItem = SMAppService.mainApp.status == .enabled
            }))
            HStack {
                Label(installed ? "Command line: \(CommandLineTool.link.path)" : "Command line not installed",
                      systemImage: installed ? "checkmark.circle.fill" : "terminal")
                    .foregroundStyle(installed ? .green : .secondary)
                Spacer()
                Button(installed ? "Remove" : "Install") {
                    do { if installed { try CommandLineTool.uninstall() } else { try CommandLineTool.install() } }
                    catch { alertUser("That didn't work: \(error.localizedDescription)") }
                    installed = CommandLineTool.installed
                }
            }
        }
    }

    private var aboutGroup: some View {
        SettingsGroup(title: "About") {
            Text("\(Brand.name) \(Brand.version)").font(.body.weight(.medium))
            Text("Free and open source (MIT). Part of Grabwell Utilities.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Source and Help") { NSWorkspace.shared.open(Brand.repository) }
                if let notices = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md") {
                    Button("Third-Party Notices") { NSWorkspace.shared.open(notices) }
                }
            }
        }
    }

    // MARK: Helpers

    private var previewAspect: CGFloat {
        if desk.prefs.mode == .account {
            let s = desk.accountSystem.screenSize
            return s.width > 0 && s.height > 0 ? s.width / s.height : 1.6
        }
        return CGFloat(max(desk.prefs.width, 1)) / CGFloat(max(desk.prefs.height, 1))
    }

    private func permissionRow(_ name: String, granted: Bool, open: @escaping () -> Void) -> some View {
        HStack {
            Label(name, systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(granted ? .green : .orange)
            Spacer()
            if !granted { Button("Allow…", action: open) }
        }
    }

    private func refresh() {
        screenRecording = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
        installed = CommandLineTool.installed
        guard desk.prefs.enabled else { preview = nil; return }
        if desk.prefs.mode == .account {
            // A full picture of the agent's screen is large: every other second is enough for a preview.
            previewTicks += 1
            guard desk.isReady, previewTicks % 2 == 1 else { if !desk.isReady { preview = nil }; return }
            desk.accountSystem.screenshot { result in
                if case .success(let shot) = result { preview = NSImage(data: shot.png) }
            }
            return
        }
        guard screenRecording, desk.isReady, let id = desk.displayID else { preview = nil; return }
        desk.system.screenshot(display: id) { result in
            if case .success(let shot) = result { preview = NSImage(data: shot.png) }
        }
    }

    private var mcpJSON: String {
        """
        {
          "mcpServers": {
            "sidedesk": { "command": "\(CommandLineTool.link.path)", "args": ["mcp"] }
          }
        }
        """
    }

    private var setupPrompt: String {
        let cli = CommandLineTool.link.path
        return """
        Set up Sidedesk for me: a separate place on my Mac where you can open apps, take screenshots, click and type \
        without touching my screen, pointer or keyboard. Its command-line tool is at \(cli) (run `\(cli) skill` for \
        instructions and `\(cli) connect` for how to add its MCP server). Add its MCP server to your configuration, then \
        run `\(cli) status` and tell me what you found. Don't open any apps yet.
        """
    }

    private func copy(_ s: String, _ what: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        copied = what
    }
}

struct SettingsGroup<Content: View>: View {
    let title: String
    var footer: String? = nil
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 10) { content() }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))
            if let footer { Text(footer).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// The `sidedesk` tool inside the app, linked into ~/.local/bin.
enum CommandLineTool {
    static var link: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(Brand.commandName)") }
    static var bundled: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(Brand.commandName)") }
    static var installed: Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == bundled.path }

    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil || fm.fileExists(atPath: link.path) { try fm.removeItem(at: link) }
        try fm.createSymbolicLink(at: link, withDestinationURL: bundled)
    }

    static func uninstall() throws {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil { try FileManager.default.removeItem(at: link) }
    }
}
