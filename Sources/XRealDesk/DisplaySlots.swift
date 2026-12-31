import CoreGraphics
import XRCore

/// A display shown inside the glasses layout (either the Mac's built-in screen or a virtual screen).
/// Ownership stays strictly separated: `VirtualDisplayManager` / `DisplayHostClient` ONLY owns
/// virtual displays (`isMacMain == false`), so the Mac's physical display can never be destroyed or re-moded.
struct DisplaySlot: Equatable {
    let index: Int
    let id: CGDirectDisplayID
    let isMacMain: Bool
    let pointSize: CGSize
    let pixelSize: CGSize

    /// The Mac's active physical display: prefers active built-in Retina, then any active
    /// non-virtual/non-glasses display (e.g. clamshell with external monitor), and only falls back
    /// to an inactive online display if no active physical display exists.
    static func physicalMac(excluding glasses: CGDirectDisplayID?) -> CGDirectDisplayID? {
        let online = DisplayConfigurator.onlineDisplays().filter {
            $0 != glasses && !VirtualDisplayManager.isVirtual($0)
        }
        if let activeBuiltin = online.first(where: { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsActive($0) != 0 }) {
            return activeBuiltin
        }
        if let activePhysical = online.first(where: { CGDisplayIsActive($0) != 0 }) {
            return activePhysical
        }
        return online.first { CGDisplayIsBuiltin($0) != 0 } ?? online.first
    }

    /// Builds the ordered glasses slot list matching `Arrangement.macSlot(count:rows:)`.
    static func build(
        total: Int,
        rows: Int,
        mac: CGDirectDisplayID?,
        virtuals: [(index: Int, id: CGDirectDisplayID, point: CGSize, pixel: CGSize)]
    ) -> [DisplaySlot] {
        let macSlotIndex = mac.flatMap { _ in Arrangement.macSlot(count: total, rows: rows, includeMacScreen: true) }
        var out: [DisplaySlot] = []
        out.reserveCapacity(virtuals.count + (macSlotIndex != nil ? 1 : 0))
        for v in virtuals {
            let slotIndex: Int
            if let m = macSlotIndex {
                slotIndex = v.index < m ? v.index : v.index + 1
            } else {
                slotIndex = v.index
            }
            out.append(DisplaySlot(index: slotIndex, id: v.id, isMacMain: false,
                                   pointSize: v.point, pixelSize: v.pixel))
        }
        if let mac, let m = macSlotIndex {
            let pt = CGDisplayBounds(mac).size
            let px = VirtualDisplayManager.pixelSize(of: mac) ?? pt
            out.append(DisplaySlot(index: m, id: mac, isMacMain: true, pointSize: pt, pixelSize: px))
        }
        return out.sorted { $0.index < $1.index }
    }
}
