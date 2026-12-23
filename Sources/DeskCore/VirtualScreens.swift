// Adapted from Crisp (https://github.com/didriksg/crisp, MIT licence, © 2026 Didrik Galteland; portions from
// FreeDisplay, MIT). See THIRD-PARTY-NOTICES.md.
//
// Screen mode's desk is a virtual display made through the private CGVirtualDisplay class. A virtual display
// lives exactly as long as we hold its object: destroying one is dropping the reference.

import Foundation
import CoreGraphics
import CVirtualDisplay

/// Makes and removes the desk's virtual screen.
public protocol VirtualScreens: AnyObject {
    /// `width`/`height` in pixels; with `hiDPI` the screen starts in the half-size 2× mode. Main thread only.
    func create(name: String, width: Int, height: Int, hiDPI: Bool) -> CGDirectDisplayID?
    func destroy(_ id: CGDirectDisplayID)
}

/// For tests: hands out ids and remembers what exists.
public final class FakeVirtualScreens: VirtualScreens {
    public private(set) var screens: [CGDirectDisplayID: (width: Int, height: Int, hiDPI: Bool)] = [:]
    private var next: CGDirectDisplayID = 100
    public init() {}
    public func create(name: String, width: Int, height: Int, hiDPI: Bool) -> CGDirectDisplayID? {
        next += 1
        screens[next] = (width, height, hiDPI)
        return next
    }
    public func destroy(_ id: CGDirectDisplayID) { screens[id] = nil }
}

public final class MacVirtualScreens: VirtualScreens {
    /// Vendor id stamped on every virtual display we make ("SD"); it must not be 0 or creation fails.
    static let vendorID: UInt32 = 0x5344

    /// Strong references; removing an entry destroys that display.
    private var objects: [CGDirectDisplayID: CGVirtualDisplay] = [:]
    private var nextProduct: UInt32 = 1

    public init() {}

    public static var isSupported: Bool { NSClassFromString("CGVirtualDisplay") != nil }

    public func create(name: String, width: Int, height: Int, hiDPI: Bool) -> CGDirectDisplayID? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard Self.isSupported, let w = UInt32(exactly: width), let h = UInt32(exactly: height), w >= 16, h >= 16 else { return nil }
        let rate = 60.0

        let descriptor = CGVirtualDisplayDescriptor()
        let ppi = 110.0
        descriptor.sizeInMillimeters = CGSize(width: Double(w) / ppi * 25.4, height: Double(h) / ppi * 25.4)
        descriptor.maxPixelsWide = w
        descriptor.maxPixelsHigh = h
        descriptor.name = name.isEmpty ? "Sidedesk" : name
        descriptor.vendorID = Self.vendorID
        // Unique per display in this run, so macOS doesn't merge two of ours.
        descriptor.productID = nextProduct
        descriptor.serialNum = UInt32.random(in: 1...UInt32.max)
        nextProduct &+= 1
        // Queue and colour primaries are left unset on purpose (setting them can stop creation).

        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = hiDPI
        var sizes = [(UInt(w), UInt(h))]
        if hiDPI, w >= 32, h >= 32 { sizes.append((UInt(w / 2), UInt(h / 2))) }
        settings.modes = sizes.compactMap { CGVirtualDisplayMode(width: $0.0, height: $0.1, refreshRate: rate) }
        guard display.apply(settings), display.displayID != kCGNullDirectDisplay else { return nil }
        let id = display.displayID
        objects[id] = display
        if hiDPI { preferHiDPIMode(id, pixelWidth: width, triesLeft: 10) }
        return id
    }

    /// macOS gives a new virtual display a default mode of its own choosing; once it's online, switch to the 2×
    /// mode (retrying for up to ~3 s while it comes up).
    private func preferHiDPIMode(_ id: CGDirectDisplayID, pixelWidth: Int, triesLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.objects[id] != nil, triesLeft > 0 else { return }
            if let cur = CGDisplayCopyDisplayMode(id), cur.pixelWidth == pixelWidth, cur.width == pixelWidth / 2 { return }
            let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            let modes = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]) ?? []
            if let target = modes.first(where: { $0.pixelWidth == pixelWidth && $0.width == pixelWidth / 2 }),
               CGDisplaySetDisplayMode(id, target, nil) == .success {
                return
            }
            self.preferHiDPIMode(id, pixelWidth: pixelWidth, triesLeft: triesLeft - 1)
        }
    }

    public func destroy(_ id: CGDirectDisplayID) {
        objects[id] = nil
    }
}
