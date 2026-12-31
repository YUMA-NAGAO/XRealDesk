import CoreGraphics

/// Where the glasses screens sit relative to the laptop screen in macOS's display arrangement,
/// i.e. which edge of the laptop screen the mouse crosses to reach them.
public enum ScreenPlacement: String, CaseIterable, Identifiable, Sendable {
    case above, below, left, right, custom
    public var id: String { rawValue }
}

public enum Arrangement {
    public enum DockEdge: String, CaseIterable, Sendable {
        case left, right, bottom, top

        public init(orientation: String?) {
            self = orientation.flatMap(Self.init(rawValue:)) ?? .bottom
        }
    }

    /// Park the output opposite the Dock. Touch an actual neighbour, not a possibly
    /// empty corner of the bounding box of a staggered or multi-row arrangement.
    public static func outputOrigin(size: CGSize, beside screens: [CGRect], dock: DockEdge) -> CGPoint? {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        let valid = screens.filter { !$0.isEmpty && !$0.isInfinite && $0.minX.isFinite && $0.minY.isFinite }
        switch dock {
        case .left:
            guard let r = valid.max(by: { ($0.maxX, $0.maxY) < ($1.maxX, $1.maxY) }) else { return nil }
            return CGPoint(x: r.maxX, y: r.maxY - size.height)
        case .right:
            guard let r = valid.min(by: { ($0.minX, -$0.maxY) < ($1.minX, -$1.maxY) }) else { return nil }
            return CGPoint(x: r.minX - size.width, y: r.maxY - size.height)
        case .bottom:
            guard let r = valid.min(by: { ($0.minY, -$0.width, $0.minX) < ($1.minY, -$1.width, $1.minX) }) else { return nil }
            return CGPoint(x: (r.midX - size.width / 2).rounded(), y: r.minY - size.height)
        case .top:
            guard let r = valid.max(by: { ($0.maxY, $0.width, $0.minX) < ($1.maxY, $1.width, $1.minX) }) else { return nil }
            return CGPoint(x: (r.midX - size.width / 2).rounded(), y: r.maxY)
        }
    }

    /// The main display (and thus the global origin) can change after the plan was built.
    public static func savedOrigin(_ position: CGPoint, home: CGPoint, plannedHome: CGPoint) -> CGPoint {
        CGPoint(x: position.x - home.x + plannedHome.x, y: position.y - home.y + plannedHome.y)
    }

    public static func matches(_ requested: CGPoint, actual: CGPoint, home: CGPoint, plannedHome: CGPoint) -> Bool {
        let position = savedOrigin(actual, home: home, plannedHome: plannedHome)
        return abs(position.x - requested.x) <= 2 && abs(position.y - requested.y) <= 2
    }

    /// Top-left origins (macOS global points, y down) for the glasses screens: a grid like the one
    /// you see in the glasses (row 0 = bottom row), placed against `placement`'s side of `home`.
    /// `customOffsets` (per screen, from home's top-left) are used for `.custom`.
    public static func gridOrigins(home: CGRect, count: Int, rows: Int, screenSize: CGSize,
                                   placement: ScreenPlacement, customOffsets: [Int: CGPoint] = [:]) -> [CGPoint] {
        let cells = ScreenLayout.grid(count: max(count, 0), rows: max(rows, 1))
        let w = screenSize.width, h = screenSize.height
        let rowCount = (cells.map(\.row).max() ?? 0) + 1
        // Round the grid's corner once and step by whole screen sizes: rounding each row on its own
        // split rows by a point (macOS then treats them as separate and shoves displays around).
        let sw = w.rounded(), sh = h.rounded()
        let gridH = CGFloat(rowCount) * sh
        let top: CGFloat
        switch placement {
        case .above, .custom: top = (home.minY - gridH).rounded()
        case .below: top = home.maxY.rounded()
        case .left, .right: top = (home.midY - gridH / 2).rounded()
        }
        // Custom: screens without a saved position (you added screens since saving) go in a row on top
        // of everything, so they can never overlap a saved one.
        var extraSlot = 0
        let saved = customOffsets.filter { $0.key < cells.count }.map { CGRect(x: home.minX + $0.value.x, y: home.minY + $0.value.y, width: sw, height: sh) }
        let extraTop = ((saved + [home]).map(\.minY).min() ?? home.minY) - sh
        let extraLeft = ((saved.isEmpty ? [home] : saved).min { $0.minY < $1.minY } ?? home).minX
        return cells.enumerated().map { i, c in
            let fromTop = CGFloat(rowCount - 1 - c.row)   // visual row index counted from the top
            let y = top + fromTop * sh
            let x: CGFloat
            switch placement {
            case .above, .below, .custom:
                x = (home.midX - CGFloat(c.colsInRow) * sw / 2).rounded() + CGFloat(c.col) * sw
            case .left:
                // Shorter rows hug the laptop, so every row can be reached with the mouse.
                x = home.minX.rounded() - CGFloat(c.colsInRow) * sw + CGFloat(c.col) * sw
            case .right:
                x = home.maxX.rounded() + CGFloat(c.col) * sw
            }
            if placement == .custom {
                if let o = customOffsets[i] {
                    return CGPoint(x: (home.minX + o.x).rounded(), y: (home.minY + o.y).rounded())   // your own arrangement
                }
                defer { extraSlot += 1 }
                return CGPoint(x: extraLeft.rounded() + CGFloat(extraSlot) * sw, y: extraTop.rounded())
            }
            return CGPoint(x: x, y: y)
        }
    }

