import AppKit
import CoreGraphics
import XRCore

/// Finds the glasses' physical display, switches it from mirroring to extended, and arranges the
/// virtual screens so the mouse moves between them the same way they're laid out in the glasses.
///
/// Every change uses `.forAppOnly`, so macOS reverts it automatically when the app quits or crashes:
/// the glasses go back to mirroring exactly as before.
enum DisplayConfigurator {

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { return [] }
        return Array(ids.prefix(Int(n)))
    }

    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }

    static func name(of id: CGDirectDisplayID) -> String {
        screen(for: id)?.localizedName ?? "Display \(id)"
    }

    /// The glasses' own display: EDID vendor "MRG" (XREAL), a previously identified glasses ID
    /// that is still online (important on macOS 27 when a re-mirrored slave loses its NSScreen),
    /// or a screen whose name matches.
    static func findGlassesDisplay(override: CGDirectDisplayID? = nil,
                                   lastKnown: CGDirectDisplayID? = nil) -> CGDirectDisplayID? {
        // Never misidentify the Mac's built-in display or a virtual display as the glasses.
        let online = onlineDisplays().filter { !VirtualDisplayManager.isVirtual($0) && CGDisplayIsBuiltin($0) == 0 }
        if let override, online.contains(override) { return override }
        if let byVendor = online.first(where: { CGDisplayVendorNumber($0) == XRealProtocol.displayVendorNumber }) {
            return byVendor
        }
        // On macOS 27, a mirror slave has no NSScreen so name lookup returns "Display <id>".
        // Keep tracking the last known non-builtin glasses display while it stays online.
        if let lastKnown, online.contains(lastKnown) {
            return lastKnown
        }
        let keywords = ["xreal", "nreal", "air 2", "air2", "air", "one pro", "xreal one"]
        return online.first { id in
            let n = name(of: id).lowercased()
            return keywords.contains { kw in
                if kw == "air" {
                    // Match standalone "Air" display name reported by original XREAL Air on macOS,
                    // without accidentally matching "MacBook Air" or "AirPlay".
                    return n == "air" || n.hasPrefix("air ") || n.contains(" air")
                }
                return n.contains(kw)
            }
        }
    }

    /// Human-readable topology summary for macOS 27 troubleshooting and `--diagnose`.
    static func diagnosticSummary() -> String {
        onlineDisplays().map { id in
            let b = CGDisplayBounds(id)
            let kind = VirtualDisplayManager.isVirtual(id) ? "virtual" : (CGDisplayIsBuiltin(id) != 0 ? "builtin" : "external")
            let vendor = String(format: "0x%04x", CGDisplayVendorNumber(id))
            let mirror = isMirrored(id) ? " mirrored(of:\(CGDisplayMirrorsDisplay(id)))" : ""
            return "id=\(id) '\(name(of: id))' [\(kind) vendor=\(vendor) \(Int(b.width))x\(Int(b.height))@(\(Int(b.minX)),\(Int(b.minY)))\(mirror)]"
        }.joined(separator: "; ")
    }

    static func isMirrored(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayIsInMirrorSet(id) != 0
    }

    /// Make the glasses mirror `main` (normally the laptop screen) for the rest of the login session,
    /// so when XRealDesk isn't running they show your main screen instead of an empty desktop.
    @discardableResult
    static func mirror(_ glasses: CGDirectDisplayID, of main: CGDirectDisplayID) -> Bool {
        guard glasses != main, CGDisplayIsBuiltin(glasses) == 0, !VirtualDisplayManager.isVirtual(glasses),
              CGDisplayMirrorsDisplay(glasses) != main else { return false }
        DisplayBoundsCache.invalidate()
        defer { DisplayBoundsCache.invalidate() }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return false }
        guard CGConfigureDisplayMirrorOfDisplay(cfg, glasses, main) == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        let r = CGCompleteDisplayConfiguration(cfg, .forSession)
        Log.info("Glasses display \(glasses) set to mirror display \(main): \(r.rawValue)")
        return r == .success
    }

    enum ExtendScope: String { case appOnly, session, permanent }

    /// Break the mirror set containing the glasses without ever mutating the Mac's built-in display.
    @discardableResult
    static func extend(_ glasses: CGDirectDisplayID, scope: ExtendScope = .appOnly) -> Bool {
        guard CGDisplayIsBuiltin(glasses) == 0, !VirtualDisplayManager.isVirtual(glasses),
              isMirrored(glasses) else { return false }
        // If the Mac's built-in display is somehow mirroring the glasses, refuse to mutate the Mac.
        if onlineDisplays().contains(where: { CGDisplayIsBuiltin($0) != 0 && CGDisplayMirrorsDisplay($0) == glasses }) {
            Log.error("Refusing to auto-extend while built-in Mac display is a mirror slave of glasses \(glasses)")
            return false
        }
        DisplayBoundsCache.invalidate()
        defer { DisplayBoundsCache.invalidate() }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return false }
        guard CGConfigureDisplayMirrorOfDisplay(cfg, glasses, kCGNullDirectDisplay) == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        let option: CGConfigureOption
        switch scope {
        case .appOnly: option = .forAppOnly
        case .session: option = .forSession
        case .permanent: option = .permanently
        }
        let r = CGCompleteDisplayConfiguration(cfg, option)
        Log.info("Switched glasses display \(glasses) from mirroring to extended (\(scope.rawValue)): \(r.rawValue)")
        return r == .success
    }

    /// Ensure the glasses display runs native 1x resolution at its highest refresh rate (prevents
    /// macOS 27 from scaling the glasses to a 3840x2160 HiDPI mode that 4x's GPU load and breaks direct scanout).
    @discardableResult
    static func useNativeMode(_ id: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsBuiltin(id) == 0, !VirtualDisplayManager.isVirtual(id),
              let cur = CGDisplayCopyDisplayMode(id) else { return false }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
        let best = modes.filter {
            ($0.ioFlags & 0x0200_0000) != 0 && $0.width == $0.pixelWidth
                && $0.width * cur.height == cur.width * $0.height
        }.max { ($0.pixelWidth, $0.refreshRate) < ($1.pixelWidth, $1.refreshRate) }
        guard let best, best.pixelWidth != cur.pixelWidth || best.refreshRate > cur.refreshRate + 1 else { return false }
        DisplayBoundsCache.invalidate()
        defer { DisplayBoundsCache.invalidate() }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return false }
        guard CGConfigureDisplayWithDisplayMode(cfg, id, best, nil) == .success else {
            CGCancelDisplayConfiguration(cfg)
            return false
        }
        let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        Log.info("Set glasses display \(id) to native 1x \(best.pixelWidth)x\(best.pixelHeight) @\(Int(best.refreshRate))Hz: \(r.rawValue)")
        return r == .success
    }

    /// macOS 27 (Golden Gate) can auto-mirror newly created virtual displays onto a physical display.
    /// Explicitly un-mirror any virtual displays that ended up in a mirror set before arranging them.
    @discardableResult
    static func unmirrorVirtualDisplays(_ virtualIDs: [CGDirectDisplayID]) -> Bool {
        let mirrored = virtualIDs.filter {
            VirtualDisplayManager.isVirtual($0) && CGDisplayIsBuiltin($0) == 0
                && CGDisplayIsOnline($0) != 0 && isMirrored($0)
        }
        guard !mirrored.isEmpty else { return false }
        DisplayBoundsCache.invalidate()
        defer { DisplayBoundsCache.invalidate() }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return false }
        for id in mirrored {
            if CGConfigureDisplayMirrorOfDisplay(cfg, id, kCGNullDirectDisplay) != .success {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
        }
        let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        Log.info("Un-mirrored \(mirrored.count) virtual display(s) that macOS placed in a mirror set: \(r.rawValue)")
        return r == .success
    }

    /// The physical display the virtual screens are arranged around (normally the laptop screen).
    static func homeDisplay(excluding glasses: CGDirectDisplayID?) -> CGDirectDisplayID {
        let physical = onlineDisplays().filter { !VirtualDisplayManager.isVirtual($0) && $0 != glasses }
        if let builtin = physical.first(where: { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsActive($0) != 0 }) {
            return builtin
        }
        let main = CGMainDisplayID()
        if physical.contains(main) { return main }
        return physical.first { CGDisplayIsBuiltin($0) != 0 } ?? physical.first ?? main
    }

    /// Read-only. Do not change Dock settings or restart the Dock.
    static var dockEdge: Arrangement.DockEdge {
        let value = CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString)
        return Arrangement.DockEdge(orientation: value as? String)
    }

    /// Desired global positions (CG coordinates, y down) for our virtual displays and (optionally)
    /// the glasses display. The physical Mac display is read as a fixed anchor and is NEVER moved
    /// when `includeMacScreen == true`.
    static func plannedOrigins(virtualIDs: [CGDirectDisplayID], count: Int, rows: Int, pointSize: CGSize,
                               glasses: CGDirectDisplayID?, mainIndex: Int?,
                               placement: ScreenPlacement = .above,
                               customOffsets: [Int: CGPoint] = [:],
                               includeMacScreen: Bool = false, dockEdge: Arrangement.DockEdge) -> [CGDirectDisplayID: CGPoint] {
        let homeID = homeDisplay(excluding: glasses)
        let home = CGDisplayBounds(homeID)
        var out: [CGDirectDisplayID: CGPoint] = [:]
        let physical = onlineDisplays().filter { !VirtualDisplayManager.isVirtual($0) && $0 != glasses }
        let fixed = physical.filter { CGDisplayIsActive($0) != 0 || CGDisplayIsAsleep($0) != 0 }.map { CGDisplayBounds($0) }
        func parkOutput(virtualOrigins: [CGPoint]) {
            guard let glasses, CGDisplayIsBuiltin(glasses) == 0 else { return }
            let occupied = fixed + virtualOrigins.map { CGRect(origin: $0, size: pointSize) }
            out[glasses] = Arrangement.outputOrigin(size: CGDisplayBounds(glasses).size,
                                                     beside: occupied, dock: dockEdge)
        }

        if includeMacScreen {
            // Keep the physical Mac display fixed at its current origin (`home.origin`) and place
            // virtual screens adjacent to it matching the visual glasses layout.
            out[homeID] = home.origin
            let origins = Arrangement.macInclusiveOrigins(
                home: home, count: count, rows: rows, screenSize: pointSize, includeMacScreen: true
            )
            for (id, o) in zip(virtualIDs, origins) { out[id] = o }
            parkOutput(virtualOrigins: origins)
            return out
        }

        for id in physical { out[id] = CGDisplayBounds(id).origin }

        // Legacy mode: virtual screens as a grid against the chosen side of the Mac.
        let origins = Arrangement.gridOrigins(home: home, count: count, rows: rows, screenSize: pointSize,
                                              placement: placement, customOffsets: customOffsets)
        for (i, id) in virtualIDs.enumerated() where i < origins.count { out[id] = origins[i] }
        parkOutput(virtualOrigins: origins)
        if let mainIndex, virtualIDs.indices.contains(mainIndex), let pivot = out[virtualIDs[mainIndex]] {
            for (id, p) in out { out[id] = CGPoint(x: p.x - pivot.x, y: p.y - pivot.y) }
        }
        return out
    }

    /// True if the output and every virtual display sit where planned relative to the home display
    /// (missing planned IDs fail closed instead of matching).
    static func virtualArrangementMatches(_ origins: [CGDirectDisplayID: CGPoint], virtualIDs: [CGDirectDisplayID],
                                          glasses: CGDirectDisplayID?, checkOutput: Bool = true) -> Bool {
        let homeID = homeDisplay(excluding: glasses)
        guard let homePlanned = origins[homeID] else { return false }
        let homeActual = CGDisplayBounds(homeID).origin
        let outputs = virtualIDs + (checkOutput ? glasses.map { [$0] } ?? [] : [])
        return outputs.allSatisfy { id in
            guard let p = origins[id] else { return false }
            let b = CGDisplayBounds(id).origin
            return Arrangement.matches(p, actual: b, home: homeActual, plannedHome: homePlanned)
        }
    }

    private static var lastArrange: (plan: [CGDirectDisplayID: CGPoint],
                                     before: [CGDirectDisplayID: CGPoint], at: TimeInterval)?

    /// Apply rounded integer positions if they differ from current ones.
    /// When `protectBuiltIn` is true (default), never writes `CGConfigureDisplayOrigin` to the
    /// Mac's built-in display — only owned virtual displays and the glasses display.
    @discardableResult
    static func arrange(_ origins: [CGDirectDisplayID: CGPoint], protectBuiltIn: Bool = true) -> Bool {
        let filtered = protectBuiltIn
            ? origins.filter { id, _ in VirtualDisplayManager.isVirtual(id) || CGDisplayIsBuiltin(id) == 0 }
            : origins
        let plan = filtered.mapValues { CGPoint(x: $0.x.rounded(), y: $0.y.rounded()) }
        guard !plan.isEmpty else { return false }
        // When protecting built-in displays, refuse any plan that would collide with a fixed built-in display.
        if protectBuiltIn {
            let builtinRects = onlineDisplays()
                .filter { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsActive($0) != 0 }
                .map { CGDisplayBounds($0) }
            for (id, p) in plan {
                let sz = CGDisplayBounds(id).size
                let targetRect = CGRect(origin: p, size: sz)
                if builtinRects.contains(where: { !$0.intersection(targetRect).isEmpty }) {
                    Log.error("Refusing display arrangement that overlaps built-in Mac display (id \(id) -> \(targetRect))")
                    return false
                }
            }
        }
        let before = Dictionary(uniqueKeysWithValues: plan.keys.map { ($0, CGDisplayBounds($0).origin) })
        guard plan != before else { lastArrange = nil; return false }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastArrange, last.plan == plan, last.before == before, now - last.at < 30 {
            return false
        }
        DisplayBoundsCache.invalidate()
        defer { DisplayBoundsCache.invalidate() }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let cfg else { return false }
        for (id, p) in plan where before[id] != p {
            guard let x = Int32(exactly: p.x), let y = Int32(exactly: p.y),
                  CGConfigureDisplayOrigin(cfg, id, x, y) == .success else {
                CGCancelDisplayConfiguration(cfg)
                return false
            }
        }
        let r = CGCompleteDisplayConfiguration(cfg, .forAppOnly)
        lastArrange = (plan, before, now)
        Log.info("Arranged \(plan.count) display(s): \(r.rawValue)")
        return r == .success
    }
}
