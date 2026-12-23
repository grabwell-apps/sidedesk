import AppKit
import ApplicationServices
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// The real desk: Accessibility for windows and controls, keystrokes posted to one app, ScreenCaptureKit for pictures.
///
/// Found on macOS 27 (20 Dec 2026): clicks posted to an app in the background are ignored by AppKit, SwiftUI and
/// web pages, so a click is turned into the matching Accessibility action (press, caret, select, menu). Keystrokes
/// posted to an app do arrive, in its focused field, without bringing it forward. An app's main window can be moved
/// through Accessibility even when it sits on a hidden Space (behind a full-screen app); other windows can't.
public final class MacDeskSystem: DeskSystem {
    private var cache: [Int: AXUIElement] = [:]
    private var cachePID: [Int: Int32] = [:]

    public init() {}

    public var accessibilityGranted: Bool { AXIsProcessTrusted() }
    public var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }
    public func requestScreenRecording() { _ = CGRequestScreenCaptureAccess() }

    // MARK: Displays

    public func bounds(of display: CGDirectDisplayID) -> CGRect {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32); var n: UInt32 = 0
        CGGetActiveDisplayList(32, &ids, &n)
        return ids.prefix(Int(n)).contains(display) ? CGDisplayBounds(display) : .zero
    }

    public func placeAtCorner(_ display: CGDirectDisplayID) {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32); var n: UInt32 = 0
        CGGetActiveDisplayList(32, &ids, &n)
        let others = ids.prefix(Int(n)).filter { $0 != display }
        guard let first = others.first else { return }
        let union = others.dropFirst().reduce(CGDisplayBounds(first)) { $0.union(CGDisplayBounds($1)) }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return }
        CGConfigureDisplayOrigin(cfg, display, Int32(union.maxX), Int32(union.maxY))
        CGCompleteDisplayConfiguration(cfg, .forSession)
    }

    // MARK: Apps

    private func running(_ name: String) -> NSRunningApplication? {
        let n = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        return NSWorkspace.shared.runningApplications.first {
            $0.activationPolicy == .regular && (
                $0.bundleIdentifier?.caseInsensitiveCompare(n) == .orderedSame ||
                $0.localizedName?.caseInsensitiveCompare(n) == .orderedSame ||
                $0.bundleURL?.path == name ||
                $0.bundleURL?.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(n) == .orderedSame)
        }
    }

    public func runningApp(_ name: String) -> (pid: Int32, name: String)? {
        running(name).map { ($0.processIdentifier, $0.localizedName ?? name) }
    }
    public func appName(pid: Int32) -> String? { NSRunningApplication(processIdentifier: pid)?.localizedName }
    public func isRunning(pid: Int32) -> Bool { NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false }

    func appURL(_ name: String) -> URL? {
        if name.contains("/"), FileManager.default.fileExists(atPath: name) { return URL(fileURLWithPath: name) }
        if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return u }
        let want = (name.hasSuffix(".app") ? name : name + ".app").lowercased()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", home + "/Applications", "/System/Library/CoreServices"] {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            if let hit = items.first(where: { $0.lowercased() == want }) { return URL(fileURLWithPath: dir).appendingPathComponent(hit) }
        }
        return nil
    }

    public func open(_ app: String, document: String?, completion: @escaping (Result<Int32, DeskError>) -> Void) {
        let appURL = running(app)?.bundleURL ?? self.appURL(app)
        guard let appURL else { completion(.failure(.appNotFound(app))); return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.addsToRecentItems = false
        let done: (NSRunningApplication?, Error?) -> Void = { r, e in
            DispatchQueue.main.async {
                if let r { completion(.success(r.processIdentifier)) }
                else { completion(.failure(.failed("Couldn't open \(app): \(e?.localizedDescription ?? "unknown error")"))) }
            }
        }
        if let document, !document.isEmpty {
            let url: URL
            if let u = URL(string: document), let s = u.scheme, s.count > 1 { url = u }
            else { url = URL(fileURLWithPath: (document as NSString).expandingTildeInPath) }
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg, completionHandler: done)
        } else {
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg, completionHandler: done)
        }
    }

    public func quit(pid: Int32) { NSRunningApplication(processIdentifier: pid)?.terminate() }

    // MARK: Accessibility helpers

    private func app(_ pid: Int32) -> AXUIElement {
        let a = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(a, 1.5)
        return a
    }
    private func attr(_ e: AXUIElement, _ n: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil
    }
    private func string(_ e: AXUIElement, _ n: String) -> String? {
        guard let s = attr(e, n) as? String, !s.isEmpty else { return nil }
        return s
    }
    private func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &pt)
        AXValueGetValue(s as! AXValue, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }
    private func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
    private func actions(_ e: AXUIElement) -> [String] {
        var a: CFArray?
        AXUIElementCopyActionNames(e, &a)
        return (a as? [String]) ?? []
    }
    private func role(_ e: AXUIElement) -> String { string(e, kAXRoleAttribute) ?? "" }

    private func axWindows(_ pid: Int32) -> [AXUIElement] {
        let a = app(pid)
        var out: [AXUIElement] = (attr(a, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        for n in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = attr(a, n), CFGetTypeID(w) == AXUIElementGetTypeID() {
                let w = w as! AXUIElement
                if !out.contains(where: { CFEqual($0, w) }) { out.append(w) }
            }
        }
        return out.filter { (attr($0, kAXMinimizedAttribute) as? Bool) != true }
    }

    // MARK: Windows

    public func windows(pid: Int32) -> [DeskWindow] {
        axWindows(pid).compactMap { w in frame(w).map { DeskWindow(pid: pid, title: string(w, kAXTitleAttribute) ?? "", frame: $0) } }
    }

    public func gather(pid: Int32, into area: CGRect) -> Int {
        var moved = 0
        for w in axWindows(pid) {
            guard let f = frame(w), f.width > 30, f.height > 30, !area.contains(CGPoint(x: f.midX, y: f.midY)) else { continue }
            let room = area.insetBy(dx: 20, dy: 20)
            var size = CGSize(width: min(f.width, room.width), height: min(f.height, room.height - 30))
            if size != f.size { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) }
            let step = CGFloat(moved % 6) * 30
            var origin = CGPoint(x: room.minX + step, y: room.minY + 30 + step)
            if AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!) == .success { moved += 1 }
        }
        return moved
    }

    public func appAt(_ point: CGPoint) -> Int32? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0, ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(point) else { continue }
            return w[kCGWindowOwnerPID as String] as? Int32
        }
        return nil
    }

    public func focusedWindowFrame(pid: Int32) -> CGRect? {
        let a = app(pid)
        for n in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let w = attr(a, n), CFGetTypeID(w) == AXUIElementGetTypeID(), let f = frame(w as! AXUIElement) { return f }
        }
        return nil
    }

    // MARK: Elements

    static let shortRoles: [String: String] = [
        "AXButton": "button", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXTextField": "field", "AXTextArea": "textarea",
        "AXComboBox": "combobox", "AXPopUpButton": "popup", "AXMenuButton": "menubutton", "AXSlider": "slider", "AXLink": "link",
        "AXStaticText": "text", "AXImage": "image", "AXDisclosureTriangle": "disclosure", "AXIncrementor": "stepper",
        "AXHeading": "heading", "AXRow": "row", "AXCell": "cell", "AXDateField": "field", "AXColorWell": "colorwell", "AXTab": "tab",
        "AXSwitch": "switch", "AXToggle": "toggle", "AXSearchField": "field", "AXSecureTextField": "field",
    ]
    static let subroleNames: [String: String] = [
        "AXCloseButton": "close window", "AXMinimizeButton": "minimize window", "AXZoomButton": "zoom window",
        "AXFullScreenButton": "full screen", "AXToolbarButton": "toolbar",
    ]
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXDateField", "AXSecureTextField"]

    private func describe(_ e: AXUIElement) -> (role: String, label: String, value: String?) {
        let r = role(e)
        let short = Self.shortRoles[r] ?? r.replacingOccurrences(of: "AX", with: "").lowercased()
        var value: String?
        if let v = attr(e, kAXValueAttribute) {
            if let s = v as? String { value = s.count > 200 ? String(s.prefix(200)) + "…" : s }
            else if let n = v as? NSNumber { value = n.stringValue }
        }
        if r == "AXSecureTextField" { value = value.map { _ in "••••" } }
        var label = string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) ?? string(e, kAXPlaceholderValueAttribute) ?? string(e, kAXHelpAttribute) ?? ""
        if label.isEmpty || label.hasPrefix("this button also has"), let sub = string(e, kAXSubroleAttribute), let n = Self.subroleNames[sub] { label = n }
        if label.isEmpty, short == "text" || short == "heading", let v = value { label = v; value = nil }
        return (short, label, value)
    }

    private func worthListing(_ e: AXUIElement, role r: String, label: String) -> Bool {
        if Self.textRoles.contains(r) { return true }
        switch r {
        case "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXSlider", "AXLink", "AXDisclosureTriangle",
             "AXIncrementor", "AXColorWell", "AXSwitch", "AXToggle", "AXTab": return true
        case "AXStaticText", "AXHeading", "AXImage": return !label.isEmpty
        default: return false
        }
    }

    public func elements(pids: [Int32], inside area: CGRect, limit: Int) -> [DeskElement] {
        cache = [:]; cachePID = [:]
        var out: [DeskElement] = []
        var visited = 0
        func walk(_ e: AXUIElement, pid: Int32, depth: Int) {
            guard out.count < limit, visited < 8000, depth < 60 else { return }
            visited += 1
            let r = role(e)
            let f = frame(e)
            if let f, f.width > 0, f.height > 0, !area.intersects(f), r != "AXWindow" { return }   // off the desk: skip its subtree
            let d = describe(e)
            if let f, f.width > 1, f.height > 1, worthListing(e, role: r, label: d.label) {
                let id = out.count + 1
                cache[id] = e; cachePID[id] = pid
                out.append(DeskElement(id: id, pid: pid, role: d.role, label: d.label, value: d.value, frame: f,
                                       enabled: (attr(e, kAXEnabledAttribute) as? Bool) ?? true, actions: actions(e)))
                if r == "AXButton" || r == "AXLink" || Self.textRoles.contains(r) || r == "AXPopUpButton" { return } // their insides add nothing
            }
            for c in children(e) { walk(c, pid: pid, depth: depth + 1) }
        }
        for pid in pids {
            for w in axWindows(pid) {
                guard let f = frame(w), area.intersects(f) else { continue }
                walk(w, pid: pid, depth: 0)
            }
        }
        return out
    }

    public func element(_ id: Int) -> DeskElement? {
        guard let e = cache[id], let pid = cachePID[id], let f = frame(e) else { return nil }
        let d = describe(e)
        return DeskElement(id: id, pid: pid, role: d.role, label: d.label, value: d.value, frame: f,
                           enabled: (attr(e, kAXEnabledAttribute) as? Bool) ?? true, actions: actions(e))
    }

    private func name(_ e: AXUIElement) -> String {
        let d = describe(e)
        return d.label.isEmpty ? d.role : "\(d.role) “\(d.label.count > 60 ? String(d.label.prefix(60)) + "…" : d.label)”"
    }

    private func putCaret(_ e: AXUIElement, at point: CGPoint) -> Int? {
        // Focus first: setting only the caret leaves keystrokes going to whatever had focus (e.g. Safari's address bar).
        let focused = AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        var pt = point
        var range: AnyObject?
        if AXUIElementCopyParameterizedAttributeValue(e, kAXRangeForPositionParameterizedAttribute as CFString, AXValueCreate(.cgPoint, &pt)!, &range) == .success,
           let range, CFGetTypeID(range) == AXValueGetTypeID() {
            var r = CFRange()
            AXValueGetValue(range as! AXValue, .cfRange, &r)
            r.length = 0
            if AXUIElementSetAttributeValue(e, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &r)!) == .success { return r.location }
        }
        return focused ? -1 : nil
    }

    public func click(pid: Int32, at point: CGPoint, kind: ClickKind) -> ClickOutcome {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app(pid), Float(point.x), Float(point.y), &hit) == .success, var e = hit else {
            return rawClick(pid: pid, at: point, kind: kind)
        }
        for _ in 0..<8 {
            let r = role(e), acts = actions(e)
            if kind == .right {
                if acts.contains(kAXShowMenuAction), AXUIElementPerformAction(e, kAXShowMenuAction as CFString) == .success { return .menu(name(e)) }
            } else if Self.textRoles.contains(r) {
                if let at = putCaret(e, at: point) { return .caret(name(e), at) }
            } else if kind == .double, acts.contains("AXOpen"), AXUIElementPerformAction(e, "AXOpen" as CFString) == .success {
                return .pressed(name(e))
            } else if acts.contains(kAXPressAction), AXUIElementPerformAction(e, kAXPressAction as CFString) == .success {
                return .pressed(name(e))
            } else if acts.contains(kAXPickAction), AXUIElementPerformAction(e, kAXPickAction as CFString) == .success {
                return .pressed(name(e))
            } else if r == "AXRow" || r == "AXOutlineRow" || r == "AXCell",
                      AXUIElementSetAttributeValue(e, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                return .selected(name(e))
            }
            guard r != "AXWindow", r != "AXApplication", let p = attr(e, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
            e = p as! AXUIElement
        }
        return rawClick(pid: pid, at: point, kind: kind)
    }

    private func windowNumber(pid: Int32, at p: CGPoint) -> Int? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            if let b = w[kCGWindowBounds as String] as? [String: CGFloat],
               CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(p) {
                return w[kCGWindowNumber as String] as? Int
            }
        }
        return nil
    }

    /// A plain click posted to the app (it doesn't move the pointer). Most apps ignore it while in the background.
    private func rawClick(pid: Int32, at p: CGPoint, kind: ClickKind) -> ClickOutcome {
        let wn = windowNumber(pid: pid, at: p)
        let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = kind == .right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        for n in 1...(kind == .double ? 2 : 1) {
            for t in [down, up] {
                guard let ev = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: button) else { continue }
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                if let wn, let f91 = CGEventField(rawValue: 91), let f92 = CGEventField(rawValue: 92) {
                    ev.setIntegerValueField(f91, value: Int64(wn)); ev.setIntegerValueField(f92, value: Int64(wn))
                }
                ev.postToPid(pid)
            }
        }
        return .raw("nothing there that Accessibility can press; a plain click was sent, which most apps ignore in the background")
    }

    public func press(element id: Int) -> Bool {
        guard let e = cache[id] else { return false }
        let acts = actions(e)
        for a in [kAXPressAction, kAXPickAction, kAXConfirmAction] where acts.contains(a) {
            if AXUIElementPerformAction(e, a as CFString) == .success { return true }
        }
        let r = role(e)
        if r == "AXRow" || r == "AXCell" { return AXUIElementSetAttributeValue(e, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success }
        if Self.textRoles.contains(r) { return AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success }
        return false
    }

    public func setValue(element id: Int, _ text: String) -> Bool {
        guard let e = cache[id] else { return false }
        if let n = Double(text), role(e) == "AXSlider" {
            return AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, n as CFNumber) == .success
        }
        return AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, text as CFString) == .success
    }

    public func focus(element id: Int) -> Bool {
        guard let e = cache[id] else { return false }
        return AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    public func menu(pid: Int32, path: [String]) -> Bool {
        guard let bar = attr(app(pid), kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID(), !path.isEmpty else { return false }
        func clean(_ s: String) -> String { s.replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespaces).lowercased() }
        var level = bar as! AXUIElement
        for (i, step) in path.enumerated() {
            let want = clean(step)
            guard let item = children(level).first(where: { clean(string($0, kAXTitleAttribute) ?? "") == want }) else { return false }
            if i == path.count - 1 { return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success }
            guard let sub = children(item).first else { return false }   // the item's menu
            level = sub
        }
        return false
    }

    public func scroll(pid: Int32, at point: CGPoint, lines: Int) -> Bool {
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(app(pid), Float(point.x), Float(point.y), &hit) == .success, var e = hit {
            for _ in 0..<12 {
                if role(e) == "AXScrollArea", let bar = attr(e, kAXVerticalScrollBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() {
                    let bar = bar as! AXUIElement
                    let now = (attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue ?? 0
                    let visible = frame(e)?.height ?? 400
                    let content = children(e).compactMap { frame($0)?.height }.max() ?? visible * 10
                    let step = 40.0 / max(1, content - visible)
                    let next = max(0, min(1, now + Double(lines) * step))
                    if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, next as CFNumber) == .success { return true }
                }
                guard let p = attr(e, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { break }
                e = p as! AXUIElement
            }
        }
        guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(-lines), wheel2: 0, wheel3: 0) else { return false }
        ev.location = point
        ev.postToPid(pid)
        return false
    }

    // MARK: Keys

    public func selectAll(pid: Int32) -> Bool {
        guard let f = attr(app(pid), kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { return false }
        let e = f as! AXUIElement
        guard Self.textRoles.contains(role(e)) else { return false }
        var n: AnyObject?
        let count = AXUIElementCopyAttributeValue(e, kAXNumberOfCharactersAttribute as CFString, &n) == .success ? ((n as? NSNumber)?.intValue ?? 0) : ((attr(e, kAXValueAttribute) as? String)?.utf16.count ?? 0)
        var r = CFRange(location: 0, length: count)
        return AXUIElementSetAttributeValue(e, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &r)!) == .success
    }

    public func type(pid: Int32, _ text: String) {
        var chunk = ""
        func flush() {
            guard !chunk.isEmpty else { return }
            let u = Array(chunk.utf16)
            for down in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) else { continue }
                ev.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                ev.postToPid(pid)
            }
            chunk = ""
            usleep(4000)
        }
        for ch in text {
            switch ch {
            case "\n", "\r\n": flush(); key(pid: pid, DeskKey(keyCode: 36))
            case "\t": flush(); key(pid: pid, DeskKey(keyCode: 48))
            default:
                // One character per event: some web pages and editors drop the rest of a longer one.
                chunk.append(ch)
                flush()
            }
        }
        flush()
    }

    public func key(pid: Int32, _ key: DeskKey) {
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: nil, virtualKey: key.keyCode, keyDown: down) else { continue }
            ev.flags = CGEventFlags(rawValue: key.flags)
            ev.postToPid(pid)
        }
        usleep(4000)
    }

    // MARK: Screenshots

    public func screenshot(display: CGDirectDisplayID, completion: @escaping (Result<(png: Data, width: Int, height: Int), DeskError>) -> Void) {
        guard CGPreflightScreenCaptureAccess() else { completion(.failure(.screenRecordingNeeded)); return }
        let size = bounds(of: display).size
        Task {
            let result: Result<(png: Data, width: Int, height: Int), DeskError>
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let d = content.displays.first(where: { $0.displayID == display }) else { throw DeskError.failed("The desk screen isn't available for capture yet.") }
                let cfg = SCStreamConfiguration()
                cfg.width = Int(size.width > 0 ? size.width : CGFloat(d.width))
                cfg.height = Int(size.height > 0 ? size.height : CGFloat(d.height))
                cfg.showsCursor = false
                let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg)
                let data = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw DeskError.failed("Couldn't make a PNG.") }
                CGImageDestinationAddImage(dest, img, nil)
                CGImageDestinationFinalize(dest)
                result = .success((data as Data, img.width, img.height))
            } catch let e as DeskError {
                result = .failure(e)
            } catch {
                result = .failure(.failed("Screenshot failed: \(error.localizedDescription)"))
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