    public enum Target: Equatable, Sendable {
        case mac
        case virtual(Int)
    }

    /// Slot index of the Mac's built-in display in the glasses layout: bottom row, center-left.
    /// Single row: 1→0 `[Mac]`, 2→0 `[Mac, V1]`, 3→1 `[V1, Mac, V2]`.
    /// Two rows: 4→0 (`[Mac, V1]` bottom), 6→1 (`[V1, Mac, V2]` bottom).
    public static func macSlot(count: Int, rows: Int = 1, includeMacScreen: Bool = true) -> Int? {
        guard includeMacScreen, count > 0 else { return nil }
        return ScreenLayout.grid(count: count, rows: max(rows, 1))
            .firstIndex { $0.row == 0 && $0.col == ($0.colsInRow - 1) / 2 }
    }

    /// Maps a glasses slot index `0..<count` to `.mac` or `.virtual(virtualIndex)`.
    public static func target(_ index: Int, count: Int, rows: Int = 1,
                              includeMacScreen: Bool = true) -> Target? {
        guard index >= 0, index < count else { return nil }
        guard let m = macSlot(count: count, rows: rows, includeMacScreen: includeMacScreen) else {
            return .virtual(index)
        }
        if index == m { return .mac }
        return .virtual(index < m ? index : index - 1)
    }

    /// Top-left origins (CG global points, y down) for ONLY the virtual displays when the Mac's
    /// physical screen sits at `home` and occupies `macSlot(count:rows:)`.
    /// Never includes `home`'s own origin so the physical Mac display is never moved.
    public static func macInclusiveOrigins(
        home: CGRect, count: Int, rows: Int, screenSize: CGSize,
        includeMacScreen: Bool = true,
        placement: ScreenPlacement = .above,
        customOffsets: [Int: CGPoint] = [:]
    ) -> [CGPoint] {
        guard let slot = macSlot(count: count, rows: rows, includeMacScreen: includeMacScreen) else {
            return gridOrigins(home: home, count: count, rows: rows, screenSize: screenSize,
                               placement: placement, customOffsets: customOffsets)
        }
        guard count > 1 else { return [] }
        let cells = ScreenLayout.grid(count: count, rows: max(rows, 1))
        let mac = cells[slot]
        let sw = screenSize.width.rounded(), sh = screenSize.height.rounded()
        let hasUpperRows = cells.contains { $0.row > 0 }
        // Single row: vertically centered on Mac; multi-row: top-aligned with Mac so upper rows touch seamlessly.
        let rowY = (hasUpperRows ? home.minY : home.midY - sh / 2).rounded()
        let anchorX = mac.colsInRow == 2 ? home.maxX.rounded() - sw : (home.midX - sw / 2).rounded()
        return cells.enumerated().compactMap { i, c -> CGPoint? in
            guard i != slot else { return nil }
            if c.row == 0 {
                let x = c.col < mac.col
                    ? home.minX.rounded() - CGFloat(mac.col - c.col) * sw
                    : home.maxX.rounded() + CGFloat(c.col - mac.col - 1) * sw
                return CGPoint(x: x, y: rowY)
            }
            let rowX = (anchorX + (CGFloat(mac.colsInRow - c.colsInRow) / 2 - CGFloat(mac.col)) * sw).rounded()
            return CGPoint(x: rowX + CGFloat(c.col) * sw, y: rowY - CGFloat(c.row) * sh)
        }
    }

    /// True when all virtual screens (plus `home`) have integer bounds, zero overlap (including
    /// against `fixed` physical displays), and form a single edge-connected component from `home`.
    public static func isClean(
        home: CGRect, origins: [CGPoint], screenSize: CGSize, fixed: [CGRect] = []
    ) -> Bool {
        let sw = screenSize.width.rounded(), sh = screenSize.height.rounded()
        guard sw > 0, sh > 0 else { return false }
        let size = CGSize(width: sw, height: sh)
        let rects = [home] + origins.map { CGRect(origin: $0, size: size) }
        guard (rects + fixed).allSatisfy({
            !$0.isEmpty && !$0.isInfinite &&
            $0.minX.isFinite && $0.minY.isFinite &&
            $0.maxX.isFinite && $0.maxY.isFinite &&
            $0.integral == $0
        }) else { return false }

        var edges = [[Int]](repeating: [], count: rects.count)
        for i in rects.indices {
            let a = rects[i]
            if i > 0, fixed.contains(where: { !a.intersection($0).isEmpty }) { return false }
            for j in 0..<i {
                let b = rects[j]
                let dx = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                let dy = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                if dx > 0 && dy > 0 { return false }
                if (dx == 0 && dy > 0) || (dy == 0 && dx > 0) {
                    edges[i].append(j)
                    edges[j].append(i)
                }
            }
        }
        var seen: Set<Int> = [0]
        var stack = [0]
        while let i = stack.popLast() {
            for j in edges[i] where seen.insert(j).inserted { stack.append(j) }
        }
        return seen.count == rects.count
    }

    /// Keeps `proposed` if clean, otherwise repairs to `canonical`, or returns `nil` if blocked.
    public static func settle(
        home: CGRect, proposed: [CGPoint], canonical: [CGPoint],
        screenSize: CGSize, fixed: [CGRect] = []
    ) -> [CGPoint]? {
        [proposed, canonical].first {
            $0.count == canonical.count && isClean(home: home, origins: $0, screenSize: screenSize, fixed: fixed)
        }
    }
}
